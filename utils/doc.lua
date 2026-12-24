--- KOReader support helpers: page info, book metadata, identification, and fields.
local koutil = require("util")
local strbuf = require("string.buffer")
local TextUtils = require("utils/text")
local T = require("ffi/util").template
local _ = require("core/gettext")

local M = {}

--- Describe the current selection position as " (Page N - NN%) - chapter".
--- @param ui table KOReader ui object
--- @return string page info fragment, "" when no selection is active
function M.getPageInfo(ui)
  local page_number = nil
  local percentage = 0
  local total_pages = nil
  local chapter_title = nil
  local rolling_percent = nil
  if ui.highlight and ui.highlight.selected_text and ui.highlight.selected_text.pos0 then
    if ui.paging then
      page_number = ui.highlight.selected_text.pos0.page
    else
      -- Reflowable/rolling documents: page numbers are device-dependent, so
      -- prefer a progress percentage sourced from the sidecar/BookList cache.
      page_number = ui.document:getPageFromXPointer(ui.highlight.selected_text.pos0)
      local file = ui.document and ui.document.file
      local ok_booklist, BookList = pcall(require, "ui/widget/booklist")
      if ok_booklist and type(BookList) == "table"
          and type(BookList.getBookInfo) == "function" and file then
        local ok_info, info = pcall(BookList.getBookInfo, file)
        if ok_info and type(info) == "table"
            and type(info.percent_finished) == "number" then
          rolling_percent = info.percent_finished * 100
        end
      end
      if rolling_percent == nil and file then
        local ok_ds, doc_settings = pcall(function()
          return require("docsettings"):open(file)
        end)
        if ok_ds and doc_settings then
          local ok_p, v = pcall(function()
            return doc_settings:readSetting("percent_finished")
          end)
          if ok_p and type(v) == "number" then
            rolling_percent = v * 100
          end
        end
      end
    end

    total_pages = ui.document.info.number_of_pages
    if page_number and total_pages and total_pages ~= 0 then
      percentage = math.floor((page_number / total_pages) * 100 + 0.5)
    end

    if ui.toc and page_number then
      chapter_title = ui.toc:getTocTitleByPage(page_number)
    end
  end

  local page_lbl = _("Page")
  local page_info = ""
  if (not ui or ui.paging) and page_number and total_pages then
    page_info = string.format(" (%s %s - %s%%)", page_lbl, page_number, percentage)
  elseif (not ui or ui.paging) and page_number then
    page_info = string.format(" (%s %s)", page_lbl, page_number)
  elseif rolling_percent ~= nil then
    page_info = string.format(" (%s%%)", math.floor(rolling_percent + 0.5))
  elseif page_number then
    page_info = string.format(" (%s %s)", page_lbl, page_number)
  end

  if chapter_title then
    page_info = page_info .. " - " .. chapter_title
  end

  return page_info
end

--- Read every field of a MultiInputDialog and trim surrounding whitespace.
--- Returns the trimmed values; the dialog's own widgets are not modified.
---@param dialog table A widget exposing getFields()
---@return string[]
function M.trimDialogFields(dialog)
    local fields = dialog:getFields()
    for i = 1, #fields do
        fields[i] = koutil.trim(fields[i])
    end
    return fields
end

--- Normalize record[key] in place (trim) and validate it as a credential or
--- URL. Callers pass their own localized messages so each registry keeps its
--- context-specific wording.
---@param record table
---@param key string Field name to normalize and validate
---@param opts table { required: string, whitespace: string, scheme?: string }
---        Providing `scheme` also enforces an "http(s)://" prefix (for URLs).
---@return boolean ok
---@return string|nil err
function M.validate_credential_field(record, key, opts)
    if type(record[key]) == "string" then
        record[key] = koutil.trim(record[key])
    end
    if type(record[key]) ~= "string" or record[key] == "" then
        return false, opts.required
    end
    if opts.scheme and not record[key]:match("^https?://") then
        return false, opts.scheme
    end
    if record[key]:match("%s") then
        return false, opts.whitespace
    end
    return true
end

local function tocEntryDepth(entry)
  return math.max(1, math.floor(tonumber(entry and entry.depth) or 1))
end

