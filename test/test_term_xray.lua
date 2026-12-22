-- Dictionary excerpt clipping: word-boundary snapping, byte budgets, and
-- CJK fallback to character-boundary truncation.
local helper = require("test.helper")
local assert = helper.assert
local TermXray = require("feature/term_xray")
local TextUtils = helper.TextUtils
local util = require("util")

local function test(name, fn)
    return { name = name, fn = fn }
end

-- True when `s` is well-formed UTF-8 (a replacement sentinel must not appear).
local function is_valid_utf8(s)
    return util.fixUtf8(s, "\1") == s
end

local tests = {
    test("clip_excerpt: mid-word cuts never split a word in the excerpt header", function()
        local prev = "text before " .. string.rep("lorem ipsum dolor ", 6) .. "said for him"
        local next_ctx = "worldwide " .. string.rep("amet consectetur ", 6) .. "after"
        local prev_lim = TermXray.clip_excerpt(prev, 100, "tail")
        local next_lim = TermXray.clip_excerpt(next_ctx, 100, "head")
        local header = "... " .. prev_lim .. " **word** " .. next_lim .. " ..."

        assert.isTrue(#prev_lim <= 100, "prev excerpt must stay within budget")
        assert.isTrue(#next_lim <= 100, "next excerpt must stay within budget")
        assert.isTrue(is_valid_utf8(header), "excerpt header must be valid UTF-8")
        if #prev > 100 then
            local before = prev:sub(#prev - #prev_lim, #prev - #prev_lim)
            local first = prev_lim:sub(1, 1)
            local both_word = before:match("[%w'%-]") and first:match("[%w'%-]")
            assert.isTrue(not both_word, "prev excerpt must start on a word boundary")
        end
        if #next_ctx > 100 then
            local last = next_lim:sub(-1)
            local after = next_ctx:sub(#next_lim + 1, #next_lim + 1)
            local both_word = last:match("[%w'%-]") and after:match("[%w'%-]")
            assert.isTrue(not both_word, "next excerpt must end on a word boundary")
        end
    end),

    test("clip_excerpt tail: cut inside a word snaps to the next whole word", function()
        assert.equal(TermXray.clip_excerpt("ab for him", 5, "tail"), "him")
        assert.equal(TermXray.clip_excerpt("ab for him", 6, "tail"), "him")
    end),

    test("clip_excerpt head: cut inside a word snaps back to the previous word", function()
        assert.equal(TermXray.clip_excerpt("hello world", 8, "head"), "hello")
        assert.equal(TermXray.clip_excerpt("hi world", 5, "head"), "hi")
    end),

    test("clip_excerpt: clean cuts at spaces are unchanged", function()
        assert.equal(TermXray.clip_excerpt("aa bb cc", 5, "tail"), "bb cc")
        assert.equal(TermXray.clip_excerpt("aa bb cc", 5, "head"), "aa bb")
    end),

    test("clip_excerpt: short strings are returned unchanged", function()
        assert.equal(TermXray.clip_excerpt("abc", 100, "tail"), "abc")
        assert.equal(TermXray.clip_excerpt("abc", 100, "head"), "abc")
        assert.equal(TermXray.clip_excerpt("abc", 3, "tail"), "abc")
        assert.equal(TermXray.clip_excerpt("abc", 3, "head"), "abc")
    end),

    test("clip_excerpt: hyphen and apostrophe count as word characters", function()
        assert.equal(TermXray.clip_excerpt("self-esteem hi", 5, "tail"), "hi")
        assert.equal(TermXray.clip_excerpt("hi don't", 5, "head"), "hi")
    end),

    test("clip_excerpt: single over-long token falls back to un-snapped", function()
        assert.equal(TermXray.clip_excerpt("abcdefghij", 5, "tail"), "fghij")
        assert.equal(TermXray.clip_excerpt("abcdefghij", 5, "head"), "abcde")
    end),

    test("clip_excerpt: CJK cuts on the character boundary within budget", function()
        local cjk = string.rep("中", 40)
        local tail = TermXray.clip_excerpt(cjk, 100, "tail")
        local head = TermXray.clip_excerpt(cjk, 100, "head")
        assert.equal(tail, TextUtils.truncateToTailUtf8Safe(cjk, 100))
        assert.equal(head, TextUtils.truncateToHeadUtf8Safe(cjk, 100))
        assert.isTrue(#tail <= 100, "tail excerpt must stay within budget")
        assert.isTrue(#head <= 100, "head excerpt must stay within budget")
        assert.isTrue(#tail < #cjk, "tail excerpt must be truncated")
        assert.isTrue(#head < #cjk, "head excerpt must be truncated")
    end),

    test("clip_excerpt: never longer than the UTF-8-safe truncation", function()
        local prev = "lorem ipsum dolor sit amet consectetur adipiscing elit sed do"
        local next_ctx = "eiusmod tempor incididunt ut labore et dolore magna aliqua"
        for k = 1, 59 do
            local tail = TermXray.clip_excerpt(prev, k, "tail")
            local head = TermXray.clip_excerpt(next_ctx, k, "head")
            assert.isTrue(#tail <= #TextUtils.truncateToTailUtf8Safe(prev, k),
                "tail clip must not exceed the UTF-8-safe truncation")
            assert.isTrue(#head <= #TextUtils.truncateToHeadUtf8Safe(next_ctx, k),
                "head clip must not exceed the UTF-8-safe truncation")
        end
    end),
}

return helper.runTests("term_xray", tests)
