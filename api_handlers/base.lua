local logger = require("logger")
local http = require("socket.http")
local ltn12 = require("ltn12")
local socket = require("socket")
local https = require("ssl.https")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local Font = require("ui/font")
local json = require("rapidjson")
local ffi = require("ffi")
local ffiutil = require("ffi/util")
local koutil = require("util")
local strbuf = require("string.buffer")
local T = ffiutil.template
local _ = require("core/gettext")

local ToolExecutor = require("core/tool_executor")
local ASUtils = require("utils/base")
local NetUtils = require("utils/net")
local TextUtils = require("utils/text")
local datetime = require("datetime")
local md5 = require("ffi/sha2").md5
local json_default = ASUtils.json_default

--- Local time to UTC epoch.
local function _localToUtcEpoch(time)
    local utc = os.date("!*t", time)
    ---@cast utc osdate
    local diff = os.difftime(time, os.time(utc))
    return time + diff
end

--- HTTP-date to epoch, nil if unparseable.
local function parseHttpDate(str)
    if type(str) ~= "string" then return nil end
    local ok, time = pcall(datetime.stringRFC1123ToSeconds, str)
    if not ok or type(time) ~= "number" then return nil end
    return _localToUtcEpoch(time)
end

--- Show a cancellable countdown, filling the template %d with the remaining seconds each tick.
--- Templates without %d keep the legacy " (N)" suffix. Returns false on cancel, true when finished.
local function sleepWithInfo(seconds, template)
    local _coroutine = coroutine.running()
    -- Round up so the displayed total and the real wait agree.
    local total = math.ceil(seconds)
    local deadline = socket.gettime() + total
    local first = true
    while true do
        local remaining = deadline - socket.gettime()
        if remaining <= 0 then break end
        local shown = math.ceil(remaining)
        -- The first call creates the InfoMessage; later calls overwrite it in
        -- place (same-size text) and skip Trapper's 100ms dismiss yield. A tap
        -- still cancels at once via the widget's dismiss_callback.
        local text = template
        if type(template) == "string" and template:find("%d", 1, true) then
            text = string.format(template, shown)
        else
            text = string.format("%s (%d)", template, shown)
        end
        local go_on = Trapper:info(text, not first, not first)
        if not go_on then
            Trapper:clear()
            return false
        end
        first = false
        -- Wake when the next number is due, not one second after the repaint,
        -- so the slow e-ink refresh does not stretch the countdown.
        local wait_time = deadline - socket.gettime() - (shown - 1)
        if wait_time < 0.01 then wait_time = 0.01 end
        local resume_func = function() coroutine.resume(_coroutine, true) end
        UIManager:scheduleIn(wait_time, resume_func)
        local result = coroutine.yield()
        UIManager:unschedule(resume_func)
        if not result then
            Trapper:clear()
            return false
        end
    end
    Trapper:clear()
    return true
end

local BaseHandler = {
    name = "BASE",
    base_url = "", model = "", api_key = "",
    additional_parameters = {},
    trap_widget = nil,
    can_fetch_models = false,
    has_builtin_websearch = false,
}

BaseHandler.CODE_CANCELLED          = "USER_CANCELED"
BaseHandler.CODE_NETWORK_ERROR      = "NETWORK_ERROR"
BaseHandler.CODE_TIMEOUT            = "REQUEST_TIMEOUT"
BaseHandler.CODE_UNSUPPORTED_PROTO  = "UNSUPPORTED_PROTOCOL"
BaseHandler.CODE_INCOMPLETE         = "INCOMPLETE_CONTENT"
BaseHandler.CODE_DECOMPRESS_ERROR   = "DECOMPRESS_ERROR"
BaseHandler.CODE_SERVER_ERROR       = "SERVER_ERROR"
BaseHandler.PROTOCOL_NON_200 = "X-NON-200-STATUS:"
BaseHandler.MAX_RETRIES = 8

-- Legacy standalone handler names from old configurations. Each one is the
-- OpenAI wire format, so it resolves to the openai handler.
local LEGACY_OPENAI_HANDLERS = {
    deepseek   = true,
    groq       = true,
    mistral    = true,
    ollama     = true,
    openrouter = true,
}

