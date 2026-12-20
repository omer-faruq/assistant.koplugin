local BaseHandler = require("api_handlers.base")
local NetUtils = require("utils/net")
local TextUtils = require("utils/text")
local json = require("rapidjson")
local koutil = require("util")
local logger = require("logger")
local ToolExecutor = require("core/tool_executor")
local UIManager = require("ui/uimanager")
local _ = require("core/gettext")
local InfoMessage = require("ui/widget/infomessage")

-- Socket/HTTP modules for custom stream transformation
local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local socket = require("socket")
local socket_url = require("socket.url")
local ffi = require("ffi")
local ffiutil = require("ffi/util")
local strbuf = require("string.buffer")

-- Lifecycle / metadata events that carry no content to emit.  They are matched
-- by key lookup rather than an ever-growing `elseif ev_type == "..."` chain.
-- Side-effectful events (deltas, completed, tool-call accumulation, web_search
-- lifecycle) are intentionally excluded and handled explicitly below.
local NOOP_TYPES = {
    ["response.output_text.done"]              = true,
    ["response.created"]                       = true,
    ["response.in_progress"]                   = true,
    ["response.content_part.added"]            = true,
    ["response.content_part.done"]             = true,
    ["response.reasoning_text.done"]           = true,
    ["response.reasoning_summary_part.added"]  = true,
    ["response.reasoning_summary_text.done"]   = true,
    ["response.reasoning_summary_part.done"]   = true,
    ["response.output_item.done"]              = true,
    ["response.output_text.annotation.added"]  = true,
    ["response.output_text.annotation.updated"]= true,
}

--- OpenAI Responses API handler.
--- Supports the /v1/responses endpoint with built-in web_search,
--- file_search, and function-calling tools.
---
--- Configuration key prefix: "responses" (e.g. responses_openai)
local ResponsesHandler = BaseHandler:new({
    name = "responses",
    can_fetch_models = true,
    has_builtin_websearch = true,
})

ResponsesHandler.SupportedOptions = {
    ["temperature"]          = true,
    ["top_p"]                = true,
    ["max_output_tokens"]    = true,
    ["max_tokens"]           = true,
    ["reasoning"]            = true,
    ["reasoning_effort"]     = true,
    ["store"]                = true,
}

function ResponsesHandler:SyncOptions(querier, overlay)
    BaseHandler.SyncOptions(self, querier, overlay)
    self.responses_url = self.base_url .. "/responses"
end

--- Connection test: minimal Responses API request with the static echo
--- instruction. Whitelisted additional_parameters ride along, so the request
--- carries the same reasoning options a real query would send.
function ResponsesHandler:Test()
    local body = {
        model = self.model,
        input = self.TEST_PROMPT,
        max_output_tokens = self.TEST_MAX_OUTPUT_TOKENS,
    }
    self:mergeSupportedOptions(body)
    local headers = {
        ["Content-Type"]  = "application/json",
        ["Authorization"] = "Bearer " .. self.api_key,
    }
    return self:testRequest(self.base_url .. "/responses", headers, body, function(data)
        local parsed = ToolExecutor.parseToolCallsResponse(data, "responses")
        local reasoning = type(parsed) == "table" and parsed.reasoning or nil
        local top = koutil.tableGetValue(data, "output_text")
        if type(top) == "string" and top ~= "" then
            return top, reasoning
        end
        if type(parsed) == "table" then return parsed.content, parsed.reasoning end
        return nil
    end)
end

function ResponsesHandler:FetchModels()
    -- Use the standard /v1/models endpoint (same as Chat Completions)
    local model_url = self.base_url .. "/models"
    local infomsg = InfoMessage:new{
        text = TextUtils.bold_format(_("<b>Fetching models...</b>")),
    }
    UIManager:show(infomsg)
    local models, err = NetUtils.fetchJSON(model_url, {
        ["Content-Type"]  = "application/json",
        ["Authorization"] = "Bearer " .. self.api_key,
    }, infomsg)

    if err then return nil, err end
    if models and models.data then
        local model_list = models.data
        table.sort(model_list, function(a, b)
            return a.id < b.id
        end)
        return model_list, nil
    end
    return nil, _("Failed to fetch models")
end

-- ---------------------------------------------------------------------------
-- Error extraction inherits BaseHandler:extractErrorMessage
-- (error.message > flat error > bare message). Only OpenAI overrides it.
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- Message conversion: OpenAI-format message_history → Responses API input
-- ---------------------------------------------------------------------------

