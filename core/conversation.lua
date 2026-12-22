-- core/conversation.lua
-- Unified conversation layer: session, turn policy, and query request.
--
-- Replaces the implicit "last message carries control state" protocol
-- with explicit TurnInput -> TurnPolicy -> QueryRequest flow.

local koutil = require("util")
local ASUtils = require("utils/base")
local Prompts = require("core/prompts")

local Conversation = {}

-- ===========================================================================
-- TurnInput: normalized input from any entry point
-- ===========================================================================

Conversation.TurnInput = {}
Conversation.TurnInput.__index = Conversation.TurnInput

---@class Conversation.TurnInput
---@field kind string "free" | "preset" | "feature"
---@field origin string "typed" | "suggested" | "prompt_button"
---@field text string The user question or expanded prompt
---@field prompt_config table|nil Must be a copy, never the cached object
---@field user_input string|nil
---@field web_search_intent boolean|nil Whether this request wants search

---@param opts Conversation.TurnInput
function Conversation.TurnInput:new(opts)
    local self = setmetatable({}, Conversation.TurnInput)
    self.kind = opts.kind
    self.origin = opts.origin
    self.text = opts.text
    self.prompt_config = opts.prompt_config
    self.user_input = opts.user_input
    self.web_search_intent = opts.web_search_intent
    return self
end

-- ===========================================================================
-- TurnPolicy: request-level decisions, resolved once per turn
-- ===========================================================================

Conversation.TurnPolicy = {}
Conversation.TurnPolicy.__index = Conversation.TurnPolicy

---@class Conversation.TurnPolicy
---@field tool_requested boolean Whether user/prompt wants search
---@field tool_mode string "none" | "builtin" | external search key
---@field suggestions boolean Whether to show follow-up suggestions
---@field context_mode string "none" | "reuse" | "refresh"

---@param opts Conversation.TurnPolicy
function Conversation.TurnPolicy:new(opts)
    local self = setmetatable({}, Conversation.TurnPolicy)
    self.tool_requested = opts.tool_requested
    self.tool_mode = opts.tool_mode
    self.suggestions = opts.suggestions
    self.context_mode = opts.context_mode
    return self
end

---Resolve a TurnPolicy from TurnInput and global settings.
---@param input Conversation.TurnInput
---@param settings table
---@param global_web_search string Global use_websearch setting value
---@return Conversation.TurnPolicy
function Conversation.TurnPolicy.resolve(input, settings, global_web_search)
    local tool_requested = false
    local intent = input.web_search_intent
    if intent ~= nil then
        tool_requested = intent
    elseif input.prompt_config and input.prompt_config.use_websearch ~= nil then
        tool_requested = input.prompt_config.use_websearch
    end

    local tool_mode = "none"
    if tool_requested and global_web_search and global_web_search ~= "none" then
        tool_mode = global_web_search
    end

    local suggestions = Prompts.isSuggestionsEnabled(settings, input.prompt_config)

    local context_mode = "none"
    if input.kind == "free" or input.kind == "feature" then
        context_mode = "refresh"
    elseif input.prompt_config and input.prompt_config.use_book_context then
        context_mode = "refresh"
    end

    return Conversation.TurnPolicy:new{
        tool_requested = tool_requested,
        tool_mode = tool_mode,
        suggestions = suggestions,
        context_mode = context_mode,
    }
end

-- ===========================================================================
-- QueryRequest: frozen snapshot for a single API call
-- ===========================================================================

Conversation.QueryRequest = {}
Conversation.QueryRequest.__index = Conversation.QueryRequest

---@class Conversation.QueryRequest
---@field messages table[] Wire history copy for this request
---@field stream boolean
---@field tool_mode string Resolved tool mode ("none" or provider key)
---@field title string|nil
---@field identity table Provider/model display snapshot

---@param opts Conversation.QueryRequest
function Conversation.QueryRequest:new(opts)
    local self = setmetatable({}, Conversation.QueryRequest)
    self.messages = opts.messages
    self.stream = opts.stream
    self.tool_mode = opts.tool_mode
    self.title = opts.title
    self.identity = opts.identity
    return self
end

-- ===========================================================================
-- ConversationSession: owns all state for one viewer interaction
-- ===========================================================================

Conversation.Session = {}
Conversation.Session.__index = Conversation.Session

-- What a caller passes to Session:new. The remaining fields are seeded by the
-- constructor, so they are not the caller's to supply.
---@class Conversation.SessionInit
---@field assistant table The plugin's assistant instance
---@field title string|nil

