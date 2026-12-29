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
local ASUtils = require("utils/base")
local NetUtils = require("utils/net")
local Trapper = require("ui/trapper")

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

local query_result = "query result"
local query_error
local shown_errors = 0
local query_calls = {}
local querier = {
    query = function(_, history, title, options)
        query_calls[#query_calls + 1] = {
            history = history,
            title = title,
            options = options,
        }
        return query_result, query_error
    end,
    showError = function()
        shown_errors = shown_errors + 1
    end,
}

local assistant = {
    settings = settings,
    config = config,
    ui = ui,
    ui_language = "English",
    querier = querier,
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

local function all_button_texts(dialog)
    local names = {}
    for i = 1, #dialog.button_table.buttons do
        local row = dialog.button_table.buttons[i]
        for j = 1, #row do
            names[row[j].text] = true
        end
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

local first_buttons = all_button_texts(first_dialog)
local followup_buttons = all_button_texts(followup_dialog)
check("first Ask offers Dictionary and Term X-Ray",
    first_buttons[_("Dictionary")] == true and first_buttons[_("Term X-Ray")] == true)
check("Ask another hides Dictionary and Term X-Ray",
    not followup_buttons[_("Dictionary")] and not followup_buttons[_("Term X-Ray")])

local no_selection_viewer = {
    assistant = assistant,
    onSubmit = function() end,
}
assistant_dialog:askAnotherQuestion(no_selection_viewer)
local no_selection_dialog = no_selection_viewer.input_dialog
check("Ask another without a selection has no prompt buttons",
    #no_selection_dialog.button_table.buttons == 1)
UIManager:close(no_selection_dialog)
no_selection_viewer.input_dialog = nil

local history = { { role = "user", content = "previous question" } }
local answer, query_err = assistant_dialog:_queryAndAppend{
    message_history = history,
    title = "Explain",
    options = { use_websearch = "none" },
    show_suggestions = true,
}
check("shared query helper returns the answer", answer == query_result and query_err == nil)
check("shared query helper appends the answer with suggestion metadata",
    #history == 2 and history[2].content == query_result
        and ASUtils.get_attr(history[2], "show_suggestions") == true)

query_error = "request failed"
local failed_history = { { role = "user", content = "previous question" } }
local failed_answer, failed_err = assistant_dialog:_queryAndAppend{
    message_history = failed_history,
    title = "Explain",
    options = { use_websearch = "none" },
    show_suggestions = false,
}
check("shared query helper reports errors without appending an answer",
    failed_answer == nil and failed_err == query_error and #failed_history == 1
        and shown_errors == 1)

local saved_note
assistant.quicknote = {
    saveNote = function(_, question, text)
        saved_note = { question = question, text = text }
    end,
}
local original_wrap = Trapper.wrap
Trapper.wrap = function(_, callback) callback() end
assistant_dialog:_saveQuickNote("note text", "selected passage", false, function() end)
Trapper.wrap = original_wrap
check("shared quick note saves the question with the selection",
    saved_note ~= nil and saved_note.question == "note text"
        and saved_note.text == "selected passage")

query_error = nil
query_result = "prompt answer"
local rendered_history
local rendered_title
local original_show_result_viewer = assistant_dialog._showResultViewer
assistant_dialog._showResultViewer = function(_, highlighted_text, history, title)
    rendered_history = history
    rendered_title = title
end
assistant_dialog:runPrompt("selected\npassage", "wikipedia")
local preset_user = rendered_history and rendered_history[2]
check("runPrompt uses the shared preset-turn builder",
    preset_user ~= nil and preset_user.role == "user"
        and ASUtils.get_attr(preset_user, "highlight_text") == "selected\n\npassage"
        and ASUtils.get_attr(preset_user, "prompt_title") == rendered_title)
check("runPrompt appends its answer through the shared query path",
    rendered_history and rendered_history[#rendered_history].role == "assistant"
        and rendered_history[#rendered_history].content == query_result
        and query_calls[#query_calls].title == rendered_title)

local query_count_before_historical = #query_calls
assistant_dialog:runPrompt("selected\npassage", "historical_context")
local historical_query = query_calls[query_count_before_historical + 1]
check("Historical Context prefetches the original selected passage",
    historical_query ~= nil
        and historical_query.options.prefetch_book_search_query == "selected\npassage"
        and historical_query.options.use_book_tools == true)

assistant_dialog._showResultViewer = original_show_result_viewer
settings_store.use_websearch = "builtin"
query_result = "follow-up answer"
local previous_user = { role = "user", content = "Initial prompt" }
ASUtils.set_attr(previous_user, "show_suggestions", true)
local previous_answer = { role = "assistant", content = "Initial answer" }
ASUtils.set_attr(previous_answer, "show_suggestions", true)
local followup_history = {
    { role = "system", content = "System prompt" },
    previous_user,
    previous_answer,
}

local shown_widgets = {}
local original_show = UIManager.show
UIManager.show = function(self, widget, ...)
    shown_widgets[#shown_widgets + 1] = widget
    return original_show(self, widget, ...)
end
local original_online = NetUtils.runWhenOnlineFast
NetUtils.runWhenOnlineFast = function(callback) callback() end
local original_wrap = Trapper.wrap
Trapper.wrap = function(_, callback) callback() end
assistant_dialog:_showResultViewer("selected passage", followup_history, "Initial Prompt", false)
local followup_result_viewer = shown_widgets[#shown_widgets]
followup_result_viewer.update = function(self, text)
    self.text = text
end
followup_result_viewer.scroll_text_w = { resetScroll = function() end }
local query_count_before_followup = #query_calls
followup_result_viewer.onSubmit(followup_result_viewer, {
    text = "Follow-up Prompt",
    user_prompt = "Explain {highlight}. {user_input}",
    user_input = "Keep it short.",
    use_websearch = true,
    show_suggestions = false,
})
local followup_user = followup_history[4]
local followup_query = query_calls[query_count_before_followup + 1]
check("preset follow-up appends a shared prompt turn",
    followup_user ~= nil and followup_user.role == "user"
        and followup_user.content == "Explain selected passage. Keep it short."
        and ASUtils.get_attr(followup_user, "prompt_title") == "🌐Follow-up Prompt"
        and ASUtils.get_attr(followup_user, "show_suggestions") == false,
    string.format("content=%s title=%s suggestions=%s",
        tostring(followup_user and followup_user.content),
        tostring(followup_user and ASUtils.get_attr(followup_user, "prompt_title")),
        tostring(followup_user and ASUtils.get_attr(followup_user, "show_suggestions"))))
check("preset follow-up applies prompt web-search intent",
    followup_query ~= nil and followup_query.options.use_websearch == "builtin")
check("preset follow-up appends the answer through the shared query path",
    followup_history[5] ~= nil and followup_history[5].role == "assistant"
        and followup_history[5].content == query_result)

local query_count_before_free = #query_calls
followup_result_viewer.onSubmit(followup_result_viewer, "A free question", true)
local free_user = followup_history[6]
local free_query = query_calls[query_count_before_free + 1]
check("free follow-up appends a user turn inheriting the suggestion switch",
    free_user ~= nil and free_user.role == "user"
        and free_user.content == "A free question"
        and ASUtils.get_attr(free_user, "show_suggestions") == false)
check("free follow-up applies the ask window web-search choice",
    free_query ~= nil and free_query.title == "A free question"
        and free_query.options.use_websearch == "builtin")
check("free follow-up appends the answer through the shared query path",
    followup_history[7] ~= nil and followup_history[7].role == "assistant"
        and followup_history[7].content == query_result)
check("free follow-up seeds book metadata when the global switch is on",
    free_query ~= nil and free_query.options.include_book_metadata_context == true
        and free_query.options.book_toc_up_to_current_position == true)
settings_store.prepend_book_metadata = false
local query_count_before_free_off = #query_calls
followup_result_viewer.onSubmit(followup_result_viewer, "Another free question", false)
local free_off_query = query_calls[query_count_before_free_off + 1]
check("free follow-up skips the metadata seed when the global switch is off",
    free_off_query ~= nil and free_off_query.options.include_book_metadata_context == false)
settings_store.prepend_book_metadata = nil

local submitted
followup_viewer.onSubmit = function(_, question, web_search)
    submitted = { question = question, web_search = web_search }
end
followup_dialog:setInputText("typed question")
followup_dialog.button_table.buttons[1][3].callback()
check("Ask another submits the typed question",
    submitted ~= nil and submitted.question == "typed question"
        and submitted.web_search == false)
UIManager.show = original_show
NetUtils.runWhenOnlineFast = original_online
Trapper.wrap = original_wrap
UIManager:close(followup_result_viewer)

-- Top-left icon: small menu to import a provider/MCP server from the selection
-- or jump to Provider Settings, replacing the direct model-selection jump.
local Registry = require("core/provider_registry")
local SearchRegistry = require("core/search_registry")
local SettingsMenu = require("dialogs/settings_menu")
local provider_calls = {}
local orig_registry_show = Registry.showProviderDialog
Registry.showProviderDialog = function(_, name, handler, base_url, _, _, api_key)
    provider_calls[#provider_calls + 1] = {
        name = name, handler = handler, base_url = base_url, api_key = api_key,
    }
end
local provider_settings_calls = 0
local orig_settings_show = SettingsMenu.showProviderDialog
SettingsMenu.showProviderDialog = function() provider_settings_calls = provider_settings_calls + 1 end
local orig_next_tick = UIManager.nextTick
UIManager.nextTick = function(_, fn) fn() end

local function search_widget(widget, pred, seen)
    if type(widget) ~= "table" or seen[widget] then return nil end
    seen[widget] = true
    if pred(widget) then return widget end
    for i = 1, #widget do
        local found = search_widget(widget[i], pred, seen)
        if found then return found end
    end
    return nil
end

local function topmost(pred)
    local stack = UIManager._window_stack or {}
    for i = #stack, 1, -1 do
        local found = search_widget(stack[i].widget, pred, {})
        if found then return found end
    end
    return nil
end

local function widgetTextContains(widget, needle, seen)
    if type(widget) ~= "table" or seen[widget] then return false end
    seen[widget] = true
    if type(widget.text) == "string" and widget.text:find(needle, 1, true) then
        return true
    end
    for i = 1, #widget do
        if widgetTextContains(widget[i], needle, seen) then return true end
    end
    return false
end

assistant_dialog:showAskDialog("https://api.example.com/v1/responses\nsk-abc123456789")
local import_ask = assistant_dialog.input_dialog
check("Ask dialog carries the top-left provider menu callback",
    import_ask.title_bar_left_icon_tap_callback ~= nil)
import_ask.title_bar_left_icon_tap_callback()
local menu = topmost(function(w) return w.buttons and w.anchor end)
check("top-left icon opens the provider menu",
    menu ~= nil and #menu.buttons == 2
        and menu.buttons[1][1].callback ~= nil
        and menu.buttons[2][1].callback ~= nil)

menu.buttons[2][1].callback()
check("Provider Settings menu item opens the provider settings",
    provider_settings_calls == 1)

import_ask.title_bar_left_icon_tap_callback()
menu = topmost(function(w) return w.buttons and w.anchor end)
menu.buttons[1][1].callback()
local radio_table = topmost(function(w) return w.radio_buttons and w.button_select_callback end)
check("import menu item opens the format wizard", radio_table ~= nil)
if radio_table then
    -- The /responses suffix pre-selects responses; switching the radio to
    -- the first (Chat Completions) row must reach the add dialog.
    radio_table.button_select_callback(radio_table.radio_buttons[1][1])
end
local wizard_buttons = topmost(function(w) return type(w.getButtonById) == "function" end)
local ok_button = wizard_buttons and wizard_buttons:getButtonById("ok")
if ok_button then ok_button.callback() end
local call = provider_calls[1]
check("wizard OK opens the add-provider dialog with the parsed credentials",
    call ~= nil and call.name == "api.example.com" and call.handler == "openai"
        and call.base_url == "https://api.example.com/v1/responses"
        and call.api_key == "sk-abc123456789",
    call and string.format("name=%s handler=%s url=%s", tostring(call.name),
        tostring(call.handler), tostring(call.base_url)) or "no call captured")

UIManager:close(import_ask)
assistant_dialog.input_dialog = nil

local mcp_calls = {}
local orig_search_dialog = SearchRegistry.showWebSearchDialog
SearchRegistry.showWebSearchDialog = function(_, server_id, preset)
    mcp_calls[#mcp_calls + 1] = { server_id = server_id, preset = preset }
end
assistant_dialog:showAskDialog("https://mcp.serpapi.com/mcp\nserpapi123456789")
local mcp_ask = assistant_dialog.input_dialog
mcp_ask.title_bar_left_icon_tap_callback()
menu = topmost(function(w) return w.buttons and w.anchor end)
menu.buttons[1][1].callback()
local mcp_wizard = topmost(function(w) return w.radio_buttons and w.button_select_callback end)
check("MCP summary masks a SerpApi path key",
    mcp_wizard ~= nil and not widgetTextContains(mcp_wizard, "serpapi123456789", {}))
wizard_buttons = topmost(function(w) return type(w.getButtonById) == "function" end)
ok_button = wizard_buttons and wizard_buttons:getButtonById("ok")
if ok_button then ok_button.callback() end
local mcp_call = mcp_calls[1]
check("MCP selection opens the existing MCP dialog with the SerpApi URL and allowlist",
    mcp_call ~= nil and mcp_call.server_id == nil
        and mcp_call.preset ~= nil and mcp_call.preset.name == "SerpApi"
        and mcp_call.preset.url == "https://mcp.serpapi.com/serpapi123456789/mcp"
        and mcp_call.preset.tools ~= nil
        and table.concat(mcp_call.preset.tools, ",") == "search,extract")

UIManager:close(mcp_ask)
assistant_dialog.input_dialog = nil
Registry.showProviderDialog = orig_registry_show
SearchRegistry.showWebSearchDialog = orig_search_dialog
SettingsMenu.showProviderDialog = orig_settings_show
UIManager.nextTick = orig_next_tick

UIManager:quit()
os.exit(failed == 0 and 0 or 1)
