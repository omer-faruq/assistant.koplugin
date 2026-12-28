-- test_extra_headers.lua
-- Tests for provider `extra_headers` passthrough on every handler format:
-- they reach query, connection-test and model-list requests, cannot override
-- handler-owned headers, and do not leak across providers.
local helper = require("test.helper")
local assert = helper.assert
local OpenAIHandler = require("api_handlers.openai")
local ResponsesHandler = require("api_handlers.responses")
local AnthropicHandler = require("api_handlers.anthropic")
local GeminiHandler = require("api_handlers.gemini")

local function test(name, fn)
    return { name = name, fn = fn }
end

local EXTRA = { ["cf-aig-gateway-id"] = "default", ["x-ok"] = "1" }

local function makeHandler(class, name, extra_headers)
    return class:new{
        name = name,
        model = "m",
        api_key = "sk-test",
        base_url = "https://example.test/v1",
        responses_url = "https://example.test/v1/responses",
        extra_headers = extra_headers,
        additional_parameters = {},
    }
end

-- Minimal valid non-stream response per wire format.
local RESPONSES = {
    openai = { choices = { { message = { role = "assistant", content = "Answer" } } } },
    responses = { output = { { type = "message", content = { { type = "output_text", text = "Answer" } } } } },
    anthropic = { content = { { type = "text", text = "Answer" } } },
    gemini = { candidates = { { content = { role = "model", parts = { { text = "Answer" } } } } } },
}
local MODELS = {
    gemini = { models = { { name = "models/m", supportedGenerationMethods = { "generateContent" } } } },
}
local function models_for(name)
    return MODELS[name] or { data = { { id = "m" } } }
end

local CASES = {
    { class = OpenAIHandler, name = "openai" },
    { class = ResponsesHandler, name = "responses" },
    { class = AnthropicHandler, name = "anthropic" },
    { class = GeminiHandler, name = "gemini" },
}

local function captureQuery(handler, name)
    local sent
    handler.runNonStreamRequest = function(_, _, headers)
        sent = headers
        return RESPONSES[name], nil
    end
    local _, err = handler:query({ { role = "user", content = "hi" } },
        { use_stream_mode = false, use_websearch = "none" })
    assert.equal(nil, err)
    return sent
end

local function captureTest(handler)
    local sent
    handler.testRequest = function(_, _, headers)
        sent = headers
        return { content = "OK" }
    end
    handler:Test()
    return sent
end

local function captureFetchModels(handler, name)
    local sent
    local original = helper.NetUtils.fetchJSON
    helper.NetUtils.fetchJSON = function(_, headers)
        sent = headers
        return models_for(name), nil
    end
    local ok, err = pcall(function() return handler:FetchModels() end)
    helper.NetUtils.fetchJSON = original
    if not ok then error(err, 0) end
    return sent
end

local function makeQuerier(provider_name, provider_setting)
    return {
        provider_name = provider_name,
        handler_name = "x",
        provider_setting = provider_setting,
        settings = { readSetting = function() return nil end },
    }
end

local tests = {

    test("extra_headers reach the query request on every handler format", function()
        for _, case in ipairs(CASES) do
            local handler = makeHandler(case.class, case.name, EXTRA)
            local headers = captureQuery(handler, case.name)
            assert.equal("default", headers["cf-aig-gateway-id"], case.name .. " query")
            assert.equal("1", headers["x-ok"], case.name .. " query")
        end
    end),

    test("extra_headers reach connection-test and model-list requests on every handler format", function()
        for _, case in ipairs(CASES) do
            local handler = makeHandler(case.class, case.name, EXTRA)
            assert.equal("default", captureTest(handler)["cf-aig-gateway-id"], case.name .. " Test")
            assert.equal("default", captureFetchModels(handler, case.name)["cf-aig-gateway-id"], case.name .. " FetchModels")
        end
    end),

    test("handler-owned headers cannot be overridden by extra_headers", function()
        local cases = {
            { class = OpenAIHandler, name = "openai",
              extra = { Authorization = "Bearer evil", ["Content-Type"] = "text/plain", ["x-api-key"] = "k" },
              owned = { Authorization = "Bearer sk-test", ["Content-Type"] = "application/json", ["x-api-key"] = "k" } },
            { class = ResponsesHandler, name = "responses",
              extra = { authorization = "Bearer evil", ["CONTENT-TYPE"] = "text/plain" },
              owned = { Authorization = "Bearer sk-test", ["Content-Type"] = "application/json" } },
            { class = AnthropicHandler, name = "anthropic",
              extra = { ["X-Api-Key"] = "evil", ["Anthropic-Version"] = "0", ["Content-Type"] = "text/plain", ["x-ok"] = "1" },
              owned = { ["x-api-key"] = "sk-test", ["anthropic-version"] = "2023-06-01", ["Content-Type"] = "application/json", ["x-ok"] = "1" } },
            { class = GeminiHandler, name = "gemini",
              extra = { ["X-Goog-Api-Key"] = "evil", ["content-type"] = "text/plain", ["x-ok"] = "1" },
              owned = { ["x-goog-api-key"] = "sk-test", ["Content-Type"] = "application/json", ["x-ok"] = "1" } },
        }
        for _, case in ipairs(cases) do
            local headers = makeHandler(case.class, case.name, case.extra):buildHeaders()
            for key, expected in pairs(case.owned) do
                assert.equal(expected, headers[key], case.name .. " keeps " .. key)
            end
            assert.equal(nil, headers["authorization"], case.name .. " no lowercase duplicate")
            assert.equal(nil, headers["X-Api-Key"], case.name .. " no case-variant duplicate")
        end
    end),

    test("SyncOptions clears stale extra_headers across providers on every handler", function()
        for _, case in ipairs(CASES) do
            local handler = makeHandler(case.class, case.name)
            local setting = { model = "m", base_url = "https://a.example.com/v1", api_key = "sk-a" }
            handler:SyncOptions(makeQuerier("p1", {
                model = setting.model, base_url = setting.base_url, api_key = setting.api_key,
                extra_headers = { ["x-a"] = "1" },
            }))
            assert.equal("1", handler.extra_headers["x-a"], case.name)

            handler:SyncOptions(makeQuerier("p2", setting))
            assert.equal(nil, handler.extra_headers,
                case.name .. " must not inherit the previous provider's headers")
        end
    end),
}

return helper.runTests("test_extra_headers", tests)
