local helper = require("test.helper")
local assert = helper.assert
local BookTools = require("core/book_tools")

local function test(name, fn)
    return { name = name, fn = fn }
end

local function makePagedUI(doc, page, toc)
    return {
        document = doc,
        paging = true,
        view = { state = { page = page } },
        toc = toc,
    }
end

local function searchHit(page, matched)
    return { start = page, matched_text = matched, prev_text = "before", next_text = "after" }
end

local function makeFindAllTextDoc(hits_by_query, calls)
    return {
        info = { has_pages = true },
        getPageCount = function() return 20 end,
        findAllText = function(_, query)
            calls[#calls + 1] = query
            return hits_by_query[query] or {}
        end,
    }
end

local function bookSearch(doc, args)
    local context = BookTools.capture({ ui = { document = doc, paging = false } })
    return BookTools.execute("search_book", args, context)
end

local tests = {
    test("request context leaves passages to the local book tools", function()
        local page_text_calls = 0
        local render_calls = 0
        local doc = {
            info = { has_pages = true },
            is_pdf = true,
            configurable = { text_wrap = 0 },
            getPageCount = function() return 5 end,
            getPageText = function()
                page_text_calls = page_text_calls + 1
                return "Private page text"
            end,
            getPageDimensions = function() return { w = 612, h = 792 } end,
            renderPage = function()
                render_calls = render_calls + 1
            end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 2) })
        local request = BookTools.getRequestContext(context, false)

        assert.matches(request.text, "Current position in this document: page 2 of 5")
        assert.matches(request.text, "Use local book tools to retrieve relevant passages")
        assert.notMatches(request.text, "Private page text")
        assert.equal(nil, request.image)
        assert.equal(0, page_text_calls)
        assert.equal(0, render_calls)
    end),

    test("position context includes the current chapter title when available", function()
        local toc = {
            getTocTitleByPage = function(_, page)
                assert.equal(3, page)
                return "The Crossing"
            end,
        }
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 12 end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 3, toc) })

        assert.equal(
            'Current position in this document: page 3 of 12. Current chapter from the local table of contents: "The Crossing".',
            BookTools.getPositionDescription(context))
    end),

    test("reading-position tool reports the captured page and selected-text location", function()
        local toc = {
            getTocTitleByPage = function(_, page)
                return page == 2 and "Current Chapter" or "Selected Chapter"
            end,
        }
        local doc = {
            info = { has_pages = true, number_of_pages = 10 },
            getPageCount = function() return 10 end,
        }
        local ui = makePagedUI(doc, 2, toc)
        ui.highlight = { selected_text = { pos0 = { page = 5 } } }
        local context = BookTools.capture({ ui = ui })
        ui.view.state.page = 8
        ui.highlight.selected_text.pos0.page = 9

        local result = BookTools.execute("get_reading_position", {}, context)
        assert.matches(result.text, "Current position in this document: page 2 of 10")
        assert.matches(result.text, "Current Chapter")
        assert.matches(result.text, "Selected text position at request start")
        assert.matches(result.text, "Page 5")
        assert.notMatches(result.text, "page 8")
        assert.notMatches(result.text, "Page 9")
    end),

    test("book-metadata tool returns available local metadata without the file path", function()
        local doc = {
            file = "/books/private-copy.epub",
            info = { has_pages = true },
            getPageCount = function() return 4 end,
        }
        local ui = makePagedUI(doc, 2)
        ui.doc_props = {
            title = "A Local Book",
            authors = { "A. Writer", "B. Editor" },
            description = "<p>A publisher-provided description.</p>",
        }
        local context = BookTools.capture({ ui = ui })
        local result = BookTools.execute("get_book_metadata", {}, context)

        assert.matches(result.text, "Title: A Local Book")
        assert.matches(result.text, "Author%(s%): A%. Writer, B%. Editor")
        assert.matches(result.text, "A publisher%-provided description")
        assert.notMatches(result.text, "/books/private%-copy%.epub")
    end),

    test("chapter-info tool resolves the current chapter and explicit outline ids", function()
        local toc = {
            toc = {
                { page = 1, title = "Opening", depth = 1 },
                { page = 4, title = "Middle", depth = 1 },
            },
            fillToc = function() end,
            getTocIndexByPage = function(_, page)
                return page < 4 and 1 or 2
            end,
        }
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 8 end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 5, toc) })

        local current = BookTools.execute("get_chapter_info", {}, context)
        local requested = BookTools.execute("get_chapter_info", { chapter_id = 1 }, context)
        assert.matches(current.text, "Chapter 2: Middle %(pages 4%-8%)")
        assert.matches(current.text, "Current reading page: 5")
        assert.matches(requested.text, "Chapter 1: Opening %(pages 1%-3%)")
    end),

    test("Book Info context uses the book description and TOC without reading a page", function()
        local page_text_calls = 0
        local toc = {
            toc = {
                { title = "Synopsis", depth = 1 },
                { title = "The Journey", depth = 1 },
                { title = "First Encounter", depth = 2 },
            },
            fillToc = function(self) self.filled = true end,
        }
        local doc = {
            file = "book.epub",
            info = { has_pages = false },
            getPageCount = function() return 20 end,
            getXPointer = function() return "current" end,
            getPageFromXPointer = function() return 4 end,
            getPageText = function()
                page_text_calls = page_text_calls + 1
                return "Narrative page text"
            end,
        }
        local ui = makePagedUI(doc, 4, toc)
        ui.doc_props = {
            title = "A book",
            authors = "An author",
            description = "<p>A short local synopsis.</p>",
        }
        local context = BookTools.capture({ ui = ui })
        local generic = BookTools.getRequestContext(context, false)
        local book_info = BookTools.getRequestContext(context, true)
        local shared_metadata = BookTools.getLocalBookMetadataContext(context)

        assert.notMatches(generic.text, "local synopsis")
        assert.notMatches(generic.text, "Title: A book")
        assert.matches(generic.text, "Use local book tools")
        assert.matches(book_info.text, "Title: A book")
        assert.matches(book_info.text, "Author%(s%): An author")
        assert.matches(book_info.text, "Description from the local book metadata")
        assert.matches(book_info.text, "A short local synopsis")
        assert.matches(book_info.text, "Local table of contents")
        assert.matches(book_info.text, "Synopsis")
        assert.matches(book_info.text, "First Encounter")
        assert.matches(shared_metadata, "A short local synopsis")
        assert.matches(shared_metadata, "Local table of contents")
        assert.notMatches(shared_metadata, "Narrative page text")
        assert.isTrue(toc.filled, "the KOReader TOC should be populated before reading it")
        assert.equal(0, page_text_calls, "metadata context must not read page text")
    end),

    test("Book Info does not preload a synopsis from the book body", function()
        local page_text_calls = 0
        local toc = {
            toc = {
                { title = "Synopsis", depth = 1, page = 1 },
                { title = "Chapter One", depth = 1, page = 3 },
            },
            fillToc = function() end,
        }
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 4 end,
            getPageText = function(_, page)
                page_text_calls = page_text_calls + 1
                return page == 1 and "A synopsis printed inside the book." or "Continuation."
            end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 1, toc) })
        local request = BookTools.getRequestContext(context, true)

        assert.matches(request.text, "Local table of contents")
        assert.matches(request.text, "Synopsis")
        assert.notMatches(request.text, "A synopsis printed inside the book")
        assert.notMatches(request.text, "Description from the local book metadata")
        assert.equal(0, page_text_calls)
    end),

    test("book-aware context omits table-of-contents entries beyond the current position", function()
        local toc = {
            toc = {
                { title = "Opening", depth = 1, page = 1 },
                { title = "Current Chapter", depth = 1, page = 4 },
                { title = "Later Revelation", depth = 1, page = 5 },
            },
            fillToc = function() end,
        }
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 8 end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 4, toc) })
        local request = BookTools.getRequestContext(context, true, true)

        assert.matches(request.text, "Opening")
        assert.matches(request.text, "Current Chapter")
        assert.notMatches(request.text, "Later Revelation")
        assert.matches(request.text, "intentionally omitted to avoid spoilers")

        local no_tools = BookTools.getRequestContext(context, true, true, false)
        assert.notMatches(no_tools.text, "Use local book tools")
    end),

    test("an empty paged PDF page uses bounded offscreen image rendering", function()
        local render_zoom
        local rendered_path
        local render_calls = 0
        local doc = {
            info = { has_pages = true },
            is_pdf = true,
            configurable = { text_wrap = 0 },
            getPageCount = function() return 5 end,
            getPageText = function() return "" end,
            getPageDimensions = function() return { w = 612, h = 792 } end,
            renderPage = function(_, page, rect, zoom)
                render_calls = render_calls + 1
                assert.equal(3, page)
                render_zoom = zoom
                return {
                    bb = {
                        writePNG = function(_, path)
                            rendered_path = path
                            local file = io.open(path, "wb")
                            assert.notNil(file)
                            file:write("fake-png")
                            file:close()
                        end,
                    },
                }
            end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 2) })
        local result = BookTools.execute("read_page", { page = 3 }, context)

        assert.matches(result.text, "No local text layer")
        assert.equal("image/png", result.image.media_type)
        assert.notNil(result.image.data)
        assert.equal(2000 / 792, render_zoom)
        assert.notNil(rendered_path)
        assert.equal(nil, io.open(rendered_path, "rb"))
        assert.equal(1, context.images_used)
        local duplicate = BookTools.execute("read_page", { page = 3 }, context)
        assert.matches(duplicate.text, "already attached earlier")
        assert.equal(nil, duplicate.image)
        assert.equal(1, render_calls)
    end),

    test("read_page returns a bounded range of consecutive local-text pages", function()
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 8 end,
            getPageText = function(_, page) return "Text for page " .. page end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 2) })
        local result = BookTools.execute("read_page", {
            page = 3,
            pages = 3,
        }, context)

        assert.matches(result.text, "Page 3 of 8")
        assert.matches(result.text, "Text for page 3")
        assert.matches(result.text, "Page 4 of 8")
        assert.matches(result.text, "Text for page 5")
        assert.notMatches(result.text, "Page 2 of 8")
        assert.notMatches(result.text, "Page 6 of 8")
        assert.equal(nil, result.images)
    end),

    test("multi-page scanned PDF reads obey the per-request image cap", function()
        local render_calls = 0
        local doc = {
            info = { has_pages = true },
            is_pdf = true,
            configurable = { text_wrap = 0 },
            getPageCount = function() return 5 end,
            getPageText = function() return "" end,
            getPageDimensions = function() return { w = 612, h = 792 } end,
            renderPage = function()
                render_calls = render_calls + 1
                return {
                    bb = {
                        writePNG = function(_, path)
                            local file = io.open(path, "wb")
                            assert.notNil(file)
                            file:write("fake-png")
                            file:close()
                        end,
                    },
                }
            end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 1) })
        local result = BookTools.execute("read_page", {
            page = 1,
            pages = 4,
        }, context)

        assert.equal(2, #result.images)
        assert.equal("Page 1 of 5", result.images[1].label)
        assert.equal(2, context.images_used)
        assert.equal(2, render_calls)
        assert.matches(result.text, "per%-request page image limit")
    end),

    test("reflowable and non-PDF pages never fall back to an image", function()
        local render_calls = 0
        local doc = {
            info = { has_pages = false },
            getPageCount = function() return 3 end,
            getXPointer = function() return "current" end,
            getPageFromXPointer = function() return 1 end,
            getPageXPointer = function(_, page) return "page-" .. page end,
            getTextFromXPointers = function() return "" end,
            gotoXPointer = function() end,
            renderPage = function()
                render_calls = render_calls + 1
                return nil
            end,
        }
        local context = BookTools.capture({
            ui = { document = doc, paging = false },
        })
        local result = BookTools.execute("read_page", { page = 1 }, context)

        assert.matches(result.text, "Image fallback is limited to scanned PDFs")
        assert.equal(nil, result.image)
        assert.equal(0, render_calls)
    end),

    test("outline ids resolve to bounded chapter text chunks", function()
        local toc = {
            toc = {
                { page = 1, title = "Opening", depth = 1 },
                { page = 4, title = "Middle", depth = 1 },
            },
            fillToc = function() end,
            getTocTitleByPage = function() return nil end,
        }
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 10 end,
            getPageText = function(_, page) return "Text on page " .. page end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 2, toc) })
        local outline = BookTools.execute("get_book_outline", {}, context)
        local chapter = BookTools.execute("read_chapter", {
            chapter_id = 1,
            pages = 2,
        }, context)

        assert.matches(outline.text, "chapter_id=1, page=1, title=Opening")
        assert.matches(outline.text, "chapter_id=2, page=4, title=Middle")
        assert.matches(chapter.text, "Chapter 1: Opening %(pages 1%-3%)%.")
        assert.matches(chapter.text, "%[Page 1%]")
        assert.matches(chapter.text, "%[Page 2%]")
        assert.matches(chapter.text, "start_page=3")
        assert.notMatches(chapter.text, "%[Page 4%]")
    end),

    test("outline depth=1 lists only top-level sections with page ranges", function()
        local toc = {
            toc = {
                { page = 1, title = "Book One", depth = 1 },
                { page = 10, title = "B1 Chapter", depth = 2 },
                { page = 50, title = "Book Two", depth = 1 },
                { page = 60, title = "B2 Chapter", depth = 2 },
            },
            fillToc = function() end,
            getTocTitleByPage = function() return nil end,
        }
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 100 end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 55, toc) })

        local outline = BookTools.execute("get_book_outline", { depth = 1 }, context)
        assert.matches(outline.text, "Document outline at depth 1 %(2 entries total%):")
        assert.matches(outline.text, "chapter_id=1, page=1, pages=1%-49, title=Book One")
        assert.matches(outline.text, "chapter_id=3, page=50, pages=50%-100, title=Book Two")
        assert.notMatches(outline.text, "B1 Chapter")
        assert.notMatches(outline.text, "B2 Chapter")

        local first = BookTools.execute("get_book_outline", { depth = 1, limit = 1 }, context)
        assert.matches(first.text, "Book One")
        assert.notMatches(first.text, "Book Two")
        assert.matches(first.text, "get_book_outline%(offset=1, depth=1%)")

        local invalid = BookTools.execute("get_book_outline", { depth = 0 }, context)
        assert.matches(invalid.text, "depth must be a positive integer")
    end),

    test("position and chapter info report the containing top-level section", function()
        local toc = {
            toc = {
                { page = 1, title = "Book One", depth = 1 },
                { page = 10, title = "B1 Chapter", depth = 2 },
                { page = 50, title = "Book Two", depth = 1 },
                { page = 60, title = "B2 Chapter", depth = 2 },
            },
            fillToc = function() end,
            getTocIndexByPage = function(self, page)
                local found = nil
                for i, entry in ipairs(self.toc) do
                    if entry.page <= page then found = i end
                end
                return found
            end,
            getTocTitleByPage = function(self, page)
                local found = nil
                for _, entry in ipairs(self.toc) do
                    if entry.page <= page then found = entry.title end
                end
                return found
            end,
        }
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 100 end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 65, toc) })

        local position = BookTools.getPositionDescription(context)
        assert.matches(position,
            'Current top%-level section from the local table of contents: "Book Two" %(pages 50%-100%)%.')

        local chapter = BookTools.execute("get_chapter_info", { chapter_id = 4 }, context)
        assert.matches(chapter.text,
            "Chapter 4: B2 Chapter %(pages 60%-100%)%. Top%-level section: Book Two %(pages 50%-100%)%.")

        local top = BookTools.execute("get_chapter_info", { chapter_id = 3 }, context)
        assert.notMatches(top.text, "Top%-level section:")
    end),

    test("opening-text tool returns a bounded excerpt from the start of the book", function()
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 3 end,
            getPageText = function(_, page)
                if page == 1 then return "Opening chapter." end
                return "Later page text."
            end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 3) })
        local result = BookTools.execute("read_book_opening", { max_chars = 7 }, context)

        assert.matches(result.text, "Opening excerpt from the local book")
        assert.matches(result.text, "Opening")
        assert.notMatches(result.text, "Later page text")
    end),

    test("read_chapter without an id reads the chapter at the current position", function()
        local toc = {
            toc = {
                { page = 1, title = "Opening", depth = 1 },
                { page = 4, title = "Middle", depth = 1 },
            },
            fillToc = function() end,
            getTocIndexByPage = function(_, page)
                return page < 4 and 1 or 2
            end,
        }
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 8 end,
            getPageText = function(_, page) return "Text on page " .. page end,
        }
        local ui = makePagedUI(doc, 5, toc)
        local context = BookTools.capture({ ui = ui })
        ui.view.state.page = 2
        local chapter = BookTools.execute("read_chapter", { pages = 2 }, context)

        assert.matches(chapter.text, "Chapter 2: Middle %(pages 4%-8%)%.")
        assert.matches(chapter.text, "Text on page 4")
        assert.matches(chapter.text, "Text on page 5")
        assert.notMatches(chapter.text, "Text on page 1")
    end),

    test("book search resolves reflowable xpointer results to pages", function()
        local search_args
        local doc = {
            info = { has_pages = false },
            getPageCount = function() return 12 end,
            getXPointer = function() return "current" end,
            getPageFromXPointer = function(_, xp) return xp == "hit-xp" and 7 or 2 end,
            findAllText = function(_, query, case_insensitive, context_words, max_hits)
                search_args = { query, case_insensitive, context_words, max_hits }
                return {
                    {
                        start = "hit-xp",
                        matched_text = "needle",
                        prev_text = "before",
                        next_text = "after",
                    },
                }
            end,
        }
        local context = BookTools.capture({
            ui = { document = doc, paging = false },
        })
        local result = BookTools.execute("search_book", {
            query = " needle ",
            limit = 3,
        }, context)

        assert.equal("needle", search_args[1])
        assert.equal(true, search_args[2])
        assert.equal(8, search_args[3])
        assert.equal(4, search_args[4])
        assert.matches(result.text, "Page 7 of 12")
        assert.matches(result.text, "before %*%*needle%*%* after")
    end),

    test("book search can include each matched page's text once", function()
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 5 end,
            findAllText = function()
                return {
                    searchHit(2, "needle"),
                    searchHit(2, "needle"),
                    searchHit(4, "needle"),
                }
            end,
            getPageText = function(_, page)
                return "Full text for page " .. page
            end,
        }
        local result = bookSearch(doc, {
            query = "needle",
            include_page_text = true,
        })

        local page_two_text_count = 0
        for _match in result.text:gmatch("Full text for page 2") do
            page_two_text_count = page_two_text_count + 1
        end
        assert.equal(1, page_two_text_count)
        assert.matches(result.text, "Full text for page 4")
    end),

    test("book search bounds included page text and points to omitted pages", function()
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 4 end,
            findAllText = function()
                return {
                    searchHit(1, "needle"),
                    searchHit(2, "needle"),
                    searchHit(3, "needle"),
                }
            end,
            getPageText = function(_, page)
                if page == 1 then return string.rep("a", 8000) end
                if page == 2 then return string.rep("b", 8000) end
                return "THIRD_PAGE_BODY"
            end,
        }
        local result = bookSearch(doc, {
            query = "needle",
            include_page_text = true,
        })

        assert.matches(result.text, "Page text truncated by the search%-result budget")
        assert.matches(result.text, "read_page%(page=2%)")
        assert.notMatches(result.text, "THIRD_PAGE_BODY")
        assert.isTrue(#result.text < 14000, "matched page text must stay bounded")
    end),

    test("book search can limit results to the current chapter", function()
        local searched_all = false
        local toc = {
            toc = {
                { page = 1, title = "Opening", depth = 1 },
                { page = 4, title = "Middle", depth = 1 },
            },
            fillToc = function() end,
            getTocIndexByPage = function(_, page) return page < 4 and 1 or 2 end,
        }
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 5 end,
            getPageText = function(_, page)
                return page == 4 and "needle outside scope" or "needle in scope"
            end,
            findAllText = function()
                searched_all = true
                return {}
            end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 2, toc) })
        local result = BookTools.execute("search_book", {
            query = "needle",
            scope = "current_chapter",
            limit = 2,
        }, context)

        assert.isFalse(searched_all)
        assert.matches(result.text, "Page 1 of 5")
        assert.matches(result.text, "Page 2 of 5")
        assert.notMatches(result.text, "Page 4 of 5")
        assert.matches(result.text, "Results were limited to 2 matches")
    end),

    test("book search phrase hit short-circuits the keyword fallback", function()
        local calls = {}
        local doc = makeFindAllTextDoc({
            ["old temple"] = { searchHit(4, "old temple") },
            old = { searchHit(1, "old") },
        }, calls)
        local result = bookSearch(doc, { query = "old temple" })

        assert.equal(1, #calls)
        assert.matches(result.text, 'Local book search results for "old temple":')
        assert.matches(result.text, "Page 4 of 20")
        assert.notMatches(result.text, "keyword search")
    end),

    test("book search falls back to keywords and merges them round-robin", function()
        local calls = {}
        local doc = makeFindAllTextDoc({
            old = { searchHit(1, "old"), searchHit(3, "old") },
            temple = { searchHit(2, "temple") },
        }, calls)
        local result = bookSearch(doc, { query = "old temple" })

        assert.matches(result.text, "exact phrase: no match; keyword search: old=2, temple=1")
        assert.matches(result.text, "%[matched: old%]")
        assert.matches(result.text, "%[matched: temple%]")
        local first = result.text:find("Page 1", 1, true)
        local second = result.text:find("Page 2", 1, true)
        local third = result.text:find("Page 3", 1, true)
        assert.isTrue(first ~= nil and second ~= nil and third ~= nil
            and first < second and second < third)
    end),

    test("book search deduplicates an identical hit matched by two terms", function()
        local shared = searchHit(5, "map")
        local doc = makeFindAllTextDoc({
            map = { shared },
            temple = { shared },
        }, {})
        local result = bookSearch(doc, { query = "map temple" })

        local occurrences = 0
        for _match in result.text:gmatch("%[matched: map, temple%]") do
            occurrences = occurrences + 1
        end
        assert.equal(1, occurrences)
    end),

    test("book search caps fallback terms at four after deduplication", function()
        local calls = {}
        local doc = makeFindAllTextDoc({}, calls)
        local result = bookSearch(doc, { query = "one one two three four five six" })

        assert.equal("one one two three four five six", calls[1])
        assert.equal("one", calls[2])
        assert.equal("two", calls[3])
        assert.equal("three", calls[4])
        assert.equal("four", calls[5])
        assert.equal(5, #calls)
        assert.matches(result.text, "No searchable local text matched this query")
    end),

    test("book search keeps quoted segments as single fallback terms", function()
        local calls = {}
        local doc = makeFindAllTextDoc({
            ["old map"] = { searchHit(2, "old map") },
            temple = { searchHit(3, "temple") },
        }, calls)
        local result = bookSearch(doc, { query = '"old map" temple' })

        assert.equal("old map", calls[2])
        assert.matches(result.text, "keyword search: old map=1, temple=1")
    end),

    test("book search keeps spaced CJK runs intact as fallback terms", function()
        local calls = {}
        local doc = makeFindAllTextDoc({
            ["老地图"] = { searchHit(2, "老地图") },
            ["神庙"] = { searchHit(3, "神庙") },
        }, calls)
        local result = bookSearch(doc, { query = "老地图 神庙" })

        assert.equal("老地图", calls[2])
        assert.equal("神庙", calls[3])
        assert.matches(result.text, "老地图=1, 神庙=1")
    end),

    test("book search keyword fallback also applies within the current chapter", function()
        local searched_all = false
        local toc = {
            toc = {
                { page = 1, title = "Opening", depth = 1 },
                { page = 4, title = "Middle", depth = 1 },
            },
            fillToc = function() end,
            getTocIndexByPage = function(_, page) return page < 4 and 1 or 2 end,
        }
        local doc = {
            info = { has_pages = true },
            getPageCount = function() return 5 end,
            getPageText = function(_, page)
                return page == 1 and "alpha was here" or page == 2 and "beta was there" or "nothing"
            end,
            findAllText = function()
                searched_all = true
                return {}
            end,
        }
        local context = BookTools.capture({ ui = makePagedUI(doc, 2, toc) })
        local result = BookTools.execute("search_book", {
            query = "alpha beta",
            scope = "current_chapter",
        }, context)

        assert.isFalse(searched_all)
        assert.matches(result.text, "keyword search: alpha=1, beta=1")
        assert.matches(result.text, "Page 1 of 5")
        assert.matches(result.text, "Page 2 of 5")
    end),

    test("book search single-word miss keeps the plain no-match message", function()
        local doc = makeFindAllTextDoc({}, {})
        local result = bookSearch(doc, { query = "needle" })

        assert.matches(result.text, "No searchable local text matched this query")
        assert.notMatches(result.text, "keyword search")
    end),
}

return helper.runTests("core/book_tools", tests)
