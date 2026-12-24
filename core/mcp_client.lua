--- Minimal MCP (Model Context Protocol) Streamable HTTP client.
---
--- JSON-RPC 2.0 messages are sent as independent, short-lived POST requests;
--- no persistent connection or client-initiated SSE stream is kept open.
--- Responses may be plain JSON or SSE-framed (text/event-stream), matched by
--- JSON-RPC id. The optional Mcp-Session-Id header is kept in memory and sent
--- on later requests; a 404 on tools/call triggers one re-initialize and retry.

local json = require("rapidjson")
local logger = require("logger")
local strbuf = require("string.buffer")
local NetUtils = require("utils/net")
local ASUtils = require("utils/base")
local TextUtils = require("utils/text")
local _ = require("core/gettext")
local T = require("ffi/util").template

local McpClient = {}
McpClient.__index = McpClient

local PROTOCOL_VERSION = "2025-03-26"
local CLIENT_NAME = "assistant.koplugin"
local CLIENT_VERSION = "unknown"
do
    local ok, meta = pcall(require, "_meta")
    if ok and type(meta) == "table" and type(meta.version) == "string" and meta.version ~= "" then
        CLIENT_VERSION = meta.version
    end
end
local USER_AGENT = CLIENT_NAME .. "/" .. CLIENT_VERSION

local DEFAULT_TIMEOUT = 120
local DEFAULT_MAXTIME = 120
local DEFAULT_MAX_RESULT_CHARS = 12000

local function defaultTransport(url, headers, body, trap_widget)
    return NetUtils.fetchRaw(url, headers, body, trap_widget, DEFAULT_TIMEOUT, DEFAULT_MAXTIME)
end

--- Create a client for one remote MCP endpoint.
--- @param o table|nil { url = string, headers = table|nil, transport = function|nil }
--- @return table client
function McpClient:new(o)
    o = o or {}
    local self = setmetatable({}, McpClient)
    self.url = o.url
    self.headers = type(o.headers) == "table" and o.headers or nil
    self.transport = type(o.transport) == "function" and o.transport or defaultTransport
    self.session_id = nil
    self.protocol_version = nil
    self._notified = false
    self.server_info = nil
    self.instructions = nil
    self._initialized = false
    self._next_id = 0
    -- Batching (one subprocess for a whole handshake sequence) only applies
    -- to the default transport; injected transports drive requests singly.
    self._useBatch = type(o.transport) ~= "function"
    return self
end

-- Synchronous transport used inside the batch subprocess: plain sequential
-- httpRequest calls, adapted to the fetchRaw response shape.
local function syncHttpTransport(url, headers, body, _trap_widget)
    local ok, code, content, resp_headers = NetUtils.httpRequest(
        url, DEFAULT_TIMEOUT, DEFAULT_MAXTIME, body, "application/json", headers)
    if not ok then
        return nil, (type(code) == "string" and code) or NetUtils.HANDLERCODE.CODE_NETWORK_ERROR
    end
    return {
        status = code,
        headers = type(resp_headers) == "table" and resp_headers or {},
        body = type(content) == "string" and content or "",
    }
end

--- Run a multi-request MCP sequence (build) inside one dismissable
--- subprocess with a child client, then adopt its session state. The child
--- returns its result as a JSON string to avoid serializing decoded tables
--- that may carry rapidjson null sentinels across the process boundary.
--- @param trap_widget string|table|nil trap message or shared widget
--- @param build function(child client) -> table result (may set .error)
--- @return table|nil decoded result
--- @return string|nil err
function McpClient:_runBatched(trap_widget, build)
    local url, headers = self.url, self.headers
    local completed, encoded = NetUtils.runDismissable(function()
        local child = McpClient:new{
            url = url,
            headers = headers,
            transport = syncHttpTransport,
        }
        local result = build(child) or {}
        result.session_id = child.session_id
        result.protocol_version = child.protocol_version
        result.server_info = child.server_info
        result.instructions = child.instructions
        result.notified = child._notified or false
        local ok, str = pcall(json.encode, result)
        return ok and str or "{}"
    end, trap_widget)
    if not completed then
        return nil, NetUtils.HANDLERCODE.CODE_CANCELLED
    end
    local ok, decoded = pcall(json.decode, encoded or "")
    if not ok or type(decoded) ~= "table" then
        return nil, _("Invalid response from MCP server.")
    end
    if type(decoded.session_id) == "string" and decoded.session_id ~= "" then
        self.session_id = decoded.session_id
    end
    if type(decoded.protocol_version) == "string" and decoded.protocol_version ~= "" then
        self.protocol_version = decoded.protocol_version
    end
    if type(decoded.server_info) == "table" then
        self.server_info = decoded.server_info
    end
    if type(decoded.instructions) == "string" then
        self.instructions = decoded.instructions
    end
    self._notified = decoded.notified == true
    if decoded.error ~= nil then
        return nil, tostring(decoded.error)
    end
    return decoded
