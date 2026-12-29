-- test_openai_headers.lua
-- Tests for OpenAIHandler:buildHeaders and provider `extra_headers`: they reach
-- every request path, are cleared across providers, and cannot override
-- reserved or transport-owned headers.
local helper = require("test.helper")
local assert = helper.assert
local OpenAIHandler = require("api_handlers.openai")

local function test(name, fn)
    return { name = name, fn = fn }
end

local function makeHandler(extra_headers)
    return OpenAIHandler:new{
        model = "m",
        api_key = "sk-test",
        base_url = "https://example.com/v1",
        extra_headers = extra_headers,
    }
end

local function makeQuerier(provider_name, provider_setting)
    return {
        provider_name = provider_name,
        handler_name = "openai",
        provider_setting = provider_setting,
        settings = { readSetting = function() return nil end },
    }
end

local tests = {

    test("buildHeaders: no extra_headers yields only the standard pair", function()
        local handler = OpenAIHandler:new{ api_key = "sk-test" }
        local headers = handler:buildHeaders()
        assert.equal("application/json", headers["Content-Type"])
        assert.equal("Bearer sk-test", headers["Authorization"])
        local count = 0
        for _ in pairs(headers) do count = count + 1 end
        assert.equal(2, count)
    end),

    test("buildHeaders: extra_headers are added", function()
        local handler = makeHandler({ ["cf-aig-gateway-id"] = "default" })
        local headers = handler:buildHeaders()
        assert.equal("default", headers["cf-aig-gateway-id"])
        assert.equal("Bearer sk-test", headers["Authorization"])
    end),

    test("buildHeaders: reserved headers are blocked case-insensitively", function()
        local handler = makeHandler({
            ["Content-Type"] = "text/plain",
            ["content-type"] = "text/plain",
            ["CONTENT-TYPE"] = "text/plain",
            ["Authorization"] = "Bearer other",
            ["authorization"] = "Bearer other",
            ["Content-Length"] = "999",
            ["accept-encoding"] = "identity",
            ["Accept"] = "application/json",
            ["Host"] = "evil.example",
            ["Connection"] = "close",
            ["Transfer-Encoding"] = "chunked",
            ["bad name"] = "x",
            ["bad:name"] = "x",
            ["x-newline"] = "ok\r\nX-Evil: 1",
            ["x-ok"] = "1",
        })
        local headers = handler:buildHeaders()
        assert.equal("application/json", headers["Content-Type"])
        assert.equal("Bearer sk-test", headers["Authorization"])
        assert.equal("1", headers["x-ok"])
        for _, name in ipairs({
            "content-type", "CONTENT-TYPE", "authorization", "Content-Length",
            "accept-encoding", "Accept", "Host", "Connection",
            "Transfer-Encoding", "bad name", "bad:name", "x-newline",
        }) do
            assert.equal(nil, headers[name], "must ignore extra header: " .. name)
        end
        local count = 0
        for _ in pairs(headers) do count = count + 1 end
        assert.equal(3, count, "only reserved pair and valid extra header remain")
    end),

    test("buildHeaders: OpenCode gets one session id per conversation", function()
        local handler = makeHandler()
        local system, first = { role = "system", content = "s" }, { role = "user", content = "a" }
        local function session(...) return handler:buildHeaders({ ... })["x-opencode-session"] end
        assert.equal(nil, session(system, first), "other hosts get no session id")

        -- Pay-as-you-go on the same host needs no session id (Go only).
        handler.base_url = "https://opencode.ai/inference/openai/v1"
        assert.equal(nil, session(system, first), "pay-as-you-go gets no session id")
        handler.base_url = "https://opencode.ai/zen/v1"
        assert.equal(nil, session(system, first), "Zen gets no session id")
        handler.base_url = "https://opencode.ai.evil.example/inference/go/openai/v1"
        assert.equal(nil, session(system, first), "lookalike host gets no session id")

        handler.base_url = "https://opencode.ai/inference/go/openai/v1"
        assert.matches(session(system, first), "^ses_%x+$")
        assert.equal(require("utils/net").USER_AGENT,
            handler:buildHeaders({ system, first })["User-Agent"],
            "Go requests carry the unified client User-Agent")
        assert.equal(session(system, first), session(system, first, { role = "assistant", content = "b" }))
        assert.isTrue(session(system, first) ~= session(system, { role = "user", content = "c" }))

        -- Legacy Go base URL matches too.
        handler.base_url = "https://opencode.ai/zen/go/v1"
        assert.matches(session(system, first), "^ses_%x+$")

        -- The segment may also appear later in the path.
        handler.base_url = "https://gateway.example/ai/opencode.ai/inference/go/openai/v1"
        assert.matches(session(system, first), "^ses_%x+$")
        handler.base_url = "https://gateway.example/ai/opencode.ai/inference/openai/v1"
        assert.equal(nil, session(system, first), "prefixed pay-as-you-go gets no session id")
    end),

    test("buildHeaders: OpenRouter gets the app title header", function()
        local handler = makeHandler()
        handler.base_url = "https://openrouter.ai/api/v1"
        local headers = handler:buildHeaders()
        assert.equal("assistant.koplugin", headers["X-OpenRouter-Title"])
        assert.equal("https://github.com/omer-faruq/assistant.koplugin", headers["HTTP-Referer"])
        assert.equal(require("utils/net").USER_AGENT, headers["User-Agent"])
        assert.equal(nil, headers["x-opencode-session"], "OpenRouter gets no session id")

        handler.base_url = "https://openrouter.ai.evil.example/api/v1"
        assert.equal(nil, handler:buildHeaders()["X-OpenRouter-Title"], "lookalike host gets no title")
        handler.base_url = "https://example.com/v1"
        assert.equal(nil, handler:buildHeaders()["X-OpenRouter-Title"], "other hosts get no title")
    end),

    test("buildHeaders: MartLLM gets the app title header", function()
        local handler = makeHandler()
        handler.base_url = "https://api.martllm.com/v1"
        local headers = handler:buildHeaders()
        assert.equal("assistant.koplugin", headers["X-Title"])
        assert.equal("https://github.com/omer-faruq/assistant.koplugin", headers["HTTP-Referer"])
        assert.equal(require("utils/net").USER_AGENT, headers["User-Agent"])
        assert.equal(nil, headers["X-OpenRouter-Title"], "MartLLM gets no OpenRouter title")
        assert.equal(nil, headers["x-opencode-session"], "MartLLM gets no session id")

        handler.base_url = "https://api.martllm.com.evil.example/v1"
        assert.equal(nil, handler:buildHeaders()["X-Title"], "lookalike host gets no title")
        handler.base_url = "https://openrouter.ai/api/v1"
        assert.equal(nil, handler:buildHeaders()["X-Title"], "other hosts get no X-Title")
    end),

    test("buildHeaders: non-string entries are ignored", function()
        local handler = makeHandler({ ["x-ok"] = "1", ["x-num"] = 5, [1] = "positional" })
        local headers = handler:buildHeaders()
        assert.equal("1", headers["x-ok"])
        assert.equal(nil, headers["x-num"])
        assert.equal(nil, headers[1])
    end),

    test("SyncOptions carries extra_headers and clears stale ones across providers", function()
        local handler = OpenAIHandler:new{}
        handler:SyncOptions(makeQuerier("p1", {
            model = "m", base_url = "https://a.example.com/v1", api_key = "sk-a",
            extra_headers = { ["cf-aig-gateway-id"] = "default" },
        }))
        assert.equal("default", handler.extra_headers["cf-aig-gateway-id"])

        handler:SyncOptions(makeQuerier("p2", {
            model = "m", base_url = "https://b.example.com/v1", api_key = "sk-b",
            extra_headers = { ["x-b"] = "b" },
        }))
        assert.equal("b", handler.extra_headers["x-b"])
        assert.equal(nil, handler.extra_headers["cf-aig-gateway-id"],
            "new provider must not inherit the previous extra headers")

        handler:SyncOptions(makeQuerier("p3", {
            model = "m", base_url = "https://c.example.com/v1", api_key = "sk-c",
        }))
        assert.equal(nil, handler.extra_headers,
            "provider without extra_headers must clear the shared handler's headers")
    end),

    test("Test request sends extra_headers", function()
        local handler = makeHandler({ ["cf-aig-gateway-id"] = "default" })
        local sent
        handler.testRequest = function(_, _, headers)
            sent = headers
            return { content = "OK" }
        end
        handler:Test()
        assert.equal("default", sent["cf-aig-gateway-id"])
        assert.equal("Bearer sk-test", sent["Authorization"])
    end),

    test("FetchModels request sends extra_headers", function()
        local captured
        local original = helper.NetUtils.fetchJSON
        helper.NetUtils.fetchJSON = function(url, headers)
            captured = { url = url, headers = headers }
            return { data = { { id = "b" }, { id = "a" } } }, nil
        end
        local ok, err = pcall(function()
            local handler = makeHandler({ ["cf-aig-gateway-id"] = "default" })
            local models, ferr = handler:FetchModels()
            assert.equal(nil, ferr)
            assert.equal(2, #models)
            assert.equal("a", models[1].id)
            assert.equal("default", captured.headers["cf-aig-gateway-id"])
            assert.equal("Bearer sk-test", captured.headers["Authorization"])
        end)
        helper.NetUtils.fetchJSON = original
        if not ok then error(err, 0) end
    end),

    test("query request sends extra_headers", function()
        local handler = makeHandler({ ["cf-aig-gateway-id"] = "default" })
        local sent
        handler.runNonStreamRequest = function(_, _, headers)
            sent = headers
            return {}, nil
        end
        handler.parseToolCalls = function() return "ok", nil end
        local result, err = handler:query(
            { { role = "user", content = "hi" } },
            { use_stream_mode = false, use_websearch = "none" })
        assert.equal(nil, err)
        assert.equal("ok", result)
        assert.equal("default", sent["cf-aig-gateway-id"])
        assert.equal("Bearer sk-test", sent["Authorization"])
    end),
}

return helper.runTests("test_openai_headers", tests)
