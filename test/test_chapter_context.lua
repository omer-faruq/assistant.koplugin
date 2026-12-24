-- test_chapter_context.lua
-- Covers chapter-range resolution used by the bounded local book tools.
local helper = require("test.helper")
local assert = helper.assert
local DocUtils = helper.DocUtils

local function test(name, fn)
    return { name = name, fn = fn }
end

-- ---------------------------------------------------------------------------
-- Mock builders
-- ---------------------------------------------------------------------------

-- Mock ReaderToc: entry covering a page = last entry with entry.page <= page
-- (nil when the page is before the first entry), like KOReader.
local function makeToc(entries, opts)
    opts = opts or {}
    return {
        toc = entries,
        fillToc = function(self)
            if opts.empty_on_fill then
                self.toc = {}
            end
        end,
        getTocIndexByPage = function(self, page)
            if opts.always_index_one then
                return 1
            end
            local found
            for i, entry in ipairs(self.toc) do
                if entry.page <= page then
                    found = i
                else
                    break
                end
            end
            return found
        end,
    }
end

-- Mock ui for a reflowable (EPUB-like) document.
local function makeReflowableUI(entries, opts)
    opts = opts or {}
    return {
        document = {
            info = { has_pages = false },
            getXPointer = function()
                return "cur_xp"
            end,
            getPageFromXPointer = function(self, xp)
                return opts.page or 5
            end,
            getPageCount = function()
                return opts.page_count or 100
            end,
        },
        toc = makeToc(entries, opts.toc_opts),
    }
end

-- Mock ui for a paged (PDF-like) document.
local function makePagedUI(entries, opts)
    opts = opts or {}
    return {
        document = {
            info = { has_pages = true },
            getPageCount = function()
                return opts.page_count or 100
            end,
        },
        view = { state = { page = opts.page or 5 } },
        toc = makeToc(entries, opts.toc_opts),
    }
end

local SAMPLE_TOC = {
    { page = 10, title = "Chapter One", depth = 1, xpointer = "xp_c1" },
    { page = 50, title = "Chapter Two", depth = 1, xpointer = "xp_c2" },
    { page = 80, title = "Chapter Three", depth = 1, xpointer = "xp_c3" },
}

