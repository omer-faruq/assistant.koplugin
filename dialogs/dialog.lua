local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local VerticalSpan = require("ui/widget/verticalspan")
local CenterContainer = require("ui/widget/container/centercontainer")
local LineWidget = require("ui/widget/linewidget")
local Geom = require("ui/geometry")
local Blitbuffer = require("ffi/blitbuffer")
local Size = require("ui/size")
local InputDialog = require("ui/widget/inputdialog")
local ResultViewer = require("dialogs/viewer")
local SettingsMenu = require("dialogs/settings_menu")local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local Event = require("ui/event")
local Font = require("ui/font")
local _ = require("core/gettext")
local T = require("ffi/util").template
local Trapper = require("ui/trapper")
local Prompts = require("core/prompts")
local koutil = require("util")
local strbuf = require("string.buffer")
local Device = require("device")
local Screen = Device.screen
local CheckButton = require("ui/widget/checkbutton")
local ASUtils = require("utils/base")
local TextUtils = require("utils/text")
local DocUtils = require("utils/doc")
local BookTools = require("core/book_tools")
local NetUtils = require("utils/net")
local Notebook = require("feature/notebook")
local Annotate = require("feature/annotate")
local QuickTranslate = require("dialogs/translate_quick")
local Conversation = require("core/conversation")

--[[
  Extract the context text selected by the Ask dialog checkboxes.
  When `use_chapter` is set, narrow the context to the chapter containing
  the current position (see DocUtils.extractCurrentChapterText); otherwise
  fall back to the full "book text up to current position" extraction.
--]]
local function extractContextText(assistant, use_chapter)
  if use_chapter then
    return DocUtils.extractCurrentChapterText(assistant)
  end
  return DocUtils.extractBookTextForAnalysis(assistant)
end

--[[
  Format the "[! IMPORTANT !] Here is ..." fragment appended to the user
  question when the "Include Text Read So Far" checkbox is checked.

  Returns "" when there is no book text to include. Single source of truth
  for free questions, preset buttons, and follow-ups so the LLM instruction
  stays identical everywhere.

  NOTE: Intentionally NOT wrapped in _() — this fragment is an instruction
  to the LLM (English-only models), not user-facing UI text.
--]]
local function buildBookTextPrompt(use_chapter, book_text)
  if not book_text or book_text == "" then
    return ""
  end
  local context_source = use_chapter
      and "the text of the current chapter I am reading"
      or "the book text up to my current position"
  return string.format(
    "\n\n [! IMPORTANT !] Here is %s, only consider this text for your response, and answer in language of previous part of the question:\n [BOOK TEXT BEGIN]\n%s\n[BOOK TEXT END]",
     context_source, book_text)
end

local function addQuestionOptionControls(assistant, input_dialog)
  local vgroup = input_dialog.dialog_frame[1]
  local position = 2
  local available_w = input_dialog:getAddedWidgetAvailableWidth()
  local gap = Size.padding.large
  local input_extra = 2 * (Size.border.inputtext + Size.padding.small + Size.margin.default)
  local left_gap = math.floor((input_dialog.width - available_w - input_extra) / 2)
  local half_w = math.floor((available_w - left_gap - gap * 2) / 2)
  if half_w < 50 then
    half_w = math.floor((available_w - left_gap - gap) / 2)
  end

  table.insert(vgroup, position, VerticalSpan:new{ width = Size.padding.default })
  position = position + 1
  local line = LineWidget:new{
    dimen = Geom:new{ w = available_w, h = Size.line.thin },
    background = Blitbuffer.COLOR_DARK_GRAY,
  }
  table.insert(vgroup, position, CenterContainer:new{
    dimen = Geom:new{ w = input_dialog.width, h = line:getSize().h },
    line,
  })
  position = position + 1
  table.insert(vgroup, position, VerticalSpan:new{ width = Size.padding.default })
  position = position + 1

  local settings = assistant.settings
  local web_search_available = settings:readSetting("use_websearch", "none") ~= "none"
  local use_web_search_checkbox
  use_web_search_checkbox = CheckButton:new{
    face = Font:getFace("xx_smallinfofont"),
    text = "🌐 " .. _("Web Search"),
    parent = input_dialog,
    width = half_w,
    checked = web_search_available and settings:readSetting("ask_use_websearch", false),
    enabled = web_search_available,
    callback = function()
      settings:saveSetting("ask_use_websearch", use_web_search_checkbox.checked)
      assistant.updated = true
    end,
  }

  local use_copy_clipboard_checkbox
  use_copy_clipboard_checkbox = CheckButton:new{
    face = Font:getFace("smallffont"),
    text = "⌨ " .. _("Copy to Clipboard"),
    parent = input_dialog,
    width = half_w,
    checked = settings:readSetting("auto_copy_asked_question", true),
    callback = function()
      settings:saveSetting("auto_copy_asked_question", use_copy_clipboard_checkbox.checked)
      assistant.updated = true
    end,
  }
  table.insert(vgroup, position, HorizontalGroup:new{
    HorizontalSpan:new{ width = left_gap },
    use_web_search_checkbox,
    HorizontalSpan:new{ width = gap },
    use_copy_clipboard_checkbox,
  })
  position = position + 1

  local use_book_text_checkbox
  local use_chapter_checkbox
  if assistant.ui and assistant.ui.document then
    local chapter_range = DocUtils.getCurrentChapterRange(assistant.ui)
    use_book_text_checkbox = CheckButton:new{
      face = Font:getFace("smallffont"),
      text = "✉ " .. _("Attach Prior Text"),
      parent = input_dialog,
      width = half_w,
      callback = function()
        if use_chapter_checkbox then
          if use_book_text_checkbox.checked then
            use_chapter_checkbox:enable()
          else
            use_chapter_checkbox:disable()
          end
        end
      end,
    }

    if chapter_range then
      use_chapter_checkbox = CheckButton:new{
        face = Font:getFace("smallffont"),
        text = "✎ " .. _("Current Chapter Only"),
        parent = input_dialog,
        width = half_w,
        enabled = use_book_text_checkbox.checked,
      }
      table.insert(vgroup, position, HorizontalGroup:new{
        HorizontalSpan:new{ width = left_gap },
        use_book_text_checkbox,
        HorizontalSpan:new{ width = gap },
        use_chapter_checkbox,
      })
    else
      table.insert(vgroup, position, HorizontalGroup:new{
        HorizontalSpan:new{ width = left_gap },
        use_book_text_checkbox,
      })
    end
  end

  return {
    web_search = use_web_search_checkbox,
    copy_to_clipboard = use_copy_clipboard_checkbox,
    book_text = use_book_text_checkbox,
    chapter = use_chapter_checkbox,
  }
