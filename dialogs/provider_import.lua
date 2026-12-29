-- Import a provider or MCP server from selected text, let the user confirm the
-- detected target in a radio wizard, then hand off to its existing add dialog.

local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local InfoMessage = require("ui/widget/infomessage")
local LineWidget = require("ui/widget/linewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local MovableContainer = require("ui/widget/container/movablecontainer")
local RadioButtonTable = require("ui/widget/radiobuttontable")
local Screen = require("device").screen
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local koutil = require("util")
local T = require("ffi/util").template
local _ = require("core/gettext")
local Registry = require("core/provider_registry")
local SearchRegistry = require("core/search_registry")
local SearchTools = require("core/search_tools")

local M = {}

local MIN_KEY_LENGTH = 8

-- Tokens that label the following URL/key rather than being part of the key.
local LABEL_TOKENS = {
    api = true, key = true, apikey = true, api_key = true, token = true,
    secret = true, url = true, base = true, base_url = true,
    endpoint = true, address = true, provider = true,
    mcp = true, mcp_url = true, mcp_endpoint = true,
    mcp_server = true, mcpserver = true, mcp_server_url = true,
}

local HANDLER_OPTIONS = {
    { handler = "openai", text = "OpenAI Chat Completions" },
    { handler = "responses", text = "OpenAI Responses" },
    { handler = "anthropic", text = "Anthropic Messages" },
    { handler = "gemini", text = "Gemini" },
}

local PARSE_ERROR = table.concat({
    _("Could not recognize the selected text."),
    "",
    _("Provider example:"),
    "",
    "URL: https://api.example.com/v1",
    "API Key: sk-abc123456789",
    "",
    _("MCP example:"),
    "",
    "https://mcp.tavily.com/mcp",
    "API Key: tvly-abc123456789",
}, "\n")

local MCP_KEY_ERROR = _("For custom MCP servers, include credentials in the URL. Separate keys are supported only for Exa, Tavily, and SerpApi.")

--- True when any non-search provider record exists. MCP search servers share
--- the provider_settings table under mcp:* ids and must not count here.
---@param assistant table plugin instance
---@return boolean has_provider
function M.hasAiProvider(assistant)
    local config = assistant and assistant.config
    if not config then return false end
    for id in pairs(config:getProviderSettings()) do
        if type(id) ~= "string" or not id:match("^mcp:") then
            return true
        end
    end
    return false
end

--- Keep only characters a provider key is made of; surrounding prose
--- punctuation drops out here.
local function keyChars(s)
    return (s:gsub("[^%w%._~%-%+/=]", ""))
end

local function hasNonAscii(s)
    for i = 1, #s do
        if s:byte(i) >= 128 then return true end
    end
    return false
end

--- Strip trailing sentence punctuation (ASCII or CJK) from a URL token.
local function trimUrlTail(url)
    url = url:gsub("[,.;:!?%)%]'\"`]+$", "")
    local last = #url
    while last > 0 and url:byte(last) >= 128 do
        last = last - 1
    end
    return url:sub(1, last)
end

--- Extract a URL candidate from one whitespace-delimited token, or nil when
--- the token carries neither a scheme nor a recognizable provider/MCP marker.
local function urlFromToken(token)
    local start_at = token:find("https?://")
    local url
    if start_at then
        url = token:sub(start_at)
    else
        local v1_at = token:find("/v1", 1, true) or token:find("v1beta", 1, true)
        if v1_at then
            local first = v1_at
            while first > 1 and token:sub(first - 1, first - 1):match("[%w%._~%+%-]") do
                first = first - 1
            end
            url = "https://" .. token:sub(first)
        else
            -- The hosted MCP presets are also recognizable when copied
            -- without a scheme, matching the existing scheme-less /v1 path.
            for _, preset in ipairs(SearchRegistry.MCP_PRESETS) do
                local host = SearchTools.getHost(preset.url)
                local host_at = host and token:lower():find(host:lower(), 1, true)
                if host_at then
                    url = "https://" .. token:sub(host_at)
                    break
                end
            end
        end
        if not url then return nil end
    end
    url = trimUrlTail(url)
    if url:match("^https?://[^/]+") then return url end
    return nil
end

--- KEY candidate contributed by one token: labels and non-ASCII prose tokens
--- contribute nothing, everything else keeps only key characters. A glued
--- label ("KEY:sk-...") contributes only the part after the separator.
local function keyFragment(token)
    if token:find("://", 1, true) then return "" end
    local bare = token:gsub("[:：]+$", "")
    local normalized_label = bare:lower():gsub("%-", "_")
    if LABEL_TOKENS[normalized_label] then return "" end
    if hasNonAscii(bare) then return "" end
    local sep_at = bare:find("[:=]")
    if sep_at and sep_at > 1 and #bare - sep_at >= 4
        and bare:sub(1, sep_at - 1):match("^[A-Za-z_]+$") then
        bare = bare:sub(sep_at + 1)
    end
    return keyChars(bare)
end

--- Find the URL among the tokens: the first token carrying /v1 wins, and a
--- URL token without the marker is only a fallback. Display wrapping in the
--- source document never inserts whitespace into the selected text, so the
--- URL is always a single token exactly as written.
local function urlFromTokens(tokens)
    local fallback, fallback_idx
    for i, token in ipairs(tokens) do
        local candidate = urlFromToken(token)
        if candidate then
            if candidate:find("v1", 1, true) then
                return candidate, i
            end
            fallback, fallback_idx = fallback or candidate, fallback_idx or i
        end
    end
    return fallback, fallback_idx
end

local function knownMcpPreset(host)
    if type(host) ~= "string" then return nil end
    host = host:lower()
    for _, preset in ipairs(SearchRegistry.MCP_PRESETS) do
        local preset_host = SearchTools.getHost(preset.url)
        if preset_host and preset_host:lower() == host then
            return preset
        end
    end
    return nil
end

local function hasMcpPath(url)
    local path = url:match("^[^:]+://[^/]+(/[^?#]*)") or ""
    return path:lower():match("/mcp/?$") ~= nil
end

local function hasMcpLabel(tokens, url_idx)
    -- Accept custom endpoint paths when the selected text explicitly labels
    -- the nearby URL as MCP, e.g. "MCP URL: https://host.example/rpc".
    for i = math.max(1, (url_idx or 1) - 4), (url_idx or 1) - 1 do
        local label = tokens[i]:lower()
            :gsub("^[^%w]+", "")
            :gsub("[^%w]+$", "")
        if label == "mcp" or label == "mcpserver" or label == "mcp_server"
            or label == "mcp_url" or label == "mcp_endpoint"
            or label == "mcp_server_url" then
            return true
        end
    end
    return false
end

local function isMcpUrl(url, tokens, url_idx)
    local host = SearchTools.getHost(url)
    if host then host = host:lower() end
    return knownMcpPreset(host) ~= nil or hasMcpPath(url)
        or hasMcpLabel(tokens, url_idx), host
end

local function encodeUrlComponent(value)
    return (value:gsub("([^%w%-_%.~])", function(char)
        return string.format("%%%02X", char:byte())
    end))
end

local function splitUrlSuffix(url)
    local suffix_at = url:find("[?#]")
    if not suffix_at then return url, "" end
    return url:sub(1, suffix_at - 1), url:sub(suffix_at)
end

local function addQueryCredential(url, name, key)
    local encoded_key = encodeUrlComponent(key)
    local pattern = "([?&]" .. name .. "=)([^&#]*)"
    local old_value = url:match(pattern)
    if old_value ~= nil then
        if old_value ~= "" then return nil, "mcp_key_conflict" end
        local replaced, count = url:gsub(pattern, function(prefix)
            return prefix .. encoded_key
        end, 1)
        if count > 0 then return replaced end
    end

    local fragment_at = url:find("#", 1, true)
    local base = fragment_at and url:sub(1, fragment_at - 1) or url
    local fragment = fragment_at and url:sub(fragment_at) or ""
    local separator = base:find("?", 1, true) and "&" or "?"
    return base .. separator .. name .. "=" .. encoded_key .. fragment
end

local function serpApiPathCredential(url)
    local path = url:match("^[^:]+://[^/]+(/[^?#]*)") or ""
    local segment = path:match("^/([^/]+)/mcp/?$")
    if not segment then return nil end
    if segment:match("^<[^>]+>$") then return "placeholder" end
    return "embedded"
end

local function addSerpApiCredential(url, key)
    local base, suffix = splitUrlSuffix(url)
    local origin, path = base:match("^(https?://[^/]+)(.*)$")
    if not origin then return nil, "unsupported_mcp_key" end
    local encoded_key = encodeUrlComponent(key)
    if path == "" or path == "/mcp" or path == "/mcp/" then
        return origin .. "/" .. encoded_key .. "/mcp" .. suffix
    end
    if path:match("^/<[^/]+>/mcp/?$") then
        local replaced = path:gsub("^/<[^/]+>/mcp/?$", function()
            return "/" .. encoded_key .. "/mcp"
        end)
        return origin .. replaced .. suffix
    end
    return nil, "unsupported_mcp_key"
end

local function addMcpCredential(url, host, key)
    if not key then return url end
    if host then host = host:lower() end
    if host == "mcp.tavily.com" then
        return addQueryCredential(url, "tavilyApiKey", key)
    end
    if host == "mcp.exa.ai" then
        return addQueryCredential(url, "exaApiKey", key)
    end
    if host == "mcp.serpapi.com" then
        if serpApiPathCredential(url) == "embedded" then
            return nil, "mcp_key_conflict"
        end
        return addSerpApiCredential(url, key)
    end
    return nil, "unsupported_mcp_key"
end

local function mcpPresetFor(url, host)
    local preset = knownMcpPreset(host)
    local result = { url = url }
    if preset then
        result.name = preset.name
        if preset.tools then result.tools = preset.tools end
    end
    return result
end

--- How key-like a candidate token is. A key never contains spaces, so the
--- key is one token; extra selected prose (a provider name, notes) must not
--- be merged into it. Plain long words score lowest: they are usually a
--- name, and only win when nothing key-shaped exists at all.
local function keyStrength(frag)
    if #frag < MIN_KEY_LENGTH then return 0 end
    if frag:sub(1, 3) == "sk-" or frag:sub(1, 4) == "AIza" then return 3 end
    local has_digit = frag:find("%d") ~= nil
    local has_punct = frag:find("[%-%._~%+/=]") ~= nil
    if has_digit and has_punct then return 3 end
    if has_digit or has_punct then return 2 end
    if #frag >= 16 then return 1 end
    return 0
end

--- Pick the single key token: strongest candidate wins, ties go to the
--- token nearest after the URL (then before it). Tokens that are pieces of
--- the URL itself are not candidates.
local function pickKeyToken(tokens, url_idx, url)
    local best, best_strength, best_rank
    local rank = 0
    local function consider(i)
        if i == url_idx then return end
        local frag = keyFragment(tokens[i])
        if frag == "" or url:find(frag, 1, true) then return end
        local strength = keyStrength(frag)
        if strength == 0 then return end
        rank = rank + 1
        if not best or strength > best_strength then
            best, best_strength, best_rank = frag, strength, rank
        end
    end
    for i = (url_idx or 0) + 1, #tokens do consider(i) end
    for i = 1, (url_idx or 1) - 1 do consider(i) end
    return best
end

--- Suggest a wire format: endpoint suffix wins, then well-known hosts and
--- key prefixes, then the OpenAI-compatible default.
local function suggestHandler(url, key)
    local lower = url:lower()
    local function ends_with(suffix)
        return lower:sub(-#suffix) == suffix
    end
    if ends_with("/chat/completions") then return "openai" end
    if ends_with("/responses") then return "responses" end
    if ends_with("/messages") then return "anthropic" end
    if lower:find("v1beta", 1, true) then return "gemini" end
    local host = lower:match("://([^/]+)") or lower:match("^([^/]+)") or ""
    if host:find("anthropic%.") then return "anthropic" end
    if host:find("generativelanguage") then return "gemini" end
    if key:sub(1, 7) == "sk-ant-" then return "anthropic" end
    if key:sub(1, 4) == "AIza" then return "gemini" end
    return "openai"
end

--- Parse a provider or MCP URL and its optional separate key out of selected text.
---@param text string|nil selected text (URL and key, in any order/layout)
---@return table|nil parsed { target, base_url, source_url, api_key, host, suggested_handler }
---@return string|nil err_code "empty" | "no_url" | "no_key" | MCP credential error
function M.parseSelection(text)
    if type(text) ~= "string" or koutil.trim(text) == "" then
        return nil, "empty"
    end
    local tokens = {}
    for token in text:gmatch("%S+") do
        tokens[#tokens + 1] = token
    end
    local url, url_idx = urlFromTokens(tokens)
    if not url then return nil, "no_url" end
    local key = pickKeyToken(tokens, url_idx, url)
    local is_mcp, host = isMcpUrl(url, tokens, url_idx)
    if is_mcp then
        local has_embedded_key = host == "mcp.tavily.com"
                and url:match("[?&]tavilyApiKey=([^&#]+)") ~= nil
            or host == "mcp.exa.ai"
                and url:match("[?&]exaApiKey=([^&#]+)") ~= nil
            or host == "mcp.serpapi.com"
                and serpApiPathCredential(url) == "embedded"
        if key and has_embedded_key then
            return nil, "mcp_key_conflict"
        end
        local final_url, credential_err = addMcpCredential(url, host, key)
        if not final_url then return nil, credential_err end
        return {
            target = "mcp",
            base_url = final_url,
            source_url = url,
            mcp_url = final_url,
            api_key = key,
            host = host or url:match("://([^/]+)") or url,
        }
    end
    if not key then return nil, "no_key" end
    url = url:gsub("/+$", "")
    return {
        target = "provider",
        base_url = url,
        source_url = url,
        api_key = key,
        host = url:match("://([^/]+)") or url:match("^([^/]+)") or url,
        suggested_handler = suggestHandler(url, key),
    }
end

local function maskKey(key)
    if #key <= 8 then return "********" end
    return key:sub(1, 4) .. "..." .. key:sub(-4)
end

local function maskMcpUrl(url, host)
    if host then host = host:lower() end
    local masked = SearchTools.maskUrl(url)
    if host == "mcp.serpapi.com" then
        local origin, path, suffix = masked:match("^(https?://[^/]+)(/[^?#]*)(.*)$")
        if path then
            path = path:gsub("^/([^/]+)/mcp/?$", function()
                return "/********/mcp"
            end)
            return origin .. path .. suffix
        end
    elseif not knownMcpPreset(host) then
        local origin, rest = masked:match("^(https?://[^/]+)(.*)$")
        if origin and rest ~= "" then
            local suffix = rest:match("[?#].*$") or ""
            return origin .. "/***" .. suffix
        end
    end
    return masked
end

--- Radio wizard over the parsed credentials: shows a masked summary and lets
--- the user select an API format or MCP Server before its existing add dialog.
---@param assistant table plugin instance
---@param parsed table parseSelection result
---@return table dialog the wizard widget
function M.showWizard(assistant, parsed)
    local dialog
    local movable
    local frame
    local selected_target = parsed.target or "provider"
    local selected_handler = parsed.suggested_handler
    local function closeDialog()
        UIManager:close(dialog)
    end

    local buttons = {{
        {
            id = "cancel",
            text = _("Cancel"),
            callback = closeDialog,
        },
        {
            id = "ok",
            text = _("OK"),
            is_enter_default = true,
            callback = function()
                local target = selected_target
                local handler = selected_handler
                local mcp_url
                if target == "mcp" then
                    mcp_url = parsed.mcp_url
                    if not mcp_url then
                        local err
                        mcp_url, err = addMcpCredential(
                            parsed.source_url or parsed.base_url, parsed.host, parsed.api_key)
                        if not mcp_url then
                            UIManager:show(InfoMessage:new{
                                icon = "notice-warning",
                                text = (err == "unsupported_mcp_key"
                                    or err == "mcp_key_conflict")
                                    and MCP_KEY_ERROR or PARSE_ERROR,
                            })
                            return
                        end
                    end
                end
                closeDialog()
                UIManager:nextTick(function()
                    if target == "mcp" then
                        SearchRegistry.showWebSearchDialog(assistant, nil,
                            mcpPresetFor(mcp_url, parsed.host))
                    else
                        Registry.showProviderDialog(assistant, parsed.host, handler,
                            parsed.source_url or parsed.base_url, nil, nil, parsed.api_key)
                    end
                end)
            end,
        },
    }}

    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    local width = math.floor(math.min(screen_w, screen_h) * 0.8)
    local inner_width = width - 2 * (Size.padding.default + Size.margin.small)

    dialog = InputContainer:new{ modal = true }
    dialog.onShow = function()
        UIManager:setDirty(dialog, function()
            return "ui", movable and movable.dimen or frame.dimen
        end)
    end
    dialog.onCloseWidget = function()
        UIManager:setDirty(nil, function()
            return "ui", movable and movable.dimen or frame.dimen
        end)
    end

    local radio_buttons = {}
    for _, option in ipairs(HANDLER_OPTIONS) do
        radio_buttons[#radio_buttons + 1] = {{
            text = option.text,
            target = "provider",
            handler = option.handler,
            checked = selected_target == "provider"
                and option.handler == parsed.suggested_handler,
        }}
    end
    radio_buttons[#radio_buttons + 1] = {{
        text = _("MCP Server"),
        target = "mcp",
        checked = selected_target == "mcp",
    }}
    local radio_table = RadioButtonTable:new{
        radio_buttons = radio_buttons,
        width = inner_width,
        face = Font:getFace("cfont", 18),
        zero_sep = true,
        sep_width = 0,
        focused = true,
        scroll = false,
        parent = dialog,
        show_parent = dialog,
        button_select_callback = function(btn)
            selected_target = btn.target
            if btn.target == "provider" then
                selected_handler = btn.handler
            end
        end,
    }

    -- Two zones: what was recognized above the rule, the format choice below.
    local info_lines
    if selected_target == "mcp" then
        info_lines = { T(_("MCP URL: %1"), maskMcpUrl(parsed.base_url, parsed.host)) }
        if parsed.api_key then
            info_lines[#info_lines + 1] = T(_("Key: %1 (%2 characters)"),
                maskKey(parsed.api_key), #parsed.api_key)
        end
    else
        info_lines = {
            T(_("URL: %1"), SearchTools.maskUrl(parsed.source_url or parsed.base_url)),
            T(_("Key: %1 (%2 characters)"), maskKey(parsed.api_key), #parsed.api_key),
        }
    end
    local info_text = table.concat(info_lines, "\n")
    local button_table = ButtonTable:new{
        width = inner_width,
        buttons = buttons,
        zero_sep = true,
        show_parent = dialog,
    }

    frame = FrameContainer:new{
        radius = Size.radius.window,
        bordersize = Size.border.window,
        padding = 0,
        margin = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "left",
            TitleBar:new{
                width = width,
                align = "left",
                with_bottom_line = true,
                title = _("Import from Selected Text"),
                show_parent = dialog,
            },
            FrameContainer:new{
                padding = Size.padding.default,
                margin = Size.margin.small,
                bordersize = 0,
                TextBoxWidget:new{
                    text = info_text,
                    face = Font:getFace("smallinfont"),
                    width = inner_width,
                },
            },
            -- Same inset pattern as showParametersDialog: content rows sit
            -- in a padded frame instead of flush against the window edges.
            -- The frame adds padding+margin around each child, so the child
            -- widths above are sized to inner_width to land on the title width.
            FrameContainer:new{
                padding = Size.padding.default,
                margin = Size.margin.small,
                bordersize = 0,
                LineWidget:new{
                    dimen = Geom:new{ w = inner_width, h = Size.line.thin },
                    background = Blitbuffer.COLOR_DARK_GRAY,
                },
            },
            FrameContainer:new{
                padding = Size.padding.default,
                margin = Size.margin.small,
                bordersize = 0,
                VerticalGroup:new{
                    align = "left",
                    TextBoxWidget:new{
                        text = _("Import as"),
                        face = Font:getFace("xx_smallinfofont"),
                        width = inner_width,
                    },
                    radio_table,
                },
            },
            FrameContainer:new{
                padding = Size.padding.default,
                margin = Size.margin.small,
                bordersize = 0,
                CenterContainer:new{
                    dimen = Geom:new{
                        w = inner_width,
                        h = button_table:getSize().h,
                    },
                    button_table,
                },
            },
        },
    }
    movable = MovableContainer:new{
        frame,
    }
    dialog[1] = CenterContainer:new{
        dimen = Geom:new{ w = screen_w, h = screen_h },
        movable,
    }
    UIManager:show(dialog)
    return dialog
end

--- Parse selected text and open the wizard on success; on failure show why
--- nothing was recognized instead of opening an empty form.
---@param assistant table plugin instance
---@param text string|nil selected text
---@return boolean opened
function M.showFromText(assistant, text)
    local parsed, err = M.parseSelection(text)
    if not parsed then
        UIManager:show(InfoMessage:new{
            icon = "notice-warning",
            text = (err == "unsupported_mcp_key" or err == "mcp_key_conflict")
                and MCP_KEY_ERROR or PARSE_ERROR,
        })
        return false
    end
    M.showWizard(assistant, parsed)
    return true
end

--- Small anchored menu behind the Ask dialog's top-left icon, mirroring
--- ResultViewer:onShowMenu: import a provider or MCP server from the selection,
--- or jump to the existing Provider Settings window.
---@param assistant table plugin instance
---@param anchor_dialog table|nil Ask dialog the menu anchors to
---@param selected_text string|nil text the Ask dialog was opened with
---@return table dialog the menu widget
function M.showProviderMenu(assistant, anchor_dialog, selected_text)
    local dialog
    local function closeAndDismissKeyboard()
        UIManager:close(dialog)
        if anchor_dialog and anchor_dialog.onCloseKeyboard then
            anchor_dialog:onCloseKeyboard()
        end
    end
    local buttons = {
        {{
            text = _("Import from Selected Text"),
            align = "left",
            callback = function()
                closeAndDismissKeyboard()
                M.showFromText(assistant, selected_text)
            end,
        }},
        {{
            text = _("Provider Settings"),
            align = "left",
            callback = function()
                closeAndDismissKeyboard()
                require("dialogs/settings_menu").showProviderDialog(assistant)
            end,
        }},
    }
    dialog = ButtonDialog:new{
        shrink_unneeded_width = true,
        buttons = buttons,
        anchor = function()
            return koutil.tableGetValue(anchor_dialog, "title_bar", "left_button", "image", "dimen")
        end,
    }
    UIManager:show(dialog)
    return dialog
end

return M