-- One-based index of the last depth-1 entry at or before `index`, or nil
-- when none exists (e.g. a TOC whose first entries are nested).
local function topLevelIndexFor(toc, index)
  local found = nil
  for i = 1, index do
    local entry = toc[i]
    if type(entry) == "table" and type(entry.page) == "number"
        and tocEntryDepth(entry) == 1 then
      found = i
    end
  end
  return found
end

local function buildChapterRange(toc, index, total_pages)
  local entry = toc[index]
  local next_entry = toc[index + 1]
  local end_page
  if next_entry and type(next_entry.page) == "number" then
    end_page = math.max(entry.page, next_entry.page - 1)
  else
    end_page = total_pages or entry.page
  end

  local range = {
    start_page = entry.page,
    end_page = end_page,
    chapter_id = index,
    next_page = next_entry and next_entry.page or nil,
    title = entry.title,
    start_xp = entry.xpointer,
    end_xp = next_entry and next_entry.xpointer or nil,
  }

  -- Top-level (depth-1) section containing this entry. In a bound multi-work
  -- file this may be a constituent volume rather than a chapter heading.
  local top_index = topLevelIndexFor(toc, index)
  if top_index then
    local top_entry = toc[top_index]
    local top_next = nil
    for i = top_index + 1, #toc do
      local candidate = toc[i]
      if type(candidate) == "table" and type(candidate.page) == "number"
          and tocEntryDepth(candidate) == 1 then
        top_next = candidate
        break
      end
    end
    range.top_level_id = top_index
    range.top_level_title = top_entry.title
    range.top_level_start_page = top_entry.page
    range.top_level_start_xp = top_entry.xpointer
    range.top_level_end_page = top_next
        and math.max(top_entry.page, top_next.page - 1)
        or total_pages or top_entry.page
    range.top_level_end_xp = top_next and top_next.xpointer or nil
  end
  return range
end

--[[
  Resolve the TOC chapter range containing the current reading position.

  NOTE on nested TOCs: "chapter" here means the flat TOC entry covering the
  position, which for nested TOCs may be a subsection (depth > 1) rather than
  the top-level chapter. The containing top-level section (if any) is
  reported alongside as top_level_* fields.

  Returns nil when there is no usable TOC or the position is outside it:
    - no ui / document / toc module
    - empty TOC after fillToc()
    - current page lies before the first TOC entry ("outside the TOC")

  On success returns:
    { chapter_id, start_page, end_page, next_page, title, start_xp, end_xp,
      top_level_id, top_level_title, top_level_start_page,
      top_level_end_page, top_level_start_xp, top_level_end_xp }
  where chapter_id is the one-based TOC index and top_level_* are nil when
  no depth-1 entry covers the position.
--]]
--- @param ui table KOReader ui object (ui.document, ui.toc, ui.view, ...)
--- @param page_override number|nil Captured page to resolve instead of live position
--- @return table|nil chapter range, or nil when unresolvable
function M.getCurrentChapterRange(ui, page_override)
  if not ui or not ui.document or not ui.toc then
    return nil
  end
  if not ui.document.info then
    return nil
  end

  -- Make sure the TOC is filled and non-empty.
  local ok = pcall(function() ui.toc:fillToc() end)
  if not ok or type(ui.toc.toc) ~= "table" or #ui.toc.toc == 0 then
    return nil
  end

  local page
  local index
  if type(page_override) == "number" and page_override >= 1 then
    page = page_override
  elseif ui.document.info.has_pages then
    page = ui.view and ui.view.state and ui.view.state.page
  else
    local xp_ok, xp = pcall(function() return ui.document:getXPointer() end)
    if xp_ok and xp then
      local pg_ok, pg = pcall(function() return ui.document:getPageFromXPointer(xp) end)
      if pg_ok and pg then
        page = pg
      end
      local xp_idx_ok, xp_index = pcall(function() return ui.toc:getTocIndexByPage(xp) end)
      if xp_idx_ok and xp_index then
        index = xp_index
      end
    end
  end
  if not page then
    return nil
  end

  -- TOC entry covering the current position (nil when before the first entry).
  if not index then
    local idx_ok, idx = pcall(function() return ui.toc:getTocIndexByPage(page) end)
    if not idx_ok or not idx then
      return nil
    end
    index = idx
  end

  local toc = ui.toc.toc
  local entry = toc[index]
  -- Defensive: also treat an entry starting after our position as "outside
  -- the TOC" (covers implementations returning index 1 for early pages).
  if not entry or not entry.page or entry.page > page then
    return nil
  end

  local ok_total, total_pages = pcall(function() return ui.document:getPageCount() end)
  if not ok_total or not total_pages or total_pages < 1 then
    total_pages = nil
  end
  return buildChapterRange(toc, index, total_pages)
