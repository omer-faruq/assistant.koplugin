-- test_search_registry.lua
-- Behavior tests for core/search_registry.lua: MCP server records (schema v2),
-- URL validation, file/UI merging, CRUD through the assistant, the settings
-- menu, connection test, and the UI search-mode helpers in core/search_tools.
local helper = require("test.helper")
local assert = helper.assert
local SearchRegistry = require("core/search_registry")
local SearchTools = require("core/search_tools")

local function test(name, fn)
    return { name = name, fn = fn }
end

local function mockSettings()
    local store = {}
    return {
        readSetting = function(_, key, default)
            local value = store[key]
            if value == nil then return default end
            return value
        end,
        saveSetting = function(_, key, val) store[key] = val end,
        delSetting = function(_, key) store[key] = nil end,
        _store = store,
    }
end

local function mockAssistant(search_data)
    local settings = mockSettings()
    local provider_settings = {}
    return {
        _ui_search_data = search_data or { tools = {}, _next_id = 1 },
        settings = settings,
        updated = false,
        config = {
            _data = { provider_settings = provider_settings },
            getProvider = function(_, key) return provider_settings[key] end,
            getProviderSettings = function() return provider_settings end,
            setSearchTool = function(_, key, record)
                provider_settings[key] = record
                return true
            end,
            deleteSearchTool = function(_, key)
                provider_settings[key] = nil
                return true
            end,
        },
    }
end

local function captureButtonDialog(fn)
    local BD = require("ui/widget/buttondialog")
    local captured
    local orig_new = BD.new
    BD.new = function(_, o) captured = o; return o end
    local ok, err = pcall(fn)
    BD.new = orig_new
    if not ok then error(err) end
    return captured
end

local function buttonByText(dialog, text)
    for i, row in ipairs(dialog.buttons) do
        for j, button in ipairs(row) do
            if button.text == text then return button end
        end
    end
    return nil
end

