--- Tool Executor module for handling tool calls and search API integration
---
--- Centralizes tool execution logic, search API calls, and UI feedback.
--- Provides a clean interface for both stream and non-stream modes.

local logger = require("logger")
local koutil = require("util")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local Font = require("ui/font")
local _ = require("core/gettext")
local T = require("ffi/util").template
local strbuf = require("string.buffer")
local json = require("rapidjson")
local ExtTools = require("core/exttools")
local ASUtils = require("utils/base")
local TextUtils = require("utils/text")
local SearchTools = require("core/search_tools")
local BookTools = require("core/book_tools")
local json_default = ASUtils.json_default

local function appendBookImages(images, result)
    if type(result.images) == "table" and #result.images > 0 then
        for _, image in ipairs(result.images) do
            images[#images + 1] = image
        end
    elseif result.image then
        images[#images + 1] = result.image
    end
end

---- Build the messages_to_append list once a search result is available.
---- Called by Querier after it has executed the search API.
----
---- @param tool_call_result  table   the table returned by parseToolCalls (with __is_tool_call)
---- @param search_result     table[] results from all dispatched tools
---- @return table  list of messages to append to message_history
local function buildToolResultMessages(tool_call_result)

    local raw_assistant = tool_call_result.raw_assistant
    local format = tool_call_result.format
    local results = tool_call_result.tool_results or tool_call_result.search_results or {}

    local activities = strbuf.new()
    for _, result in ipairs(results) do
        if type(result.tool_activity) == "string" and result.tool_activity ~= "" then
            activities:putf("%s\n", result.tool_activity)
        end
    end
    local activity_text = activities:get()
    local msgs = {}
    if format == "anthropic" then
        table.insert(msgs, {
            role    = "assistant",
            content = raw_assistant,
        })
        local contents = {}
        local images = {}
        for _, result in ipairs(results) do
            table.insert(contents, {
                type        = "tool_result",
                tool_use_id = result.tool_call_id,
                content     = result.result,
            })
            appendBookImages(images, result)
        end

        if activity_text ~= "" then
            ASUtils.set_attr(msgs[#msgs], "tool_activity", activity_text)
        end
        local user_msg = {
            role    = "user",
            content = contents,
        }
        if #images > 0 then
            ASUtils.set_attr(user_msg, "book_images", images)
        end
        table.insert(msgs, user_msg)
    elseif format == "gemini" then
        table.insert(msgs, raw_assistant)   -- model turn (role="model", parts=[functionCall…])

        local parts = {}
        local images = {}
        for _, result in ipairs(results) do
            table.insert(parts, {
                    functionResponse = {
                        name     = result.tool_name,
                        id       = result.tool_call_id,
                        response = { result = result.result },
                    },
                })
            appendBookImages(images, result)
        end
        if activity_text ~= "" then
            ASUtils.set_attr(msgs[#msgs], "tool_activity", activity_text)
        end
        local user_msg = { role = "user", parts = parts }
        if #images > 0 then
            ASUtils.set_attr(user_msg, "book_images", images)
        end
        table.insert(msgs, user_msg)

    else  -- "openai"
        table.insert(msgs, raw_assistant)
        local pos = #msgs
        local images = {}
        for _, result in ipairs(results) do
            table.insert(msgs, {
                role         = "tool",
                tool_call_id = result.tool_call_id,
                content      = result.result,
            })
            appendBookImages(images, result)
        end
        if activity_text ~= "" then
            ASUtils.set_attr(msgs[pos], "tool_activity", activity_text)
        end
        if #images > 0 then
            local user_msg = {
                role = "user",
                content = {},
            }
            ASUtils.set_attr(user_msg, "book_images", images)
            ASUtils.set_attr(user_msg, "book_images_only", true)
            table.insert(msgs, user_msg)
        end
    end
    return msgs
end


local ToolExecutor = {}

--- Every selectable "use_websearch" value, in menu order, as owned by the
--- search tool catalog.
ToolExecutor.SEARCH_API_NAMES = SearchTools.MENU_ORDER

--- Build a request-level snapshot of search API credentials.
--- Replaces the old mutable SetSearchAPIConfig pattern: each request reads
--- a fresh snapshot instead of mutating module-level state.
--- @param assistant table Assistant instance
--- @return table snapshot { [api_key] = { api_key=..., base_url=... } }
function ToolExecutor.getSearchConfig(assistant)
    local snapshot = {}
    if not assistant then return snapshot end
    for api, tool in pairs(ExtTools) do
        local c = assistant.config:getProvider(api)
        if c and c.api_key then
            snapshot[api] = {
                api_key = c.api_key,
                base_url = c.base_url and c.base_url:gsub("/+$", "") or nil,
            }
        end
    end
    return snapshot
end

function ToolExecutor.IsExtSearch(key)
    return ExtTools[key] ~= nil and ExtTools[key].is_external == true
end

function ToolExecutor.ToolToText(key)
    local tool = ExtTools[key]
    if not tool then return "" end
    return tool.name
end

local function statusValue(value)
    if type(value) ~= "string" then
        value = tostring(value or "?")
    end
    return (value:gsub("[%c]+", " "):gsub("%s+", " "))
end

--- Describe a tool call briefly for the streaming response status row.
---@param name string Tool name
---@param args table|nil Decoded arguments
---@param book_context table|nil Captured document snapshot
---@return string
function ToolExecutor.getToolStatus(name, args, book_context)
    args = type(args) == "table" and args or {}
    if name == "assistant_web_search" then
        return T(_("Searching the web for: %1 ..."),
            statusValue(args.keywords or args.query))
    elseif name == "search_book" then
        return T(_("Searching the book for: %1 ..."), statusValue(args.query))
    elseif name == "read_page" then
        local page = tonumber(args.page)
        local pages = math.max(1, math.floor(tonumber(args.pages) or 1))
        if page and pages > 1 then
            return T(_("Reading pages %1-%2 ..."), page, page + pages - 1)
        elseif page and book_context and book_context.page_count then
            return T(_("Reading page %1 of %2 ..."), page, book_context.page_count)
        end
        return T(_("Reading page %1 ..."), statusValue(args.page))
    elseif name == "read_chapter" then
        local chapter_id = statusValue(args.chapter_id)
        if args.start_page then
            return T(_("Reading chapter %1 from page %2 ..."),
                chapter_id, statusValue(args.start_page))
        end
        return T(_("Reading chapter %1 ..."), chapter_id)
    elseif name == "get_book_outline" then
        return _("Reading the book outline ...")
    elseif name == "get_book_metadata" then
        return _("Reading local book metadata ...")
    elseif name == "get_chapter_info" then
        return _("Checking chapter information ...")
    elseif name == "get_reading_position" then
        return _("Checking the reading position ...")
    elseif name == "read_book_opening" then
        return _("Reading the opening pages ...")
    end
    return T(_("Running tool: %1 ..."), statusValue(name))
end

local TOOL_ACTIVITY_ICONS = {
    assistant_web_search = "🌐",
    search_book = "⌕",
    read_page = "▤",
    read_chapter = "▤",
    get_book_outline = "☰",
    get_book_metadata = "☰",
    get_chapter_info = "▤",
    get_reading_position = "▤",
    read_book_opening = "▤",
}

--- Describe a completed tool call for the displayed result history.
---@param name string Tool name
---@param args table|nil Decoded arguments
---@param book_context table|nil Captured document snapshot
---@param web_search_mode string|nil Configured search tool key (e.g. "tavilyapi")
---@return string|nil
function ToolExecutor.getToolActivity(name, args, book_context, web_search_mode)
    args = type(args) == "table" and args or {}
    local icon = TOOL_ACTIVITY_ICONS[name]
    if not icon then return nil end

    if name == "assistant_web_search" then
        local keywords = args.keywords or args.query
        if type(keywords) ~= "string" or keywords == "" then return nil end
        local tool_name = ToolExecutor.ToolToText(web_search_mode)
        if tool_name == "" then
            tool_name = _("web search")
        end
        -- @translators Search tool name followed by the search keywords.
        return icon .. " " .. T(_("%1: %2"), tool_name, statusValue(keywords))
    end

    -- Result history only needs the page being read; keep the book's total
    -- page count for the live status row, where it may provide useful context.
    local activity_context = book_context
    if name == "read_page" then
        activity_context = nil
    end
    return icon .. " " .. ToolExecutor.getToolStatus(name, args, activity_context)
end


--- Strip inline HTTP(S) URLs from search results while keeping markdown link labels.
--- @param text string
--- @return string
function ToolExecutor.stripUrls(text)
    if type(text) ~= "string" then
        return text
    end
    text = text:gsub("%[([^%]]+)%](%b())", function(label, paren)
        if paren:match("^%(https?://[^%s]+%)$") then
            return label
        end
    end)
    text = text:gsub("%b()", function(paren)
        if paren:match("^%(https?://[^%s]+%)$") then
            return ""
        end
    end)
    return (text:gsub("https?://[%w%%%-%.%?%&%=%/%~_#:;+,@!$%'*]+", ""))
end

--- Execute a web search using the configured search service.
---
--- Handles UI feedback (keyword search indicator) internally.
---
--- @param keywords           string  search query keywords
--- @param ws_mode            string  "serpapi" | "tavilyapi"
--- @param handler            table   BaseHandler instance with search methods
--- @param tool_round         integer  Notice for the number of rounds the tool called
--- @param config             table|nil  Request-level credential snapshot from getSearchConfig
--- @param opts               table|nil  { show_progress = boolean, trap_widget = widget|nil }
---        trap_widget (e.g. the querier's tool-call log box) is handed to the
---        search request as its cancellable widget instead of a fresh popup;
---        fetchJSON closes it, so the caller re-shows as needed
--- @return boolean success
--- @return string|nil result
function ToolExecutor.executeWebSearch(keywords, ws_mode, handler, tool_round, config, opts)
    if not keywords or #keywords == 0 then
        return false, _("Search keywords are empty.")
    end

    -- A caller-supplied trap widget (stream dialog has none; the non-stream
    -- tool-call log box) already shows the search line. Without one, the
    -- non-stream path gets its own keyword popup as progress indicator.
    local keywordmsg
    local own_keywordmsg = false
    if type(opts) == "table" and type(opts.trap_widget) == "table" then
        keywordmsg = opts.trap_widget
    elseif not (type(opts) == "table" and opts.show_progress == false) then
        UIManager:close(handler:resetTrapWidget())
        keywordmsg = InfoMessage:new({
            face = Font:getFace("smallinfofont"),
            icon = "appbar.search",
            text = TextUtils.bold_format(
                T("<b>%1</b>\n\n<b>🌐 </b>%2", T(_("Searching with %1 ... [%2]"), ToolExecutor.ToolToText(ws_mode), tool_round), keywords)
            ),
        })
        UIManager:show(keywordmsg)
        own_keywordmsg = true
    end

    -- Execute search API based on mode
    local search_ok, search_result
    local API = ExtTools[ws_mode]
    if not API then
        if own_keywordmsg then UIManager:close(keywordmsg) end
        return false, "Unknown web-search mode: " .. tostring(ws_mode)
    end
    search_ok, search_result = API:SearchKeywords(keywords, keywordmsg, config and config[ws_mode])
    if search_ok and type(search_result) == "string" then
        search_result = ToolExecutor.stripUrls(search_result)
    end

    -- A borrowed trap widget is closed by fetchJSON inside SearchKeywords.
    if own_keywordmsg then UIManager:close(keywordmsg) end
    return search_ok, search_result
end

-- ---------------------------------------------------------------------------
-- Public interface: buildRawAssistantForToolCall
-- ---------------------------------------------------------------------------

--- Build a raw_assistant structure for a tool call.
--- This factory method ensures all providers format tool calls consistently.
---
--- @param tool_calls    table  The search tool_call_array
--- @param format        string  "openai" | "anthropic" | "gemini"
--- @param contents      table|nil   table contains "content", "reasoning_content"
--- @return boolean ok
--- @return table|string raw_assistant structure ready for buildToolResultMessages
function ToolExecutor.buildRawAssistantForToolCall(tool_calls, format, contents)
    format = format or "openai"
    
    if format == "anthropic" then
        -- Anthropic expects content_blocks array
        local ret = {}
        if contents and contents.reasoning_content then
            local tc = { type = "thinking", thinking = contents.reasoning_content, }
            if contents.signature then
                tc.signature = contents.signature
            end
            table.insert(ret, tc)
        end
        for _, tc in ipairs(tool_calls) do
            local id, name, args, err = ToolExecutor.extractToolCall(tc)
            if err then
                return false, err
            end
            table.insert(ret, {
                type  = "tool_use",
                id    = id,
                name  = name,
                input = args,
            })
        end
        return true, ret
    elseif format == "gemini" then
        -- Gemini expects a model turn (role="model"). When the streaming
        -- parser preserved the raw parts (thought signatures, server-side
        -- toolCall/toolResponse parts), replay them unchanged.
        if contents and type(contents.raw_parts) == "table" and #contents.raw_parts > 0 then
            return true, { role = "model", parts = contents.raw_parts }
        end
        local parts = {}
        for _, tc in ipairs(tool_calls) do
            local id, name, args, err = ToolExecutor.extractToolCall(tc)
            if err then
                return false, err
            end
            table.insert(parts, {
                functionCall = {
                    name = name,
                    id = id,
                    args = args,
                },
            })
        end
        -- For parallel function calls only the first part carries the
        -- thoughtSignature; duplicating it across parts is invalid.
        if contents and contents.signature and #parts > 0 then
            parts[1].thoughtSignature = contents.signature
        end
        return true, { role  = "model", parts = parts, }
    else  -- "openai" (and compatible: groq, openrouter, deepseek, mistral, etc.)
        local raw_tool_calls = {}
        for _, tc in ipairs(tool_calls) do
            local id, name, args, err = ToolExecutor.extractToolCall(tc)
            if err then
                return false, err
            end
            local raw_arguments = tc.arguments
                or (type(tc["function"]) == "table" and tc["function"].arguments)
            table.insert(raw_tool_calls, {
                id = id,
                type = "function",
                ["function"] = {
                    name = name,
                    arguments = type(raw_arguments) == "string"
                        and raw_arguments or json.encode(args),
                },
            })
        end
        local raw = {
            role       = "assistant",
            content    = contents and contents.content,
            tool_calls = raw_tool_calls,
        }
        if contents and contents.reasoning_key and contents.reasoning_content then
            raw[contents.reasoning_key] = contents.reasoning_content
        end
        return true, raw
    end
end


--- Build tool result messages for a tool call.
--- Returns the wire-format messages to append; the caller decides when to
--- commit them to the canonical history (transactional tool loop).
---
--- @param tool_call_result   table   tool call descriptor with keywords, raw_assistant, format
--- @return table|nil messages
--- @return string|nil error
function ToolExecutor.buildToolResultMessages(tool_call_result)
    if not tool_call_result then
        return nil, "Invalid tool_call_result structure"
    end

    local tool_msgs = buildToolResultMessages(tool_call_result)
    if not tool_msgs then
        return nil, "Failed to build tool result messages"
    end

    return tool_msgs, nil
end

--- Normalize one tool call from OpenAI, Anthropic, or Gemini.
---@param tool_call table Provider-specific tool call
---@return string|nil id Tool call id
---@return string|nil name Tool name
---@return table|nil args Decoded arguments
---@return string|nil error
function ToolExecutor.extractToolCall(tool_call)
    if type(tool_call) ~= "table" then
        return nil, nil, nil, _("Tool call is not an object.")
    end
    local id = tool_call.tool_call_id or tool_call.id
    local name = tool_call.name
    local args

    if type(tool_call.args) == "table" then
        args = tool_call.args
    elseif type(tool_call.input) == "table" then
        args = tool_call.input
    elseif type(tool_call.arguments) == "string" then
        local ok, decoded = pcall(json.decode, tool_call.arguments)
        if ok and type(decoded) == "table" then
            args = decoded
        end
    elseif type(tool_call["function"]) == "table" then
        local fn = tool_call["function"]
        name = name or fn.name
        if type(fn.arguments) == "table" then
            args = fn.arguments
        elseif type(fn.arguments) == "string" then
            local ok, decoded = pcall(json.decode, fn.arguments)
            if ok and type(decoded) == "table" then
                args = decoded
            end
        end
    end

    if type(id) ~= "string" or id == "" then
        return nil, name, nil, _("Tool call did not include id.")
    end
    if type(name) ~= "string" or name == "" then
        return id, nil, nil, _("Tool call did not include a name.")
    end
    if type(args) ~= "table" then
        return id, name, nil, _("Tool call arguments are invalid.")
    end
    return id, name, args, nil
end

--- Extract keywords from the legacy web-search tool arguments.
---@param tool_call table Provider-specific tool call
---@return string|nil id Tool call id
---@return string|nil keywords Search keywords
---@return string|nil error
function ToolExecutor.extractKeywords(tool_call)
    local id, name, args, err = ToolExecutor.extractToolCall(tool_call)
    if err then return nil, nil, err end
    local keywords = args.keywords or args.query
    if type(keywords) == "table" and #keywords > 0 then
        keywords = keywords[1]
    end
    if type(keywords) ~= "string" or keywords == "" then
        return nil, nil, _("Tool call did not include search keywords.")
    end
    return id, keywords, nil
end

--- Get the handler format based on handler name.
---
--- @param handler_name string  name of the handler (anthropic, gemini, openai, etc.)
--- @return string format  "anthropic" | "gemini" | "openai"
function ToolExecutor.getHandlerFormat(handler_name)
    if handler_name == "anthropic" then
        return "anthropic"
    elseif handler_name == "gemini" then
        return "gemini"
    elseif handler_name == "responses" then
        -- Responses API uses OpenAI-format messages internally for tool-call loop
        return "openai"
    else
        -- openai / groq / openrouter / deepseek / mistral / etc.
        return "openai"
    end
end

-- ---------------------------------------------------------------------------
-- Tool-call parsing helpers
-- ---------------------------------------------------------------------------

--- Parse a LLM response and extract tool call details. (for NON-STREAM response)
---
--- @param responseData table decoded JSON body
--- @param format string "openai" | "anthropic" | "gemini" | "responses"
--- @return table|nil parsed { tool_calls=table|nil, raw_assistant=table|nil, content=string|nil, reasoning=string|nil }
--- @return string|nil err
function ToolExecutor.parseToolCallsResponse(responseData, format)
    if format == "anthropic" then
        local content_blocks = responseData.content
        if type(content_blocks) ~= "table" then
            local errmsg = koutil.tableGetValue(responseData, "error", "message")
                        or "Anthropic stage-1: missing content array"
            return nil, errmsg
        end

        local text_block
        local reasoning_parts = {}
        local toolcall_blocks = {}
        for bdx, block in ipairs(content_blocks) do
            if type(block) == "table" then
                if block.type == "text" then
                    text_block = block
                elseif block.type == "thinking" then
                    local thinking = koutil.tableGetValue(block, "thinking")
                    if type(thinking) == "string" and thinking ~= "" then
                        table.insert(reasoning_parts, thinking)
                    end
                    local text = koutil.tableGetValue(block, "text")
                    if type(text) == "string" and text ~= "" then
                        table.insert(reasoning_parts, text)
                    end
                end
                if block.type == "tool_use" and type(block.input) == "table" then
                    table.insert(toolcall_blocks, block)
                end
            end
        end
        local reasoning = #reasoning_parts > 0 and table.concat(reasoning_parts, "\n") or nil
        if text_block and #toolcall_blocks == 0 then
            local direct = text_block and text_block.text or nil
            return { content = direct, reasoning = reasoning }, nil
        end
        return { tool_calls = toolcall_blocks, raw_assistant = content_blocks, reasoning = reasoning }, nil

    elseif format == "gemini" then
        local model_content = koutil.tableGetValue(responseData, "candidates", 1, "content")
        if not model_content then
            local err_msg = koutil.tableGetValue(responseData, "error", "message")
                         or koutil.tableGetValue(responseData, "message")
                         or "Gemini: missing content"
            logger.warn("Gemini parse, responseData:", select(2, pcall(json.encode, responseData)):sub(1, 200))
            return nil, err_msg
        end
        local tool_calls = {}
        local reasoning_parts = {}
        local text_part
        for pdx, part in ipairs(model_content.parts) do
            if type(part) == "table" then
                if part.functionCall then 
                    local fn_call   = part.functionCall 
                    table.insert(tool_calls, {
                        tool_call_id = fn_call.id or fn_call.name,
                        name = fn_call.name,
                        args = fn_call.args
                    })
                end
                if part.text then
                    if json_default(koutil.tableGetValue(part, "thought")) then
                        if part.text ~= "" then table.insert(reasoning_parts, part.text) end
                    else
                        text_part = part
                    end
                end
            end
        end
        local reasoning = #reasoning_parts > 0 and table.concat(reasoning_parts, "\n") or nil

        if #tool_calls == 0 then
            local direct = text_part and text_part.text or nil
            return { raw_assistant = model_content, content = direct, reasoning = reasoning }, nil
        end
        return { tool_calls = tool_calls, raw_assistant = model_content, reasoning = reasoning }, nil

    elseif format == "responses" then
        -- OpenAI Responses API format: parse response.output array
        local output_items = responseData.output
        if type(output_items) ~= "table" then
            local err_msg = koutil.tableGetValue(responseData, "error", "message")
                         or "Responses API stage-1: missing output array"
            return nil, err_msg
        end

        local tool_calls = {}
        local text_parts = {}
        local reasoning_parts = {}
        for idx, item in ipairs(output_items) do
            if type(item) == "table" then
                if item.type == "function_call" then
                    table.insert(tool_calls, {
                        tool_call_id = item.call_id,
                        name         = item.name,
                        arguments    = item.arguments or "{}",
                    })
                elseif item.type == "message" then
                    local content = item.content
                    if type(content) == "table" then
                        for jdx, block in ipairs(content) do
                            if type(block) == "table" then
                                local btype = block.type
                                if (btype == "output_text" or btype == "text") and block.text then
                                    table.insert(text_parts, block.text)
                                end
                            end
                        end
                    elseif type(content) == "string" then
                        table.insert(text_parts, content)
                    end
                elseif item.type == "reasoning" then
                    -- Reasoning text arrives in several shapes across proxies:
                    -- a plain string or an array of strings/blocks in "summary",
                    -- a plain string in "text", or reasoning_text/summary_text
                    -- blocks nested under "content".
                    local summary = koutil.tableGetValue(item, "summary")
                    if type(summary) == "string" and summary ~= "" then
                        table.insert(reasoning_parts, summary)
                    elseif type(summary) == "table" then
                        for sdx, entry in ipairs(summary) do
                            if type(entry) == "string" and entry ~= "" then
                                table.insert(reasoning_parts, entry)
                            elseif type(entry) == "table" then
                                local entry_text = koutil.tableGetValue(entry, "text")
                                if type(entry_text) == "string" and entry_text ~= "" then
                                    table.insert(reasoning_parts, entry_text)
                                end
                            end
                        end
                    end
                    local text = koutil.tableGetValue(item, "text")
                    if type(text) == "string" and text ~= "" then
                        table.insert(reasoning_parts, text)
                    end
                    local content = koutil.tableGetValue(item, "content")
                    if type(content) == "table" then
                        for cdx, block in ipairs(content) do
                            if type(block) == "table" then
                                local btype = block.type
                                local btext = block.text
                                if type(btext) == "string" and btext ~= ""
                                    and (btype == "reasoning_text" or btype == "summary_text") then
                                    table.insert(reasoning_parts, btext)
                                end
                            end
                        end
                    end
                end
            end
        end

        -- Build a raw_assistant in OpenAI format for tool-call loop compatibility
        local raw_text = #text_parts > 0 and table.concat(text_parts, "\n\n") or nil
        local reasoning = #reasoning_parts > 0 and table.concat(reasoning_parts, "\n") or nil
        if #tool_calls == 0 then
            return { content = raw_text, reasoning = reasoning }, nil
        end

        -- Build raw_assistant in OpenAI format
        local raw_tool_calls = {}
        for tdx, tc in ipairs(tool_calls) do
            table.insert(raw_tool_calls, {
                id        = tc.tool_call_id,
                type      = "function",
                ["function"] = {
                    name      = tc.name,
                    arguments = tc.arguments,
                },
            })
        end
        local raw_assistant = {
            role       = "assistant",
            content    = raw_text,
            tool_calls = raw_tool_calls,
        }
        return { tool_calls = tool_calls, raw_assistant = raw_assistant, reasoning = reasoning }, nil

    else  -- "openai" (default — shared by groq / openrouter / deepseek / mistral / etc.)
        local assistant_message = koutil.tableGetValue(responseData, "choices", 1, "message")
        if not assistant_message then
            local err_msg = koutil.tableGetValue(responseData, "error", "message")
                         or koutil.tableGetValue(responseData, "message")
                         or "OpenAI stage-1: no message in response"
            logger.warn("parse, responseData:", select(2, pcall(json.encode, responseData)):sub(1, 200))
            return nil, err_msg
        end
        local reasoning_parts = {}
        for rdx, key in ipairs({ "reasoning_content", "reasoning", "reasoning_details" }) do
            local val = json_default(koutil.tableGetValue(assistant_message, key))
            if type(val) == "string" and val ~= "" then
                table.insert(reasoning_parts, val)
            elseif type(val) == "table" then
                for tdx, field in ipairs({ "content", "text", "summary" }) do
                    local text = koutil.tableGetValue(val, field)
                    if type(text) == "string" and text ~= "" then
                        table.insert(reasoning_parts, text)
                    end
                end
            end
        end
        for key, val in pairs(assistant_message) do
            if type(key) == "string" and key:sub(1, 6) == "reason"
                and type(val) == "string" and val ~= ""
                and key ~= "reasoning_content" and key ~= "reasoning" and key ~= "reasoning_details" then
                table.insert(reasoning_parts, val)
            end
        end
        local reasoning = #reasoning_parts > 0 and table.concat(reasoning_parts, "\n") or nil
        local raw_calls = json_default(assistant_message.tool_calls)
        if not raw_calls then
            local direct = json_default(assistant_message.content)
            return { content = direct, reasoning = reasoning }, nil
        end

        local tool_calls = {}
        for tdx, tc in ipairs(raw_calls) do
            local arguments_str = koutil.tableGetValue(tc, "function", "arguments") or "{}"
            table.insert(tool_calls, {
                tool_call_id = tc.id,
                name = koutil.tableGetValue(tc, "function", "name"),
                arguments = arguments_str,
            })
        end

        return { tool_calls = tool_calls, raw_assistant = assistant_message, reasoning = reasoning }, nil
    end
end

-- ---------------------------------------------------------------------------
-- Tool definition builders
-- ---------------------------------------------------------------------------

--- Build the web_search tool definition in the format required by a given platform.
---
--- format = "openai"     → OpenAI function calling shape
--- format = "anthropic"  → Anthropic tool shape
--- format = "gemini"     → Gemini function_declarations shape
---
--- @param format string  "openai" | "anthropic" | "gemini"
--- @return table tool definition
function ToolExecutor.buildExternalSearchToolDef(format)
    local param_schema = {
        type = "object",
        properties = {
            keywords = {
                type = "string",
                description = "Concise search query keywords extracted from the user's question",
            },
        },
        required = { "keywords" },
    }
    local description = [[Search the web for up-to-date information. 
Use this when the user's question requires current or recent information. 
Return exactly one concise search query string.]]

    if format == "anthropic" then
        return {
            name         = "assistant_web_search",
            description  = description,
            input_schema = param_schema,
        }
    elseif format == "gemini" then
        return {
            function_declarations = {
                {
                    name        = "assistant_web_search",
                    description = description,
                    parameters  = param_schema,
                },
            },
        }
    elseif format == "responses" then
        return {
            type        = "function",
            name        = "assistant_web_search",
            description = description,
            parameters  = param_schema,
        }
    else  -- "openai"
        return {
            type = "function",
            ["function"] = {
                name        = "assistant_web_search",
                description = description,
                parameters  = param_schema,
            },
        }
    end
end

--- Build all function tools enabled for one request.
---@param format string Provider wire format
---@param ws_mode string|nil Selected web-search mode
---@param include_book_tools boolean Whether this request authorized book access
---@return table[]|nil tool definitions
function ToolExecutor.buildToolDefinitions(format, ws_mode, include_book_tools)
    local definitions = {}
    if ToolExecutor.IsExtSearch(ws_mode) then
        local external = ToolExecutor.buildExternalSearchToolDef(format)
        if format == "gemini" then
            for _, declaration in ipairs(external.function_declarations or {}) do
                definitions[#definitions + 1] = declaration
            end
        else
            definitions[#definitions + 1] = external
        end
    end
    if include_book_tools then
        local book_definitions = BookTools.buildDefinitions(format)
        for _, definition in ipairs(book_definitions) do
            definitions[#definitions + 1] = definition
        end
    end
    if #definitions == 0 then return nil end
    if format == "gemini" then
        return { { function_declarations = definitions } }
    end
    return definitions
end

local function copyMessage(message)
    local copy = {}
    for key, value in pairs(message) do
        copy[key] = value
    end
    return copy
end

local function openAIImagePart(image)
    return {
        type = "image_url",
        image_url = {
            url = "data:" .. image.media_type .. ";base64," .. image.data,
        },
    }
end

--- Convert an internal book-image message to OpenAI chat content.
---@param message table Internal message
---@return table message Provider-ready message
function ToolExecutor.toOpenAIMessage(message)
    local images = ASUtils.get_attr(message, "book_images")
    if type(images) ~= "table" or #images == 0 then
        return message
    end
    local converted = copyMessage(message)
    local content = {}
    if type(message.content) == "string" and message.content ~= "" then
        content[#content + 1] = { type = "text", text = message.content }
    end
    for _, image in ipairs(images) do
        if type(image) == "table" and image.media_type and image.data then
            if image.label then
                content[#content + 1] = {
                    type = "text",
                    text = "Page image: " .. image.label,
                }
            end
            content[#content + 1] = openAIImagePart(image)
        end
    end
    converted.content = content
    return converted
end

--- Convert an internal book-image message to Anthropic content blocks.
---@param message table Internal message
---@return table content Anthropic content blocks
function ToolExecutor.toAnthropicContent(message)
    local content = message.content
    local images = ASUtils.get_attr(message, "book_images")
    if type(images) ~= "table" or #images == 0 then
        return content
    end
    local blocks = {}
    if type(content) == "string" and content ~= "" then
        blocks[#blocks + 1] = { type = "text", text = content }
    elseif type(content) == "table" then
        for _, block in ipairs(content) do
            blocks[#blocks + 1] = block
        end
    end
    for _, image in ipairs(images) do
        if type(image) == "table" and image.media_type and image.data then
            if image.label then
                blocks[#blocks + 1] = {
                    type = "text",
                    text = "Page image: " .. image.label,
                }
            end
            blocks[#blocks + 1] = {
                type = "image",
                source = {
                    type = "base64",
                    media_type = image.media_type,
                    data = image.data,
                },
            }
        end
    end
    return blocks
end

--- Convert an internal book-image message to Gemini inline image parts.
---@param message table Internal message
---@return table[] parts Gemini content parts
function ToolExecutor.toGeminiParts(message)
    local parts = {}
    if type(message.parts) == "table" then
        for _, part in ipairs(message.parts) do
            parts[#parts + 1] = part
        end
    elseif type(message.content) == "string" and message.content ~= "" then
        parts[#parts + 1] = { text = message.content }
    end
    local images = ASUtils.get_attr(message, "book_images")
    if type(images) == "table" then
        for _, image in ipairs(images) do
            if type(image) == "table" and image.media_type and image.data then
                if image.label then
                    parts[#parts + 1] = { text = "Page image: " .. image.label }
                end
                parts[#parts + 1] = {
                    inlineData = {
                        mimeType = image.media_type,
                        data = image.data,
                    },
                }
            end
        end
    end
    return parts
end

--- Convert an internal book-image message to Responses API input content.
---@param message table Internal message
---@return table|nil content Responses content blocks, nil when no image is present
function ToolExecutor.toResponsesContent(message)
    local images = ASUtils.get_attr(message, "book_images")
    if type(images) ~= "table" or #images == 0 then return nil end
    local content = {}
    if type(message.content) == "string" and message.content ~= "" then
        content[#content + 1] = { type = "input_text", text = message.content }
    end
    for _, image in ipairs(images) do
        if type(image) == "table" and image.media_type and image.data then
            if image.label then
                content[#content + 1] = {
                    type = "input_text",
                    text = "Page image: " .. image.label,
                }
            end
            content[#content + 1] = {
                type = "input_image",
                image_url = "data:" .. image.media_type .. ";base64," .. image.data,
            }
        end
    end
    return content
end

return ToolExecutor
