-- test_querier_tool_loop_guards.lua
-- Source-level guards for the Querier tool-call loops. These lock the
-- current behavior before the Phase 2 refactor merges the two loops, so
-- any drift in search execution, tool-result staging, or commit/rollback
-- shows up as a test failure.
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
    test("both loops call executeSearch", function()
        -- executeSearch is defined once and invoked from both paths.
        assert.matches(querier_src, "search_ok, search_results = executeSearch%(")
        assert.matches(querier_src, "search_ok, search_results = executeSearch%(res%.tool_calls")
    end),

    test("both loops build tool result messages", function()
        local n = 0
        for _ in querier_src:gmatch("ToolExecutor%.buildToolResultMessages") do
            n = n + 1
        end
        assert.isTrue(n >= 2, "expected buildToolResultMessages in both loops")
    end),

    test("both loops stage wire messages", function()
        local n = 0
        for _ in querier_src:gmatch("query_run:add_wire_messages%(tool_msgs%)") do
            n = n + 1
        end
        assert.isTrue(n >= 2, "expected add_wire_messages in both loops")
    end),

    test("commit and rollback are both present", function()
        assert.matches(querier_src, "query_run:commit%(message_history%)")
        assert.matches(querier_src, "query_run:rollback%(%)")
    end),

    test("stream path keeps 429 retry handling", function()
        assert.matches(querier_src, 'tonumber%(err_struct%.code%) == 429')
        assert.matches(querier_src, "self.handler:getRetryDelay%(")
        assert.matches(querier_src, "self.handler:sleepWithRetryInfo%(")
    end),

    test("non-stream path keeps follow-up toast refresh", function()
        assert.matches(querier_src, 'Composing answer %.%.%.')
        assert.matches(querier_src, "self.handler:setTrapWidget%(follow_msg%)")
    end),

    test("stream path builds raw assistant for tool calls", function()
        assert.matches(querier_src, "ToolExecutor%.buildRawAssistantForToolCall%(tool_calls_array")
    end),
}

return helper.runTests("querier_tool_loop_guards.lua", tests)