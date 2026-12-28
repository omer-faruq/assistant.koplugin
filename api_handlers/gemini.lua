local BaseHandler = require("api_handlers.base")
local NetUtils = require("utils/net")
local TextUtils = require("utils/text")
local json = require("rapidjson")
local koutil = require("util")
local logger = require("logger")
local ToolExecutor = require("core/tool_executor")
local ASUtils = require("utils/base")
local UIManager = require("ui/uimanager")
local _ = require("core/gettext")
local InfoMessage = require("ui/widget/infomessage")

local GeminiHandler = BaseHandler:new({
    name = "Gemini",
    can_fetch_models = true,
    has_builtin_websearch = true,
})
GeminiHandler.SupportedOptions = {
    ["maxOutputTokens"] = true,
    ["temperature"] = true,
    ["topP"] = true,
    ["topK"] =true,
    ["thinkingConfig"]=true,
    ["thinking_config"]=true,  -- backward compat, mapped to thinkingConfig below
    ["thinking_budget"]=true,   -- top-level convenience for thinkingConfig.thinkingBudget
}

--- Gemini base_url already ends with /models/ (e.g. .../v1beta/models/),
--- so the models listing endpoint is the base_url itself.
function GeminiHandler:getModelsUrl()
    if self.models_url then return self.models_url end
    return self.base_url
end

--- @param messages table|nil conversation, identifies the session
--- @return table headers
function GeminiHandler:buildHeaders(messages)
    local headers = {
        ["Content-Type"]   = "application/json",
        ["x-goog-api-key"] = self.api_key,
    }
    self:applyPlatformHeaders(headers, messages)
    self:applyExtraHeaders(headers, { ["x-goog-api-key"] = true })
    return headers
end

function GeminiHandler:FetchModels()
    local model_url = self:getModelsUrl()

    local infomsg = InfoMessage:new{
        text = TextUtils.bold_format(_("<b>Fetching models...</b>")),
    }
    UIManager:show(infomsg)
    local models, err = NetUtils.fetchJSON(model_url, self:buildHeaders(), infomsg)

    if err then return nil, err end
    if not models or not models.models or #models.models == 0 then
        return nil, _("Failed to fetch models")
    end

    local model_list = {}
    for _, m in ipairs(models.models) do
        if koutil.arrayContains(m.supportedGenerationMethods, "generateContent") then
            table.insert(model_list, { id = m.name:gsub("^models/", "") })
        end
    end

    if #model_list == 0 then return nil, _("Failed to fetch models") end
    table.sort(model_list, function(a, b)
        return a.id < b.id -- sort by id's alphabeta
    end)
    return model_list, nil
end

--- NOTE: error extraction inherits BaseHandler:extractErrorMessage
--- (error.message > flat error > bare message). Only OpenAI overrides it.

--- Convert OpenAI-style message_history to Gemini contents + system_instruction.
--- Handles augmented messages that may already contain Gemini-native model turns
--- (role="model") or functionResponse user turns (role="user", .parts set).
---
--- @param messages table
--- @return table contents
--- @return string system_content
local function toGeminiContents(messages)
    local contents      = {}
    local system_parts = {}

    for _, msg in ipairs(messages) do
        if msg.role == "system" then
            table.insert(system_parts, msg.content)
        elseif msg.role == "user" then
            if msg.parts or ASUtils.get_attr(msg, "book_images") then
                -- Already a Gemini-native turn (e.g. functionResponse from augmented history)
                table.insert(contents, {
                    role = "user",
                    parts = ToolExecutor.toGeminiParts(msg),
                })
            else
                table.insert(contents, { role = "user", parts = {{ text = msg.content }} })
            end
        elseif msg.role == "assistant" then
            table.insert(contents, { role = "model", parts = {{ text = msg.content }} })
        elseif msg.role == "model" then
            -- Gemini model turn replayed from augmented history
            table.insert(contents, msg)
        else
            table.insert(contents, { role = "user", parts = {{ text = msg.content }} })
        end
    end

    local system_content = #system_parts > 0 and table.concat(system_parts, "\n") .. "\n" or ""
    return contents, system_content
end

