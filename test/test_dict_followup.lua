-- Runtime tests for the dictionary dialog's prompt-specific follow-up flow.
local helper = require("test.helper")
local assert = helper.assert
local ASUtils = helper.ASUtils
local Prompts = require("core/prompts")

local MISSING = {}
local saved_modules = {}

local function replace_module(name, replacement)
    if saved_modules[name] == nil then
        saved_modules[name] = package.loaded[name] or MISSING
    end
    package.loaded[name] = replacement
end

local displayed_viewer
local pending_input_dialog
local FakeResultViewer = {}
function FakeResultViewer:new(opts)
    opts.update = function(self, text)
        self.text = text
    end
    displayed_viewer = opts
    return opts
end

local FakeInputDialog = {}
function FakeInputDialog:new(opts)
    opts.getInputText = function()
        return "Ring"
    end
    opts.onShowKeyboard = function() end
    pending_input_dialog = opts
    return opts
end

replace_module("dialogs/viewer", FakeResultViewer)
replace_module("ui/widget/inputdialog", FakeInputDialog)
replace_module("ui/uimanager", {
    show = function() end,
    close = function() end,
})
replace_module("utils/doc", {
    getBookMeta = function()
        return { title = "Test Book", authors = "Test Author" }
    end,
})
replace_module("utils/net", {
    runWhenOnlineFast = function(callback)
        callback()
    end,
})
replace_module("ui/trapper", {
    wrap = function(_, callback)
        return callback()
    end,
})
replace_module("dialogs/dict", nil)
local showDictionaryDialog = require("dialogs/dict")

local function make_assistant(suggestions_enabled)
    local calls = {}
    local querier = {
        load_model = function()
            return true
        end,
        query = function(_, history, title, options)
            calls[#calls + 1] = {
                history = history,
                title = title,
                options = options,
            }
            if #calls == 1 then
                return "A literary definition.\n<suggestions>\n- Explain its role?\n</suggestions>\n"
            end
            return "It shapes the character's choices."
        end,
        showError = function(_, err)
            error("unexpected query error: " .. tostring(err))
        end,
    }

    local settings = {
        readSetting = function(_, key, default)
            if key == "auto_prompt_suggest" then
                return suggestions_enabled
            end
            return default
        end,
    }
    local assistant = {
        config = {
            getActiveProviderId = function()
                return "test-provider"
            end,
        },
        settings = settings,
        ui_language = "English",
        ui = {
            document = { file = "/books/test.epub" },
        },
        querier = querier,
    }
    return assistant, calls
end

local function run_dialog(prompt_type, suggestions_enabled)
    displayed_viewer = nil
    local assistant, calls = make_assistant(suggestions_enabled)
    showDictionaryDialog(assistant, "Ring", nil, prompt_type)
    return displayed_viewer, calls
end

local function test(name, fn)
    return { name = name, fn = fn }
end

local tests = {
    test("Term X-Ray injects suggestions and renders clickable follow-ups", function()
        local viewer, calls = run_dialog("term_xray", true)
        assert.notNil(viewer)
        local user_bubble = viewer.text:match('<div class="user%-bubble[^"]*">(.-)</div>')
        assert.notNil(user_bubble, "Term X-Ray must render its initial turn like a main-dialog prompt")
        assert.matches(user_bubble, "Ring", "the selected term must appear in the user bubble")
        assert.isTrue(type(viewer.onSubmit) == "function",
            "Term X-Ray viewer must accept follow-up questions")
        assert.isTrue(calls[1].history[1].content:find(
            Prompts.assistant_prompts.suggestions_prompt, 1, true) ~= nil,
            "Term X-Ray system prompt must request suggestions")
        assert.isTrue(ASUtils.get_attr(calls[1].history[#calls[1].history],
            "show_suggestions"))
        assert.isTrue(viewer.text:find("#q:", 1, true) ~= nil,
            "Term X-Ray suggestions must render as question links")

        viewer.onSubmit(viewer, "Why does it matter?", false)
        assert.equal(#calls, 2, "submitting a follow-up must query again")
        assert.equal(calls[2].options.use_book_tools, true,
            "follow-up requests must retain local book tools")
        assert.equal(calls[2].history[#calls[2].history - 1].content,
            "Why does it matter?")
        assert.isTrue(viewer.text:find("It shapes the character", 1, true) ~= nil,
            "the follow-up answer must be appended to the viewer")
    end),

    test("Dictionary suppresses suggestions and has no follow-up submitter", function()
        local viewer, calls = run_dialog(nil, true)
        assert.notNil(viewer)
        assert.equal(viewer.onSubmit, nil,
            "ordinary Dictionary results must not expose follow-up submission")
        assert.notMatches(viewer.text, '<div class="user%-bubble',
            "Dictionary must represent the selection in its term header")
        assert.isTrue(calls[1].options.use_book_tools,
            "ordinary Dictionary requests must be able to retrieve local passages")
        local prompt = calls[1].history[#calls[1].history - 1].content
        assert.matches(prompt, "Ring", "the selected term must remain available to the model")
        assert.notMatches(prompt, "before", "surrounding book text must not be preloaded")
        assert.notMatches(prompt, "after", "surrounding book text must not be preloaded")
        assert.isTrue(calls[1].history[1].content:find(
            Prompts.assistant_prompts.suggestions_prompt, 1, true) == nil,
            "Dictionary system prompt must not request suggestions")
        assert.isFalse(ASUtils.get_attr(calls[1].history[#calls[1].history],
            "show_suggestions"))
        assert.isTrue(viewer.text:find("#q:", 1, true) == nil,
            "Dictionary suggestions must not become question links")
        assert.isTrue(viewer.text:find("<suggestions>", 1, true) == nil,
            "raw suggestion tags must not reach the viewer")
    end),

    test("Term X-Ray respects the global suggestions switch", function()
        local viewer, calls = run_dialog("term_xray", false)
        assert.isTrue(calls[1].history[1].content:find(
            Prompts.assistant_prompts.suggestions_prompt, 1, true) == nil,
            "disabled global setting must omit suggestion instructions")
        assert.isFalse(ASUtils.get_attr(calls[1].history[#calls[1].history],
            "show_suggestions"))
        assert.isTrue(viewer.text:find("#q:", 1, true) == nil,
            "disabled global setting must hide suggestion links")
        assert.isTrue(type(viewer.onSubmit) == "function",
            "manual Term X-Ray follow-ups remain available")
    end),

    test("Term X-Ray keeps its prompt type when the user enters a term", function()
        displayed_viewer = nil
        pending_input_dialog = nil
        local assistant, calls = make_assistant(true)
        showDictionaryDialog(assistant, nil, nil, "term_xray")
        assert.notNil(pending_input_dialog, "missing term should open the input dialog")
        pending_input_dialog.buttons[1][2].callback()

        assert.notNil(displayed_viewer)
        assert.equal(displayed_viewer.title, "Term X-Ray",
            "manual lookup must stay in the Term X-Ray flow")
        assert.isTrue(calls[1].history[1].content:find(
            Prompts.assistant_prompts.suggestions_prompt, 1, true) ~= nil)
    end),
}

local result = helper.runTests("dict_followup", tests)
for name, module in pairs(saved_modules) do
    if module == MISSING then
        package.loaded[name] = nil
    else
        package.loaded[name] = module
    end
end

return result
