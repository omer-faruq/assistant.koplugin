-- test/test_stream_decoder.lua
local helper = require("test.helper")
local assert = helper.assert
local StreamDecoder = require("core/stream_decoder")

local function test(name, fn)
    return { name = name, fn = fn }
end

local Q = '{"q":'

local tests = {
    test("openai: text + reasoning + tool call delta", function()
        local ev = {
            choices = { { delta = { content = "hi", reasoning_content = "think", tool_calls = { { index = 0, id = "c1", ["function"] = { name = "search", arguments = Q } } } }, finish_reason = "tool_calls" } },
        }
        local r = StreamDecoder.decode_openai(ev)
        assert.equal("hi", r.text)
        assert.equal("think", r.reasoning)
        assert.equal("tool_calls", r.finish_reason)
        assert.notNil(r.tool_calls)
        assert.equal(1, #r.tool_calls)
    end),

    test("anthropic: text/thinking/tool deltas", function()
        local r1 = StreamDecoder.decode_anthropic({ type = "content_block_delta", delta = { type = "text_delta", text = "hello" }, index = 0 })
        assert.equal("hello", r1.text)
        local r2 = StreamDecoder.decode_anthropic({ type = "content_block_delta", delta = { type = "thinking_delta", thinking = "reason" }, index = 0 })
        assert.equal("reason", r2.reasoning)
        local r3 = StreamDecoder.decode_anthropic({ type = "content_block_delta", delta = { type = "input_json_delta", partial_json = Q }, index = 1 })
        assert.equal(Q, r3.tool_args_delta)
        local r4 = StreamDecoder.decode_anthropic({ type = "message_delta", delta = { stop_reason = "tool_use" } })
        assert.equal("tool_use", r4.stop_reason)
    end),

    test("gemini: text + thought + functionCall", function()
        local ev = { candidates = { { content = { parts = { { text = "answer" }, { text = "why", thought = true }, { functionCall = { name = "search", args = { q = "x" } } } } }, finishReason = "STOP" } } }
        local r = StreamDecoder.decode_gemini(ev)
        assert.equal("answer", r.text)
        assert.equal("why", r.reasoning)
        assert.notNil(r.tool_call)
        assert.equal("search", r.tool_call.name)
        assert.equal("STOP", r.finish_reason)
    end),

    test("responses: text and tool argument deltas", function()
        local r1 = StreamDecoder.decode_responses({ type = "response.output_text.delta", delta = "hi" })
        assert.equal("hi", r1.text)
        local r2 = StreamDecoder.decode_responses({ type = "response.function_call_arguments.delta", delta = Q, item_id = "item1" })
        assert.equal(Q, r2.tool_args_delta)
        assert.equal("item1", r2.item_id)
        local r3 = StreamDecoder.decode_responses({ type = "response.completed" })
        assert.isTrue(r3.done)
    end),
}

return helper.runTests("stream_decoder.lua", tests)