local helper = require("test.helper")
local assert = helper.assert
local json = require("rapidjson")
local ASUtils = require("utils/base")
local OpenAIHandler = require("api_handlers.openai")
local AnthropicHandler = require("api_handlers.anthropic")
local GeminiHandler = require("api_handlers.gemini")
local ResponsesHandler = require("api_handlers.responses")
local NetUtils = require("utils/net")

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
    return function(history, use_book_tools, ws_mode)
        local answer, err = handler:query(history, {
            use_websearch = ws_mode or "none",
            use_book_tools = use_book_tools,
            use_stream_mode = false,
        })
        assert.equal(nil, err)
        assert.equal("Answer", answer)
        return captured
    end
end

local function findTool(tools, name)
    for _, tool in ipairs(tools or {}) do
        if tool["function"] and tool["function"].name == name then return tool["function"] end
        if tool.name == name then return tool end
        for _, declaration in ipairs(tool.function_declarations or {}) do
            if declaration.name == name then return declaration end
        end
    end
    return nil
end

local tests = {
    test("OpenAI chat serializes book images and only adds authorized tools", function()
        local handler = makeHandler(OpenAIHandler, "openai")
        local query = captureQuery(handler, {
            choices = { { message = { role = "assistant", content = "Answer" } } },
        })
        local captured = query(makeMessage(), true)
        assert.equal("image_url", captured.body.messages[1].content[2].type)
        assert.notNil(findTool(captured.body.tools, "get_book_metadata"))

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
        assert.notNil(findTool(captured.body.tools, "get_book_metadata"))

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
        assert.equal(nil, findTool(captured.body.tools, "get_book_metadata").parameters,
            "Gemini rejects OBJECT schemas with empty properties")
        assert.notNil(findTool(captured.body.tools, "get_chapter_info").parameters)

        captured = query({ { role = "user", content = "Question" } }, false)
        assert.equal(nil, captured.body.tools)
        assert.equal(nil, captured.body.toolConfig)
    end),

    test("Gemini combines built-in search with function tools via toolConfig", function()
        local handler = makeHandler(GeminiHandler, "gemini")
        local query = captureQuery(handler, {
            candidates = {
                { content = { role = "model", parts = { { text = "Answer" } } } },
            },
        })

        local captured = query({ { role = "user", content = "Question" } }, true, "builtin")
        assert.notNil(captured.body.tools[1].google_search)
        assert.notNil(findTool(captured.body.tools, "get_book_metadata"))
        assert.equal(true, captured.body.toolConfig.includeServerSideToolInvocations)

        captured = query({ { role = "user", content = "Question" } }, false, "builtin")
        assert.notNil(captured.body.tools[1].google_search)
        assert.equal(nil, findTool(captured.body.tools, "get_book_metadata"))
        assert.equal(nil, captured.body.toolConfig)
    end),

    test("Gemini level-only models do not receive thinkingBudget", function()
        local handler = makeHandler(GeminiHandler, "gemini")
        handler.model = "gemini-helium"
        handler.additional_parameters = { thinking_budget = 1024 }
        local query = captureQuery(handler, {
            candidates = {
                { content = { role = "model", parts = { { text = "Answer" } } } },
            },
        })

        local captured = query({ { role = "user", content = "Question" } }, false)
        assert.equal(nil, (captured.body.generationConfig or {}).thinkingConfig,
            "Helium rejects thinkingBudget with HTTP 400")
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
        assert.notNil(findTool(captured.body.tools, "get_book_metadata"))

        captured = query({ { role = "user", content = "Question" } }, false)
        assert.equal(nil, captured.body.tools)
    end),

    test("session-requiring endpoints get a stable session header on every handler format", function()
        local cases = {
            { class = OpenAIHandler, name = "openai",
              response = { choices = { { message = { role = "assistant", content = "Answer" } } } } },
            { class = ResponsesHandler, name = "responses",
              response = { output = { { type = "message", content = { { type = "output_text", text = "Answer" } } } } } },
            { class = AnthropicHandler, name = "anthropic",
              response = { content = { { type = "text", text = "Answer" } } } },
            { class = GeminiHandler, name = "gemini",
              response = { candidates = { { content = { role = "model", parts = { { text = "Answer" } } } } } } },
        }
        local history = { { role = "system", content = "s" }, { role = "user", content = "a" } }
        for _, case in ipairs(cases) do
            local handler = makeHandler(case.class, case.name)
            handler.base_url = "https://opencode.ai/inference/go/openai/v1"
            handler.responses_url = handler.base_url .. "/responses"
            local query = captureQuery(handler, case.response)

            local captured = query(history, false)
            assert.matches(captured.headers["x-opencode-session"], "^ses_%x+$", case.name .. " query")
            assert.equal(NetUtils.USER_AGENT, captured.headers["User-Agent"], case.name .. " User-Agent")
            local session = captured.headers["x-opencode-session"]

            captured = query({ history[1], history[2], { role = "assistant", content = "b" } }, false)
            assert.equal(session, captured.headers["x-opencode-session"], case.name .. " session stable across turns")

            local sent
            handler.testRequest = function(_, _, headers) sent = headers; return { content = "OK" } end
            handler:Test()
            assert.matches(sent["x-opencode-session"], "^ses_%x+$", case.name .. " connection test")

            handler.base_url = "https://example.test/v1"
            captured = query(history, false)
            assert.equal(nil, captured.headers["x-opencode-session"], case.name .. " non-Go endpoint gets no session id")
        end
    end),
}

return helper.runTests("book tool API handlers", tests)
