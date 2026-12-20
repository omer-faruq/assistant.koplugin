-- test/test_processchunk_guards.lua
-- Source-level guards for Querier:processChunk stream shadow-checks.
local helper = require("test.helper")
local assert = helper.assert

local project_root = debug.getinfo(1).source:match("@(.*/)test/")

local function read_source(name)
    local f = io.open(project_root .. name, "r")
    assert.notNil(f, "cannot open " .. name)
    local src = f:read("*a")
    f:close()
    return src
end

local querier_src = read_source("core/querier.lua")

local function test(name, fn)
    return { name = name, fn = fn }
end

local tests = {
    test("processChunk calls stream decoder for openai", function()
        assert.matches(querier_src, "StreamDecoder%.decode_openai%(event%)")
    end),
    test("processChunk calls stream decoder for gemini", function()
        assert.matches(querier_src, "StreamDecoder%.decode_gemini%(event%)")
    end),
    test("processChunk calls stream decoder for anthropic", function()
        assert.matches(querier_src, "StreamDecoder%.decode_anthropic%(event%)")
    end),
    test("processChunk keeps TOOLCALLS signal", function()
        assert.matches(querier_src, 'return "TOOLCALLS"')
    end),
    test("processChunk keeps tool_call accumulation", function()
        assert.matches(querier_src, "tool_call_acc%.tools")
    end),
    test("processChunk keeps decoder calls", function()
        assert.matches(querier_src, "StreamDecoder%.decode_openai%(event%)")
        assert.matches(querier_src, "StreamDecoder%.decode_anthropic%(event%)")
        assert.matches(querier_src, "StreamDecoder%.decode_gemini%(event%)")
    end),
}

return helper.runTests("processchunk_guards.lua", tests)