end

local function appendPromptButtonRows(button_rows, prompt_buttons)
  if #prompt_buttons == 0 then
    return
  end

  table.insert(button_rows, {})
  local current_row = {}
  for i = 1, #prompt_buttons do
    table.insert(current_row, prompt_buttons[i])
    if #current_row == 3 then
      table.insert(button_rows, current_row)
      current_row = {}
    end
  end
  if #current_row > 0 then
    table.insert(button_rows, current_row)
  end
end

---Build the prompt-grid buttons; Quick Note is owned by the first row.
---@param sorted_prompts table[] Prompt entries from _getPromptCatalog
---@param on_prompt function Called with the prompt entry on tap
---@param on_hold function|nil Called with the prompt entry on long-press
---@return table[] prompt_buttons
local function buildPromptButtons(sorted_prompts, on_prompt, on_hold)
  local prompt_buttons = {}
  for i, tab in ipairs(sorted_prompts) do
    if tab.idx ~= "quick_note" then
      local button = {
        text = tab.text,
        callback = function()
          on_prompt(tab)
        end,
      }
      if on_hold then
        button.hold_callback = function()
          on_hold(tab)
        end
      end
      table.insert(prompt_buttons, button)
    end
  end
  return prompt_buttons
end

local function appendBookTextPrompt(assistant, question, controls)
  if not controls.book_text or not controls.book_text.checked then
    return question
  end
  local use_chapter = controls.chapter and controls.chapter.checked
  return question .. buildBookTextPrompt(use_chapter, extractContextText(assistant, use_chapter))
end

---Copy the typed question when the clipboard option is enabled.
---@param question string
---@param enabled boolean|nil
local function copyQuestionToClipboard(question, enabled)
  if enabled and question ~= "" and Device:hasClipboard() then
    Device.input.setClipboardText(question)
  end
end

-- main dialog class
---@class AssistantDialog
---@field assistant any
local AssistantDialog = {
  assistant = nil,
  querier = nil,
  input_dialog = nil,
}
AssistantDialog.__index = AssistantDialog

function AssistantDialog:new(assistant)
  local self = setmetatable({}, AssistantDialog)
  self.assistant = assistant
  self.querier = assistant.querier
  return self
end

function AssistantDialog:_close()
  if self.input_dialog then
    UIManager:close(self.input_dialog)
    self.input_dialog = nil
  end
end

function AssistantDialog:_getPromptCatalog(include_stubs)
  local merged_prompts = Prompts.getMergedPrompts(
      self.assistant.config:getFeature("prompts")) or {}
  local sorted_prompts = Prompts.getSortedPrompts(merged_prompts, function(prompt)
    if prompt.visible == false then
      return false
    end
    return include_stubs or (prompt.order or 1000) >= 0
  end, Prompts.isWebSearchEnabled(self.assistant.settings)) or {}
  return sorted_prompts, merged_prompts
end

