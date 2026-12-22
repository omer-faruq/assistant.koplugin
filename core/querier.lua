--- Querier module for handling AI queries with dynamic provider loading
local _ = require("core/gettext")
local T = require("ffi/util").template
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox  = require("ui/widget/confirmbox")
local InputDialog = require("ui/widget/inputdialog")
local InputText = require("ui/widget/inputtext")
local TextWidget = require("ui/widget/textwidget")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local UIManager = require("ui/uimanager")
local Geom = require("ui/geometry")
local Font = require("ui/font")
local Size = require("ui/size")
local koutil = require("util")
local logger = require("logger")
local rapidjson = require('rapidjson')
local strbuf = require("string.buffer")
local ffi = require("ffi")
local ffiutil = require("ffi/util")
local Device = require("device")
local ASUtils = require("utils/base")
local BaseHandler = require("api_handlers.base")
local StreamDecoder = require("core/stream_decoder")
local TextUtils = require("utils/text")
local ToolExecutor = require("core/tool_executor")
local Conversation = require("core/conversation")
local BookTools = require("core/book_tools")
local Screen = Device.screen
local Prompts = require("core/prompts").assistant_prompts
local API_HANDLERS = {}
local MAX_TOOL_ROUNDS = 3

--- Build a merged view of canonical history + pending wire messages.
--- Used to pass tool loop intermediate state to handler:query without
--- committing it to the canonical history until the final answer arrives.
---@param message_history table[] Canonical history
---@param pending table[] Pending wire messages from QueryRun
---@return table[] Combined view for handler:query
local function merge_history_view(message_history, pending)
    local view = {}
    for i, msg in ipairs(message_history) do
        view[i] = msg
    end
    for i, msg in ipairs(pending) do
        view[#message_history + i] = msg
    end
    return view
end

local Querier = {
    assistant = nil, -- reference to the main assistant object
    settings = nil,
    handler = nil,
    handler_name = nil,
    provider_setting = nil,        -- setting of a single api config from provider_settings
    provider_name = nil,
    interrupt_stream = nil,      -- function to interrupt the stream query
    user_interrupted = false,  -- flag to indicate if the stream was interrupted
    show_reasoning = false,    -- per-stream snapshot of the Reasoning Text switch
}

--- Normalize tool call: merge arguments_parts into a single arguments string
--- @param tool_call table  { id, name, arguments_parts or arguments or args }
--- @return table normalized tool call
local function normalizeToolCall(tool_call)
    if tool_call.arguments_parts then
        -- OpenAI/Anthropic format: merge arguments_parts into arguments
        tool_call.arguments = tool_call.arguments_parts:get()
        tool_call.arguments_parts = nil
    end
    return tool_call
end

local function closeToolStatusDialog(self)
    local dialog = self.tool_status_dialog
    if not dialog then return end
    self.tool_status_dialog = nil
    UIManager:close(dialog)
end

function Querier:setToolStatus(label)
    local dialog = self.tool_status_dialog
    if not dialog or dialog.status_label == label then return end
    dialog:setStatus(label)
    if UIManager.forceRePaint then
        UIManager:forceRePaint()
    end
end

function Querier:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    -- init handlers names
    if next(API_HANDLERS) == nil then
        koutil.findFiles(o.assistant.path .. "/api_handlers", function (path, f, attr)
            if f == "base" then return end
            local h = f:gsub("%.lua$", "", 1)
            API_HANDLERS[h] = true
        end, false)
    end
    return o
end

function Querier:is_inited()
    return self.handler ~= nil
end

function Querier:is_handler(provider_name)
    if API_HANDLERS[provider_name] then return true end

    local handler_name = type(provider_name) == "string" and provider_name:match("^([^_]+)")
    return handler_name ~= nil
        and API_HANDLERS[BaseHandler.resolveHandlerName(handler_name)] == true
end

--- Check if a provider_key maps to a known handler, either via
--- prefix convention (file providers) or explicit handler field (UI providers).
--- Also accepts provider_setting table for direct handler check.
function Querier:is_valid_provider(provider_key, provider_setting)
    -- Check explicit handler field first (UI providers)
    if provider_setting and provider_setting.handler
        and API_HANDLERS[BaseHandler.resolveHandlerName(provider_setting.handler)] then
        return true
    end
    -- Fallback to prefix convention (file providers)
    return self:is_handler(provider_key)
end

--- Get a user-facing display label for the provider.
--- Prefers the provider's `display_name` when set (UI/file providers may
--- define one) and falls back to the provider_name (config key) otherwise.
--- @param provider_setting table|nil setting of the provider (defaults to self.provider_setting)
--- @param provider_name string|nil provider key (defaults to self.provider_name)
--- @return string|nil
function Querier:getProviderLabel(provider_setting, provider_name)
    provider_setting = provider_setting or self.provider_setting
    provider_name = provider_name or self.provider_name
    local display_name = ASUtils.json_default(provider_setting and provider_setting.display_name)
    if display_name and #display_name > 0 then
        return display_name
    end
    return provider_name
end

--- Model in effect for the loaded provider: the runtime override
--- (selected_model_<id>) wins over the provider record, mirroring
--- BaseHandler:SyncOptions.
--- @return string
function Querier:getEffectiveModel()
    local override = self.provider_name and self.settings
        and self.settings:readSetting("selected_model_" .. self.provider_name)
    if override and override ~= "" then return override end
    return koutil.tableGetValue(self, "provider_setting", "model") or ""
end

--- Snapshot the provider/model pair naming one query.
--- Read once per query: the loading toast, stream dialog and error box then
--- always name the provider/model the request was frozen with, even if the
--- shared handler singleton is updated mid-flight (the model picker writes
--- the singleton without refreshing the deep-copied provider_setting).
--- @return table identity { label: string, model: string }
function Querier:getRequestIdentity()
    return {
        label = self:getProviderLabel() or "?",
        model = self.handler and self.handler.model or "?",
    }
end

--- Load provider model for the Querier.
--- @param provider_name string
--- @param force boolean|nil Re-read and re-sync even when this provider is
---        already loaded (used after editing the active provider)
function Querier:load_model(provider_name, force)
    -- If the provider is already loaded and no refresh is requested, do nothing.
    if not force and provider_name == self.provider_name and self:is_inited() then
        return true
    end

    local provider_setting = self.assistant.config:getProvider(provider_name)
    if not provider_setting then
        local err = T(_("Provider settings not found for: %1. Please check your configuration.lua file."),
         provider_name)
        logger.warn("Querier initialization failed: " .. err)
        return false, err
    end

    -- Check for explicit handler field (UI providers have this)
    local handler_name = provider_setting.handler
    if not handler_name then
        -- Fallback: derive from provider key prefix (file providers, legacy)
        handler_name = string.match(provider_name, "^([^_]+)")
    end
    if not handler_name then
        local err = T(_("Handler not found for: %1. Please check your configuration.lua file."),
                self:getProviderLabel(provider_setting, provider_name))
        logger.warn("Querier initialization failed: " .. err)
        return false, err
    end
    -- Legacy standalone names resolve to the handler that implements them
    handler_name = BaseHandler.resolveHandlerName(handler_name)
    -- Verify handler is in API_HANDLERS
    if not API_HANDLERS[handler_name] then
        local err = T(_("Handler %1 not available for provider: %2"), handler_name,
                self:getProviderLabel(provider_setting, provider_name))
        logger.warn("Querier initialization failed: " .. err)
        return false, err
    end

    -- Load the handler based on the provider name
    local success, handler = pcall(function()
        return require("api_handlers." .. handler_name)
    end)
    if not success then
        local err = T(_("The handler for %1 was not found. Please ensure the handler exists in api_handlers directory."),
                handler_name)
        logger.warn("Querier initialization failed: " .. err)
        return false, err
    end

    self.handler = handler
    self.handler_name = handler_name

    -- Deep copy to avoid mutating CONFIGURATION
    self.provider_setting = koutil.tableDeepCopy(provider_setting)
    self.provider_name = provider_name

    -- register hook to the handler module
    self.handler:SyncOptions(self)

    -- Search credentials are read per-request via ToolExecutor.getSearchConfig
    -- inside Querier:query; no module-level mutable state to refresh here.
    return true