end

--- Resolve the depth-1 TOC section containing the current reading position.
--- The section may be a chapter heading in a single-work document or a
--- constituent volume in a bound multi-work file; callers present it as a
--- top-level section without deciding which.
--- @param ui table KOReader ui object (ui.document, ui.toc, ...)
--- @param page_override number|nil Captured page to resolve instead of live position
--- @return table|nil { chapter_id, start_page, end_page, title, start_xp, end_xp } or nil when unresolvable
function M.getCurrentTopLevelRange(ui, page_override)
  local range = M.getCurrentChapterRange(ui, page_override)
  if not range or not range.top_level_id then
    return nil
  end
  return {
    chapter_id = range.top_level_id,
    start_page = range.top_level_start_page,
    end_page = range.top_level_end_page,
    title = range.top_level_title,
    start_xp = range.top_level_start_xp,
    end_xp = range.top_level_end_xp,
  }
end

--- Resolve a flat TOC entry by its one-based index.
--- @param ui table KOReader ui object (ui.document, ui.toc, ...)
--- @param chapter_index number one-based index from the book outline
--- @return table|nil chapter range
function M.getChapterRangeByIndex(ui, chapter_index)
  if not ui or not ui.document or not ui.toc
      or type(chapter_index) ~= "number"
      or chapter_index < 1 or chapter_index % 1 ~= 0 then
    return nil
  end
  local ok = pcall(function() ui.toc:fillToc() end)
  if not ok or type(ui.toc.toc) ~= "table" then
    return nil
  end
  local toc = ui.toc.toc
  local entry = toc[chapter_index]
  if not entry or type(entry.page) ~= "number" then
    return nil
  end

  local ok_total, total_pages = pcall(function() return ui.document:getPageCount() end)
  if not ok_total or type(total_pages) ~= "number" or total_pages < 1 then
    total_pages = entry.page
  end
  return buildChapterRange(toc, chapter_index, total_pages)
end

--[[
  Best-effort end-of-document xpointer for reflowable documents, so reading
  the final page includes its trailing text. Candidates, first valid one wins:
    1. xpointer of the page after the last (engines may clamp it to the end;
       some return nil for the out-of-range page, which is discarded)
    2. gotoPos beyond the document (clamps to the end) then getXPointer()
  Falls back to the last page's start xpointer (tail loss accepted over a
  wrong range). Every probe is pcall-guarded. Candidates must be non-nil,
  differ from the current xpointer, be in-document and ordered after the
  current position (compareXPointers). The gotoPos probe, which could clamp
  mid-document in a broken engine, must additionally resolve to the last page
  (getPageFromXPointer == page_count) to be trusted.

  There is no API for "the last page's end xpointer": getXPointer() returns
  the current position and getTextFromXPointers requires both endpoints, so
  a nil end does not mean "to the end" here.
--]]
--- @param ui table KOReader ui object (ui.document, ...)
--- @return string|nil end-of-document xpointer, or nil when unresolvable
local function getDocumentEndXPointer(ui)
  -- Defensive: without a page count there is nothing to anchor the end
  -- probes on.
  local ok_count, page_count = pcall(function() return ui.document:getPageCount() end)
  if not ok_count or not page_count or page_count < 1 then
    return nil
  end
  local ok_start, start_xp = pcall(function() return ui.document:getXPointer() end)
  if not ok_start or not start_xp then
    start_xp = nil
  end

  local xp_after_last, xp_after_goto = nil, nil
  pcall(function()
    local xp = ui.document:getPageXPointer(page_count + 1)
    if xp and xp ~= start_xp then
      xp_after_last = xp
    end
  end)
  pcall(function()
    ui.document:gotoPos(2 ^ 30)
    local xp = ui.document:getXPointer()
    if xp and xp ~= start_xp then
      xp_after_goto = xp
    end
  end)
  -- Always restore the view position.
  pcall(function()
    if start_xp then ui.document:gotoXPointer(start_xp) end
  end)

  local function accepted(xp)
    if not xp or xp == start_xp then
      return false
    end
    local ok_valid, valid = pcall(function()
      return ui.document:isXPointerInDocument(xp)
          and (not start_xp or ui.document:compareXPointers(start_xp, xp) == 1)
    end)
    return ok_valid and valid
  end

  -- The page-after-last xpointer, when the engine returns one, marks the
  -- document boundary by construction.
  if accepted(xp_after_last) then
    return xp_after_last
  end
  -- The gotoPos probe must resolve to the last page to prove it reached the
  -- true end (and not some mid-document clamp); when the engine cannot tell
  -- us, trust the in-document + ordered checks above.
  if accepted(xp_after_goto) then
    local ok_page, page = pcall(function() return ui.document:getPageFromXPointer(xp_after_goto) end)
    if not ok_page or not page or page == page_count then
      return xp_after_goto
    end
  end
  local ok_last, last_xp = pcall(function() return ui.document:getPageXPointer(page_count) end)
  return ok_last and last_xp or nil
