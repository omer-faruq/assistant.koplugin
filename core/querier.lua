--- Querier module for handling AI queries with dynamic provider loading
local _ = require("core/gettext")
local T = require("ffi/util").template
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox  = require("ui/widget/confirmbox")
local StreamDialog = require("dialogs/stream_dialog")
local UIManager = require("ui/uimanager")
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
local SearchTools = require("core/search_tools")
local Screen = Device.screen
local Prompts = require("core/prompts").assistant_prompts
local API_HANDLERS = {}
local MAX_WEB_SEARCH_CALLS = 3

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
    tool_call_count = 0,       -- tool calls made in the current query turn
    _stream_active = false,    -- processStream is currently reading a live stream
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
    self.tool_status_dialog = nil
    self._stream_active = false
    if not dialog then return end
    UIManager:close(dialog)
end

function Querier:setToolStatus(label)
    local dialog = self.tool_status_dialog
    if not dialog then return end
    dialog:appendLine(label, self.settings:readSetting("stream_mode_auto_scroll", true))
    if UIManager.forceRePaint then
        UIManager:forceRePaint()
    end
end

--- Set the stream dialog status-row label (e.g. while connecting to an
--- MCP server before the first stream round starts).
function Querier:setStreamStatus(label)
    local dialog = self.tool_status_dialog
    if dialog and dialog.setStatus then
        dialog:setStatus(label)
    end
end

