-- test/ui/mcp_search_dialog.lua
-- Headless UI test for SearchRegistry.showWebSearchDialog: the add dialog
-- paints with a preset prefill, and OK validates, saves, and closes.
--
-- Usage: SDL_VIDEODRIVER=dummy ./test/runui.sh ui/mcp_search_dialog
--
-- Dev-only: test/ is excluded from release zips.
local script_path = debug.getinfo(1, "S").source:sub(2)
local project_root = script_path:match("^(.*)/test/")
if project_root then
    package.path = project_root .. "/?.lua;" .. package.path
end

local wb = require("test.wbuilder")
local UIManager = wb.UIManager
local SearchRegistry = require("core/search_registry")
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
local function eq(name, actual, expected)
    check(name, actual == expected,
        string.format("expected %s, got %s", tostring(expected), tostring(actual)))
end

print("\n== mcp_search_dialog ==")

local store = {}
local provider_settings = {}
local assistant = {
    _ui_search_data = { tools = {}, _next_id = 1 },
    settings = {
        readSetting = function(_, key, default)
            local value = store[key]
            if value == nil then return default end
            return value
        end,
        saveSetting = function(_, key, value) store[key] = value end,
        delSetting = function(_, key) store[key] = nil end,
    },
    config = {
        getProvider = function(_, key) return provider_settings[key] end,
        getProviderSettings = function() return provider_settings end,
        setSearchTool = function(_, key, record) provider_settings[key] = record; return true end,
        deleteSearchTool = function(_, key) provider_settings[key] = nil; return true end,
    },
}

local shown = {}
local orig_show = UIManager.show
UIManager.show = function(self, widget)
    shown[#shown + 1] = widget
    return orig_show(self, widget)
end

SearchRegistry.showWebSearchDialog(assistant, nil, SearchRegistry.MCP_PRESETS[1])
UIManager.show = orig_show
UIManager:forceRePaint()

local dialog = shown[1]
check("dialog is shown", dialog ~= nil and UIManager:isWidgetShown(dialog))
if dialog then
    local fields = dialog:getFields()
    eq("preset prefills display name", fields[1], "Exa")
    eq("preset prefills URL", fields[2], "https://mcp.exa.ai/mcp")

    -- Edit the fields and confirm with OK.
    dialog.input_fields[1]:setText("My Exa")
    dialog.input_fields[2]:setText("https://mcp.exa.ai/mcp?exaApiKey=secret")
    local ok_button
    for row_i = 1, #dialog.button_table.buttons do
        for button_i = 1, #dialog.button_table.buttons[row_i] do
            local button = dialog.button_table.buttons[row_i][button_i]
            if button.text == _("OK") then ok_button = button end
        end
    end
    check("OK button exists", ok_button ~= nil)
    if ok_button then
        ok_button.callback()
        UIManager:forceRePaint()
    end
    eq("saved display name", assistant._ui_search_data.tools["mcp:1"].display_name, "My Exa")
    eq("saved url", assistant._ui_search_data.tools["mcp:1"].url,
        "https://mcp.exa.ai/mcp?exaApiKey=secret")
    eq("merged config updated", provider_settings["mcp:1"].url,
        "https://mcp.exa.ai/mcp?exaApiKey=secret")
    check("dialog closed after OK", not UIManager:isWidgetShown(dialog))
end

-- Edit dialog for the saved server prefills the stored values.
shown = {}
orig_show = UIManager.show
UIManager.show = function(self, widget)
    shown[#shown + 1] = widget
    return orig_show(self, widget)
end
SearchRegistry.showWebSearchDialog(assistant, "mcp:1")
UIManager.show = orig_show
UIManager:forceRePaint()
local edit_dialog = shown[1]
check("edit dialog is shown", edit_dialog ~= nil and UIManager:isWidgetShown(edit_dialog))
if edit_dialog then
    local fields = edit_dialog:getFields()
    eq("edit prefills display name", fields[1], "My Exa")
    eq("edit prefills url", fields[2], "https://mcp.exa.ai/mcp?exaApiKey=secret")
    UIManager:close(edit_dialog)
end

print(string.format("\nmcp_search_dialog: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