function AssistantDialog:_formatUserPrompt(user_prompt, highlightedText, user_input)
  local book = self:_getBookContext()
  
  -- Handle case where no text is highlighted (gesture-triggered)
  local text_to_use = highlightedText and highlightedText ~= "" and highlightedText or ""
  local language = self.assistant.settings:readSetting("response_language") or self.assistant.ui_language
  
  -- Resolve live page number / total pages (mirrors DocUtils.getPageInfo internals)
  local function resolve_page()
    local ui = self.assistant.ui
    if not ui or not ui.highlight or not ui.highlight.selected_text
        or not ui.highlight.selected_text.pos0 then
      return nil, nil
    end
    local pos0 = ui.highlight.selected_text.pos0
    local page_number
    if ui.paging then
      page_number = pos0.page
    else
      page_number = ui.document:getPageFromXPointer(pos0)
    end
    local total_pages = ui.document.info.number_of_pages
    return page_number, total_pages
  end

  -- Calculate progress if placeholder is present
  local formatted_progress = nil
  if user_prompt:find("{progress}", 1, true) then
    local page_number, total_pages = resolve_page()
    if page_number and total_pages and total_pages ~= 0 then
      local pct = math.floor(page_number / total_pages * 100 + 0.5)
      formatted_progress = string.format("%.2f", pct)
    else
      local success, doc_settings = pcall(function()
        return require("docsettings"):open(self.assistant.ui.document.file)
      end)
      if success and doc_settings then
        local percent_finished = doc_settings:readSetting("percent_finished") or 0
        formatted_progress = string.format("%.2f", percent_finished * 100)
      end
    end
  end

  -- Calculate chapter if placeholder is present
  local formatted_chapter = nil
  if user_prompt:find("{chapter}", 1, true) then
    local chapter_title = ""
    local page_number = resolve_page()
    local ui = self.assistant.ui
    if page_number and ui and ui.toc then
      chapter_title = ui.toc:getTocTitleByPage(page_number) or ""
    end
    formatted_chapter = chapter_title
  end

  -- Add user input if placeholder is not present
  if user_input and user_input ~= "" and not user_prompt:find("{user_input}", 1, true) then
    user_prompt = user_prompt.."\n\n[Additional user input]: \n"..user_input
  end

  -- replace placeholders in the user prompt
  return user_prompt:gsub("{([%w%_]+)}", {
    title = book.title or "title unavailable",
    author = book.author or "author unavailable",
    language = language,
    highlight = text_to_use,
    user_input = user_input,
    progress = formatted_progress,
    chapter = formatted_chapter,
    koreader_version = Prompts.getKoreaderVersion(),
  })

end

function AssistantDialog:_createResultText(message_history, previous_text, title)
  local opts = {
    title = title,
    settings = self.assistant.settings,
    default_config = Prompts.assistant_prompts.default,
  }

  if not previous_text then
    return Conversation.Renderer.render(message_history, opts)
  end

  return previous_text .. Conversation.Renderer.render_increment(message_history, opts)
end

-- Helper function to create and show ResultViewer
---@param highlightedText string|nil Text selected when the viewer was opened
---@param message_history table[] Conversation history passed to the viewer
---@param title string|nil Display title for the viewer
---@param include_book_context_for_followup boolean|nil Whether free follow-ups need a fresh book context
function AssistantDialog:_showResultViewer(highlightedText, message_history, title, include_book_context_for_followup)
  include_book_context_for_followup = include_book_context_for_followup ~= false
  local result_text = self:_createResultText(message_history, nil, title)
  
  local result_viewer 
  result_viewer = ResultViewer:new {
    title = title,
    text = result_text,
    assistant = self.assistant,
    ui = self.assistant.ui,
    -- Show Add Note button only when invoked with highlighted text
    is_show_addnote = (highlightedText ~= nil and highlightedText ~= ""),
    onAskAnother = function(viewer, simple_mode)
      self:askAnotherQuestion(viewer, simple_mode)
    end,
    onSubmit = function(viewer, user_question, use_websearch) -- callback for user follow-up
      local current_highlight = viewer.highlighted_text or highlightedText
      local viewer_title = ""

      if type(user_question) == "string" then
        self:_runFreeQuestion{
          message_history = message_history,
          highlighted_text = current_highlight,
          question = user_question,
          web_search = use_websearch,
          include_book_context = include_book_context_for_followup,
          title = user_question,
          online_guard = true,
          on_success = function()
            viewer:update(self:_createResultText(message_history, viewer.text, viewer_title))
            if viewer.scroll_text_w then
              viewer.scroll_text_w:resetScroll()
            end
          end,
        }
        return
      elseif type(user_question) == "table" then
        viewer_title = Prompts.getDisplayText(user_question.text or "Custom Prompt",
          user_question.use_websearch or false,
          Prompts.isWebSearchEnabled(self.assistant.settings))
        if include_book_context_for_followup
            and user_question.use_book_context == true
            and self.assistant.settings:readSetting("prepend_book_metadata", true) then
          table.insert(message_history, self:_buildBookContextMessage(current_highlight))
        end

        local user_content = self:_formatUserPrompt(
          user_question.user_prompt, current_highlight, user_question.user_input or "")
        local user_message, show_suggestions = Conversation.build_prompt_turn{
          settings = self.assistant.settings,
          prompt_config = user_question,
          content = user_content,
          user_input = user_question.user_input,
          prompt_title = viewer_title,
          highlight_text = current_highlight,
        }
        table.insert(message_history, user_message)

        NetUtils.runWhenOnlineFast(function()
          Trapper:wrap(function()
            local _, err = self:_queryAndAppend{
              message_history = message_history,
              title = viewer_title,
              options = {
                use_websearch = user_question.use_websearch
                    and self.assistant.settings:readSetting("use_websearch", "none") or "none",
              },
              show_suggestions = show_suggestions,
            }
            if err then
              return
            end

            viewer:update(self:_createResultText(message_history, viewer.text, viewer_title))
            if viewer.scroll_text_w then
              viewer.scroll_text_w:resetScroll()
            end
          end)
        end)
      end
      end,
    highlighted_text = highlightedText,
    -- Re-assemble the whole transcript from the (in-place grown) history so a
    -- display switch in the viewer's menu can hide what it just turned off.
    rebuild_text = function()
      return self:_createResultText(message_history, nil, title)
    end,
    default_hold_callback = function () result_viewer:HoldClose() end
  }
  
  UIManager:show(result_viewer)