end

--- Read one numbered page without changing the reader position or selection.
--- @param ui table KOReader ui object
--- @param page number one-based page number
--- @return string|nil page text
--- @return string|nil error
function M.getPageText(ui, page)
  local doc = ui and ui.document
  if not doc or not doc.info or type(page) ~= "number" or page % 1 ~= 0 then
    return nil, "Invalid document or page number."
  end
  local ok_count, page_count = pcall(function() return doc:getPageCount() end)
  if not ok_count or type(page_count) ~= "number" or page < 1 or page > page_count then
    return nil, "Page number is outside this document."
  end

  if doc.info.has_pages then
    local ok_text, page_text = pcall(function()
      return TextUtils.pageTextToString(doc:getPageText(page))
    end)
    if not ok_text then
      return nil, tostring(page_text)
    end
    return page_text or ""
  end

  local saved_xp
  local ok_xp, xp = pcall(function() return doc:getXPointer() end)
  if ok_xp then saved_xp = xp end
  local saved_selection
  if ui.highlight and ui.highlight.selected_text
      and ui.highlight.selected_text.pos0 and ui.highlight.selected_text.pos1 then
    saved_selection = koutil.tableDeepCopy(ui.highlight.selected_text)
  end

  local ok_text, page_text = pcall(function()
    local start_xp = doc:getPageXPointer(page)
    local end_xp
    if page < page_count then
      end_xp = doc:getPageXPointer(page + 1)
    else
      end_xp = getDocumentEndXPointer(ui)
    end
    if not start_xp or not end_xp then
      error("Page text range is unavailable.")
    end
    return doc:getTextFromXPointers(start_xp, end_xp) or ""
  end)

  pcall(function()
    if saved_xp then doc:gotoXPointer(saved_xp) end
  end)
  if saved_selection then
    pcall(function()
      ui.highlight.selected_text = saved_selection
      local pos0, pos1 = saved_selection.pos0, saved_selection.pos1
      if type(pos0) == "string" and type(pos1) == "string" then
        doc:getTextFromXPointers(pos0, pos1, true)
      end
    end)
  end
  if not ok_text then
    return nil, tostring(page_text)
  end
  return TextUtils.pageTextToString(page_text)
end

