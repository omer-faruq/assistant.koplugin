-- test_net_fetch_raw.lua
-- Behavior tests for NetUtils.fetchRaw: raw status/headers/body pass-through,
-- non-200 responses, cancellation, and transport error codes.
local helper = require("test.helper")
local assert = helper.assert
local NetUtils = helper.NetUtils

local function test(name, fn)
    return { name = name, fn = fn }
end

local Trapper = require("ui/trapper")

-- Run fn with fetchRaw's collaborators faked: httpRequest returns canned
-- values and dismissableRunInSubprocess emulates KOReader's Trapper return
-- contract (completed, task return values).
local function withFakeHttp(http_result, fn)
    local saved_http = NetUtils.httpRequest
    local saved_run = Trapper.dismissableRunInSubprocess
    local captured = {}
    NetUtils.httpRequest = function(url, timeout, maxtime, post_body, post_content_type, headers)
        captured.url = url
        captured.headers = headers
        captured.body = post_body
        return unpack(http_result)
    end
    Trapper.dismissableRunInSubprocess = function(_, task, _widget)
        return true, task()
    end
    local ok, err = pcall(fn, captured)
    NetUtils.httpRequest = saved_http
    Trapper.dismissableRunInSubprocess = saved_run
    if not ok then error(err, 0) end
end

local tests = {
    test("fetchRaw returns status, headers, and body for non-200 responses", function()
        withFakeHttp({ true, 404, "not found", { ["Content-Type"] = "text/plain" } }, function(captured)
            local response, err = NetUtils.fetchRaw(
                "https://mcp.example/mcp", { ["X-Test"] = "1" }, '{"jsonrpc":"2.0"}', nil)
            assert.equal(err, nil)
            assert.equal(response.status, 404)
            assert.equal(response.body, "not found")
            assert.equal(response.headers["Content-Type"], "text/plain")
            assert.equal(captured.url, "https://mcp.example/mcp")
            assert.equal(captured.body, '{"jsonrpc":"2.0"}')
        end)
    end),

    test("fetchRaw reports cancellation", function()
        local saved = Trapper.dismissableRunInSubprocess
        local ok, response, err = pcall(function()
            Trapper.dismissableRunInSubprocess = function() return false end
            return NetUtils.fetchRaw("https://mcp.example/mcp", nil, "{}", nil)
        end)
        Trapper.dismissableRunInSubprocess = saved
        if not ok then error(response, 0) end
        assert.equal(response, nil)
        assert.equal(err, NetUtils.HANDLERCODE.CODE_CANCELLED)
    end),

    test("fetchJSON parses a 200 JSON body and closes the supplied widget", function()
        helper.mockFetchJSON({})
        local UIManager = require("ui/uimanager")
        local closed
        local saved_close = UIManager.close
        UIManager.close = function(_, widget) closed = widget end
        local widget = {}
        local ok, failure = pcall(function()
            withFakeHttp({ true, 200, '{"a": 1}', {} }, function()
                local parsed, err = NetUtils.fetchJSON("https://mcp.example/mcp", {}, widget, 5, 5)
                assert.equal(err, nil)
                assert.equal(parsed.a, 1)
            end)
        end)
        UIManager.close = saved_close
        if not ok then error(failure, 0) end
        assert.equal(closed, widget)
    end),

    test("fetchJSON extracts the error message from a non-200 body", function()
        helper.mockFetchJSON({})
        withFakeHttp({ true, 404, '{"error": {"message": "boom"}}', {} }, function()
            local parsed, err = NetUtils.fetchJSON("https://mcp.example/mcp", {}, nil, 5, 5)
            assert.equal(parsed, nil)
            assert.equal(err, "boom")
        end)
    end),

    test("fetchJSON preserves transport error codes from fetchRaw", function()
        helper.mockFetchJSON({})
        withFakeHttp({ false, NetUtils.HANDLERCODE.CODE_TIMEOUT, "timed out" }, function()
            local parsed, err = NetUtils.fetchJSON("https://mcp.example/mcp", {}, nil, 5, 5)
            assert.equal(parsed, nil)
            assert.equal(err, NetUtils.HANDLERCODE.CODE_TIMEOUT)
        end)
    end),

    test("fetchRaw preserves transport error codes", function()
        withFakeHttp({ false, NetUtils.HANDLERCODE.CODE_TIMEOUT, "timed out" }, function()
            local response, err = NetUtils.fetchRaw("https://mcp.example/mcp", nil, "{}", nil)
            assert.equal(response, nil)
            assert.equal(err, NetUtils.HANDLERCODE.CODE_TIMEOUT)
        end)
    end),
}

return helper.runTests("net fetchRaw", tests)