end


function AssistantDialog:_buildBookContextMessage(highlighted_text)
  local book = self:_getBookContext()
  local head
  if highlighted_text and highlighted_text ~= "" then
    head = string.format([[I'm reading something %s.
I have a question about the following highlighted text: ```%s```.
If the question is not clear enough, analyze the highlighted text.]],
      DocUtils.describeBook(book), highlighted_text)
  elseif book.title or book.author or book.display_title then
    head = string.format([[I'm reading something %s.
I have a question about this book.]], DocUtils.describeBook(book))
  else
    head = "You are the built-in AI assistant in KOReader. No book context is available for this question."
  end

  -- Append segments into a string buffer: avoids repeated `content = content ..`
  -- intermediate string objects.
  local buf = strbuf.new()
  buf:put(head)

  local page_info = DocUtils.getPageInfo(self.assistant.ui)
  if page_info and page_info ~= "" then
    buf:put("\n\n", string.format("My current reading position is:%s.", page_info))
  end

  if self.assistant.settings:readSetting("prepend_book_metadata", true) then
    local book_context = BookTools.capture(self.assistant)
    if book_context then
      local local_metadata = BookTools.getLocalBookMetadataContext(book_context, false, true)
      if local_metadata then
        buf:put("\n\n", local_metadata)
      end
    end
  end

  local include_page_text = self.assistant.settings:readSetting("include_page_text", false)
  local metadata_missing = not book.title and not book.author
  if metadata_missing and not self.assistant.settings:has("include_page_text") then
    include_page_text = true
  end
  if highlighted_text and highlighted_text ~= ""
      and include_page_text then
    local max_chars = self.assistant.config:getFeature("max_page_context_chars", 6000)
    local page_text = DocUtils.getPageRangeText(self.assistant.ui, 1, 1, max_chars)
    if page_text ~= "" then
      buf:put("\n\n", string.format(
        "Surrounding text from the book (for reference only - the task applies ONLY to the highlighted passage):\n```\n%s\n```",
        page_text))
    end
  end

  local msg = {
    role = "user",
    content = buf:get(),
  }
  ASUtils.set_attr(msg, "is_context", true)
  return msg
end

---@param request Conversation.QueryAndAppendRequest
---@return string|nil answer
---@return string|table|nil err
function AssistantDialog:_queryAndAppend(request)
  return Conversation.query_and_append(self.querier, request)
end

---@param message_history table[] Conversation history to extend
---@param highlightedText string|nil Current selected text
---@param user_question string User-entered question
---@param use_websearch boolean|nil Whether this follow-up requests web search
---@param include_book_context boolean|nil Whether to prepend fresh book context
function AssistantDialog:_prepareMessageHistoryForUserQuery(message_history, highlightedText, user_question,
    use_websearch, include_book_context)
  if include_book_context ~= false then
    local context = self:_buildBookContextMessage(highlightedText)
    table.insert(message_history, context)
  end

  -- inherit show_suggestions from last user message, fallback to default
  local inherited = nil
  for i = #message_history, 1, -1 do
    if message_history[i].role == "user" then
      local v = ASUtils.get_attr(message_history[i], "show_suggestions")
      if v ~= nil then inherited = v; break end
    end
  end
  local show_suggestions
  if inherited ~= nil then
    show_suggestions = inherited
  else
    show_suggestions = Prompts.isSuggestionsEnabled(self.assistant.settings, Prompts.assistant_prompts.default)
  end
  local question_message = {
    role = "user",
    content = user_question
  }
  ASUtils.set_attr(question_message, "use_websearch", use_websearch or false)
  ASUtils.set_attr(question_message, "show_suggestions", show_suggestions)
  table.insert(message_history, question_message)
  return question_message
end

---Read the typed question, validate it, copy it when enabled, and close the window.
---@param input_dialog table|nil InputDialog holding the typed text
---@param controls table Option controls from addQuestionOptionControls
---@param close function Callback that closes the window
---@return table|nil turn { raw, text, web_search }
function AssistantDialog:_takeQuestion(input_dialog, controls, close)
  local raw = input_dialog and input_dialog:getInputText() or ""
  if not raw or raw == "" then
    UIManager:show(InfoMessage:new{
      text = _("Enter a question before proceeding."),
      timeout = 3,
    })
    return nil
  end
  copyQuestionToClipboard(raw, controls.copy_to_clipboard.checked)
  local web_search = controls.web_search.checked
  close()
  return {
    raw = raw,
    text = appendBookTextPrompt(self.assistant, raw, controls),
    web_search = web_search,
  }