--[[
  Resolve book metadata through one unified chain that honors user-edited
  (custom) metadata. Missing fields stay nil (no fabrication).
  Returns { title, authors, description, display_title, file }.
--]]
--- @param ui table|nil KOReader ui object
--- @param file string|nil document file path
--- @return table
function M.getBookMeta(ui, file)
    if (not file or file == "") and ui and ui.document and ui.document.file then
        file = ui.document.file
    end
    local meta = {
        title = nil,
        authors = nil,
        description = nil,
        display_title = nil,
        file = file,
    }

    local function norm_authors(value)
        if type(value) == "table" then
            local parts = {}
            for _, v in ipairs(value) do
                if type(v) == "string" and v ~= "" then
                    table.insert(parts, v)
                end
            end
            if #parts > 0 then
                return table.concat(parts, ", ")
            end
            return nil
        elseif type(value) == "string" and value ~= "" then
            return value
        end
        return nil
    end

    local props = nil
    if ui and type(ui.doc_props) == "table" then
        props = ui.doc_props
    end

    if (props == nil) and type(ui) == "table"
        and type(ui.bookinfo) == "table"
        and type(ui.bookinfo.getDocProps) == "function"
        and file then
        local ok, p = pcall(ui.bookinfo.getDocProps, ui.bookinfo, file, nil, true)
        if ok and type(p) == "table" then
            props = p
        end
    end

    if type(props) == "table" then
        if type(props.title) == "string" and props.title ~= "" then
            meta.title = props.title
        end
        local a = norm_authors(props.authors)
        if a then meta.authors = a end
        if type(props.description) == "string" and props.description ~= "" then
            meta.description = props.description
        end
        if type(props.display_title) == "string" and props.display_title ~= "" then
            meta.display_title = props.display_title
        end
    end

    -- Sidecar fallback.
    if (not meta.title or not meta.authors or not meta.description) and file then
        local ok, doc_settings = pcall(function()
            return require("docsettings"):open(file)
        end)
        if ok and doc_settings then
            local ok_child, doc_props = pcall(function()
                return doc_settings:child("doc_props")
            end)
            if ok_child and doc_props then
                if not meta.title then
                    local ok_t, v = pcall(function() return doc_props:readSetting("title") end)
                    if ok_t and type(v) == "string" and v ~= "" then
                        meta.title = v
                    end
                end
                if not meta.authors then
                    local ok_a, v = pcall(function() return doc_props:readSetting("authors") end)
                    if ok_a then
                        local na = norm_authors(v)
                        if na then meta.authors = na end
                    end
                end
                if not meta.description then
                    local ok_d, v = pcall(function() return doc_props:readSetting("description") end)
                    if ok_d and type(v) == "string" and v ~= "" then
                        meta.description = v
                    end
                end
            end
            if not meta.display_title and meta.title then
                meta.display_title = meta.title
            end
        end
    end

    -- Last resort: filename stem as display_title only.
    if not meta.display_title then
        if meta.title then
            meta.display_title = meta.title
        elseif file then
            local ok_name, name = pcall(function()
                return require("apps/filemanager/filemanagerutil").splitFileNameType(file)
            end)
            if ok_name and type(name) == "string" and name ~= "" then
                meta.display_title = name
            end
        end
    end

    return meta
end


--- Build the honest "I'm reading something ..." fragment for a book context,
--- using only metadata that is actually known. Never fabricates title/author.
--- @param book table { title, author, display_title }
--- @return string
function M.describeBook(book)
    book = book or {}
    if book.title and book.author then
        return string.format("titled '%s' by %s", book.title, book.author)
    elseif book.title then
        return string.format("titled '%s'", book.title)
    elseif book.author then
        return string.format("by %s", book.author)
    else
        local note = "whose title/author metadata is unavailable"
        if book.display_title then
            note = note .. " (file name: " .. book.display_title .. ", not the title)"
        end
        return note
    end
end



