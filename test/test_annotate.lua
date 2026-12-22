-- test_annotate.lua
-- Guards feature/annotate.lua: the shared highlight+note save behind the
-- viewer's Annotate button and the Auto-Annotate Translations setting.
--   * add_note: success shape (trimmed note, AnnotationsModified payload)
--     and every failure branch (no ui, empty note, save rejected).
--   * auto_save_translation: the note is the answer alone - no bubble
--     markup, no reasoning fence, no follow-up suggestions - and turns
--     without an assistant answer are not saved at all.
-- The dialog-side auto-annotate gate is not exercised headlessly.
local helper = require("test.helper")
local assert = helper.assert
local Annotate = require("feature/annotate")

-- Shared-process discipline: capture the stubbed UIManager's shows to
-- observe the warning InfoMessages, restore on cleanup.
local UIManager = require("ui/uimanager")
local real_show = UIManager.show
local shown_texts = {}
UIManager.show = function(_, widget)
    shown_texts[#shown_texts + 1] = widget and widget.text or nil
end
local function last_warning()
    return shown_texts[#shown_texts]
end
local function reset()
    shown_texts = {}
end

-- The harness stubs ui/event with a field-less new(); model the real
-- event shape (onName handler + args) so the AnnotationsModified payload
-- can be identified. Restored together with UIManager.show below.
local Event = require("ui/event")
local real_event_new = Event.new
Event.new = function(_, name, ...)
    return { handler = "on" .. name, args = { ... } }
end

local function make_ui()
    return {
        highlight = { saveHighlight = function() return 1 end },
        annotation = { annotations = { {} } },
        handleEvent = function() end,
    }
end

-- handleEvent recorder wrapping a ui table; records the modeled events.
local function record_events(ui)
    local events = {}
    ui.handleEvent = function(_, event)
        events[#events + 1] = event
    end
    return events
end

local function make_history(answer)
    return {
        { role = "system", content = "system prompt" },
        { role = "user", content = "translate this" },
        { role = "assistant", content = answer },
    }
end

local function test(name, fn)
    return { name = name, fn = fn }
end

local tests = {
    test("add_note: saves a trimmed note and fires AnnotationsModified", function()
        reset()
        local ui = make_ui()
        local events = record_events(ui)
        assert.isTrue(Annotate.add_note(ui, "  \nThe Ring was forged. \n"),
            "successful save must return true")
        assert.equal(ui.annotation.annotations[1].note, "The Ring was forged.",
            "the note must be the trimmed text")
        assert.equal(#events, 1, "exactly one event must be fired")
        local payload = events[1].args[1]
        assert.equal(events[1].handler, "onAnnotationsModified",
            "the AnnotationsModified event must be fired")
        assert.equal(payload[1], ui.annotation.annotations[1],
            "the event payload must carry the annotation")
        assert.equal(payload.nb_highlights_added, -1,
            "the highlight count delta must be -1")
        assert.equal(payload.nb_notes_added, 1,
            "the note count delta must be 1")
    end),

    test("add_note: rejects a ui without a highlight module", function()
        reset()
        assert.isFalse(Annotate.add_note(nil, "note"))
        assert.matches(last_warning(), "Highlight functionality not available")
    end),

    test("add_note: rejects an empty note", function()
        reset()
        assert.isFalse(Annotate.add_note(make_ui(), "  \n\t "))
        assert.matches(last_warning(), "No text left to annotate")
    end),

    test("add_note: rejects a note that is not a string", function()
        reset()
        assert.isFalse(Annotate.add_note(make_ui(), nil))
        assert.matches(last_warning(), "No text left to annotate")
    end),

    test("add_note: falls back when saveHighlight refuses", function()
        reset()
        local ui = make_ui()
        ui.highlight.saveHighlight = function() return nil end
        assert.isFalse(Annotate.add_note(ui, "note"))
        assert.matches(last_warning(), "No highlight to annotate")
        assert.equal(ui.annotation.annotations[1].note, nil,
            "no note must be written on failure")
    end),

    test("add_note: falls back when the annotation lookup fails", function()
        reset()
        local ui = make_ui()
        ui.highlight.saveHighlight = function() return 9 end
        assert.isFalse(Annotate.add_note(ui, "note"))
        assert.matches(last_warning(), "No highlight to annotate")
    end),

    test("auto_save: the note is the answer alone, without chrome", function()
        reset()
        local ui = make_ui()
        local events = record_events(ui)
        local answer = "```reasoning\nthink think\n```\n\nThe Ring was forged in Mount Doom.\n\n<suggestions>\n- q1\n</suggestions>"
        local ok, note_text = Annotate.auto_save_translation(ui, make_history(answer))
        assert.isTrue(ok)
        assert.equal(ui.annotation.annotations[1].note, "The Ring was forged in Mount Doom.",
            "the note must carry only the answer body")
        assert.equal(note_text, ui.annotation.annotations[1].note,
            "the returned text is what was saved, so the overlay shows the real note")
        assert.equal(#events, 1, "the save must fire its event")
    end),

    test("auto_save: markdown of the answer survives untouched", function()
        reset()
        local ui = make_ui()
        local answer = "**Forged** in *Mount Doom*.\n\n- to rule them all"
        assert.isTrue(Annotate.auto_save_translation(ui, make_history(answer)))
        assert.equal(ui.annotation.annotations[1].note, answer,
            "answer markdown is the note as-is")
    end),

    test("auto_save: a history without an assistant answer saves nothing", function()
        reset()
        local ui = make_ui()
        local refused = false
        ui.highlight.saveHighlight = function() refused = true end
        local history = {
            { role = "system", content = "system" },
            { role = "user", content = "translate this" },
        }
        assert.isFalse(Annotate.auto_save_translation(ui, history))
        assert.isFalse(refused, "no highlight may be attempted without an answer")
        assert.equal(ui.annotation.annotations[1].note, nil)
    end),

    test("auto_save: an empty answer is rejected as a note", function()
        reset()
        local ui = make_ui()
        assert.isFalse(Annotate.auto_save_translation(ui, make_history("  ")))
        assert.matches(last_warning(), "No text left to annotate")
    end),

    test("auto_save: a nil history is not saved", function()
        reset()
        assert.isFalse(Annotate.auto_save_translation(make_ui(), nil))
    end),

    test("answer_text: renders the answer alone without saving", function()
        reset()
        local answer = "```reasoning\nthink\n```\n\nThe Ring was forged.\n\n<suggestions>\n- q\n</suggestions>"
        assert.equal(Annotate.answer_text(make_history(answer)),
            "The Ring was forged.",
            "compact mode shows the trimmed answer body")
    end),

    test("answer_text: rejects missing and empty answers", function()
        assert.equal(Annotate.answer_text(nil), nil)
        assert.equal(Annotate.answer_text({ { role = "user", content = "hi" } }), nil)
        assert.equal(Annotate.answer_text(make_history("  \n ")), nil)
    end),
}

local result = helper.runTests("annotate", tests)

-- Shared-process cleanup: put the harness stubs back.
UIManager.show = real_show
Event.new = real_event_new
return result
