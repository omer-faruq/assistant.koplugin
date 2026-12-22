-- test/ui/stream_animation_responsive.lua
-- Guards that the waiting animation never starves input polling.
--
-- UIManager:handleInput() stays in its task loop while scheduled tasks keep
-- marking the queue dirty after each repaint. On e-ink a repaint can take
-- longer than the animation interval, so a full-dialog spinner repaint every
-- 0.4s used to keep the loop dirty forever: the animation kept ticking while
-- taps (e.g. on Stop) sat unread in the kernel input queue until the stream
-- ended.
--
-- Case 1 checks the repaint region of one status update on the shipped dialog.
-- Case 2 drives the real UIManager loop with a fake clock and a repaint that
-- costs 0.6s: longer than the old 0.4s animation interval, shorter than the
-- e-ink one, so the old code hangs in the loop and the fixed code gets back to
-- polling input on every tick.
--
-- Usage: SDL_VIDEODRIVER=dummy ./test/runui.sh -s=kobo-clara ui/stream_animation_responsive
-- Dev-only: test/ is excluded from release zips.
local script_path = debug.getinfo(1, "S").source:sub(2)
local project_root = script_path:match("^(.*)/test/")
if project_root then
    package.path = project_root .. "/?.lua;" .. project_root .. "/api_handlers/?.lua;" .. package.path
end

local wb = require("test/wbuilder")
local UIManager = wb.UIManager
local Querier = require("core/querier")
local ToolExecutor = require("core/tool_executor")
local Device = require("device")
local time = require("ui/time")
local Input = Device.input

local IDENTITY = { label = "Test Provider", model = "test-model" }
local SETTINGS = {
    large_stream_dialog = true,
    stream_mode_auto_scroll = true,
    response_font_size = 20,
    show_reasoning = false,
}
local mock_settings = {
    readSetting = function(_, key, def)
        local value = SETTINGS[key]
        if value ~= nil then return value end
        return def
    end,
    toggle = function() end,
}
Querier.settings = mock_settings
Querier.assistant = { settings = mock_settings }

local passed, failed = 0, 0
local function check(name, ok, detail)
    if ok then
        passed = passed + 1
        print("PASS: " .. name)
    else
        failed = failed + 1
        print("FAIL: " .. name .. (detail and (" (" .. tostring(detail) .. ")") or ""))
    end
end

--- Build the shipped stream dialog and keep it on screen for inspection.
local function build_dialog(process_stream)
    local captured, closed
    local saved_show, saved_close = UIManager.show, UIManager.close
    local saved_process_stream = Querier.processStream
    UIManager.show = function(self, widget, ...)
        captured = widget
        return saved_show(self, widget, ...)
    end
    UIManager.close = function(self, widget, ...)
        if widget == captured then
            closed = true
            return
        end
        return saved_close(self, widget, ...)
    end
    Querier.processStream = process_stream or function() return nil end
    local ok, err = pcall(function()
        Querier:showStremDialog(function() return nil end, "Responsive probe", IDENTITY)
    end)
    UIManager.show, UIManager.close = saved_show, saved_close
    Querier.processStream = saved_process_stream
    if not ok then error(err) end
    if not captured then error("showStremDialog never showed a dialog") end
    return captured, closed
end