function Querier:setToolCallCount(count)
    local dialog = self.tool_status_dialog
    if dialog and dialog.setToolCallCount then
        dialog:setToolCallCount(count)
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
    self.tool_call_count = 0
    closeToolStatusDialog(self)
    -- Per-query flag: reset here, not only in showStremDialog, because the
    -- MCP-load gate below runs before any stream round and would otherwise
    -- abort this query with a previous query's cancellation.
    self.user_interrupted = false
    self._websearch_notice = nil

    -- Handler modules are require-cached singletons shared across querier
    -- instances; re-assert this querier's options before freezing the request.
    self.handler:SyncOptions(self)

    opts = opts or {}
    local request_title = formatRequestTitle(title)

    -- query_option.use_websearch is a string ("none" or a search provider key).
    -- Explicit override (opts.use_websearch) wins; otherwise fall back to
    -- the global setting. The implicit "last message carries use_websearch"
    -- protocol is removed: callers must pass the mode explicitly.
    local resolved_ws = Querier.resolveWebSearchMode(
        opts.use_websearch,
        self.settings:readSetting("use_websearch", "none"))
    if not SearchTools.isEnabledMode(resolved_ws) then
        resolved_ws = SearchTools.NONE
    end
    local query_option = {
        use_stream_mode = opts.use_stream_mode or self.settings:readSetting("use_stream_mode", true),
        use_websearch   = resolved_ws,
        use_book_tools  = opts.use_book_tools == true,
        include_book_metadata_context = opts.include_book_metadata_context == true,
        book_toc_up_to_current_position = opts.book_toc_up_to_current_position == true,
    }
    local max_book_text_calls = tonumber(opts.max_book_text_calls)
    query_option.max_book_text_calls = max_book_text_calls and max_book_text_calls > 0
        and math.floor(max_book_text_calls) or nil

    -- Capture when either tool use or the static metadata seed needs the
    -- document; tool availability itself stays as requested (and captured).
    local wants_book_context = query_option.use_book_tools
        or query_option.include_book_metadata_context
    local book_context = wants_book_context and BookTools.capture(self.assistant) or nil
    query_option.use_book_tools = query_option.use_book_tools and book_context ~= nil
    local query_history = message_history
    if book_context then
        local request_context = BookTools.getRequestContext(
            book_context,
            query_option.include_book_metadata_context,
            query_option.book_toc_up_to_current_position,
            query_option.use_book_tools)
        local context_message = {
            role = "user",
            content = request_context.text,
        }
        ASUtils.set_attr(context_message, "is_context", true)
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

    -- Non-stream tool-call log: one line per call in a string.buffer, kept
    -- for the whole turn (stream mode appends the same lines to its
    -- persistent dialog instead). Every tool call closes the previous
    -- InfoMessage and shows a fresh one rendering the full buffer, so
    -- earlier calls stay visible. Rendering peeks via tostring(buf) --
    -- get() would consume the buffer on the first show.
    local tool_call_log = strbuf.new()
    local function showToolCallLog()
        UIManager:close(self.handler:resetTrapWidget())
        local msg = InfoMessage:new{
            icon = "book.opened",
            face = Font:getFace("smallinfofont"),
            text = TextUtils.bold_format(
                T("<b>%1</b>\n✦ %2/<b>%3</b>\n%4", _("Composing answer ..."),
                    request_identity.label, request_identity.model,
                    tostring(tool_call_log):gsub("\n$", ""))),
        }
        UIManager:show(msg)
        self.handler:setTrapWidget(msg)
        return msg
    end
    local function appendToolCallLog(label)
        if not label or label == "" then return nil end
        tool_call_log:put(label, "\n")
        if query_option.use_stream_mode then return nil end
        return showToolCallLog()
    end

    -- Request-level MCP search session: resolve the selected server and load
    -- its tool list once per query (cached on the assistant across queries).
    -- The connection wait rides the surface the mode already owns: the
    -- stream dialog status row in stream mode (dialog created up front),
    -- or the first line of the tool-call log otherwise. A connection or
    -- tool-listing failure degrades to no search tools for this request
    -- instead of failing the answer; user cancellation still aborts.
    local mcp_session
    local mcp_log_seeded = false
    if ToolExecutor.IsMcpSearch(query_option.use_websearch) then
        mcp_session = ToolExecutor.getMcpSession(self.assistant, query_option.use_websearch)
        if not mcp_session then
            local notice = "🌐 " .. T(_("Web search unavailable: %1"), query_option.use_websearch)
            query_option.websearch_notice = notice
            self._websearch_notice = notice
            logger.warn("MCP search server not found:", query_option.use_websearch)
        else
            local connecting = "🌐 " .. T(_("Connecting to %1 ..."), mcp_session.label)
            local load_opts = { show_progress = false }
            local stream_dialog
            if mcp_session.from_cache then
                -- Tool list came from the persisted cache: no network wait
                -- happens, so no connecting surface is shown.
            elseif query_option.use_stream_mode then
                stream_dialog = self:_createStreamDialog(request_title, request_identity)
                self:setStreamStatus(connecting)
                load_opts.trap_widget = stream_dialog
            else
                load_opts.trap_widget = appendToolCallLog(connecting)
                mcp_log_seeded = load_opts.trap_widget ~= nil
            end
            local function showNotice(notice)
                query_option.websearch_notice = notice
                self._websearch_notice = notice
                if stream_dialog then
                    stream_dialog:appendLine(notice, stream_dialog.auto_scroll)
                    self._websearch_notice = nil
                elseif mcp_log_seeded then
                    appendToolCallLog(notice)
                end
            end
            local tools, load_err = ToolExecutor.loadMcpTools(mcp_session, load_opts)
            if query_option.use_stream_mode
                and (self.user_interrupted or load_err == ToolExecutor.CODE_CANCELLED) then
                closeToolStatusDialog(self)
                return nil, _("Request cancelled by user.")
            end
            if tools then
                query_option.mcp_tools = tools
                if #tools == 0 then
                    local notice = "🌐 " .. T(_("Web search unavailable: %1"), mcp_session.label)
                    showNotice(notice)
                    logger.warn("MCP server exposed no usable search tools:", mcp_session.label)
                end
            elseif load_err == ToolExecutor.CODE_CANCELLED then
                self.user_interrupted = true
                UIManager:close(self.handler:resetTrapWidget())
                return nil, _("Request cancelled by user.")
            else
                local notice = "🌐 " .. T(_("Web search unavailable: %1"), tostring(load_err))
                showNotice(notice)
                logger.warn("MCP tool discovery failed:", tostring(load_err))
            end
        end
    end

    -- Shared dispatcher for web search and read-only book tools.
    -- Only web-search calls consume the request limit; local book tools are
    -- always executed and never count toward it. All tool calls count toward
    -- the per-turn tool_call_count shown in the stream status row.
    local tool_call_count = 0
    local invalid_tool_rounds = 0
    local book_text_calls = 0

    local function executeTools(tool_calls_array, web_search_count)
        local err
        local tool_results = {}
        for index, tool_call in ipairs(tool_calls_array) do
            tool_call_count = tool_call_count + 1
            self.tool_call_count = tool_call_count
            if query_option.use_stream_mode then
                self:setToolCallCount(tool_call_count)
            end
            -- Malformed calls (missing id/name, undecodable arguments) do
            -- not abort the query: they fall through to the extract_err
            -- branch below and answer as an error tool result, so the
            -- model gets another round to correct itself -- the same
            -- recovery the 429 replay gives a failed request. Only an
            -- unbounded run of such rounds stops the loop (stageToolRound).
            local tool_call_id, tool_name, args, extract_err =
                ToolExecutor.extractToolCall(tool_call)
            if not tool_call_id then
                tool_call_id = "call_synthetic_raw_" .. index
            end

            local mcp_tool = nil
            if tool_name and mcp_session and mcp_session.tool_map then
                mcp_tool = mcp_session.tool_map[tool_name]
            end
            local tool_label =
                ToolExecutor.getToolActivity(tool_name, args, book_context,
                    query_option.use_websearch, mcp_tool)
                or ToolExecutor.getToolStatus(tool_name, args, book_context, mcp_tool)
            local tool_log_widget
            if query_option.use_stream_mode then
                self:setToolStatus(tool_label)
                -- The status row names the tool now running (a web search
                -- can block for seconds); repaint before executing so the
                -- row updates even when the tool call blocks the UI thread.
                -- The next stream round overwrites it with its phase label.
                if tool_name then
                    self:setStreamStatus(ToolExecutor.getToolStatus(
                        tool_name, args, book_context, mcp_tool))
                    if UIManager.forceRePaint then
                        UIManager:forceRePaint()
                    end
                end
            else
                tool_log_widget = appendToolCallLog(tool_label)
            end

            local result_text
            local images
            local tool_activity
            -- Every web-search attempt counts toward the quota, including
            -- malformed arguments and unknown tool names while an MCP session
            -- is active; authorized book tools never count.
            local is_book_tool = BookTools.isTool(tool_name) and query_option.use_book_tools
            local counts_toward_quota = mcp_tool ~= nil
                or (mcp_session ~= nil and not is_book_tool)
            if counts_toward_quota then
                web_search_count = web_search_count + 1
            end
            if extract_err then
                tool_activity = ToolExecutor.getToolActivity(
                    tool_name, args, book_context, query_option.use_websearch, mcp_tool)
                if counts_toward_quota and web_search_count > MAX_WEB_SEARCH_CALLS then
                    result_text = Prompts.maximum_tool_use_prompt
                else
                    result_text = "Tool arguments are invalid: " .. tostring(extract_err)
                        .. ". Retry with a valid tool name and JSON arguments matching its schema."
                    if counts_toward_quota and web_search_count >= MAX_WEB_SEARCH_CALLS then
                        result_text = result_text .. Prompts.maximum_tool_use_prompt
                    end
                end
            elseif mcp_tool then
                if web_search_count <= MAX_WEB_SEARCH_CALLS then
                    tool_activity = ToolExecutor.getToolActivity(
                        tool_name, args, book_context, query_option.use_websearch, mcp_tool)
                    local search_ok, search_result = ToolExecutor.executeMcpTool(
                        mcp_session, tool_name, args,
                        { show_progress = not query_option.use_stream_mode,
                          trap_widget = tool_log_widget })
                    if not search_ok then
                        local call_err = search_result or "Web search failed."
                        if call_err == self.handler.CODE_CANCELLED then
                            err = call_err
                            break
                        end
                        -- Transport/protocol failures degrade to a tool result
                        -- the model can react to, like tool-level isError
                        -- results; only user cancellation aborts the query.
                        logger.warn("search err", call_err)
                        result_text = "Web search tool failed: " .. tostring(call_err)
                    else
                        result_text = search_result
                    end
                    -- The tool call ran behind the log box shown for its own
                    -- call; put up a fresh one with the same cumulative buffer.
                    if tool_log_widget then
                        showToolCallLog()
                    end
                    if web_search_count >= MAX_WEB_SEARCH_CALLS then
                        result_text = result_text .. Prompts.maximum_tool_use_prompt
                    end
                else
                    result_text = Prompts.maximum_tool_use_prompt
                end
            elseif is_book_tool then
                tool_activity = ToolExecutor.getToolActivity(
                    tool_name, args, book_context, query_option.use_websearch)
                if BookTools.isTextTool(tool_name)
                    and query_option.max_book_text_calls
                    and book_text_calls >= query_option.max_book_text_calls then
                    -- Optional per-request budget for payload-heavy book
                    -- text (set by book-level features such as X-Ray):
                    -- degrade like the web-search quota instead of
                    -- letting the model read the whole book a chunk at
                    -- a time, and let it answer from gathered evidence.
                    result_text = "Book text budget exhausted for this request. "
                        .. "Do not call more text tools; answer now from the "
                        .. "evidence already gathered and note any gaps briefly."
                else
                    if BookTools.isTextTool(tool_name) then
                        book_text_calls = book_text_calls + 1
                    end
                    local book_result = BookTools.execute(tool_name, args, book_context)
                    result_text = book_result.text
                    images = book_result.images
                    if not images and book_result.image then
                        images = { book_result.image }
                    end
                end
            else
                if counts_toward_quota and web_search_count > MAX_WEB_SEARCH_CALLS then
                    result_text = Prompts.maximum_tool_use_prompt
                else
                    result_text = "This tool is not available in the current request."
                    if counts_toward_quota and web_search_count >= MAX_WEB_SEARCH_CALLS then
                        result_text = result_text .. Prompts.maximum_tool_use_prompt
                    end
                end
            end

            table.insert(tool_results, {
                tool_name = tool_name,
                tool_activity = tool_activity,
                result = result_text or "",
                images = images,
                tool_call_id = tool_call_id,
                invalid_args = extract_err and true or nil,
            })
        end

        if err then
            return false, err, web_search_count
        end
        return true, tool_results, web_search_count
    end

    -- Shared staging for one tool-call round: build the raw assistant payload
    -- (stream path only; non-stream already has res.raw_assistant), run the
    -- search, build tool-result messages, and stage them in QueryRun.
    -- Returns ok, err, new_web_search_count.
    local function stageToolRound(tool_calls_array, raw_assistant, content, web_search_count, format, query_run)
        if raw_assistant == nil then
            local build_ok, built = ToolExecutor.buildRawAssistantForToolCall(tool_calls_array, format, content)
            if not build_ok then
                return false, built, web_search_count
            end
            raw_assistant = built
        end

        local tools_ok, tool_results, new_web_search_count = executeTools(tool_calls_array, web_search_count)
        if query_option.use_stream_mode and self.user_interrupted then
            return false, self.handler.CODE_CANCELLED, web_search_count
        end
        if not tools_ok then
            return false, tool_results, web_search_count
        end
        web_search_count = new_web_search_count

        -- Invalid-argument rounds get a bounded number of model retries,
        -- like the 429 replay budget; a clean round resets the streak.
        local round_invalid = false
        for _, tool_result in ipairs(tool_results) do
            if tool_result.invalid_args then
                round_invalid = true
                break
            end
        end
        invalid_tool_rounds = round_invalid and invalid_tool_rounds + 1 or 0
        if invalid_tool_rounds > MAX_WEB_SEARCH_CALLS * 2 then
            return false, _("Too many tool-call rounds; aborting."), web_search_count
        end

        local tool_msgs, build_err = ToolExecutor.buildToolResultMessages({
            raw_assistant  = raw_assistant,
            format         = format,
            tool_results   = tool_results,
        })
        if not tool_msgs then
            return false, build_err, web_search_count
        end

        query_run:add_wire_messages(tool_msgs)
        return true, nil, web_search_count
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
        local web_search_count = 0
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
            if web_search_count > MAX_WEB_SEARCH_CALLS*2 then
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
                -- A completed response breaks the consecutive-429 streak.
                retry_attempt = 0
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
                local stage_ok, stage_err, new_web_search_count = stageToolRound(tool_calls_array, nil, content, web_search_count, format, query_run)
                if not stage_ok then
                    res = nil
                    err = stage_err
                    if err ~= self.handler.CODE_CANCELLED then
                        logger.warn("failed to stage tool round", tostring(stage_err):sub(1, 200), "tool_calls=#" .. #tool_calls_array)
                    end
                    query_run:rollback()
                    break
                end
                web_search_count = new_web_search_count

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
        local ws_label = ToolExecutor.ToolToText(query_option.use_websearch, self.assistant)
        local tool_notice = query_option.websearch_notice
            or (query_option.use_websearch ~= "none" and T("\n🌐 %1", ws_label) or nil)
        -- Loading toast: fixed headline, request title line (blank without
        -- a title), provider/model line; websearch notice appended when on.
        -- Skipped when the seeded tool-call log box is already showing (it
        -- carries the same header plus the MCP connection line).
        if not mcp_log_seeded then
        local title_line = ""
        if request_title and request_title ~= "" then
            title_line = T("☺ %1", request_title)
        end
        local notify = TextUtils.bold_format(
            T("<b>%1</b>\n%2\n✦ %3/<b>%4</b>%5", _("Composing answer ..."),
                title_line, request_identity.label, request_identity.model,
                tool_notice or "")
        )
        local infomsg = InfoMessage:new{ icon = "book.opened", text = notify, face = Font:getFace("smallinfofont") }
        UIManager:show(infomsg)
        self.handler:setTrapWidget(infomsg)
        end

        -- Tool-call loop: keep calling the LLM until it returns a string answer.
        -- Only repeated over-limit web-search attempts hit the hard stop; local
        -- book tools remain unlimited.
        -- Tool messages are staged in a QueryRun and committed only when the
        -- final answer arrives; on failure they are rolled back so the
        -- canonical history is not polluted with half-complete tool exchanges.
        local web_search_count = 0
        local query_run = Conversation.QueryRun:new()

        repeat
            local history_view = merge_history_view(query_history, query_run.wire_additions)
            res, err = self.handler:query(history_view, query_option)

            if type(res) == "table" and res.__is_tool_call then
                -- The LLM requested tool calls (web_search and/or local book tools).
                if web_search_count > MAX_WEB_SEARCH_CALLS*2 then -- the hard stop for MAX_WEB_SEARCH_CALLS
                    res = nil
                    err = _("Too many tool-call rounds; aborting.")
                    break
                end

                -- Build tool result and stage in QueryRun
                local format = ToolExecutor.getHandlerFormat(self.handler_name)
                local stage_ok, stage_err, new_web_search_count = stageToolRound(
                    res.tool_calls, res.raw_assistant, nil, web_search_count, format, query_run)
                if not stage_ok then
                    res = nil
                    err = stage_err
                    if err ~= self.handler.CODE_CANCELLED then
                        logger.warn("failed to stage tool round", "res=" .. tostring(res):sub(1, 200), stage_err)
                    end
                    query_run:rollback()
                    break
                end
                web_search_count = new_web_search_count

                -- Refresh the loading indicator for the follow-up request,
                -- keeping the cumulative tool-call log in view.
                showToolCallLog()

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
        return nil, _("Request cancelled by user."), tool_call_count
    end

    -- Final validation
    if type(res) ~= "string" or err ~= nil then
        closeToolStatusDialog(self)
        return nil, tostring(err), tool_call_count
    elseif #res == 0 then
        closeToolStatusDialog(self)
        return nil, _("No response received.") .. (err and tostring(err) or ""), tool_call_count
    end
    return res, nil, tool_call_count
end
--- Create and show the stream dialog. Extracted from showStremDialog so a
--- query can put the dialog up before its first stream round (e.g. to show
--- an MCP connection in the status row while tools are discovered).
---@param request_title string|nil
---@param request_identity table { label: string, model: string }
---@return table streamDialog
function Querier:_createStreamDialog(request_title, request_identity)
    local streamDialog
    local auto_scroll = self.settings:readSetting("stream_mode_auto_scroll", true)

    local function _closeStreamDialog()
        local task = streamDialog._round_state and streamDialog._round_state.animation_task
        if task then
            UIManager:unschedule(task)
            streamDialog._round_state.animation_task = nil
        end
        if self._stream_active then
            if self.interrupt_stream then
                self.interrupt_stream()
            end
        elseif self.tool_status_dialog == streamDialog then
            self.user_interrupted = true
        end
        if self.tool_status_dialog == streamDialog then
            self.tool_status_dialog = nil
        end
        UIManager:close(streamDialog)
    end

    do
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

        streamDialog = StreamDialog:new{
            title = request_title or _("AI is responding"),
            description = T("✦ %1/%2", request_identity.label, request_identity.model),
            input_face = Font:getFace("infofont", self.settings:readSetting("response_font_size") or 20),
            tool_call_count = self.tool_call_count or 0,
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
                        text_func = function() return auto_scroll and "■ " .. _("Scroll") or "▶ " .. _("Scroll") end,
                        id = "auto_scroll",
                        callback = function()
                            auto_scroll = not auto_scroll
                            streamDialog.auto_scroll = auto_scroll
                            self.settings:toggle("stream_mode_auto_scroll")
                            local btn = streamDialog.button_table:getButtonById("auto_scroll")
                            btn:setText(btn.text_func(), btn.width)
                            streamDialog:refreshButtons()
                        end,
                    },
                }
            }
        }
        streamDialog.auto_scroll = auto_scroll

        --  adds a close button to the top right
        streamDialog.title_bar.close_callback = _closeStreamDialog
        streamDialog.title_bar:init()
        UIManager:show(streamDialog)
    end
    self.tool_status_dialog = streamDialog
    return streamDialog
