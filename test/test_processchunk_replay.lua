-- test/test_processchunk_replay.lua
-- Headless replay of Querier:processChunk for a single OpenAI text chunk.
local helper = require("test.helper")
local assert = helper.assert
local Querier = require("core/querier")
local strbuf = require("string.buffer")

local function make_self()
    return {
        reasoning_phase_ended = false,
        stream_phase = nil,
        reasoning_key = nil,
        show_reasoning = false,
        settings = { readSetting = function(_, k, d) if k == "show_reasoning" then return false end return d end },
    }
end

local function test(name, fn)
    return { name = name, fn = fn }
end

local tests = {
    test("openai text chunk is buffered", function()
        local self = make_self()
        local result_buffer = strbuf.new()
        local reasoning_buffer = strbuf.new()
        local tool_call_acc = { current = {}, tools = {}, responses_pending = {}, responses_index = 0 }
        local chunks = {}
        local trunk = function(delta) table.insert(chunks, delta) end
        local ev = { choices = { { delta = { content = "hello" }, finish_reason = nil } } }
        Querier.processChunk(self, ev, trunk, result_buffer, reasoning_buffer, tool_call_acc)
        assert.equal("hello", result_buffer:get())
        assert.equal("answer", self.stream_phase)
    end),

    test("anthropic text delta is buffered", function()
        local self = make_self()
        local result_buffer = strbuf.new()
        local reasoning_buffer = strbuf.new()
        local tool_call_acc = { current = {}, tools = {}, responses_pending = {}, responses_index = 0 }
        local trunk = function(delta) end
        local ev = { type = "content_block_delta", delta = { type = "text_delta", text = "hi" }, index = 0 }
        Querier.processChunk(self, ev, trunk, result_buffer, reasoning_buffer, tool_call_acc)
        assert.equal("hi", result_buffer:get())
        assert.equal("answer", self.stream_phase)
    end),

    test("gemini text part is buffered", function()
        local self = make_self()
        local result_buffer = strbuf.new()
        local reasoning_buffer = strbuf.new()
        local tool_call_acc = { current = {}, tools = {}, responses_pending = {}, responses_index = 0 }
        local trunk = function(delta) end
        local ev = { candidates = { { content = { parts = { { text = "yo" } } }, finishReason = nil } } }
        Querier.processChunk(self, ev, trunk, result_buffer, reasoning_buffer, tool_call_acc)
        assert.equal("yo", result_buffer:get())
        assert.equal("answer", self.stream_phase)
    end),

    test("gemini tool call keeps raw model parts for replay", function()
        local self = make_self()
        local result_buffer = strbuf.new()
        local reasoning_buffer = strbuf.new()
        local tool_call_acc = { current = {}, tools = {}, responses_pending = {}, responses_index = 0 }
        local trunk = function(delta) end
        Querier.processChunk(self, {
            candidates = { { content = { role = "model", parts = {
                { text = "thinking", thoughtSignature = "sig-1" },
            } } } },
        }, trunk, result_buffer, reasoning_buffer, tool_call_acc)
        local signal = Querier.processChunk(self, {
            candidates = { { content = { role = "model", parts = {
                { functionCall = { name = "read_page", id = "fc-1", args = { page = 2 } },
                  thoughtSignature = "sig-2" },
            } } } },
        }, trunk, result_buffer, reasoning_buffer, tool_call_acc)

        assert.equal("TOOLCALLS", signal)
        assert.equal(2, #tool_call_acc.gemini_raw_parts)
        assert.equal("sig-1", tool_call_acc.gemini_raw_parts[1].thoughtSignature)
        assert.equal("fc-1", tool_call_acc.gemini_raw_parts[2].functionCall.id)
        assert.equal("sig-2", tool_call_acc.gemini_raw_parts[2].thoughtSignature)
    end),

    test("responses text and tool call are handled", function()
        local self = make_self()
        local result_buffer = strbuf.new()
        local reasoning_buffer = strbuf.new()
        local tool_call_acc = { current = {}, tools = {}, responses_pending = {}, responses_index = 0 }
        local trunk = function(delta) end
        Querier.processChunk(self, { type = "response.output_text.delta", delta = "hi" }, trunk, result_buffer, reasoning_buffer, tool_call_acc)
        assert.equal("hi", result_buffer:get())
        Querier.processChunk(self, { type = "response.output_item.added", item = { id = "item1", call_id = "call1", type = "function_call", name = "search" } }, trunk, result_buffer, reasoning_buffer, tool_call_acc)
        Querier.processChunk(self, { type = "response.function_call_arguments.delta", item_id = "item1", delta = '{"q":' }, trunk, result_buffer, reasoning_buffer, tool_call_acc)
        local signal = Querier.processChunk(self, { type = "response.function_call_arguments.done", item_id = "item1", arguments = '{"q":"x"}' }, trunk, result_buffer, reasoning_buffer, tool_call_acc)
        assert.equal("TOOLCALLS", signal)
        assert.equal(1, #tool_call_acc.tools)
        assert.equal("call1", tool_call_acc.tools[1].id)
        assert.equal('{"q":"x"}', tool_call_acc.tools[1].arguments)
        assert.equal("search", tool_call_acc.tools[1].name)
    end),
}

return helper.runTests("processchunk_replay.lua", tests)