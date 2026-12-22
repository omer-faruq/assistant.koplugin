-- Dictionary excerpt clipping helpers.

local TextUtils = require("utils/text")

local TermXray = {}

-- Word-class for excerpt snapping: alphanumerics plus the apostrophe and
-- hyphen so hyphenated words and contractions snap as one token.
local function is_excerpt_word_byte(b)
    if not b then return false end
    return string.char(b):match("[%w'%-]") ~= nil
end

-- Clip a dictionary excerpt to `max_len` bytes without leaving a mid-word
-- fragment. CJK text stays cut on the UTF-8 character boundary.
function TermXray.clip_excerpt(text, max_len, side)
    if type(text) ~= "string" or text == "" then return text or "" end
    if type(max_len) ~= "number" or max_len < 1 then return text end
    if #text <= max_len then return text end

    if side == "head" then
        local clipped = TextUtils.truncateToHeadUtf8Safe(text, max_len)
        if clipped == "" then return clipped end
        local last = clipped:byte(#clipped)
        local after = text:byte(#clipped + 1)
        if is_excerpt_word_byte(last) and is_excerpt_word_byte(after) then
            local snapped = clipped:gsub("%s*%S+$", "")
            if snapped:match("^%s*$") then
                return clipped
            end
            return snapped
        end
        return clipped
    end

    local clipped = TextUtils.truncateToTailUtf8Safe(text, max_len)
    if clipped == "" then return clipped end
    local first = clipped:byte(1)
    local before = text:byte(#text - #clipped)
    if is_excerpt_word_byte(first) and is_excerpt_word_byte(before) then
        local snapped = clipped:gsub("^%S+%s*", "")
        if snapped:match("^%s*$") then
            return clipped
        end
        return snapped
    end
    return clipped
end

return TermXray
