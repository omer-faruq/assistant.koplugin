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
local McpClient = require("core/mcp_client")
local DeepSeekSearch = require("core/deepseek_search")
local ASUtils = require("utils/base")
local NetUtils = require("utils/net")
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

--- Map the selected web-search mode to its server record: an MCP server
--- record, or a built-in provider record (DeepSeek Search).
--- Returns nil for "none"/"builtin" or when the record is missing.
--- @param assistant table|nil Assistant instance
--- @param ws_mode string|nil "use_websearch" value
--- @return table|nil server
function ToolExecutor.getSearchConfig(assistant, ws_mode)
    if not assistant or not assistant.config then
        return nil
    end
    if SearchTools.isNativeId(ws_mode) then
        local record = assistant.config:getProvider(ws_mode)
        if type(record) == "table" and type(record.api_key) == "string"
            and record.api_key ~= "" then
            return record
        end
        return nil
    end
    if not SearchTools.isMcpId(ws_mode) then
        return nil
    end
    local record = assistant.config:getProvider(ws_mode)
    if type(record) ~= "table" or type(record.url) ~= "string" or record.url == "" then
        return nil
    end
    return record
end

--- Check whether a "use_websearch" value names an external search backend
--- (an MCP server or a built-in provider).
--- @param key any
--- @return boolean
function ToolExecutor.IsMcpSearch(key)
    return SearchTools.isMcpId(key) or SearchTools.isNativeId(key)
end

--- Human-readable label for a "use_websearch" mode value.
--- @param key string|nil The mode value
--- @param assistant table|nil Assistant instance (resolves search server names)
--- @return string
function ToolExecutor.ToolToText(key, assistant)
    if key == nil or key == SearchTools.NONE then
        return _("None")
    end
    if key == SearchTools.BUILTIN then
        return _("Model Built-In")
    end
    if SearchTools.isMcpId(key) or SearchTools.isNativeId(key) then
        local record = assistant and assistant.config and assistant.config:getProvider(key)
        if SearchTools.isNativeId(key) then
            if type(record) == "table" and type(record.display_name) == "string"
                and record.display_name ~= "" then
                return record.display_name
            end
            local provider = SearchTools.NATIVE_PROVIDERS[SearchTools.nativeName(key)]
            if provider then
                return provider.display_name
            end
            return _("None")
        end
        if type(record) == "table" and type(record.url) == "string" and record.url ~= "" then
            return SearchTools.displayNameFor(record, key)
        end
        return _("None")
    end
    return ""
end

local function statusValue(value)
    if type(value) ~= "string" then
        value = tostring(value or "?")
    end
    return (value:gsub("[%c]+", " "):gsub("%s+", " "))
end

-- MCP call logs show only the longest string among the tool's arguments
-- as sent, without its parameter name: external servers name their
-- subject argument arbitrarily (`query`, `params.q`, a URL, …), and the
-- longest value is the readable subject of the call in every shape --
-- search queries and extract URLs alike. The status row, by contrast,
-- shows only the tool name (see getToolStatus). Credential-like values
-- never become candidates, and the winner is capped for display.
local ARG_TEXT_MAX = 80

local function isSensitiveArgKey(key)
    local k = tostring(key):lower()
    return k == "key"
        or k:find("apikey", 1, true) ~= nil
        or k:find("api_key", 1, true) ~= nil
        or k:find("api-key", 1, true) ~= nil
        or k:find("access_key", 1, true) ~= nil
        or k:find("private_key", 1, true) ~= nil
        or k:find("token", 1, true) ~= nil
        or k:find("secret", 1, true) ~= nil
        or k:find("password", 1, true) ~= nil
        or k:find("passwd", 1, true) ~= nil
        or k:find("credential", 1, true) ~= nil
        or k:find("authorization", 1, true) ~= nil
end

local function utf8Length(text)
    local length = 0
    for i = 1, #text do
        local byte = text:byte(i)
        if byte < 128 or byte >= 192 then length = length + 1 end
    end
    return length