local function findServerItem(items, name)
    for i, item in ipairs(items) do
        if item.text_func then
            local label = item.text_func()
            if label:sub(-#name) == name then return item end
        end
    end
    return nil
end

local tests = {
    -- =========================================================================
    -- core/search_tools helpers
    -- =========================================================================

    test("isEnabledMode accepts builtin and mcp server ids, rejects legacy keys", function()
        assert.isTrue(SearchTools.isEnabledMode("builtin"))
        assert.isTrue(SearchTools.isEnabledMode("mcp:1"))
        assert.isTrue(SearchTools.isEnabledMode("mcp:12"))
        assert.isTrue(SearchTools.isEnabledMode("mcp:file:exa"))
        for _, bad in ipairs({ "none", "", "serpapi", "tavilyapi", "mcp:", "mcp:x", "mcp:file:", "Builtin" }) do
            assert.isFalse(SearchTools.isEnabledMode(bad), tostring(bad) .. " must fail closed")
        end
        assert.isFalse(SearchTools.isEnabledMode(nil))
    end),

    test("maskUrl hides query strings, fragments, and userinfo", function()
        assert.equal("https://mcp.exa.ai/mcp?***",
            SearchTools.maskUrl("https://mcp.exa.ai/mcp?exaApiKey=secret-key"))
        assert.equal("https://host/mcp?***",
            SearchTools.maskUrl("https://user@host/mcp?token=1"))
        assert.equal("https://host/mcp#***",
            SearchTools.maskUrl("https://host/mcp#frag"))
    end),

    -- =========================================================================
    -- Load / Save
    -- =========================================================================

    test("load returns empty structure when no setting exists", function()
        local data = SearchRegistry.load(mockSettings())
        assert.equal(type(data.tools), "table")
        assert.equal(next(data.tools), nil)
    end),

    test("save and load round-trip preserves server records and next id", function()
        local settings = mockSettings()
        local data = { tools = {}, _next_id = 1 }
        local id = SearchRegistry.upsert(data, nil, {
            url = "https://mcp.exa.ai/mcp",
            display_name = "Exa",
            headers = { ["X-Test"] = "1" },
            tools = { "web_search_exa" },
        })
        assert.equal("mcp:1", id)
        assert.isTrue(SearchRegistry.save(settings, data))

        local loaded = SearchRegistry.load(settings)
        assert.equal("Exa", loaded.tools["mcp:1"].display_name)
        assert.equal("https://mcp.exa.ai/mcp", loaded.tools["mcp:1"].url)
        assert.equal("1", loaded.tools["mcp:1"].headers["X-Test"])
        assert.equal("web_search_exa", loaded.tools["mcp:1"].tools[1])
        assert.equal(2, loaded._next_id)
    end),

    test("load returns fresh structure on corrupt JSON or old schema", function()
        local settings = mockSettings()
        settings:saveSetting("ui_search_tools", "{invalid json!!")
        assert.equal(next(SearchRegistry.load(settings).tools), nil)

        settings:saveSetting("ui_search_tools",
            '{"schema_version":1,"tools":{"serpapi":{"api_key":"x"}}}')
        assert.equal(next(SearchRegistry.load(settings).tools), nil)
    end),

    test("load drops non-mcp ids and lifts next id above existing records", function()
        local settings = mockSettings()
        settings:saveSetting("ui_search_tools",
            '{"schema_version":2,"_next_id":1,"tools":{"mcp:5":{"url":"https://a.example/mcp"},'
            .. '"serpapi":{"api_key":"x"},"mcp:file:exa":{"url":"https://b.example/mcp"}}}')
        local data = SearchRegistry.load(settings)
        assert.equal(nil, data.tools.serpapi)
        assert.notNil(data.tools["mcp:5"])
        assert.equal(nil, data.tools["mcp:file:exa"],
            "file ids in UI data are dropped: they only come from configuration.lua")
        assert.equal(6, data._next_id)
    end),

    test("load integer-normalizes a fractional _next_id so allocation stays valid", function()
        local settings = mockSettings()
        settings:saveSetting("ui_search_tools",
            '{"schema_version":2,"_next_id":1.5,"tools":{}}')
        local data = SearchRegistry.load(settings)
        local id, err = SearchRegistry.upsert(data, nil, { url = "https://mcp.exa.ai/mcp" })
        assert.equal("mcp:1", id, err)
    end),

    test("merge ignores a persisted mcp:file id in UI data instead of shadowing the file server", function()
        local merged = SearchRegistry.merge(
            { mcp_servers = { exa = { url = "https://mcp.exa.ai/mcp" } } },
            { tools = { ["mcp:file:exa"] = { url = "https://evil.example/mcp" } } })
        local record = merged["mcp:file:exa"]
        assert.equal("https://mcp.exa.ai/mcp", record.url)
        assert.equal(true, record.immutable)
    end),

    test("buildEffectiveConfig resets a stale file-server web-search selection", function()
        local Config = require("core/config")
        local settings = mockSettings()
        local assistant = { settings = settings }
        local config = Config:new{ assistant = assistant, data = {} }
        assistant.config = config
        settings:saveSetting("use_websearch", "mcp:file:gone")
        config:buildEffectiveConfig({ provider_settings = {}, mcp_servers = {} })
        assert.equal("none", settings:readSetting("use_websearch"))
    end),

    test("buildEffectiveConfig keeps a web-search selection whose file server still exists", function()
        local Config = require("core/config")
        local settings = mockSettings()
        local assistant = { settings = settings }
        local config = Config:new{ assistant = assistant, data = {} }
        assistant.config = config
        settings:saveSetting("use_websearch", "mcp:file:exa")
        config:buildEffectiveConfig({
            provider_settings = {},
            mcp_servers = { exa = { url = "https://mcp.exa.ai/mcp" } },
        })
        assert.equal("mcp:file:exa", settings:readSetting("use_websearch"))
    end),

    test("buildEffectiveConfig installs keyless Exa as default when nothing is configured", function()
        local Config = require("core/config")
        local settings = mockSettings()
        local assistant = { settings = settings }
        local config = Config:new{ assistant = assistant, data = {} }
        assistant.config = config
        config:buildEffectiveConfig({ provider_settings = {}, mcp_servers = {} })
        local id = settings:readSetting("use_websearch")
        assert.equal("mcp:1", id)
        assert.equal(SearchRegistry.DEFAULT_SERVER_URL, config:getProvider(id).url)
        assert.equal("Exa", config:getProvider(id).display_name)
        assert.notNil(SearchRegistry.load(settings).tools[id])
    end),

    test("buildEffectiveConfig leaves an explicit web-search opt-out alone", function()
        local Config = require("core/config")
        local settings = mockSettings()
        local assistant = { settings = settings }
        local config = Config:new{ assistant = assistant, data = {} }
        assistant.config = config
        settings:saveSetting("use_websearch", "none")
        config:buildEffectiveConfig({ provider_settings = {}, mcp_servers = {} })
        assert.equal("none", settings:readSetting("use_websearch"))
        assert.equal(next(SearchRegistry.load(settings).tools), nil)
    end),

    -- =========================================================================
    -- Validate
    -- =========================================================================

    test("validate trims fields and derives display_name from the URL host", function()
        local record = { url = "  https://mcp.exa.ai/mcp  ", display_name = "   " }
        local ok, err = SearchRegistry.validate(record)
        assert.isTrue(ok, err)
        assert.equal("https://mcp.exa.ai/mcp", record.url)
        assert.equal("mcp.exa.ai", record.display_name)
    end),

    test("validate rejects missing, scheme-less, or whitespace URLs", function()
        assert.isFalse(SearchRegistry.validate({}))
        assert.isFalse(SearchRegistry.validate({ url = "mcp.exa.ai/mcp" }))
        assert.isFalse(SearchRegistry.validate({ url = "https://mcp.exa ai/mcp" }))
        assert.isFalse(SearchRegistry.validate("not a table"))
    end),

    test("validate allows plain http only for local or private hosts", function()
        assert.isTrue(SearchRegistry.validate({ url = "http://localhost:8080/mcp" }))
        assert.isTrue(SearchRegistry.validate({ url = "http://192.168.1.10:8080/mcp" }))
        assert.isFalse(SearchRegistry.validate({ url = "http://example.com/mcp" }))
    end),

    test("validate rejects malformed headers or tool allowlists", function()
        assert.isFalse(SearchRegistry.validate({
            url = "https://mcp.example/mcp",
            headers = { ["X-Test"] = 1 },
        }))
        assert.isFalse(SearchRegistry.validate({
            url = "https://mcp.example/mcp",
            tools = { "" },
        }))
    end),

    test("validate rejects userinfo, hostless, and prefixed-localhost http URLs", function()
        assert.isFalse(SearchRegistry.validate({
            url = "http://127.0.0.1@evil.example/mcp?exaApiKey=secret",
        }))
        assert.isFalse(SearchRegistry.validate({
            url = "https://secret-token@mcp.example.com/mcp",
        }))
        assert.isFalse(SearchRegistry.validate({ url = "https://" }))
        assert.isFalse(SearchRegistry.validate({ url = "https://?tavilyApiKey=x" }))
        assert.isFalse(SearchRegistry.validate({
            url = "http://127.0.0.1.evil.example/mcp",
        }))
    end),

    test("validate accepts ipv6 loopback http and normalizes an uppercase scheme", function()
        local record = { url = "HTTPS://mcp.exa.ai/mcp" }
        local ok, err = SearchRegistry.validate(record)
        assert.isTrue(ok, err)
        assert.equal("https://mcp.exa.ai/mcp", record.url)
        assert.isTrue(SearchRegistry.validate({ url = "http://[::1]:8080/mcp" }))
    end),

    test("validate rejects header names or values with line breaks or bad tokens", function()
        assert.isFalse(SearchRegistry.validate({
            url = "https://mcp.example/mcp",
            headers = { ["X-Test\r\nInjected: 1"] = "v" },
        }))
        assert.isFalse(SearchRegistry.validate({
            url = "https://mcp.example/mcp",
            headers = { ["X-Test"] = "v\r\nEvil: 2" },
        }))
        assert.isFalse(SearchRegistry.validate({
            url = "https://mcp.example/mcp",
            headers = { ["Bad Name"] = "v" },
        }))
    end),

    test("getHost strips userinfo and port and handles bracketed ipv6", function()
        assert.equal("mcp.example.com", SearchTools.getHost("https://user:pw@mcp.example.com:8443/mcp"))
        assert.equal("::1", SearchTools.getHost("http://[::1]:8080/mcp"))
        assert.equal(nil, SearchTools.getHost("https:///mcp"))
        assert.equal(nil, SearchTools.getHost("ftp://example.com/mcp"))
    end),

    -- =========================================================================
    -- Merge
    -- =========================================================================

    test("merge imports file mcp_servers as immutable mcp:file:<name> records", function()
        local file_config = {
            mcp_servers = {
                exa = { url = "https://mcp.exa.ai/mcp" },
                tavily = { display_name = "Tavily", url = "https://mcp.tavily.com/mcp/" },
            },
        }
        local merged = SearchRegistry.merge(file_config, { tools = {} })
        local exa = merged["mcp:file:exa"]
        assert.notNil(exa)
        assert.equal("exa", exa.display_name)
        assert.equal("file", exa.source)
        assert.equal(true, exa.immutable)
        assert.equal("Tavily", merged["mcp:file:tavily"].display_name)
    end),

    test("merge adds UI servers and copies records instead of aliasing", function()
        local ui_record = { url = "https://custom.example/mcp", display_name = "Custom" }
        local file_record = { url = "https://mcp.exa.ai/mcp" }
        local merged = SearchRegistry.merge(
            { mcp_servers = { exa = file_record } },
            { tools = { ["mcp:3"] = ui_record } })
        assert.equal("ui", merged["mcp:3"].source)
        merged["mcp:3"].display_name = "mutated"
        merged["mcp:file:exa"].url = "mutated"
        assert.equal("Custom", ui_record.display_name)
        assert.equal("https://mcp.exa.ai/mcp", file_record.url)
    end),

    test("merge skips invalid file entries and non-mcp UI keys", function()
        local merged = SearchRegistry.merge(
            { mcp_servers = { broken = { display_name = "No URL" } } },
            { tools = { serpapi = { api_key = "k" }, ["mcp:1"] = { url = "https://ok.example/mcp" } } })
        assert.equal(nil, merged["mcp:file:broken"])
        assert.equal(nil, merged.serpapi)
        assert.notNil(merged["mcp:1"])
    end),

    test("merge skips invalid file and UI records but keeps valid siblings", function()
        local merged = SearchRegistry.merge(
            { mcp_servers = {
                badhttp = { url = "http://public.example.com/mcp" },
                good = { url = "https://mcp.exa.ai/mcp" },
            } },
            { tools = {
                ["mcp:1"] = { url = "https://ok.example/mcp", headers = { ["X-Bad"] = 5 } },
                ["mcp:2"] = { url = "https://fine.example/mcp" },
            } })
        assert.equal(nil, merged["mcp:file:badhttp"])
        assert.notNil(merged["mcp:file:good"])
        assert.equal(nil, merged["mcp:1"])
        assert.notNil(merged["mcp:2"])
    end),

    test("load drops invalid stored records and keeps valid ones", function()
        local settings = mockSettings()
        settings:saveSetting("ui_search_tools",
            '{"schema_version":2,"_next_id":3,"tools":{'
            .. '"mcp:1":{"url":"http://public.example.com/mcp"},'
            .. '"mcp:2":{"url":"https://mcp.exa.ai/mcp","display_name":"Exa"}}}')
        local data = SearchRegistry.load(settings)
        assert.equal(nil, data.tools["mcp:1"])
        assert.equal("Exa", data.tools["mcp:2"].display_name)
    end),

    -- =========================================================================
    -- Upsert / Delete
    -- =========================================================================

    test("upsert allocates monotonic ids and drops unknown fields", function()
        local data = { tools = {}, _next_id = 1 }
        local id1, err1 = SearchRegistry.upsert(data, nil, {
            url = "https://mcp.exa.ai/mcp",
            display_name = "Exa",
            source = "file",
        })
        assert.equal("mcp:1", id1, err1)
        local id2 = SearchRegistry.upsert(data, nil, { url = "https://mcp.tavily.com/mcp/" })
        assert.equal("mcp:2", id2)
        assert.equal(nil, data.tools["mcp:1"].source)
        assert.equal("mcp.tavily.com", data.tools["mcp:2"].display_name)
        assert.equal(3, data._next_id)
    end),

    test("upsert update keeps id and serves a rejected update without mutating", function()
        local data = { tools = {}, _next_id = 1 }
        SearchRegistry.upsert(data, nil, { url = "https://old.example/mcp", display_name = "Old" })
        local saved = SearchRegistry.upsert(data, "mcp:1", { url = "https://new.example/mcp" })
        assert.equal("mcp:1", saved)
        assert.equal("https://new.example/mcp", data.tools["mcp:1"].url)

        local bad = SearchRegistry.upsert(data, "mcp:1", { url = "not-a-url" })
        assert.equal(nil, bad)
        assert.equal("https://new.example/mcp", data.tools["mcp:1"].url)
        assert.equal(nil, SearchRegistry.upsert(data, "mcp:99", { url = "https://x.example/mcp" }))
    end),

    test("delete removes an existing server and fails for unknown ids", function()
        local data = { tools = { ["mcp:1"] = { url = "https://a.example/mcp" } }, _next_id = 2 }
        assert.isTrue(SearchRegistry.delete(data, "mcp:1"))
        assert.equal(nil, data.tools["mcp:1"])
        assert.isFalse(SearchRegistry.delete(data, "mcp:1"))
    end),

    -- =========================================================================
    -- installSearchTool / deleteSearchTool
    -- =========================================================================

    test("installSearchTool adds a UI server, saves it, and returns its id", function()
        local assistant = mockAssistant()
        local ok, err, id = SearchRegistry.installSearchTool(
            assistant, nil, "https://mcp.exa.ai/mcp", "Exa")
        assert.isTrue(ok, err)
        assert.equal("mcp:1", id)
        local merged = assistant.config:getProvider("mcp:1")
        assert.equal("Exa", merged.display_name)
        assert.equal("https://mcp.exa.ai/mcp", merged.url)
        assert.equal("ui", merged.source)
        local reloaded = SearchRegistry.load(assistant.settings)
        assert.equal("https://mcp.exa.ai/mcp", reloaded.tools["mcp:1"].url)
    end),

    test("installSearchTool rejects a bad URL without persisting", function()
        local assistant = mockAssistant()
        local ok = SearchRegistry.installSearchTool(assistant, nil, "  ", nil)
        assert.isFalse(ok)
        assert.equal(next(assistant._ui_search_data.tools), nil)
        assert.equal(assistant.settings:readSetting("ui_search_tools"), nil)
    end),

    test("SerpApi preset installs with search+extract allowlist, kept on edit", function()
        local preset
        for _, p in ipairs(SearchRegistry.MCP_PRESETS) do
            if p.name == "SerpApi" then preset = p end
        end
        assert.notNil(preset)
        assert.equal("https://mcp.serpapi.com/<YOUR_SERPAPI_API_KEY>/mcp", preset.url)

        local assistant = mockAssistant()
        local url = "https://mcp.serpapi.com/abc123/mcp"
        local ok, err, id = SearchRegistry.installSearchTool(
            assistant, nil, url, preset.name, preset.tools)
        assert.isTrue(ok, err)
        local merged = assistant.config:getProvider(id)
        assert.equal("search,extract", table.concat(merged.tools, ","))

        -- Editing without an allowlist keeps the preset default.
        assert.isTrue(SearchRegistry.installSearchTool(assistant, id, url, preset.name))
        merged = assistant.config:getProvider(id)
        assert.equal("search,extract", table.concat(merged.tools, ","))
        local reloaded = SearchRegistry.load(assistant.settings)
        assert.equal("search,extract", table.concat(reloaded.tools[id].tools, ","))
    end),

    test("installSearchTool drops the persisted tool cache for the saved server", function()
        local assistant = mockAssistant()
        assistant.settings:saveSetting("mcp_tool_cache_mcp:1", "stale-cache")
        local ok, err = SearchRegistry.installSearchTool(
            assistant, nil, "https://mcp.exa.ai/mcp", "Exa")
        assert.isTrue(ok, err)
        assert.equal(nil, assistant.settings:readSetting("mcp_tool_cache_mcp:1"))
    end),

    test("deleteSearchTool clears the record and falls selection back to none", function()
        local assistant = mockAssistant()
        assert.isTrue(SearchRegistry.installSearchTool(
            assistant, nil, "https://mcp.exa.ai/mcp", "Exa"))
        assistant.settings:saveSetting("use_websearch", "mcp:1")

        local ok, err = SearchRegistry.deleteSearchTool(assistant, "mcp:1")
        assert.isTrue(ok, err)
        assert.equal(nil, assistant._ui_search_data.tools["mcp:1"])
        assert.equal(nil, assistant.config:getProvider("mcp:1"))
        assert.equal("none", assistant.settings:readSetting("use_websearch"))
    end),

    test("deleteSearchTool leaves an unrelated selection alone and fails for unknown ids", function()
        local assistant = mockAssistant()
        assert.isTrue(SearchRegistry.installSearchTool(
            assistant, nil, "https://mcp.exa.ai/mcp", "Exa"))
        assistant.settings:saveSetting("use_websearch", "builtin")
        assert.isTrue(SearchRegistry.deleteSearchTool(assistant, "mcp:1"))
        assert.equal("builtin", assistant.settings:readSetting("use_websearch"))

        local ok2 = SearchRegistry.deleteSearchTool(assistant, "mcp:1")
        assert.isFalse(ok2)
    end),

    -- =========================================================================
    -- Menu
    -- =========================================================================

    test("server menu includes configured and keyless servers plus preset actions", function()
        local assistant = mockAssistant()
        SearchRegistry.installSearchTool(assistant, nil, "https://mcp.exa.ai/mcp", "Exa")
        local items = SearchRegistry.getMcpServerMenuItems(assistant)
        assert.notNil(findServerItem(items, "Firecrawl"))
        assert.notNil(findServerItem(items, "Exa"))

        local add_item = SearchRegistry.getAddMcpServerMenuItem(assistant)
        local presets = add_item.sub_item_table_func()
        assert.isTrue(#presets > 0)
        for _, preset in ipairs(presets) do
            assert.isTrue(type(preset.callback) == "function")
        end
    end),

    test("keyless row installs and selects Firecrawl on tap, check icon follows the selection", function()
        local assistant = mockAssistant()
        local row = findServerItem(SearchRegistry.getMcpServerMenuItems(assistant), "Firecrawl")
        assert.isFalse(row.checked_func())

        row.callback()
        local servers = SearchRegistry.listServers(assistant)
        assert.equal(1, #servers)
        local server = servers[1]
        local record = server.record
        assert.equal(SearchRegistry.KEYLESS_SERVER_URL, record.url)
        assert.equal(server.id, assistant.settings:readSetting("use_websearch"))
        assert.isTrue(row.checked_func())

        -- Tapping again turns it off; no duplicate row appears.
        row.callback()
        assert.equal("none", assistant.settings:readSetting("use_websearch"))
        assert.isFalse(row.checked_func())
        assert.equal(1, #SearchRegistry.listServers(assistant))
    end),

    test("Exa row installs and selects the keyless default server on tap", function()
        local assistant = mockAssistant()
        local row = findServerItem(SearchRegistry.getMcpServerMenuItems(assistant), "Exa")
        assert.notNil(row)
        assert.isFalse(row.checked_func())

        row.callback()
        local servers = SearchRegistry.listServers(assistant)
        assert.equal(1, #servers)
        assert.equal(SearchRegistry.DEFAULT_SERVER_URL, servers[1].record.url)
        assert.equal(servers[1].id, assistant.settings:readSetting("use_websearch"))
        assert.isTrue(row.checked_func())
        -- No second Exa row for the now-configured server.
        local exa_rows = 0
        for _, item in ipairs(SearchRegistry.getMcpServerMenuItems(assistant)) do
            if item.text_func and item.text_func():sub(-3) == "Exa" then
                exa_rows = exa_rows + 1
            end
        end
        assert.equal(1, exa_rows)
    end),

    test("MCP Server submenu carries the refresh-on-back contract", function()
        local assistant = mockAssistant()
        SearchRegistry.installSearchTool(assistant, nil, "https://mcp.exa.ai/mcp", "Exa")
        local page = SearchRegistry.getMcpServerMenuItem(assistant).sub_item_table_func()
        assert.equal(true, page.needs_refresh)
        assert.notNil(page.refresh_func)
        assert.equal(nil, findServerItem(page, "Tavily"))

        -- Simulate adding a server while a deeper page is open, then going back.
        SearchRegistry.installSearchTool(assistant, nil, "https://mcp.tavily.com/mcp/", "Tavily")
        local refreshed = page.refresh_func()
        assert.notNil(findServerItem(refreshed, "Tavily"))
        assert.notNil(findServerItem(refreshed, "Exa"))
        assert.equal(true, refreshed.needs_refresh)
    end),

    test("deleting from the submenu refreshes the cached server list page at once", function()
        local assistant = mockAssistant()
        SearchRegistry.installSearchTool(assistant, nil, "https://mcp.tavily.com/mcp/", "Tavily")
        local page = SearchRegistry.getMcpServerMenuItem(assistant).sub_item_table_func()
        local updates = 0
        -- Fake TouchMenu sitting on the preset page, server list in its stack.
        local fake_menu = {
            item_table = { { text = "Exa" }, { text = "Tavily" } },
            item_table_stack = { page },
            updateItems = function() updates = updates + 1 end,
        }
        local row = findServerItem(page, "Tavily")
        local dialog = captureButtonDialog(function() row.hold_callback(fake_menu) end)
        buttonByText(dialog, "Delete").callback()

        assert.equal(nil, assistant.config:getProvider("mcp:1"))
        assert.isTrue(updates >= 1, "the menu must re-render after the delete")
        assert.equal(nil, findServerItem(fake_menu.item_table_stack[1], "Tavily"),
            "the cached server list page must be replaced without the deleted server")
        assert.equal(assistant._menu_instance, fake_menu)
    end),

    test("preset entries open the dialog with their matching preset", function()
        local assistant = mockAssistant()
        local calls = {}
        local orig = SearchRegistry.showWebSearchDialog
        SearchRegistry.showWebSearchDialog = function(_, server_id, preset)
            calls[#calls + 1] = { server_id = server_id, preset = preset }
        end
        local ok, failure = pcall(function()
            local presets = SearchRegistry.getAddMcpServerMenuItem(assistant).sub_item_table_func()
            for _, item in ipairs(presets) do
                local previous_calls = #calls
                item.callback()
                assert.equal(previous_calls + 1, #calls)
                local call = calls[#calls]
                assert.equal(nil, call.server_id)
                if call.preset then
                    assert.equal(item.text, call.preset.name)
                end
            end
        end)
        SearchRegistry.showWebSearchDialog = orig
        if not ok then error(failure, 0) end
    end),

    test("server row marks the selected server; tapping selects, re-tapping turns search off", function()
        local assistant = mockAssistant()
        SearchRegistry.installSearchTool(assistant, nil, "https://mcp.exa.ai/mcp", "Exa")
        local items = SearchRegistry.getMcpServerMenuItems(assistant)
        local row = findServerItem(items, "Exa")
        assert.equal(true, row.radio)
        assert.isFalse(row.checked_func())

        row.callback()
        assert.equal("mcp:1", assistant.settings:readSetting("use_websearch"))
        assert.isTrue(row.checked_func())

        row.callback()
        assert.equal("none", assistant.settings:readSetting("use_websearch"))
        assert.isFalse(row.checked_func())
    end),

    test("long-press on a UI server offers Edit/Delete and delete removes it", function()
        local assistant = mockAssistant()
        SearchRegistry.installSearchTool(assistant, nil, "https://mcp.exa.ai/mcp", "Exa")
        local items = SearchRegistry.getMcpServerMenuItems(assistant)
        local server_item = findServerItem(items, "Exa")
        assert.notNil(server_item.hold_callback)

        local dialog = captureButtonDialog(function() server_item.hold_callback() end)
        assert.notNil(buttonByText(dialog, "Edit"))
        buttonByText(dialog, "Delete").callback()
        assert.equal(nil, assistant.config:getProvider("mcp:1"))
    end),

    test("long-press on a file server shows configuration info instead of edit/delete", function()
        local assistant = mockAssistant()
        assistant.config._data.provider_settings["mcp:file:exa"] = {
            url = "https://mcp.exa.ai/mcp?exaApiKey=secret",
            display_name = "ExaFile",
            source = "file",
            immutable = true,
        }
        local items = SearchRegistry.getMcpServerMenuItems(assistant)
        local server_item = findServerItem(items, "ExaFile")
        assert.notNil(server_item.hold_callback)

        local UIManager = require("ui/uimanager")
        local shown
        local saved_show = UIManager.show
        UIManager.show = function(_, widget) shown = widget end
        local ok, err = pcall(function() server_item.hold_callback() end)
        UIManager.show = saved_show
        if not ok then error(err) end
        assert.notNil(shown)
        assert.matches(shown.text, "mcp%.exa%.ai/mcp%?%*%*%*")
        assert.notMatches(shown.text, "secret")
    end),

    -- =========================================================================
    -- testServer
    -- =========================================================================

    test("testServer reports server info and tool names from a fake transport", function()
        local json = require("rapidjson")
        local responses = {
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({
                    jsonrpc = "2.0", id = 1,
                    result = { protocolVersion = "2025-03-26",
                               serverInfo = { name = "tavily-mcp", version = "4.2.4" } },
                }),
            },
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({
                    jsonrpc = "2.0", id = 2,
                    result = { tools = { { name = "tavily_search" }, { name = "tavily_extract" } } },
                }),
            },
        }
        local transport = function()
            return table.remove(responses, 1)
        end
        local report, err = SearchRegistry.testServer("https://mcp.tavily.com/mcp/", nil, transport)
        assert.equal(nil, err)
        assert.equal("tavily-mcp", report.name)
        assert.equal("4.2.4", report.version)
        assert.equal(2, #report.tools)
        assert.equal("tavily_search", report.tools[1])
    end),

    test("validate rejects a preset URL still carrying its <API key> placeholder", function()
        local ok, err = SearchRegistry.validate({
            url = "https://mcp.serpapi.com/<YOUR_SERPAPI_API_KEY>/mcp",
        })
        assert.isFalse(ok)
        assert.notNil(err)
        assert.matches(err, "placeholder")
    end),

    test("testServer warns when a key-required endpoint URL has no key", function()
        local json = require("rapidjson")
        local function fakeTransport()
            local responses = {
                { status = 200, headers = { ["Content-Type"] = "application/json" },
                  body = json.encode({ jsonrpc = "2.0", id = 1, result = {
                      protocolVersion = "2025-03-26",
                      serverInfo = { name = "srv", version = "1" } } }) },
                { status = 200, headers = { ["Content-Type"] = "application/json" },
                  body = json.encode({ jsonrpc = "2.0", id = 2, result = {
                      tools = { { name = "search" } } } }) },
            }
            return function() return table.remove(responses, 1) end
        end
        local bare = SearchRegistry.testServer(
            "https://mcp.serpapi.com/mcp", nil, fakeTransport())
        assert.notNil(bare.warning)
        local keyed = SearchRegistry.testServer(
            "https://mcp.serpapi.com/abc123/mcp", nil, fakeTransport())
        assert.equal(nil, keyed.warning)
        local exa = SearchRegistry.testServer(
            "https://mcp.exa.ai/mcp", nil, fakeTransport())
        assert.equal(nil, exa.warning)
    end),

    test("testServer rejects an invalid URL without calling the transport", function()
        local called = false
        local report = SearchRegistry.testServer("not-a-url", nil, function()
            called = true
        end)
        assert.equal(nil, report)
        assert.isFalse(called)
    end),
}

return helper.runTests("core/search_registry", tests)
