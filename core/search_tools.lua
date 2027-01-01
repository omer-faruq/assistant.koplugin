-- Search tool catalog: UI-free helpers for web-search mode values.
--
-- The "use_websearch" setting holds one of:
--   * "none" / "builtin" - the two sentinels
--   * an MCP server id: "mcp:<n>" for UI-added servers, "mcp:file:<name>"
--     for servers defined in configuration.lua's `mcp_servers`
--   * a built-in provider id: "native:<name>" for search APIs that have no
--     hosted MCP endpoint (DeepSeek Search)
--
-- Server records and persistence live in core/search_registry; the MCP
-- protocol client lives in core/mcp_client, built-in providers in
-- core/deepseek_search.

local SearchTools = {}

--- Built-in (non-MCP) search providers, keyed by their record `kind`.
SearchTools.NATIVE_PROVIDERS = {
    deepseek = {
        display_name = "DeepSeek Search",
        default_base_url = "https://api.deepseek.com",
    },
}

--- Display order for the built-in provider rows in the search menu.
SearchTools.NATIVE_PROVIDER_ORDER = { "deepseek" }

--- Sentinel: web search off. This is also the default of the setting.
SearchTools.NONE = "none"

--- Sentinel: the provider's own built-in search tool (no external credential).
SearchTools.BUILTIN = "builtin"

--- Check whether a value is a syntactically valid MCP server id.
---@param value any candidate "use_websearch" value
---@return boolean
function SearchTools.isMcpId(value)
    if type(value) ~= "string" then
        return false
    end
    return value:match("^mcp:%d+$") ~= nil or value:match("^mcp:file:.+$") ~= nil
end

--- Prefix of a built-in (non-MCP) provider id, e.g. "native:deepseek".
SearchTools.NATIVE_PREFIX = "native:"

--- Check whether a value names a known built-in search provider.
---@param value any candidate "use_websearch" value
---@return boolean
function SearchTools.isNativeId(value)
    if type(value) ~= "string" then
        return false
    end
    local name = value:match("^native:([%w_%-]+)$")
    return name ~= nil and SearchTools.NATIVE_PROVIDERS[name] ~= nil
end

--- The built-in provider id for a provider name.
---@param name string Provider name from NATIVE_PROVIDERS
---@return string id
function SearchTools.nativeId(name)
    return SearchTools.NATIVE_PREFIX .. tostring(name)
end

--- The provider name from a built-in provider id, or nil.
---@param value any candidate id
---@return string|nil name
function SearchTools.nativeName(value)
    if not SearchTools.isNativeId(value) then
        return nil
    end
    return value:match("^native:([%w_%-]+)$")
end

--- Settings key holding the persisted tool-list cache for one server.
---@param server_id string
---@return string
function SearchTools.toolCacheKey(server_id)
    return "mcp_tool_cache_" .. tostring(server_id)
end

--- Check whether a "use_websearch" setting value enables web search.
--- Only "builtin", an MCP server id, and a built-in provider id count; every
--- other value - nil, "", "none", legacy tool keys, typos - fails closed.
---@param value string|nil The raw setting value
---@return boolean
function SearchTools.isEnabledMode(value)
    if type(value) ~= "string" then
        return false
    end
    return value == SearchTools.BUILTIN
        or SearchTools.isMcpId(value)
        or SearchTools.isNativeId(value)
end

--- Extract the hostname from an http(s) URL, dropping any userinfo and port.
---@param url string|nil
---@return string|nil
function SearchTools.getHost(url)
    if type(url) ~= "string" then
        return nil
    end
    local scheme, authority = url:match("^([^:]+)://([^/?#]+)")
    if not scheme or not authority then
        return nil
    end
    scheme = scheme:lower()
    if scheme ~= "http" and scheme ~= "https" then
        return nil
    end
    -- Strip userinfo: the host follows the last "@".
    local hostport = authority:match("^.*@(.+)$") or authority
    if hostport:sub(1, 1) == "[" then
        local host = hostport:match("^%[(.-)%]")
        return (host and host ~= "") and host or nil
    end
    local host = hostport:match("^([^:]+)")
    return (host and host ~= "") and host or nil
end

--- Display name for a server record: explicit display_name, else its URL
--- host, else the fallback id/name.
---@param record table|nil
---@param fallback string|nil
---@return string
function SearchTools.displayNameFor(record, fallback)
    if type(record) == "table" then
        local name = record.display_name
        if type(name) == "string" and name ~= "" then
            return name
        end
        local host = SearchTools.getHost(record.url)
        if host then
            return host
        end
    end
    return fallback or ""
end

--- Mask secret-bearing URL parts for logs and UI: drop userinfo and replace
--- any query string or fragment with "***".
---@param url string|nil
---@return string
function SearchTools.maskUrl(url)
    if type(url) ~= "string" or url == "" then
        return ""
    end
    local masked = url:gsub("^(%a[%w+.-]*://)[^/@]*@", "%1")
    masked = masked:gsub("%?.*$", "?***")
    masked = masked:gsub("#.*$", "#***")
    return masked
end

return SearchTools