--- Resolve a configured handler name to the handler module that implements
--- it. Legacy standalone names map onto their wire format; canonical names
--- and handlers with real modules (gemma, gigachat) pass through.
--- @param name string|nil configured handler name
--- @return string|nil resolved handler name
function BaseHandler.resolveHandlerName(name)
    if type(name) ~= "string" then return name end
    if LEGACY_OPENAI_HANDLERS[name] then return "openai" end
    return name
end

--- Prefix an error message with its HTTP status code for quick triage.
--- Numeric codes in the 100-599 range get a "[NNN] " prefix; failures
--- without an HTTP code (nil, socket error strings, other internal codes)
--- get a "[0] " prefix. USER_CANCELED passes through untouched (compared
--- by literal to avoid coupling the helper to the CODE_* constants).
--- Already-prefixed messages are returned as-is.
--- @param code number|string|nil HTTP status or internal code
--- @param msg any error message (non-strings returned untouched)
--- @return any "[NNN] msg", "[0] msg", or the original msg
function BaseHandler.prefixHttpCode(code, msg)
    if type(msg) ~= "string" then return msg end
    if msg:match("^%[%d+%]") then return msg end
    if code == "USER_CANCELED" then return msg end
    local num = tonumber(code)
    if not num or num < 100 or num > 599 or math.floor(num) ~= num then
        return "[0] " .. msg
    end
    return string.format("[%d] %s", num, msg)
end

-- ---------------------------------------------------------------------------
-- 429 retry helpers (header/date parsing are locals above)
-- ---------------------------------------------------------------------------

--- Decode a response body (string or already-decoded table) into a table, or nil.
local function decodeBody(body)
    if type(body) == "table" then return body end
    if type(body) == "string" and #body > 0 then
        local ok, j = pcall(json.decode, body)
        if ok and type(j) == "table" then return j end
    end
    return nil
end

--- Unwrap the error node from a decoded 429 body.
--- @param decoded table|nil decoded JSON body
--- @return table|string|nil error node
local function getErrorNode(decoded)
    if type(decoded) ~= "table" then return nil end
    if decoded.error ~= nil then return decoded.error end
    local d = decoded.detail
    if type(d) == "table" then
        if d.error ~= nil then return d.error end
        if d.message ~= nil or d.code ~= nil or d.status ~= nil then return d end
    elseif type(d) == "string" and #d > 0 then
        return d
    end
    return nil
end

--- Maximum number of 429 retries, overridable via additional_parameters.max_retries (clamped 0..8).
function BaseHandler:getMaxRetries()
    local mr = self.additional_parameters and self.additional_parameters.max_retries
    if mr == nil then return self.MAX_RETRIES end
    mr = tonumber(mr)
    if not mr then return self.MAX_RETRIES end
    mr = math.floor(mr)
    if mr < 0 then mr = 0 end
    if mr > self.MAX_RETRIES then mr = self.MAX_RETRIES end
    return mr
end

--- Normalize a candidate error value: non-empty string as-is,
--- number via tostring, anything else nil. Shared by all
--- extractErrorMessage implementations (dot-call, no self).
--- @param v any candidate value
--- @return string|nil normalized message
function BaseHandler.pickErrorValue(v)
    if type(v) == "string" and #v > 0 then return v end
    if type(v) == "number" then return tostring(v) end
    return nil
end

--- Extract a human-readable error message from an API response body.
--- Thin delegate to NetUtils.extractErrorMessage (single source);
--- OpenAI overrides for detail.* proxy shapes.
--- @param body string|table|nil raw body or already-decoded JSON
--- @return string|nil error message, or nil if none found
function BaseHandler:extractErrorMessage(body)
    return NetUtils.extractErrorMessage(body)
end