--- Extract the opening text of a document (first `max_chars` characters).
--- @param ui table KOReader ui object
--- @param max_chars number|nil maximum characters (default 3000)
--- @return string
function M.getOpeningText(ui, max_chars)
    max_chars = max_chars or 3000
    local out = ""
    if not ui or not ui.document or not ui.document.info then
        return out
    end
    if ui.document.info.has_pages then
        local buf = strbuf.new()
        buf:reset()
        local total = ui.document:getPageCount() or 0
        local len = 0
        for page = 1, total do
            if len >= max_chars then break end
            local t = TextUtils.pageTextToString(ui.document:getPageText(page))
            buf:put(t, "\n")
            len = len + #t
            if len >= max_chars then break end
        end
        out = buf:get()
    else
        -- Reflowable documents: read the text by walking forward one character
        -- at a time from the first page, so a document shorter than one screen
        -- still yields its full text, capped at max_chars.
        local saved_xp
        local ok_xp, xp = pcall(function() return ui.document:getXPointer() end)
        if ok_xp then saved_xp = xp end
        local saved_selection
        if ui.highlight and ui.highlight.selected_text
            and ui.highlight.selected_text.pos0 and ui.highlight.selected_text.pos1 then
            saved_selection = koutil.tableDeepCopy(ui.highlight.selected_text)
        end

        local buf = strbuf.new()
        buf:reset()
        local len = 0
        pcall(function()
            local cur = ui.document:getPageXPointer(1)
            while cur and len < max_chars do
                local nxt = ui.document:getNextVisibleChar(cur)
                if not nxt or nxt == cur then break end
                local t = ui.document:getTextFromXPointers(cur, nxt) or ""
                buf:put(t)
                len = len + #t
                cur = nxt
            end
        end)
        pcall(function()
            if saved_xp then ui.document:gotoXPointer(saved_xp) end
        end)
        if saved_selection then
            pcall(function()
                ui.highlight.selected_text = saved_selection
                local pos0, pos1 = saved_selection.pos0, saved_selection.pos1
                if type(pos0) == "string" and type(pos1) == "string" then
                    ui.document:getTextFromXPointers(pos0, pos1, true)
                end
            end)
        end
        out = buf:get()
    end
    if #out > max_chars then
        out = string.sub(out, 1, max_chars)
    end
    return out or ""
end

