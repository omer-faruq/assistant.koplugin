-- test_opencode_headers.lua
-- Requests to OpenCode's gateway carry a session id that is stable for one
-- conversation, on the streaming and the non-streaming path; other hosts get
-- no extra headers.
local helper = require("test.helper")
local assert = helper.assert
local json = require("rapidjson")
local BaseHandler = require("api_handlers.base")
local NetUtils = helper.NetUtils

local GO_URL = "https://opencode.ai/inference/go/openai/v1/chat/completions"

local function test(name, fn)
    return { name = name, fn = fn }
end

local function chat(...)
    return json.encode({ model = "m", messages = { ... } })
end

local SYSTEM = { role = "system", content = "You are a helpful assistant." }
local FIRST  = { role = "user", content = "Who is Frodo?" }
local REPLY  = { role = "assistant", content = "A hobbit." }
local SECOND = { role = "user", content = "And Sam?" }

--- Headers makeRequest hands to the HTTP layer.
local function sentHeaders(url, headers, body)
    local sent
    local original = NetUtils.httpRequest
    NetUtils.httpRequest = function(_, _, _, _, _, request_headers)
        sent = request_headers
        return true, 200, "{}", {}
    end
    local ok, err = pcall(function()
        BaseHandler:new{}:makeRequest(url, headers, body)
    end)
    NetUtils.httpRequest = original
    if not ok then error(err, 0) end
    return sent
end

local tests = {

    test("follow-up turns keep the conversation's session id", function()
        local first = sentHeaders(GO_URL, {}, chat(SYSTEM, FIRST))
        local later = sentHeaders(GO_URL, {}, chat(SYSTEM, FIRST, REPLY, SECOND))
        assert.matches(first["x-opencode-session"], "^ses_%x+$")
        assert.equal(first["x-opencode-session"], later["x-opencode-session"])
    end),

    test("another conversation gets another session id", function()
        local one = sentHeaders(GO_URL, {}, chat(SYSTEM, FIRST))
        local two = sentHeaders(GO_URL, {}, chat(SYSTEM, SECOND))
        assert.isTrue(one["x-opencode-session"] ~= two["x-opencode-session"])
    end),

    test("the client names itself and keeps the auth header", function()
        local sent = sentHeaders(GO_URL, { ["Authorization"] = "Bearer k" }, chat(FIRST))
        assert.equal("KOReader-Assistant", sent["User-Agent"])
        assert.equal("Bearer k", sent["Authorization"])
    end),

    test("headers set by the user win, whatever their case", function()
        local sent = sentHeaders(GO_URL, {
            ["user-agent"] = "mine/1.0",
            ["X-OpenCode-Session"] = "ses_mine",
        }, chat(FIRST))
        assert.equal("mine/1.0", sent["user-agent"])
        assert.equal("ses_mine", sent["X-OpenCode-Session"])
        assert.equal(nil, sent["User-Agent"])
        assert.equal(nil, sent["x-opencode-session"])
    end),

    test("other hosts get no extra headers", function()
        for _, url in ipairs({
            "https://api.openai.com/v1/chat/completions",
            "https://opencode.ai.example.com/v1/chat/completions",
            "https://example.com/opencode.ai/v1/chat/completions",
        }) do
            assert.equal(nil, next(sentHeaders(url, {}, chat(FIRST))), url)
        end
    end),

    test("a body that is not JSON still gets a session id", function()
        assert.matches(sentHeaders(GO_URL, {}, "ping")["x-opencode-session"], "^ses_%x+$")
        assert.matches(sentHeaders(GO_URL, nil, nil)["x-opencode-session"], "^ses_%x+$")
    end),

    test("streaming requests carry the same session id", function()
        local http, ltn12, socket = require("socket.http"), require("ltn12"), require("socket")
        local ffi = require("ffi")
        pcall(ffi.cdef, "int dup(int); int close(int);")
        local original_request, original_source, original_skip = http.request, ltn12.source, socket.skip
        local sent
        http.request = function(request)
            sent = request.headers
            return 1, 200, {}, "HTTP/1.1 200 OK"
        end
        ltn12.source = { string = function() end }
        socket.skip = function(n, ...) return select(n + 1, ...) end
        local body = chat(SYSTEM, FIRST)
        local ok, err = pcall(function()
            BaseHandler:new{}:backgroundRequest(GO_URL, {}, body)(1, ffi.C.dup(1))
        end)
        http.request, ltn12.source, socket.skip = original_request, original_source, original_skip
        if not ok then error(err, 0) end
        assert.equal(sentHeaders(GO_URL, {}, body)["x-opencode-session"],
            sent["x-opencode-session"])
    end),
}

return helper.runTests("test_opencode_headers", tests)
