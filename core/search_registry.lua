-- Search Tool Registry for UI-added MCP servers stored in settings as JSON.
--
-- UI MCP servers are stored under the "ui_search_tools" setting key as a JSON
-- string (schema v2). On startup they are merged with file-based MCP servers
-- from configuration.lua's top-level `mcp_servers` map into a unified
-- CONFIGURATION.provider_settings table.
--
-- Records are keyed by stable ids:
--   * UI servers:  "mcp:<n>" (auto-incrementing, "mcp:1", "mcp:2", ...)
--   * file servers: "mcp:file:<name>" (name is the mcp_servers key)
--
-- Each record holds { display_name, url, headers?, tools? }. The credential is
-- normally embedded in the URL (?exaApiKey=..., ?tavilyApiKey=...); headers
-- are a file-configuration/advanced feature.
--
-- File servers are imported with source="file", immutable=true injected.
-- UI servers get source="ui" and are editable/deletable.

local UIManager = require("ui/uimanager")
local DocUtils = require("utils/doc")
local SearchTools = require("core/search_tools")
local McpClient = require("core/mcp_client")
local NetUtils = require("utils/net")
local Trapper = require("ui/trapper")
local ButtonDialog = require("ui/widget/buttondialog")
local InfoMessage = require("ui/widget/infomessage")
local Font = require("ui/font")
local json = require("rapidjson")
local logger = require("logger")
local T = require("ffi/util").template
local koutil = require("util")
local ASUtils = require("utils/base")
local _ = require("core/gettext")

local SearchRegistry = {}

-- Current schema version for forward compatibility
local SCHEMA_VERSION = 2

-- Built-in MCP endpoint presets offered by the add dialog. Users append their
-- API key to the URL (or leave it out where the server allows free access).
local MCP_PRESETS = {
    { name = "Exa",       url = "https://mcp.exa.ai/mcp" },
    { name = "Tavily",    url = "https://mcp.tavily.com/mcp/" },
    { name = "Firecrawl", url = "https://mcp.firecrawl.dev/v2/mcp" },
    -- SerpApi's key goes in the URL path. Its server also exposes
    -- search_table/search_dashboard MCP-Apps variants this plugin
    -- cannot render, so the preset defaults to search + extract only.
    { name = "SerpApi",   url = "https://mcp.serpapi.com/<YOUR_SERPAPI_API_KEY>/mcp",
      tools = { "search", "extract" } },
}
SearchRegistry.MCP_PRESETS = MCP_PRESETS

-- Hosted MCP endpoints usable without an API key (free tiers). Each
-- gets a permanent row in the MCP Server menu: tapping it installs
-- and selects that server when not configured yet; once configured
-- it behaves like any other server row (tap to select, tap again to
-- turn off). Exa stays first: it is also the default search server
-- installed for users who have never configured any MCP server
-- (see ensureDefaultServer).
local KEYLESS_SERVERS = {
    { name = "Exa", url = "https://mcp.exa.ai/mcp",
      hint = function()
          return _("Exa hosted MCP on its free tier "
              .. "(search and fetch; rate-limited, no API key needed).")
      end },
    { name = "Firecrawl", url = "https://mcp.firecrawl.dev/v2/mcp",
      hint = function()
          return _("Firecrawl hosted MCP on its free tier "
              .. "(search, scrape, parse; rate-limited, no API key needed).")
      end },
}
SearchRegistry.KEYLESS_SERVERS = KEYLESS_SERVERS
local KEYLESS_SERVER_URL = KEYLESS_SERVERS[2].url
SearchRegistry.KEYLESS_SERVER_URL = KEYLESS_SERVER_URL

local DEFAULT_SERVER_URL = KEYLESS_SERVERS[1].url
local DEFAULT_SERVER_NAME = KEYLESS_SERVERS[1].name
SearchRegistry.DEFAULT_SERVER_URL = DEFAULT_SERVER_URL
SearchRegistry.DEFAULT_SERVER_NAME = DEFAULT_SERVER_NAME

local function isLocalHost(host)
    if type(host) ~= "string" then return false end
    host = host:lower()
    if host == "localhost" or host == "::1" then return true end
    if host:match("%.local$") then return true end
    local a, b = host:match("^(%d+)%.(%d+)%.%d+%.%d+$")
    if not a then return false end
    a, b = tonumber(a), tonumber(b)
    if a == 127 or a == 10 then return true end
    if a == 192 and b == 168 then return true end
    if a == 172 and b >= 16 and b <= 31 then return true end
    return false
end

-- Validate a deep copy of a stored/file record; returns the normalized copy
-- or nil. Used by load/merge so records entering the effective config pass
-- the same gate as UI saves.
local function validatedCopy(record)
    if type(record) ~= "table" then return nil end
    local copy = koutil.tableDeepCopy(record)
    if type(copy) ~= "table" then return nil end
    local ok = SearchRegistry.validate(copy)
    if not ok then return nil end
    return copy
end

local function storedRecord(record, existing)
    local out = {
        display_name = record.display_name,
        url = record.url,
    }
    if record.kind ~= nil then
        out.kind = record.kind
        out.api_key = record.api_key
        if record.base_url ~= nil then
            out.base_url = record.base_url
        end
        return out
    end
    local headers = record.headers
    if headers == nil and type(existing) == "table" then
        headers = existing.headers
    end
    if type(headers) == "table" and next(headers) ~= nil then
        out.headers = koutil.tableDeepCopy(headers)
    end
    local tools = record.tools
    if tools == nil and type(existing) == "table" then
        tools = existing.tools
    end
    if type(tools) == "table" and #tools > 0 then
        out.tools = koutil.tableDeepCopy(tools)
    end
    return out