end

function McpClient:_buildHeaders()
    local headers = {
        ["Content-Type"] = "application/json",
        ["Accept"] = "application/json, text/event-stream",
        ["User-Agent"] = USER_AGENT,
    }
    if type(self.headers) == "table" then
        for key, value in pairs(self.headers) do
            if type(key) == "string" and key ~= "" and type(value) == "string" then
                headers[key] = value
            end
        end
    end
    if self.session_id then
        headers["Mcp-Session-Id"] = self.session_id
    end
    if self.protocol_version then
        headers["MCP-Protocol-Version"] = self.protocol_version
    end
    return headers
end

local function messageMatches(decoded, expected_id)
    if type(decoded) ~= "table" then return nil end
    if type(decoded.id) == "number" and decoded.id == expected_id then
        if decoded.result ~= nil or ASUtils.json_default(decoded.error) ~= nil then
            return decoded
        end
    end
    if type(decoded[1]) == "table" then
        for i = 1, #decoded do
            local found = messageMatches(decoded[i], expected_id)
            if found then return found end
        end
    end
    return nil
end

local function decodePayload(payload, expected_id)
    if type(payload) ~= "string" or payload == "" then return nil end
    local ok, decoded = pcall(json.decode, payload)
    if not ok or not decoded then return nil end
    return messageMatches(decoded, expected_id)
end

