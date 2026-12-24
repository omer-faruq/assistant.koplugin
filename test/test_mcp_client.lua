-- test_mcp_client.lua
-- Behavior tests for core/mcp_client.lua: Streamable HTTP JSON-RPC handshake,
-- SSE/JSON response decoding, session header propagation, pagination, 404
-- re-initialize retry, error handling, and result flattening.
local helper = require("test.helper")
local assert = helper.assert
local json = require("rapidjson")
local McpClient = require("core/mcp_client")

local function test(name, fn)
    return { name = name, fn = fn }
end

local function sse(...)
    local parts = {}
    local count = select("#", ...)
    for i = 1, count do
        parts[#parts + 1] = "event: message\ndata: " .. select(i, ...) .. "\n\n"
    end
    return table.concat(parts)
end

local function queuedTransport(responses, calls)
    return function(url, headers, body, _trap_widget)
        local call = {
            url = url,
            headers = headers,
            body = json.decode(body),
        }
        calls[#calls + 1] = call
        local response = table.remove(responses, 1)
        if not response then
            return nil, "NO_MORE_RESPONSES"
        end
        return response
    end
end

local tests = {
    test("initialize and tools/list send JSON-RPC requests and keep the session id", function()
        local calls = {}
        local responses = {
            {
                status = 200,
                headers = {
                    ["Content-Type"] = "text/event-stream",
                    ["Mcp-Session-Id"] = "sess-1",
                },
                body = sse(json.encode({
                    jsonrpc = "2.0", id = 1,
                    result = {
                        protocolVersion = "2025-03-26",
                        serverInfo = { name = "exa", version = "1.0" },
                    },
                })),
            },
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({
                    jsonrpc = "2.0", id = 2,
                    result = { tools = { { name = "web_search_exa" } } },
                }),
            },
        }
        local client = McpClient:new{
            url = "https://mcp.exa.ai/mcp",
            transport = queuedTransport(responses, calls),
        }

        local tools, err = client:listTools()
        assert.equal(nil, err)
        assert.equal("web_search_exa", tools[1].name)
        assert.equal("exa", client.server_info.name)
        -- Accepting servers never see a notifications/initialized POST.
        assert.equal(2, #calls)

        -- 1: initialize
        assert.equal("initialize", calls[1].body.method)
        assert.equal(calls[1].headers["Accept"], "application/json, text/event-stream")
        assert.matches(calls[1].headers["User-Agent"], "^assistant%.koplugin/")
        assert.equal(nil, calls[1].headers["Mcp-Session-Id"])

        -- 2: tools/list carries the session id
        assert.equal("tools/list", calls[2].body.method)
        assert.equal("sess-1", calls[2].headers["Mcp-Session-Id"])
    end),

    test("SSE decoding skips notifications and mismatched ids and joins data lines", function()
        local body = sse(
            json.encode({ jsonrpc = "2.0", method = "notifications/progress", params = {} }),
            json.encode({ jsonrpc = "2.0", id = 7, result = { ok = "seven" } }),
            json.encode({ jsonrpc = "2.0", id = 8, result = { ok = "eight" } })
        )
        local matched = McpClient.decodeJsonRpc(body, "text/event-stream", 7)
        assert.equal("seven", matched.result.ok)
        assert.equal(nil, McpClient.decodeJsonRpc(body, "text/event-stream", 99))

        local multiline = "event: message\ndata: {\"jsonrpc\":\"2.0\",\ndata: \"id\":5,\"result\":{\"ok\":true}}\n\n"
        local split = McpClient.decodeJsonRpc(multiline, "text/event-stream", 5)
        assert.equal(true, split.result.ok)
    end),

    test("plain JSON response bodies decode without SSE framing", function()
        local body = json.encode({ jsonrpc = "2.0", id = 3, result = { tools = {} } })
        local matched = McpClient.decodeJsonRpc(body, "application/json", 3)
        assert.equal(type(matched.result.tools), "table")
    end),

    test("stateless servers without an Mcp-Session-Id header still work", function()
        local calls = {}
        local responses = {
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({
                    jsonrpc = "2.0", id = 1,
                    result = { protocolVersion = "2025-03-26", serverInfo = { name = "tavily" } },
                }),
            },
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({ jsonrpc = "2.0", id = 2, result = { tools = {} } }),
            },
        }
        local client = McpClient:new{
            url = "https://mcp.tavily.com/mcp/",
            transport = queuedTransport(responses, calls),
        }
        local tools = client:listTools()
        assert.equal(type(tools), "table")
        assert.equal(nil, calls[2].headers["Mcp-Session-Id"])
    end),

    test("tools/list follows nextCursor pages", function()
        local calls = {}
        local responses = {
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({
                    jsonrpc = "2.0", id = 1,
                    result = { protocolVersion = "2025-03-26", serverInfo = {} },
                }),
            },
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({
                    jsonrpc = "2.0", id = 2,
                    result = { tools = { { name = "a" } }, nextCursor = "page-2" },
                }),
            },
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({
                    jsonrpc = "2.0", id = 3,
                    result = { tools = { { name = "b" } } },
                }),
            },
        }
        local client = McpClient:new{
            url = "https://mcp.example/mcp",
            transport = queuedTransport(responses, calls),
        }
        local tools = client:listTools()
        assert.equal(2, #tools)
        assert.equal("a", tools[1].name)
        assert.equal("b", tools[2].name)
        assert.equal("page-2", calls[3].body.params.cursor)
    end),

    test("a 404 on tools/call re-initializes once and retries", function()
        local calls = {}
        local responses = {
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json", ["Mcp-Session-Id"] = "old" },
                body = json.encode({
                    jsonrpc = "2.0", id = 1,
                    result = { protocolVersion = "2025-03-26", serverInfo = {} },
                }),
            },
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({ jsonrpc = "2.0", id = 2, result = { tools = {} } }),
            },
            { status = 404, headers = {}, body = "" },
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json", ["Mcp-Session-Id"] = "new" },
                body = json.encode({
                    jsonrpc = "2.0", id = 4,
                    result = { protocolVersion = "2025-03-26", serverInfo = {} },
                }),
            },
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({
                    jsonrpc = "2.0", id = 5,
                    result = { content = { { type = "text", text = "hello" } } },
                }),
            },
        }
        local client = McpClient:new{
            url = "https://mcp.example/mcp",
            transport = queuedTransport(responses, calls),
        }
        client:listTools()
        local result, err = client:callTool("tavily_search", { query = "x" })
        assert.equal(nil, err)
        assert.equal("tavily_search", calls[3].body.params.name)
        -- Retry after re-initialize used the new session id.
        assert.equal("new", calls[5].headers["Mcp-Session-Id"])
        local text = McpClient.resultText(result)
        assert.equal("hello", text)
    end),

    test("JSON-RPC error responses return the error message", function()
        local calls = {}
        local responses = {
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({
                    jsonrpc = "2.0", id = 1,
                    error = { code = -32601, message = "Method not found" },
                }),
            },
        }
        local client = McpClient:new{
            url = "https://mcp.example/mcp",
            transport = queuedTransport(responses, calls),
        }
        local ok, err = client:initialize()
        assert.equal(ok, nil)
        assert.equal("Method not found", err)
    end),

    test("oversized JSON-RPC error messages are capped", function()
        local calls = {}
        local responses = {
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({
                    jsonrpc = "2.0", id = 1,
                    error = { code = -32602, message = string.rep("topic_x ", 500) },
                }),
            },
        }
        local client = McpClient:new{
            url = "https://mcp.example/mcp",
            transport = queuedTransport(responses, calls),
        }
        local ok, err = client:initialize()
        assert.equal(ok, nil)
        assert.isTrue(#err <= 1000)
        assert.matches(err, "^topic_x")
    end),

    test("responses without a matching JSON-RPC id are reported", function()
        local calls = {}
        local responses = {
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({ jsonrpc = "2.0", id = 99, result = {} }),
            },
        }
        local client = McpClient:new{
            url = "https://mcp.example/mcp",
            transport = queuedTransport(responses, calls),
        }
        local ok, err = client:initialize()
        assert.equal(ok, nil)
        assert.notNil(err)
    end),

    test("transport failures propagate as errors", function()
        local client = McpClient:new{
            url = "https://mcp.example/mcp",
            transport = function() return nil, "NETWORK_ERROR" end,
        }
        local ok, err = client:initialize()
        assert.equal(ok, nil)
        assert.equal("NETWORK_ERROR", err)
    end),

    test("resultText flattens text blocks, structured content, errors, and truncates", function()
        local text, is_error = McpClient.resultText({
            content = {
                { type = "text", text = "first" },
                { type = "image", data = "..." },
                { type = "text", text = "second" },
            },
        })
        assert.equal("first\nsecond", text)
        assert.isFalse(is_error)

        text, is_error = McpClient.resultText({
            content = {},
            structuredContent = { answer = 42 },
        })
        assert.equal('{"answer":42}', text)
        assert.isFalse(is_error)

        text, is_error = McpClient.resultText({
            content = { { type = "text", text = "page not found" } },
            isError = true,
        })
        assert.isTrue(is_error)
        assert.matches(text, "page not found")

        text = McpClient.resultText({
            content = { { type = "text", text = string.rep("x", 200) } },
        }, 100)
        assert.equal(100, #text)
    end),

    test("plain JSON bodies labelled as SSE still decode", function()
        local body = json.encode({ jsonrpc = "2.0", id = 1, result = { ok = true } })
        local matched = McpClient.decodeJsonRpc(body, "text/event-stream", 1)
        assert.notNil(matched)
        assert.equal(matched.result.ok, true)
    end),

    test("batched listTools runs handshake and listing through sequential httpRequest calls", function()
        local NetUtils = helper.NetUtils
        local original = NetUtils.httpRequest
        local methods = {}
        NetUtils.httpRequest = function(_url, _timeout, _maxtime, body)
            local req = json.decode(body)
            methods[#methods + 1] = req.method
            if req.method == "initialize" then
                return true, 200, json.encode({
                    jsonrpc = "2.0", id = req.id,
                    result = { protocolVersion = "2025-03-26", serverInfo = { name = "batchy" } },
                }), { ["Mcp-Session-Id"] = "sess-b" }
            elseif req.method == "notifications/initialized" then
                return true, 202, "", {}
            elseif req.method == "tools/list" then
                return true, 200, json.encode({
                    jsonrpc = "2.0", id = req.id,
                    result = { tools = { { name = "web_search_exa" } } },
                }), {}
            end
            return false, "NETWORK_ERROR", "unexpected method", {}
        end

        local ok, failure = pcall(function()
            local client = McpClient:new{ url = "https://mcp.example/mcp" }
            assert.isTrue(client._useBatch)
            local tools, err = client:listTools(nil)
            assert.equal(nil, err)
            assert.equal("web_search_exa", tools[1].name)
            assert.equal("sess-b", client.session_id)
            assert.isTrue(client._initialized)
            assert.equal(table.concat(methods, ","), "initialize,tools/list")
        end)
        NetUtils.httpRequest = original
        if not ok then error(failure, 0) end
    end),

    test("batched callTool initializes and calls in one sequence when uninitialized", function()
        local NetUtils = helper.NetUtils
        local original = NetUtils.httpRequest
        local methods = {}
        NetUtils.httpRequest = function(_url, _timeout, _maxtime, body)
            local req = json.decode(body)
            methods[#methods + 1] = req.method
            if req.method == "initialize" then
                return true, 200, json.encode({
                    jsonrpc = "2.0", id = req.id,
                    result = { protocolVersion = "2025-03-26", serverInfo = { name = "batchy" } },
                }), { ["Mcp-Session-Id"] = "sess-c" }
            elseif req.method == "notifications/initialized" then
                return true, 202, "", {}
            elseif req.method == "tools/call" then
                assert.equal("tavily_search", req.params.name)
                return true, 200, json.encode({
                    jsonrpc = "2.0", id = req.id,
                    result = { content = { { type = "text", text = "hello" } } },
                }), {}
            end
            return false, "NETWORK_ERROR", "unexpected method", {}
        end

        local ok, failure = pcall(function()
            local client = McpClient:new{ url = "https://mcp.example/mcp" }
            local result, err = client:callTool("tavily_search", { query = "x" })
            assert.equal(nil, err)
            assert.equal("hello", McpClient.resultText(result))
            assert.equal("sess-c", client.session_id)
            assert.isTrue(client._initialized)
            assert.equal(table.concat(methods, ","), "initialize,tools/call")
        end)
        NetUtils.httpRequest = original
        if not ok then error(failure, 0)
        end
    end),

    test("a server rejecting tools/list before initialized gets it via fallback, once", function()
        local calls = {}
        local function rpcResult(id, result)
            return {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({ jsonrpc = "2.0", id = id, result = result }),
            }
        end
        local responses = {
            rpcResult(1, { protocolVersion = "2025-03-26", serverInfo = {} }),
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({
                    jsonrpc = "2.0", id = 2,
                    error = { code = -32002, message = "server not initialized" },
                }),
            },
            { status = 202, headers = {}, body = "" },
            rpcResult(3, { tools = { { name = "web_search_exa" } } }),
            rpcResult(4, { tools = { { name = "web_search_exa" } } }),
        }
        local client = McpClient:new{
            url = "https://mcp.example/mcp",
            transport = queuedTransport(responses, calls),
        }
        local tools, err = client:listTools()
        assert.equal(nil, err)
        assert.equal("web_search_exa", tools[1].name)
        assert.equal("notifications/initialized", calls[3].body.method)
        assert.isTrue(client._notified)

        -- A second listing goes straight through: no second notification.
        local tools2 = client:listTools()
        assert.equal("web_search_exa", tools2[1].name)
        local notifications = 0
        for i = 1, #calls do
            if calls[i].body.method == "notifications/initialized" then
                notifications = notifications + 1
            end
        end
        assert.equal(1, notifications)
    end),

    test("a server rejecting tools/call before initialized gets it via fallback", function()
        local calls = {}
        local function rpc(body)
            return {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode(body),
            }
        end
        local responses = {
            rpc({ jsonrpc = "2.0", id = 1, result = { protocolVersion = "2025-03-26", serverInfo = {} } }),
            rpc({
                jsonrpc = "2.0", id = 2,
                error = { code = -32002, message = "server not initialized" },
            }),
            { status = 202, headers = {}, body = "" },
            rpc({
                jsonrpc = "2.0", id = 3,
                result = { content = { { type = "text", text = "hello" } } },
            }),
        }
        local client = McpClient:new{
            url = "https://mcp.example/mcp",
            transport = queuedTransport(responses, calls),
        }
        local result, err = client:callTool("tavily_search", { query = "x" })
        assert.equal(nil, err)
        assert.equal("hello", McpClient.resultText(result))
        assert.equal("notifications/initialized", calls[3].body.method)
        assert.isTrue(client._notified)
    end),

    test("responses carrying explicit error:null succeed", function()
        local calls = {}
        local responses = {
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-03-26","serverInfo":{"name":"x"}},"error":null}',
            },
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"web_search_exa"}]},"error":null}',
            },
        }
        local client = McpClient:new{
            url = "https://mcp.example/mcp",
            transport = queuedTransport(responses, calls),
        }
        local tools, err = client:listTools()
        assert.equal(nil, err)
        assert.equal("web_search_exa", tools[1].name)
    end),

    test("a false initialize result reports an error instead of a blank one", function()
        local calls = {}
        local responses = {
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({ jsonrpc = "2.0", id = 1, result = false }),
            },
        }
        local client = McpClient:new{
            url = "https://mcp.example/mcp",
            transport = queuedTransport(responses, calls),
        }
        local ok, err = client:initialize()
        assert.equal(ok, nil)
        assert.notNil(err)
        assert.isTrue(#err > 0)
    end),

    test("failed initialize clears session so the retry starts clean", function()
        local calls = {}
        local responses = {
            {
                status = 500,
                headers = { ["Content-Type"] = "application/json", ["Mcp-Session-Id"] = "sess-1" },
                body = '{"message":"boom"}',
            },
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json", ["Mcp-Session-Id"] = "sess-2" },
                body = json.encode({
                    jsonrpc = "2.0", id = 2,
                    result = { protocolVersion = "2025-03-26", serverInfo = { name = "x2" } },
                }),
            },
        }
        local client = McpClient:new{
            url = "https://mcp.example/mcp",
            transport = queuedTransport(responses, calls),
        }
        local ok, err = client:initialize()
        assert.equal(ok, nil)
        assert.equal("boom", err)
        assert.equal(nil, client.session_id)
        assert.equal(nil, client.protocol_version)

        assert.isTrue(client:initialize())
        -- The retry's initialize request carried no stale session headers.
        assert.equal(nil, calls[2].headers["Mcp-Session-Id"])
        assert.equal(nil, calls[2].headers["MCP-Protocol-Version"])
        assert.equal("sess-2", client.session_id)
    end),

    test("a 404 on tools/list re-initializes once and retries", function()
        local calls = {}
        local responses = {
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json", ["Mcp-Session-Id"] = "old" },
                body = json.encode({
                    jsonrpc = "2.0", id = 1,
                    result = { protocolVersion = "2025-03-26", serverInfo = {} },
                }),
            },
            { status = 404, headers = {}, body = "" },
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json", ["Mcp-Session-Id"] = "new" },
                body = json.encode({
                    jsonrpc = "2.0", id = 3,
                    result = { protocolVersion = "2025-03-26", serverInfo = {} },
                }),
            },
            {
                status = 200,
                headers = { ["Content-Type"] = "application/json" },
                body = json.encode({
                    jsonrpc = "2.0", id = 4,
                    result = { tools = { { name = "web_search_exa" } } },
                }),
            },
        }
        local client = McpClient:new{
            url = "https://mcp.example/mcp",
            transport = queuedTransport(responses, calls),
        }
        local tools, err = client:listTools()
        assert.equal(nil, err)
        assert.equal("web_search_exa", tools[1].name)
        assert.equal("new", calls[4].headers["Mcp-Session-Id"])
    end),
}

return helper.runTests("core/mcp_client", tests)
