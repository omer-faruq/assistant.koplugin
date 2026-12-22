-- test_tool_executor.lua
-- Tests for ToolExecutor.parseToolCallsResponse, "responses" (OpenAI
-- Responses API) branch. Covers the reasoning item shapes seen in the wild
-- (summary as string/array, root text, reasoning_text/summary_text content
-- blocks) and the message content block types.
local helper = require("test.helper")
local assert = helper.assert
local ToolExecutor = require("core/tool_executor")
local ASUtils = require("utils/base")

local function test(name, fn)
    return { name = name, fn = fn }
end

local tests = {
    test("tool status describes search terms and page ranges", function()
        assert.equal("Searching the book for: river ...",
            ToolExecutor.getToolStatus("search_book", { query = "river" }))
        assert.equal("Searching the web for: old maps ...",
            ToolExecutor.getToolStatus("assistant_web_search", { keywords = "old maps" }))
        assert.equal("Reading pages 7-9 ...",
            ToolExecutor.getToolStatus("read_page", { page = 7, pages = 3 }))
        assert.equal("Reading page 7 of 80 ...",
            ToolExecutor.getToolStatus("read_page", { page = 7 }, { page_count = 80 }))
        assert.equal("Reading chapter 4 from page 22 ...",
            ToolExecutor.getToolStatus("read_chapter", { chapter_id = 4, start_page = 22 }))
        assert.equal("Reading the book outline ...",
            ToolExecutor.getToolStatus("get_book_outline", {}))
        assert.equal("Reading local book metadata ...",
            ToolExecutor.getToolStatus("get_book_metadata", {}))
        assert.equal("Checking chapter information ...",
            ToolExecutor.getToolStatus("get_chapter_info", {}))
        assert.equal("Checking the reading position ...",
            ToolExecutor.getToolStatus("get_reading_position", {}))
        assert.equal("Reading the opening pages ...",
            ToolExecutor.getToolStatus("read_book_opening", {}))
    end),

    test("tool activity records web and local book actions", function()
        assert.equal("🌐 Tavily: old maps",
            ToolExecutor.getToolActivity("assistant_web_search",
                { keywords = "old maps" }, nil, "tavilyapi"))
        assert.equal("🌐 web search: old maps",
            ToolExecutor.getToolActivity("assistant_web_search", { keywords = "old maps" }))
        assert.equal("⌕ Searching the book for: river ...",
            ToolExecutor.getToolActivity("search_book", { query = "river" }))
        assert.equal("▤ Reading pages 7-9 ...",
            ToolExecutor.getToolActivity("read_page", { page = 7, pages = 3 }))
        assert.equal("▤ Reading page 7 ...",
            ToolExecutor.getToolActivity("read_page", { page = 7 }, { page_count = 80 }))
        assert.equal("▤ Reading chapter 4 from page 22 ...",
            ToolExecutor.getToolActivity("read_chapter", { chapter_id = 4, start_page = 22 }))
        assert.equal("☰ Reading the book outline ...",
            ToolExecutor.getToolActivity("get_book_outline", {}))
        assert.equal("☰ Reading local book metadata ...",
            ToolExecutor.getToolActivity("get_book_metadata", {}))
        assert.equal("▤ Checking chapter information ...",
            ToolExecutor.getToolActivity("get_chapter_info", {}))
        assert.equal("▤ Checking the reading position ...",
            ToolExecutor.getToolActivity("get_reading_position", {}))
        assert.equal("▤ Reading the opening pages ...",
            ToolExecutor.getToolActivity("read_book_opening", {}))
        assert.equal(nil, ToolExecutor.getToolActivity("unknown_tool", {}))
    end),

    test("web search progress popup is suppressed when requested", function()
        local UIManager = require("ui/uimanager")
        local shown = 0
        local saved_show, saved_close = UIManager.show, UIManager.close
        local search = helper.extools.tavilyapi.SearchKeywords
        UIManager.show = function() shown = shown + 1 end
        UIManager.close = function() end
        helper.extools.tavilyapi.SearchKeywords = function() return true, "result" end
        local ok, err = pcall(function()
            local handler = { resetTrapWidget = function() return nil end }
            local search_ok = ToolExecutor.executeWebSearch(
                "query", "tavilyapi", handler, 1, nil, { show_progress = false })
            assert.isTrue(search_ok)
            assert.equal(0, shown, "stream mode must not show the popup")

            ToolExecutor.executeWebSearch("query", "tavilyapi", handler, 1, nil)
            assert.equal(1, shown, "non-stream mode keeps the progress popup")
        end)
        UIManager.show, UIManager.close = saved_show, saved_close
        helper.extools.tavilyapi.SearchKeywords = search
        if not ok then error(err, 0) end
    end),

    test("tool activity is attached to each provider's tool-call turn", function()
        local messages = ToolExecutor.buildToolResultMessages{
            format = "openai",
            raw_assistant = { role = "assistant", tool_calls = {} },
            tool_results = {
                { tool_name = "assistant_web_search", tool_activity = "🌐 old maps" },
                { tool_name = "search_book", tool_activity = "⌕ Searching the book for: river ..." },
            },
        }
        local activity = ASUtils.get_attr(messages[1], "tool_activity")
        assert.matches(activity, "🌐 old maps")
        assert.matches(activity, "⌕ Searching the book for: river")

        messages = ToolExecutor.buildToolResultMessages{
            format = "anthropic",
            raw_assistant = { { type = "tool_use", id = "tool-2", name = "read_page", input = { page = 3 } } },
            tool_results = {
                { tool_name = "read_page", tool_activity = "▤ Reading page 3 ..." },
            },
        }
        assert.equal(ASUtils.get_attr(messages[1], "tool_activity"),
            "▤ Reading page 3 ...\n")

        messages = ToolExecutor.buildToolResultMessages{
            format = "gemini",
            raw_assistant = { role = "model", parts = {} },
            tool_results = {
                { tool_name = "get_book_outline", tool_activity = "☰ Reading the book outline ..." },
            },
        }
        assert.equal(ASUtils.get_attr(messages[1], "tool_activity"),
            "☰ Reading the book outline ...\n")
    end),

    test("responses: reasoning content block populates reasoning", function()
        local result = ToolExecutor.parseToolCallsResponse({
            output = {
                {
                    id = "rs_1",
                    type = "reasoning",
                    status = "completed",
                    content = { { type = "reasoning_text", text = "step by step" } },
                    summary = {},
                },
            },
        }, "responses")
        assert.equal(result.content, nil)
        assert.equal(result.reasoning, "step by step")
    end),

    test("responses: array summary entries are collected", function()
        local result = ToolExecutor.parseToolCallsResponse({
            output = {
                {
                    type = "reasoning",
                    summary = {
                        "plain entry",
                        { type = "summary_text", text = "table entry" },
                    },
                },
            },
        }, "responses")
        assert.equal(result.reasoning, "plain entry\ntable entry")
    end),

    test("responses: legacy string summary and root text still work", function()
        local from_summary = ToolExecutor.parseToolCallsResponse({
            output = { { type = "reasoning", summary = "summary text" } },
        }, "responses")
        assert.equal(from_summary.reasoning, "summary text")

        local from_text = ToolExecutor.parseToolCallsResponse({
            output = { { type = "reasoning", text = "body text" } },
        }, "responses")
        assert.equal(from_text.reasoning, "body text")
    end),

    test("responses: summary entries precede body text", function()
        local result = ToolExecutor.parseToolCallsResponse({
            output = {
                {
                    type = "reasoning",
                    summary = { "snapshot" },
                    text = "body",
                    content = { { type = "reasoning_text", text = "block body" } },
                },
            },
        }, "responses")
        assert.equal(result.reasoning, "snapshot\nbody\nblock body")
    end),

    test("responses: message content accepts output_text and text blocks", function()
        local output_text = ToolExecutor.parseToolCallsResponse({
            output = { { type = "message", content = {
                { type = "output_text", text = "hello" },
            } } },
        }, "responses")
        assert.equal(output_text.content, "hello")

        local text = ToolExecutor.parseToolCallsResponse({
            output = { { type = "message", content = {
                { type = "text", text = "hi" },
            } } },
        }, "responses")
        assert.equal(text.content, "hi")

        local legacy_string = ToolExecutor.parseToolCallsResponse({
            output = { { type = "message", content = "plain" } },
        }, "responses")
        assert.equal(legacy_string.content, "plain")
    end),

    test("responses: mixed reasoning and message returns both fields", function()
        local result = ToolExecutor.parseToolCallsResponse({
            output = {
                { type = "reasoning", content = { { type = "reasoning_text", text = "think" } } },
                { type = "message", content = { { type = "output_text", text = "answer" } } },
            },
        }, "responses")
        assert.equal(result.content, "answer")
        assert.equal(result.reasoning, "think")
        assert.equal(result.tool_calls, nil)
    end),

    test("responses: reasoning-only response has nil content", function()
        local result = ToolExecutor.parseToolCallsResponse({
            output = {
                { type = "reasoning", summary = { { type = "summary_text", text = "only thought" } } },
            },
        }, "responses")
        assert.equal(result.content, nil)
        assert.equal(result.reasoning, "only thought")
    end),

    test("responses: tool call response keeps raw_assistant shape", function()
        local result = ToolExecutor.parseToolCallsResponse({
            output = {
                { type = "reasoning", summary = "why" },
                { type = "function_call", call_id = "call_1", name = "web_search", arguments = '{"q":"x"}' },
            },
        }, "responses")
        assert.notNil(result.tool_calls)
        assert.equal(result.tool_calls[1].tool_call_id, "call_1")
        assert.equal(result.tool_calls[1].name, "web_search")
        assert.equal(result.reasoning, "why")
        assert.notNil(result.raw_assistant)
        assert.equal(result.raw_assistant.role, "assistant")
    end),

    test("stripUrls: removes percent-encoded URLs and unwraps markdown links", function()
        local raw = "See [Wikipedia](https://zh.wikipedia.org/wiki/%E9%B2%81%E8%BF%85_(%E4%BD%9C%E5%AE%B6)) "
            .. "and (https://example.com/a%20b) or https://example.com/path?q=%E4%B8%AD%E6%96%87."
        local cleaned = ToolExecutor.stripUrls(raw)
        assert.matches(cleaned, "See Wikipedia")
        assert.notMatches(cleaned, "https://")
        assert.notMatches(cleaned, "%%E9")
        assert.notMatches(cleaned, "%%E4")
    end),

    test("book tools: provider definitions use each wire format", function()
        local openai = ToolExecutor.buildToolDefinitions("openai", "none", true)
        local anthropic = ToolExecutor.buildToolDefinitions("anthropic", "none", true)
        local gemini = ToolExecutor.buildToolDefinitions("gemini", "none", true)
        local responses = ToolExecutor.buildToolDefinitions("responses", "none", true)

        assert.equal(8, #openai)
        assert.equal("get_book_metadata", openai[1]["function"].name)
        assert.equal("get_book_outline", openai[2]["function"].name)
        assert.equal(nil, openai[2]["function"].parameters.required)
        assert.equal("search_book", openai[5]["function"].name)
        assert.equal("query", openai[5]["function"].parameters.required[1])
        assert.equal("read_page", openai[6]["function"].name)
        assert.equal(5, openai[6]["function"].parameters.properties.pages.maximum)
        assert.equal("read_chapter", openai[7]["function"].name)
        assert.equal("read_book_opening", openai[8]["function"].name)
        assert.equal("get_book_outline", anthropic[2].name)
        assert.equal("get_book_metadata", gemini[1].function_declarations[1].name)
        assert.equal("read_page", responses[6].name)
        assert.equal(nil, ToolExecutor.buildToolDefinitions("openai", "none", false))

        local both = ToolExecutor.buildToolDefinitions("openai", "tavilyapi", true)
        assert.equal(9, #both)
        assert.equal("assistant_web_search", both[1]["function"].name)
        assert.equal("get_book_metadata", both[2]["function"].name)
    end),

    test("tool call normalization keeps name and decoded arguments", function()
        local id, name, args = ToolExecutor.extractToolCall({
            tool_call_id = "call-1",
            name = "read_page",
            arguments = '{"page":7}',
        })
        assert.equal("call-1", id)
        assert.equal("read_page", name)
        assert.equal(7, args.page)

        id, name, args = ToolExecutor.extractToolCall({
            id = "tool-2",
            name = "search_book",
            input = { query = "word" },
        })
        assert.equal("tool-2", id)
        assert.equal("search_book", name)
        assert.equal("word", args.query)

        id, name, args = ToolExecutor.extractToolCall({
            id = "fc-3",
            name = "read_page",
            args = { page = 3 },
        })
        assert.equal("fc-3", id)
        assert.equal("read_page", name)
        assert.equal(3, args.page)
    end),

    test("stream raw tool calls preserve the model-requested name", function()
        local ok, raw = ToolExecutor.buildRawAssistantForToolCall({
            { id = "call-1", name = "read_page", arguments = '{"page":2}' },
        }, "openai")
        assert.isTrue(ok)
        assert.equal("read_page", raw.tool_calls[1]["function"].name)
        assert.equal('{"page":2}', raw.tool_calls[1]["function"].arguments)

        ok, raw = ToolExecutor.buildRawAssistantForToolCall({
            { id = "tool-1", name = "read_page", input = { page = 2 } },
        }, "anthropic")
        assert.isTrue(ok)
        assert.equal("read_page", raw[1].name)
        assert.equal(2, raw[1].input.page)

        ok, raw = ToolExecutor.buildRawAssistantForToolCall({
            { id = "fc-1", name = "read_page", args = { page = 2 } },
            { id = "fc-2", name = "get_reading_position", args = {} },
        }, "gemini", { signature = "sig" })
        assert.isTrue(ok)
        assert.equal("read_page", raw.parts[1].functionCall.name)
        assert.equal("sig", raw.parts[1].thoughtSignature)
        assert.equal(nil, raw.parts[2].thoughtSignature,
            "only the first parallel function call carries the signature")

        local raw_parts = {
            { text = "thought", thoughtSignature = "sig-1" },
            { toolCall = { id = "t1", toolType = "GOOGLE_SEARCH_WEB" } },
            { functionCall = { id = "fc-1", name = "read_page", args = { page = 2 } },
              thoughtSignature = "sig-2" },
        }
        ok, raw = ToolExecutor.buildRawAssistantForToolCall({
            { id = "fc-1", name = "read_page", args = { page = 2 } },
        }, "gemini", { raw_parts = raw_parts })
        assert.isTrue(ok)
        assert.equal(raw_parts, raw.parts)
    end),

    test("book image messages serialize to each provider's image block", function()
        local message = { role = "user", content = "Page image attached." }
        ASUtils.set_attr(message, "book_images", {
            { media_type = "image/png", data = "cG5n", label = "Page 3 of 10" },
        })

        local openai = ToolExecutor.toOpenAIMessage(message)
        assert.matches(openai.content[2].text, "Page image: Page 3 of 10")
        assert.equal("image_url", openai.content[3].type)
        assert.matches(openai.content[3].image_url.url, "^data:image/png;base64,")

        local anthropic = ToolExecutor.toAnthropicContent(message)
        assert.matches(anthropic[2].text, "Page image: Page 3 of 10")
        assert.equal("image", anthropic[3].type)
        assert.equal("base64", anthropic[3].source.type)
        assert.equal("cG5n", anthropic[3].source.data)

        local gemini = ToolExecutor.toGeminiParts(message)
        assert.matches(gemini[2].text, "Page image: Page 3 of 10")
        assert.equal("image/png", gemini[3].inlineData.mimeType)
        assert.equal("cG5n", gemini[3].inlineData.data)

        local responses = ToolExecutor.toResponsesContent(message)
        assert.matches(responses[2].text, "Page image: Page 3 of 10")
        assert.equal("input_image", responses[3].type)
        assert.matches(responses[3].image_url, "^data:image/png;base64,")
    end),

    test("tool results keep images request-scoped and preserve the tool id", function()
        local messages = ToolExecutor.buildToolResultMessages{
            format = "openai",
            raw_assistant = { role = "assistant", tool_calls = {} },
            tool_results = {
                {
                    tool_name = "read_page",
                    tool_call_id = "call-1",
                    result = "Page 3 has no text layer.",
                    images = {
                        { media_type = "image/png", data = "cG5n" },
                        { media_type = "image/png", data = "cG5nMg==" },
                    },
                },
            },
        }
        assert.equal("tool", messages[2].role)
        assert.equal("call-1", messages[2].tool_call_id)
        assert.equal("Page 3 has no text layer.", messages[2].content)
        assert.equal(true, ASUtils.get_attr(messages[3], "book_images_only"))
        assert.equal("cG5n", ASUtils.get_attr(messages[3], "book_images")[1].data)
        assert.equal(2, #ASUtils.get_attr(messages[3], "book_images"))

        messages = ToolExecutor.buildToolResultMessages{
            format = "anthropic",
            raw_assistant = { { type = "tool_use", id = "tool-2", name = "read_page", input = { page = 3 } } },
            tool_results = {
                {
                    tool_name = "read_page",
                    tool_call_id = "tool-2",
                    result = "Page image attached.",
                    image = { media_type = "image/png", data = "cG5n" },
                },
            },
        }
        assert.equal("tool-2", messages[2].content[1].tool_use_id)
        assert.equal("cG5n", ASUtils.get_attr(messages[2], "book_images")[1].data)

        messages = ToolExecutor.buildToolResultMessages{
            format = "gemini",
            raw_assistant = { role = "model", parts = {} },
            tool_results = {
                {
                    tool_name = "read_page",
                    tool_call_id = "fc-3",
                    result = "Page image attached.",
                    image = { media_type = "image/png", data = "cG5n" },
                },
            },
        }
        assert.equal("read_page", messages[2].parts[1].functionResponse.name)
        assert.equal("fc-3", messages[2].parts[1].functionResponse.id)
        assert.equal("cG5n", ASUtils.get_attr(messages[2], "book_images")[1].data)
    end),
}

return helper.runTests("core/tool_executor", tests)