end

---Save the typed question as a quick note, closing the window first.
---@param question string
---@param highlighted_text string|nil Selection stored with the note
---@param copy_to_clipboard boolean|nil Copy the question before saving
---@param close function Callback that closes the window
function AssistantDialog:_saveQuickNote(question, highlighted_text, copy_to_clipboard, close)
  copyQuestionToClipboard(question, copy_to_clipboard)
  close()
  Trapper:wrap(function()
    if not self.assistant.quicknote then
      local QuickNote = require("dialogs/quicknote")
      self.assistant.quicknote = QuickNote:new(self.assistant)
    end
    self.assistant.quicknote:saveNote(question, highlighted_text)
  end)
end

---Append a free-question turn and run it through the shared query path.
---@param opts table
---  - message_history table[] History to extend
---  - highlighted_text string|nil Selection for context and bubble caption
---  - question string Question with any selected book text appended
---  - web_search boolean|nil Whether the ask window requested web search
---  - include_book_context boolean|nil Prepend fresh book context
---  - title string|nil Request title shown while streaming
---  - online_guard boolean|nil Wait for the network before querying
---  - on_success function|nil Called after the answer is appended
function AssistantDialog:_runFreeQuestion(opts)
  local user_message = self:_prepareMessageHistoryForUserQuery(
    opts.message_history, opts.highlighted_text, opts.question, opts.web_search,
    opts.include_book_context)

  local function query()
    Trapper:wrap(function()
      local _, err = self:_queryAndAppend{
        message_history = opts.message_history,
        title = opts.title,
        options = {
          use_websearch = opts.web_search
              and self.assistant.settings:readSetting("use_websearch", "none") or "none",
        },
        show_suggestions = ASUtils.get_attr(user_message, "show_suggestions"),
      }
      if err then
        return
      end
      if opts.on_success then
        opts.on_success()
      end
    end)
  end

  if opts.online_guard then
    NetUtils.runWhenOnlineFast(query)
  else
    query()
  end
end

---Build an ask InputDialog with the shared option controls; callers show it
---after storing the dialog reference.
---@param title string Dialog title
---@param input_hint string|nil Hint shown inside the input field
---@param buttons table[] Button rows
---@param opts table|nil Extra InputDialog fields and the close handler:
---  - description, text_height, width, height, title_bar_left_icon,
---    title_bar_left_icon_tap_callback, close_callback, dismiss_callback
---  - on_close function Callback for the title bar close button
---@return table input_dialog
---@return table question_controls
function AssistantDialog:_buildAskInput(title, input_hint, buttons, opts)
  opts = opts or {}
  local input_dialog = InputDialog:new{
    title = title,
    description = opts.description,
    input = "",
    input_hint = input_hint,
    input_type = "text",
    input_height = 6,
    allow_newline = true,
    input_multiline = true,
    text_height = opts.text_height,
    width = opts.width,
    height = opts.height,
    buttons = buttons,
    title_bar_left_icon = opts.title_bar_left_icon,
    title_bar_left_icon_tap_callback = opts.title_bar_left_icon_tap_callback,
    close_callback = opts.close_callback,
    dismiss_callback = opts.dismiss_callback,
  }
  local question_controls = addQuestionOptionControls(self.assistant, input_dialog)
  input_dialog.title_bar.close_callback = opts.on_close
  input_dialog.title_bar:init()
  return input_dialog, question_controls
end

function AssistantDialog:_getBookContext()
  local ui = self.assistant and self.assistant.ui
  local DocUtils = require("utils/doc")
  local meta = DocUtils.getBookMeta(ui, ui and ui.document and ui.document.file)
  return { title = meta.title, author = meta.authors, display_title = meta.display_title }
end

