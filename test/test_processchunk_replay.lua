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
        local tool_call_acc = { current = {}, tools = {} }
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
        local tool_call_acc = { current = {}, tools = {} }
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
        local tool_call_acc = { current = {}, tools = {} }
        local trunk = function(delta) end
        local ev = { candidates = { { content = { parts = { { text = "yo" } } }, finishReason = nil } } }
        Querier.processChunk(self, ev, trunk, result_buffer, reasoning_buffer, tool_call_acc)
        assert.equal("yo", result_buffer:get())
        assert.equal("answer", self.stream_phase)
    end),
}

return helper.runTests("processchunk_replay.lua", tests)