-- 1. A status update repaints the status row, not the whole dialog.
do
    local dialog = build_dialog()
    UIManager:forceRePaint() -- give the widget tree its dimens

    local captured = {}
    local saved_set_dirty = UIManager.setDirty
    UIManager.setDirty = function(_, widget, refresh)
        table.insert(captured, { widget = widget, refresh = refresh })
    end
    dialog:setStatus("a new status")
    UIManager.setDirty = saved_set_dirty

    local bar = dialog.title_bar.dimen
    local row_h = dialog._status_row:getSize().h
    local regions = {}
    local all_in_row = #captured > 0
    for _, call in ipairs(captured) do
        local mode, region = call.refresh()
        if region then
            regions[#regions + 1] = region
            all_in_row = all_in_row and mode == "ui"
                and region.x == bar.x and region.w == bar.w
                and region.y == bar.y + bar.h and region.h == row_h
        end
    end
    check("a status update repaints only the status row",
        all_in_row and #regions > 0,
        string.format("%d refresh(es): %s (row %d,%d %dx%d)", #regions,
            table.concat((function()
                local t = {}
                for i, r in ipairs(regions) do t[i] = tostring(r) end
                return t
            end)(), " "), bar.x, bar.y + bar.h, bar.w, row_h))
    UIManager:close(dialog)
end

-- 2. A tool-call response keeps its stream window open while the local tool
--    runs, and the call details are logged as a line in the composing window.
do
    local dialog, closed = build_dialog(function()
        return { content = "" }, {
            { id = "call-1", name = "read_page", args = { page = 7 } },
        }
    end)
    UIManager:forceRePaint()
    local tool_status = ToolExecutor.getToolStatus(
        "read_page", { page = 7 }, { page_count = 80 })
    Querier:setToolStatus(tool_status)
    local content = dialog._input_widget:getText()
    local content_matches = content:find(tool_status, 1, true) ~= nil
    local status_replaced = dialog.status_label == tool_status
    Querier.tool_status_dialog = nil
    UIManager:close(dialog)

    check("tool-call stream window remains open for status", not closed)
    check("tool-call details are logged in the composing window",
        content_matches, content)
    check("tool-call details do not replace the status row", not status_replaced)
end

-- 2b. The next stream round reuses the dialog and keeps the transcript while
--     waiting, then the first visible answer chunk clears the tool log and
--     reasoning text so the composing window marks the formal answer.
do
    local round = 0
    local shown = 0
    local dialog
    local content_at_round_start
    local saved_show, saved_close = UIManager.show, UIManager.close
    local saved_process_stream = Querier.processStream

    UIManager.show = function(self, widget, ...)
        shown = shown + 1
        dialog = widget
        return saved_show(self, widget, ...)
    end
    UIManager.close = function(self, widget, ...)
        if widget == dialog then return end
        return saved_close(self, widget, ...)
    end
    Querier.processStream = function(self, res, trunk)
        round = round + 1
        if round == 1 then
            return { content = "" }, {
                { id = "call-1", name = "read_page", args = { page = 7 } },
            }
        end
        content_at_round_start = dialog._input_widget:getText()
        self.stream_phase = "reasoning"
        trunk("thinking through the tool result")
        self.reasoning_phase_ended = true
        self.stream_phase = "answer"
        trunk("final answer")
        return "final answer"
    end

    local tool_status = ToolExecutor.getToolStatus(
        "read_page", { page = 7 }, { page_count = 80 })
    local ok, err = pcall(function()
        Querier:showStremDialog(function() return nil end, "Round probe", IDENTITY)
        Querier:setToolStatus(tool_status)
        Querier:showStremDialog(function() return nil end, "Round probe", IDENTITY)
    end)
    UIManager.show, UIManager.close = saved_show, saved_close
    Querier.processStream = saved_process_stream

    local content = dialog and dialog._input_widget:getText() or ""
    local log_kept_while_waiting = content_at_round_start
        and content_at_round_start:find(tool_status, 1, true) ~= nil
    local log_cleared = content:find(tool_status, 1, true) == nil
    local cleared_reasoning =
        content:find("thinking through the tool result", 1, true) == nil
    local shows_answer = content:find("final answer", 1, true) ~= nil
    Querier.tool_status_dialog = nil
    if dialog then UIManager:close(dialog) end

    check("the next round reuses the stream dialog instead of rebuilding it",
        ok and shown == 1,
        err or ("shown=" .. tostring(shown)))
    check("the tool log stays visible while waiting for the next round",
        log_kept_while_waiting, content_at_round_start)
    check("the tool log is cleared when the formal answer starts",
        log_cleared, content)
    check("the next round's reasoning is cleared before its answer",
        cleared_reasoning, content)
    check("only the answer remains once it starts streaming",
        shows_answer and log_cleared and cleared_reasoning, content)
end

-- 3. A slow repaint must not lock UIManager out of polling input while the
--    waiting animation keeps rescheduling itself.
do
    local real_now = time.now
    local real_repaint = UIManager._repaint
    local real_wait_event = Input.waitEvent
    local real_has_eink = Device.hasEinkScreen
    local real_process_stream = Querier.processStream

    local fake_now = 0
    time.now = function() return fake_now end
    Device.hasEinkScreen = function() return true end

    local repaints = 0
    UIManager._repaint = function()
        repaints = repaints + 1
        fake_now = fake_now + time.s(0.6)
        if repaints > 40 then
            error("UIManager never left the repaint loop")
        end
    end
    local waits = 0
    Input.waitEvent = function()
        waits = waits + 1
        return nil
    end

    local ticks = {}
    Querier.processStream = function()
        for i = 1, 3 do
            ticks[i] = pcall(UIManager.handleInput, UIManager)
        end
        return nil
    end

    local ok, err = pcall(function()
        Querier:showStremDialog(function() return nil end, "Responsive probe", IDENTITY)
    end)

    time.now = real_now
    UIManager._repaint = real_repaint
    Input.waitEvent = real_wait_event
    Device.hasEinkScreen = real_has_eink
    Querier.processStream = real_process_stream

    check("showStremDialog completes with a slow repaint", ok, err)
    check("every UI tick returns to input polling",
        ticks[1] and ticks[2] and ticks[3],
        string.format("tick1=%s tick2=%s tick3=%s", tostring(ticks[1]), tostring(ticks[2]), tostring(ticks[3])))
    check("input is polled while the waiting animation runs", waits >= 3,
        string.format("%d poll(s)", waits))
end

print(string.format("\nstream_animation_responsive: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
