local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local _ = require("core/gettext")
local T = require("ffi/util").template
local Trapper = require("ui/trapper")
local koutil = require("util")
local ResultViewer = require("dialogs/viewer")
local assistant_prompts = require("core/prompts").assistant_prompts
local Prompts = require("core/prompts")
local ASUtils = require("utils/base")
local TextUtils = require("utils/text")
local NetUtils = require("utils/net")
local json = require("rapidjson")
local strbuf = require("string.buffer")
local Conversation = require("core/conversation")

local function extractHighlightsNotesAndNotebook(assistant, include_notebook)
    local ui = assistant and assistant.ui
    local highlights_and_notes = ""
    if ui and ui.annotation and ui.annotation.annotations then
        local buf = strbuf.new()
        buf:reset()
        for _i, annotation in ipairs(ui.annotation.annotations) do
            if annotation.text and annotation.text ~= "" then
                buf:put("Highlight: ", annotation.text, "\n")
            end
            if annotation.note and annotation.note ~= "" then
                buf:put("Note: ", annotation.note, "\n")
            end
            if annotation.chapter then
                buf:put("Chapter: ", annotation.chapter, "\n")
            end
            if annotation.pageno then
                buf:put("Page: ", annotation.pageno, "\n")
            end
            buf:put("\n")
        end
        highlights_and_notes = buf:get()
    end

    local notebook_content = ""
    if include_notebook then
      pcall(function()
          local notebookfile = ui.bookinfo:getNotebookFile(ui.doc_settings)
          if notebookfile then
              local file = io.open(notebookfile, "r")
              if file then
                  local content = file:read("*all")
                  file:close()
                  local success, data = pcall(json.decode, content)
                  if success and data then
                      notebook_content = "Notebook Data:\n" .. json.encode(data)
                  else
                      notebook_content = "Notebook Content (raw):\n" .. content
                  end
              end
          end
      end)
    end

    local combined = highlights_and_notes
    if notebook_content ~= "" then
        if combined ~= "" then
            combined = combined .. "\n--- Notebook Content ---\n" .. notebook_content
        else
            combined = notebook_content
        end
    end

    local max_context_bytes = assistant.config:getFeature("max_text_length_for_analysis", 100000)
    if #combined > max_context_bytes then
        combined = TextUtils.truncateToTailUtf8Safe(combined, max_context_bytes)
    end

    return combined
end

