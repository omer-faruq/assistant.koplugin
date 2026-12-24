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
        assert.equal("Reading the opening pages of the book ...",
            ToolExecutor.getToolStatus("read_book_opening", {}))
    end),

    test("tool status describes an MCP tool by title and first argument", function()
        local search = { exposed_name = "web_search_exa", title = "Web Search" }
        assert.equal("Web Search: old maps ...",
            ToolExecutor.getToolStatus("web_search_exa", { query = "old maps" }, nil, search))
        assert.equal("Tavily Extract: https://example.com/a ...",
            ToolExecutor.getToolStatus("tavily_extract",
                { urls = { "https://example.com/a" } }, nil,
                { exposed_name = "tavily_extract", title = "Tavily Extract" }))
        assert.equal("Running tool: web_search_exa ...",
            ToolExecutor.getToolStatus("web_search_exa", {}, nil,
                { exposed_name = "web_search_exa" }))
    end),

    test("tool activity records web and local book actions", function()
        local search = { exposed_name = "web_search_exa", title = "Web Search" }
        assert.equal("🌐 Web Search: old maps",
            ToolExecutor.getToolActivity("web_search_exa",
                { query = "old maps" }, nil, "mcp:1", search))
        assert.equal("🌐 Web Search",
            ToolExecutor.getToolActivity("web_search_exa", {}, nil, "mcp:1", search))
        assert.equal("⌕ Searching the book for: river ...",
            ToolExecutor.getToolActivity("search_book", { query = "river" }))
        assert.equal("▤ Reading pages 7-9 ...",
            ToolExecutor.getToolActivity("read_page", { page = 7, pages = 3 }))
        assert.equal("▤ Reading page 7 ...",
            ToolExecutor.getToolActivity("read_page", { page = 7 }, { page_count = 80 }))
        assert.equal("§ Reading chapter 4 from page 22 ...",
            ToolExecutor.getToolActivity("read_chapter", { chapter_id = 4, start_page = 22 }))
        assert.equal("☰ Reading the book outline ...",
            ToolExecutor.getToolActivity("get_book_outline", {}))
        assert.equal("⚙ Reading local book metadata ...",
            ToolExecutor.getToolActivity("get_book_metadata", {}))
        assert.equal("¶ Checking chapter information ...",
            ToolExecutor.getToolActivity("get_chapter_info", {}))
        assert.equal("◎ Checking the reading position ...",
            ToolExecutor.getToolActivity("get_reading_position", {}))
        assert.equal("▥ Reading the opening pages of the book ...",
            ToolExecutor.getToolActivity("read_book_opening", {}))
        assert.equal(nil, ToolExecutor.getToolActivity("unknown_tool", {}))
    end),

    test("executeMcpTool calls the original remote tool and flattens its result", function()
        local called
        local session = {
            tool_map = {
                tavily_search = {
                    exposed_name = "tavily_search",
                    original_name = "tavily_search",
                    title = "Tavily Search",
                },
            },
            client = {
                callTool = function(_, name, args)
                    called = { name = name, args = args }
                    return { content = { { type = "text", text = "result" } } }
                end,
            },
        }
        local ok, result = ToolExecutor.executeMcpTool(
            session, "tavily_search", { query = "old maps" }, { show_progress = false })
        assert.isTrue(ok)
        assert.equal("result", result)
        assert.equal("tavily_search", called.name)
        assert.equal("old maps", called.args.query)

        local ok2, err = ToolExecutor.executeMcpTool(session, "missing_tool", {})
        assert.isFalse(ok2)
        assert.notNil(err)
    end),

    test("tool activity is attached to each provider's tool-call turn", function()
        local messages = ToolExecutor.buildToolResultMessages{
            format = "openai",
            raw_assistant = { role = "assistant", tool_calls = {} },
            tool_results = {
                { tool_name = "web_search_exa", tool_activity = "🌐 old maps" },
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

    test("book tools: provider definitions use each wire format", function()
        local openai = ToolExecutor.buildToolDefinitions("openai", true)
        local anthropic = ToolExecutor.buildToolDefinitions("anthropic", true)
        local gemini = ToolExecutor.buildToolDefinitions("gemini", true)
        local responses = ToolExecutor.buildToolDefinitions("responses", true)

        assert.equal(8, #openai)
        assert.equal("get_book_metadata", openai[1]["function"].name)
        assert.equal("get_book_outline", openai[2]["function"].name)
        assert.equal(nil, openai[2]["function"].parameters.required)
        assert.equal("search_book", openai[5]["function"].name)
        assert.equal("query", openai[5]["function"].parameters.required[1])
        assert.equal("boolean",
            openai[5]["function"].parameters.properties.include_page_text.type)
        assert.equal("read_page", openai[6]["function"].name)
        assert.equal(5, openai[6]["function"].parameters.properties.pages.maximum)
        assert.equal("read_chapter", openai[7]["function"].name)
        assert.equal("read_book_opening", openai[8]["function"].name)
        assert.equal("get_book_outline", anthropic[2].name)
        assert.equal("get_book_metadata", gemini[1].function_declarations[1].name)
        assert.equal("read_page", responses[6].name)
        assert.equal(nil, ToolExecutor.buildToolDefinitions("openai", false))
    end),

    test("selectMcpTools defaults to search/fetch tools and skips heavy or destructive ones", function()
        local raw = {
            { name = "web_search_exa", annotations = { readOnlyHint = true } },
            { name = "web_fetch_exa", annotations = { readOnlyHint = true } },
            { name = "tavily_search", annotations = { readOnlyHint = true } },
            { name = "tavily_extract" },
            { name = "tavily_crawl", annotations = { readOnlyHint = true } },
            { name = "tavily_map", annotations = { readOnlyHint = true } },
            { name = "tavily_research", annotations = { readOnlyHint = true } },
            { name = "web_search_danger", annotations = { destructiveHint = true } },
            { name = "web_search_writer", annotations = { readOnlyHint = false } },
        }
        local selected = ToolExecutor.selectMcpTools(raw)
        local names = {}
        for i = 1, #selected do names[#names + 1] = selected[i].original_name end
        assert.equal(table.concat(names, ","),
            "web_search_exa,web_fetch_exa,tavily_search,tavily_extract")
    end),

    test("selectMcpTools treats a null readOnlyHint as unset, not as a rejection", function()
        local json = require("rapidjson")
        local raw = json.decode(
            '[{"name":"web_search_exa","annotations":{"readOnlyHint":null,"destructiveHint":null}},'
            .. '{"name":"web_search_nulldest","annotations":{"destructiveHint":null}},'
            .. '{"name":"web_search_writer","annotations":{"readOnlyHint":false}}]').tools or
            json.decode(
            '[{"name":"web_search_exa","annotations":{"readOnlyHint":null,"destructiveHint":null}},'
            .. '{"name":"web_search_nulldest","annotations":{"destructiveHint":null}},'
            .. '{"name":"web_search_writer","annotations":{"readOnlyHint":false}}]')
        local selected = ToolExecutor.selectMcpTools(raw)
        local names = {}
        for i = 1, #selected do names[#names + 1] = selected[i].original_name end
        assert.equal(table.concat(names, ","), "web_search_exa,web_search_nulldest")
    end),

    test("selectMcpTools allowlist overrides the default filter", function()
        local raw = {
            { name = "tavily_search" },
            { name = "tavily_map" },
            { name = "tavily_research" },
        }
        local selected = ToolExecutor.selectMcpTools(raw, { "tavily_map", "tavily_research" })
        assert.equal(#selected, 2)
        assert.equal(selected[1].original_name, "tavily_map")
        assert.equal(selected[2].original_name, "tavily_research")
    end),

    test("selectMcpTools sanitizes colliding names and truncates descriptions", function()
        local raw = {
            { name = "search.web:tool", description = string.rep("d", 800) },
            { name = "search_web_tool" },
        }
        local selected = ToolExecutor.selectMcpTools(raw)
        assert.equal(selected[1].exposed_name, "search_web_tool")
        assert.equal(#selected[1].description, 500)
        assert.isTrue(selected[2].exposed_name ~= selected[1].exposed_name)
    end),

    test("MCP tool definitions translate to each provider shape with cleaned schemas", function()
        local tool = {
            exposed_name = "web_search_exa",
            original_name = "web_search_exa",
            description = "Search the web",
            input_schema = {
                ["$schema"] = "http://json-schema.org/draft-07/schema#",
                type = "object",
                properties = {
                    query = { type = "string" },
                    numResults = {
                        anyOf = { { type = "number" }, { type = "null" } },
                        default = 5,
                    },
                    objective = { type = "string" },
                },
                required = { "query", "objective" },
                additionalProperties = false,
            },
        }
        local openai = ToolExecutor.buildToolDefinitions("openai", false, { tool })
        assert.equal(openai[1]["function"].name, "web_search_exa")
        local schema = openai[1]["function"].parameters
        assert.equal(schema["$schema"], nil)
        assert.equal(schema.additionalProperties, false)
        assert.equal(schema.properties.numResults.type, "number")
        assert.equal(schema.properties.numResults.anyOf, nil)
        assert.equal(schema.properties.numResults.default, 5)
        assert.equal(schema.required[2], "objective")

        local anthropic = ToolExecutor.buildToolDefinitions("anthropic", false, { tool })
        assert.equal(anthropic[1].input_schema.properties.query.type, "string")

        local responses = ToolExecutor.buildToolDefinitions("responses", false, { tool })
        assert.equal(responses[1].name, "web_search_exa")

        local gemini = ToolExecutor.buildToolDefinitions("gemini", false, { tool })
        local declaration = gemini[1].function_declarations[1]
        assert.equal(declaration.name, "web_search_exa")
        assert.equal(declaration.parameters.properties.numResults.type, "number")
        assert.equal(declaration.parameters.properties.numResults.nullable, true)
        assert.equal(declaration.parameters.properties.numResults.default, nil)

        local noargs = ToolExecutor.buildToolDefinitions("gemini", false, {
            { exposed_name = "ping", description = "ping",
              input_schema = { type = "object", properties = {} } },
        })
        assert.equal(noargs[1].function_declarations[1].parameters, nil)
    end),

    test("Gemini cleaning drops invalid enums, empty nested properties, and dangling required", function()
        local schema = {
            type = "object",
            properties = {
                count = { type = "integer", enum = { 1, 2, 5 } },
                mode = { type = "string", enum = { "fast", "", "deep" } },
                filter = { type = "object", properties = {} },
                gone = true,
            },
            required = { "count", "gone" },
        }
        local gemini = ToolExecutor.cleanMcpSchema(schema, "gemini")
        assert.equal(nil, gemini.properties.count.enum,
            "Gemini enum is string-typed; integer enums must be dropped")
        assert.equal(2, #gemini.properties.mode.enum)
        assert.equal("fast", gemini.properties.mode.enum[1])
        assert.equal(nil, gemini.properties.filter.properties,
            "empty nested properties must be omitted")
        assert.equal(nil, gemini.properties.gone)
        assert.equal(1, #gemini.required)
        assert.equal("count", gemini.required[1])

        local openai = ToolExecutor.cleanMcpSchema(schema, "openai")
        assert.equal(3, #openai.properties.count.enum,
            "non-Gemini formats keep typed enums")
    end),

    test("filterMcpArgs drops undeclared and null arguments before dispatch", function()
        local json = require("rapidjson")
        local tool = {
            input_schema = {
                type = "object",
                properties = {
                    query = { type = "string" },
                    topic = { type = "string", enum = { "general", "news" } },
                    country = { type = "string" },
                    options = {
                        type = "object",
                        properties = { depth = { type = "string" } },
                    },
                },
                additionalProperties = false,
            },
        }
        local args = json.decode(
            '{"query":"x","topic":"general","topic_endpoint":"general",'
            .. '"topic_api":"general","country":null,'
            .. '"options":{"depth":"basic","bogus":1}}')
        local filtered = ToolExecutor.filterMcpArgs(tool, args)
        assert.equal("x", filtered.query)
        assert.equal("general", filtered.topic)
        assert.equal(nil, filtered.topic_endpoint)
        assert.equal(nil, filtered.topic_api)
        assert.equal(nil, filtered.country)
        assert.equal("basic", filtered.options.depth)
        assert.equal(nil, filtered.options.bogus)
    end),

    test("leading-hyphen remote tool names get a valid exposed prefix", function()
        local selected = ToolExecutor.selectMcpTools({ { name = "-web_search" } })
        assert.equal(1, #selected)
        assert.isTrue(selected[1].exposed_name:match("^[%a_]") ~= nil,
            "exposed name must start with a letter or underscore")
    end),

    test("schema composition: allOf merges, local $ref resolves, tuple items take the first", function()
        local schema = {
            ["$defs"] = {
                Filter = {
                    type = "object",
                    properties = { q = { type = "string" } },
                    required = { "q" },
                },
            },
            type = "object",
            properties = {
                filter = { ["$ref"] = "#/$defs/Filter" },
                tags = { type = "array", items = { { type = "string" }, { type = "number" } } },
            },
            allOf = {
                { properties = { a = { type = "string" } }, required = { "a" } },
                { properties = { b = { type = "number" } }, required = { "a", "b" } },
            },
        }
        local cleaned = ToolExecutor.cleanMcpSchema(schema, "openai")
        assert.equal("string", cleaned.properties.filter.properties.q.type)
        assert.equal("q", cleaned.properties.filter.required[1])
        assert.equal("string", cleaned.properties.tags.items.type)
        assert.equal("string", cleaned.properties.a.type)
        assert.equal("number", cleaned.properties.b.type)
        assert.equal(2, #cleaned.required, "allOf required lists union without duplicates")

        local def = ToolExecutor.buildMcpToolDefinition({
            exposed_name = "search_tool",
            description = "search",
            input_schema = { allOf = { { type = "object",
                properties = { q = { type = "string" } }, required = { "q" } } } },
        }, "gemini")
        assert.notNil(def.parameters,
            "an allOf-only schema must still produce Gemini parameters")
        assert.equal("string", def.parameters.properties.q.type)
    end),

    test("tool list persists across sessions and loads from cache without network", function()
        local store = {}
        local function fakeAssistant(record)
            return {
                settings = {
                    readSetting = function(_, key, default)
                        local value = store[key]
                        if value == nil then return default end
                        return value
                    end,
                    saveSetting = function(_, key, value) store[key] = value end,
                    delSetting = function(_, key) store[key] = nil end,
                },
                config = {
                    getProvider = function() return record end,
                },
            }
        end
        local exa_record = { url = "https://mcp.exa.ai/mcp", display_name = "Exa" }

        local session1 = ToolExecutor.getMcpSession(fakeAssistant(exa_record), "mcp:1")
        assert.isFalse(session1.from_cache)
        session1.client = {
            listTools = function()
                return { {
                    name = "web_search_exa",
                    description = "Search",
                    inputSchema = { type = "object", properties = { query = { type = "string" } } },
                } }
            end,
        }
        local tools = ToolExecutor.loadMcpTools(session1, { show_progress = false })
        assert.equal(1, #tools)
        assert.equal("web_search_exa", tools[1].exposed_name)
        assert.notNil(store["mcp_tool_cache_mcp:1"], "discovered tools must be persisted")

        -- Fresh assistant (app restart) with the same settings store: the
        -- session seeds from cache and loading never touches the network.
        local session2 = ToolExecutor.getMcpSession(fakeAssistant(exa_record), "mcp:1")
        assert.isTrue(session2.from_cache)
        session2.client = {
            listTools = function() return nil, "SHOULD_NOT_CALL" end,
        }
        local cached_tools, err = ToolExecutor.loadMcpTools(session2, { show_progress = false })
        assert.equal(nil, err)
        assert.equal("web_search_exa", cached_tools[1].exposed_name)
        assert.equal("web_search_exa", session2.tool_map.web_search_exa.original_name)

        -- A changed endpoint invalidates the cached list.
        local session3 = ToolExecutor.getMcpSession(
            fakeAssistant({ url = "https://other.example/mcp", display_name = "Other" }), "mcp:1")
        assert.isFalse(session3.from_cache)
        assert.equal(nil, session3.tools)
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
