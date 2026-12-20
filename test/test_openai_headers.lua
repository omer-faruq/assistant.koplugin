-- test_openai_headers.lua
-- Tests for OpenAIHandler:buildHeaders: provider `extra_headers` reach the
-- request, while Content-Type and Authorization stay under handler control.
local helper = require("test.helper")
local assert = helper.assert
local BaseHandler = require("api_handlers.base")
local OpenAIHandler = require("api_handlers.openai")

local function test(name, fn)
    return { name = name, fn = fn }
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
        local handler = OpenAIHandler:new{
            api_key = "sk-test",
            extra_headers = { ["cf-aig-gateway-id"] = "default" },
        }
        local headers = handler:buildHeaders()
        assert.equal("default", headers["cf-aig-gateway-id"])
        assert.equal("Bearer sk-test", headers["Authorization"])
    end),

    test("buildHeaders: extra_headers cannot override Content-Type or Authorization", function()
        local handler = OpenAIHandler:new{
            api_key = "sk-test",
            extra_headers = { ["Content-Type"] = "text/plain", ["Authorization"] = "Bearer other" },
        }
        local headers = handler:buildHeaders()
        assert.equal("application/json", headers["Content-Type"])
        assert.equal("Bearer sk-test", headers["Authorization"])
    end),

    test("buildHeaders: non-string entries are ignored", function()
        local handler = OpenAIHandler:new{
            api_key = "sk-test",
            extra_headers = { ["x-ok"] = "1", ["x-num"] = 5, [1] = "positional" },
        }
        local headers = handler:buildHeaders()
        assert.equal("1", headers["x-ok"])
        assert.equal(nil, headers["x-num"])
        assert.equal(nil, headers[1])
    end),

    test("SyncOptions carries extra_headers from the provider setting", function()
        local handler = BaseHandler:new{}
        handler:SyncOptions({
            provider_name = "p1",
            handler_name = "openai",
            provider_setting = {
                model = "m", base_url = "https://example.com/v1", api_key = "sk-test",
                extra_headers = { ["cf-aig-gateway-id"] = "default" },
            },
            settings = { readSetting = function() return nil end },
        })
        assert.equal("default", handler.extra_headers["cf-aig-gateway-id"])
    end),

    test("Test request sends extra_headers", function()
        local handler = OpenAIHandler:new{
            model = "m", api_key = "sk-test", base_url = "https://example.com/v1",
            extra_headers = { ["cf-aig-gateway-id"] = "default" },
        }
        local sent
        handler.testRequest = function(_, _, headers)
            sent = headers
            return { content = "OK" }
        end
        handler:Test()
        assert.equal("default", sent["cf-aig-gateway-id"])
        assert.equal("Bearer sk-test", sent["Authorization"])
    end),
}

return helper.runTests("test_openai_headers", tests)