--- Parse the 429 wait time from retry headers, then body hints.
--- @return number|nil seconds to wait, or nil if none could be determined.
function BaseHandler:parseRetryAfter(headers, body)
    -- 1. retry-after-ms
    local v = NetUtils.getHeader(headers, "retry-after-ms")
    if v then
        local ms = tonumber(v)
        if ms then return ms / 1000 end
    end
    -- 2. x-ms-retry-after-ms
    v = NetUtils.getHeader(headers, "x-ms-retry-after-ms")
    if v then
        local ms = tonumber(v)
        if ms then return ms / 1000 end
    end
    -- 3. retry-after (delta-seconds or HTTP-date)
    v = NetUtils.getHeader(headers, "retry-after")
    if v then
        local secs = tonumber(v)
        if secs then return secs end
        local date = parseHttpDate(v)
        if date then
            local delay = date - os.time()
            if delay < 0 then delay = 0 end
            return delay
        end
    end
    -- 4. body-based hints
    local decoded = decodeBody(body)
    if type(decoded) == "table" then
        -- Gemini error.details[].retryDelay like "42s"
        local details = decoded.error and decoded.error.details
        if type(details) == "table" then
            for _, d in ipairs(details) do
                if type(d) == "table" and type(d.retryDelay) == "string" then
                    local secs = tonumber(d.retryDelay:match("^(%d+)"))
                    if secs then return secs end
                end
            end
        end
        -- error message "try again in X.Xs"
        local msg = self:extractErrorMessage(decoded)
        if type(msg) == "string" then
            local secs = msg:match("try again in ([%d%.]+)s")
            if secs then
                local n = tonumber(secs)
                if n then return n end
            end
        end
    end
    return nil
end

--- Decide whether a 429 is worth retrying.
function BaseHandler:isRetryable429(code, headers, body)
    if tonumber(code) ~= 429 then return false end
    local should_retry = NetUtils.getHeader(headers, "x-should-retry")
    if should_retry and tostring(should_retry):lower() == "false" then
        return false
    end
    local decoded = decodeBody(body)
    if type(decoded) == "table" then
        local e = getErrorNode(decoded)
        local code_str = type(e) == "table" and e.code or (type(e) == "string" and e) or nil
        local status   = type(e) == "table" and e.status or nil
        local reason   = type(e) == "table" and e.reason or nil
        local msg      = (type(e) == "table" and e.message)
            or (type(e) == "string" and e)
            or decoded.message
            or (type(decoded.detail) == "table" and decoded.detail.message)
            or nil
        if code_str == "insufficient_quota" or code_str == "billing_hard_limit_reached" then
            return false
        end
        if code_str == "quotaExceeded" or status == "RESOURCE_EXHAUSTED" then
            -- Match "daily"/"quota" in reason/status/message wording only, not the code itself.
            local combined = tostring(reason) .. " " .. tostring(status) .. " " .. tostring(msg)
            local lower = combined:lower()
            if lower:find("daily") or lower:find("quota") then
                return false
            end
        end
    end
    return true
end

--- Compute the 429 retry decision with exponential backoff capped at 16s.
--- @return table { retryable=boolean, delay=number, reason=string }
function BaseHandler:getRetryDelay(code, headers, body, attempt)
    if not self:isRetryable429(code, headers, body) then
        return { retryable = false, delay = 0, reason = "not-retryable" }
    end
    attempt = tonumber(attempt) or 1
    if attempt < 1 then attempt = 1 end
    -- Exponential backoff: 2, 4, 8, 16 seconds, capped at 16s.
    local backoff = math.min(2 ^ attempt, 16)
    local server_delay = self:parseRetryAfter(headers, body)
    if server_delay and server_delay > 0 then
        local delay = math.max(server_delay, backoff)
        if delay > 16 then delay = 16 end
        if server_delay >= backoff then
            return { retryable = true, delay = delay, reason = "retry-after" }
        end
        return { retryable = true, delay = delay, reason = "backoff" }
    end
    -- Fall back to pure backoff without a positive server hint.
    return { retryable = true, delay = backoff, reason = "backoff" }
end

--- Extract a short one-line detail from a 429 response body.
--- @param body string|table|nil response body
--- @return string|nil short detail
function BaseHandler:extractRetryDetail(body)
    local decoded = decodeBody(body)
    local msg = self:extractErrorMessage(decoded or body)
    if type(msg) ~= "string" then
        -- No message shape (e.g. { error = { code = 429 } }): show the code.
        local e = decoded and getErrorNode(decoded) or nil
        if type(e) == "table" and e.code ~= nil then
            msg = tostring(e.code)
        end
    end
    if type(msg) ~= "string" and type(body) == "string" and #body > 0 then
        msg = body
    end
    if type(msg) ~= "string" then return nil end
    -- Collapse whitespace so multi-line JSON errors fit one dialog line.
    msg = msg:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if msg == "" then return nil end
    -- Strip our own bold markers so API text cannot break PTF formatting.
    msg = msg:gsub("<b>", ""):gsub("</b>", "")
    if #msg > 200 then
        msg = msg:sub(1, 200) .. "..."
    end
    return msg
