-- test_deepseek_search.lua
-- Behavior tests for the built-in DeepSeek Search provider: native id helpers,
-- the search client request/response shape, error handling, registry
-- validation, and the ToolExecutor session wiring.
local helper = require("test.helper")
local assert = helper.assert
local DeepSeekSearch = require("core/deepseek_search")
local SearchTools = require("core/search_tools")
local SearchRegistry = require("core/search_registry")
local ToolExecutor = require("core/tool_executor")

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

local function mockAssistant(record)
    local settings = mockSettings()
    local provider_settings = {}
    if record then
        provider_settings["native:deepseek"] = record
    end
    return {
        _ui_search_data = { tools = {}, _next_id = 1 },
        _mcp_sessions = {},
        settings = settings,
        updated = false,
        config = {
            _data = { provider_settings = provider_settings },
            getProvider = function(_, key) return provider_settings[key] end,
            getProviderSettings = function() return provider_settings end,
            setSearchTool = function(_, key, rec)
                provider_settings[key] = rec
                return true
            end,
            deleteSearchTool = function(_, key)
                provider_settings[key] = nil
                return true
            end,
        },
    }
end

local tests = {
    test("native ids are recognized and unknown providers are rejected", function()
        assert.isTrue(SearchTools.isNativeId("native:deepseek"))
        assert.isFalse(SearchTools.isNativeId("native:unknown"))
        assert.isFalse(SearchTools.isNativeId("deepseekapi"))
        assert.isFalse(SearchTools.isNativeId(nil))
        assert.equal("native:deepseek", SearchTools.nativeId("deepseek"))
        assert.equal("deepseek", SearchTools.nativeName("native:deepseek"))
        assert.equal(nil, SearchTools.nativeName("native:unknown"))

        assert.isTrue(SearchTools.isEnabledMode("native:deepseek"))
        assert.isTrue(SearchTools.isEnabledMode("builtin"))
        assert.isTrue(SearchTools.isEnabledMode("mcp:1"))
        -- Legacy REST tool keys stay disabled until migrated to a record.
        assert.isFalse(SearchTools.isEnabledMode("deepseekapi"))
        assert.isFalse(SearchTools.isEnabledMode("firecrawlapi"))
        assert.isFalse(SearchTools.isEnabledMode("none"))
    end),

    test("client posts the search request and formats ranked results", function()
        local captured
        local client = DeepSeekSearch:new{
            api_key = "sk-test",
            transport = function(url, headers, body, trap_widget)
                captured = { url = url, headers = headers, body = body, trap = trap_widget }
                return {
                    results = {
                        {
                            title = "Maps of Europe",
                            url = "https://example.org/maps",
                            site_name = "Example",
                            date = "2026-01-02",
                            summary = "A summary of the map page.",
                        },
                        {
                            title = "Second hit",
                            url = "https://example.org/two",
                            snippet = "Snippet fallback text.",
                        },
                        { url = "https://example.org/empty" },
                        { title = "No URL is skipped" },
                    },
                }
            end,
        }

        local tools = client:listTools()
        assert.equal(1, #tools)
        assert.equal("web_search", tools[1].name)
        assert.equal("object", tools[1].inputSchema.type)
        assert.equal("string", tools[1].inputSchema.properties.query.type)

        local result, err = client:callTool("web_search", { query = "old maps" }, "trap")
        assert.equal(nil, err)
        assert.equal("https://api.deepseek.com/v1/tools/search", captured.url)
        assert.equal("Bearer sk-test", captured.headers["Authorization"])
        assert.equal("old maps", captured.body.query)
        assert.equal(5, captured.body.count)
        assert.isFalse(captured.body.need_content)
        assert.equal("trap", captured.trap)

        local text = result.content[1].text
        assert.matches(text, "DeepSeek Search Results")
        assert.matches(text, "1%. Maps of Europe")
        assert.matches(text, "https://example.org/maps")
        assert.matches(text, "Example")
        assert.matches(text, "2026%-01%-02")
        assert.matches(text, "A summary of the map page%.")
        assert.matches(text, "2%. Second hit")
        assert.matches(text, "Snippet fallback text%.")
        assert.matches(text, "3%. https://example.org/empty")
        assert.equal(nil, text:find("No URL is skipped", 1, true))
    end),

    test("missing query and unknown tool are reported as tool errors", function()
        local called = false
        local client = DeepSeekSearch:new{
            api_key = "sk-test",
            transport = function() called = true; return { results = {} } end,
        }
        local result, err = client:callTool("web_search", {}, nil)
        assert.equal(nil, err)
        assert.isTrue(result.isError)
        assert.isFalse(called, "the request must not be sent without a query")

        local result2, err2 = client:callTool("other_tool", { query = "x" }, nil)
        assert.equal(nil, result2)
        assert.matches(err2, "Unknown DeepSeek Search tool")
    end),

    test("transport failures and malformed responses return an error", function()
        local client = DeepSeekSearch:new{
            api_key = "sk-test",
            transport = function() return nil, "network down" end,
        }
        local result, err = client:callTool("web_search", { query = "x" }, nil)
        assert.equal(nil, result)
        assert.equal("network down", err)

        local client2 = DeepSeekSearch:new{
            api_key = "sk-test",
            transport = function() return { unexpected = true } end,
        }
        local result2, err2 = client2:callTool("web_search", { query = "x" }, nil)
        assert.equal(nil, result2)
        assert.matches(err2, "unexpected response")
    end),

    test("empty results list reports no results", function()
        local client = DeepSeekSearch:new{
            api_key = "sk-test",
            transport = function() return { results = {} } end,
        }
        local result = client:callTool("web_search", { query = "x" }, nil)
        assert.matches(result.content[1].text, "No results found")
    end),

    test("base URL defaults and trailing slashes are trimmed", function()
        local default_client = DeepSeekSearch:new{ api_key = "k" }
        assert.equal("https://api.deepseek.com", default_client.base_url)
        local custom = DeepSeekSearch:new{ api_key = "k", base_url = "https://proxy.example/api//" }
        assert.equal("https://proxy.example/api", custom.base_url)
    end),

    test("registry validates, installs and edits a native provider record", function()
        local assistant = mockAssistant()
        local ok, err, id = SearchRegistry.installNativeSearchTool(
            assistant, "deepseek", " sk-abc ", nil, nil)
        assert.isTrue(ok, err)
        assert.equal("native:deepseek", id)
        local stored = assistant._ui_search_data.tools[id]
        assert.equal("deepseek", stored.kind)
        assert.equal("sk-abc", stored.api_key, "the key must be trimmed")
        assert.equal("DeepSeek Search", stored.display_name)
        assert.equal(nil, stored.url)
        local merged = assistant.config:getProvider(id)
        assert.equal("deepseek", merged.kind)
        assert.equal("sk-abc", merged.api_key)

        -- Empty key and unknown provider are rejected without touching data.
        local ok2, err2 = SearchRegistry.installNativeSearchTool(assistant, "deepseek", "", nil, nil)
        assert.isFalse(ok2)
        assert.matches(err2, "API key is required")
        local ok3 = SearchRegistry.installNativeSearchTool(assistant, "nope", "sk", nil, nil)
        assert.isFalse(ok3)
        assert.equal("sk-abc", assistant._ui_search_data.tools[id].api_key)

        -- Plain http is only accepted for local endpoints.
        local ok4, err4 = SearchRegistry.installNativeSearchTool(
            assistant, "deepseek", "sk-abc", "http://api.example.com", nil)
        assert.isFalse(ok4)
        assert.matches(err4, "https")
        local ok5 = SearchRegistry.installNativeSearchTool(
            assistant, "deepseek", "sk-abc", "http://127.0.0.1:8080", nil)
        assert.isTrue(ok5)
        assert.equal("http://127.0.0.1:8080", assistant._ui_search_data.tools[id].base_url)

        -- Editing replaces the key in place under the same id.
        local ok6 = SearchRegistry.installNativeSearchTool(
            assistant, "deepseek", "sk-new", "https://api.deepseek.com", nil)
        assert.isTrue(ok6)
        assert.equal("sk-new", assistant._ui_search_data.tools[id].api_key)
        assert.equal(0, #SearchRegistry.listServers(assistant),
            "native records must not appear as MCP servers")
    end),

    test("tool executor maps native ids to a DeepSeek Search session", function()
        local record = {
            kind = "deepseek",
            api_key = "sk-abc",
            display_name = "DeepSeek Search",
            source = "ui",
        }
        local assistant = mockAssistant(record)
        assert.isTrue(ToolExecutor.IsMcpSearch("native:deepseek"))
        assert.isTrue(ToolExecutor.IsMcpSearch("mcp:1"))
        assert.isFalse(ToolExecutor.IsMcpSearch("builtin"))
        assert.equal("DeepSeek Search", ToolExecutor.ToolToText("native:deepseek", assistant))

        local config = ToolExecutor.getSearchConfig(assistant, "native:deepseek")
        assert.notNil(config)
        assert.equal("sk-abc", config.api_key)

        local session = ToolExecutor.getMcpSession(assistant, "native:deepseek")
        assert.notNil(session)
        assert.equal("DeepSeek Search", session.label)
        assert.equal("https://api.deepseek.com", session.client.base_url)
        assert.equal("sk-abc", session.client.api_key)
        -- The session is cached on the assistant.
        assert.equal(session, ToolExecutor.getMcpSession(assistant, "native:deepseek"))

        -- Without a key the provider is not usable.
        local no_key = mockAssistant({ kind = "deepseek", display_name = "DeepSeek Search" })
        assert.equal(nil, ToolExecutor.getSearchConfig(no_key, "native:deepseek"))
        assert.equal(nil, ToolExecutor.getMcpSession(no_key, "native:deepseek"))
    end),
}

return helper.runTests("core/deepseek_search", tests)