local function showFeatureDialog(
    assistant, feature_type, title, author, progress_percent, message_history,
    notebook_path, local_book_description)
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

    local formatted_progress_percent = string.format("%.2f", progress_percent * 100)
    local feature_title, system_prompt, user_prompt_template, user_prompt_use_websearch, highlights_notes

    local language = assistant.settings:readSetting("response_language") or assistant.ui_language

    -- prompt config used for per-prompt show_suggestions decision
    local feature_prompt_config = nil
    local configured_book_text_budget = nil
    if type(feature_type) == "table" then
        -- Custom feature from configuration
        local custom_config = feature_type
        feature_title = custom_config.text or _("Custom Prompt")
        system_prompt = custom_config.system_prompt
        user_prompt_template = custom_config.user_prompt
        user_prompt_use_websearch = koutil.tableGetValue(custom_config, "use_websearch") or false
        feature_prompt_config = custom_config
        configured_book_text_budget = tonumber(custom_config.max_book_text_calls)

        -- Handle use flags
        highlights_notes = nil
        if custom_config.use_highlight_with_notebook and custom_config.use_highlight_with_notebook == true then
            highlights_notes = extractHighlightsNotesAndNotebook(assistant, true)
        elseif custom_config.use_highlight_without_notebook and custom_config.use_highlight_without_notebook == true then
            highlights_notes = extractHighlightsNotesAndNotebook(assistant, false)
        end
    else
        -- Original feature type handling
        -- Feature type configurations for easy extension
        local feature_configurations = {
            recap = {
                -- @translators Feature name, short for "recapitulation": a brief spoiler-free summary of what the reader has already read, to refresh memory. Keep consistent with "AI Recaps" / "AI Recap" elsewhere.
                title = _("Recap"),
                config_key = "recap_config",
                prompts_key = "recap"
            },
            xray = {
                title = _("X-Ray"),
                config_key = "xray_config",
                prompts_key = "xray"
            },
            book_info = {
                title = _("Book Information"),
                config_key = "book_info_config",
                prompts_key = "book_info"
            },
            annotations = {
                title = _("Highlight & Note Analysis"),
                config_key = "annotations_config",
                prompts_key = "annotations"
            },
            summary_using_annotations = {
                title = _("Summary Using Highlights & Notes"),
                config_key = "summary_using_annotations_config",
                prompts_key = "summary_using_annotations"
            }
        }
        
        -- Get feature configuration
        local feature_config = feature_configurations[feature_type]
        if not feature_config then
            UIManager:show(InfoMessage:new{
                icon = "notice-warning",
                text = TextUtils.bold_format(
                    T(_("<b>Unknown feature type:</b> %1"), tostring(feature_type))
                ),
            })
            return
        end
        
        feature_title = feature_config.title
        local config_key = feature_config.config_key
        local prompts_key = feature_config.prompts_key
        
        -- Get feature config with fallbacks
        local file_config = assistant.config:getFeature(config_key) or {}
        
        -- Prompts for feature (from config or prompts.lua)
        system_prompt = koutil.tableGetValue(file_config, "system_prompt")
            or koutil.tableGetValue(assistant_prompts, prompts_key, "system_prompt")

        user_prompt_template = koutil.tableGetValue(file_config, "user_prompt")
            or koutil.tableGetValue(assistant_prompts, prompts_key, "user_prompt")

        user_prompt_use_websearch = koutil.tableGetValue(file_config, "use_websearch")
            or koutil.tableGetValue(assistant_prompts, prompts_key, "use_websearch")

        highlights_notes = nil
        if feature_type == "annotations" then
          highlights_notes = extractHighlightsNotesAndNotebook(assistant, true)
        elseif feature_type == "summary_using_annotations" then
          highlights_notes = extractHighlightsNotesAndNotebook(assistant, false)
        end
        -- build effective prompt config for show_suggestions (file override > builtin)
        local builtin_cfg = assistant_prompts[prompts_key] or {}
        feature_prompt_config = {}
        for k, v in pairs(builtin_cfg) do
            feature_prompt_config[k] = v
        end
        if file_config.show_suggestions ~= nil then
            feature_prompt_config.show_suggestions = file_config.show_suggestions
        end
        if file_config.include_book_metadata_context ~= nil then
            feature_prompt_config.include_book_metadata_context =
                file_config.include_book_metadata_context
        end
        configured_book_text_budget = tonumber(file_config.max_book_text_calls)
    end

    local ws_enabled = Prompts.isWebSearchEnabled(assistant.settings)
    feature_title = Prompts.getDisplayText(feature_title, user_prompt_use_websearch or false, ws_enabled)
    local local_book_context_enabled =
        assistant.settings:readSetting("prepend_book_metadata", true)
    -- Book-level prompts seed metadata on the first call by default, so the
    -- model need not spend a tool round trip on get_book_metadata; an
    -- explicit include_book_metadata_context = false opts out. The global
    -- switch still gates the seed, except for book_info.
    local prompt_includes_book_metadata =
        Prompts.includeBookMetadataContext(feature_prompt_config, true)
    local include_local_book_context = feature_type == "book_info"
        or (prompt_includes_book_metadata and local_book_context_enabled)
    local book_toc_up_to_current_position = feature_type == "recap"
        or (type(feature_type) == "table" and prompt_includes_book_metadata)
    local book_tools_enabled = true
    if type(feature_type) == "table" then
        book_tools_enabled = Prompts.resolveBookTools(feature_type, true)
    end
    -- Cap payload-heavy book text retrieval per request (X-Ray used to
    -- read dozens of pages); a configured positive budget wins, X-Ray
    -- defaults to 8, other features stay uncapped unless configured.
    local max_book_text_calls = configured_book_text_budget
    if not (max_book_text_calls and max_book_text_calls > 0) then
        max_book_text_calls = feature_type == "xray" and 8 or nil
    end
    if max_book_text_calls then
        max_book_text_calls = math.floor(max_book_text_calls)
    end

    if Prompts.isSuggestionsEnabled(assistant.settings, feature_prompt_config) then
      system_prompt = system_prompt .. assistant_prompts.suggestions_prompt
    end
    system_prompt = Prompts.withBookToolsGuidance(system_prompt, book_tools_enabled)
    system_prompt = Prompts.withResponseLanguage(system_prompt, language)
    
    local local_book_description_prompt = ""
    if feature_type == "book_info" and not (ui and ui.document and ui.document.info)
        and type(local_book_description) == "string" then
        local ok_description, description = pcall(function()
            return koutil.htmlToPlainTextIfHtml(local_book_description)
        end)
        description = koutil.trim(ok_description and description or local_book_description)
        if description ~= "" then
            description = TextUtils.truncateToHeadUtf8Safe(description, 5000)
            local_book_description_prompt =
                "\n\n[LOCAL BOOK DESCRIPTION: Copied from the book's metadata; it may be publisher-written and is not an independent review. Paraphrase it and use it only as evidence about this book.]\n"
                .. description
        end
    end

    local highlights_notes_prompt = ""
    if highlights_notes and highlights_notes ~= "" then
        highlights_notes_prompt = string.format("\n\n[BOOK HIGHLIGHTS, NOTES AND NOTEBOOK CONTENT BEGIN]\n%s\n[BOOK HIGHLIGHTS, NOTES AND NOTEBOOK CONTENT END]", highlights_notes)
    end

    local message_history = message_history or {
        {
            role = "system",
            content = system_prompt,
        },
    }
    
    -- Format the user prompt with variables
    local user_content = user_prompt_template:gsub("{([%w_]+)}", {
      title = title or "title unavailable",
      author = author or "author unavailable",
      progress = formatted_progress_percent,
      language = language,
      koreader_version = Prompts.getKoreaderVersion()
    })

    user_content = user_content .. highlights_notes_prompt .. local_book_description_prompt
    
    local context_message = {
        role = "user",
        content = user_content,
    }
    ASUtils.set_attr(context_message, "use_websearch", user_prompt_use_websearch)
    ASUtils.set_attr(context_message, "prompt_title", feature_title)
    -- Only the labels are msgids; the percent rides on the value, since a
    -- "%" in a T template is a substitution escape.
    ASUtils.set_attr(context_message, "bubble_meta",
        T('<div class="user-bubble-meta"><p><b>%1</b>: %2</p><p><b>%3</b>: %4</p><p><b>%5</b>: %6</p></div>\n',
            _("Title"), title or _("Unknown Title"),
            _("Author"), author or _("Unknown Author"),
            _("Reading progress"), formatted_progress_percent .. "%"))
    ASUtils.set_attr(context_message, "show_suggestions", Prompts.isSuggestionsEnabled(assistant.settings, feature_prompt_config))
    table.insert(message_history, context_message)

    local function createResultText()
      return Conversation.Renderer.render(message_history, {
        title = nil,
        settings = assistant.settings,
        default_config = feature_prompt_config,
      })
    end

    local function prepareMessageHistoryForAdditionalQuestion(message_history, user_question, use_websearch)
      local context = {
        role = "user",
        content = user_question
      }
      ASUtils.set_attr(context, "use_websearch", use_websearch or false)
      ASUtils.set_attr(context, "show_suggestions", Prompts.isSuggestionsEnabled(assistant.settings, feature_prompt_config))
      table.insert(message_history, context)
    end

    local _, err = Conversation.query_and_append(Querier, {
        message_history = message_history,
        title = feature_title,
        options = {
            use_websearch = user_prompt_use_websearch and ws_enabled and Prompts.isWebSearchEnabled(assistant.settings)
                              and assistant.settings:readSetting("use_websearch", "none") or "none",
            include_book_metadata_context = include_local_book_context,
            book_toc_up_to_current_position = book_toc_up_to_current_position,
            use_book_tools = book_tools_enabled,
            max_book_text_calls = max_book_text_calls,
        },
        show_suggestions = Prompts.isSuggestionsEnabled(assistant.settings, feature_prompt_config),
    })
    if err then
      return
    end

    local result_viewer
    result_viewer = ResultViewer:new {
      assistant = assistant,
      ui = ui,
      title = feature_title,
      text = createResultText(),
      is_show_addnote = false,
      onAskAnother = function(viewer, simple_mode)
        assistant.assistant_dialog:askAnotherQuestion(viewer, simple_mode)
      end,
      notebook_path = notebook_path,
      onSubmit = function(viewer, user_question, use_websearch)
        local viewer_title = ""

        if type(user_question) == "string" then
          prepareMessageHistoryForAdditionalQuestion(message_history, user_question, use_websearch)
        elseif type(user_question) == "table" then
          viewer_title = user_question.text or "Custom Prompt"
          local raw_followup = user_question.user_prompt or user_question
          -- Expand {title}/{author}/{progress}/{language}/{user_input} so custom templates don't leak raw placeholders
          local expanded_followup = raw_followup:gsub("{([%w_]+)}", {
            title = title or "title unavailable",
            author = author or "author unavailable",
            progress = formatted_progress_percent,
            language = language,
            user_input = user_question.user_input or "",
            koreader_version = Prompts.getKoreaderVersion(),
          })
          local followup_user = Conversation.build_prompt_turn{
            settings = assistant.settings,
            prompt_config = user_question,
            suggestion_config = feature_prompt_config,
            content = expanded_followup,
            user_input = user_question.user_input,
            prompt_title = viewer_title,
          }
          table.insert(message_history, followup_user)
        end

        NetUtils.runWhenOnlineFast(function()
          Trapper:wrap(function()
            local _, err = Conversation.query_and_append(Querier, {
              message_history = message_history,
              title = viewer_title ~= "" and viewer_title or feature_title,
              options = {
                use_websearch = use_websearch and Prompts.isWebSearchEnabled(assistant.settings)
                                and assistant.settings:readSetting("use_websearch", "none") or "none",
                include_book_metadata_context = include_local_book_context,
                book_toc_up_to_current_position = book_toc_up_to_current_position,
                use_book_tools = book_tools_enabled,
                max_book_text_calls = max_book_text_calls,
              },
              show_suggestions = Prompts.isSuggestionsEnabled(assistant.settings, feature_prompt_config),
            })
            if err then
              return
            end

            viewer:update(viewer.text .. Conversation.Renderer.render_increment(message_history, {
                title = nil,
                settings = assistant.settings,
                default_config = feature_prompt_config,
            }))
            
            if viewer.scroll_text_w then
              viewer.scroll_text_w:resetScroll()
            end
          end)
        end)
      end,
      -- Re-assemble the transcript so a display switch in the viewer's menu
      -- can hide what it just turned off.
      rebuild_text = function()
        return createResultText()
      end,
      default_hold_callback = function ()
        result_viewer:HoldClose()
      end,
    }

    UIManager:show(result_viewer)
end

return showFeatureDialog