end

--- Show a cancellable retry countdown.
--- @param delay number seconds to wait
--- @param attempt number current attempt (1-based)
--- @param max_retries number configured max retries
--- @param detail string|nil optional API error text (already truncated)
--- @return boolean true when the wait finished, false when the user cancelled.
function BaseHandler:sleepWithRetryInfo(delay, attempt, max_retries, detail)
    local raw = T(_("<b>API Busy</b>\nAttempts %1/%2 ... Retry in (%d secs)"), attempt, max_retries)
    if type(detail) == "string" and detail ~= "" then
        raw = T("%1\n\n%2 %3", raw, _("<b>Detail:</b>"), detail)
    end
    return self.sleepWithInfo(delay, TextUtils.bold_format(raw))
end

-- Test hook: retry tests stub this to skip the wall-clock countdown.
BaseHandler.sleepWithInfo = sleepWithInfo

function BaseHandler:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    return o
end

function BaseHandler:setTrapWidget(trap_widget)
    self.trap_widget = trap_widget
end

function BaseHandler:resetTrapWidget()
    local w = self.trap_widget
    self.trap_widget = nil
    return w
end

--- Sync provider and model options from the querier. The reasoning overlay is
--- read from settings unless the caller passes one explicitly (the Reasoning
--- Options dialog probes a not-yet-saved selection that way).
--- @param querier table provider state (provider_name, provider_setting, settings)
--- @param overlay table|nil reasoning overlay to apply instead of the stored one
function BaseHandler:SyncOptions(querier, overlay)
    self.provider_name = querier.provider_name
    self.handler_name = querier.handler_name
    -- Shared handler singletons must not inherit a previous provider's headers.
    self.extra_headers = nil
    koutil.tableMerge(self, querier.provider_setting)
    self.model_parameters = nil

    self:normalizeBaseUrl()

    local selected_model = querier.settings:readSetting("selected_model_" .. self.provider_name)
    if selected_model then
        self.model = selected_model
    end

    -- Rebuild request parameters from the querier settings.
    local setting = querier.provider_setting
    local shared = json_default(setting.additional_parameters, {})
    if type(shared) ~= "table" then shared = {} end
    local presets = json_default(setting.model_parameters, {})
    local preset = type(presets) == "table" and presets[self.model]
    if type(preset) == "table" then
        self.additional_parameters = koutil.tableDeepCopy(preset)
    else
        self.additional_parameters = koutil.tableDeepCopy(shared)
    end

    -- Merge the runtime reasoning overlay over same-name top-level keys.
    local provider_id = querier.provider_name or self.provider_name or ""
    local Registry = require("core/provider_registry")
    if overlay == nil then
        overlay = Registry.getReasoningOverlay(querier.settings, provider_id)
    end
    if type(overlay) == "table" then
        local ps = querier.provider_setting
        local catalog_key = Registry.resolveCatalogKey(provider_id, ps)
        local whitelist = (catalog_key and Registry.PARAM_CATALOG[catalog_key]) or {}
        local allowed = {}
        for _, entry in ipairs(whitelist) do
            allowed[entry.key] = true
        end
        for k, v in pairs(overlay) do
            if allowed[k] then
                self.additional_parameters[k] = koutil.tableDeepCopy(v)
            end
        end
    end
end

function BaseHandler:FetchModels()
end

--- Models-list endpoint URL: an explicit models_url wins, then OpenRouter's
--- guardrail-filtered /models/user, otherwise the standard /models. Gemini
--- overrides this because its base_url already ends with /models.
--- @return string url
function BaseHandler:getModelsUrl()
    if self.models_url then return self.models_url end
    if self.base_url:match("openrouter%.ai") then
        return self.base_url .. "/models/user"
    end
    return self.base_url .. "/models"
end

--- Strip known API path suffixes from base_url.
function BaseHandler:normalizeBaseUrl()
    if not self.base_url or self.base_url == "" then return end
    self.base_url = self.base_url
        :gsub("/+$", "")
        :gsub("/chat/completions$", "")
        :gsub("/messages$", "")
        :gsub("/responses$", "")
        :gsub("/models/[^/]+:generateContent$", "")
        :gsub("/+$", "")
end