--- Gemini 3+ and Gemini 4-family models (Helium, Hydrogen, Carbon, Neon,
--- Argon) use thinkingLevel; sending thinkingBudget returns HTTP 400.
local function modelRejectsThinkingBudget(model)
    if type(model) ~= "string" then return false end
    local lower = model:lower()
    return lower:find("gemini%-3", 1) ~= nil
        or lower:find("gemini%-4", 1) ~= nil
        or lower:find("gemini%-helium", 1) ~= nil
        or lower:find("gemini%-hydrogen", 1) ~= nil
        or lower:find("gemini%-carbon", 1) ~= nil
        or lower:find("gemini%-neon", 1) ~= nil
        or lower:find("gemini%-argon", 1) ~= nil
end

--- Collect Gemini generationConfig from provider settings.
local function buildGenerationConfig(additional_parameters, model)
    local gc = nil
    if additional_parameters and type(additional_parameters) == "table" and next(additional_parameters) then
        for o, v in pairs(additional_parameters) do
            if GeminiHandler.SupportedOptions[o] then
                if o == "thinking_budget" then
                    -- Top-level convenience: map to thinkingConfig.thinkingBudget
                    -- = 0 means "disable thinking"; skip so we don't send thinkingConfig
                    -- to models that reject it with a 400.
                    if v > 0 then
                        gc = gc or {}
                        gc.thinkingConfig = gc.thinkingConfig or {}
                        gc.thinkingConfig.thinkingBudget = v
                    end
                else
                    gc = gc or {}
                    local key = o == "thinking_config" and "thinkingConfig" or o
                    gc[key] = v
                end
            end
        end
        -- Normalize snake_case fields inside thinkingConfig to camelCase
        if gc and type(gc.thinkingConfig) == "table" then
            if gc.thinkingConfig.thinking_level ~= nil then
                gc.thinkingConfig.thinkingLevel = gc.thinkingConfig.thinking_level
                gc.thinkingConfig.thinking_level = nil
            end
            if gc.thinkingConfig.thinking_budget ~= nil then
                gc.thinkingConfig.thinkingBudget = gc.thinkingConfig.thinking_budget
                gc.thinkingConfig.thinking_budget = nil
            end
            if gc.thinkingConfig.include_thoughts ~= nil then
                gc.thinkingConfig.includeThoughts = gc.thinkingConfig.include_thoughts
                gc.thinkingConfig.include_thoughts = nil
            end
            -- thinkingBudget = 0: some models reject thinkingConfig, so drop it
            if gc.thinkingConfig.thinkingBudget == 0 then
                gc.thinkingConfig.thinkingBudget = nil
            end
            -- thinkingLevel and thinkingBudget are mutually exclusive, and
            -- Gemini 3+/4-family models reject thinkingBudget outright.
            if gc.thinkingConfig.thinkingBudget ~= nil
                and (gc.thinkingConfig.thinkingLevel ~= nil or modelRejectsThinkingBudget(model)) then
                logger.warn("Gemini model " .. tostring(model)
                    .. " does not accept thinkingBudget; ignoring it. Use thinkingConfig.thinkingLevel instead.")
                gc.thinkingConfig.thinkingBudget = nil
            end
            if not next(gc.thinkingConfig) then
                gc.thinkingConfig = nil
            end
        end
    end
    if gc and not next(gc) then gc = nil end
    return gc
end

--- Build a JSON request body for the Gemini API.
--- @param messages  table       message history
--- @param tool_def  table|nil   Gemini-format tool object (or nil)
--- @return table    body
function GeminiHandler:buildRequestBody(messages, tool_def, tool_config)
    local contents, system_content = toGeminiContents(messages)

    local system_instruction = { parts = {}}
    if system_content ~= "" then
        table.insert(system_instruction.parts, { text = system_content:gsub("\n$", "") })
    end

    local tools = tool_def
    local gc = buildGenerationConfig(self.additional_parameters, self.model)

    local body = {
        contents           = contents,
        system_instruction = system_instruction,
        safetySettings     = {
            { category = "HARM_CATEGORY_SEXUALLY_EXPLICIT", threshold = "BLOCK_NONE" },
            { category = "HARM_CATEGORY_HATE_SPEECH",       threshold = "BLOCK_NONE" },
            { category = "HARM_CATEGORY_HARASSMENT",        threshold = "BLOCK_NONE" },
            { category = "HARM_CATEGORY_DANGEROUS_CONTENT", threshold = "BLOCK_NONE" },
        },
        generationConfig   = gc,
        tools              = tools,
        toolConfig         = tool_config,
    }
    return body