---@class Conversation.Session
---@field assistant table The plugin's assistant instance
---@field title string|nil
---@field history table[]
---@field state string
---@field generation integer
---@field active_turn table|nil
---@field cancel boolean

---@param opts Conversation.SessionInit
function Conversation.Session:new(opts)
    local self = setmetatable({}, Conversation.Session)
    self.assistant = opts.assistant
    self.title = opts.title
    self.history = {}
    self.state = "idle"
    self.generation = 0
    self.active_turn = nil
    self.cancel = false
    return self
end

---Append a record to the session history.
---@param record table { role, content, attrs? }
function Conversation.Session:append(record)
    table.insert(self.history, record)
end

---Get the current history length.
function Conversation.Session:len()
    return #self.history
end

---Freeze a QueryRequest from current state + policy.
---@param policy Conversation.TurnPolicy
---@return Conversation.QueryRequest
function Conversation.Session:freeze_request(policy, identity)
    local messages = {}
    for i, msg in ipairs(self.history) do
        messages[i] = koutil.tableDeepCopy(msg)
    end
    return Conversation.QueryRequest:new{
        messages = messages,
        stream = self.assistant.settings:readSetting("use_stream_mode", true),
        tool_mode = policy.tool_mode,
        title = self.title,
        identity = identity,
    }
end

-- ===========================================================================
-- ConversationRenderer: unified result text assembly
-- ===========================================================================

Conversation.Renderer = {}

---Render the full history into result text.
---All entry points (dialog, feature, dict) share this pipeline; domain
---differences are expressed through the `opts` table.
---
---@param history table[] Full message history (system prompt at [1])
---@param opts table
---   - `header string|nil` — prepended header text (e.g. book info or selected term)
---   - `title string|nil` — title for formatSingleMessage
---   - `settings table` — assistant settings
---   - `default_config table` — default suggestion config
---@return string
function Conversation.Renderer.render(history, opts)
    local TextUtils = require("utils/text")
    local ASUtils = require("utils/base")
    local _ = require("core/gettext")

    local minimal = opts.settings:readSetting("minimalist_mode", false)
    local parts = {}

    -- Header (book info, selected term, etc.)
    if opts.header then
        table.insert(parts, opts.header)
    end

    -- The selection is not rendered here: each user turn carries its own as the
    -- highlight_text attribute, which TextUtils shows in that turn's bubble.

    -- History: skip [1] (system prompt) and is_context messages
    for i = 2, #history do
        local msg = history[i]
        local is_context = ASUtils.get_attr(msg, "is_context")
        if not is_context then
            table.insert(parts, TextUtils.formatSingleMessage(history, msg, {
                title = opts.title,
                msg_idx = i,
                settings = opts.settings,
                default_config = opts.default_config,
                minimal = minimal,
            }))
        end
    end

    return table.concat(parts)
end