local tests = {

    -- =========================================================================
    -- getCurrentChapterRange: visibility gating (nil cases)
    -- =========================================================================

    test("range: nil when ui is nil", function()
        assert.equal(DocUtils.getCurrentChapterRange(nil), nil)
    end),

    test("range: nil when document missing", function()
        assert.equal(DocUtils.getCurrentChapterRange({ toc = makeToc(SAMPLE_TOC) }), nil)
    end),

    test("range: nil when toc module missing", function()
        local ui = makeReflowableUI(SAMPLE_TOC)
        ui.toc = nil
        assert.equal(DocUtils.getCurrentChapterRange(ui), nil)
    end),

    test("range: nil when TOC is empty after fillToc", function()
        local ui = makeReflowableUI(SAMPLE_TOC, { toc_opts = { empty_on_fill = true } })
        assert.equal(DocUtils.getCurrentChapterRange(ui), nil)
    end),

    test("range: nil when user is before the first TOC entry (outside TOC)", function()
        local ui = makeReflowableUI(SAMPLE_TOC, { page = 3 })
        assert.equal(DocUtils.getCurrentChapterRange(ui), nil)
    end),

    test("range: nil when toc index points past current page (defensive)", function()
        -- getTocIndexByPage implementations that always return 1 must not
        -- yield a bogus range for pages before the first entry.
        local ui = makeReflowableUI(SAMPLE_TOC, {
            page = 3,
            toc_opts = { always_index_one = true },
        })
        assert.equal(DocUtils.getCurrentChapterRange(ui), nil)
    end),

    -- =========================================================================
    -- getCurrentChapterRange: range resolution
    -- =========================================================================

    test("range: reflowable page inside a chapter", function()
        local ui = makeReflowableUI(SAMPLE_TOC, { page = 55 })
        local range = DocUtils.getCurrentChapterRange(ui)
        assert.notNil(range)
        assert.equal(range.start_page, 50)
        assert.equal(range.end_page, 79)
        assert.equal(range.chapter_id, 2)
        assert.equal(range.next_page, 80)
        assert.equal(range.title, "Chapter Two")
        assert.equal(range.start_xp, "xp_c2")
        assert.equal(range.end_xp, "xp_c3")
    end),

    test("range: reflowable exactly on a chapter start page", function()
        local ui = makeReflowableUI(SAMPLE_TOC, { page = 50 })
        local range = DocUtils.getCurrentChapterRange(ui)
        assert.notNil(range)
        assert.equal(range.start_page, 50)
        assert.equal(range.end_page, 79)
        assert.equal(range.next_page, 80)
        assert.equal(range.title, "Chapter Two")
    end),

    test("range: last chapter ends at page count with nil end_xp", function()
        local ui = makeReflowableUI(SAMPLE_TOC, { page = 90, page_count = 100 })
        local range = DocUtils.getCurrentChapterRange(ui)
        assert.notNil(range)
        assert.equal(range.start_page, 80)
        assert.equal(range.end_page, 100)
        assert.equal(range.next_page, nil)
        assert.equal(range.title, "Chapter Three")
        assert.equal(range.end_xp, nil)
    end),

    test("range: first chapter starts at first entry", function()
        local ui = makeReflowableUI(SAMPLE_TOC, { page = 10 })
        local range = DocUtils.getCurrentChapterRange(ui)
        assert.notNil(range)
        assert.equal(range.start_page, 10)
        assert.equal(range.end_page, 49)
    end),

    test("range: paged document uses view.state.page", function()
        local ui = makePagedUI(SAMPLE_TOC, { page = 55 })
        local range = DocUtils.getCurrentChapterRange(ui)
        assert.notNil(range)
        assert.equal(range.start_page, 50)
        assert.equal(range.end_page, 79)
        assert.equal(range.title, "Chapter Two")
    end),

    -- ------------------------------------------------------------------------
    -- Top-level (depth-1) section resolution in nested/bound TOCs
    -- ------------------------------------------------------------------------

    test("top-level: nested chapter resolves to its depth-1 section", function()
        local nested = {
            { page = 10, title = "Book One", depth = 1, xpointer = "xp_b1" },
            { page = 20, title = "B1 Chapter One", depth = 2, xpointer = "xp_b1c1" },
            { page = 40, title = "B1 Chapter Two", depth = 2, xpointer = "xp_b1c2" },
            { page = 70, title = "Book Two", depth = 1, xpointer = "xp_b2" },
            { page = 80, title = "B2 Chapter One", depth = 2, xpointer = "xp_b2c1" },
        }
        local ui = makePagedUI(nested, { page = 45, page_count = 100 })
        local range = DocUtils.getCurrentTopLevelRange(ui)
        assert.notNil(range)
        assert.equal(range.chapter_id, 1)
        assert.equal(range.title, "Book One")
        assert.equal(range.start_page, 10)
        assert.equal(range.end_page, 69)

        local flat = DocUtils.getCurrentChapterRange(ui)
        assert.equal(flat.title, "B1 Chapter Two")
        assert.equal(flat.top_level_id, 1)
        assert.equal(flat.top_level_title, "Book One")
        assert.equal(flat.top_level_end_page, 69)
    end),

    test("top-level: last section ends at the page count", function()
        local nested = {
            { page = 10, title = "Book One", depth = 1 },
            { page = 70, title = "Book Two", depth = 1 },
            { page = 80, title = "B2 Chapter One", depth = 2 },
        }
        local ui = makePagedUI(nested, { page = 85, page_count = 100 })
        local range = DocUtils.getCurrentTopLevelRange(ui)
        assert.notNil(range)
        assert.equal(range.title, "Book Two")
        assert.equal(range.start_page, 70)
        assert.equal(range.end_page, 100)
    end),

    test("top-level: nil before the first TOC entry", function()
        local nested = {
            { page = 10, title = "Book One", depth = 1 },
            { page = 20, title = "Chapter One", depth = 2 },
        }
        local ui = makePagedUI(nested, { page = 5 })
        assert.equal(DocUtils.getCurrentTopLevelRange(ui), nil)
    end),

    test("top-level: range by flat index carries its depth-1 section", function()
        local nested = {
            { page = 10, title = "Book One", depth = 1 },
            { page = 20, title = "B1 Chapter One", depth = 2 },
            { page = 70, title = "Book Two", depth = 1 },
        }
        local ui = makePagedUI(nested, { page = 25, page_count = 100 })
        local range = DocUtils.getChapterRangeByIndex(ui, 2)
        assert.notNil(range)
        assert.equal(range.title, "B1 Chapter One")
        assert.equal(range.start_page, 20)
        assert.equal(range.end_page, 69)
        assert.equal(range.top_level_id, 1)
        assert.equal(range.top_level_title, "Book One")
        assert.equal(range.top_level_start_page, 10)
        assert.equal(range.top_level_end_page, 69)
    end),

}

return helper.runTests("chapter context (doc_utils)", tests)
