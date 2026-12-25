-- test_prompts.lua
-- Behavior tests for core/prompts.lua:
--   * deep-merge override semantics via M.getMergedPrompts
--   * sorting, filtering and web-search labels via M.getSortedPrompts
--   * the two global feature switches (isSuggestionsEnabled / isWebSearchEnabled)
--   * AI Dictionary section resolution and prompt-builder mechanics
-- Chapter and page-text extraction are covered by test_chapter_context.lua.
local helper = require("test.helper")
local assert = helper.assert
local M = require("core/prompts")

local function test(name, fn)
    return { name = name, fn = fn }
end

-- Fake LuaSettings returning a fixed value for one key.
local function settingsWith(value, key)
    return {
        readSetting = function(_, k, def)
            if k == key then return value end
            return def
        end,
    }
end

local function assert_sections(actual, expected)
    assert.equal(#actual, #expected)
    for i = 1, #expected do
        assert.equal(actual[i], expected[i])
    end
end

local function section_header_map()
    local headers = {}
    for i, sec in ipairs(M.dict_sections) do
        headers[sec.id] = sec.header
    end
    return headers
end

local tests = {

    -- =========================================================================
    -- 1. Deep-merge override semantics
    -- =========================================================================

    test("getMergedPrompts: field-level merge (explain flipped to false)", function()
        local merged = M.getMergedPrompts({ explain = { include_book_metadata_context = false } })
        assert.equal(merged.explain.include_book_metadata_context, false,
            "explain.include_book_metadata_context should be overridden to false")
        -- other fields preserved (field-level merge, not whole-entry replace)
        assert.notNil(merged.explain.text, "explain.text should be preserved")
        assert.notNil(merged.explain.order, "explain.order should be preserved")
    end),

    test("getMergedPrompts: explicit true override is applied", function()
        local merged = M.getMergedPrompts({ vocabulary = { include_book_metadata_context = true } })
        assert.equal(merged.vocabulary.include_book_metadata_context, true,
            "vocabulary.include_book_metadata_context should be overridden to true")
        assert.notNil(merged.vocabulary.text, "vocabulary.text should be preserved")
    end),

    test("includeBookMetadataContext: new key, alias fallback, new key wins", function()
        assert.isTrue(M.includeBookMetadataContext({ include_book_metadata_context = true }))
        assert.isFalse(M.includeBookMetadataContext({ include_book_metadata_context = false }))
        assert.isFalse(M.includeBookMetadataContext({}))
        assert.isFalse(M.includeBookMetadataContext(nil))
        -- Deprecated alias used only when the new key is unset.
        assert.isTrue(M.includeBookMetadataContext({ use_book_context = true }))
        assert.isFalse(M.includeBookMetadataContext({ use_book_context = false }))
        assert.isFalse(M.includeBookMetadataContext({
            include_book_metadata_context = false, use_book_context = true }))
        assert.isTrue(M.includeBookMetadataContext({
            include_book_metadata_context = true, use_book_context = false }))
    end),

    test("resolveBookTools: explicit value wins, fallback otherwise", function()
        assert.isTrue(M.resolveBookTools({ use_book_tools = true }, false))
        assert.isFalse(M.resolveBookTools({ use_book_tools = false }, true))
        assert.isTrue(M.resolveBookTools({}, true))
        assert.isFalse(M.resolveBookTools({}, false))
        assert.isFalse(M.resolveBookTools(nil, nil))
        -- Independent of the metadata prepend: Dictionary tools on, metadata off.
        local merged = M.getMergedPrompts(nil)
        assert.isTrue(M.resolveBookTools(merged.dictionary, false))
        assert.isFalse(M.includeBookMetadataContext(merged.dictionary))
        assert.isFalse(M.resolveBookTools(merged.translate, false))
        assert.isTrue(M.resolveBookTools(merged.explain, false))
    end),

    test("getMergedPrompts: each call uses the supplied configuration", function()
        local first = M.getMergedPrompts({ explain = { text = "First label" } })
        local second = M.getMergedPrompts({ explain = { text = "Second label" } })
        assert.equal("First label", first.explain.text)
        assert.equal("Second label", second.explain.text)
    end),

    test("getMergedPrompts: callers receive isolated prompt tables", function()
        local configured = { explain = { text = "Configured label" } }
        local merged = M.getMergedPrompts(configured)
        merged.explain.user_input = "question-specific"
        merged.vocabulary.user_input = "also question-specific"
        assert.equal(nil, M.builtin_prompts.explain.user_input)
        assert.equal(nil, M.builtin_prompts.vocabulary.user_input)
        assert.equal(nil, configured.explain.user_input)
    end),

    -- =========================================================================
    -- 2. Sorting, filtering and labels
    -- =========================================================================

    test("getSortedPrompts: filters and web-search labels apply per call", function()
        local prompts = {
            visible = { text = "Visible", order = 20, use_websearch = true },
            hidden = { text = "Hidden", order = 10, visible = false },
            first = { text = "First", order = 1 },
        }
        local all = M.getSortedPrompts(prompts, nil, false)
        assert.equal(#all, 3)
        assert.equal(all[1].idx, "first")
        assert.equal(all[2].idx, "hidden")
        assert.equal(all[3].idx, "visible")

        local visible = M.getSortedPrompts(prompts, function(prompt)
            return prompt.visible ~= false
        end, false)
        assert.equal(#visible, 2)
        assert.equal(visible[1].idx, "first")
        assert.equal(visible[2].idx, "visible")

        local with_search = M.getSortedPrompts(prompts, function(_, idx)
            return idx == "visible"
        end, true)
        local without_search = M.getSortedPrompts(prompts, function(_, idx)
            return idx == "visible"
        end, false)
        assert.equal(#with_search, 1)
        assert.equal(#without_search, 1)
        assert.equal(M.WEBSEARCH_ICON .. "Visible", with_search[1].text)
        assert.equal("Visible", without_search[1].text)
    end),

    -- =========================================================================
    -- 3. Feature switches: M.isSuggestionsEnabled
    -- =========================================================================

    test("isSuggestionsEnabled: global true, no prompt_config -> built-in default", function()
        -- With no per-prompt override, the default prompt config decides.
        assert.isTrue(M.isSuggestionsEnabled(settingsWith(true, "auto_prompt_suggest"), nil))
    end),

    test("isSuggestionsEnabled: explicit false overrides the global true", function()
        assert.isFalse(M.isSuggestionsEnabled(settingsWith(true, "auto_prompt_suggest"),
            { show_suggestions = false }),
            "an explicit per-prompt false must win over the global true")
    end),

    test("isSuggestionsEnabled: explicit true overrides the global true", function()
        assert.isTrue(M.isSuggestionsEnabled(settingsWith(true, "auto_prompt_suggest"),
            { show_suggestions = true }))
    end),

    test("isSuggestionsEnabled: the global switch gates every prompt_config", function()
        local off = settingsWith(false, "auto_prompt_suggest")
        assert.isFalse(M.isSuggestionsEnabled(off, { show_suggestions = true }),
            "no prompt_config may re-enable suggestions while the global switch is off")
        assert.isFalse(M.isSuggestionsEnabled(off, nil))
        -- An unset global switch (readSetting default false) is off too.
        assert.isFalse(M.isSuggestionsEnabled({ readSetting = function(_, _, def) return def end },
            { show_suggestions = true }))
    end),

    test("isSuggestionsEnabled: a missing setting reads as off", function()
        local unset = { readSetting = function(_, _, def) return def end }
        assert.isFalse(M.isSuggestionsEnabled(unset, nil))
        assert.isFalse(M.isSuggestionsEnabled(unset, { show_suggestions = true }))
    end),

    -- =========================================================================
    -- 4. Feature switches: M.isWebSearchEnabled
    -- =========================================================================

    test("isWebSearchEnabled: 'none' disables", function()
        assert.isFalse(M.isWebSearchEnabled(settingsWith("none", "use_websearch")))
    end),

    test("isWebSearchEnabled: an unset setting disables", function()
        local unset = { readSetting = function(_, _, def) return def end }
        assert.isFalse(M.isWebSearchEnabled(unset))
    end),

    test("isWebSearchEnabled: the builtin engine enables", function()
        assert.isTrue(M.isWebSearchEnabled(settingsWith("builtin", "use_websearch")))
    end),

    test("isWebSearchEnabled: an MCP server id enables", function()
        assert.isTrue(M.isWebSearchEnabled(settingsWith("mcp:1", "use_websearch")))
        assert.isTrue(M.isWebSearchEnabled(settingsWith("mcp:file:exa", "use_websearch")))
    end),

    -- Failing closed is the whole point of the predicate: an unrecognized value
    -- must never route book text and questions to a search provider.
    test("isWebSearchEnabled: an unknown key disables", function()
        assert.isFalse(M.isWebSearchEnabled(settingsWith("nonexistent", "use_websearch")),
            "an unrecognized value must not enable web search")
    end),

    test("isWebSearchEnabled: the whitelist is exact (near misses disable)", function()
        assert.isFalse(M.isWebSearchEnabled(settingsWith("tavily", "use_websearch")))
        assert.isFalse(M.isWebSearchEnabled(settingsWith("serpapi ", "use_websearch")))
        assert.isFalse(M.isWebSearchEnabled(settingsWith(" builtin", "use_websearch")))
        assert.isFalse(M.isWebSearchEnabled(settingsWith("BUILTIN", "use_websearch")))
        assert.isFalse(M.isWebSearchEnabled(settingsWith("", "use_websearch")))
        assert.isFalse(M.isWebSearchEnabled(settingsWith(nil, "use_websearch")))
        assert.isFalse(M.isWebSearchEnabled(settingsWith(false, "use_websearch")))
    end),



    -- =========================================================================
    -- 5. AI Dictionary section resolution and prompt builder
    -- =========================================================================

    test("presetToMap: maps every section in the preset", function()
        local map = M.presetToMap("standard")
        local count = 0
        for id, enabled in pairs(map) do
            assert.isTrue(enabled, id .. " should map to true")
            count = count + 1
        end
        assert.equal(count, #M.dict_presets.standard)
        for i, id in ipairs(M.dict_presets.standard) do
            assert.isTrue(map[id], id .. " should be enabled")
        end
    end),

    test("resolveDictSections: default returns the standard preset", function()
        local settings = { readSetting = function(_, _, def) return def end }
        assert_sections(M.resolveDictSections(settings), M.dict_presets.standard)
    end),

    test("resolveDictSections: full preset returns the full preset", function()
        local settings = {
            readSetting = function(_, key, def)
                if key == "dict_output_preset" then return "full" end
                return def
            end,
        }
        assert_sections(M.resolveDictSections(settings), M.dict_presets.full)
    end),

    test("resolveDictSections: custom reads the saved section map", function()
        local settings = {
            readSetting = function(_, key, def)
                if key == "dict_output_preset" then return "custom" end
                if key == "dict_output_sections" then return { meaning = true } end
                return def
            end,
        }
        local result = M.resolveDictSections(settings)
        assert.equal(#result, 1)
        assert.equal(result[1], "meaning")
    end),

    test("resolveDictSections: custom with empty map falls back to standard", function()
        local settings = {
            readSetting = function(_, key, def)
                if key == "dict_output_preset" then return "custom" end
                if key == "dict_output_sections" then return {} end
                return def
            end,
        }
        assert_sections(M.resolveDictSections(settings), M.dict_presets.standard)
    end),

    test("build_dict_prompt: includes only the requested sections", function()
        local headers = section_header_map()
        local enabled = { meaning = true, translation = true }
        local prompt = M.build_dict_prompt({ "meaning", "translation" })
        for _, sec in ipairs(M.dict_sections) do
            local present = prompt:find(headers[sec.id], 1, true) ~= nil
            if enabled[sec.id] then
                assert.isTrue(present, sec.id .. " section header should be present")
            else
                assert.isFalse(present, sec.id .. " section header should be omitted")
            end
        end
    end),

    test("build_dict_prompt: full preset includes every section", function()
        local headers = section_header_map()
        local prompt = M.build_dict_prompt(M.dict_presets.full)
        for i, id in ipairs(M.dict_presets.full) do
            assert.isTrue(prompt:find(headers[id], 1, true) ~= nil,
                id .. " section header should be present")
        end
    end),

    test("build_dict_prompt: keeps caller placeholders", function()
        local prompt = M.build_dict_prompt(M.dict_presets.standard)
        assert.matches(prompt, "{word}", "word placeholder missing")
        assert.matches(prompt, "{context}", "context placeholder missing")
        assert.matches(prompt, "{language}", "language placeholder missing")
    end),

    test("build_dict_prompt: concise modifies the prompt without dropping sections", function()
        local standard = M.build_dict_prompt(M.dict_presets.standard)
        local concise = M.build_dict_prompt(M.dict_presets.standard, { concise = true })
        assert.isTrue(concise ~= standard, "concise option must change the prompt")
        local headers = section_header_map()
        for i, id in ipairs(M.dict_presets.standard) do
            assert.isTrue(concise:find(headers[id], 1, true) ~= nil,
                id .. " section header should survive concise mode")
        end
    end),

    test("withBookToolsGuidance: enabled appends, disabled is unchanged", function()
        assert.equal("SYS", M.withBookToolsGuidance("SYS", false))
        local enabled = M.withBookToolsGuidance("SYS", true)
        assert.isTrue(enabled:sub(1, 3) == "SYS", "existing prompt must be kept first")
        assert.isTrue(enabled:find("book tools", 1, true) ~= nil, "guidance missing")
        assert.isTrue(M.withBookToolsGuidance(nil, true):find("book tools", 1, true) ~= nil)
        assert.equal("", M.withBookToolsGuidance(nil, false))
    end),

    test("withResponseLanguage appends the configured language", function()
        local out = M.withResponseLanguage("SYS", "Spanish")
        assert.isTrue(out:sub(1, #"SYS") == "SYS", "existing prompt must be kept")
        assert.isTrue(out:find("Spanish", 1, true) ~= nil, "configured language missing")
        local fallback = M.withResponseLanguage(nil, nil)
        assert.isTrue(fallback:find("English", 1, true) ~= nil, "nil language must fall back")
        local empty = M.withResponseLanguage("SYS", "")
        assert.isTrue(empty:find("English", 1, true) ~= nil, "empty language must fall back")
    end),
}

return helper.runTests("core/prompts.lua", tests)