--- Parse and normalize an "identify this book" model answer. Template-first
--- (::key{value}::), with JSON as a silent fallback; fail-closed on unusable
--- input. Returns nil when no usable title/authors are present.
--- @param raw string|nil
--- @return table|nil { title, authors, description }
--- @return string|nil status
function M.parseIdentifiedBook(raw)
    if type(raw) ~= "string" then
        return nil, "unparseable"
    end

    local function is_placeholder(v)
        return type(v) == "string" and v:match("^<.*>$") ~= nil
    end

    local function normalize(data)
        if type(data) ~= "table" then return nil end
        local title = (type(data.title) == "string" and data.title ~= "") and data.title or nil
        if title and is_placeholder(title) then title = nil end
        local authors = nil
        if type(data.authors) == "table" then
            local parts = {}
            for _, v in ipairs(data.authors) do
                if type(v) == "string" and v ~= "" and not is_placeholder(v) then
                    table.insert(parts, v)
                end
            end
            if #parts > 0 then authors = table.concat(parts, ", ") end
        elseif type(data.authors) == "string" and data.authors ~= "" and not is_placeholder(data.authors) then
            authors = data.authors
        end
        local description = nil
        if type(data.description) == "string" and data.description ~= "" and not is_placeholder(data.description) then
            description = data.description
        elseif type(data.note) == "string" and data.note ~= "" and not is_placeholder(data.note) then
            description = data.note
        end
        if not title and not authors then
            return nil
        end
        return { title = title, authors = authors, description = description }
    end

    local any_structured = false

    -- Template scan first: line-tagged fields anywhere in the reply.
    do
        local title = nil
        local description = nil
        local note_alias = nil
        local author_parts = {}
        local matched = false
        for key, value in (raw or ""):gmatch("::(%a+){(.-)}::") do
            matched = true
            any_structured = true
            local k = string.lower(key)
            local v = koutil.trim(value)
            if v ~= "" and not is_placeholder(v) then
                if k == "title" then
                    title = v
                elseif k == "author" or k == "authors" then
                    for part in v:gmatch("[^;]+") do
                        local name = koutil.trim(part)
                        if name ~= "" and not is_placeholder(name) then
                            table.insert(author_parts, name)
                        end
                    end
                elseif k == "description" then
                    description = v
                elseif k == "note" then
                    note_alias = v
                end
            end
        end
        if description == nil then
            description = note_alias
        end
        if matched and (title or #author_parts > 0) then
            local authors = nil
            if #author_parts > 0 then
                authors = table.concat(author_parts, ", ")
            end
            return { title = title, authors = authors, description = description }, "ok"
        end
    end

    -- JSON fallback: whole then balanced objects.
    local function try_decode(text)
        text = text:match("^%s*(.-)%s*$") or ""
        if text == "" then return nil end
        if text:match("^```") then
            text = text:gsub("^```[%w]*%s*\n?", "")
            text = text:gsub("\n?```%s*$", "")
            text = text:match("^%s*(.-)%s*$") or ""
        end
        if text == "" then return nil end
        local rapidjson = require("rapidjson")
        local ok, data = pcall(rapidjson.decode, text)
        if ok and type(data) == "table" then
            any_structured = true
            return normalize(data)
        end
        local fixed = text:gsub(",(%s*[}%]])", "%1")
        if fixed ~= text then
            local rapidjson2 = require("rapidjson")
            local ok2, data2 = pcall(rapidjson2.decode, fixed)
            if ok2 and type(data2) == "table" then
                any_structured = true
                return normalize(data2)
            end
        end
        return nil
    end

    local res = try_decode(raw)
    if res then
        return res, "ok"
    end
    -- balanced scan
    local text = raw or ""
    local n = #text
    for i = 1, n do
        if text:sub(i, i) == "{" then
            local depth = 0
            local in_str = false
            local esc = false
            local jend = nil
            for j = i, n do
                local c = text:sub(j, j)
                if in_str then
                    if esc then
                        esc = false
                    elseif c == "\\" then
                        esc = true
                    elseif c == "\"" then
                        in_str = false
                    end
                else
                    if c == "\"" then
                        in_str = true
                    elseif c == "{" then
                        depth = depth + 1
                    elseif c == "}" then
                        depth = depth - 1
                        if depth == 0 then
                            jend = j
                            break
                        end
                    end
                end
            end
            if jend then
                local cand = text:sub(i, jend)
                local r = try_decode(cand)
                if r then
                    return r, "ok"
                end
            end
        end
    end

    if any_structured then
        return nil, "no_data"
    end
    return nil, "unparseable"
end


--- Build the identify-book user message by concatenation, keeping the opening
--- excerpt as a single factual block (never substituted into prose).
--- @param instructions string|nil instruction block
--- @param opening string|nil opening text
--- @return string
function M.buildIdentifyUserMessage(instructions, opening)
    instructions = (type(instructions) == "string") and instructions or ""
    opening = (type(opening) == "string") and opening or ""
    return instructions .. "\n\nOpening excerpt:\n" .. opening
end

--- Build the metadata-confirmation dialog text from identified fields.
--- Missing parts are appended as fallbacks or omitted, so no template
--- placeholder can survive into the dialog.
--- @param identified table|nil { title, authors, description }
--- @return string
function M.buildIdentifyConfirmMessage(identified)
    identified = identified or {}
    local head = T(_("Set book metadata?\nTitle: %1\nAuthor: %2"),
        identified.title or _("Unknown Title"),
        identified.authors or _("Unknown Author"))
    local description = identified.description
    if type(description) == "string" and description ~= "" then
        return head .. "\n" .. T(_("Description: %1"), description)
    end
    return head
end




--- Run an identify query with a single corrective retry on unparseable output.
--- @param query_fn function(history) -> (answer, err)
--- @param message_history table[]
--- @param corrective_text string
--- @return table|nil parsed
--- @return string|nil last_answer
--- @return string|nil status
function M.identifyWithRetry(query_fn, message_history, corrective_text)
    message_history = message_history or {}
    local answer, err = query_fn(message_history)
    local parsed, status = M.parseIdentifiedBook(answer)
    if parsed then
        return parsed, answer, "ok"
    end
    if status ~= "unparseable" then
        -- no_data: a retry cannot create knowledge
        if status == nil then status = "no_data" end
        return nil, answer, status
    end
    if err then
        return nil, answer, "unparseable"
    end
    local retry_history = message_history
    table.insert(retry_history, { role = "assistant", content = answer or "" })
    table.insert(retry_history, { role = "user", content = corrective_text or "Reply ONLY with lines in this format:\n::title{...}::\n::author{...}::\n::description{...}::\nNo other text." })
    local answer2, err2 = query_fn(retry_history)
    local parsed2, status2 = M.parseIdentifiedBook(answer2)
    if parsed2 then
        return parsed2, answer2, "ok"
    end
    if status2 then
        return nil, answer2, status2
    end
    return nil, answer2, "unparseable"
end
return M