-- When clicked [Assistant] button in main select popup,
-- Or when activated from guesture (no text highlighted)
function AssistantDialog:showAskDialog(highlightedText)

  local is_highlighted = highlightedText and highlightedText ~= ""
  
  -- close any existing input dialog
  self:_close()

  -- Handle regular dialog (user input prompt, other buttons)
  local book = self:_getBookContext()
  local use_multi_general_notebooks =
      not self.assistant.ui.doc_settings and Notebook.isEnabled(self.assistant)
  local language = self.assistant.settings:readSetting("response_language") or self.assistant.ui_language
  local system_prompt = self.assistant.config:getFeature("system_prompt") or koutil.tableGetValue(Prompts, "assistant_prompts", "default", "system_prompt")
  if Prompts.isSuggestionsEnabled(self.assistant.settings, Prompts.assistant_prompts.default) then
    system_prompt = system_prompt .. Prompts.assistant_prompts.suggestions_prompt
  end
  system_prompt = Prompts.withResponseLanguage(system_prompt, language)

  local message_history = {{
    role = "system",
    content = system_prompt
  }}

  -- Create button rows (3 buttons per row)
  local button_rows = {}
  local prompt_buttons = {}
  local question_controls
  local function getNotebookButtonText()
    local notebooks = Notebook.list(self.assistant)
    if not notebooks or #notebooks == 0 then
      return _("AI Notes")
    end
    return T(_("AI Notes: %1"), Notebook.getActiveDisplayName(self.assistant, 18))
  end
  local sorted_prompts = {}
  if is_highlighted then
    sorted_prompts = self:_getPromptCatalog(true)
  end
  local first_row = {
    {
      text = _("Cancel"),
      id = "close",
      callback = function()
        self:_close()
      end
    },
  }

  local quick_note_tab
  if is_highlighted then
    for _, tab in ipairs(sorted_prompts) do
      if tab.idx == "quick_note" then
        quick_note_tab = tab
        break
      end
    end
  end
  if quick_note_tab then
    table.insert(first_row, {
      text = quick_note_tab.text,
      callback = function()
        local user_question = self.input_dialog and self.input_dialog:getInputText() or ""
        self:_saveQuickNote(user_question, highlightedText,
          question_controls.copy_to_clipboard.checked, function()
            self:_close()
          end)
      end,
      hold_callback = function()
        local menukey = string.format("assistant_%02d_%s", quick_note_tab.order, quick_note_tab.idx)
        local settingkey = "showOnMain_" .. menukey
        UIManager:show(ConfirmBox:new{
          text = TextUtils.bold_format(
            T(_("<b>%1:</b> %2\n\nAdd this button to the Highlight Menu?"), quick_note_tab.text, quick_note_tab.desc)
          ),
          ok_text = _("Add"),
          ok_callback = function()
            self.assistant:handleEvent(Event:new("AssistantSetButton", {order=quick_note_tab.order, idx=quick_note_tab.idx}, "add"))
            -- Close the stale menu, keeping the selection.
            self.assistant.ui.highlight:onClose(true)
          end,
        })
      end,
    })
  end

  if use_multi_general_notebooks then
    table.insert(first_row, {
      id = "general_notebook",
      text = getNotebookButtonText(),
      callback = function()
        -- Hide the keyboard while the picker is open, but keep the current
        -- question text in the existing InputDialog.
        if self.input_dialog then
          self.input_dialog:onCloseKeyboard()
        end

        Notebook.showPicker(self.assistant, {
          title = _("Select AI Note"),
          on_select = function()
            if not self.input_dialog then
              return
            end

            local button = self.input_dialog.button_table
                and self.input_dialog.button_table:getButtonById("general_notebook")
            if button then
              button:setText(
                getNotebookButtonText(),
                button.width
              )
              button:refresh()
            end

            UIManager:nextTick(function()
              if self.input_dialog then
                self.input_dialog:onShowKeyboard()
              end
            end)
          end,
        })
      end,
    })
  end

  table.insert(first_row, {
      text = _("Ask"),
      is_enter_default = true,
      callback = function()
        local turn = self:_takeQuestion(self.input_dialog, question_controls, function()
          self:_close()
        end)
        if not turn then
          return
        end
        self:_runFreeQuestion{
          message_history = message_history,
          highlighted_text = highlightedText,
          question = turn.text,
          web_search = turn.web_search,
          title = turn.raw,
          on_success = function()
            -- do not have a title to display user prompt
            local viewer_title = nil
            -- Free questions can start a new context, so keep the book prefix.
            self:_showResultViewer(highlightedText, message_history, viewer_title, true)
          end,
        }
      end
    })

  -- Only add additional buttons if there's highlighted text
  if is_highlighted then
    prompt_buttons = buildPromptButtons(sorted_prompts, function(tab)
      local user_question = self.input_dialog and self.input_dialog:getInputText() or ""
      copyQuestionToClipboard(user_question, question_controls.copy_to_clipboard.checked)
      self:_close()
      Trapper:wrap(function()
        if tab.order == -10 and tab.idx == "dictionary" then
          -- Special case for dictionary prompt
          local showDictionaryDialog = require("dialogs/dict")
          showDictionaryDialog(self.assistant, highlightedText)
        elseif tab.idx == "term_xray" then
          -- Special case for term_xray prompt - use dictionary dialog with enhanced context
          local showDictionaryDialog = require("dialogs/dict")
          showDictionaryDialog(self.assistant, highlightedText, nil, "term_xray")
        else
          user_question = appendBookTextPrompt(self.assistant, user_question, question_controls)
          self:runPrompt(highlightedText, tab.idx, user_question)
        end
      end)
    end, function(tab)
      local menukey = string.format("assistant_%02d_%s", tab.order, tab.idx)
      local settingkey = "showOnMain_" .. menukey
      UIManager:show(ConfirmBox:new{
        text = TextUtils.bold_format(
          T(_("<b>%1:</b> %2\n\nAdd this button to the Highlight Menu?"), tab.text, tab.desc)
        ),
        ok_text = _("Add"),
        ok_callback = function()
          self.assistant:handleEvent(Event:new("AssistantSetButton", {order=tab.order, idx=tab.idx}, "add"))
          -- Close the stale menu, keeping the selection.
          self.assistant.ui.highlight:onClose(true)
        end,
      })
    end)
  end
  
  table.insert(button_rows, first_row)
  appendPromptButtonRows(button_rows, prompt_buttons)

  -- Show the dialog with the button rows
  local dialog_hint
  local text_height
  local has_book_context = self.assistant.ui and self.assistant.ui.document
  text_height = math.floor( 5 * Screen:scaleBySize(20) ) -- about 5 lines of text
  if is_highlighted then
      dialog_hint = _("Ask a question about the highlighted text")
      text_height = math.floor( 3 * Screen:scaleBySize(20) ) -- highlighted dialog is complicated
  else
      if has_book_context then
          dialog_hint = TextUtils.bold_format(
              T(_("<b>Ask a question about this book:</b>\n%1"), book.title or book.author or book.display_title or "")
          )
      else
          dialog_hint = _("Ask a general question")
      end
  end
  local input_hint = is_highlighted and
      _("Type your question here...") or
      has_book_context and _("Ask anything about this book...")
      or _("Ask anything...")  
  
  self.input_dialog, question_controls = self:_buildAskInput(
    _("AI Assistant"), input_hint, button_rows, {
      description = dialog_hint,
      text_height = text_height,
      title_bar_left_icon = "appbar.settings",
      title_bar_left_icon_tap_callback = function()
        self.input_dialog:onCloseKeyboard()
        SettingsMenu.showProviderDialog(self.assistant)
      end,
      close_callback = function() self:_close() end,
      dismiss_callback = function() self:_close() end,
      on_close = function() self:_close() end,
    })
  UIManager:show(self.input_dialog)