end

--- Connection test: minimal generateContent request with the static echo
--- instruction. base_url must keep the /models segment (same rule as query).
--- The generation config comes from the same builder a real query uses, so
--- the tested thinking options take their production shape; only the token
--- budget defaults to the test limit.
function GeminiHandler:Test()
    local base_url = (self.base_url or "https://generativelanguage.googleapis.com/v1beta/models")
                       :gsub("/+$", "")
    local url = string.format("%s/%s:generateContent", base_url, self.model)
    local headers = self:buildHeaders({ { role = "user", content = self.TEST_PROMPT } })
    local gc = buildGenerationConfig(self.additional_parameters, self.model) or {}
    gc.maxOutputTokens = gc.maxOutputTokens or self.TEST_MAX_OUTPUT_TOKENS
    local body = {
        contents = { { role = "user", parts = { { text = self.TEST_PROMPT } } } },
        generationConfig = gc,
    }
    return self:testRequest(url, headers, body, function(data)
        local parsed = ToolExecutor.parseToolCallsResponse(data, "gemini")
        if type(parsed) == "table" then return parsed.content, parsed.reasoning end
        return nil
    end)
end

function GeminiHandler:query(message_history, query_option)

    local model    = self.model
    local base_url = (self.base_url or "https://generativelanguage.googleapis.com/v1beta/models")
                       :gsub("/+$", "")

    local url_sync   = string.format("%s/%s:generateContent",            base_url, model)
    local url_stream = string.format("%s/%s:streamGenerateContent?alt=sse", base_url, model)

    local headers = self:buildHeaders(message_history)

    local ws_mode = query_option.use_websearch or "none"

    -- Apply built-in Google Search grounding if requested
    local tools = ToolExecutor.buildToolDefinitions(
        "gemini", query_option.use_book_tools == true, query_option.mcp_tools) or {}
    local has_function_tools = #tools > 0
    if ws_mode == "builtin" then
        table.insert(tools, 1, { google_search = {} })
    end
    if #tools == 0 then tools = nil end
    -- Gemini 3+/4-family models reject mixing built-in tools with function
    -- declarations unless server-side tool context circulation is enabled.
    local tool_config
    if ws_mode == "builtin" and has_function_tools then
        tool_config = { includeServerSideToolInvocations = true }
    end
    local requestBody = self:buildRequestBody(message_history, tools, tool_config)

    -- -----------------------------------------------------------------------
    -- STREAM path: return background function immediately.
    -- -----------------------------------------------------------------------
    if query_option.use_stream_mode then
        headers["Accept"] = "text/event-stream"
        return self:backgroundRequest(url_stream, headers, json.encode(requestBody))
    end

    -- -----------------------------------------------------------------------
    -- NON-STREAM path
    -- -----------------------------------------------------------------------
    -- In non-stream mode, inject tool definitions if web_search is enabled.
    -- Let the Querier handle the tool-call loop and search execution.
    logger.dbg("Gemini API request to model:", model)
    local parsed, err = self:runNonStreamRequest(url_sync, headers, requestBody, {
        default_error = function(code, response)
            return BaseHandler.prefixHttpCode(code, "Error: Gemini API (" .. tostring(model) .. ")\n" .. url_sync .. "\n- " .. tostring(response))
        end,
    })
    if err then
        return nil, err
    end

    if not parsed or not parsed.candidates then
        local e = self:extractErrorMessage(parsed)
        if e then
            return nil, e
        end
        return nil, "Error: Failed to parse Gemini API response"
    end

    -- Delegate tool-call / error detection to the unified base method
    return self:parseToolCalls(parsed, "gemini")
end

return GeminiHandler
