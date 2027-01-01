--- DeepSeek Search: built-in (non-MCP) web search client.
---
--- DeepSeek's Search API has no hosted MCP endpoint, so this module speaks the
--- same client surface the MCP path expects: listTools() returns raw MCP tool
--- tables and callTool() returns an MCP-shaped tools/call result. The tool
--- executor then treats it exactly like an MCP server (shared schema cleaner,
--- argument filter, result flattener, tool quota), and only the transport
--- differs: one authenticated POST to /v1/tools/search instead of JSON-RPC.

local NetUtils = require("utils/net")
local ASUtils = require("utils/base")
local strbuf = require("string.buffer")
local _ = require("core/gettext")
local T = require("ffi/util").template

local DEFAULT_BASE_URL = "https://api.deepseek.com"
local SEARCH_PATH = "/v1/tools/search"
local DEFAULT_COUNT = 5
local TIMEOUT = 45
local MAX_SUMMARY_CHARS = 2000

local DeepSeekSearch = {}
DeepSeekSearch.__index = DeepSeekSearch

DeepSeekSearch.DEFAULT_BASE_URL = DEFAULT_BASE_URL
DeepSeekSearch.TOOL_NAME = "web_search"

--- The single tool the API exposes, in MCP tools/list shape.
local SEARCH_TOOL = {
    name = DeepSeekSearch.TOOL_NAME,
    title = "DeepSeek Search",
    description = "Search the web with DeepSeek Search. Returns ranked results "
        .. "with title, URL, date, and a short summary of each page.",
    annotations = { readOnlyHint = true },
    inputSchema = {
        type = "object",
        properties = {
            query = {
                type = "string",
                description = "The search query; supports site:, lang:, "
                    .. "quoted phrases, and after:/before: date filters.",
            },
        },
        required = { "query" },
    },
}

---@param o table|nil { api_key = string, base_url = string|nil, transport = function|nil }
---@return table client
function DeepSeekSearch:new(o)
    o = o or {}
    local self = setmetatable({}, DeepSeekSearch)
    self.api_key = o.api_key
    local base = type(o.base_url) == "string" and o.base_url ~= "" and o.base_url or DEFAULT_BASE_URL
    self.base_url = tostring(base):gsub("/+$", "")
    self.transport = type(o.transport) == "function" and o.transport or nil
    self.server_info = { name = "DeepSeek Search", version = "" }
    return self
end

--- List the exposed tools. The API offers one fixed tool, so no request is
--- needed and discovery can never fail.
---@param trap_widget string|table|nil unused; kept for the McpClient surface
---@return table[] tools raw MCP tool tables
function DeepSeekSearch:listTools(trap_widget)
    local tool = {}
    for key, value in pairs(SEARCH_TOOL) do
        tool[key] = value
    end
    return { tool }
end

local function json_string(value)
    local v = ASUtils.json_default(value)
    if type(v) == "string" then return v end
    return nil
end

local function truncate_text(text, max_chars)
    if #text <= max_chars then return text end
    local cut = text:sub(1, max_chars)
    -- Cut on whitespace when possible so a word (or a multi-byte character)
    -- is not sliced in half.
    return (cut:match("^(.-)%s[^%s]*$") or cut) .. " [...]"
end

local function format_results(results)
    local segments = strbuf.new()
    segments:put("## DeepSeek Search Results:\n\n")
    local count = 0
    for i = 1, #results do
        local item = results[i]
        if type(item) == "table" then
            local url = json_string(item.url)
            if url then
                count = count + 1
                segments:put(count, ". ")
                segments:put(json_string(item.title) or url)
                segments:put("\n   ", url)
                local site = json_string(item.site_name)
                if site then
                    segments:put(" (", site, ")")
                end
                local date = json_string(item.date)
                if date then
                    segments:put(" - ", date)
                end
                local summary = json_string(item.summary) or json_string(item.snippet)
                if summary then
                    segments:put("\n   ", truncate_text(summary, MAX_SUMMARY_CHARS))
                end
                segments:put("\n\n")
            end
        end
    end
    if count == 0 then
        segments:put("No results found.\n")
    end
    return segments:get()
end

--- Run the search tool. Transport failures return nil + error; a missing
--- query or a malformed response comes back as a tool-level error result so
--- the model can correct itself instead of aborting the turn.
---@param name string Tool name as exposed to the model
---@param args table|nil Decoded tool arguments
---@param trap_widget string|table|nil trap message or shared widget
---@return table|nil result MCP tools/call result
---@return string|nil err
function DeepSeekSearch:callTool(name, args, trap_widget)
    if name ~= SEARCH_TOOL.name then
        return nil, T(_("Unknown DeepSeek Search tool: %1"), tostring(name))
    end
    local query = type(args) == "table" and args.query or nil
    if type(query) ~= "string" or query == "" then
        return {
            isError = true,
            content = { { type = "text", text = _("Search query is required.") } },
        }
    end

    local url = self.base_url .. SEARCH_PATH
    local headers = { ["Authorization"] = "Bearer " .. tostring(self.api_key or "") }
    local body = {
        query = query,
        count = DEFAULT_COUNT,
        -- The per-result summary is already written for a model to read;
        -- full page content costs an extra credit per result.
        need_content = false,
    }
    local parsed, err
    if self.transport then
        parsed, err = self.transport(url, headers, body, trap_widget)
    else
        parsed, err = NetUtils.fetchJSON(url, headers, trap_widget, TIMEOUT, TIMEOUT, body)
    end
    if not parsed then
        return nil, tostring(err or _("DeepSeek Search request failed."))
    end
    local results = type(parsed) == "table" and ASUtils.json_default(parsed.results) or nil
    if type(results) ~= "table" then
        return nil, _("DeepSeek Search returned an unexpected response.")
    end

    return {
        content = { { type = "text", text = format_results(results) } },
    }
end

return DeepSeekSearch
