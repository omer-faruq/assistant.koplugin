local BaseHandler = require("api_handlers.base")
local NetUtils = require("utils/net")
local TextUtils = require("utils/text")
local json = require("rapidjson")
local md5 = require("ffi/sha2").md5
local koutil = require("util")
local ToolExecutor = require("core/tool_executor")
local UIManager = require("ui/uimanager")
local _ = require("core/gettext")
local InfoMessage = require("ui/widget/infomessage")

local OpenAIHandler = BaseHandler:new({
    name = "openai",
    can_fetch_models = true,
})

-- Parameters whitelisted for pass-through into /chat/completions request body.
-- Each entry denotes the handler will forward it from additional_parameters without
-- transformation (see buildRequestBody).  All values are injected as-is.
--
-- Source annotations below help identify platform/model-specific options so
-- future maintainers don't accidentally remove or blindly duplicate them.
OpenAIHandler.SupportedOptions = {
    -- ---- common OpenAI-compatible sampling ----
    -- These are widely implemented, but individual providers/models may impose
    -- different ranges or reject them for reasoning models.
    ["temperature"]             = true,   -- common sampling parameter
    ["top_p"]                   = true,   -- common nucleus-sampling parameter
    ["max_completion_tokens"]   = true,   -- newer OpenAI/Groq-style completion limit
    ["max_tokens"]              = true,   -- legacy completion limit; still widely supported

    -- ---- provider-specific extensions ----
    ["search_settings"]         = true,   -- Groq web-search settings; not an OpenAI standard field
    ["reasoning_format"]        = true,   -- Groq: raw/parsed/hidden reasoning output format
    ["reasoning_effort"]        = true,   -- OpenAI, OpenRouter, Groq, DeepSeek; supported values are model-specific
    ["reasoning"]               = true,   -- OpenAI/OpenRouter-style reasoning object, e.g. { effort = "..." }

    -- ---- reasoning/thinking controls (non-standard, model-dependent) ----
    ["thinking"]                = true,   -- DeepSeek: { type = "disabled" } or { type = "enabled" }
    ["thinking_budget"]         = true,   -- SiliconFlow, Alibaba/Qwen, and other reasoning-model APIs; max CoT tokens
    ["enable_thinking"]         = true,   -- SiliconFlow, Alibaba/Qwen, and other APIs; toggles thinking mode
    ["think"]                   = true,   -- Ollama: boolean or "low"/"medium"/"high"/"max" thinking toggle

    -- References:
    -- OpenRouter: https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion
    -- Groq:       https://console.groq.com/docs/reasoning
    -- SiliconFlow: https://docs.siliconflow.com/en/api-reference/chat-completions/chat-completions
    -- Alibaba:    https://help.aliyun.com/zh/model-studio/deep-thinking
    -- DeepSeek:   https://api-docs.deepseek.com/guides/thinking_mode
}

-- Headers owned by the handler/transport, compared lowercased so case variants
-- of `extra_headers` cannot duplicate or override them.
local RESERVED_HEADERS = {
    ["accept"]            = true,
    ["accept-encoding"]   = true,
    ["authorization"]     = true,
    ["connection"]        = true,
    ["content-length"]    = true,
    ["content-type"]      = true,
    ["host"]              = true,
    ["transfer-encoding"] = true,
}

function OpenAIHandler:SyncOptions(querier, overlay)
    -- Handlers are shared module singletons; a provider without extra_headers
    -- must not inherit the previous provider's headers.
    self.extra_headers = nil
    BaseHandler.SyncOptions(self, querier, overlay)
    self.reasoning_key = nil
end

--- True only for the OpenCode Go subscription endpoints: host exactly
--- opencode.ai with a `go` path segment (current /inference/go/... and
--- legacy /zen/go/v1...). Pay-as-you-go (/inference/..., /zen/v1) needs no
--- session id, so it never matches.
local function isOpenCodeGo(base_url)
    if type(base_url) ~= "string" then return false end
    local lower = base_url:lower()
    if not lower:match("^https?://opencode%.ai[:/]") then return false end
    return lower:find("/go/", 1, true) ~= nil or lower:sub(-3) == "/go"
end

--- Request headers: the provider's `extra_headers` table, then Content-Type and
--- Authorization, which extra headers cannot override (case-insensitively).
--- Invalid header names/values and transport-owned headers are ignored.
--- @param messages table|nil conversation, identifies the session for OpenCode
--- @return table headers
function OpenAIHandler:buildHeaders(messages)
    local headers = {}
    if messages and isOpenCodeGo(self.base_url) then
        -- The opening messages stay the same for every turn of a conversation.
        local opening = json.encode({ messages[1], messages[2] }, { sort_keys = true })
        headers["User-Agent"] = NetUtils.USER_AGENT
        headers["x-opencode-session"] = "ses_" .. md5(opening)
    end
    if type(self.extra_headers) == "table" then
        for k, v in pairs(self.extra_headers) do
            if type(k) == "string" and type(v) == "string"
                and #k > 0 and not k:find("[%s%c:]")
                and not v:find("[%c]")
                and not RESERVED_HEADERS[k:lower()] then
                headers[k] = v
            end
        end
    end
    headers["Content-Type"]  = "application/json"
    headers["Authorization"] = "Bearer " .. self.api_key
    return headers
