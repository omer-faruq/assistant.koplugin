-- test_handler_aliases.lua
-- Legacy standalone handler names resolve to the wire-format handler that
-- implements them, and every handler resolves its models endpoint the same
-- way (OpenRouter's guardrail-filtered catalog included).
local helper = require("test.helper")
local assert = helper.assert
local BaseHandler = require("api_handlers.base")
local OpenAIHandler = require("api_handlers.openai")
local ResponsesHandler = require("api_handlers.responses")
local AnthropicHandler = require("api_handlers.anthropic")
local GeminiHandler = require("api_handlers.gemini")

local function test(name, fn)
    return { name = name, fn = fn }
end

-- Handlers whose base_url is a plain API root, so /models is appended.
local ROOT_HANDLERS = { OpenAIHandler, ResponsesHandler, AnthropicHandler }

local tests = {

    test("resolveHandlerName: legacy standalone names map to openai", function()
        for i, name in ipairs({ "deepseek", "groq", "mistral", "ollama", "openrouter" }) do
            assert.equal("openai", BaseHandler.resolveHandlerName(name),
                name .. " should resolve to openai")
        end
    end),

    test("resolveHandlerName: canonical names and real modules pass through", function()
        for i, name in ipairs({ "openai", "anthropic", "gemini", "responses", "gemma", "gigachat" }) do
            assert.equal(name, BaseHandler.resolveHandlerName(name))
        end
    end),

    test("resolveHandlerName: non-string input passes through", function()
        assert.equal(nil, BaseHandler.resolveHandlerName(nil))
    end),

    test("getModelsUrl: OpenRouter uses the guardrail-filtered catalog", function()
        for i, handler_class in ipairs(ROOT_HANDLERS) do
            local handler = handler_class:new{ base_url = "https://openrouter.ai/api/v1" }
            assert.equal("https://openrouter.ai/api/v1/models/user", handler:getModelsUrl())
        end
    end),

    test("getModelsUrl: other endpoints list /models", function()
        for i, handler_class in ipairs(ROOT_HANDLERS) do
            local handler = handler_class:new{ base_url = "https://api.deepseek.com/v1" }
            assert.equal("https://api.deepseek.com/v1/models", handler:getModelsUrl())
        end
    end),

    test("getModelsUrl: Gemini lists at its /models base_url", function()
        local handler = GeminiHandler:new{
            base_url = "https://generativelanguage.googleapis.com/v1beta/models",
        }
        assert.equal("https://generativelanguage.googleapis.com/v1beta/models",
            handler:getModelsUrl())
    end),

    test("getModelsUrl: an explicit models_url wins", function()
        for i, handler_class in ipairs({ OpenAIHandler, ResponsesHandler, AnthropicHandler, GeminiHandler }) do
            local handler = handler_class:new{
                base_url = "https://openrouter.ai/api/v1",
                models_url = "https://gateway.example/models",
            }
            assert.equal("https://gateway.example/models", handler:getModelsUrl())
        end
    end),
}

return helper.runTests("test_handler_aliases", tests)