---Render a follow-up increment (appends to existing text).
---@param history table[] Full message history
---@param opts table Same as render(), but `header` and `highlighted_text` are ignored
---@return string The increment text (starts with --- separator)
function Conversation.Renderer.render_increment(history, opts)
    local TextUtils = require("utils/text")

    local minimal = opts.settings:readSetting("minimalist_mode", false)
    local parts = { "---\n\n" }

    local last_user = history[#history - 1]
    local last_assistant = history[#history]

    if last_user then
        table.insert(parts, TextUtils.formatSingleMessage(history, last_user, {
            title = opts.title,
            msg_idx = #history - 1,
            settings = opts.settings,
            default_config = opts.default_config,
            minimal = minimal,
        }))
    end
    if last_assistant then
        table.insert(parts, TextUtils.formatSingleMessage(history, last_assistant, {
            title = opts.title,
            msg_idx = #history,
            settings = opts.settings,
            default_config = opts.default_config,
            minimal = minimal,
        }))
    end

    return table.concat(parts)
end

-- ===========================================================================
-- QueryRun: per-request transaction state for the tool-call loop
-- ===========================================================================

Conversation.QueryRun = {}
Conversation.QueryRun.__index = Conversation.QueryRun

---@class Conversation.QueryRun
---@field wire_additions table[] messages pending until commit
---@field tool_events table[] search progress events
---@field state string pending | committed | rolled_back

function Conversation.QueryRun:new()
    local self = setmetatable({}, Conversation.QueryRun)
    self.wire_additions = {}   -- messages to append on successful completion
    self.tool_events = {}      -- search progress events (for UI feedback)
    self.state = "pending"     -- pending | committed | rolled_back
    return self
end

---Add wire messages (tool call + results) to the pending set.
---These are NOT yet visible to the canonical history.
---@param messages table[] Messages to append on commit
function Conversation.QueryRun:add_wire_messages(messages)
    for _, msg in ipairs(messages) do
        table.insert(self.wire_additions, msg)
    end
end

---Record a search progress event (keywords, round).
---@param event table { keywords: string, round: integer }
function Conversation.QueryRun:add_tool_event(event)
    table.insert(self.tool_events, event)
end

---Commit: append all pending wire messages to the canonical history.
---@param message_history table[] The canonical history to extend
function Conversation.QueryRun:commit(message_history)
    for _, msg in ipairs(self.wire_additions) do
        if not ASUtils.get_attr(msg, "book_images_only") then
            if ASUtils.get_attr(msg, "book_images") then
                -- Image payloads are request-scoped: future turns can request
                -- the page again, but must not retain its Base64 bytes.
                ASUtils.set_attr(msg, "book_images", nil)
            end
            table.insert(message_history, msg)
        end
    end
    self.wire_additions = {}
    self.state = "committed"
end

---Rollback: discard all pending wire messages.
function Conversation.QueryRun:rollback()
    self.wire_additions = {}
    self.state = "rolled_back"
end

-- ===========================================================================
-- Answer appending: shared by all entry adapters
-- ===========================================================================

---@class Conversation.PromptTurnOptions
---@field settings table Assistant settings
---@field prompt_config table Prompt configuration used for suggestion policy
---@field suggestion_config table|nil Prompt configuration deciding suggestions (defaults to prompt_config)
---@field content string Formatted prompt content
---@field user_input string|nil Additional user input for display metadata
---@field prompt_title string|nil Display title of the selected prompt
---@field highlight_text string|nil Selection associated with the turn

---Build a preset-prompt user message and attach display/request metadata.
---@param opts Conversation.PromptTurnOptions
---@return table message User message with metadata in its metatable
---@return boolean suggestions Whether the response should show suggestions
function Conversation.build_prompt_turn(opts)
    local suggestions = Prompts.isSuggestionsEnabled(
        opts.settings, opts.suggestion_config or opts.prompt_config)
    local message = {
        role = "user",
        content = opts.content,
    }
    ASUtils.set_attr(message, "user_input", opts.user_input)
    ASUtils.set_attr(message, "prompt_title", opts.prompt_title)
    ASUtils.set_attr(message, "highlight_text", opts.highlight_text)
    ASUtils.set_attr(message, "use_websearch", opts.prompt_config.use_websearch or false)
    ASUtils.set_attr(message, "show_suggestions", suggestions)
    return message, suggestions
end

---Append an assistant answer to the history with the suggestion switch set.
---@param message_history table[] Canonical history to extend
---@param answer string The final answer text
---@param suggestions boolean Whether follow-up suggestions are enabled
---@param tool_call_count number|nil Tool calls made in this turn
function Conversation.append_answer(message_history, answer, suggestions, tool_call_count)
    local assistant_msg = {
        role = "assistant",
        content = answer,
    }
    local count = math.floor(tonumber(tool_call_count) or 0)
    if count < 0 then count = 0 end
    ASUtils.set_attr(assistant_msg, "tool_call_count", count)
    ASUtils.set_attr(assistant_msg, "show_suggestions", suggestions)
    table.insert(message_history, assistant_msg)
end

---@class Conversation.QueryAndAppendRequest
---@field message_history table[] Canonical history to extend
---@field title string|nil Request title
---@field options table|nil Querier options
---@field show_suggestions boolean|nil Suggestion switch for the answer
---@field append_answer string|nil "if_present" to skip an empty answer

---Run a query and append its answer to the history.
---@param querier table Querier instance
---@param request Conversation.QueryAndAppendRequest
---@return string|nil answer
---@return string|table|nil err
function Conversation.query_and_append(querier, request)
    local options = {}
    for key, value in pairs(request.options or {}) do
        options[key] = value
    end
    -- Local book tools are available to every feature request. Querier disables
    -- them automatically when there is no open document to capture.
    options.use_book_tools = true

    local answer, err, tool_call_count = querier:query(request.message_history, request.title, options)
    if err then
        querier:showError(err, request.message_history)
        return nil, err
    end
    if request.append_answer ~= "if_present" or answer then
        Conversation.append_answer(request.message_history, answer, request.show_suggestions, tool_call_count)
    end
    return answer
end

return Conversation