--- Decode the JSON-RPC response matching `expected_id` from a raw HTTP body.
--- Handles plain application/json bodies and SSE (text/event-stream) bodies,
--- where several events (notifications, mismatched ids) may appear.
--- @param body string|nil raw response body
--- @param content_type string|nil Content-Type header value
--- @param expected_id number JSON-RPC request id to match
--- @return table|nil matching JSON-RPC message (with result or error)
function McpClient.decodeJsonRpc(body, content_type, expected_id)
    if type(body) ~= "string" or body == "" then return nil end
    local is_sse = type(content_type) == "string"
        and content_type:lower():find("text/event-stream", 1, true) ~= nil
    if not is_sse then
        is_sse = body:find("^data:") ~= nil
            or body:find("\ndata:") ~= nil
            or body:find("^event:") ~= nil
            or body:find("\nevent:") ~= nil
    end
    if not is_sse then
        return decodePayload(body, expected_id)
    end

    local data_lines = {}
    local function flush()
        if #data_lines == 0 then return nil end
        local payload = table.concat(data_lines, "\n")
        data_lines = {}
        if payload == "[DONE]" then return nil end
        return decodePayload(payload, expected_id)
    end

    local pos = 1
    local len = #body
    while pos <= len do
        local nl = body:find("\n", pos, true)
        local line
        if nl then
            line = body:sub(pos, nl - 1)
            pos = nl + 1
        else
            line = body:sub(pos)
            pos = len + 1
        end
        if line:sub(-1) == "\r" then line = line:sub(1, -2) end
        if line == "" then
            local found = flush()
            if found then return found end
        elseif line:sub(1, 5) == "data:" then
            local value = line:sub(6)
            if value:sub(1, 1) == " " then value = value:sub(2) end
            data_lines[#data_lines + 1] = value
        end
    end
    -- A plain JSON body mislabelled as SSE still parses as JSON.
    return flush() or decodePayload(body, expected_id)
end

-- Cap server error text: strict validators can return hundreds of
-- near-identical lines, which would flood the log and the model's context.
local MAX_ERROR_CHARS = 1000

local function capErrorText(text)
    return TextUtils.truncateToHeadUtf8Safe(text, MAX_ERROR_CHARS)
end

local function mcpErrorMessage(err)
    if type(err) == "string" and err ~= "" then return capErrorText(err) end
    if type(err) == "table" then
        local message = ASUtils.json_default(err.message)
        if type(message) == "string" and message ~= "" then
            return capErrorText(message)
        end
        local code = ASUtils.json_default(err.code)
        if code ~= nil then
            return T(_("MCP error %1"), tostring(code))
        end
    end
    return _("Unknown MCP error")
end

function McpClient:_post(body, trap_widget)
    local response, err = self.transport(self.url, self:_buildHeaders(), body, trap_widget)
    if not response then
        return nil, err or NetUtils.HANDLERCODE.CODE_NETWORK_ERROR
    end
    if type(response.status) ~= "number" then
        return nil, _("Invalid response from MCP server.")
    end
    local headers = type(response.headers) == "table" and response.headers or {}
    local session_id = NetUtils.getHeader(headers, "Mcp-Session-Id")
    if type(session_id) == "string" then
        session_id = session_id:match("^%s*(.-)%s*$")
        if session_id ~= "" then
            self.session_id = session_id
        end
    end
    return response
end

function McpClient:_rpc(method, params, trap_widget)
    self._next_id = self._next_id + 1
    local id = self._next_id
    local payload = { jsonrpc = "2.0", id = id, method = method }
    if params ~= nil then payload.params = params end
    local response, perr = self:_post(json.encode(payload), trap_widget)
    if not response then
        return nil, perr
    end

    local status = response.status
    local headers = type(response.headers) == "table" and response.headers or {}
    local content_type = NetUtils.getHeader(headers, "content-type")
    local message = McpClient.decodeJsonRpc(response.body, content_type, id)

    if status < 200 or status >= 300 then
        if message and ASUtils.json_default(message.error) ~= nil then
            return nil, mcpErrorMessage(message.error), status, true
        end
        local body = type(response.body) == "string" and response.body or ""
        local err_msg = NetUtils.extractErrorMessage(body)
        if err_msg then
            return nil, capErrorText(err_msg), status
        end
        return nil, T(_("HTTP Status %1"), status), status
    end

    if not message then
        return nil, _("MCP server returned no matching response."), status
    end
    if ASUtils.json_default(message.error) ~= nil then
        return nil, mcpErrorMessage(message.error), status, true
    end
    return message.result, nil, status
end

--- Drop all session state so the next request starts a fresh handshake.
function McpClient:_resetSession()
    self._initialized = false
    self.session_id = nil
    self.protocol_version = nil
    self._notified = false
end

--- Run the MCP initialize handshake once and send notifications/initialized.
--- @param trap_widget string|table|nil trap message or shared widget
--- @return boolean|nil ok
--- @return string|nil err
function McpClient:initialize(trap_widget)
    if self._initialized then return true end
    local params = {
        protocolVersion = PROTOCOL_VERSION,
        capabilities = {},
        clientInfo = { name = CLIENT_NAME, version = CLIENT_VERSION },
    }
    local result, err = self:_rpc("initialize", params, trap_widget)
    if result == nil then
        self:_resetSession()
        return nil, err
    end
    if type(result) ~= "table" then
        self:_resetSession()
        return nil, _("MCP server returned an invalid initialize result.")
    end
    self.protocol_version = type(result.protocolVersion) == "string"
        and result.protocolVersion ~= "" and result.protocolVersion or PROTOCOL_VERSION
    self.server_info = ASUtils.json_default(result.serverInfo)
    self.instructions = ASUtils.json_default(result.instructions)
    self._initialized = true
    self._notified = false
    return true
end

--- Send notifications/initialized. Deferred until a server actually
--- rejects a request for arriving before it: most servers accept
--- tools/list and tools/call right after initialize, and the extra
--- POST (with its own TLS handshake) is the slowest part of a cold
--- handshake. Callers retry once after a JSON-RPC error response,
--- which proves the request was rejected before execution.
--- @param trap_widget string|table|nil trap message or shared widget
--- @return boolean|nil ok
--- @return string|nil err
function McpClient:_sendInitialized(trap_widget)
    local notification = json.encode({ jsonrpc = "2.0", method = "notifications/initialized" })
    local response, nerr = self:_post(notification, trap_widget)
    if not response then
        return nil, nerr
    end
    if response.status < 200 or response.status >= 300 then
        return nil, T(_("MCP initialization failed (HTTP %1)."), response.status)
    end
    self._notified = true
    return true
end

--- List every tool the server exposes, following nextCursor pages.
--- @param trap_widget string|table|nil trap message or shared widget
--- @return table|nil tools raw MCP tool tables
--- @return string|nil err
function McpClient:listTools(trap_widget)
    if self._useBatch then
        local result, err = self:_runBatched(trap_widget, function(child)
            local tools, lerr = child:listTools(nil)
            if not tools then
                return { error = lerr or "tools/list failed" }
            end
            return { tools = tools }
        end)
        if not result then return nil, err end
        self._initialized = true
        return result.tools
    end

    local function attemptList()
        local tools = {}
        local cursor
        local seen = {}
        repeat
            local params = {}
            if cursor then params.cursor = cursor end
            local result, err, status, is_rpc_error = self:_rpc("tools/list", params, trap_widget)
            if result == nil then return nil, err, status, is_rpc_error end
            local page = type(result) == "table" and result.tools or nil
            if type(page) ~= "table" then
                return nil, _("MCP server returned an invalid tool list.")
            end
            for i = 1, #page do
                local tool = page[i]
                if type(tool) == "table" and type(tool.name) == "string" and tool.name ~= "" then
                    tools[#tools + 1] = tool
                end
            end
            cursor = ASUtils.json_default(type(result) == "table" and result.nextCursor or nil)
            if type(cursor) ~= "string" or cursor == "" or seen[cursor] then
                cursor = nil
            else
                seen[cursor] = true
            end
        until cursor == nil
        return tools
    end

    local function attempt(allow_404_retry)
        if not self._initialized then
            local ok, err = self:initialize(trap_widget)
            if not ok then return nil, err end
        end
        local tools, err, status, is_rpc_error = attemptList()
        if not tools and not self._notified and is_rpc_error then
            local ok = self:_sendInitialized(trap_widget)
            if ok then
                tools, err, status = attemptList()
            end
        end
        if not tools and status == 404 and allow_404_retry then
            logger.info("MCP session expired during tools/list, re-initializing")
            self:_resetSession()
            local ok, init_err = self:initialize(trap_widget)
            if not ok then
                return nil, init_err or err
            end
            return attempt(false)
        end
        return tools, err, status
    end

    local tools, err = attempt(true)
    return tools, err
end

--- Call one remote MCP tool. A 404 response (expired session) triggers one
--- re-initialize and retry.
--- @param name string Remote tool name
--- @param args table|nil Tool arguments
--- @param trap_widget string|table|nil trap message or shared widget
--- @return table|nil result JSON-RPC result table
--- @return string|nil err
function McpClient:callTool(name, args, trap_widget)
    if not self._initialized and self._useBatch then
        local result, err = self:_runBatched(trap_widget, function(child)
            local cres, cerr = child:callTool(name, args, nil)
            if not cres then
                return { error = cerr or "tools/call failed" }
            end
            return { tool_result = cres }
        end)
        if not result then return nil, err end
        self._initialized = true
        return result.tool_result
    end
    if not self._initialized then
        local ok, err = self:initialize(trap_widget)
        if not ok then return nil, err end
    end
    local function invoke()
        return self:_rpc("tools/call", {
            name = name,
            arguments = type(args) == "table" and args or {},
        }, trap_widget)
    end
    local function invokeWithFallback()
        local r, e, st, is_rpc_error = invoke()
        if r == nil and not self._notified and is_rpc_error then
            local ok = self:_sendInitialized(trap_widget)
            if ok then
                r, e, st = invoke()
            end
        end
        return r, e, st
    end
    local result, err, status = invokeWithFallback()
    if result == nil and status == 404 then
        logger.info("MCP session expired, re-initializing")
        self:_resetSession()
        local ok, init_err = self:initialize(trap_widget)
        if not ok then
            return nil, init_err or err
        end
        result, err = invokeWithFallback()
    end
    if result == nil then return nil, err end
    return result
end

--- Flatten an MCP tools/call result into plain text for the LLM.
--- Joins text content blocks, falls back to structuredContent, and marks
--- tool-level errors (isError) so the model can recover from them.
--- @param result table MCP tools/call result
--- @param max_chars number|nil byte budget (defaults to 12000)
--- @return string text
--- @return boolean is_error
function McpClient.resultText(result, max_chars)
    max_chars = tonumber(max_chars) or DEFAULT_MAX_RESULT_CHARS
    if type(result) ~= "table" then
        return _("(empty MCP result)"), false
    end
    local buf = strbuf.new()
    local has_text = false
    local content = result.content
    if type(content) == "table" then
        for i = 1, #content do
            local block = content[i]
            if type(block) == "table" and block.type == "text"
                and type(block.text) == "string" and block.text ~= "" then
                if has_text then buf:put("\n") end
                buf:put(block.text)
                has_text = true
            end
        end
    end
    local text = has_text and buf:get() or ""
    if text == "" then
        local structured = ASUtils.json_default(result.structuredContent)
        if structured ~= nil then
            local ok, encoded = pcall(json.encode, structured)
            if ok and type(encoded) == "string" then text = encoded end
        end
    end
    if text == "" then
        text = _("(empty MCP result)")
    end
    text = TextUtils.truncateToHeadUtf8Safe(text, max_chars)
    if result.isError == true then
        return T(_("MCP tool error: %1"), text), true
    end
    return text, false
end

return McpClient