--- Connection-test instruction echoed back verbatim by the model.
--- Sent to the API as-is.
BaseHandler.TEST_PROMPT = "Reply with exactly one word: OK"

--- Fold the handler's whitelisted additional_parameters into a request body
--- (in place). Shared by the query builders and the connection-test requests,
--- so a test sends exactly the options a real query would send.
--- @param body table request body extended in place
function BaseHandler:mergeSupportedOptions(body)
    if type(self.additional_parameters) ~= "table" then return end
    local supported = self.SupportedOptions or {}
    for o, v in pairs(self.additional_parameters) do
        if supported[o] then body[o] = v end
    end
end

-- Platforms needing extra headers on their endpoints; one entry each.
local PLATFORM_HEADER_RULES = {
    {
        header = "x-opencode-session",
        prefix = "ses_",
        matches = function(lower)
            local _, segment_end = lower:find("/opencode.ai/", 1, true)
            if not segment_end then return false end
            local rest = lower:sub(segment_end + 1)
            return rest:find("/go/", 1, true) ~= nil or rest == "go" or rest:sub(-3) == "/go"
        end,
    },
    {
        headers = {
            ["X-OpenRouter-Title"] = NetUtils.USER_AGENT:match("^[^/]+"),
            ["HTTP-Referer"] = "https://github.com/omer-faruq/assistant.koplugin",
        },
        matches = function(lower) return lower:find("/openrouter.ai/", 1, true) ~= nil end,
    },
    {
        headers = {
            ["X-Title"] = NetUtils.USER_AGENT:match("^[^/]+"),
            ["HTTP-Referer"] = "https://github.com/omer-faruq/assistant.koplugin",
        },
        matches = function(lower) return lower:find("//api.martllm.com/", 1, true) ~= nil end,
    },
}

--- Add User-Agent + platform-rule headers when base_url matches a rule.
--- @param headers table extended in place
--- @param messages table|nil conversation opening messages
--- @return table headers
function BaseHandler:applyPlatformHeaders(headers, messages)
    if type(headers) ~= "table" then return headers end
    local lower = (self.base_url or ""):lower()
    for _, platform in ipairs(PLATFORM_HEADER_RULES) do
        if platform.matches(lower) then
            headers["User-Agent"] = NetUtils.USER_AGENT
            for k, v in pairs(platform.headers or {}) do headers[k] = v end
            if platform.header and type(messages) == "table" then
                local opening = json.encode({ messages[1], messages[2] }, { sort_keys = true })
                headers[platform.header] = platform.prefix .. md5(opening)
            end
            break
        end
    end
    return headers
end

-- Transport/handler-owned headers extra_headers cannot override (lowercased).
local RESERVED_EXTRA_HEADERS = {
    ["accept"]            = true,
    ["accept-encoding"]   = true,
    ["authorization"]     = true,
    ["connection"]        = true,
    ["content-length"]    = true,
    ["content-type"]      = true,
    ["host"]              = true,
    ["transfer-encoding"] = true,
}

--- Copy valid provider `extra_headers` into `headers`, in place. Invalid
--- names/values and reserved headers are ignored.
--- @param headers table extended in place
--- @param reserved table|nil extra lowercased header names this handler owns
--- @return table headers
function BaseHandler:applyExtraHeaders(headers, reserved)
    if type(headers) ~= "table" or type(self.extra_headers) ~= "table" then return headers end
    for k, v in pairs(self.extra_headers) do
        local lower = type(k) == "string" and k:lower() or nil
        if lower and type(v) == "string" and #k > 0 and not k:find("[%s%c:]")
            and not v:find("[%c]") and not RESERVED_EXTRA_HEADERS[lower]
            and not (reserved and reserved[lower]) then
            headers[k] = v
        end
    end
    return headers
end

--- Token budget for the connection-test request. High enough to leave room for
--- a reasoning chain, so a thinking model still emits the final answer.
BaseHandler.TEST_MAX_OUTPUT_TOKENS = 2048

--- Check whether the connection-test echo contains a standalone OK.
--- @param content string|nil extracted assistant text from the report
--- @return boolean true when the echo proves endpoint, key and model at once
function BaseHandler.isEchoOk(content)
    if type(content) ~= "string" then return false end
    return content:find("%f[%w]OK%f[%W]") ~= nil
end

