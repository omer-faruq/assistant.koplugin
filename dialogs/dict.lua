local InputDialog = require("ui/widget/inputdialog")
local ResultViewer = require("dialogs/viewer")
local UIManager = require("ui/uimanager")
local Trapper = require("ui/trapper")
local InfoMessage = require("ui/widget/infomessage")
local _ = require("core/gettext")
local T = require("ffi/util").template
local Event = require("ui/event")
local koutil = require("util")
local ASUtils = require("utils/base")
local TextUtils = require("utils/text")
local DocUtils = require("utils/doc")
local NetUtils = require("utils/net")
local Conversation = require("core/conversation")
local Prompts = require("core/prompts")
local dict_prompts = Prompts.assistant_prompts.dict
local term_xray_prompts = Prompts.builtin_prompts.term_xray

-- Original book text immediately before/after the selected word for the
-- Dictionary excerpt. Returns "", "" when the selection API is unavailable.
local function extractSelectedWordContext(ui, highlightedText)
    local prev_context, next_context = "", ""
    if not (ui.highlight and ui.highlight.getSelectedWordContext) then
        return prev_context, next_context
    end

    -- Helper function to count words in a string.
    local function countWords(str)
        if not str or str == "" then return 0 end
        local _, count = string.gsub(str, "%S+", "")
        return count
    end

    local use_fallback_context = true
    -- Try to get the full sentence containing the word. If `getSelectedSentence()` doesn't exist,
    -- the code will gracefully use the fallback method.
    if ui.highlight.getSelectedSentence then
        local success, sentence = pcall(function() return ui.highlight:getSelectedSentence() end)
        if success and sentence then
            -- Find the selected word in the sentence to split it.
            local word_start, word_end = string.find(sentence, highlightedText, 1, true)
            if word_start then
                local prev_part = string.sub(sentence, 1, word_start - 1)
                local next_part = string.sub(sentence, word_end + 1)

                -- Check if the sentence context is too short on both sides.
                if countWords(prev_part) < 50 and countWords(next_part) < 50 then
                    -- The sentence is short, so we'll use the fallback to get more context.
                    use_fallback_context = true
                else
                    -- The sentence provides enough context, so we'll use it.
                    prev_context = prev_part
                    next_context = next_part
                    use_fallback_context = false
                end
            end
        end
    end

    -- Use the fallback method (word count) if we couldn't get a good sentence context.
    if use_fallback_context then
        local success, prev, next = pcall(function()
            return ui.highlight:getSelectedWordContext(50)
        end)
        if success then
            prev_context = prev or ""
            next_context = next or ""
        end
    end

    return prev_context, next_context
end