end

local function longestArgText(value, depth, best)
    if depth > 3 or json_default(value) == nil then return best end
    if type(value) == "string" then
        local text = statusValue(value)
        local length = utf8Length(text)
        if text ~= "" and length > (best and best.length or 0) then
            return { text = text, length = length }
        end
        return best
    end
    if type(value) ~= "table" then return best end
    if value[1] ~= nil then
        for i = 1, #value do
            best = longestArgText(value[i], depth + 1, best)
        end
        return best
    end
    local keys = {}
    for key in pairs(value) do
        keys[#keys + 1] = key
    end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    for i = 1, #keys do
        if not isSensitiveArgKey(keys[i]) then
            best = longestArgText(value[keys[i]], depth + 1, best)
        end
    end
    return best
end

local function mcpArgSummary(args)
    local best = longestArgText(args, 0, nil)
    if not best then return nil end
    if #best.text > ARG_TEXT_MAX then
        return TextUtils.truncateToHeadUtf8Safe(best.text, ARG_TEXT_MAX) .. "…"
    end
    return best.text
end

--- Describe a tool call briefly for the streaming response status row.
---@param name string Tool name
---@param args table|nil Decoded arguments
---@param book_context table|nil Captured document snapshot
---@param mcp_tool table|nil Selected MCP tool descriptor (when it is a web tool)
---@return string
function ToolExecutor.getToolStatus(name, args, book_context, mcp_tool)
    args = type(args) == "table" and args or {}
    if type(mcp_tool) == "table" then
        -- Status row: tool name only. Arguments belong in the call log
        -- (getToolActivity), which keeps the row readable at a glance.
        return statusValue(mcp_tool.title or mcp_tool.exposed_name or name)
    end
    if name == "search_book" then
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
        return _("Reading the opening pages of the book ...")
    end
    return T(_("Running tool: %1 ..."), statusValue(name))
end

local TOOL_ACTIVITY_ICONS = {
    search_book = "⌕",
    read_page = "▤",
    read_chapter = "§",
    get_book_outline = "☰",
    get_book_metadata = "⚙",
    get_chapter_info = "¶",
    get_reading_position = "◎",
    read_book_opening = "▥",
}

--- Describe a completed tool call for the displayed result history.
---@param name string Tool name
---@param args table|nil Decoded arguments
---@param book_context table|nil Captured document snapshot
---@param web_search_mode string|nil Configured search mode
---@param mcp_tool table|nil Selected MCP tool descriptor (when it is a web tool)
---@return string|nil
function ToolExecutor.getToolActivity(name, args, book_context, web_search_mode, mcp_tool)
    args = type(args) == "table" and args or {}
    if type(mcp_tool) == "table" then
        local label = statusValue(mcp_tool.title or mcp_tool.exposed_name or name)
        local summary = mcpArgSummary(args)
        if summary then
            return "🌐 " .. label .. ": " .. summary
        end
        return "🌐 " .. label
    end
    local icon = TOOL_ACTIVITY_ICONS[name]
    if not icon then return nil end

    -- Result history only needs the page being read; keep the book's total
    -- page count for the live status row, where it may provide useful context.
    local activity_context = book_context
    if name == "read_page" then
        activity_context = nil
    end
    return icon .. " " .. ToolExecutor.getToolStatus(name, args, activity_context)
end

--- Short label for an MCP tool (title, exposed name, or original name).
---@param tool table|nil Selected tool descriptor
---@return string
function ToolExecutor.mcpToolLabel(tool)
    if type(tool) ~= "table" then return _("MCP") end
    local label = tool.title or tool.exposed_name or tool.original_name
    return type(label) == "string" and label ~= "" and label or _("MCP")
end

--- Call one selected MCP tool and flatten its result to text.
--- Tool-level errors (isError) are returned as text so the model can react;
--- transport/protocol failures return false + error.
---@param session table MCP session from getMcpSession
---@param exposed_name string Tool name as exposed to the model
---@param args table|nil Decoded tool arguments
---@param opts table|nil { show_progress = boolean, trap_widget = widget|nil }
---@return boolean ok
---@return string result_or_error
function ToolExecutor.executeMcpTool(session, exposed_name, args, opts)
    opts = type(opts) == "table" and opts or {}
    local tool = session and session.tool_map and session.tool_map[exposed_name]
    if not tool then
        return false, "Unknown web-search tool: " .. tostring(exposed_name)
    end

    local trap_widget = opts.trap_widget
    local own_trap = false
    if type(trap_widget) ~= "table" and opts.show_progress ~= false then
        trap_widget = InfoMessage:new({
            face = Font:getFace("smallinfofont"),
            icon = "appbar.search",
            text = TextUtils.bold_format(
                T("<b>🌐 </b>%1", T(_("Calling %1 ..."), ToolExecutor.mcpToolLabel(tool)))
            ),
        })
        UIManager:show(trap_widget)
        own_trap = true
    end

    local result, err = session.client:callTool(tool.original_name,
        ToolExecutor.filterMcpArgs(tool, args), trap_widget)
    if own_trap then
        UIManager:close(trap_widget)
    end
    if not result then
        return false, err or "Web search failed."
    end
    local text = McpClient.resultText(result)
    return true, text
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
        for index, tc in ipairs(tool_calls) do
            -- Lenient on malformed calls (missing id/name, invalid arguments):
            -- the caller turns the error into a tool result the model can
            -- correct instead of aborting the whole query here.
            local id, name, args = ToolExecutor.extractToolCall(tc)
            table.insert(ret, {
                type  = "tool_use",
                id    = id or ("call_synthetic_raw_" .. index),
                name  = name or "",
                input = args or {},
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
        for index, tc in ipairs(tool_calls) do
            local id, name, args = ToolExecutor.extractToolCall(tc)
            table.insert(parts, {
                functionCall = {
                    name = name or "",
                    id = id or ("call_synthetic_raw_" .. index),
                    args = args or {},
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
        for index, tc in ipairs(tool_calls) do
            local id, name, args, err = ToolExecutor.extractToolCall(tc)
            local raw_arguments = type(tc) == "table" and (tc.arguments
                or (type(tc["function"]) == "table" and tc["function"].arguments))
            table.insert(raw_tool_calls, {
                id = id or ("call_synthetic_raw_" .. index),
                type = "function",
                ["function"] = {
                    name = name or "",
                    -- Keep the model's raw string only when it decoded cleanly;
                    -- a malformed string would make the provider reject the
                    -- follow-up request carrying this replayed call.
                    arguments = not err and type(raw_arguments) == "string"
                        and raw_arguments or json.encode(args or {}),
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

local synthetic_call_counter = 0

--- Normalize one tool call from OpenAI, Anthropic, or Gemini.
--- Malformed calls still return a usable id/name/args triple plus an error:
--- a missing id is synthesized (and remembered on the call table so the
--- replayed assistant turn and its tool result pair up), and invalid
--- arguments come back as an empty table, so callers can answer with an
--- error tool result the model can correct instead of aborting the query.
---@param tool_call table Provider-specific tool call
---@return string|nil id Tool call id
---@return string|nil name Tool name
---@return table args Decoded arguments (empty when invalid)
---@return string|nil error
function ToolExecutor.extractToolCall(tool_call)
    if type(tool_call) ~= "table" then
        return nil, nil, {}, _("Tool call is not an object.")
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
        synthetic_call_counter = synthetic_call_counter + 1
        id = "call_synthetic_" .. tostring(synthetic_call_counter)
        tool_call.tool_call_id = id
    end
    if type(name) ~= "string" or name == "" then
        return id, nil, type(args) == "table" and args or {}, _("Tool call did not include a name.")
    end
    if type(args) ~= "table" then
        return id, name, {}, _("Tool call arguments are invalid.")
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
-- MCP tool selection, schema cleaning, session cache
-- ---------------------------------------------------------------------------

ToolExecutor.CODE_CANCELLED = NetUtils.HANDLERCODE.CODE_CANCELLED

local MCP_SELECT_INCLUDE = { "search", "fetch", "extract", "scrape", "parse", "web" }
local MCP_SELECT_EXCLUDE = { "research", "agent", "interact", "monitor", "crawl", "batch", "check", "map" }
local MCP_MAX_TOOLS = 8
local MCP_MAX_DESCRIPTION = 500

local function nameContainsAny(name, keywords)
    for i = 1, #keywords do
        if name:find(keywords[i], 1, true) then return true end
    end
    return false
end

local function sanitizeToolName(name, used)
    local clean = tostring(name):gsub("[^%w_%-]", "_")
    clean = TextUtils.truncateToHeadUtf8Safe(clean, 63)
    if clean == "" or clean:match("^[^%a_]") then
        clean = ("mcp_" .. clean):sub(1, 63)
    end
    local candidate = clean
    if used[candidate] or BookTools.isTool(candidate) then
        candidate = ("mcp_" .. clean):sub(1, 63)
    end
    local suffix = 2
    while used[candidate] or BookTools.isTool(candidate) do
        candidate = clean:sub(1, 55) .. "_" .. tostring(suffix)
        suffix = suffix + 1
    end
    return candidate
end

--- Select and normalize MCP tools to expose to the LLM.
---
--- With an allowlist only the named tools are selected (exact remote names;
--- this overrides the default filter). Otherwise the safe web-search set is
--- chosen: non-destructive, read-only-or-unset tools whose name matches a
--- search/fetch/parse keyword and does not match an async/heavy keyword.
--- @param tools table[]|nil Raw tools from tools/list
--- @param allowlist string[]|nil Optional configured tool-name allowlist
--- @return table[] selected descriptors { exposed_name, original_name, title, description, input_schema }
function ToolExecutor.selectMcpTools(tools, allowlist)
    local allow
    if type(allowlist) == "table" and #allowlist > 0 then
        allow = {}
        for i = 1, #allowlist do
            if type(allowlist[i]) == "string" and allowlist[i] ~= "" then
                allow[allowlist[i]] = true
            end
        end
    end
    local selected = {}
    local used = {}
    if type(tools) ~= "table" then return selected end

    for i = 1, #tools do
        local tool = tools[i]
        if #selected >= MCP_MAX_TOOLS then break end
        if type(tool) == "table" and type(tool.name) == "string" and tool.name ~= "" then
            local include
            local annotations = type(tool.annotations) == "table" and tool.annotations or {}
            if allow then
                include = allow[tool.name] == true
            else
                local lname = tool.name:lower()
                include = json_default(annotations.destructiveHint, false) ~= true
                    and json_default(annotations.readOnlyHint, true) == true
                    and nameContainsAny(lname, MCP_SELECT_INCLUDE)
                    and not nameContainsAny(lname, MCP_SELECT_EXCLUDE)
            end
            if include then
                local exposed = sanitizeToolName(tool.name, used)
                used[exposed] = true
                local description = json_default(tool.description, "")
                if type(description) ~= "string" then
                    description = tostring(description)
                end
                description = TextUtils.truncateToHeadUtf8Safe(description, MCP_MAX_DESCRIPTION)
                local title = json_default(tool.title)
                if type(title) ~= "string" or title == "" then
                    title = json_default(koutil.tableGetValue(annotations, "title"))
                end
                local schema = json_default(tool.inputSchema)
                if type(schema) ~= "table" then
                    schema = { type = "object", properties = {} }
                end
                selected[#selected + 1] = {
                    exposed_name = exposed,
                    original_name = tool.name,
                    title = type(title) == "string" and title ~= "" and title or nil,
                    description = description,
                    input_schema = schema,
                }
            end
        end
    end
    return selected
end

local function lookupRef(ref, root)
    if type(ref) ~= "string" or type(root) ~= "table" then return nil end
    local name = ref:match("^#/$defs/(.+)$") or ref:match("^#/definitions/(.+)$")
    if not name then return nil end
    name = name:gsub("~1", "/"):gsub("~0", "~")
    local defs = root["$defs"] or root.definitions
    if type(defs) ~= "table" then return nil end
    return defs[name]
end

local function listContains(list, value)
    for i = 1, #list do
        if list[i] == value then return true end
    end
    return false
end

-- Merge one schema member into `merged` (allOf semantics): properties merge
-- per-key, required unions without duplicates, other keys take the first value.
local function mergeSchemaMember(merged, member, root)
    if type(member) ~= "table" then return end
    if member["$ref"] ~= nil then
        member = lookupRef(member["$ref"], root)
        if type(member) ~= "table" then return end
    end
    for key, value in pairs(member) do
        if key == "properties" and type(value) == "table" then
            if type(merged.properties) ~= "table" then merged.properties = {} end
            for prop_name, prop_schema in pairs(value) do
                merged.properties[prop_name] = prop_schema
            end
        elseif key == "required" and type(value) == "table" then
            if type(merged.required) ~= "table" then merged.required = {} end
            for i = 1, #value do
                if type(value[i]) == "string" and not listContains(merged.required, value[i]) then
                    merged.required[#merged.required + 1] = value[i]
                end
            end
        elseif merged[key] == nil then
            merged[key] = value
        end
    end
end

local function cleanSchemaNode(node, format, root, depth)
    if type(node) ~= "table" then return nil end
    depth = depth or 0
    if depth > 16 then return nil end
    root = root or node

    local nullable = false
    local source = node

    -- Resolve a local $ref against the root schema's $defs/definitions.
    if node["$ref"] ~= nil then
        local target = lookupRef(node["$ref"], root)
        if type(target) ~= "table" then return nil end
        source = {}
        for k, v in pairs(target) do source[k] = v end
        for k, v in pairs(node) do
            if k ~= "$ref" then source[k] = v end
        end
    end

    -- Merge allOf composition into one flat object schema.
    if type(source.allOf) == "table" then
        local merged = {}
        for i = 1, #source.allOf do
            mergeSchemaMember(merged, source.allOf[i], root)
        end
        local own = {}
        for k, v in pairs(source) do
            if k ~= "allOf" then own[k] = v end
        end
        mergeSchemaMember(merged, own, root)
        source = merged
    end

    -- Flatten a nullable union such as anyOf:[T, {"type":"null"}] into T.
    -- Multi-variant unions keep only the first non-null variant (lossy but
    -- the only shape every provider accepts).
    local union = source.anyOf or source.oneOf
    if type(union) == "table" then
        local variant
        for i = 1, #union do
            local item = union[i]
            if type(item) == "table" then
                if item.type == "null" then
                    nullable = true
                elseif not variant then
                    variant = item
                end
            end
        end
        local flattened = {}
        for k, v in pairs(source) do
            if k ~= "anyOf" and k ~= "oneOf" then flattened[k] = v end
        end
        if variant then
            for k, v in pairs(variant) do
                if flattened[k] == nil then flattened[k] = v end
            end
        end
        source = flattened
    end

    local out = {}
    local node_type = source.type
    if type(node_type) == "table" then
        local first
        for i = 1, #node_type do
            local t = node_type[i]
            if t == "null" then
                nullable = true
            elseif type(t) == "string" and not first then
                first = t
            end
        end
        node_type = first
    end
    if type(node_type) == "string" and node_type ~= "" and node_type ~= "null" then
        out.type = node_type
    end
    if source.nullable == true then nullable = true end
    if nullable and format == "gemini" then
        out.nullable = true
    end

    if type(source.description) == "string" then
        out.description = source.description
    end

    if type(source.enum) == "table" then
        local enum = {}
        for i = 1, #source.enum do
            local value = source.enum[i]
            if value ~= nil and value ~= json.null then
                -- Gemini Schema.enum is string-typed and rejects empty strings.
                if format ~= "gemini" or (type(value) == "string" and value ~= "") then
                    enum[#enum + 1] = value
                end
            end
        end
        if #enum > 0 then out.enum = enum end
    end

    if source.default ~= nil and source.default ~= json.null and format ~= "gemini" then
        out.default = koutil.tableDeepCopy(source.default)
    end

    if type(source.items) == "table" then
        local item_schema = source.items
        -- Tuple form: keep only the first item schema.
        if type(item_schema[1]) == "table" then
            item_schema = item_schema[1]
        end
        local items = cleanSchemaNode(item_schema, format, root, depth + 1)
        if items then out.items = items end
    end

    local cleaned_properties
    if type(source.properties) == "table" then
        local properties = {}
        for name, prop in pairs(source.properties) do
            if type(name) == "string" and type(prop) == "table" then
                local cleaned = cleanSchemaNode(prop, format, root, depth + 1)
                if cleaned then properties[name] = cleaned end
            end
        end
        -- Omit an empty properties map at any depth: Gemini rejects empty
        -- OBJECT properties, and other providers accept their absence.
        if next(properties) ~= nil then
            cleaned_properties = properties
            out.properties = properties
            -- Constrain generation to the declared properties; a schema-valued
            -- or explicitly open additionalProperties keeps its meaning.
            if format ~= "gemini" and source.additionalProperties ~= true
                and type(source.additionalProperties) ~= "table" then
                out.additionalProperties = false
            end
        end
    end

    if type(source.required) == "table" then
        local required = {}
        for i = 1, #source.required do
            local name = source.required[i]
            -- Drop required entries whose property schema was dropped.
            if type(name) == "string" and cleaned_properties and cleaned_properties[name] ~= nil then
                required[#required + 1] = name
            end
        end
        if #required > 0 then out.required = required end
    end

    local numeric_keys = { "minimum", "maximum", "minItems", "maxItems", "minLength", "maxLength" }
    for i = 1, #numeric_keys do
        local key = numeric_keys[i]
        if type(source[key]) == "number" then
            out[key] = source[key]
        end
    end

    if format ~= "gemini" then
        if type(source.pattern) == "string" then out.pattern = source.pattern end
        if type(source.format) == "string" then out.format = source.format end
    end

    if not out.type and out.properties then
        out.type = "object"
    end
    return out
end

--- Clean a JSON Schema for provider tool definitions. Drops keywords rejected
--- by provider APIs, flattens nullable unions, and for Gemini emits its
--- stricter subset (no pattern/format/default, nullable instead of null unions).
--- @param schema table|nil Raw MCP inputSchema
--- @param format string "openai"|"anthropic"|"gemini"|"responses"
--- @return table cleaned schema
function ToolExecutor.cleanMcpSchema(schema, format)
    local root = type(schema) == "table" and schema or {}
    local cleaned = cleanSchemaNode(root, format, root, 0)
    return cleaned or { type = "object", properties = {} }
end

local function pruneArgs(value, schema)
    if type(value) ~= "table" or type(schema) ~= "table" then return value end
    if type(schema.properties) == "table" and value[1] == nil then
        local out = {}
        for key, item in pairs(value) do
            local prop = type(key) == "string" and schema.properties[key] or nil
            if prop ~= nil and json_default(item) ~= nil then
                out[key] = pruneArgs(item, prop)
            end
        end
        return out
    end
    if schema.type == "array" and type(schema.items) == "table" and #value > 0 then
        local out = {}
        for i = 1, #value do
            out[i] = pruneArgs(value[i], schema.items)
        end
        return out
    end
    return value
end

--- Drop arguments the tool's inputSchema does not declare, plus JSON nulls.
--- Models occasionally hallucinate hundreds of extra fields (e.g. a
--- `topic_*` field per word); strict servers reject the whole call, so
--- only declared properties are forwarded.
---@param tool table|nil Selected MCP tool descriptor
---@param args table|nil Model-supplied arguments
---@return table filtered arguments
function ToolExecutor.filterMcpArgs(tool, args)
    if type(args) ~= "table" then return {} end
    if type(tool) ~= "table" then return args end
    local raw = tool.input_schema
    if type(raw) == "table" and raw.additionalProperties == true then
        return args
    end
    if type(raw) == "table" and type(raw.additionalProperties) == "table" then
        return args
    end
    return pruneArgs(args, ToolExecutor.cleanMcpSchema(raw, "openai"))
end

--- Build the provider-specific tool definition for one selected MCP tool.
--- @param tool table Descriptor from selectMcpTools
--- @param format string "openai"|"anthropic"|"gemini"|"responses"
--- @return table definition
function ToolExecutor.buildMcpToolDefinition(tool, format)
    local schema = ToolExecutor.cleanMcpSchema(tool.input_schema, format)
    if schema.type == nil then schema.type = "object" end
    if format ~= "gemini" and schema.properties == nil then schema.properties = {} end
    local description = tool.description or ""
    if format == "anthropic" then
        return {
            name = tool.exposed_name,
            description = description,
            input_schema = schema,
        }
    elseif format == "gemini" then
        local definition = {
            name = tool.exposed_name,
            description = description,
        }
        -- Gemini rejects OBJECT schemas with an empty properties map.
        if type(schema.properties) == "table" and next(schema.properties) ~= nil then
            definition.parameters = schema
        end
        return definition
    elseif format == "responses" then
        return {
            type = "function",
            name = tool.exposed_name,
            description = description,
            parameters = schema,
        }
    end
    return {
        type = "function",
        ["function"] = {
            name = tool.exposed_name,
            description = description,
            parameters = schema,
        },
    }
end

--- Build all function tools enabled for one request.
---@param format string Provider wire format
---@param include_book_tools boolean Whether this request authorized book access
---@param mcp_tools table[]|nil Selected MCP tool descriptors for this request
---@return table[]|nil tool definitions
function ToolExecutor.buildToolDefinitions(format, include_book_tools, mcp_tools)
    local definitions = {}
    if type(mcp_tools) == "table" then
        for i = 1, #mcp_tools do
            local tool = mcp_tools[i]
            if type(tool) == "table" and tool.exposed_name then
                definitions[#definitions + 1] = ToolExecutor.buildMcpToolDefinition(tool, format)
            end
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

local function buildToolMap(tools)
    local map = {}
    for i = 1, #tools do
        map[tools[i].exposed_name] = tools[i]
    end
    return map
end

-- Persisted tool-list cache: loading tools from settings lets a fresh
-- session skip the network handshake entirely until a tool is actually
-- called. Keyed by serverCacheKey, so any URL/header/allowlist change
-- invalidates it; there is no TTL (the server set is small and fixed).
local function loadCachedTools(assistant, server_id, key)
    local settings = assistant and assistant.settings
    if not settings or not settings.readSetting then return nil end
    local raw = settings:readSetting(SearchTools.toolCacheKey(server_id))
    if type(raw) ~= "string" or raw == "" then return nil end
    local ok, decoded = pcall(json.decode, raw)
    if not ok or type(decoded) ~= "table" or decoded.key ~= key
        or type(decoded.tools) ~= "table" then
        return nil
    end
    for i = 1, #decoded.tools do
        local tool = decoded.tools[i]
        if type(tool) ~= "table" or type(tool.exposed_name) ~= "string"
            or type(tool.original_name) ~= "string" then
            return nil
        end
    end
    return decoded.tools
end

local function persistCachedTools(session)
    local settings = session.assistant and session.assistant.settings
    if not settings or not settings.saveSetting then return end
    local ok, encoded = pcall(json.encode, {
        key = session.cache_key,
        tools = session.tools,
    })
    if not ok or type(encoded) ~= "string" or #encoded > 256 * 1024 then
        return
    end
    settings:saveSetting(SearchTools.toolCacheKey(session.id), encoded)
end

local function serverCacheKey(record)
    if record.kind then
        return "native:" .. tostring(record.kind) .. "\0" .. tostring(record.base_url or "")
    end
    local ok_h, h = pcall(json.encode, type(record.headers) == "table" and record.headers or {})
    local ok_t, t = pcall(json.encode, type(record.tools) == "table" and record.tools or {})
    return tostring(record.url) .. "\0" .. (ok_h and h or "") .. "\0" .. (ok_t and t or "")
end

--- Get (or create) the cached search session for a server id.
--- The session carries the client (session id, server info) and the selected
--- tools; it is invalidated when the server record changes. Built-in
--- providers use the same session shape with a DeepSeekSearch client.
--- @param assistant table|nil Assistant instance
--- @param server_id string Search server id ("mcp:<n>" or "native:<name>")
--- @return table|nil session
function ToolExecutor.getMcpSession(assistant, server_id)
    if not assistant or not ToolExecutor.IsMcpSearch(server_id) then return nil end
    local record = ToolExecutor.getSearchConfig(assistant, server_id)
    local cache = assistant._mcp_sessions
    if not record then
        if type(cache) == "table" then cache[server_id] = nil end
        return nil
    end
    local key = serverCacheKey(record)
    if type(cache) == "table" and type(cache[server_id]) == "table"
        and cache[server_id].key == key then
        return cache[server_id].session
    end
    local client
    if record.kind then
        client = DeepSeekSearch:new{
            api_key = record.api_key,
            base_url = record.base_url,
        }
    else
        client = McpClient:new{
            url = record.url,
            headers = record.headers,
        }
    end
    local session = {
        id = server_id,
        server = record,
        assistant = assistant,
        cache_key = key,
        from_cache = false,
        label = SearchTools.displayNameFor(record, server_id),
        client = client,
    }
    local cached = loadCachedTools(assistant, server_id, key)
    if cached then
        session.tools = cached
        session.tool_map = buildToolMap(cached)
        session.from_cache = true
    end
    if type(cache) ~= "table" then
        cache = {}
        assistant._mcp_sessions = cache
    end
    cache[server_id] = { key = key, session = session }
    return session
end

--- Load and select the remote tools for a session (once).
--- By default a dismissable "Connecting to <server> ..." message is shown
--- while the handshake runs; callers that already have a progress surface
--- (stream dialog status row, tool-call log box) pass it as opts.trap_widget
--- with show_progress=false instead of getting a separate popup.
--- @param session table Session from getMcpSession
--- @param opts table|nil { trap_widget = widget|nil, show_progress = boolean|nil }
--- @return table[]|nil tools Selected tool descriptors
--- @return string|nil err
function ToolExecutor.loadMcpTools(session, opts)
    if type(session.tools) == "table" then
        return session.tools
    end
    opts = type(opts) == "table" and opts or {}
    local trap = opts.trap_widget
    local own_trap = false
    if type(trap) ~= "table" and opts.show_progress ~= false then
        trap = InfoMessage:new({
            face = Font:getFace("smallinfofont"),
            text = "🌐 " .. T(_("Connecting to %1 ..."), session.label),
        })
        UIManager:show(trap)
        own_trap = true
    end
    local raw_tools, err = session.client:listTools(trap)
    if own_trap then
        UIManager:close(trap)
    end
    if not raw_tools then
        return nil, err
    end
    local tools = ToolExecutor.selectMcpTools(raw_tools, session.server.tools)
    session.tools = tools
    session.tool_map = buildToolMap(tools)
    persistCachedTools(session)
    return tools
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