end

function Querier:showStremDialog(res, request_title, request_identity)
    -- The dialog is kept across tool rounds of the same query so the composing
    -- window can hold the transcript (tool-call lines included). Only a fresh
    -- query creates a new one.
    local streamDialog = self.tool_status_dialog
    local creating = streamDialog == nil
    self.user_interrupted = false -- reset the stream interrupted flag
    self.stream_phase = nil       -- reset the status row to "waiting"
    local round_state = { animation_task = nil }
    local auto_scroll = streamDialog and streamDialog.auto_scroll
        or self.settings:readSetting("stream_mode_auto_scroll", true)

    if creating then
        streamDialog = self:_createStreamDialog(request_title, request_identity)
        auto_scroll = streamDialog.auto_scroll
    end

    self.tool_status_dialog = streamDialog
    streamDialog._round_state = round_state
    if creating and self._websearch_notice then
        streamDialog:appendLine(self._websearch_notice, auto_scroll)
        self._websearch_notice = nil
    end

    -- Reflect self.stream_phase in the status row; defaults to "waiting".
    local last_status
    local function updateStatusRow()
        local phase = self.stream_phase or "waiting"
        if phase == last_status then return end
        last_status = phase
        streamDialog:setPhase(phase)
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
            streamDialog:setWaitingFrame(animation:getNextFrame())
            UIManager:scheduleIn(animation_interval, updateAnimation)
        end
    end
    streamDialog:setWaitingFrame(animation:getNextFrame())
    -- scheduleIn returns nothing; keep the function reference so unschedule can cancel it
    round_state.animation_task = updateAnimation
    UIManager:scheduleIn(animation_interval, round_state.animation_task)

    local pending_delta = strbuf.new()  -- delta since the last UI flush
    local flush_scheduled = false
    local answer_log_cleared = false
    -- Text repaints are the slowest updates on e-ink: flushing less often keeps
    -- a finished repaint from immediately re-arming the next one (same
    -- dirty-loop starvation as the waiting animation).
    local flush_interval = Device:hasEinkScreen() and 1.5 or 0.5
    local function flush_to_ui()
        flush_scheduled = false
        local delta = pending_delta:get()
        if #delta == 0 then return end
        streamDialog:appendText(delta, streamDialog.auto_scroll)
    end
    self._stream_active = true
    local ok, content, tool_calls_or_err, err_struct = pcall(self.processStream, self, res, function (content, buffer)
        updateStatusRow()
        if not first_content_received and content and #content > 0 then
            first_content_received = true
            if round_state.animation_task then
                UIManager:unschedule(round_state.animation_task)
                round_state.animation_task = nil
            end
        end
        if first_content_received then
            -- The first visible answer chunk marks the formal response: clear
            -- the tool-call log / reasoning transcript once, so the composing
            -- window shows only the answer being written.
            if not answer_log_cleared and self.stream_phase ~= "reasoning" then
                answer_log_cleared = true
                if flush_scheduled then
                    UIManager:unschedule(flush_to_ui)
                    flush_to_ui()
                end
                streamDialog:resetText()
            end
            pending_delta:put(content or "")
            if not flush_scheduled then
                flush_scheduled = true
                UIManager:scheduleIn(flush_interval, flush_to_ui)
            end
        end
    end)
    self._stream_active = false
    -- Cancel the waiting animation on every exit path (error, empty, tool-only, exception)
    if round_state.animation_task then
        UIManager:unschedule(round_state.animation_task)
        round_state.animation_task = nil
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
    if self.tool_status_dialog == streamDialog then
        self.tool_status_dialog = nil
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
            signature = tool_call_acc.signature,         -- anthropic/gemini signatures
            raw_parts = tool_call_acc.gemini_raw_parts,  -- gemini raw model parts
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
        -- Keep every returned part verbatim so a streaming tool-call round
        -- can replay thought signatures and server-side tool parts unchanged.
        if type(parts) == "table" and #parts > 0 then
            tool_call_acc.gemini_raw_parts = tool_call_acc.gemini_raw_parts or {}
            for _, part in ipairs(parts) do
                if type(part) == "table" then
                    table.insert(tool_call_acc.gemini_raw_parts, part)
                end
            end
        end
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
                    name = ASUtils.json_default(fc.name) or "tool",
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