local function showDictionaryDialog(assistant, highlightedText, message_history, prompt_type)
    local Querier = assistant.querier
    local ui = assistant.ui

    -- The persisted selection is the source of truth; load_model below re-reads
    -- the record and re-syncs the handler when the querier is on another provider.
    local provider = assistant.config:getActiveProviderId()
    if not provider then
        UIManager:show(InfoMessage:new{ icon = "notice-warning",
            text = _("No active provider configured. Please add one in Settings.") })
        return
    end
    local ok, err = Querier:load_model(provider)
    if not ok then
        UIManager:show(InfoMessage:new{ icon = "notice-warning", text = err })
        return
    end

    -- Handle case where no text is highlighted (gesture-triggered)
    local input_dialog
    if not highlightedText or highlightedText == "" then
        -- Show a simple input dialog to ask for a word to look up
        input_dialog = InputDialog:new{
            title = _("AI Dictionary"),
            input_hint = _("Enter a word to look up..."),
            input_type = "text",
            buttons = {
                {
                    {
                        text = _("Cancel"),
                        callback = function()
                            UIManager:close(input_dialog)
                        end,
                    },
                    {
                        text = _("Look Up"),
                        is_enter_default = true,
                        callback = function()
                            local word = input_dialog:getInputText()
                            UIManager:close(input_dialog)
                            if word and word ~= "" then
                                -- Recursively call with the entered word
                                showDictionaryDialog(assistant, word, message_history, prompt_type)
                            end
                        end,
                    },
                }
            }
        }
        UIManager:show(input_dialog)
        input_dialog:onShowKeyboard()
        return
    end

    local message_history = message_history or {}
    local is_term_xray = prompt_type == "term_xray"
    local prompt_config = is_term_xray and term_xray_prompts or dict_prompts
    local show_suggestions = Prompts.isSuggestionsEnabled(assistant.settings, prompt_config)

    -- Set up system prompt based on prompt type
    if #message_history == 0 then
        local system_prompt
        if is_term_xray then
            system_prompt = term_xray_prompts.system_prompt
        else
            system_prompt = dict_prompts.system_prompt
        end
        if show_suggestions then
            system_prompt = system_prompt .. Prompts.assistant_prompts.suggestions_prompt
        end
        local language = assistant.settings:readSetting("response_language") or assistant.ui_language
        system_prompt = Prompts.withResponseLanguage(system_prompt, language)

        table.insert(message_history, {
            role = "system",
            content = system_prompt,
        })
    end

    -- Dictionary gets a local excerpt; Term X-Ray lets the model choose book
    -- passages through the authorized book tools.
    local dict_language = assistant.settings:readSetting("dict_language") or assistant.ui_language
    local prev_context, next_context = "", ""
    if not is_term_xray then
        prev_context, next_context = extractSelectedWordContext(ui, highlightedText)
    end

    -- Get book information (shared by both branches)
    local DocUtils = require("utils/doc")
    local meta = DocUtils.getBookMeta(ui, ui and ui.document and ui.document.file)
    local book_title = meta.title or "title unavailable"
    local book_author = meta.authors or "author unavailable"

    -- Choose the appropriate prompt and context based on prompt type
    local user_prompt, context_content, title
    if is_term_xray then
        user_prompt = term_xray_prompts.user_prompt
        context_content = ""
        title = Prompts.getDisplayText(_("Term X-Ray"),
            term_xray_prompts.use_websearch or false,
            Prompts.isWebSearchEnabled(assistant.settings))
        local user_message = {
            role = "user",
            content = string.gsub(user_prompt, "{([%w_]+)}", {
                language = dict_language,
                context = context_content,
                highlight = highlightedText,
                title = book_title,
                author = book_author,
                user_input = "",
                koreader_version = Prompts.getKoreaderVersion(),
            }),
        }
        if is_term_xray then
            -- Match preset turns in the main dialog: render the prompt title
            -- and selection in a user bubble, while keeping the full prompt
            -- content in history for the model.
            ASUtils.set_attr(user_message, "prompt_title", title)
            ASUtils.set_attr(user_message, "user_input", "")
            ASUtils.set_attr(user_message, "highlight_text", highlightedText)
        else
            -- Dictionary uses its excerpt header to represent the selection.
            ASUtils.set_attr(user_message, "is_context", true)
        end
        table.insert(message_history, user_message)
    else
        user_prompt = Prompts.build_dict_prompt(
            Prompts.resolveDictSections(assistant.settings),
            { concise = assistant.settings:readSetting("dict_concise", false) })
        context_content = prev_context .. highlightedText .. next_context
        title = _("Dictionary")
        local context_message = {
            role = "user",
            content = string.gsub(user_prompt, "{([%w_]+)}", {
                language = dict_language,
                context = context_content,
                word = TextUtils.strip_selection_punctuation(highlightedText),
                title = book_title,
                author = book_author,
                koreader_version = Prompts.getKoreaderVersion(),
            }),
        }
        ASUtils.set_attr(context_message, "is_context", true)
        table.insert(message_history, context_message)
    end

    -- Query the AI with the message history
    -- Dictionary does not set use_websearch on messages; the querier falls
    -- back to the global setting when no explicit override is given.
    local query_options = {
        use_book_tools = true,
        include_book_page_context = false,
        include_book_metadata_context = is_term_xray
            and assistant.settings:readSetting("prepend_book_metadata", true) or false,
        book_toc_up_to_current_position = is_term_xray,
    }
    local ret, err = Querier:query(message_history, title, query_options)
    if err ~= nil then
        assistant.querier:showError(err, message_history)
        return
    end

    Conversation.append_answer(message_history, ret, show_suggestions)

    local function createResultText(highlightedText)
        local header
        if not is_term_xray then
            -- Bound the inline excerpt so it cannot dominate the result panel.
            -- Escape raw book text because this is an HTML block.
            local prev_context_limited = TextUtils.clip_excerpt(prev_context, 100, "tail")
            local next_context_limited = TextUtils.clip_excerpt(next_context, 100, "head")
            header = T('<div class="dict-excerpt">... %1 <b>%2</b> %3 ...</div>\n\n',
                koutil.htmlEscape(prev_context_limited),
                koutil.htmlEscape(koutil.cleanupSelectedText(highlightedText)),
                koutil.htmlEscape(next_context_limited))
        end
        return Conversation.Renderer.render(message_history, {
            header = header,
            title = nil,
            settings = assistant.settings,
            default_config = prompt_config,
        })
    end

    local result = createResultText(highlightedText)
    local result_viewer

    local function submitTermXrayFollowup(viewer, user_question, use_websearch)
        if type(user_question) ~= "string" or user_question == "" then return end

        local followup_suggestions =
            Prompts.isSuggestionsEnabled(assistant.settings, prompt_config)
        local followup = {
            role = "user",
            content = user_question,
        }
        ASUtils.set_attr(followup, "use_websearch", use_websearch or false)
        ASUtils.set_attr(followup, "show_suggestions", followup_suggestions)
        table.insert(message_history, followup)

        NetUtils.runWhenOnlineFast(function()
            Trapper:wrap(function()
                local search_mode = "none"
                if use_websearch and Prompts.isWebSearchEnabled(assistant.settings) then
                    search_mode = assistant.settings:readSetting("use_websearch", "none")
                end
                local _, followup_err = Conversation.query_and_append(Querier, {
                    message_history = message_history,
                    title = title,
                    options = {
                        use_websearch = search_mode,
                        include_book_page_context = false,
                        include_book_metadata_context = is_term_xray
                            and assistant.settings:readSetting("prepend_book_metadata", true) or false,
                        book_toc_up_to_current_position = is_term_xray,
                    },
                    show_suggestions = followup_suggestions,
                })
                if followup_err then return end

                viewer:update(viewer.text .. Conversation.Renderer.render_increment(message_history, {
                    title = nil,
                    settings = assistant.settings,
                    default_config = prompt_config,
                }))
                if viewer.scroll_text_w then
                    viewer.scroll_text_w:resetScroll()
                end
            end)
        end)
    end

    -- Shared by the button and the auto-add path, so the WordLookedUp event
    -- is fired from exactly one place. `show_notification` gates the success
    -- ack only: the auto path adds silently, but a failure is always reported,
    -- since a silently skipped add would look like the switch is broken.
    local function add_word_to_vocabulary(show_notification)
        if not ui then return end
        local word = TextUtils.strip_selection_punctuation(highlightedText)
        if not word or word == "" then
            UIManager:show(InfoMessage:new{
                icon = "notice-warning",
                text = _("No word to add"),
                timeout = 2,
            })
            return
        end
        -- is_manual = true: the user opted in through our own switch, so the
        -- Vocabulary Builder's own "capture while reading" setting must not
        -- veto the add.
        ui:handleEvent(Event:new("WordLookedUp", word, book_title, true))
        if show_notification then
            UIManager:show(InfoMessage:new{
                text = _("Added to vocabulary builder"),
                timeout = 2,
            })
        end
    end

    local auto_add_vocab = assistant.settings:readSetting("dict_auto_add_vocab", false)

    -- The button is always offered: the auto-add fires a lookup for a word the
    -- Vocabulary Builder may already know, and its own dialog answers that, so
    -- pressing the button again is a real action and not a no-op.
    local extra_buttons = {
        {
            -- @translators Button text: adds the word to the Vocabulary Builder. Keep it short.
            text = _("Vocabulary Builder"),
            callback = function()
                add_word_to_vocabulary(true)
            end,
            hold_callback = function()
                UIManager:show(InfoMessage:new{
                    text = _("Saves the word to the vocabulary builder"),
                })
            end,
        },
    }

    result_viewer = ResultViewer:new {
        assistant = assistant,
        ui = ui,
        title = title,
        text = result,
        onSubmit = is_term_xray and submitTermXrayFollowup or nil,
        -- message_history is managed by the showDictionaryDialog closure,
        extra_buttons = extra_buttons,
        -- Re-assemble the result so a display switch in the viewer's menu can
        -- hide what it just turned off.
        rebuild_text = function()
            return createResultText(highlightedText)
        end,
        default_hold_callback = function ()
            result_viewer:HoldClose()
        end,
    }

    UIManager:show(result_viewer)

    -- Fired after the show so a Vocabulary Builder dialog for an
    -- already-known word stacks on top of the result window, not under it.
    if auto_add_vocab then
        add_word_to_vocabulary(false)
    end
end

return showDictionaryDialog