--- Report that this handler does not support connection testing.
function BaseHandler:Test()
    return nil, T(_("%1 handler does not support connection testing"), tostring(self.name))
end

--- POST the connection-test request and package the exchange into a report.
--- @param url string full endpoint URL
--- @param headers table auth/content headers
--- @param body table Lua request body
--- @param extract function decoded response table -> assistant text and reasoning, or nil
--- @return table|nil report { url, body, status, raw, content, reasoning }
--- @return string|nil err
function BaseHandler:testRequest(url, headers, body, extract)
    local json_body = json.encode(body)
    -- Dismissable wait indicator; tapping it cancels the request.
    local infomsg = InfoMessage:new{
        face = Font:getFace("xx_smallinfofont"),
        text = TextUtils.bold_format(_("<b>Testing connection...</b>")) .. "\nPOST " .. url,
    }
    UIManager:show(infomsg)
    self:setTrapWidget(infomsg)
    local success, code, raw = self:makeRequest(url, headers, json_body)
    self:resetTrapWidget()
    UIManager:close(infomsg)
    if not success then
        if code == self.CODE_CANCELLED then
            return nil, self.CODE_CANCELLED
        end
        local status = tonumber(code)
        if not status then
            -- transport-level failure: raw holds a readable reason
            return nil, tostring(raw or code)
        end
        -- HTTP error: keep status and body in the report.
        return { url = url, body = json_body, status = status, raw = raw or "" }
    end
    local report = {
        url    = url,
        body   = json_body,
        status = tonumber(code) or 0,
        raw    = raw or "",
    }
    local ok, decoded = pcall(json.decode, report.raw)
    if ok and type(decoded) == "table" then
        report.content, report.reasoning = extract(decoded)
    end
    return report
end

--- Run a non-stream (synchronous) LLM request and decode its JSON body.
---
--- Unifies the transport/error/decode tail shared by every handler's
--- non-stream `query` path: cancellation, structured error extraction,
--- HTTP-prefix fallback, and JSON decoding. Protocol-specific validation
--- and parsing stay in the caller.
---
--- @param url string full endpoint URL
--- @param headers table request headers
--- @param body string|table request body (table is JSON-encoded here)
--- @param opts table|nil { timeout=number, maxtime=number, default_error=function(code,response):string }
--- @return table|nil decoded JSON body
--- @return string|nil error
function BaseHandler:runNonStreamRequest(url, headers, body, opts)
    opts = opts or {}
    local body_str = body
    if type(body) ~= "string" then
        body_str = json.encode(body)
    end

    local success, code, response = self:makeRequest(url, headers, body_str, opts.timeout, opts.maxtime)
    if not success then
        if code == self.CODE_CANCELLED then
            return nil, self.CODE_CANCELLED
        end
        local err_msg = self:extractErrorMessage(response)
        if err_msg then
            return nil, self.prefixHttpCode(code, err_msg)
        end
        if type(opts.default_error) == "function" then
            return nil, opts.default_error(code, response)
        end
        return nil, self.prefixHttpCode(code, "Error: " .. tostring(self.model) .. "\n" .. url .. "\n- " .. tostring(code or "unknown") .. " - " .. tostring(response))
    end

    local ok, decoded = pcall(json.decode, response)
    if not ok or type(decoded) ~= "table" then
        return nil, "Error: failed to parse API response"
    end
    return decoded, nil
end

--- Query the model; behavior depends on query_option.use_stream_mode.
---
--- @param message_history  table   conversation history
--- @param query_option     table   { use_stream_mode=boolean, use_websearch=string }
--- @return string|function|table result
--- @return string|nil error
function BaseHandler:query(message_history, query_option)
    error("query method must be implemented")
end


