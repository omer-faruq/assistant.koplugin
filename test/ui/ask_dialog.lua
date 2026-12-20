-- Headless UI test: first Ask and Ask another share controls and quick-note placement.
-- Usage: ./test/runui.sh ui/ask_dialog
--
-- Dev-only: test/ is excluded from release zips.
local script_path = debug.getinfo(1, "S").source:sub(2)
local project_root = script_path:match("^(.*)/test/")
if project_root then
    package.path = project_root .. "/?.lua;" .. project_root .. "/api_handlers/?.lua;" .. package.path
end

local wb = require("test/wbuilder")
local UIManager = wb.UIManager
local AssistantDialog = require("dialogs/dialog")
local _ = require("core/gettext")

local passed, failed = 0, 0
local function check(name, ok, detail)
    if ok then
        passed = passed + 1
        print("  PASS: " .. name)
    else
        failed = failed + 1
        print("  FAIL: " .. name .. (detail and (" -- " .. detail) or ""))
    end
end

local settings_store = {}
local settings = {
    readSetting = function(_, key, default)
        local value = settings_store[key]
        if value == nil then return default end
        return value
    end,
    saveSetting = function(_, key, value)
        settings_store[key] = value
    end,
}

local config = {
    getFeature = function(_, key)
        if key == "prompts" then return nil end
        return nil
    end,
}

local ui = {
    doc_settings = true,
    document = {
        info = { has_pages = true },
        getPageCount = function() return 1 end,
    },
    view = { state = { page = 1 } },
    toc = {
        toc = { { page = 1, title = "Start" } },
        fillToc = function() end,
        getTocIndexByPage = function() return 1 end,
    },
    highlight = {
        selected_text = { text = "selected passage" },
        onClose = function() end,
    },
}

local assistant = {
    settings = settings,
    config = config,
    ui = ui,
    ui_language = "English",
    querier = {},
    handleEvent = function() end,
}

local assistant_dialog = AssistantDialog:new(assistant)
assistant.assistant_dialog = assistant_dialog

local function collect_text(widget, found, seen)
    if type(widget) ~= "table" or seen[widget] then return end
    seen[widget] = true
    if type(widget.text) == "string" then
        found[widget.text] = true
    end
    for i = 1, #widget do
        collect_text(widget[i], found, seen)
    end
end

local function controls_for(dialog)
    local found = {}
    collect_text(dialog.dialog_frame[1], found, {})
    return found
end

local function first_row_for(dialog)
    local names = {}
    for i, button in ipairs(dialog.button_table.buttons[1] or {}) do
        names[i] = button.text
    end
    return names
end

print("\n== ask_dialog ==")

assistant_dialog:showAskDialog("selected passage")
local first_dialog = assistant_dialog.input_dialog
local first_controls = controls_for(first_dialog)
UIManager:close(first_dialog)
assistant_dialog.input_dialog = nil

local followup_viewer = {
    assistant = assistant,
    highlighted_text = "selected passage",
    onSubmit = function() end,
}
assistant_dialog:askAnotherQuestion(followup_viewer)
local followup_dialog = followup_viewer.input_dialog
local followup_controls = controls_for(followup_dialog)

for i, label in ipairs({
    "🌐 " .. _("Web Search"),
    "⌨ " .. _("Copy to Clipboard"),
    "✉ " .. _("Attach Prior Text"),
    "✎ " .. _("Current Chapter Only"),
}) do
    check("first Ask includes " .. label, first_controls[label] == true)
    check("Ask another includes " .. label, followup_controls[label] == true)
end

local first_row = first_row_for(first_dialog)
local followup_row = first_row_for(followup_dialog)
check("first Ask puts Quick Note before Ask",
    first_row[1] == _("Cancel") and first_row[2] == _("Quick Note") and first_row[3] == _("Ask"))
check("Ask another puts Quick Note before Ask",
    followup_row[1] == _("Cancel") and followup_row[2] == _("Quick Note") and followup_row[3] == _("Ask"))

UIManager:close(followup_dialog)
followup_viewer.input_dialog = nil
UIManager:quit(failed == 0 and 0 or 1)