--- Convert OpenAI-format message_history to Responses API input items + instructions.
--- The internal message_history uses standard OpenAI roles (system/user/assistant/tool).
--- We convert:
---   system    → instructions string (concatenated)
---   user      → { role = "user", content = "..." }
---   assistant (no tool_calls) → { role = "assistant", content = "..." }
---   assistant (with tool_calls) → { type = "function_call", call_id, name, arguments }
---   tool      → { type = "function_call_output", call_id, output }
--- @param messages table  OpenAI-format message_history
--- @return table input_items
--- @return string|nil instructions
local function convertMessagesToInput(messages)
    local input_items = {}
    local instructions_parts = {}

    for _, msg in ipairs(messages) do
        if msg.role == "system" then
            table.insert(instructions_parts, msg.content)
        elseif msg.role == "user" then
            table.insert(input_items, {
                role    = "user",
                content = msg.content,
            })
        elseif msg.role == "assistant" then
            if msg.tool_calls and #msg.tool_calls > 0 then
                -- Convert each tool call to a function_call input item
                for _, tc in ipairs(msg.tool_calls) do
                    local call_id = tc.id
                    local fn_name = tc.name or (tc["function"] and tc["function"].name)
                    local fn_args = tc.arguments or (tc["function"] and tc["function"].arguments) or "{}"
                    table.insert(input_items, {
                        type      = "function_call",
                        call_id   = call_id,
                        name      = fn_name,
                        arguments = fn_args,
                    })
                end
            elseif msg.content and #msg.content > 0 then
                table.insert(input_items, {
                    role    = "assistant",
                    content = msg.content,
                })
            end
            -- Assistant messages with no content and no tool_calls are skipped
        elseif msg.role == "tool" then
            table.insert(input_items, {
                type    = "function_call_output",
                call_id = msg.tool_call_id,
                output  = msg.content or "",
            })
        else
            -- Fallback: treat as user message
            local content = msg.content
            if not content and msg.parts then
                -- Gemini-format message from augmented history; extract text
                local parts = {}
                for _, p in ipairs(msg.parts) do
                    if p.text then table.insert(parts, p.text) end
                    if p.functionResponse then
                        table.insert(input_items, {
                            type    = "function_call_output",
                            call_id = p.functionResponse.id or p.functionResponse.name,
                            output  = p.functionResponse.response and p.functionResponse.response.result or "",
                        })
                    end
                end
                if #parts > 0 then
                    content = table.concat(parts, "\n")
                end
            end
            if content and #content > 0 then
                table.insert(input_items, {
                    role    = "user",
                    content = content,
                })
            end
        end
    end

    local instructions = #instructions_parts > 0 and table.concat(instructions_parts, "\n\n") or nil
    return input_items, instructions
end

-- ---------------------------------------------------------------------------
-- Request body builder
-- ---------------------------------------------------------------------------

--- Build a JSON request body for the OpenAI Responses API.
--- @param messages  table   message history (OpenAI format)
--- @param query_option table query options
--- @param tools     table|nil  tool definitions
--- @return table requestBody
function ResponsesHandler:buildRequestBody(messages, query_option, tools)
    local input_items, instructions = convertMessagesToInput(messages)

    local body = {
        model = self.model,
        input = input_items,
    }

    if instructions then
        body.instructions = instructions
    end

    -- Apply additional_parameters (SupportedOptions filter)
    self:mergeSupportedOptions(body)

    -- Tools configuration
    if tools then
        body.tools = tools
        body.tool_choice = "auto"
    end

    if query_option.use_stream_mode then
        body.stream = true
    end

    return body
end

-- ---------------------------------------------------------------------------

function ResponsesHandler:query(message_history, query_option)

    local headers = {
        ["Content-Type"]  = "application/json",
        ["Authorization"] = "Bearer " .. self.api_key,
    }

    local ws_mode = query_option.use_websearch or "none"
    local tools

    -- Build tool definitions based on web search mode
    if ws_mode == "builtin" then
        -- Responses API native web_search tool — no external search needed
        tools = { { type = "web_search" } }
    elseif ToolExecutor.IsExtSearch(ws_mode) then
        -- External search via function calling — Responses API flattened format
        tools = { self:buildExternalSearchToolDef("responses") }
    end

    local body = self:buildRequestBody(message_history, query_option, tools)

    -- -----------------------------------------------------------------------
    -- STREAM path: return background function
    -- -----------------------------------------------------------------------
    if query_option.use_stream_mode then
        local requestBody = json.encode(body)
        headers["Accept"] = "text/event-stream"
        return self:backgroundRequest(self.responses_url, headers, requestBody)
    end

    -- -----------------------------------------------------------------------
    -- NON-STREAM path
    -- -----------------------------------------------------------------------
    local requestBody = json.encode(body)
    local decoded, err = self:runNonStreamRequest(self.responses_url, headers, requestBody, {
        default_error = function(code, response)
            return BaseHandler.prefixHttpCode(code, "Error: " .. tostring(self.model) .. "\n" .. self.responses_url .. "\n- " .. tostring(code or "unknown") .. " - " .. tostring(response))
        end,
    })
    if err then
        return nil, err
    end

    -- Check for API-level error (HTTP 4xx/5xx with JSON error body)
    local api_err = self:extractErrorMessage(decoded)
    if api_err then
        logger.warn(self.name, "API error:", api_err)
        return nil, api_err
    end

    -- Check for missing output (graceful fallback for unexpected response shape)
    if type(decoded.output) ~= "table" then
        logger.warn(self.name, "missing 'output' array in response")
        return nil, "Unexpected API response: missing output"
    end

    -- Delegate text / reasoning / tool-call extraction to the unified base method
    return self:parseToolCalls(decoded, "responses")
end

return ResponsesHandler