--- POST synchronously, retrying retryable 429s up to getMaxRetries() times.
function BaseHandler:makeRequest(url, headers, body, timeout, maxtime)
    local max_retries = self:getMaxRetries()
    local attempt = 0
    while true do
        attempt = attempt + 1
        local completed, success, code, content, resp_headers
        if self.trap_widget then
            local request_timeout, request_maxtime
            if body and #body > 10000 then
                request_timeout = timeout or 300
                request_maxtime = maxtime or 120
            else
                request_timeout = timeout or 45
                request_maxtime = maxtime or 120
            end
            completed, success, code, content, resp_headers = Trapper:dismissableRunInSubprocess(function()
                    return NetUtils.httpRequest(url, request_timeout, request_maxtime, body, nil, headers)
                end, self.trap_widget)
            if not completed then
                return false, self.CODE_CANCELLED, content
            end
        else
            success, code, content, resp_headers = NetUtils.httpRequest(url, timeout or 20, maxtime or 45, body, nil, headers)
        end

        local is_429 = tonumber(code) == 429
        if is_429 and attempt <= max_retries then
            local info = self:getRetryDelay(code, resp_headers, content, attempt)
            if info.retryable then
                local detail = self:extractRetryDetail(content)
                local finished = self:sleepWithRetryInfo(info.delay, attempt, max_retries, detail)
                if not finished then
                    return false, self.CODE_CANCELLED, self.CODE_CANCELLED
                end
            else
                return false, code, content
            end
        else
            if is_429 then
                -- Final 429 failure is returned as an error.
                return false, code, content
            end
            return success, code, content
        end
    end
end

--- Build the streaming request function run in a subprocess.
function BaseHandler:backgroundRequest(url, headers, body)

    local function wrap_fd(fd)
        local fo = {}
        function fo:write(chunk)
            ffiutil.writeToFD(fd, chunk)
            return self
        end
        function fo:close() return true end
        return fo
    end

    return function(pid, child_write_fd)
        if not pid or not child_write_fd then
            logger.warn("Invalid parameters for background request")
            return
        end

        if url:sub(1, 5) == "https" then
            https.cert_verify = false -- old devices cannot verify ssl certs
        end

        -- Buffer the body (capped) for the error path.
        local raw_body = strbuf.new()
        local MAX_ERR_BODY = 64 * 1024
        local sink = function(chunk)
            if chunk then
                if #raw_body < MAX_ERR_BODY then
                    raw_body:put(chunk:sub(1, MAX_ERR_BODY - #raw_body))
                end
                wrap_fd(child_write_fd):write(chunk)
            end
            return true
        end

        local request = {
            url    = url,
            method = "POST",
            headers = headers or {},
            source  = ltn12.source.string(body or ""),
            sink    = sink,
        }
        local code, resp_headers, status = socket.skip(1, http.request(request))
        if code ~= 200 then
            if tonumber(code) == 429 then
                logger.dbg("Background request non-200 (429, may retry):", code, "status:", status, "url:", url)
            else
                logger.warn("Background request non-200:", code, "status:", status, "url:", url)
            end
            local err_struct = {
                code = code,
                url = url,
                resp_headers = resp_headers,
                status = status,
                raw_body = raw_body:get(),
            }
            ffiutil.writeToFD(child_write_fd, "\r\n")
            ffiutil.writeToFD(child_write_fd, self.PROTOCOL_NON_200)
            ffiutil.writeToFD(child_write_fd, json.encode(err_struct))
            ffiutil.writeToFD(child_write_fd, "\r\n")
        end
        ffi.C.close(child_write_fd)
    end
end

-- ---------------------------------------------------------------------------
-- Public interface: parseToolCalls
-- ---------------------------------------------------------------------------

--- Parse a non-streaming LLM response into text, a tool call, or an error.
--- @param responseData  table   decoded JSON from the LLM (non-stream response)
--- @param format        string  "openai" | "anthropic" | "gemini" | "responses"
--- @return string|table|nil result
--- @return string|nil error
function BaseHandler:parseToolCalls(responseData, format)
    local parsed, parse_err = ToolExecutor.parseToolCallsResponse(responseData, format)

    if parse_err then
        return nil, parse_err
    end
    if type(parsed) ~= "table" then
        return nil, "parseToolCalls: unexpected response (no content, no tool call)"
    end

    if parsed.content then
        if type(parsed.reasoning) == "string" and parsed.reasoning ~= "" then
            return T("```reasoning\n%1\n```\n\n%2",
                (parsed.reasoning:gsub("```", "\n")), parsed.content), nil
        end
        return parsed.content, nil
    end

    local tool_calls = parsed.tool_calls
    if tool_calls and #tool_calls > 0 then
        return {
            __is_tool_call  = true,
            raw_assistant   = parsed.raw_assistant,
            format          = format,
            tool_calls      = tool_calls,
        }, nil
    end

    return nil, "parseToolCalls: unexpected response (no content, no tool call)"
end

return BaseHandler
