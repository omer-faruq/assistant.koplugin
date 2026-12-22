--- Streaming response dialog with a live status row below the title bar.
local _ = require("core/gettext")
local InputDialog = require("ui/widget/inputdialog")
local InputText = require("ui/widget/inputtext")
local TextWidget = require("ui/widget/textwidget")
local TitleBar = require("ui/widget/titlebar")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local OverlapGroup = require("ui/widget/overlapgroup")
local UIManager = require("ui/uimanager")
local Geom = require("ui/geometry")
local Font = require("ui/font")
local Size = require("ui/size")
local koutil = require("util")
local T = require("ffi/util").template

-- InputText class for showing streaming responses; ignores all input events.
local StreamText = InputText:extend{}
function StreamText:addChars(chars)
    self.readonly = false                           -- widget is inited with `readonly = true`
    InputText.addChars(self, chars)                 -- can only add text by our method
end
function StreamText:initTextBox(text, char_added)
    self.for_measurement_only = true                -- trick super class method avoiding showing cursor
    InputText.initTextBox(self, text, char_added)
    UIManager:setDirty(self.parent, function() return "ui", self.dimen end)
    self.for_measurement_only = false
end

-- Status row labels, keyed by self.stream_phase. The leading glyphs stay
-- outside _() (non-ASCII msgids corrupt through gettext).
local WAITING_TEXT = _("Waiting for the model ...")
local STREAM_STATUS_LABELS = {
    waiting   = "⌛ " .. WAITING_TEXT,
    reasoning = "☕ " .. _("Thinking ..."),
    answer    = "✍ " .. _("Composing answer ..."),
}

local function formatToolCallCount(count)
    return T(_("Tool Calls: %1"), count)
end

-- InputDialog with a live status row below the title bar. InputDialog has no
-- hook for an extra title-area row, so init() reserves the row's height through
-- the `_added_widgets` budget, then moves it from above the buttons to vgroup[2].
local StreamDialog = InputDialog:extend{
    inputtext_class = StreamText,
    tool_call_count = 0,
}

--- Region a status-row update has to repaint: one full-width line at the
--- row's position. Full width because a shorter label must erase the tail of
--- the previous one; one line because that is all the row ever paints.
--- The vgroup stacks the row directly under the title bar, whose dimen is
--- maintained by TitleBar:paintTo.
--- @return table|nil region, nil before the dialog has been painted once
function StreamDialog:getStatusRegion()
    local bar = self.title_bar and self.title_bar.dimen
    if not bar or not self._status_row then return nil end
    return Geom:new{
        x = bar.x,
        y = bar.y + bar.h,
        w = bar.w,
        h = self._status_row:getSize().h,
    }
end

--- Keep the main status label clear of the right-aligned tool counter.
function StreamDialog:updateStatusLayout()
    if not self._status_widget or not self._tool_count_widget then return end
    local content_width = self.width - 2*Size.padding.large
    local count_width = self._tool_count_widget:getSize().w
    local gap = count_width > 0 and Size.padding.large or 0
    local max_width = content_width - count_width - gap
    if max_width < 0 then max_width = 0 end
    self._status_widget:setMaxWidth(max_width)
end

--- Set the status row text. An unchanged label is a no-op.
--- @param label string
function StreamDialog:setStatus(label)
    if label == self.status_label then return end
    self.status_label = label
    if self._status_widget then
        self._status_widget:setText(label)
        if self._status_left_group then
            self._status_left_group:resetLayout()
        end
        -- Repaint only the row: a whole-dialog refresh per waiting-animation
        -- frame blocks the UI thread on e-ink and starves input polling.
        UIManager:setDirty(self, function() return "ui", self:getStatusRegion() end)
    end
end

--- Update the right-aligned tool-call counter in the status row.
--- @param count number
function StreamDialog:setToolCallCount(count)
    count = math.floor(tonumber(count) or 0)
    if count < 0 then count = 0 end
    if count == self.tool_call_count then return end
    self.tool_call_count = count
    if self._tool_count_widget then
        self._tool_count_widget:setText(formatToolCallCount(count))
        if self._tool_count_group then
            self._tool_count_group:resetLayout()
        end
        self:updateStatusLayout()
        if self._status_left_group then
            self._status_left_group:resetLayout()
        end
        UIManager:setDirty(self, function() return "ui", self:getStatusRegion() end)
    end
end

--- Reflect a stream phase in the status row; unknown phases show waiting.
--- @param phase string|nil "waiting", "reasoning", or "answer"
function StreamDialog:setPhase(phase)
    self:setStatus(STREAM_STATUS_LABELS[phase or "waiting"] or STREAM_STATUS_LABELS.waiting)
end

--- Show one frame of the waiting animation in the status row.
--- @param frame string
function StreamDialog:setWaitingFrame(frame)
    self:setStatus(frame .. " " .. WAITING_TEXT)
end

