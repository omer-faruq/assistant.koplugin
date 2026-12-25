local helper = require("test.helper")
local assert = helper.assert
local ASUtils = helper.ASUtils
local Conversation = require("core/conversation")
local Querier = require("core/querier")
local ToolExecutor = require("core/tool_executor")

local function test(name, fn)
    return { name = name, fn = fn }
end

local function toolCall(id, name, args)
    return { id = id, name = name, args = args }
end

local function newHandler(responses, queries)
    return {
        name = "openai",
        model = "test-model",
        CODE_CANCELLED = "cancelled",
        SyncOptions = function() end,
        setTrapWidget = function() end,
        resetTrapWidget = function() return nil end,
        query = function(_, history)
            queries[#queries + 1] = history
            return table.remove(responses, 1)
        end,
    }
end

local function newQuerier(handler, ui)
    return setmetatable({
        settings = {
            readSetting = function(_, key, default)
                if key == "use_stream_mode" then return false end
                if key == "use_websearch" then return "none" end
                return default
            end,
        },
        assistant = {
            config = {
                getProvider = function(_, key)
                    if key == "mcp:1" then
                        return { url = "https://mcp.example/mcp", display_name = "Test MCP" }
                    end
                    return nil
                end,
            },
            ui = ui,
        },
        handler = handler,
        handler_name = "openai",
        provider_name = "test-provider",
        provider_setting = { model = "test-model", display_name = "Test" },
    }, { __index = Querier })
end

-- Installs a fake MCP session/tool for "mcp:1": loadMcpTools exposes one
-- tool named "mcp_search", and execute_mcp replaces ToolExecutor.executeMcpTool.
local function patchMcp(execute_mcp)
    local original_load = ToolExecutor.loadMcpTools
    local original_execute = ToolExecutor.executeMcpTool
    ToolExecutor.loadMcpTools = function(session)
        if not session.tools then
            local tool = {
                exposed_name = "mcp_search",
                original_name = "tavily_search",
                title = "Tavily Search",
                input_schema = { type = "object", properties = { query = { type = "string" } } },
            }
            session.tools = { tool }
            session.tool_map = { mcp_search = tool }
        end
        return session.tools
    end
    ToolExecutor.executeMcpTool = execute_mcp
    return function()
        ToolExecutor.loadMcpTools = original_load
        ToolExecutor.executeMcpTool = original_execute
    end
end

local tests = {
    test("local book tools stay unlimited after the web-search quota is spent", function()
        local search_calls = 0
        local restore_mcp = patchMcp(function(_, name, args)
            search_calls = search_calls + 1
            return true, "web result " .. tostring(args.query) .. " #" .. tostring(search_calls)
        end)

        local ok, failure = pcall(function()
            local queries = {}
            local responses = {
                {
                    __is_tool_call = true,
                    raw_assistant = { role = "assistant", content = "" },
                    tool_calls = {
                        toolCall("w1", "mcp_search", { query = "one" }),
                        toolCall("w2", "mcp_search", { query = "two" }),
                        toolCall("w3", "mcp_search", { query = "three" }),
                        toolCall("w4", "mcp_search", { query = "four" }),
                    },
                },
                {
                    __is_tool_call = true,
                    raw_assistant = { role = "assistant", content = "" },
                    tool_calls = {
                        toolCall("l1", "get_reading_position", {}),
                        toolCall("l2", "get_reading_position", {}),
                        toolCall("l3", "get_reading_position", {}),
                        toolCall("l4", "get_reading_position", {}),
                    },
                },
                "Answer",
            }
            local ui = {
                paging = true,
                view = { state = { page = 2 } },
                document = {
                    info = { has_pages = true },
                    getPageCount = function() return 5 end,
                },
            }
            local querier = newQuerier(newHandler(responses, queries), ui)

            local answer, err = querier:query(
                { { role = "user", content = "Question" } },
                nil,
                { use_websearch = "mcp:1", use_stream_mode = false, use_book_tools = true })

            assert.equal(nil, err)
            assert.equal("Answer", answer)
            assert.equal(3, search_calls)

            local final_history = queries[3]
            local local_results = 0
            for _, message in ipairs(final_history) do
                if message.role == "tool"
                    and type(message.content) == "string"
                    and message.content:find("page 2 of 5", 1, true) then
                    local_results = local_results + 1
                end
            end
            assert.equal(4, local_results)
        end)

        restore_mcp()
        if not ok then
            error(failure, 0)
        end
    end),

    test("metadata seed injects per-request context without enabling book tools", function()
        local queries, options_seen = {}, {}
        local handler = newHandler({ "Answer" }, queries)
        local base_query = handler.query
        handler.query = function(self, history, opts)
            options_seen[#options_seen + 1] = opts
            return base_query(self, history, opts)
        end
        local ui = {
            paging = true,
            view = { state = { page = 2 } },
            doc_props = {
                title = "Seeded Title",
                authors = "Seeded Author",
                description = "Seeded description.",
            },
            toc = {
                toc = { { title = "Chapter One", depth = 1, page = 1 } },
                fillToc = function() end,
            },
            document = {
                info = { has_pages = true },
                getPageCount = function() return 5 end,
            },
        }
        local querier = newQuerier(handler, ui)
        local history = { { role = "user", content = "Question" } }

        local answer, err = querier:query(history, nil, {
            use_stream_mode = false,
            use_book_tools = false,
            include_book_metadata_context = true,
            book_toc_up_to_current_position = true,
        })

        assert.equal(nil, err)
        assert.equal("Answer", answer)
        assert.isFalse(options_seen[1].use_book_tools,
            "seeding metadata must not turn book tools on")
        assert.equal(1, #history, "the seeded context must not enter canonical history")
        local seeded = false
        for _, message in ipairs(queries[1]) do
            if ASUtils.get_attr(message, "is_context")
                and type(message.content) == "string"
                and message.content:find("Seeded Title", 1, true) then
                seeded = true
            end
        end
        assert.isTrue(seeded, "handler history should carry the seeded metadata context")
    end),

    test("tool call count covers every tool and resets each turn", function()
        local restore_mcp = patchMcp(function()
            return true, "web result"
        end)

        local ok, failure = pcall(function()
            local queries = {}
            local responses = {
                {
                    __is_tool_call = true,
                    raw_assistant = { role = "assistant", content = "" },
                    tool_calls = {
                        toolCall("w1", "mcp_search", { query = "one" }),
                        toolCall("l1", "get_reading_position", {}),
                    },
                },
                {
                    __is_tool_call = true,
                    raw_assistant = { role = "assistant", content = "" },
                    tool_calls = {
                        toolCall("l2", "get_reading_position", {}),
                        toolCall("l3", "get_reading_position", {}),
                        toolCall("l4", "get_reading_position", {}),
                    },
                },
                "Answer",
                "Answer 2",
            }
            local ui = {
                paging = true,
                view = { state = { page = 2 } },
                document = {
                    info = { has_pages = true },
                    getPageCount = function() return 5 end,
                },
            }
            local querier = newQuerier(newHandler(responses, queries), ui)
            local history = { { role = "user", content = "Question" } }

            local answer, err = Conversation.query_and_append(querier, {
                message_history = history,
                options = {
                    use_websearch = "mcp:1",
                    use_stream_mode = false,
                    use_book_tools = true,
                },
                show_suggestions = false,
            })

            assert.equal(nil, err)
            assert.equal("Answer", answer)
            assert.equal(5, ASUtils.get_attr(history[#history], "tool_call_count"))

            local answer2, err2, count2 = querier:query(
                { { role = "user", content = "Second question" } },
                nil,
                { use_websearch = "mcp:1", use_stream_mode = false, use_book_tools = true })

            assert.equal(nil, err2)
            assert.equal("Answer 2", answer2)
            assert.equal(0, count2)
        end)

        restore_mcp()
        if not ok then
            error(failure, 0)
        end
    end),

    test("streaming tool count updates live and carries across tool rounds", function()
        local restore_mcp = patchMcp(function()
            return true, "web result"
        end)

        local ok, failure = pcall(function()
            local initial_counts = {}
            local updates = {}
            local responses = {
                {
                    toolCall("w1", "mcp_search", { query = "one" }),
                    toolCall("l1", "get_reading_position", {}),
                },
                {
                    toolCall("l2", "get_reading_position", {}),
                },
                "Answer",
            }
            local handler = {
                name = "openai",
                model = "test-model",
                CODE_CANCELLED = "cancelled",
                SyncOptions = function() end,
                getMaxRetries = function() return 0 end,
                query = function() return function() end end,
            }
            local ui = {
                paging = true,
                view = { state = { page = 2 } },
                document = {
                    info = { has_pages = true },
                    getPageCount = function() return 5 end,
                },
            }
            local querier = newQuerier(handler, ui)
            -- The query now creates the stream dialog up front to show the
            -- MCP connection in its status row; stub that creation here.
            local early_dialog = {
                auto_scroll = true,
                setStatus = function() end,
                appendLine = function() end,
            }
            querier._createStreamDialog = function(self)
                self.tool_status_dialog = early_dialog
                return early_dialog
            end
            querier.showStremDialog = function(self)
                local response = table.remove(responses, 1)
                initial_counts[#initial_counts + 1] = self.tool_call_count
                if type(response) == "string" then
                    return true, response, nil
                end
                local dialog = {
                    appendLine = function() end,
                    setToolCallCount = function(d, count)
                        d.count = count
                        updates[#updates + 1] = count
                    end,
                }
                self.tool_status_dialog = dialog
                return true, {}, response
            end

            local answer, err, count = querier:query(
                { { role = "user", content = "Question" } },
                nil,
                { use_websearch = "mcp:1", use_stream_mode = true, use_book_tools = true })

            assert.equal(nil, err)
            assert.equal("Answer", answer)
            assert.equal(3, count)
            assert.equal(table.concat(initial_counts, ","), "0,2,3")
            assert.equal(table.concat(updates, ","), "1,2,3")
        end)

        restore_mcp()
        if not ok then
            error(failure, 0)
        end
    end),

    test("an MCP transport failure degrades to a tool result instead of aborting the query", function()
        local search_calls = 0
        local restore_mcp = patchMcp(function()
            search_calls = search_calls + 1
            if search_calls == 1 then
                return false, "NETWORK_ERROR"
            end
            return true, "web result"
        end)

        local ok, failure = pcall(function()
            local queries = {}
            local responses = {
                {
                    __is_tool_call = true,
                    raw_assistant = { role = "assistant", content = "" },
                    tool_calls = {
                        toolCall("w1", "mcp_search", { query = "one" }),
                        toolCall("w2", "mcp_search", { query = "two" }),
                    },
                },
                "Answer",
            }
            local querier = newQuerier(newHandler(responses, queries), nil)

            local answer, err = querier:query(
                { { role = "user", content = "Question" } },
                nil,
                { use_websearch = "mcp:1", use_stream_mode = false, use_book_tools = false })

            assert.equal(nil, err)
            assert.equal("Answer", answer)
            assert.equal(2, search_calls)
            local saw_failure, saw_result = false, false
            for _, message in ipairs(queries[2]) do
                if message.role == "tool" and type(message.content) == "string" then
                    if message.content:find("NETWORK_ERROR", 1, true) then
                        saw_failure = true
                    end
                    if message.content == "web result" then
                        saw_result = true
                    end
                end
            end
            assert.isTrue(saw_failure, "the failed call must be reported back to the model")
            assert.isTrue(saw_result, "the successful call in the same batch must survive")
        end)

        restore_mcp()
        if not ok then
            error(failure, 0)
        end
    end),

    test("malformed and unknown tool calls count toward the web-search quota", function()
        local search_calls = 0
        local restore_mcp = patchMcp(function()
            search_calls = search_calls + 1
            return true, "web result"
        end)

        local ok, failure = pcall(function()
            local function bad_round(prefix)
                return {
                    __is_tool_call = true,
                    raw_assistant = { role = "assistant", content = "" },
                    tool_calls = {
                        { id = prefix .. "a", name = "mcp_search", arguments = "{not json" },
                        toolCall(prefix .. "b", "hallucinated_tool", { query = "x" }),
                        { id = prefix .. "c", name = "mcp_search", arguments = "{also bad" },
                        toolCall(prefix .. "d", "hallucinated_tool", { query = "y" }),
                    },
                }
            end
            local queries = {}
            local responses = { bad_round("r1"), bad_round("r2"), bad_round("r3"), "Answer" }
            local querier = newQuerier(newHandler(responses, queries), nil)

            local answer, err = querier:query(
                { { role = "user", content = "Question" } },
                nil,
                { use_websearch = "mcp:1", use_stream_mode = false, use_book_tools = false })

            assert.equal(nil, answer)
            assert.isTrue(tostring(err):find("Too many tool-call rounds", 1, true) ~= nil,
                "repeated bad calls must hit the hard stop, got: " .. tostring(err))
            assert.equal(0, search_calls, "malformed calls must never reach the MCP tool")
        end)

        restore_mcp()
        if not ok then
            error(failure, 0)
        end
    end),

    test("malformed tool calls answer as error results and the model can recover", function()
        local search_calls = 0
        local restore_mcp = patchMcp(function()
            search_calls = search_calls + 1
            return true, "web result"
        end)

        local ok, failure = pcall(function()
            local responses = {
                {
                    __is_tool_call = true,
                    raw_assistant = { role = "assistant", content = "" },
                    tool_calls = {
                        { arguments = "{}" },
                        { name = "mcp_search", args = { query = "x" } },
                    },
                },
                "Answer",
            }
            local queries = {}
            local querier = newQuerier(newHandler(responses, queries), nil)

            local answer, err = querier:query(
                { { role = "user", content = "Question" } },
                nil,
                { use_websearch = "mcp:1", use_stream_mode = false, use_book_tools = false })

            assert.equal(nil, err)
            assert.equal("Answer", answer)
            assert.equal(1, search_calls, "only the well-formed call reaches the MCP tool")
            local corrected = false
            for _, message in ipairs(queries[2]) do
                if message.role == "tool" and type(message.content) == "string"
                    and message.content:find("Tool arguments are invalid", 1, true) then
                    corrected = true
                end
            end
            assert.isTrue(corrected, "the model receives the argument error as a tool result")
        end)

        restore_mcp()
        if not ok then
            error(failure, 0)
        end
    end),

    test("repeated invalid tool calls abort after a bounded number of rounds", function()
        local responses = {}
        for i = 1, 10 do
            responses[i] = {
                __is_tool_call = true,
                raw_assistant = { role = "assistant", content = "" },
                tool_calls = { { id = "bad" .. i, arguments = "{}" } },
            }
        end
        responses[11] = "Answer"
        local queries = {}
        local querier = newQuerier(newHandler(responses, queries), nil)

        local answer, err = querier:query(
            { { role = "user", content = "Question" } },
            nil,
            { use_websearch = "none", use_stream_mode = false, use_book_tools = false })

        assert.equal(nil, answer)
        assert.isTrue(tostring(err):find("Too many tool-call rounds", 1, true) ~= nil,
            "repeated invalid calls must hit the hard stop, got: " .. tostring(err))
        assert.equal(7, #queries, "seven invalid rounds are attempted before aborting")
    end),

    test("book text budget degrades to an answer instead of reading on", function()
        local responses = {}
        for i = 1, 4 do
            responses[i] = {
                __is_tool_call = true,
                raw_assistant = { role = "assistant", content = "" },
                tool_calls = { toolCall("r" .. i, "read_page", { page = 2 }) },
            }
        end
        responses[5] = "Answer"
        local queries = {}
        local ui = {
            paging = true,
            view = { state = { page = 2 } },
            document = {
                info = { has_pages = true },
                getPageCount = function() return 5 end,
            },
        }
        local querier = newQuerier(newHandler(responses, queries), ui)

        local answer, err = querier:query(
            { { role = "user", content = "Question" } },
            nil,
            { use_websearch = "none", use_stream_mode = false, use_book_tools = true,
              max_book_text_calls = 3 })

        assert.equal(nil, err)
        assert.equal("Answer", answer)
        local tool_results, budget_hits = 0, 0
        for _, message in ipairs(queries[5]) do
            if message.role == "tool" then
                tool_results = tool_results + 1
                if type(message.content) == "string"
                    and message.content:find("Book text budget exhausted", 1, true) then
                    budget_hits = budget_hits + 1
                end
            end
        end
        assert.equal(4, tool_results)
        assert.equal(1, budget_hits, "only the over-budget call is turned away")
    end),

    test("an empty MCP tool selection surfaces user feedback", function()
        local UIManager = require("ui/uimanager")
        local saved_show, saved_close = UIManager.show, UIManager.close
        local shown = {}
        UIManager.show = function(_, widget) shown[#shown + 1] = widget end
        UIManager.close = function() end
        local original_load = ToolExecutor.loadMcpTools
        ToolExecutor.loadMcpTools = function(session)
            session.tools = {}
            session.tool_map = {}
            return {}
        end

        local ok, failure = pcall(function()
            local queries = {}
            local responses = { "Answer" }
            local querier = newQuerier(newHandler(responses, queries), nil)
            local answer, err = querier:query(
                { { role = "user", content = "Question" } },
                nil,
                { use_websearch = "mcp:1", use_stream_mode = false, use_book_tools = false })
            assert.equal(nil, err)
            assert.equal("Answer", answer)
            assert.isTrue(#shown > 0, "an empty MCP selection must be surfaced to the user")
        end)

        ToolExecutor.loadMcpTools = original_load
        UIManager.show, UIManager.close = saved_show, saved_close
        if not ok then
            error(failure, 0)
        end
    end),

    test("non-stream tool activity uses fresh log widgets", function()
        local UIManager = require("ui/uimanager")
        local saved_show, saved_close = UIManager.show, UIManager.close
        local shown = {}
        local search_trap_widget, shown_at_search
        local restore_mcp = patchMcp(function(_, _, _, opts)
            search_trap_widget = opts and opts.trap_widget
            shown_at_search = shown[#shown]
            return true, "web result"
        end)
        UIManager.show = function(_, widget) shown[#shown + 1] = widget end
        UIManager.close = function() end

        local ok, failure = pcall(function()
            local queries = {}
            local responses = {
                {
                    __is_tool_call = true,
                    raw_assistant = { role = "assistant", content = "" },
                    tool_calls = {
                        toolCall("w1", "mcp_search", { query = "one" }),
                        toolCall("l1", "get_reading_position", {}),
                    },
                },
                {
                    __is_tool_call = true,
                    raw_assistant = { role = "assistant", content = "" },
                    tool_calls = {
                        toolCall("l2", "get_reading_position", {}),
                    },
                },
                "Answer",
            }
            local ui = {
                paging = true,
                view = { state = { page = 2 } },
                document = {
                    info = { has_pages = true },
                    getPageCount = function() return 5 end,
                },
            }
            local querier = newQuerier(newHandler(responses, queries), ui)

            local answer, err = querier:query(
                { { role = "user", content = "Question" } },
                nil,
                { use_websearch = "mcp:1", use_stream_mode = false, use_book_tools = true })

            assert.equal(nil, err)
            assert.equal("Answer", answer)
            -- The search ran behind the log box shown for its own call.
            assert.equal(search_trap_widget, shown_at_search)
            assert.isTrue(search_trap_widget ~= nil
                and tostring(search_trap_widget.text):find("one", 1, true) ~= nil)
            -- Last box shown is a fresh widget carrying every tool line.
            assert.isTrue(shown[#shown] ~= search_trap_widget,
                "later tool activity must use a fresh log box")
            -- Every log show used a new widget (no box is re-shown twice).
            local seen = {}
            for _, widget in ipairs(shown) do
                assert.isTrue(seen[widget] == nil)
                seen[widget] = true
            end
        end)

        UIManager.show, UIManager.close = saved_show, saved_close
        restore_mcp()
        if not ok then
            error(failure, 0)
        end
    end),
    test("stream mode uses the dialog for MCP loading status", function()
        local UIManager = require("ui/uimanager")
        local statuses = {}
        local early_dialog = {
            auto_scroll = true,
            setStatus = function(_, label) statuses[#statuses + 1] = label end,
            appendLine = function() end,
            setPhase = function() end,
            setWaitingFrame = function() end,
        }
        local original_load = ToolExecutor.loadMcpTools
        local original_execute = ToolExecutor.executeMcpTool
        local captured_opts
        ToolExecutor.loadMcpTools = function(session, opts)
            captured_opts = opts
            local tool = {
                exposed_name = "mcp_search",
                original_name = "tavily_search",
                title = "Tavily Search",
                input_schema = { type = "object", properties = { query = { type = "string" } } },
            }
            session.tools = { tool }
            session.tool_map = { mcp_search = tool }
            return session.tools
        end
        ToolExecutor.executeMcpTool = function() return true, "web result" end

        local ok, failure = pcall(function()
            local responses = {
                { toolCall("w1", "mcp_search", { query = "one" }) },
                "Answer",
            }
            local handler = {
                name = "openai",
                model = "test-model",
                CODE_CANCELLED = "cancelled",
                SyncOptions = function() end,
                getMaxRetries = function() return 0 end,
                query = function() return function() end end,
            }
            local querier = newQuerier(handler, nil)
            querier._createStreamDialog = function(self)
                self.tool_status_dialog = early_dialog
                return early_dialog
            end
            querier.showStremDialog = function(self)
                local response = table.remove(responses, 1)
                if type(response) == "string" then
                    return true, response, nil
                end
                local dialog = {
                    appendLine = function() end,
                    setToolCallCount = function() end,
                }
                self.tool_status_dialog = dialog
                return true, {}, response
            end

            local answer, err = querier:query(
                { { role = "user", content = "Question" } },
                nil,
                { use_websearch = "mcp:1", use_stream_mode = true, use_book_tools = false })

            assert.equal(nil, err)
            assert.equal("Answer", answer)
            assert.isTrue(#statuses > 0,
                "the stream dialog must receive MCP connection status")
            assert.equal(early_dialog, captured_opts.trap_widget,
                "the connection must ride the stream dialog, not a popup")
            assert.isFalse(captured_opts.show_progress)
        end)

        ToolExecutor.loadMcpTools = original_load
        ToolExecutor.executeMcpTool = original_execute
        if not ok then
            error(failure, 0)
        end
    end),

    test("stream status row shows only the tool name while the log line shows its argument", function()
        local log_lines = {}
        local dialog = {
            auto_scroll = true,
            setStatus = function(self, label) self.status_label = label end,
            appendLine = function(_, line) log_lines[#log_lines + 1] = line end,
            setToolCallCount = function() end,
        }
        local original_load = ToolExecutor.loadMcpTools
        local original_execute = ToolExecutor.executeMcpTool
        local status_during_search
        ToolExecutor.loadMcpTools = function(session)
            local tool = {
                exposed_name = "mcp_search",
                original_name = "tavily_search",
                title = "Tavily Search",
                input_schema = { type = "object", properties = { query = { type = "string" } } },
            }
            session.tools = { tool }
            session.tool_map = { mcp_search = tool }
            return session.tools
        end
        ToolExecutor.executeMcpTool = function()
            status_during_search = dialog.status_label
            return true, "web result"
        end

        local ok, failure = pcall(function()
            local round = 0
            local handler = {
                name = "openai",
                model = "test-model",
                CODE_CANCELLED = "cancelled",
                SyncOptions = function() end,
                getMaxRetries = function() return 0 end,
                query = function() return function() end end,
            }
            local querier = newQuerier(handler, nil)
            querier._createStreamDialog = function(self)
                self.tool_status_dialog = dialog
                return dialog
            end
            querier.showStremDialog = function(self)
                round = round + 1
                self.tool_status_dialog = dialog
                if round == 1 then
                    return true, {}, { toolCall("w1", "mcp_search", { query = "one" }) }
                end
                return true, "Answer", nil
            end

            local answer, err = querier:query(
                { { role = "user", content = "Question" } },
                nil,
                { use_websearch = "mcp:1", use_stream_mode = true, use_book_tools = false })

            assert.equal(nil, err)
            assert.equal("Answer", answer)
            assert.equal("Tavily Search", status_during_search,
                "status row should show only the running tool's name")
            local logged = false
            for _, line in ipairs(log_lines) do
                if type(line) == "string" and line:find("Tavily Search: one", 1, true) then
                    logged = true
                end
            end
            assert.isTrue(logged, "the log line should show the tool argument")
        end)

        ToolExecutor.loadMcpTools = original_load
        ToolExecutor.executeMcpTool = original_execute
        if not ok then
            error(failure, 0)
        end
    end),

    test("a previous query's cancellation does not abort the next MCP query", function()
        -- Regression: user_interrupted was only reset inside showStremDialog,
        -- after the MCP-load gate. Cancelling a stream while waiting for the
        -- model left it set, so the next query (cached MCP session, instant
        -- load) was cancelled at the gate before any round started.
        local early_dialog = {
            auto_scroll = true,
            setStatus = function() end,
            appendLine = function() end,
        }
        local original_load = ToolExecutor.loadMcpTools
        local original_execute = ToolExecutor.executeMcpTool
        ToolExecutor.loadMcpTools = function(session)
            local tool = {
                exposed_name = "mcp_search",
                original_name = "tavily_search",
                title = "Tavily Search",
                input_schema = { type = "object", properties = { query = { type = "string" } } },
            }
            session.tools = { tool }
            session.tool_map = { mcp_search = tool }
            return session.tools
        end
        ToolExecutor.executeMcpTool = function() return true, "web result" end

        local ok, failure = pcall(function()
            local handler = {
                name = "openai",
                model = "test-model",
                CODE_CANCELLED = "cancelled",
                SyncOptions = function() end,
                getMaxRetries = function() return 0 end,
                query = function() return function() end end,
            }
            local querier = newQuerier(handler, nil)
            querier.user_interrupted = true -- left over from a cancelled query
            querier._createStreamDialog = function(self)
                self.tool_status_dialog = early_dialog
                return early_dialog
            end
            querier.showStremDialog = function(_, _res)
                return true, "Answer", nil
            end

            local answer, err = querier:query(
                { { role = "user", content = "Question" } },
                nil,
                { use_websearch = "mcp:1", use_stream_mode = true, use_book_tools = false })

            assert.equal(nil, err)
            assert.equal("Answer", answer)
        end)

        ToolExecutor.loadMcpTools = original_load
        ToolExecutor.executeMcpTool = original_execute
        if not ok then
            error(failure, 0)
        end
    end),

    test("non-stream MCP loading uses the first tool log box", function()
        local UIManager = require("ui/uimanager")
        local saved_show, saved_close = UIManager.show, UIManager.close
        local shown = {}
        UIManager.show = function(_, widget) shown[#shown + 1] = widget end
        UIManager.close = function() end
        local original_load = ToolExecutor.loadMcpTools
        local captured_opts
        ToolExecutor.loadMcpTools = function(session, opts)
            captured_opts = opts
            local tool = {
                exposed_name = "mcp_search",
                original_name = "tavily_search",
                title = "Tavily Search",
                input_schema = { type = "object", properties = { query = { type = "string" } } },
            }
            session.tools = { tool }
            session.tool_map = { mcp_search = tool }
            return session.tools
        end

        local ok, failure = pcall(function()
            local queries = {}
            local querier = newQuerier(newHandler({ "Answer" }, queries), nil)
            local answer, err = querier:query(
                { { role = "user", content = "Question" } },
                nil,
                { use_websearch = "mcp:1", use_stream_mode = false, use_book_tools = false })

            assert.equal(nil, err)
            assert.equal("Answer", answer)
            assert.notNil(shown[1])
            assert.equal(shown[1], captured_opts.trap_widget,
                "the connection must ride the log box, not a separate popup")
        end)

        ToolExecutor.loadMcpTools = original_load
        UIManager.show, UIManager.close = saved_show, saved_close
        if not ok then
            error(failure, 0)
        end
    end),
}

return helper.runTests("querier tool limits", tests)
