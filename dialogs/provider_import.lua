-- Import a provider from selected text: parse an API URL + API key out of a
-- text selection (typically a txt file the user prepared), let the user pick
-- the wire format in a radio wizard, then hand off to the existing
-- add-provider dialog pre-filled with the parsed credentials.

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

local M = {}

local MIN_KEY_LENGTH = 8

-- Tokens that label the following URL/key rather than being part of the key.
local LABEL_TOKENS = {
    api = true, key = true, apikey = true, api_key = true, token = true,
    secret = true, url = true, base = true, base_url = true,
    endpoint = true, address = true, provider = true,
}

local HANDLER_OPTIONS = {
    { handler = "openai", text = _("OpenAI Chat Completions") },
    { handler = "responses", text = _("OpenAI Responses") },
    { handler = "anthropic", text = _("Anthropic Messages") },
    { handler = "gemini", text = _("Gemini") },
}

local PARSE_ERRORS = {
    empty = _("Select the API URL and API key text first, then tap AI Assistant again."),
    no_url = _("No API URL found in the selected text. Select the address (containing /v1) together with the API key."),
    no_key = _("No API key found next to the API URL in the selected text. Select the address and the API key together."),
}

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
--- the token carries neither a scheme nor a /v1 path segment.
local function urlFromToken(token)
    local start_at = token:find("https?://")
    local url
    if start_at then
        url = token:sub(start_at)
    else
        local v1_at = token:find("/v1", 1, true) or token:find("v1beta", 1, true)
        if not v1_at then return nil end
        local first = v1_at
        while first > 1 and token:sub(first - 1, first - 1):match("[%w%._~%+%-]") do
            first = first - 1
        end
        url = "https://" .. token:sub(first)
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
    if LABEL_TOKENS[bare:lower()] then return "" end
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

--- Parse an API base URL and key out of selected text.
---@param text string|nil selected text (URL and key, in any order/layout)
---@return table|nil parsed { base_url, api_key, host, suggested_handler }
---@return string|nil err_code "empty" | "no_url" | "no_key"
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
    if not key then return nil, "no_key" end
    url = url:gsub("/+$", "")
    return {
        base_url = url,
        api_key = key,
        host = url:match("://([^/]+)") or url:match("^([^/]+)") or url,
        suggested_handler = suggestHandler(url, key),
    }
end

local function maskKey(key)
    if #key <= 8 then return "********" end
    return key:sub(1, 4) .. "..." .. key:sub(-4)
end

--- Radio wizard over the parsed credentials: shows what was recognized
--- (URL in full, key masked) and lets the user pick the wire format before
--- the existing add-provider dialog opens with the fields pre-filled.
---@param assistant table plugin instance
---@param parsed table parseSelection result
---@return table dialog the wizard widget
function M.showWizard(assistant, parsed)
    local dialog
    local movable
    local frame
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
                local handler = selected_handler
                closeDialog()
                UIManager:nextTick(function()
                    Registry.showProviderDialog(assistant, parsed.host, handler,
                        parsed.base_url, nil, nil, parsed.api_key)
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
            handler = option.handler,
            checked = option.handler == parsed.suggested_handler,
        }}
    end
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
            selected_handler = btn.handler
        end,
    }

    -- Two zones: what was recognized above the rule, the format choice below.
    local info_text = table.concat({
        T(_("URL: %1"), parsed.base_url),
        T(_("Key: %1 (%2 characters)"), maskKey(parsed.api_key), #parsed.api_key),
    }, "\n")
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
                title = _("Add Provider from Selected Text"),
                show_parent = dialog,
            },
            FrameContainer:new{
                padding = Size.padding.default,
                margin = Size.margin.small,
                bordersize = 0,
                TextBoxWidget:new{
                    text = info_text,
                    face = Font:getFace("xx_smallinfofont"),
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
                        text = _("Choose the API format this provider uses."),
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
    local parsed, err_code = M.parseSelection(text)
    if not parsed then
        UIManager:show(InfoMessage:new{
            icon = "notice-warning",
            text = PARSE_ERRORS[err_code] or PARSE_ERRORS.no_url,
        })
        return false
    end
    M.showWizard(assistant, parsed)
    return true
end

--- Small anchored menu behind the Ask dialog's top-left icon, mirroring
--- ResultViewer:onShowMenu: import a provider from the current selection,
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
            text = _("Add Provider from Text"),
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