--- Append a streamed delta to the composing window.
--- With auto_scroll enabled the view follows the appended text. Otherwise the
--- delta is appended to the end of charlist while the user's scroll position
--- is restored, so the view stays put.
--- @param delta string
--- @param auto_scroll boolean
function StreamDialog:appendText(delta, auto_scroll)
    local widget = self._input_widget
    if auto_scroll then
        -- auto_scroll=false path may have left charpos at a mid-text
        -- scroll position; force it to the end so addChars appends there
        widget.charpos = #widget.charlist + 1
        self:addTextToInput(delta)
    else
        -- Capture the user's current view state
        widget:resyncPos()
        local saved_top = widget.top_line_num
        local saved_charpos = widget.charpos
        -- Append the delta to the END of charlist (not at the cursor position,
        -- which may be mid-text after user scrolled)
        local added = koutil.splitToChars(delta)
        for _, ch in ipairs(added) do
            table.insert(widget.charlist, ch)
        end
        -- Restore the user's view state so scrollViewToCharPos preserves it
        widget.charpos = saved_charpos
        widget.top_line_num = saved_top
        -- Rebuild the widget. scrollViewToCharPos sets virtual_line_num to
        -- saved_top and moveCursorToCharPos(saved_charpos) finds the cursor
        -- within the visible area → no adjustment → view stays put
        widget:initTextBox(nil, true)
    end
end

--- Append a status line to the composing window, separated from any existing
--- text with line breaks.
--- @param line string
--- @param auto_scroll boolean
function StreamDialog:appendLine(line, auto_scroll)
    local widget = self._input_widget
    if not widget or type(line) ~= "string" or line == "" then return end
    local prefix = ""
    local last = widget.charlist[#widget.charlist]
    if #widget.charlist > 0 and last ~= "\n" then
        prefix = "\n"
    end
    local suffix = line:sub(-1) == "\n" and "" or "\n"
    self:appendText(prefix .. line .. suffix, auto_scroll)
end

--- Clear the composing window when the model starts producing the answer.
--- This leaves only the answer in view and marks the transition from
--- reasoning/tool activity to the formal response.
function StreamDialog:resetText()
    local widget = self._input_widget
    widget.charlist = {}
    widget.charpos = 1
    widget:initTextBox("", true)
end

function StreamDialog:init()
    -- Rebuild the row on every init (reinit() frees the previous widget tree).
    self.tool_call_count = math.floor(tonumber(self.tool_call_count) or 0)
    if self.tool_call_count < 0 then self.tool_call_count = 0 end
    local status_face = Font:getFace("xx_smallinfofont")
    self._status_widget = TextWidget:new{
        text = self.status_label or "",
        face = status_face,
        max_width = self.width - 2*Size.padding.large,
        truncate_with_ellipsis = true,
    }
    self._tool_count_widget = TextWidget:new{
        text = formatToolCallCount(self.tool_call_count),
        face = status_face,
        truncate_with_ellipsis = true,
    }
    -- Indent to align with the title bar's description line (title_h_padding).
    self._status_left_group = HorizontalGroup:new{
        allow_mirroring = false,
        HorizontalSpan:new{ width = Size.padding.large },
        self._status_widget,
    }
    self._tool_count_group = HorizontalGroup:new{
        allow_mirroring = false,
        overlap_align = "right",
        self._tool_count_widget,
        HorizontalSpan:new{ width = Size.padding.large },
    }
    local status_h = self._status_widget:getSize().h
    self._status_row = OverlapGroup:new{
        allow_mirroring = false,
        dimen = Geom:new{ x = 0, y = 0, w = self.width, h = status_h },
        self._status_left_group,
        self._tool_count_group,
    }
    self:updateStatusLayout()
    -- Budget the row through _added_widgets, then move it under the title bar.
    self._added_widgets = { self._status_row }
    InputDialog.init(self)
    -- Stash Provider/Model for reinit.
    if self.description then
        self._provider_subtitle = self.description
        self.description = nil
    end
    -- Provider/Model subtitle.
    self.title_bar = TitleBar:new{
        width = self.width,
        align = "left",
        with_bottom_line = true,
        title = self.title,
        subtitle = self._provider_subtitle,
        subtitle_face = Font:getFace("xx_smallinfofont", 16),
        title_multilines = true,
        bottom_v_padding = self.bottom_v_padding,
        title_face = self.title_face,
        left_icon = self.title_bar_left_icon,
        left_icon_tap_callback = self.title_bar_left_icon_tap_callback,
        show_parent = self,
    }
    self.vgroup[1] = self.title_bar
    self._added_widgets = nil
    for i = 2, #self.vgroup do
        if self.vgroup[i] == self._status_row then
            table.remove(self.vgroup, i)
            table.insert(self.vgroup, 2, self._status_row)
            break
        end
    end
    self.vgroup:resetLayout()
end

return StreamDialog