end

-- InputText class for showing streaming responses
-- ignores all input events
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

-- InputDialog with a live status row below the title bar. InputDialog has no
-- hook for an extra title-area row, so init() reserves the row's height through
-- the `_added_widgets` budget, then moves it from above the buttons to vgroup[2].
local StreamDialog = InputDialog:extend{}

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

--- Set the status row text. An unchanged label is a no-op.
--- @param label string
function StreamDialog:setStatus(label)
    if label == self.status_label then return end
    self.status_label = label
    if self._status_widget then
        self._status_widget:setText(label)
        -- Repaint only the row: a whole-dialog refresh per waiting-animation
        -- frame blocks the UI thread on e-ink and starves input polling.
        UIManager:setDirty(self, function() return "ui", self:getStatusRegion() end)
    end
end

function StreamDialog:init()
    -- Rebuild the row on every init (reinit() frees the previous widget tree).
    self._status_widget = TextWidget:new{
        text = self.status_label or "",
        face = Font:getFace("x_smallinfofont"),
        max_width = self.width - 2*Size.padding.large,
        truncate_with_ellipsis = true,
    }
    -- Indent to align with the title bar's description line (title_h_padding).
    self._status_row = HorizontalGroup:new{
        HorizontalSpan:new{ width = Size.padding.large },
        self._status_widget,
    }
    -- Budget the row through _added_widgets, then move it under the title bar.
    self._added_widgets = { self._status_row }
    InputDialog.init(self)
    -- Stash Provider/Model for reinit.
    if self.description then
        self._provider_subtitle = self.description
        self.description = nil
    end
    -- Provider/Model subtitle.
    local TitleBar = require("ui/widget/titlebar")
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

