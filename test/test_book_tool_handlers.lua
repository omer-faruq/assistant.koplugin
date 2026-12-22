local helper = require("test.helper")
local assert = helper.assert
local json = require("rapidjson")
local ASUtils = require("utils/base")
local OpenAIHandler = require("api_handlers.openai")
local AnthropicHandler = require("api_handlers.anthropic")
local GeminiHandler = require("api_handlers.gemini")
local ResponsesHandler = require("api_handlers.responses")

local function test(name, fn)
    return { name = name, fn = fn }
end

local function makeMessage()
    local message = { role = "user", content = "Inspect this page." }
    ASUtils.set_attr(message, "book_images", {
        { media_type = "image/png", data = "cG5n" },
    })
    return { message }
end

local function makeHandler(handler_class, name)
    return handler_class:new{
        name = name,
        model = "test-model",
        base_url = "https://example.test/v1",
        responses_url = "https://example.test/v1/responses",
        api_key = "test-key",
        additional_parameters = {},
    }
end

local function captureQuery(handler, response)
    local captured
    handler.runNonStreamRequest = function(_, url, headers, body)
        if type(body) == "string" then body = json.decode(body) end
        captured = { url = url, headers = headers, body = body }
        return response, nil
    end
    return function(history, use_book_tools)
        local answer, err = handler:query(history, {
            use_websearch = "none",
            use_book_tools = use_book_tools,
            use_stream_mode = false,
        })
        assert.equal(nil, err)
        assert.equal("Answer", answer)
        return captured
    end
end

local tests = {
    test("OpenAI chat serializes book images and only adds authorized tools", function()
        local handler = makeHandler(OpenAIHandler, "openai")
        local query = captureQuery(handler, {
            choices = { { message = { role = "assistant", content = "Answer" } } },
        })
        local captured = query(makeMessage(), true)
        assert.equal("image_url", captured.body.messages[1].content[2].type)
        assert.equal(4, #captured.body.tools)

        captured = query({ { role = "user", content = "Question" } }, false)
        assert.equal(nil, captured.body.tools)
    end),

    test("Anthropic serializes book images and only adds authorized tools", function()
        local handler = makeHandler(AnthropicHandler, "anthropic")
        local query = captureQuery(handler, {
            content = { { type = "text", text = "Answer" } },
        })
        local captured = query(makeMessage(), true)
        assert.equal("image", captured.body.messages[1].content[2].type)
        assert.equal(4, #captured.body.tools)

        captured = query({ { role = "user", content = "Question" } }, false)
        assert.equal(nil, captured.body.tools)
    end),

    test("Gemini serializes book images and only adds authorized tools", function()
        local handler = makeHandler(GeminiHandler, "gemini")
        local query = captureQuery(handler, {
            candidates = {
                { content = { role = "model", parts = { { text = "Answer" } } } },
            },
        })
        local captured = query(makeMessage(), true)
        assert.equal("image/png", captured.body.contents[1].parts[2].inlineData.mimeType)
        assert.equal(4, #captured.body.tools[1].function_declarations)

        captured = query({ { role = "user", content = "Question" } }, false)
        assert.equal(nil, captured.body.tools)
    end),

    test("Responses API serializes book images and only adds authorized tools", function()
        local handler = makeHandler(ResponsesHandler, "responses")
        local query = captureQuery(handler, {
            output = {
                { type = "message", content = { { type = "output_text", text = "Answer" } } },
            },
        })
        local captured = query(makeMessage(), true)
        assert.equal("input_image", captured.body.input[1].content[2].type)
        assert.equal(4, #captured.body.tools)

        captured = query({ { role = "user", content = "Question" } }, false)
        assert.equal(nil, captured.body.tools)
    end),
}

return helper.runTests("book tool API handlers", tests)
