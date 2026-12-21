-- test_handler_aliases.lua
-- Legacy standalone handler names resolve to the wire-format handler that
-- implements them, and OpenRouter's model endpoint follows the openai handler.
local helper = require("test.helper")
local assert = helper.assert
local BaseHandler = require("api_handlers.base")
local OpenAIHandler = require("api_handlers.openai")

local function test(name, fn)
    return { name = name, fn = fn }
end

local tests = {

    test("resolveHandlerName: legacy standalone names map to openai", function()
        for _, name in ipairs({ "deepseek", "groq", "mistral", "ollama", "openrouter" }) do
            assert.equal("openai", BaseHandler.resolveHandlerName(name),
                name .. " should resolve to openai")
        end
    end),

    test("resolveHandlerName: canonical names and real modules pass through", function()
        for _, name in ipairs({ "openai", "anthropic", "gemini", "responses", "gemma", "gigachat" }) do
            assert.equal(name, BaseHandler.resolveHandlerName(name))
        end
    end),

    test("resolveHandlerName: non-string input passes through", function()
        assert.equal(nil, BaseHandler.resolveHandlerName(nil))
    end),

    test("getModelsUrl: OpenRouter uses the guardrail-filtered catalog", function()
        local handler = OpenAIHandler:new{ base_url = "https://openrouter.ai/api/v1" }
        assert.equal("https://openrouter.ai/api/v1/models/user", handler:getModelsUrl())
    end),

    test("getModelsUrl: other endpoints list /models", function()
        local handler = OpenAIHandler:new{ base_url = "https://api.deepseek.com/v1" }
        assert.equal("https://api.deepseek.com/v1/models", handler:getModelsUrl())
    end),

    test("getModelsUrl: an explicit models_url wins", function()
        local handler = OpenAIHandler:new{
            base_url = "https://openrouter.ai/api/v1",
            models_url = "https://gateway.example/models",
        }
        assert.equal("https://gateway.example/models", handler:getModelsUrl())
    end),
}

return helper.runTests("test_handler_aliases", tests)
