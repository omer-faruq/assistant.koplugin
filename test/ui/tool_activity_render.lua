-- Visual example of compact tool-activity rows in the result viewer.
-- Compares the current grouped rows with the former one-heading-per-tool layout.
--
-- Usage: SDL_VIDEODRIVER=dummy ./test/runui.sh ui/tool_activity_render
-- Dev-only: test/ is excluded from release zips.
local script_path = debug.getinfo(1, "S").source:sub(2)
local project_root = script_path:match("^(.*)/test/")
if project_root then
    package.path = project_root .. "/?.lua;" .. project_root .. "/api_handlers/?.lua;" .. package.path
end

local shot = require("test/screenshot")
local wb = require("test/wbuilder")
local Screen = wb.Screen
local ResultViewer = require("dialogs/viewer")
local Conversation = require("core/conversation")
local ASUtils = require("utils/base")
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local CenterContainer = require("ui/widget/container/centercontainer")
local Geom = require("ui/geometry")

local W, H = Screen:getWidth(), Screen:getHeight()

local settings = {
    readSetting = function(_, key, default)
        if key == "auto_prompt_suggest" or key == "show_reasoning" then return false end
        if key == "minimalist_mode" then return false end
        return default
    end,
}

local mock_assistant = {
    settings = settings,
    config = {
        getFeature = function() return nil end,
        getActiveProviderId = function() return "test-provider" end,
    },
    ui = { doc_settings = true },
    ui_language_is_rtl = false,
    assistant_dialog = { runPrompt = function() end },
    querier = { provider_name = "test-provider", is_inited = function() return true end },
}

local function make_message(role, content)
    return { role = role, content = content }
end

local function transcript(use_previous_layout)
    local history = {
        make_message("system", "system prompt"),
        make_message("user", "Recap the story and check the book."),
    }

    local tool_turn
    if use_previous_layout then
        tool_turn = make_message("assistant",
            "###### 🌐 Searching the web for: old map scans ...\n\n"
                .. "###### ⌕ Searching the book for: old map scans ...\n\n"
                .. "###### ▤ Reading pages 14-16 ...\n\n"
                .. "###### ☰ Reading the book outline ...\n\n")
    else
        tool_turn = make_message("assistant", "raw tool-call turn")
        ASUtils.set_attr(tool_turn, "tool_activity",
            "🌐 Searching the web for: old map scans ...\n"
                .. "⌕ Searching the book for: old map scans ...\n"
                .. "▤ Reading pages 14-16 ...\n"
                .. "☰ Reading the book outline ...\n")
    end
    table.insert(history, tool_turn)

    local answer = make_message("assistant",
        "The map reference appears in the chapter about the river crossing.\n\n"
            .. "The outline places that chapter before the return journey.")
    ASUtils.set_attr(answer, "show_suggestions", false)
    table.insert(history, answer)

    return Conversation.Renderer.render(history, {
        settings = settings,
        default_config = { show_suggestions = false },
    })
end

local function page(text)
    local viewer = ResultViewer:new{
        title = "Tool Activity Example",
        text = text,
        assistant = mock_assistant,
    }
    return CenterContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = W, h = H },
        ScrollHtmlWidget:new{
            html_body = viewer:_renderMarkdown(),
            css = viewer:_buildCSS(),
            default_font_size = Screen:scaleBySize(20),
            width = W,
            height = H,
        },
    }
end

shot.run({
    {
        name = "compact tool activity",
        shots = {
            { name = "tool-activity-compact", build = function()
                return page(transcript(false))
            end },
            { name = "tool-activity-before", build = function()
                return page(transcript(true))
            end },
        },
        verify = function(ctx)
            local compact = ctx.shots["tool-activity-compact"]
            local previous = ctx.shots["tool-activity-before"]
            ctx.check("the compact result content renders",
                compact.ink_ratio > 0.001,
                string.format("ink ratio %.5f", compact.ink_ratio))
            ctx.check("grouped tool rows bring the answer higher",
                compact.last_marked_row < previous.last_marked_row,
                string.format("compact ends at %s; previous layout ends at %s",
                    tostring(compact.last_marked_row), tostring(previous.last_marked_row)))
        end,
    },
})
