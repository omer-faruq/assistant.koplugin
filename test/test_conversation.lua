-- test_conversation.lua
-- Unit tests for the new core/conversation module:
--   * TurnPolicy.resolve computes tool_mode from web_search_intent + global setting
--   * TurnPolicy respects explicit prompt_config.use_websearch
--   * TurnPolicy falls back to global web_search when no intent given
--   * TurnPolicy.suggestions follows Prompts.isSuggestionsEnabled
--   * QueryRequest freezes messages (deep copy, no shared mutation)
--   * Session.append + freeze_request produce a clean request snapshot
local helper = require("test.helper")
local assert = helper.assert
local Conversation = require("core/conversation")
local koutil = require("util")
local ASUtils = require("utils/base")

local function test(name, fn)
    return { name = name, fn = fn }
end

local function make_settings(web_search, suggestions)
    return {
        readSetting = function(_, key, def)
            if key == "use_websearch" then return web_search or "none" end
            if key == "auto_prompt_suggest" then return suggestions ~= false end
            if key == "use_stream_mode" then return true end
            return def
        end,
    }
end

local function make_querier(answer, err)
    local calls = {}
    return {
        calls = calls,
        query = function(_, history, title, options)
            calls[#calls + 1] = { history = history, title = title, options = options }
            return answer, err
        end,
        showError = function(_, shown_err)
            calls.error = shown_err
        end,
    }
end

local tests = {
    test("TurnPolicy: web_search_intent=true + global builtin -> tool_mode=builtin", function()
        local input = Conversation.TurnInput:new{
            kind = "free",
            origin = "typed",
            text = "What's new?",
            web_search_intent = true,
        }
        local policy = Conversation.TurnPolicy.resolve(input, make_settings("builtin"), "builtin")
        assert.isTrue(policy.tool_requested)
        assert.equal("builtin", policy.tool_mode)
    end),

    test("TurnPolicy: web_search_intent=false -> tool_mode=none even with global enabled", function()
        local input = Conversation.TurnInput:new{
            kind = "free",
            origin = "typed",
            text = "Hello",
            web_search_intent = false,
        }
        local policy = Conversation.TurnPolicy.resolve(input, make_settings("builtin"), "builtin")
        assert.isFalse(policy.tool_requested)
        assert.equal("none", policy.tool_mode)
    end),

    test("TurnPolicy: no intent + prompt_config.use_websearch=true -> uses global", function()
        local input = Conversation.TurnInput:new{
            kind = "preset",
            origin = "prompt_button",
            text = "Summarize",
            prompt_config = { use_websearch = true },
        }
        local policy = Conversation.TurnPolicy.resolve(input, make_settings("tavilyapi"), "tavilyapi")
        assert.isTrue(policy.tool_requested)
        assert.equal("tavilyapi", policy.tool_mode)
    end),

    test("TurnPolicy: no intent + prompt_config.use_websearch=false -> tool_mode=none", function()
        local input = Conversation.TurnInput:new{
            kind = "preset",
            origin = "prompt_button",
            text = "Summarize",
            prompt_config = { use_websearch = false },
        }
        local policy = Conversation.TurnPolicy.resolve(input, make_settings("builtin"), "builtin")
        assert.isFalse(policy.tool_requested)
        assert.equal("none", policy.tool_mode)
    end),

    test("TurnPolicy: tool_requested=true but global=none -> tool_mode=none", function()
        local input = Conversation.TurnInput:new{
            kind = "free",
            origin = "typed",
            text = "Search for X",
            web_search_intent = true,
        }
        local policy = Conversation.TurnPolicy.resolve(input, make_settings("none"), "none")
        assert.isTrue(policy.tool_requested)
        assert.equal("none", policy.tool_mode)
    end),

    test("TurnPolicy: suggestions follows global auto_prompt_suggest", function()
        local input = Conversation.TurnInput:new{
            kind = "free",
            origin = "typed",
            text = "Hello",
        }
        local policy = Conversation.TurnPolicy.resolve(input, make_settings("builtin", true), "builtin")
        assert.isTrue(policy.suggestions)
    end),

    test("TurnPolicy: suggestions disabled globally", function()
        local input = Conversation.TurnInput:new{
            kind = "free",
            origin = "typed",
            text = "Hello",
        }
        local policy = Conversation.TurnPolicy.resolve(input, make_settings("builtin", false), "builtin")
        assert.isFalse(policy.suggestions)
    end),

    test("TurnPolicy: context_mode=refresh for free questions", function()
        local input = Conversation.TurnInput:new{
            kind = "free",
            origin = "typed",
            text = "Hello",
        }
        local policy = Conversation.TurnPolicy.resolve(input, make_settings("builtin"), "builtin")
        assert.equal("refresh", policy.context_mode)
    end),

    test("TurnPolicy: context_mode=none for preset without use_book_context", function()
        local input = Conversation.TurnInput:new{
            kind = "preset",
            origin = "prompt_button",
            text = "Summarize",
            prompt_config = {},
        }
        local policy = Conversation.TurnPolicy.resolve(input, make_settings("builtin"), "builtin")
        assert.equal("none", policy.context_mode)
    end),

    test("TurnPolicy: context_mode=refresh for preset with use_book_context", function()
        local input = Conversation.TurnInput:new{
            kind = "preset",
            origin = "prompt_button",
            text = "Summarize",
            prompt_config = { use_book_context = true },
        }
        local policy = Conversation.TurnPolicy.resolve(input, make_settings("builtin"), "builtin")
        assert.equal("refresh", policy.context_mode)
    end),

    test("QueryRequest: stores messages by reference (freeze_request does the copy)", function()
        -- QueryRequest itself is a lightweight snapshot; the deep copy
        -- happens in Session:freeze_request so that callers can build
        -- requests from mutable session state safely.
        local messages = {
            { role = "system", content = "system prompt" },
            { role = "user", content = "Hello" },
        }
        local req = Conversation.QueryRequest:new{
            messages = messages,
            stream = false,
            tool_mode = "builtin",
            title = "Test",
            identity = { label = "Provider", model = "model-x" },
        }
        assert.equal(2, #req.messages)
        assert.equal("Hello", req.messages[2].content)
        assert.equal("builtin", req.tool_mode)
        assert.equal("Test", req.title)
    end),

    test("Session: freeze_request deep-copies messages", function()
        local session = Conversation.Session:new{
            assistant = { settings = make_settings("builtin") },
        }
        session:append({ role = "system", content = "system" })
        session:append({ role = "user", content = "Hello" })
        local policy = Conversation.TurnPolicy:new{
            tool_requested = false,
            tool_mode = "none",
            suggestions = false,
            context_mode = "none",
        }
        local req = session:freeze_request(policy, { label = "P", model = "M" })
        -- Mutate session after freeze; request must not change
        session.history[2].content = "Mutated"
        assert.equal("Hello", req.messages[2].content)
        assert.equal(2, #req.messages)
    end),

    test("Session: append + freeze_request produces clean snapshot", function()
        local session = Conversation.Session:new{
            assistant = { settings = make_settings("builtin") },
            title = "Test Session",
        }
        session:append({ role = "system", content = "system" })
        session:append({ role = "user", content = "Hello" })
        local policy = Conversation.TurnPolicy:new{
            tool_requested = false,
            tool_mode = "none",
            suggestions = false,
            context_mode = "none",
        }
        local identity = { label = "P", model = "M" }
        local req = session:freeze_request(policy, identity)
        assert.equal(2, #req.messages)
        assert.equal("system", req.messages[1].content)
        assert.equal("Hello", req.messages[2].content)
        assert.equal("none", req.tool_mode)
    end),

    test("QueryRun: drops transport-only image turns and clears retained image bytes", function()
        local history = { { role = "user", content = "Question" } }
        local image_only = { role = "user", content = {} }
        ASUtils.set_attr(image_only, "book_images", { { data = "bytes" } })
        ASUtils.set_attr(image_only, "book_images_only", true)
        local function_response = { role = "user", content = { { type = "tool_result" } } }
        ASUtils.set_attr(function_response, "book_images", { { data = "bytes" } })

        local run = Conversation.QueryRun:new()
        run:add_wire_messages({ image_only, function_response })
        run:commit(history)

        assert.equal(2, #history)
        assert.equal(function_response, history[2])
        assert.equal(nil, ASUtils.get_attr(history[2], "book_images"))
    end),

    test("query_and_append: appends the answer with the suggestion switch", function()
        local querier = make_querier("Answer")
        local history = { { role = "user", content = "Question" } }
        local options = {
            use_websearch = "builtin",
            use_book_tools = false,
            include_book_metadata_context = true,
            include_book_synopsis_context = true,
            book_toc_up_to_current_position = true,
        }
        local answer, err = Conversation.query_and_append(querier, {
            message_history = history,
            title = "Explain",
            options = options,
            show_suggestions = true,
        })
        assert.equal("Answer", answer)
        assert.equal(nil, err)
        assert.equal(2, #history)
        assert.equal("assistant", history[2].role)
        assert.equal("Answer", history[2].content)
        assert.isTrue(ASUtils.get_attr(history[2], "show_suggestions"))
        assert.equal("Explain", querier.calls[1].title)
        assert.equal("builtin", querier.calls[1].options.use_websearch)
        assert.isTrue(querier.calls[1].options.use_book_tools)
        assert.isFalse(querier.calls[1].options.include_book_page_context)
        assert.isTrue(querier.calls[1].options.include_book_metadata_context)
        assert.isTrue(querier.calls[1].options.include_book_synopsis_context)
        assert.isTrue(querier.calls[1].options.book_toc_up_to_current_position)
        assert.isFalse(options.use_book_tools, "request options should not be mutated")
    end),

    test("query_and_append: reports the error and leaves the history unchanged", function()
        local querier = make_querier(nil, "request failed")
        local history = { { role = "user", content = "Question" } }
        local answer, err = Conversation.query_and_append(querier, {
            message_history = history,
            show_suggestions = false,
        })
        assert.equal(nil, answer)
        assert.equal("request failed", err)
        assert.equal(1, #history)
        assert.equal("request failed", querier.calls.error)
    end),

    test("query_and_append: if_present skips an empty answer", function()
        local querier = make_querier(nil)
        local history = { { role = "user", content = "Question" } }
        local answer, err = Conversation.query_and_append(querier, {
            message_history = history,
            append_answer = "if_present",
        })
        assert.equal(nil, answer)
        assert.equal(nil, err)
        assert.equal(1, #history)
    end),

    test("build_prompt_turn: suggestion_config overrides the turn's prompt", function()
        local message, suggestions = Conversation.build_prompt_turn{
            settings = make_settings("builtin", true),
            prompt_config = { show_suggestions = true },
            suggestion_config = { show_suggestions = false },
            content = "Explain.",
        }
        assert.isFalse(suggestions)
        assert.isFalse(ASUtils.get_attr(message, "show_suggestions"))
    end),

    test("build_prompt_turn: content and metadata share the configured policy", function()
        local prompt_config = {
            use_websearch = true,
            show_suggestions = false,
        }
        local message, suggestions = Conversation.build_prompt_turn{
            settings = make_settings("builtin", true),
            prompt_config = prompt_config,
            content = "Explain this passage.",
            user_input = "Keep it brief.",
            prompt_title = "Explain",
            highlight_text = "A passage.",
        }
        assert.equal("user", message.role)
        assert.equal("Explain this passage.", message.content)
        assert.isFalse(suggestions)
        assert.equal("Keep it brief.", ASUtils.get_attr(message, "user_input"))
        assert.equal("Explain", ASUtils.get_attr(message, "prompt_title"))
        assert.equal("A passage.", ASUtils.get_attr(message, "highlight_text"))
        assert.isTrue(ASUtils.get_attr(message, "use_websearch"))
        assert.isFalse(ASUtils.get_attr(message, "show_suggestions"))
        assert.equal(nil, message.prompt_title)
    end),
}

return helper.runTests("conversation.lua", tests)