end

function AssistantDialog:askAnotherQuestion(viewer, simple_mode)
  if viewer.input_dialog and viewer.input_dialog.dialog_open then
    return
  end

  local highlighted_text = viewer.highlighted_text
  local is_highlighted = highlighted_text and highlighted_text ~= "" and not simple_mode
  -- Stub prompts (Dictionary, Term X-Ray) belong to the first Ask dialog,
  -- which dispatches them to their own UI.
  local sorted_prompts, merged_prompts = self:_getPromptCatalog(false)

  local input_dialog
  local question_controls
  local button_rows = {}
  local first_row = {
    {
      text = _("Cancel"),
      id = "close",
      callback = function()
        if viewer.input_dialog then
          UIManager:close(viewer.input_dialog)
          viewer.input_dialog = nil
        end
      end,
    },
  }

  local quick_note_tab
  if is_highlighted then
    for i, tab in ipairs(sorted_prompts) do
      if tab.idx == "quick_note" then
        quick_note_tab = tab
        break
      end
    end
  end

  if quick_note_tab then
    table.insert(first_row, {
      text = quick_note_tab.text,
      callback = function()
        local question = input_dialog:getInputText() or ""
        self:_saveQuickNote(question, highlighted_text,
          question_controls.copy_to_clipboard.checked, function()
            UIManager:close(input_dialog)
            viewer.input_dialog = nil
          end)
      end,
    })
  end

  table.insert(first_row, {
    text = _("Ask"),
    is_enter_default = true,
    callback = function()
      local turn = self:_takeQuestion(input_dialog, question_controls, function()
        UIManager:close(input_dialog)
        viewer.input_dialog = nil
      end)
      if not turn then
        return
      end
      if viewer.onSubmit then
        viewer.onSubmit(viewer, turn.text, turn.web_search)
      end
    end,
  })
  table.insert(button_rows, first_row)

  local prompt_buttons = {}
  -- The follow-up grid needs a selection; without one only the first row shows.
  if is_highlighted then
    prompt_buttons = buildPromptButtons(sorted_prompts, function(tab)
      local question = input_dialog:getInputText() or ""
      copyQuestionToClipboard(question, question_controls.copy_to_clipboard.checked)
      UIManager:close(input_dialog)
      viewer.input_dialog = nil
      local prompt_config = koutil.tableDeepCopy(merged_prompts[tab.idx])
      prompt_config.user_input = appendBookTextPrompt(self.assistant, question, question_controls)
      if viewer.onSubmit then
        viewer.onSubmit(viewer, prompt_config)
      end
    end)
  end
  appendPromptButtonRows(button_rows, prompt_buttons)

  input_dialog, question_controls = self:_buildAskInput(
    _("Ask Another Question"), _("Type your question here"), button_rows, {
      text_height = math.floor(10 * Screen:scaleBySize(20)),
      width = Screen:getWidth() * 0.8,
      height = Screen:getHeight() * 0.4,
      on_close = function()
        if viewer.input_dialog then
          UIManager:close(viewer.input_dialog)
          viewer.input_dialog = nil
        end
      end,
    })
  viewer.input_dialog = input_dialog
  UIManager:show(input_dialog)
end