end

--- Return the full API endpoint URL by appending the chat completions path.
function OpenAIHandler:getApiUrl()
    return self.base_url .. "/chat/completions"
end

function OpenAIHandler:FetchModels()
    local model_url = self:getModelsUrl()
    local infomsg = InfoMessage:new{
        text = TextUtils.bold_format(_("<b>Fetching models...</b>")),
    }
    UIManager:show(infomsg)
    local models, err = NetUtils.fetchJSON(model_url, self:buildHeaders(), infomsg)

    if err then return nil, err end
    if models and models.data then
        local model_list = models.data
        table.sort(model_list, function(a, b)
            return a.id < b.id -- sort by id's alphabeta
        end)
        return model_list, nil
    end
    return nil, _("Failed to fetch models")
end

--- Extract a human-readable error message from an API response body.
--- Native error.message > flat error, then FastAPI-style proxied
--- detail.error.message > detail.error > detail.message > detail string,
--- then bare message. This is the ONLY place detail.* proxy fallback lives
--- (proxies e.g. DeepSeek wrap upstream errors under detail).
--- @param body string|table|nil raw body or already-decoded JSON
--- @return string|nil error message, or nil if none found
function OpenAIHandler:extractErrorMessage(body)
    local decoded = body
    if type(body) == "string" then
        if #body == 0 then return nil end
        local ok, j = pcall(json.decode, body)
        if not ok or type(j) ~= "table" then return nil end
        decoded = j
    end
    if type(decoded) ~= "table" then return nil end
    local pick = BaseHandler.pickErrorValue
    return pick(koutil.tableGetValue(decoded, "error", "message"))
        or pick(decoded.error)
        or pick(koutil.tableGetValue(decoded, "detail", "error", "message"))
        or pick(koutil.tableGetValue(decoded, "detail", "error"))
        or pick(koutil.tableGetValue(decoded, "detail", "message"))
        or pick(decoded.detail)
        or pick(decoded.message)
end

--- Connection test: minimal non-stream chat request with the static echo
--- instruction. Inherited by the OpenAI-compatible handlers (gemma,
--- gigachat). Whitelisted additional_parameters ride along, so the request
--- carries the same reasoning options a real query would send.
function OpenAIHandler:Test()
    local body = {
        model    = self.model,
        messages = { { role = "user", content = self.TEST_PROMPT } },
    }
    self:mergeSupportedOptions(body)
    local headers = self:buildHeaders(body.messages)
    return self:testRequest(self:getApiUrl(), headers, body, function(data)
        local parsed = ToolExecutor.parseToolCallsResponse(data, "openai")
        if type(parsed) == "table" then return parsed.content, parsed.reasoning end
        return nil
    end)
end

--- Build a JSON request body for the OpenAI-compatible API.
--- @param messages  table   message history
--- @param tools     table|nil  tool definitions (nil → no tool_calls)
--- @return table    requestBody 
function OpenAIHandler:buildRequestBody(messages, query_option, tools)
    local request_messages = {}
    for _, message in ipairs(messages) do
        request_messages[#request_messages + 1] = ToolExecutor.toOpenAIMessage(message)
    end
    local body = {
        model      = self.model,
        messages   = request_messages,
    }
    self:mergeSupportedOptions(body)
    if tools then
        body.tools       = tools
        body.tool_choice = "auto"
    end
    if query_option.use_stream_mode then
        body.stream = true
    end
    return body
end

function OpenAIHandler:query(message_history, query_option)

    local headers = self:buildHeaders(message_history)

    local tools = ToolExecutor.buildToolDefinitions(
        "openai", query_option.use_book_tools == true, query_option.mcp_tools)
    local body = self:buildRequestBody(message_history, query_option, tools)

    -- -----------------------------------------------------------------------
    -- STREAM path: build body and return a background function immediately.
    -- -----------------------------------------------------------------------
    if query_option.use_stream_mode then
        local requestBody = json.encode(body)
        headers["Accept"] = "text/event-stream"
        return self:backgroundRequest(self:getApiUrl(), headers, requestBody)
    end

    -- -----------------------------------------------------------------------
    -- NON-STREAM path: synchronous makeRequest, may return tool_call table.
    -- -----------------------------------------------------------------------
    local decoded, err = self:runNonStreamRequest(self:getApiUrl(), headers, body, {
        default_error = function(code, response)
            return BaseHandler.prefixHttpCode(code, "Error: " .. tostring(self.model) .. "\n" .. self:getApiUrl() .. "\n- " .. tostring(code or "unknown") .. " - " .. tostring(response))
        end,
    })
    if err then
        return nil, err
    end

    -- Delegate content / tool-call extraction to the unified base method
    return self:parseToolCalls(decoded, "openai")
end

return OpenAIHandler