function Querier:showError(err, message_history)
    local dialog
    if self.user_interrupted then
        dialog = InfoMessage:new{ timeout = 3, text = err }
    else
        local identity = self.last_request_identity or self:getRequestIdentity()
        local provider = identity.label
        local model = identity.model
        local text = TextUtils.bold_format(
            T(_("<b>API Error</b>\n%1\n\n<b>Provider:</b> %2\n<b>Model:</b> %3\n\nTry another provider in the settings dialog."),
              err or _("Unknown error"), provider, model)
        )
        dialog = ConfirmBox:new{
            face = Font:getFace("xx_smallinfofont"),
            text = text,
            ok_text = _("Settings"),
            ok_callback = function() require("dialogs/settings_menu").showProviderDialog(self.assistant) end,
            cancel_text = _("Close"),
        }
        logger.dbg("API Error", tostring(err):sub(1, 200), "provider", self.provider_name or "?", "model", model, "message_history", type(message_history) == "table" and #message_history or 0)
    end
    UIManager:show(dialog)

    -- clear the text selection when plugin is called without a highlight or dict dialog
    if self.assistant.ui.highlight then
        if not (self.assistant.ui.highlight.highlight_dialog or self.assistant.ui.dictionary.dict_window) then
            self.assistant.ui.highlight:clear()
        end
    end
end


--- Create a bouncing period animation
-- Returns a table with animation frames and current frame index
local function createWaitingAnimation()
    local frames = { "◐  ", "◓  ", "◑  ", "◒  " }
    local currentIndex = 1

    return {
        getNextFrame = function()
            local frame = frames[currentIndex]
            currentIndex = currentIndex + 1
            if currentIndex > #frames then
                currentIndex = 1
            end
            return frame
        end,
        reset = function()
            currentIndex = 1
        end
    }
end

--- Update the stream dialog text while streaming.
-- With auto_scroll enabled we append the delta and let the view follow the
-- cursor to the bottom. When auto_scroll is disabled we bypass addChars
-- (which inserts at the cursor and triggers moveCursorToCharPos that pulls
-- the view to the end). Instead we manually append the delta to the end of
-- charlist, restore the user's charpos+top_line_num, then call initTextBox
-- so that scrollViewToCharPos gets the saved values and preserves the view.
-- Pure helper, kept as a local so it can be inlined in tests.
local function updateStreamText(streamDialog, delta, auto_scroll)
    if auto_scroll then
        -- auto_scroll=false path may have left charpos at a mid-text
        -- scroll position; force it to the end so addChars appends there
        local widget = streamDialog._input_widget
        widget.charpos = #widget.charlist + 1
        streamDialog:addTextToInput(delta)
    else
        local widget = streamDialog._input_widget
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

--- Collapse whitespace and cap a request label so it fits the dialog title bar.
--- Accepts numbers too (prompt indexes); nil/empty yields nil.
--- @param text string|number|nil
--- @return string|nil
local function formatRequestTitle(text)
    if text == nil then return nil end
    text = tostring(text)
    if text == "" then return nil end
    return TextUtils.truncateToHeadUtf8Safe(text:gsub("%s+", " "), 60)
end

--- Normalize a use_websearch option into the wire value. Exported for tests.
--- @param ws_opt any caller option (boolean/string/nil)
--- @param setting_value string configured global setting
--- @return string
function Querier.resolveWebSearchMode(ws_opt, setting_value)
    setting_value = (type(setting_value) == "string") and setting_value or "none"
    if ws_opt == false then
        return "none"
    elseif ws_opt == true then
        return setting_value
    elseif type(ws_opt) == "string" then
        return ws_opt
    elseif ws_opt == nil then
        return setting_value
    else
        return "none"
    end
end

function Querier:query(message_history, title, opts)
    if not self:is_inited() then
        return nil, _("Plugin is not configured.")
    end

    -- Handler modules are require-cached singletons shared across querier
    -- instances; re-assert this querier's options before freezing the request.
    self.handler:SyncOptions(self)

    opts = opts or {}
    local request_title = formatRequestTitle(title)

    -- query_option.use_websearch is a string ("none" or a search provider key).
    -- Explicit override (opts.use_websearch) wins; otherwise fall back to
    -- the global setting. The implicit "last message carries use_websearch"
    -- protocol is removed: callers must pass the mode explicitly.
    local user_setting_ws = Querier.resolveWebSearchMode(
        opts.use_websearch,
        self.settings:readSetting("use_websearch", "none"))
    local query_option = {
        use_stream_mode = opts.use_stream_mode or self.settings:readSetting("use_stream_mode", true),
        use_websearch   = user_setting_ws ~= "none" and user_setting_ws or "none",
        use_book_tools  = opts.use_book_tools == true,
        include_book_metadata_context = opts.include_book_metadata_context == true,
        include_book_synopsis_context = opts.include_book_synopsis_context == true,
        book_toc_up_to_current_position = opts.book_toc_up_to_current_position == true,
    }
    local include_book_page_context = opts.include_book_page_context ~= false

    local book_context = query_option.use_book_tools and BookTools.capture(self.assistant) or nil
    query_option.use_book_tools = book_context ~= nil
    local query_history = message_history
    if book_context then
        local request_context = BookTools.getRequestContext(
            book_context, include_book_page_context,
            query_option.include_book_metadata_context,
            query_option.include_book_synopsis_context,
            query_option.book_toc_up_to_current_position)
        local context_message = {
            role = "user",
            content = request_context.text,
        }
        ASUtils.set_attr(context_message, "is_context", true)
        if request_context.image then
            ASUtils.set_attr(context_message, "book_images", { request_context.image })
        end
        query_history = {}
        for i, message in ipairs(message_history) do
            query_history[i] = message
        end
        local insert_at = #query_history + 1
        for i = #query_history, 1, -1 do
            if query_history[i].role == "user" then
                insert_at = i
                break
            end
        end
        table.insert(query_history, insert_at, context_message)
    end

    -- Freeze the display pair once: every toast, dialog and error box of
    -- this query names it, so a mid-flight provider/model switch cannot
    -- desync what the user sees from what the frozen request carries.
    local request_identity = self:getRequestIdentity()
    self.last_request_identity = request_identity

    -- Request-level search credential snapshot: each query reads fresh
    -- credentials instead of mutating module-level ExtTools state.
    local search_config = ToolExecutor.getSearchConfig(self.assistant)

    local is_added_maximum_prompt = false

    -- Shared dispatcher for web search and read-only book tools.
    local function executeTools(tool_calls_array, tool_rounds)
        local err
        local tool_results = {}
        for i, tool_call in ipairs(tool_calls_array) do
            local tool_call_id, tool_name, args, extract_err =
                ToolExecutor.extractToolCall(tool_call)
            if not tool_call_id or not tool_name then
                err = extract_err
                logger.warn("executeTools", err)
                break
            end

            if query_option.use_stream_mode then
                self:setToolStatus(
                    ToolExecutor.getToolStatus(tool_name, args, book_context))
            end

            local result_text
            local images
            local search_keywords
            local tool_activity
            if tool_rounds+i <= MAX_TOOL_ROUNDS then
                if extract_err then
                    result_text = "Tool arguments are invalid: " .. tostring(extract_err)
                elseif tool_name == "assistant_web_search" then
                    if not ToolExecutor.IsExtSearch(query_option.use_websearch) then
                        result_text = "Web search is not enabled for this request."
                    else
                        search_keywords = args.keywords or args.query
                        if type(search_keywords) ~= "string" or search_keywords == "" then
                            result_text = "Search keywords are empty."
                        else
                            tool_activity = ToolExecutor.getToolActivity(
                                tool_name, args, book_context)
                            local search_ok, search_result = ToolExecutor.executeWebSearch(
                                search_keywords, query_option.use_websearch, self.handler,
                                tool_rounds+i, search_config)
                            if not search_ok then
                                err = search_result or "Web search failed."
                                if err ~= self.handler.CODE_CANCELLED then
                                    logger.warn("search err", err)
                                end
                                break
                            end
                            result_text = search_result
                        end
                    end
                elseif BookTools.isTool(tool_name) and query_option.use_book_tools then
                    tool_activity = ToolExecutor.getToolActivity(
                        tool_name, args, book_context)
                    local book_result = BookTools.execute(tool_name, args, book_context)
                    result_text = book_result.text
                    images = book_result.images
                    if not images and book_result.image then
                        images = { book_result.image }
                    end
                else
                    result_text = "This tool is not available in the current request."
                end
            else
                is_added_maximum_prompt = true
                result_text = Prompts.maximum_tool_use_prompt
            end

            table.insert(tool_results, {
                tool_name = tool_name,
                tool_activity = tool_activity,
                result = result_text or "",
                images = images,
                tool_call_id = tool_call_id,
            })
        end

        if not is_added_maximum_prompt and #tool_results > 0
            and tool_rounds + #tool_results >= MAX_TOOL_ROUNDS then
            local last_result = tool_results[#tool_results]
            last_result.result = last_result.result .. Prompts.maximum_tool_use_prompt
        end

        if err then
            return false, err
        end
        return true, tool_results
    end

    -- Shared staging for one tool-call round: build the raw assistant payload
    -- (stream path only; non-stream already has res.raw_assistant), run the
    -- search, build tool-result messages, and stage them in QueryRun.
    -- Returns ok, err, new_tool_rounds.
    local function stageToolRound(tool_calls_array, raw_assistant, content, tool_rounds, format, query_run)
        if raw_assistant == nil then
            local build_ok, built = ToolExecutor.buildRawAssistantForToolCall(tool_calls_array, format, content)
            if not build_ok then
                return false, built, tool_rounds
            end
            raw_assistant = built
        end

        local tools_ok, tool_results = executeTools(tool_calls_array, tool_rounds)
        if query_option.use_stream_mode and self.user_interrupted then
            return false, self.handler.CODE_CANCELLED, tool_rounds
        end
        if not tools_ok then
            return false, tool_results, tool_rounds
        end
        tool_rounds = tool_rounds + #tool_results

        local tool_msgs, build_err = ToolExecutor.buildToolResultMessages({
            raw_assistant  = raw_assistant,
            format         = format,
            tool_results   = tool_results,
        })
        if not tool_msgs then
            return false, build_err, tool_rounds
        end

        query_run:add_wire_messages(tool_msgs)
        return true, nil, tool_rounds
    end

    local res, err

    if query_option.use_stream_mode then
        -- ---------------------------------------------------------------
        -- STREAM PATH  — supports multi-turn tool-call loop
        --
        -- handler:query() returns a background function; showStremDialog
        -- drives processStream and returns:
        --   ok=true,  content=string,  nil            → plain text answer
        --   ok=true,  content=table,   tool_calls=[]  → LLM wants tool(s)
        --   ok=nil,   err=string,      err_struct=[]  → cancelled / error
        -- (on the error path the 3rd value is the structured error, on the
        --  tool-call path it is the tool_calls array — disambiguate by ok)
        -- ---------------------------------------------------------------
        local tool_rounds = 0
        local max_retries = self.handler:getMaxRetries()
        local retry_attempt = 0
        local query_run = Conversation.QueryRun:new()

        repeat
            local bg_fn
            local history_view = merge_history_view(query_history, query_run.wire_additions)
            bg_fn, err = self.handler:query(history_view, query_option)

            if type(bg_fn) ~= "function" then
                -- handler returned an error before even starting the stream
                res = nil
                logger.warn("bg_fn is not func", bg_fn, err)
                break
            end
            if tool_rounds > MAX_TOOL_ROUNDS*2 then
                res = nil
                err = _("Too many tool-call rounds; aborting.")
                break
            end

            local ok, content, third = self:showStremDialog(bg_fn, request_title, request_identity)
            if not ok then
                -- cancelled or stream error
                res = nil
                -- showStremDialog returns (nil, err, err_struct); the 3rd value
                -- is the structured error (code/resp_headers/raw_body).
                local err_struct = third
                -- Retryable 429: replay the exact same request (same messages/use_tool)
                -- after a cancellable wait. Intermediate 429s are not errors.
                if err_struct and tonumber(err_struct.code) == 429 and retry_attempt < max_retries then
                    local retry_info = self.handler:getRetryDelay(
                        err_struct.code, err_struct.resp_headers, err_struct.raw_body, retry_attempt + 1)
                    if retry_info.retryable then
                        local detail = self.handler:extractRetryDetail(err_struct.raw_body)
                        local finished = self.handler:sleepWithRetryInfo(
                            retry_info.delay, retry_attempt + 1, max_retries, detail)
                        if not finished then
                            err = self.handler.CODE_CANCELLED
                            break
                        end
                        retry_attempt = retry_attempt + 1
                        -- Fall through to the bottom of the repeat body with
                        -- res=nil/err=nil so the `until` test is false and the
                        -- loop re-invokes handler:query with the same args.
                        -- The success/tool-call handling below is in the `else`
                        -- branch and is NOT executed on a retry (Lua 5.1 has no
                        -- continue; the else block prevents the stale error
                        -- header from being mistaken for a plain-string answer).
                        err = nil
                    else
                        -- 429 present but explicitly non-retryable: final failure
                        err = content or _("Stream failed with no error message.")
                        if err ~= self.handler.CODE_CANCELLED then
                            logger.dbg("strem error", tostring(content):sub(1, 200), "code", type(third) == "table" and third.code or (third == nil and "nil" or tostring(third):sub(1, 50)))
                        end
                        break
                    end
                else
                    -- non-429 error, or 429 with retries exhausted: final failure
                    err = content or _("Stream failed with no error message.")
                    if err ~= self.handler.CODE_CANCELLED then
                        logger.dbg("strem error", tostring(content):sub(1, 200), "code", type(third) == "table" and third.code or (third == nil and "nil" or tostring(third):sub(1, 50)))
                    end
                    break
                end
            else
                -- Only when the stream dialog finished ok do we treat the
                -- content as a real answer or as tool calls.
                if type(content) == "string" then
                    -- Normal text answer — done
                    res = content
                    err = nil
                    break
                end

                -- Tool calls detected in stream (ok=true; 3rd value is the tool_calls array)
                local tool_calls_array = third
                if type(tool_calls_array) ~= "table" or #tool_calls_array == 0 then
                    res = nil
                    err = _("Stream ended with no content and no tool calls.")
                    break
                end

                -- Build tool result and append to history
                local format = ToolExecutor.getHandlerFormat(self.handler_name)
                local stage_ok, stage_err, new_tool_rounds = stageToolRound(tool_calls_array, nil, content, tool_rounds, format, query_run)
                if not stage_ok then
                    res = nil
                    err = stage_err
                    if err ~= self.handler.CODE_CANCELLED then
                        logger.warn("failed to stage tool round", tostring(stage_err):sub(1, 200), "tool_calls=#" .. #tool_calls_array)
                    end
                    query_run:rollback()
                    break
                end
                tool_rounds = new_tool_rounds

                -- query_option stays unchanged; loop will call handler:query again with augmented history
                res = nil
                err = nil
            end

        until type(res) == "string" or (err ~= nil)

        -- Commit tool messages on success; rollback on failure/cancel.
        if type(res) == "string" and err == nil then
            query_run:commit(message_history)
        else
            query_run:rollback()
        end

        if self.user_interrupted then
            closeToolStatusDialog(self)
            return nil, _("Request Cancelled by user.")
        end

    else
        -- ---------------------------------------------------------------
        -- NON-STREAM PATH  — may loop for tool calls
        -- ---------------------------------------------------------------
        local tool_notice = T("\n🌐 %1", ToolExecutor.ToolToText(query_option.use_websearch))
        -- Loading toast: fixed headline, request title line (blank without
        -- a title), provider/model line; websearch notice appended when on.
        local title_line = ""
        if request_title and request_title ~= "" then
            title_line = T("☺ %1", request_title)
        end
        local notify = TextUtils.bold_format(
            T("<b>%1</b>\n%2\n✦ %3/<b>%4</b>%5", _("Composing answer ..."),
                title_line, request_identity.label, request_identity.model,
                query_option.use_websearch ~= "none" and tool_notice or "")
        )
        local infomsg = InfoMessage:new{ icon = "book.opened", text = notify, face = Font:getFace("smallinfofont") }
        UIManager:show(infomsg)
        self.handler:setTrapWidget(infomsg)

        -- Tool-call loop: keep calling the LLM until it returns a string answer.
        -- Bounded to a small iteration count to prevent runaway loops.
        -- Tool messages are staged in a QueryRun and committed only when the
        -- final answer arrives; on failure they are rolled back so the
        -- canonical history is not polluted with half-complete tool exchanges.
        local tool_rounds = 0
        local query_run = Conversation.QueryRun:new()

        repeat
            local history_view = merge_history_view(query_history, query_run.wire_additions)
            res, err = self.handler:query(history_view, query_option)

            if type(res) == "table" and res.__is_tool_call then
                -- The LLM requested a tool call (web_search).
                if tool_rounds >= MAX_TOOL_ROUNDS*2 then -- the hard stop for MAX_TOOL_ROUNDS
                    res = nil
                    err = _("Too many tool-call rounds; aborting.")
                    break
                end

                -- Build tool result and stage in QueryRun
                local format = ToolExecutor.getHandlerFormat(self.handler_name)
                local stage_ok, stage_err, new_tool_rounds
                if tool_rounds < MAX_TOOL_ROUNDS then
                    stage_ok, stage_err, new_tool_rounds = stageToolRound(res.tool_calls, res.raw_assistant, nil, tool_rounds, format, query_run)
                else
                    stage_ok, stage_err, new_tool_rounds = false, _("Too many tool-call rounds; aborting."), tool_rounds
                end
                if not stage_ok then
                    res = nil
                    err = stage_err
                    if err ~= self.handler.CODE_CANCELLED then
                        logger.warn("failed to stage tool round", "res=" .. tostring(res):sub(1, 200), stage_err)
                    end
                    query_run:rollback()
                    break
                end
                tool_rounds = new_tool_rounds

                -- Refresh the loading indicator for the follow-up request
                UIManager:close(self.handler:resetTrapWidget())
                local follow_msg = InfoMessage:new{
                    icon = "book.opened",
                    face = Font:getFace("smallinfofont"),
                    text = TextUtils.bold_format(
                        T("<b>%1</b>\n✦ %2/<b>%3</b>", _("Composing answer ..."), request_identity.label, request_identity.model)
                    ),
                }
                UIManager:show(follow_msg)
                self.handler:setTrapWidget(follow_msg)

                res = nil  -- ensure loop continues
            end

        until type(res) == "string" or err ~= nil
        UIManager:close(self.handler:resetTrapWidget())

        -- Commit tool messages on success; rollback on failure/cancel.
        if type(res) == "string" and err == nil then
            query_run:commit(message_history)
        else
            query_run:rollback()
        end

        -- Fold inline <think> into the answer, keeping the reasoning fence
        -- only while Reasoning Text is on.
        if res ~= "" then
            res = TextUtils.strip_think_tags(res, nil,
                self.settings:readSetting("show_reasoning", false))
        end
    end

    if err == self.handler.CODE_CANCELLED then
        self.user_interrupted = true
        closeToolStatusDialog(self)
        return nil, _("Request cancelled by user.")
    end

    -- Final validation
    if type(res) ~= "string" or err ~= nil then
        closeToolStatusDialog(self)
        return nil, tostring(err)
    elseif #res == 0 then
        closeToolStatusDialog(self)
        return nil, _("No response received.") .. (err and tostring(err) or "")
    end
    return res
end
function Querier:showStremDialog(res, request_title, request_identity)

    closeToolStatusDialog(self)
    self.user_interrupted = false -- reset the stream interrupted flag
    self.stream_phase = nil       -- reset the status row to "waiting"
    local streamDialog
    local animation_task = nil -- Will be set during animation setup

    local function _closeStreamDialog()
        if animation_task then
            UIManager:unschedule(animation_task)
            animation_task = nil
        end
        if self.tool_status_dialog == streamDialog then
            self.tool_status_dialog = nil
            self.user_interrupted = true
        elseif self.interrupt_stream then
            self.interrupt_stream()
        end
        UIManager:close(streamDialog)
    end

    -- user may prefer smaller stream dialog on big screen device 
    local width, use_available_height, text_height, is_movable
    if self.settings:readSetting("large_stream_dialog", true) then
        width = Screen:getWidth() - 2*Size.margin.default
        text_height = nil
        use_available_height = true
        is_movable = false
    else
        width = Screen:getWidth() - Screen:scaleBySize(80) 
        text_height = math.floor(Screen:getHeight() * 0.35)
        use_available_height = false
        is_movable = true
    end

    local stream_mode_auto_scroll = self.settings:readSetting("stream_mode_auto_scroll", true)

    streamDialog = StreamDialog:new{
        title = request_title or _("AI is responding"),
        description = T("✦ %1/%2", request_identity.label, request_identity.model),
        inputtext_class = StreamText, -- use our custom InputText class
        input_face = Font:getFace("infofont", self.settings:readSetting("response_font_size") or 20),
        title_bar_left_icon = "appbar.settings",
        title_bar_left_icon_tap_callback = function ()
            require("dialogs/settings_menu").showProviderDialog(self.assistant)
        end,

        -- size parameters
        width = width, use_available_height = use_available_height, text_height = text_height, is_movable = is_movable,

        -- other behavior parameters
        readonly = true, fullscreen = false, 
        allow_newline = true, add_nav_bar = false, cursor_at_end = true, add_scroll_buttons = true,
        condensed = true, auto_para_direction = true,  scroll_by_pan = true, 
        buttons = {
            {
                {
                    text = "❌ " .. _("Stop"),
                    id = "close", -- id:close response to default cancel action (esc key ...)
                    callback = _closeStreamDialog,
                },
                {
                    text_func = function() return stream_mode_auto_scroll and "■ " .. _("Scroll") or "▶ " .. _("Scroll") end,
                    id = "auto_scroll",
                    callback = function()
                        stream_mode_auto_scroll = not stream_mode_auto_scroll
                        self.settings:toggle("stream_mode_auto_scroll")
                        local btn = streamDialog.button_table:getButtonById("auto_scroll")
                        btn:setText(btn.text_func(), btn.width)
                        streamDialog:refreshButtons()
                    end,
                },
            }
        }
    }

    --  adds a close button to the top right
    streamDialog.title_bar.close_callback = _closeStreamDialog
    streamDialog.title_bar:init()
    UIManager:show(streamDialog)

    -- Reflect self.stream_phase in the status row; defaults to "waiting".
    local last_status
    local function updateStatusRow()
        local phase = self.stream_phase or "waiting"
        if phase == last_status then return end
        last_status = phase
        streamDialog:setStatus(STREAM_STATUS_LABELS[phase])
    end
    updateStatusRow()

    -- Set up waiting animation. Each frame is a blocking screen refresh on
    -- e-ink, so tick slowly there and let the small status row carry the glyph:
    -- a full-area repaint every 0.4s can keep UIManager's task loop dirty
    -- forever on a slow display, and input polling (taps on Stop) then never
    -- runs until the stream ends.
    local animation = createWaitingAnimation()
    local first_content_received = false
    local animation_interval = Device:hasEinkScreen() and 1 or 0.4

    local function updateAnimation()
        if not first_content_received then
            streamDialog:setStatus(animation:getNextFrame() .. " " .. WAITING_TEXT)
            UIManager:scheduleIn(animation_interval, updateAnimation)
        end
    end
    streamDialog:setStatus(animation:getNextFrame() .. " " .. WAITING_TEXT)
    -- scheduleIn returns nothing; keep the function reference so unschedule can cancel it
    animation_task = updateAnimation
    UIManager:scheduleIn(animation_interval, animation_task)

    local pending_delta = strbuf.new()  -- delta since the last UI flush
    local flush_scheduled = false
    local reasoning_was_ended = false
    -- Text repaints are the slowest updates on e-ink: flushing less often keeps
    -- a finished repaint from immediately re-arming the next one (same
    -- dirty-loop starvation as the waiting animation).
    local flush_interval = Device:hasEinkScreen() and 1.5 or 0.5
    local function flush_to_ui()
        flush_scheduled = false
        local delta = pending_delta:get()
        if #delta == 0 then return end
        updateStreamText(streamDialog, delta, stream_mode_auto_scroll)
    end
    local ok, content, tool_calls_or_err, err_struct = pcall(self.processStream, self, res, function (content, buffer)
        updateStatusRow()
        if not first_content_received and content and #content > 0 then
            first_content_received = true
            if animation_task then
                UIManager:unschedule(animation_task)
                animation_task = nil
            end
        end
        if first_content_received then
            if self.reasoning_phase_ended and not reasoning_was_ended then
                reasoning_was_ended = true
                if flush_scheduled then
                    UIManager:unschedule(flush_to_ui)
                    flush_to_ui()
                end
                streamDialog._input_widget.charlist = {}
                streamDialog._input_widget.charpos = 1
                streamDialog._input_widget:initTextBox("", true)
            end
            pending_delta:put(content or "")
            if not flush_scheduled then
                flush_scheduled = true
                UIManager:scheduleIn(flush_interval, flush_to_ui)
            end
        end
    end)
    -- Cancel the waiting animation on every exit path (error, empty, tool-only, exception)
    if animation_task then
        UIManager:unschedule(animation_task)
        animation_task = nil
    end
    local err
    if flush_scheduled then
        UIManager:unschedule(flush_to_ui)
        flush_to_ui()
    end
    if not ok then
        -- pcall failure: content holds the Lua error, tool_calls_or_err is nil
        logger.warn("Error processing stream: " .. tostring(content):sub(1, 200))
        err = content
    elseif type(tool_calls_or_err) == "table" then
        -- processStream detected a tool call; tool_calls_or_err is the accumulated tool_call table
        self.tool_status_dialog = streamDialog
        return true, content, tool_calls_or_err  -- third value carries tool call data
    else
        -- Normal text response; tool_calls_or_err may be a trailing error string or nil
        err = tool_calls_or_err
    end
    UIManager:close(streamDialog)

    if self.user_interrupted then
        return nil, _("Request cancelled by user.")
    end
    if err then
        return nil, err:gsub("^[\n%s]*", ""), err_struct -- clean leading spaces and newlines
    end

    return true, content
end

--- func description: run the stream request in the background 
--  and process the response in realtime, output to the trunk callback
-- return the full response content when the stream ends
function Querier:processStream(bgQuery, trunk_callback)
    local pid, parent_read_fd = ffiutil.runInSubProcess(bgQuery, true) -- pipe: true

    if not pid then
        logger.warn("Failed to start background query process.")
        return nil, _("Failed to start subprocess for request")
    end

    local _coroutine = coroutine.running()  
  
    self.interrupt_stream = function()  
        coroutine.resume(_coroutine, false)  
    end  
  
    local tool_calls   -- set to the accumulated array when LLM issues tool calls
    local tool_call_acc = { current = {}, tools = {}, responses_pending = {}, responses_index = 0 }  -- persistent accumulator
    local non200_start -- byte offset in result_buffer when non-200 line was received
    local check_interval_sec = 0.125 -- loop check interval: 125ms  
    local chunksize = 1024 * 16 -- buffer size for reading data
    local completed = false   -- Flag to indicate if the reading is completed
    local partial_data = strbuf.new(chunksize) -- Buffer for incomplete line data
    local result_buffer = strbuf.new()  -- Buffer for storing results
    local reasoning_content_buffer = strbuf.new()  -- Buffer for storing reasoning content
    self.reasoning_phase_ended = false
    self.stream_phase = nil  -- "reasoning"/"answer" once content starts (drives the status row)
    -- One snapshot per stream, next to the other per-stream state: reading it
    -- per chunk would let a mid-stream toggle split the composing window's
    -- content (reasoning on screen, answer with the opposite rule).
    self.show_reasoning = self.settings:readSetting("show_reasoning", false)

    while true do  

        if completed then break end
  
        -- Schedule next check and yield control  
        local go_on_func = function() coroutine.resume(_coroutine, true) end  
        UIManager:scheduleIn(check_interval_sec, go_on_func)  
        local go_on = coroutine.yield()  -- Wait for the next check or user interruption
        if not go_on then -- User interruption  
            self.user_interrupted = true
            logger.info("User interrupted the stream processing")
            UIManager:unschedule(go_on_func)  
            break  
        end  

        local readsize = ffiutil.getNonBlockingReadSize(parent_read_fd) 
        if readsize > 0 then
            -- Reserve space inside partial_data directly, read into it, then commit
            local ptr, _ = partial_data:reserve(chunksize)
            local bytes_read = tonumber(ffi.C.read(parent_read_fd, ptr, chunksize))
            if bytes_read < 0 then
                local err = ffi.errno()
                logger.warn("readAllFromFD() error: " .. ffi.string(ffi.C.strerror(err)))
                break
            elseif bytes_read == 0 then -- EOF, no more data to read
                completed = true
                break
            else
                ---@cast bytes_read integer
                partial_data:commit(bytes_read)

                -- Process complete lines: serialize once, then split in a single pass.
                -- This avoids the O(n²) cost of calling tostring() per line; get()
                -- consumes the buffer in one shot and we manage the read position manually.
                local data = partial_data:get()
                local pos = 1
                while true do
                    local nl = data:find("\n", pos, true)  -- plain search, fast
                    if not nl then
                        -- No complete line yet; put back the incomplete remainder
                        if pos <= #data then
                            partial_data:put(data:sub(pos))
                        end
                        break
                    end

                    -- Extract the line; strip a trailing \r for CRLF endings
                    local line = data:sub(pos, nl - 1)
                    if line:sub(-1) == "\r" then line = line:sub(1, -2) end
                    pos = nl + 1

                    -- Check if this is an Server-Sent-Event (SSE) data line
                    if line:sub(1, 6) == "data: " then
                        -- Clean up the JSON string (remove "data:" prefix and trim whitespace)
                        local json_str = koutil.trim(line:sub(7))
                        if json_str == '[DONE]' then -- end of SSE stream
                            partial_data:put(data:sub(pos))  -- preserve remaining data
                            break
                        end

                        -- Safely parse the JSON
                        local ok, event = pcall(rapidjson.decode, json_str)
                        if ok and event then
                            local signal = self:processChunk(event, trunk_callback, result_buffer, reasoning_content_buffer, tool_call_acc)
                            if signal == "TOOLCALLS" then
                                -- Normalize tool calls: merge arguments_parts into arguments
                                tool_calls = {}
                                for _, tc in ipairs(tool_call_acc.tools) do
                                    table.insert(tool_calls, normalizeToolCall(tc))
                                end
                                partial_data:put(data:sub(pos))  -- preserve remaining data
                                break
                            end
                        else
                            logger.warn("Failed to parse JSON from SSE data:", tostring(json_str):sub(1, 200))
                        end
                    elseif line:sub(1, 7) == "event: " then
                        -- Ignore SSE event lines (from Anthropic)
                    elseif line:sub(1, 3) == "id:" then
                        -- ignore SSE event id
                    elseif line:sub(1, 1) == ":" then
                        -- SSE empty events, nothing to do
                    elseif line:sub(1, 1) == "{" then
                        -- If the line starts with '{', it might be a JSON object
                        local ok, j = pcall(rapidjson.decode, line)
                        if ok and j then
                            -- log the json
                            local err_message = self.handler:extractErrorMessage(j)
                            if err_message then
                                result_buffer:put(err_message)
                            elseif j.error then
                                result_buffer:put(tostring(j.error))
                            elseif type(j.detail) == "string" then
                                result_buffer:put(j.detail)
                            else
                                result_buffer:put(line)
                            end

                            if trunk_callback then
                                trunk_callback(line)  -- Output to trunk callback
                                logger.info("JSON object received:", tostring(line):sub(1, 200))
                            end
                        else
                            -- the json was breaked into lines, just log the raw line
                            result_buffer:put(line)  -- Add the raw line to the result
                        end
                    elseif line:sub(1, #(self.handler.PROTOCOL_NON_200)) == self.handler.PROTOCOL_NON_200 then
                        -- child writes a non-200 response; record the current buffer length as the
                        -- start offset so we can slice the error body precisely later
                        non200_start = #result_buffer
                        result_buffer:put(line:sub(#(self.handler.PROTOCOL_NON_200)+1))
                        partial_data:put(data:sub(pos))  -- preserve remaining data
                        break -- the request is done, no more data to read
                    else
                        if #koutil.trim(line) > 0 then
                            result_buffer:put(line)  -- Add the raw line to the result
                            -- logger.warn("Unrecognized line format:", line)
                        end
                    end
                end
            end
        elseif readsize == 0 then
            -- No data to read, check if subprocess is done
            completed = ffiutil.isSubProcessDone(pid)
        else
            -- Error reading from the file descriptor
            local err = ffi.errno()
            logger.warn("Error reading from parent_read_fd:", err, ffi.string(ffi.C.strerror(err)))
            break
        end
    end

    ffiutil.terminateSubProcess(pid) -- Terminate the subprocess when user interrupted 
    self.interrupt_stream = nil  -- Clear the interrupt function

    -- read loop ended, clean up subprocess
    local collect_interval_sec = 5 -- collect cancelled cmd every 5 second, no hurry
    local collect_and_clean
    collect_and_clean = function()
        if ffiutil.isSubProcessDone(pid) then
            if parent_read_fd then
                ffiutil.readAllFromFD(parent_read_fd) -- close it
            end
            logger.dbg("collected previously dismissed subprocess")
        else
            if parent_read_fd and ffiutil.getNonBlockingReadSize(parent_read_fd) ~= 0 then
                -- If subprocess started outputting to fd, read from it,
                -- so its write() stops blocking and subprocess can exit
                ffiutil.readAllFromFD(parent_read_fd)
                -- We closed our fd, don't try again to read or close it
                parent_read_fd = nil
            end
            -- reschedule to collect it
            UIManager:scheduleIn(collect_interval_sec, collect_and_clean)
            logger.dbg("previously dismissed subprocess not yet collectable")
        end
    end
    UIManager:scheduleIn(collect_interval_sec, collect_and_clean)

    local ret = koutil.trim(result_buffer:get())
    if non200_start then
        -- result_buffer contains [raw_body][err_struct JSON].
        local err_json = koutil.trim(ret:sub(non200_start + 1))
        local ok, err_struct = pcall(rapidjson.decode, err_json)
        if not ok or type(err_struct) ~= "table" then
            err_struct = {}
        end

        -- Prefer raw_body from err_struct when available.
        local raw_body
        if type(err_struct.raw_body) == "string" and #err_struct.raw_body > 0 then
            raw_body = err_struct.raw_body
        else
            raw_body = koutil.trim(ret:sub(1, non200_start))
        end

        local endpoint = err_struct.url or ""
        local code     = err_struct.code or ""
        local status   = err_struct.status or ""

        -- Each handler owns its wire format via handler:extractErrorMessage.
        local err_msg = self.handler:extractErrorMessage(raw_body)

        -- First line carries the "[NNN]" HTTP code (helper falls back to "[0]").
        local codeNum = tonumber(code) or tonumber(status:match("(%d%d%d)"))
        -- A non-numeric code is the socket-layer reason itself (e.g. "wantread"):
        -- keep it visible, otherwise it vanishes under the "[0]" prefix.
        local reason = status
        if reason == "" and type(code) == "string" and not tonumber(code) and code ~= "" then
            reason = code
        end
        local base = reason ~= "" and reason or endpoint
        if endpoint ~= "" and base ~= endpoint then
            base = base .. " (" .. endpoint .. ")"
        end

        local err_header = self.handler.prefixHttpCode(codeNum, base)
        if err_msg and #err_msg > 0 then
            err_header = T("%1\n\n<b>%2:</b>\n%3", err_header, _("Error Message"), err_msg)
        end
        -- Third return value carries the structured error (code/resp_headers/raw_body)
        -- so the caller can decide whether to retry a 429.
        return nil, err_header, err_struct
    end

    if tool_calls then
        local tc_content = {
            reasoning_key = tool_call_acc.reasoning_key, -- openai dialets
            signature = tool_call_acc.signature,         -- anthropic signatures
        }
        if #reasoning_content_buffer > 0 then
            tc_content.reasoning_content = reasoning_content_buffer:get()
        end
        if ret then
            tc_content.content = ret
        end
        return tc_content, tool_calls
    end

    -- Reasoning belongs to the answer only while Reasoning Text is on, so the
    -- stored history matches what the result window shows and no downstream
    -- step has to filter a fence out again. (Tool-call rounds keep their
    -- reasoning regardless: there it is protocol data, not display.)
    local structured = #reasoning_content_buffer > 0 and reasoning_content_buffer:get() or nil
    ret = TextUtils.strip_think_tags(ret, structured, self.show_reasoning)
    return ret, nil
end

--- processChunk: parse one SSE event and update the running buffers.
---
--- @param event              table   decoded JSON of one SSE chunk
--- @param trunk_callback     function|nil called with each new text fragment
--- @param result_buffer      string.buffer  accumulates final answer text
--- @param reasoning_content_buffer string.buffer  accumulates reasoning/thinking text
--- @param tool_call_acc      table   mutable state containing:
---                                   { current={id, name, arguments_parts[]}, tools=[] }
---                                   - current: the tool_call being accumulated in this chunk stream
---                                   - tools: array of completed tool_calls
---                                   caller must pre-init as { current={}, tools={} } before the first chunk.
--- @return string|nil  "TOOLCALLS" when the model has finished issuing a tool call,
---                     nil otherwise.
function Querier:processChunk(event, trunk_callback, result_buffer, reasoning_content_buffer, tool_call_acc)

    local reasoning_content, reasoning_key, result_content, stop_reason

    local choices    = event.choices
    local candidates = event.candidates
    local anthropic_type = event.type

    -- 1. OpenAI-compatible handles (openai / groq / openrouter / deepseek / mistral …)
    if choices then
        for _, choice in ipairs(choices) do
            stop_reason = ASUtils.json_default(choice.finish_reason)
            local cdelta = choice.delta
            if cdelta then
                -- Accumulate tool_calls deltas: arguments arrive in pieces across chunks.
                local tc_deltas = ASUtils.json_default(cdelta.tool_calls)
                if tc_deltas then

                    if tool_call_acc.current == nil then
                        tool_call_acc.current = {}
                    end

                    for _, tc in ipairs(tc_deltas) do

                        -- New tool_call encountered: if current has a different index, push it and start fresh
                        if tool_call_acc.current.index and tool_call_acc.current.index ~= tc.index then
                            table.insert(tool_call_acc.tools, tool_call_acc.current)
                            tool_call_acc.current = {}
                        end

                        local tc_idx = ASUtils.json_default(tc.index)
                        if not tool_call_acc.current.index and tc_idx then
                            tool_call_acc.current.index = tc_idx
                        end

                        local tc_id = ASUtils.json_default(tc.id)
                        if not tool_call_acc.current.id and tc_id then
                            tool_call_acc.current.id = tc_id
                        end

                        local fn = ASUtils.json_default(tc["function"])
                        if fn then
                            -- id / function name arrive only in the first delta for this call
                            local fn_name = ASUtils.json_default(fn.name)
                            if not tool_call_acc.current.name and fn_name then
                                tool_call_acc.current.name = fn_name
                            end

                            local fn_args = ASUtils.json_default(fn.arguments)
                            if fn_args then
                                if not tool_call_acc.current.arguments_parts then
                                    tool_call_acc.current.arguments_parts = strbuf.new()
                                end

                                tool_call_acc.current.arguments_parts:put(fn_args)
                            end
                        end
                    end
                    return nil
                end

                local _dec = StreamDecoder.decode_openai(event)
                result_content    = ASUtils.json_default(_dec.text, "")
                if not self.reasoning_key and _dec.reasoning_key then
                    self.reasoning_key = _dec.reasoning_key
                end
                if self.reasoning_key then
                    reasoning_key = self.reasoning_key
                end
                reasoning_content = ASUtils.json_default(_dec.reasoning, "")
            end

        end

    -- 2. Gemini handles
    elseif candidates then
        stop_reason = ASUtils.json_default(candidates[1].finishReason)
        local parts = koutil.tableGetValue(candidates, 1, "content", "parts") or {}
        for _, part in ipairs(parts) do
            -- Gemini delivers a complete functionCall object in a single part
            local fc = ASUtils.json_default(part.functionCall)
            if fc then
                -- Push current if any, then create new one for Gemini
                if tool_call_acc.current.id then
                    table.insert(tool_call_acc.tools, tool_call_acc.current)
                end
                tool_call_acc.current = {
                    id = ASUtils.json_default(fc.id) or ASUtils.json_default(fc.name) or "fc_0",
                    name = ASUtils.json_default(fc.name) or "assistant_web_search",
                    args = ASUtils.json_default(fc.args) or {}
                }
                stop_reason = "tool_calls"
            end

            local signature = ASUtils.json_default(part.thoughtSignature)
            if signature then
                tool_call_acc.signature = signature
            end
        end

        local _dec = StreamDecoder.decode_gemini(event)
        if type(_dec.text) == "string" then result_content = _dec.text end
        if type(_dec.reasoning) == "string" then reasoning_content = _dec.reasoning end

    -- 3. Anthropic handles
    elseif anthropic_type then
        if anthropic_type == "content_block_start" then
            local cb = ASUtils.json_default(event.content_block)
            if cb.type == "tool_use" then
                if not (tool_call_acc.current and tool_call_acc.current.id) then
                    tool_call_acc.current = { id = cb.id, name = cb.name, index = event.index }
                end
            end
            return
        elseif anthropic_type == "content_block_delta" then
            local delta = event.delta
            if delta.type == "text_delta" then
                local _dec = StreamDecoder.decode_anthropic(event)
                result_content    = ASUtils.json_default(_dec.text, "")
            elseif delta.type == "thinking_delta" then
                local _dec = StreamDecoder.decode_anthropic(event)
                reasoning_content = ASUtils.json_default(_dec.reasoning, "")
            elseif delta.type == "input_json_delta" then
                if not tool_call_acc.current.arguments_parts then
                    tool_call_acc.current.arguments_parts = strbuf.new()
                end
                tool_call_acc.current.arguments_parts:put(delta.partial_json)
                return
            elseif delta.type == "signature_delta" then
                tool_call_acc.signature = delta.signature
                return
            end
        elseif anthropic_type == "content_block_stop" then
            if tool_call_acc.current and tool_call_acc.current.index == event.index then
                table.insert(tool_call_acc.tools, tool_call_acc.current)
                tool_call_acc.current = nil
            end
            return
        elseif anthropic_type == "message_delta" then
            stop_reason = event.delta.stop_reason
        elseif anthropic_type == "message_stop" or
               anthropic_type == "message_start" or
               anthropic_type == "ping" then
            return
        end
    end

    -- 4. OpenAI Responses handles (native events, no longer transformed)
    if type(event.type) == "string" and event.type:find("^response%.") then
        local et = event.type
        if et == "response.output_text.delta" then
            result_content = event.delta or ""
        elseif et:find("^response%.reasoning") and event.delta then
            reasoning_content = event.delta
            if et == "response.reasoning_summary_text.delta" then
                reasoning_content = reasoning_content .. "\n"
            end
        elseif et == "response.output_item.added" then
            local item = event.item
            if type(item) == "table" and item.type == "function_call" then
                tool_call_acc.responses_pending[item.id] = {
                    id = item.id,
                    call_id = item.call_id,
                    name = item.name,
                    arguments = strbuf.new(),
                }
            end
            return
        elseif et == "response.function_call_arguments.delta" then
            local pending = tool_call_acc.responses_pending[event.item_id]
            if pending then
                pending.arguments:put(event.delta or "")
            end
            return
        elseif et == "response.function_call_arguments.done" then
            local pending = tool_call_acc.responses_pending[event.item_id]
            if pending then
                local args = event.arguments
                if type(args) ~= "string" then
                    args = pending.arguments:get()
                end
                local tc_index = tool_call_acc.responses_index or 0
                tool_call_acc.responses_index = tc_index + 1
                table.insert(tool_call_acc.tools, {
                    index = tc_index,
                    id = pending.call_id or pending.id,
                    name = pending.name,
                    arguments = args,
                })
                tool_call_acc.responses_pending[event.item_id] = nil
                stop_reason = "tool_calls"
            end
        elseif et == "response.completed" then
            return
        end
    end

    -- Flush text content to buffers / UI
    if type(result_content) == "string" and #result_content > 0 then
        if not self.reasoning_phase_ended and #reasoning_content_buffer > 0 then
            self.reasoning_phase_ended = true
        end
        self.stream_phase = "answer"
        result_buffer:put(result_content)
        if trunk_callback then trunk_callback(result_content, result_buffer) end
    elseif type(reasoning_content) == "string" and #reasoning_content > 0 then
        self.stream_phase = "reasoning"
        reasoning_content_buffer:put(reasoning_content)
        -- Streamed reasoning is display-only: with Reasoning Text off it stays
        -- in the buffer (tool-call payloads need it) and never reaches the UI,
        -- so the composing window shows the answer being written and nothing
        -- else. The trunk callback cannot tell the channels apart, so the gate
        -- belongs here, where the channel is known.
        if trunk_callback and self.show_reasoning then
            trunk_callback(reasoning_content, reasoning_content_buffer)
        end
    elseif type(stop_reason) == "string" then
        local prefix = stop_reason:sub(1, 3):lower()
        if prefix ~= "too" and              -- tool_call/tool_use
            prefix ~= "sto" and             -- stop
            prefix ~= "end" then            -- end_turn
            result_buffer:put(_("Stopped Reason: "))
            result_buffer:put(stop_reason) -- log the abnormal stop reason
        end

        -- Return TOOLCALLS signal if this chunk completed a tool call
        if prefix == "too" then
            if tool_call_acc.current and tool_call_acc.current.id then
                table.insert(tool_call_acc.tools, tool_call_acc.current)
            end
            if reasoning_key then
                tool_call_acc.reasoning_key = reasoning_key
            end
            return "TOOLCALLS"
        end
    end
    if not (result_content == nil or reasoning_content == nil or stop_reason == nil or
        choices == nil or candidates == nil or anthropic_type == nil) then
        logger.warn("Unexpected JSON:", select(2, pcall(rapidjson.encode, event)):sub(1, 200))
    end
end

return Querier