end

local function toConfigRecord(record, id, source)
    if type(record) ~= "table" then
        return nil
    end
    local out = {}
    koutil.tableMerge(out, record)
    out.display_name = SearchTools.displayNameFor(record, id)
    out.source = source
    return out
end

local function selectWebSearchMode(assistant, key)
    local old_key = assistant.settings:readSetting("use_websearch", "none")
    assistant.settings:saveSetting("use_websearch", key)
    assistant.updated = true
    if (old_key == "none") ~= (key == "none") then
        pcall(function() require("core/hooks").rebuildShowOnMainButtons(assistant) end)
    end
end

local function displayHost(url)
    return SearchTools.getHost(url) or url
end

----------------------------------------------------------------------
-- Load / Save
----------------------------------------------------------------------

--- Load UI MCP servers from settings.
--- Returns { tools = { [server_id] = record, ... }, _next_id = n }.
--- Corrupt JSON or a schema version mismatch starts fresh.
---@param settings table LuaSettings instance
---@return table
function SearchRegistry.load(settings)
    local raw = settings:readSetting("ui_search_tools")
    if not raw then
        return { tools = {}, _next_id = 1 }
    end

    local ok, decoded = pcall(json.decode, raw)
    if not ok or type(decoded) ~= "table" then
        logger.warn("SearchRegistry: ui_search_tools JSON corrupt, starting fresh")
        return { tools = {}, _next_id = 1 }
    end

    if decoded.schema_version ~= SCHEMA_VERSION then
        logger.warn("SearchRegistry: schema version mismatch (got ",
            tostring(decoded.schema_version), ", expected ", SCHEMA_VERSION, "), starting fresh")
        return { tools = {}, _next_id = 1 }
    end

    local tools = {}
    local max_id = 0
    if type(decoded.tools) == "table" then
        for id, record in pairs(decoded.tools) do
            if type(id) == "string"
                and (id:match("^mcp:%d+$") or SearchTools.isNativeId(id))
                and type(record) == "table" then
                local valid = validatedCopy(record)
                if valid then
                    tools[id] = valid
                    local n = id:match("^mcp:(%d+)$")
                    if n then max_id = math.max(max_id, tonumber(n)) end
                else
                    logger.warn("SearchRegistry: dropping invalid stored search server ",
                        id, SearchTools.maskUrl(tostring(record.url or "")))
                end
            end
        end
    end
    local next_id = math.max(1, math.floor(tonumber(decoded._next_id) or 1))
    if next_id <= max_id then next_id = max_id + 1 end
    decoded.tools = tools
    decoded._next_id = next_id
    return decoded
end

--- Save UI MCP servers to settings as a JSON string.
---@param settings table LuaSettings instance
---@param data table The UI search data structure (from load())
---@return boolean ok
function SearchRegistry.save(settings, data)
    local to_save = {
        schema_version = SCHEMA_VERSION,
        tools = data.tools or {},
        _next_id = data._next_id or 1,
    }

    local ok, encoded = pcall(json.encode, to_save)
    if not ok then
        logger.warn("SearchRegistry: failed to encode ui_search_tools JSON")
        return false
    end

    settings:saveSetting("ui_search_tools", encoded)
    return true
end

----------------------------------------------------------------------
-- Validate
----------------------------------------------------------------------