-- Process main select popup buttons
-- ( prompts from configuration )
--- Run a prompt against the current selection and show the answer.
---@param highlightedText string selection text; newlines are doubled
---       for the model's markdown input
---@param prompt_id string key from Prompts.getMergedPrompts
---@param user_input string|nil typed add-on text
---@param auto_annotate boolean|nil honor the Translate-as-Annotation
---       switch for this translate turn; only the built-in 'Translate'
---       override passes it
function AssistantDialog:runPrompt(highlightedText, prompt_id, user_input, auto_annotate)

  local user_prompts = self.assistant.config:getFeature("prompts")
  local prompt_config = Prompts.getMergedPrompts(user_prompts)[prompt_id]

  local raw_title = koutil.tableGetValue(prompt_config, "text") or prompt_id
  local title = Prompts.getDisplayText(raw_title,
    koutil.tableGetValue(prompt_config, "use_websearch") or false,
    Prompts.isWebSearchEnabled(self.assistant.settings))

  highlightedText = highlightedText:gsub("\n", "\n\n") -- ensure newlines are doubled (LLM presumes markdown input)

  local user_content = self:_formatUserPrompt(koutil.tableGetValue(prompt_config, "user_prompt"), highlightedText, user_input or "")
  local language = self.assistant.settings:readSetting("response_language") or self.assistant.ui_language
  local system_prompt = koutil.tableGetValue(prompt_config, "system_prompt") or koutil.tableGetValue(Prompts, "assistant_prompts", "default", "system_prompt")

  local show_suggestions = Prompts.isSuggestionsEnabled(self.assistant.settings, prompt_config)
  if show_suggestions then
    system_prompt = system_prompt .. Prompts.assistant_prompts.suggestions_prompt
  end
  system_prompt = Prompts.withResponseLanguage(system_prompt, language)

  local message_history = {{
    role = "system",
    content = system_prompt,
  }}

  if prompt_config.use_book_context == true
      and self.assistant.settings:readSetting("prepend_book_metadata", true) then
    table.insert(message_history, self:_buildBookContextMessage(highlightedText))
  end

  local user_message = Conversation.build_prompt_turn{
    settings = self.assistant.settings,
    prompt_config = prompt_config,
    content = user_content,
    user_input = user_input,
    prompt_title = title,
    highlight_text = highlightedText,
  }
  table.insert(message_history, user_message)
  
  local answer, err = self:_queryAndAppend{
    message_history = message_history,
    title = title or prompt_id,
    options = {
      use_websearch = prompt_config.use_websearch
          and self.assistant.settings:readSetting("use_websearch", "none") or "none",
    },
    show_suggestions = show_suggestions,
    append_answer = "if_present",
  }
  if err then
    return
  end

  if prompt_id == "flashcards" then
    local Flashcards = require("feature/flashcards")
    local preview_ok, preview_err = Flashcards.showPreview(self.assistant, answer)
    if not preview_ok then
      -- Keep the raw transcript: the model did not return usable card JSON.
      self:_showResultViewer(highlightedText, message_history, title, false)
      UIManager:show(InfoMessage:new{
        text = preview_err or TextUtils.bold_format(_("<b>Error:</b> No flashcards received")),
        icon = "notice-warning",
      })
    end
    return
  end

  if not message_history or #message_history < 1 then
    UIManager:show(InfoMessage:new{
        text = TextUtils.bold_format(_("<b>Error:</b> No response received")),
        icon = "notice-warning"
    })
    return
  end

  -- Translate as Annotation / Compact Mode: only the built-in 'Translate'
  -- override may show a compact overlay instead of opening the viewer;
  -- annotation save failures fall back to the viewer.
  if prompt_id == "translate"
      and auto_annotate
      and highlightedText ~= nil and highlightedText ~= "" then
    local compact = false
    local text
    if self.assistant.settings:readSetting("auto_annotate_translation", false) then
      local saved, note_text = Annotate.auto_save_translation(self.assistant.ui, message_history)
      if saved then text = note_text end
    elseif self.assistant.settings:readSetting("compact_translate_overlay", false) then
      text = Annotate.answer_text(message_history)
      compact = true
    end
    if text then
      local ui = self.assistant.ui
      -- The selection rects must be read before the highlight close clears
      -- them; the panel anchors itself above that spot.
      local boxes
      if ui and ui.highlight and ui.highlight.selected_text and ui.document then
        local sel = ui.highlight.selected_text
        boxes = ui.document:getScreenBoxesFromPositions(sel.pos0, sel.pos1, true)
      end
      local panel_options = {
        text = text,
        header = compact and _("Translation") or nil,
        boxes = boxes,
        assistant = self.assistant,
      }
      if compact then
        -- Compact mode stays until tapped; the annotation overlay keeps its
        -- self-dismiss timer.
        panel_options.timeout = false
      end
      UIManager:show(QuickTranslate.QuickTranslate:new(panel_options))
      -- The saved highlight is painted; drop the stale menu and the
      -- ephemeral selection the action was launched from.
      if ui and ui.highlight then
        ui.highlight:onClose()
      end
      return
    end
  end

  -- Built-in prompts already carry their book context; do not repeat it on follow-up.
  self:_showResultViewer(highlightedText, message_history, title, false)
end

return AssistantDialog