--- Validate a built-in provider record (DeepSeek Search): a known provider
--- kind plus an API key; the base URL is optional and defaults to the
--- provider's public endpoint.
---@param record table { kind = string, api_key = string, base_url = string|nil, display_name = string|nil }
---@return boolean ok
---@return string|nil err
local function validateNativeRecord(record)
    local provider = SearchTools.NATIVE_PROVIDERS[record.kind]
    if type(provider) ~= "table" then
        return false, T(_("Unknown search provider: %1"), tostring(record.kind))
    end

    local ok, err = DocUtils.validate_credential_field(record, "api_key", {
        required = _("API key is required."),
        whitespace = _("API key must not contain spaces."),
    })
    if not ok then
        return false, err
    end

    if record.base_url ~= nil then
        if type(record.base_url) ~= "string" then
            return false, _("Base URL must be a string.")
        end
        record.base_url = koutil.trim(record.base_url)
        if record.base_url == "" then
            record.base_url = nil
        else
            local scheme = record.base_url:match("^([^:]+)://")
            if scheme then
                record.base_url = scheme:lower() .. record.base_url:sub(#scheme + 1)
            end
            local okb, errb = DocUtils.validate_credential_field(record, "base_url", {
                scheme = _("Base URL must start with http:// or https://"),
                whitespace = _("Base URL must not contain spaces."),
            })
            if not okb then
                return false, errb
            end
            local host = SearchTools.getHost(record.base_url)
            if not host then
                return false, _("Base URL must include a host.")
            end
            local hostport = record.base_url:match("^[^:]+://([^/?#]*)") or ""
            if hostport:find("@", 1, true) then
                return false, _("Base URL must not contain credentials; the API key goes in its own field.")
            end
            if record.base_url:lower():match("^http://") and not isLocalHost(host) then
                return false, _("Base URL must use https:// (http:// is only allowed for local or private addresses).")
            end
        end
    end

    if not record.display_name then
        record.display_name = provider.display_name
    end
    return true
end

--- Validate and normalize a server record before saving.
--- Trims display_name and url; requires an http(s) URL; derives display_name
--- from the URL host when blank; plain http is only accepted for local or
--- private addresses. Records carrying a `kind` are built-in provider records
--- (no URL; see validateNativeRecord).
---@param record table { url = string, display_name = string|nil, headers = table|nil, tools = table|nil, kind = string|nil }
---@return boolean ok
---@return string|nil err
function SearchRegistry.validate(record)
    if type(record) ~= "table" then
        return false, _("Server record must be a table.")
    end

    if record.display_name ~= nil and type(record.display_name) ~= "string" then
        record.display_name = nil
    end
    if type(record.display_name) == "string" then
        record.display_name = koutil.trim(record.display_name)
        if record.display_name == "" then record.display_name = nil end
    end

    if record.kind ~= nil then
        return validateNativeRecord(record)
    end

    -- Normalize an uppercase scheme so the shared credential check and the
    -- host parser below see a canonical form.
    if type(record.url) == "string" then
        local scheme = record.url:match("^([^:]+)://")
        if scheme then
            record.url = scheme:lower() .. record.url:sub(#scheme + 1)
        end
    end

    local ok, err = DocUtils.validate_credential_field(record, "url", {
        required = _("MCP URL is required."),
        scheme = _("MCP URL must start with http:// or https://"),
        whitespace = _("MCP URL must not contain spaces."),
    })
    if not ok then
        return false, err
    end
    if record.url:find("[<>]") then
        return false, _("MCP URL still contains a placeholder; replace it with your API key.")
    end
    local host = SearchTools.getHost(record.url)
    if not host then
        return false, _("MCP URL must include a host.")
    end
    local authority = record.url:match("^[^:]+://([^/?#]*)") or ""
    if authority:find("@", 1, true) then
        return false, _("MCP URL must not contain credentials; put the API key in the query string instead.")
    end
    if record.url:lower():match("^http://") then
        if not isLocalHost(host) then
            return false, _("MCP URL must use https:// (http:// is only allowed for local or private addresses).")
        end
    end

    if record.headers ~= nil then
        if type(record.headers) ~= "table" then
            return false, _("MCP headers must be a table.")
        end
        for key, value in pairs(record.headers) do
            if type(key) ~= "string" or not key:match("^[%w%-_.]+$")
                or type(value) ~= "string" or value:find("[%c]") then
                return false, _("MCP headers must map valid header names to string values without line breaks.")
            end
        end
    end
    if record.tools ~= nil then
        if type(record.tools) ~= "table" then
            return false, _("MCP tool allowlist must be a list of tool names.")
        end
        for i = 1, #record.tools do
            local name = record.tools[i]
            if type(name) ~= "string" or name == "" then
                return false, _("MCP tool allowlist must be a list of tool names.")
            end
        end
    end

    if not record.display_name then
        record.display_name = displayHost(record.url)
    end
    return true
end

----------------------------------------------------------------------
-- Merge
----------------------------------------------------------------------

--- Merge file-based MCP servers (configuration.lua `mcp_servers`) and
--- UI-added servers into a provider_settings-shaped table.
--- File servers get keys "mcp:file:<name>"; UI servers keep their "mcp:<n>" id.
--- Copies records instead of aliasing the sources.
---@param file_config table|nil The CONFIGURATION table from configuration.lua
---@param ui_data table The decoded UI search data from SearchRegistry.load()
---@return table merged
function SearchRegistry.merge(file_config, ui_data)
    local merged = {}

    local file_servers = type(file_config) == "table" and file_config.mcp_servers or nil
    if type(file_servers) == "table" then
        for name, record in pairs(file_servers) do
            if type(name) == "string" and name ~= "" and type(record) == "table" then
                local copy = validatedCopy(record)
                if copy then
                    local id = "mcp:file:" .. name
                    if type(record.display_name) ~= "string" or record.display_name == "" then
                        copy.display_name = name
                    end
                    copy.source = "file"
                    copy.immutable = true
                    merged[id] = copy
                else
                    logger.warn("SearchRegistry: skipping invalid file MCP server ",
                        name, SearchTools.maskUrl(tostring(record.url or "")))
                end
            end
        end
    end

    if type(ui_data) == "table" and type(ui_data.tools) == "table" then
        for id, record in pairs(ui_data.tools) do
            if type(id) == "string"
                and (id:match("^mcp:%d+$") or SearchTools.isNativeId(id))
                and type(record) == "table" then
                local copy = validatedCopy(record)
                if copy then
                    copy.display_name = SearchTools.displayNameFor(copy, id)
                    copy.source = "ui"
                    merged[id] = copy
                else
                    logger.warn("SearchRegistry: skipping invalid UI search server ",
                        id, SearchTools.maskUrl(tostring(record.url or "")))
                end
            end
        end
    end

    return merged
end

----------------------------------------------------------------------
-- Mutations
----------------------------------------------------------------------

--- Add or update a UI search server record (an MCP server, or a built-in
--- provider record carrying a `kind`).
--- When id is nil a new "mcp:<n>" id is allocated; otherwise the existing
--- UI record with that id is replaced (after validating the candidate, so a
--- rejected update leaves the stored record untouched). Built-in provider
--- ids ("native:<name>") may be created on first install.
---@param data table The full UI data structure (from load())
---@param id string|nil Existing UI server id, or nil to add
---@param record table { url?, display_name?, headers?, tools?, kind?, api_key?, base_url? }
---@return string|nil id The saved server id, or nil on failure
---@return string|nil err
function SearchRegistry.upsert(data, id, record)
    if type(data) ~= "table" then
        data = { tools = {}, _next_id = 1 }
    end
    data.tools = type(data.tools) == "table" and data.tools or {}
    local native = type(id) == "string" and SearchTools.isNativeId(id)
    if id ~= nil then
        if native then
            if type(record) ~= "table" or record.kind ~= SearchTools.nativeName(id) then
                return nil, T(_("Unknown search provider: %1"), tostring(id))
            end
        elseif type(id) ~= "string" or not id:match("^mcp:%d+$") then
            return nil, T(_("Unknown MCP server: %1"), tostring(id))
        elseif not data.tools[id] then
            return nil, _("MCP server not found.")
        end
    end

    local candidate = {
        url = type(record) == "table" and record.url or nil,
        display_name = type(record) == "table" and record.display_name or nil,
        headers = type(record) == "table" and record.headers or nil,
        tools = type(record) == "table" and record.tools or nil,
        kind = type(record) == "table" and record.kind or nil,
        api_key = type(record) == "table" and record.api_key or nil,
        base_url = type(record) == "table" and record.base_url or nil,
    }
    local ok, err = SearchRegistry.validate(candidate)
    if not ok then
        return nil, err
    end

    if id == nil then
        local next_id = math.max(1, math.floor(tonumber(data._next_id) or 1))
        while data.tools["mcp:" .. tostring(next_id)] do
            next_id = next_id + 1
        end
        id = "mcp:" .. tostring(next_id)
        data._next_id = next_id + 1
    end

    data.tools[id] = storedRecord(candidate, data.tools[id])
    return id
end

--- Delete a UI MCP server by id.
---@param data table The full UI data structure (from load())
---@param id string The UI server id
---@return boolean ok
---@return string|nil err
function SearchRegistry.delete(data, id)
    if type(data) ~= "table" or type(data.tools) ~= "table" or not data.tools[id] then
        return false, _("MCP server not found.")
    end
    data.tools[id] = nil
    return true
end

--- Check whether a merged server record is deletable.
---@param record table A merged provider_settings entry for an MCP server
---@return boolean
function SearchRegistry.is_deletable(record)
    return record
        and record.source == "ui"
        and not record.immutable
end

--- List configured MCP servers (file first, then UI by numeric id).
---@param assistant table The Assistant instance
---@return table[] servers entries { id, record, source, display_name, deletable }
function SearchRegistry.listServers(assistant)
    local servers = {}
    local ps = assistant and assistant.config and assistant.config:getProviderSettings() or {}
    local file_ids, ui_ids = {}, {}
    for id, record in pairs(ps) do
        if SearchTools.isMcpId(id) and type(record) == "table"
            and type(record.url) == "string" and record.url ~= "" then
            if id:match("^mcp:file:") then
                file_ids[#file_ids + 1] = id
            else
                ui_ids[#ui_ids + 1] = id
            end
        end
    end
    table.sort(file_ids)
    table.sort(ui_ids, function(a, b)
        return (tonumber(a:match("^mcp:(%d+)$")) or 0)
            < (tonumber(b:match("^mcp:(%d+)$")) or 0)
    end)
    local function add(id)
        local record = ps[id]
        servers[#servers + 1] = {
            id = id,
            record = record,
            source = record.source,
            display_name = SearchTools.displayNameFor(record, id),
            deletable = SearchRegistry.is_deletable(record),
        }
    end
    for i = 1, #file_ids do add(file_ids[i]) end
    for i = 1, #ui_ids do add(ui_ids[i]) end
    return servers
end

----------------------------------------------------------------------
-- Install / Update (convenience wrappers for assistant integration)
----------------------------------------------------------------------

--- Save a UI MCP server (add when id is nil, update otherwise) and refresh
--- the merged configuration.
---@param assistant table The Assistant instance
---@param id string|nil Existing UI server id, or nil to add a new one
---@param url string MCP endpoint URL
---@param display_name string|nil Optional display name (blank derives from URL host)
---@param tools string[]|nil Optional tool allowlist (nil keeps an existing one)
---@return boolean ok
---@return string|nil err
---@return string|nil id
function SearchRegistry.installSearchTool(assistant, id, url, display_name, tools)
    if not assistant._ui_search_data then
        return false, _("Search tool data not initialized.")
    end

    local saved_id, err = SearchRegistry.upsert(assistant._ui_search_data, id, {
        url = url,
        display_name = display_name,
        tools = tools,
    })
    if not saved_id then
        return false, err
    end

    SearchRegistry.save(assistant.settings, assistant._ui_search_data)
    assistant.config:setSearchTool(saved_id,
        toConfigRecord(assistant._ui_search_data.tools[saved_id], saved_id, "ui"))
    if type(assistant._mcp_sessions) == "table" then
        assistant._mcp_sessions[saved_id] = nil
    end
    if assistant.settings and assistant.settings.delSetting then
        assistant.settings:delSetting(SearchTools.toolCacheKey(saved_id))
    end

    return true, nil, saved_id
end

--- Install (or update) a built-in search provider record (DeepSeek Search)
--- under its fixed "native:<name>" id and refresh the merged configuration.
---@param assistant table The Assistant instance
---@param provider_name string Provider name from SearchTools.NATIVE_PROVIDERS
---@param api_key string Provider API key
---@param base_url string|nil Optional endpoint override
---@param display_name string|nil Optional display name
---@return boolean ok
---@return string|nil err
---@return string|nil id
function SearchRegistry.installNativeSearchTool(assistant, provider_name, api_key, base_url, display_name)
    if not assistant._ui_search_data then
        return false, _("Search tool data not initialized.")
    end
    local id = SearchTools.nativeId(provider_name)
    local saved_id, err = SearchRegistry.upsert(assistant._ui_search_data, id, {
        kind = provider_name,
        api_key = api_key,
        base_url = base_url,
        display_name = display_name,
    })
    if not saved_id then
        return false, err
    end

    SearchRegistry.save(assistant.settings, assistant._ui_search_data)
    assistant.config:setSearchTool(saved_id,
        toConfigRecord(assistant._ui_search_data.tools[saved_id], saved_id, "ui"))
    if type(assistant._mcp_sessions) == "table" then
        assistant._mcp_sessions[saved_id] = nil
    end
    if assistant.settings and assistant.settings.delSetting then
        assistant.settings:delSetting(SearchTools.toolCacheKey(saved_id))
    end

    return true, nil, saved_id
end

--- Install the default (Exa) server for a user who has never configured
--- search: no MCP servers exist yet and the web-search mode was never
--- set (an explicit "none" counts as configured). Returns the new
--- server id, or nil when the default does not apply. Callers must
--- re-merge before building the effective config.
---@param assistant table The Assistant instance
---@param merged_search table merged MCP servers (file + UI)
---@return string|nil id
function SearchRegistry.ensureDefaultServer(assistant, merged_search)
    if not assistant or not assistant.settings
        or type(assistant.settings.readSetting) ~= "function" then
        return nil
    end
    if assistant.settings:readSetting("use_websearch") ~= nil then
        return nil
    end
    if type(merged_search) == "table" and next(merged_search) ~= nil then
        return nil
    end
    if not assistant._ui_search_data then return nil end
    local id = SearchRegistry.upsert(assistant._ui_search_data, nil, {
        url = DEFAULT_SERVER_URL,
        display_name = DEFAULT_SERVER_NAME,
    })
    if not id then return nil end
    SearchRegistry.save(assistant.settings, assistant._ui_search_data)
    return id
end

--- Delete a UI MCP server, refresh the merged configuration, and fall the
--- selection back to "none" when the deleted server was the active mode.
---@param assistant table The Assistant instance
---@param id string The UI server id
---@return boolean ok
---@return string|nil err
function SearchRegistry.deleteSearchTool(assistant, id)
    if not assistant._ui_search_data then
        return false, _("Search tool data not initialized.")
    end

    local ok, err = SearchRegistry.delete(assistant._ui_search_data, id)
    if not ok then
        return false, err
    end

    SearchRegistry.save(assistant.settings, assistant._ui_search_data)
    assistant.config:deleteSearchTool(id)
    if type(assistant._mcp_sessions) == "table" then
        assistant._mcp_sessions[id] = nil
    end
    if assistant.settings and assistant.settings.delSetting then
        assistant.settings:delSetting(SearchTools.toolCacheKey(id))
    end
    if assistant.settings:readSetting("use_websearch", "none") == id then
        selectWebSearchMode(assistant, SearchTools.NONE)
    end

    return true
end

----------------------------------------------------------------------
-- Connection test
----------------------------------------------------------------------

-- Some hosted endpoints list tools without a key but reject every
-- tool call, so a bare-URL test success would be misleading. Those
-- hosts get a warning line; keyless-capable endpoints (Exa free
-- tier, Firecrawl keyless row) get none.
local function missingKeyHint(url)
    local host = SearchTools.getHost(url)
    if type(host) ~= "string" then return nil end
    host = host:lower()
    if host == "mcp.serpapi.com" then
        local path = url:match("^[^:]+://[^/]+(/[^?#]*)") or ""
        if path == "/mcp" or path == "/mcp/" then
            return _("No SerpApi API key in the URL path; "
                .. "search and extract calls will fail until one is added.")
        end
    elseif host == "mcp.tavily.com" then
        if not url:find("tavilyApiKey=", 1, true) then
            return _("No Tavily API key in the URL (tavilyApiKey=...); "
                .. "search calls will fail until one is added.")
        end
    end
    return nil
end

--- Probe an MCP endpoint: initialize handshake + tools/list.
---@param url string MCP endpoint URL
---@param trap_widget string|table|nil trap message or shared widget
---@param transport function|nil Optional injected transport (tests)
---@return table|nil report { name, version, tools = string[], warning = string|nil }
---@return string|nil err
function SearchRegistry.testServer(url, trap_widget, transport)
    local record = { url = url }
    local ok, err = SearchRegistry.validate(record)
    if not ok then
        return nil, err
    end
    local client = McpClient:new{ url = record.url, transport = transport }
    local tools, list_err = client:listTools(trap_widget)
    if not tools then
        return nil, list_err
    end
    local info = type(client.server_info) == "table" and client.server_info or {}
    local names = {}
    for i = 1, #tools do
        names[i] = tools[i].name
    end
    return {
        name = ASUtils.json_default(info.name, ""),
        version = ASUtils.json_default(info.version, ""),
        tools = names,
        warning = missingKeyHint(record.url),
    }
end

--- Run a connection test from the add/edit dialog: online check, cancellable
--- subprocess, and a success/failure InfoMessage. The URL is never persisted.
---@param url string MCP endpoint URL
function SearchRegistry.testConnection(url)
    NetUtils.runWhenOnlineFast(function()
        Trapper:wrap(function()
            local trap = InfoMessage:new{
                face = Font:getFace("xx_smallinfofont"),
                text = T(_("Connecting to %1 ..."), SearchTools.maskUrl(url)),
            }
            UIManager:show(trap)
            local report, err = SearchRegistry.testServer(url, trap)
            UIManager:close(trap)
            if err == NetUtils.HANDLERCODE.CODE_CANCELLED then
                return
            end
            if not report then
                UIManager:show(InfoMessage:new{
                    icon = "notice-warning",
                    face = Font:getFace("xx_smallinfofont"),
                    text = T(_("Connection test failed: %1"), tostring(err)),
                })
                return
            end
            local server_name = report.name
            if server_name == "" then
                server_name = SearchTools.getHost(url) or _("MCP server")
            end
            local version = report.version ~= "" and (" " .. report.version) or ""
            local tools_line = #report.tools > 0 and table.concat(report.tools, ", ") or _("(none)")
            local lines = {
                _("Connection test successful."),
                "",
                T(_("Server: %1"), server_name .. version),
                T(_("Tools: %1"), tools_line),
            }
            if report.warning then
                lines[#lines + 1] = ""
                lines[#lines + 1] = report.warning
            end
            UIManager:show(InfoMessage:new{
                face = Font:getFace("xx_smallinfofont"),
                text = table.concat(lines, "\n"),
            })
        end)
    end)
end

----------------------------------------------------------------------
-- Menu
----------------------------------------------------------------------

local function normalizeServerUrl(url)
    return tostring(url or ""):gsub("/+$", "")
end

local function findServerByUrl(assistant, url)
    local target = normalizeServerUrl(url)
    for _, server in ipairs(SearchRegistry.listServers(assistant)) do
        if normalizeServerUrl(server.record.url) == target then
            return server
        end
    end
    return nil
end

-- The configured built-in provider entry ("native:<name>") as a server
-- record shaped like a listServers() entry, or nil when not installed.
local function findNativeServer(assistant, name)
    local id = SearchTools.nativeId(name)
    local record = assistant.config:getProvider(id)
    if type(record) ~= "table" then
        return nil
    end
    return {
        id = id,
        record = record,
        source = record.source,
        display_name = SearchTools.displayNameFor(record, id),
        deletable = SearchRegistry.is_deletable(record),
    }
end

local function rememberMenu(assistant, menu)
    if type(menu) == "table" and menu.updateItems then
        assistant._menu_instance = menu
    end
end

-- Build the MCP Server submenu page (server rows + Add line). The table
-- carries KOReader's refresh-on-back contract: when TouchMenu pops back
-- to this page it calls refresh_func, so servers added or deleted while
-- deeper pages (preset picker, edit dialog) were open show up at once.
local function buildServerSubItems(assistant)
    local items = SearchRegistry.getMcpServerMenuItems(assistant)
    table.insert(items, SearchRegistry.getAddMcpServerMenuItem(assistant))
    ---@cast items table
    items.needs_refresh = true
    items.refresh_func = function()
        return buildServerSubItems(assistant)
    end
    return items
end

local function isServerListPage(page)
    if type(page) ~= "table" then return false end
    for i = 1, #page do
        local item = page[i]
        if type(item) == "table" and item.text == _("Add MCP Server") then
            return true
        end
    end
    return false
end

-- Swap the cached MCP Server submenu page (wherever it sits in the menu
-- stack) for a freshly built one and re-render the current page, so adds,
-- edits, and deletes made in dialogs over the menu are reflected at once.
local function refreshMcpMenu(assistant, menu)
    menu = menu or assistant._menu_instance
    if type(menu) ~= "table" or not menu.updateItems then return end
    local fresh = buildServerSubItems(assistant)
    if isServerListPage(menu.item_table) then
        menu.item_table = fresh
    elseif type(menu.item_table_stack) == "table" then
        for i = #menu.item_table_stack, 1, -1 do
            if isServerListPage(menu.item_table_stack[i]) then
                menu.item_table_stack[i] = fresh
                break
            end
        end
    end
    menu:updateItems()
end

local function serverEditDeleteDialog(assistant, server, menu)
    local dialog
    dialog = ButtonDialog:new{
        title = T(_("%1 - choose an action"), server.display_name),
        buttons = {{
            {
                text = _("Cancel"),
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = _("Edit"),
                callback = function()
                    UIManager:close(dialog)
                    local record = assistant._ui_search_data
                        and assistant._ui_search_data.tools[server.id] or nil
                    if type(record) == "table" and record.kind then
                        SearchRegistry.showNativeSearchDialog(assistant, record.kind, server.id)
                    else
                        SearchRegistry.showWebSearchDialog(assistant, server.id)
                    end
                end,
            },
            {
                text = _("Delete"),
                callback = function()
                    SearchRegistry.deleteSearchTool(assistant, server.id)
                    UIManager:close(dialog)
                    refreshMcpMenu(assistant, menu)
                end,
            },
        }},
    }
    UIManager:show(dialog)
end

local function serverInfoDialog(server)
    UIManager:show(InfoMessage:new{
        face = Font:getFace("smallinfofont"),
        text = T(_("Configured in configuration.lua:\n%1"),
            SearchTools.maskUrl(server.record.url or "")),
    })
end

--- Menu rows for the MCP Server submenu: the keyless rows first
--- (Exa, then Firecrawl; check icon shows when its server is the
--- applied one), then every other configured server. Tapping a row
--- selects that server; tapping the
--- selected row again turns web search off. Long-press edits/deletes UI
--- servers.
---@param assistant table The Assistant instance
---@return table[] items menu item specs
function SearchRegistry.getMcpServerMenuItems(assistant)
    local items = {}

    -- None sits at the top: selecting it means no network tools are offered.
    -- Rows use TouchMenu's native radio widget: checked_func drives the
    -- mark and TouchMenu re-renders the page after each tap.
    table.insert(items, {
        text_func = function()
            return _("None")
        end,
        radio = true,
        checked_func = function()
            return assistant.settings:readSetting("use_websearch", "none") == SearchTools.NONE
        end,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            rememberMenu(assistant, touchmenu_instance)
            selectWebSearchMode(assistant, SearchTools.NONE)
        end,
    })

    local function makeServerRow(server, label)
        return {
            text_func = function()
                return label or server.display_name
            end,
            radio = true,
            checked_func = function()
                return assistant.settings:readSetting("use_websearch", "none") == server.id
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                rememberMenu(assistant, touchmenu_instance)
                local cur = assistant.settings:readSetting("use_websearch", "none")
                selectWebSearchMode(assistant,
                    cur == server.id and SearchTools.NONE or server.id)
            end,
            hold_callback = function(touchmenu_instance)
                rememberMenu(assistant, touchmenu_instance)
                if server.deletable then
                    serverEditDeleteDialog(assistant, server, touchmenu_instance)
                else
                    serverInfoDialog(server)
                end
            end,
        }
    end

    -- Keyless rows (Exa, then Firecrawl): resolved dynamically on
    -- each interaction so the same row installs the server first
    -- and toggles it afterwards.
    local keyless_urls = {}
    for i = 1, #KEYLESS_SERVERS do
        local srv = KEYLESS_SERVERS[i]
        keyless_urls[normalizeServerUrl(srv.url)] = true
        table.insert(items, {
            text_func = function()
                return srv.name
            end,
            radio = true,
            checked_func = function()
                local server = findServerByUrl(assistant, srv.url)
                local cur = assistant.settings:readSetting("use_websearch", "none")
                return server ~= nil and cur == server.id
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                rememberMenu(assistant, touchmenu_instance)
                local server = findServerByUrl(assistant, srv.url)
                local cur = assistant.settings:readSetting("use_websearch", "none")
                if server then
                    selectWebSearchMode(assistant,
                        cur == server.id and SearchTools.NONE or server.id)
                    return
                end
                local ok, err, id = SearchRegistry.installSearchTool(
                    assistant, nil, srv.url, srv.name)
                if not ok or not id then
                    UIManager:show(InfoMessage:new{
                        icon = "notice-warning",
                        text = err or _("Failed to save search tool."),
                    })
                    return
                end
                selectWebSearchMode(assistant, id)
            end,
            hold_callback = function(touchmenu_instance)
                rememberMenu(assistant, touchmenu_instance)
                local server = findServerByUrl(assistant, srv.url)
                if server and server.deletable then
                    serverEditDeleteDialog(assistant, server, touchmenu_instance)
                elseif server then
                    serverInfoDialog(server)
                else
                    UIManager:show(InfoMessage:new{
                        face = Font:getFace("smallinfofont"),
                        text = srv.hint(),
                    })
                end
            end,
        })
    end

    -- Built-in provider rows (DeepSeek Search): an unconfigured row opens
    -- the API-key dialog, a configured row toggles the selection, and a
    -- long-press edits or deletes it like any other server row.
    for i = 1, #SearchTools.NATIVE_PROVIDER_ORDER do
        local name = SearchTools.NATIVE_PROVIDER_ORDER[i]
        local provider = SearchTools.NATIVE_PROVIDERS[name]
        local id = SearchTools.nativeId(name)
        table.insert(items, {
            text_func = function()
                return provider.display_name
            end,
            radio = true,
            checked_func = function()
                return assistant.settings:readSetting("use_websearch", "none") == id
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                rememberMenu(assistant, touchmenu_instance)
                local cur = assistant.settings:readSetting("use_websearch", "none")
                local server = findNativeServer(assistant, name)
                if server then
                    selectWebSearchMode(assistant,
                        cur == id and SearchTools.NONE or id)
                    return
                end
                SearchRegistry.showNativeSearchDialog(assistant, name, nil)
            end,
            hold_callback = function(touchmenu_instance)
                rememberMenu(assistant, touchmenu_instance)
                local server = findNativeServer(assistant, name)
                if server and server.deletable then
                    serverEditDeleteDialog(assistant, server, touchmenu_instance)
                else
                    UIManager:show(InfoMessage:new{
                        face = Font:getFace("smallinfofont"),
                        text = T(_("Uses your %1 API key."), provider.display_name),
                    })
                end
            end,
        })
    end

    for _, server in ipairs(SearchRegistry.listServers(assistant)) do
        if not keyless_urls[normalizeServerUrl(server.record.url)] then
            table.insert(items, makeServerRow(server))
        end
    end
    return items
end

--- The single "Add MCP Server" menu line inside the MCP Server submenu;
--- opens the endpoint preset picker.
---@param assistant table The Assistant instance
---@return table menu item spec
function SearchRegistry.getAddMcpServerMenuItem(assistant)
    return {
        text = _("Add MCP Server"),
        keep_menu_open = true,
        sub_item_table_func = function()
            local presets = {}
            for i = 1, #MCP_PRESETS do
                local preset = MCP_PRESETS[i]
                table.insert(presets, {
                    text = preset.name,
                    keep_menu_open = true,
                    callback = function(touchmenu_instance)
                        rememberMenu(assistant, touchmenu_instance)
                        SearchRegistry.showWebSearchDialog(assistant, nil, preset)
                    end,
                })
            end
            table.insert(presets, {
                text = _("Custom URL"),
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    rememberMenu(assistant, touchmenu_instance)
                    SearchRegistry.showWebSearchDialog(assistant, nil, nil)
                end,
            })
            return presets
        end,
    }
end

--- Top-level "MCP Server" menu entry for the main AI Assistant menu; its
--- submenu lists the server rows and the Add MCP Server line.
---@param assistant table The Assistant instance
---@return table menu item spec
function SearchRegistry.getMcpServerMenuItem(assistant)
    return {
        text_func = function()
            local key = assistant.settings:readSetting("use_websearch", "none")
            local label = _("None")
            if SearchTools.isMcpId(key) or SearchTools.isNativeId(key) then
                local record = assistant.config:getProvider(key)
                if type(record) == "table" then
                    label = SearchTools.displayNameFor(record, key)
                end
            elseif key == SearchTools.BUILTIN then
                label = _("Model Built-In")
            end
            return T(_("MCP Server %1 %2"), "▸", label)
        end,
        keep_menu_open = true,
        hold_callback = function()
            UIManager:show(InfoMessage:new{
                text = _("Improves response accuracy with real-time web results. \nNote: Higher token usage and additional API charges apply."),
            })
        end,
        sub_item_table_func = function()
            return buildServerSubItems(assistant)
        end,
    }
end

----------------------------------------------------------------------
-- Add/Edit dialog
----------------------------------------------------------------------

--- Show the add/edit dialog for an MCP server.
--- @param assistant table The Assistant instance
--- @param server_id string|nil Existing UI server id (edit), or nil to add
--- @param preset table|nil Preset { name, url, tools? } used to prefill a new server
function SearchRegistry.showWebSearchDialog(assistant, server_id, preset)
    local existing = server_id and assistant._ui_search_data
        and assistant._ui_search_data.tools[server_id] or nil
    local default_name = ""
    local default_url = ""
    local title
    if existing then
        default_name = existing.display_name or ""
        default_url = existing.url or ""
        title = T(_("Edit %1"), SearchTools.displayNameFor(existing, server_id))
    elseif preset then
        default_name = preset.name or ""
        default_url = preset.url or ""
        title = T(_("Add %1"), preset.name or _("MCP Server"))
    else
        title = _("Add MCP Server")
    end

    local dialog
    local function readFields()
        return DocUtils.trimDialogFields(dialog)
    end
    local buttons = {{
        {
            text = _("Cancel"),
            callback = function() UIManager:close(dialog) end,
        },
        {
            id = "test",
            text = _("Test"),
            enabled_func = function()
                if not dialog then return false end
                local fields = dialog:getFields()
                return koutil.trim(fields[2] or "") ~= ""
            end,
            callback = function()
                local fields = readFields()
                local url = fields[2]
                if url == "" then return end
                SearchRegistry.testConnection(url)
            end,
        },
        {
            text = _("OK"),
            is_enter_default = true,
            callback = function()
                local fields = readFields()
                local display_name = fields[1]
                local url = fields[2]
                local ok, err = SearchRegistry.installSearchTool(
                    assistant, server_id, url, display_name,
                    not server_id and preset and preset.tools or nil)
                if not ok then
                    UIManager:show(InfoMessage:new{
                        icon = "notice-warning",
                        text = err or _("Failed to save search tool."),
                    })
                    return
                end
                UIManager:close(dialog)
                refreshMcpMenu(assistant)
                -- Refresh settings if open
                if assistant._provider_dialog then
                    UIManager:close(assistant._provider_dialog)
                    assistant._provider_dialog = nil
                    UIManager:scheduleIn(0.15, function()
                        require("dialogs/settings_menu").showProviderDialog(assistant)
                    end)
                end
            end,
        },
    }}

    local MultiInputDialog = require("ui/widget/multiinputdialog")
    dialog = MultiInputDialog:new{
        title = title,
        fields = {
            { description = _("Display Name"),
              hint = _("Optional; defaults to the URL host"), text = default_name },
            { description = _("MCP URL"),
              hint = "https://.../mcp", text = default_url },
        },
        buttons = buttons,
    }
    UIManager:show(dialog)
end

--- Show the API-key dialog for a built-in search provider (DeepSeek Search).
--- @param assistant table The Assistant instance
--- @param provider_name string Provider name from SearchTools.NATIVE_PROVIDERS
--- @param server_id string|nil Existing UI record id (edit), or nil to add
function SearchRegistry.showNativeSearchDialog(assistant, provider_name, server_id)
    local provider = SearchTools.NATIVE_PROVIDERS[provider_name]
    if type(provider) ~= "table" then return end
    local existing = server_id and assistant._ui_search_data
        and assistant._ui_search_data.tools[server_id] or nil
    local default_key = type(existing) == "table" and existing.api_key or ""
    local title
    if existing then
        title = T(_("Edit %1"), provider.display_name)
    else
        title = T(_("Add %1"), provider.display_name)
    end

    local dialog
    local buttons = {{
        {
            text = _("Cancel"),
            callback = function() UIManager:close(dialog) end,
        },
        {
            text = _("OK"),
            is_enter_default = true,
            callback = function()
                local fields = DocUtils.trimDialogFields(dialog)
                local ok, err, id = SearchRegistry.installNativeSearchTool(
                    assistant, provider_name, fields[1], nil,
                    existing and existing.display_name or nil)
                if not ok then
                    UIManager:show(InfoMessage:new{
                        icon = "notice-warning",
                        text = err or _("Failed to save search tool."),
                    })
                    return
                end
                UIManager:close(dialog)
                if not existing then
                    selectWebSearchMode(assistant, id)
                end
                refreshMcpMenu(assistant)
                -- Refresh settings if open
                if assistant._provider_dialog then
                    UIManager:close(assistant._provider_dialog)
                    assistant._provider_dialog = nil
                    UIManager:scheduleIn(0.15, function()
                        require("dialogs/settings_menu").showProviderDialog(assistant)
                    end)
                end
            end,
        },
    }}

    local MultiInputDialog = require("ui/widget/multiinputdialog")
    dialog = MultiInputDialog:new{
        title = title,
        fields = {
            { description = _("API Key"),
              hint = "sk-...", text = default_key },
        },
        buttons = buttons,
    }
    UIManager:show(dialog)
end

return SearchRegistry
