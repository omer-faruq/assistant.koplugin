# Translation Workflow

Before editing translation files, read `l10n/README.md` and follow the
`assistant` gettext domain and Makefile workflow.

- Translation generation is developer-run. Never run `make template`, `make
  update`, `make translate`, or `make ai-translate` unless explicitly asked.
- Run `make check-po` only when explicitly requested. `make stats` is
  read-only; after changing many user-facing strings, report the affected
  languages and remaining untranslated/fuzzy entries.
- Decide whether a string benefits from localization before wrapping it in
  `_()`. Keep fixed protocol/API labels and names, product names, model
  identifiers, and code/config examples literal when translating them adds no
  value or could alter their meaning. Localize the surrounding instructions,
  not fixed technical tokens. For example, `OpenAI Chat Completions` and
  `OpenAI Responses` are protocol labels, not translation resources.
- Removing `_()` stops future extraction but does not refresh existing
  catalogues. Only use the approved template/update workflow when explicitly
  requested; never hand-delete `.po` entries or edit generated `.mo` files.
  Check for pre-existing `l10n/` worktree changes before any bulk sync and do
  not overwrite those changes.
- Never hand-edit a `.po` translation to correct its meaning. Empty the
  affected `msgstr` and let the approved translation workflow fill it.
- Keep gettext msgids US-ASCII. Put non-ASCII punctuation, symbols, and emoji
  outside `_()`; `test/test_gettext_ascii_msgids.lua` guards this rule.
- A msgid must contain at least one actual translatable word. Never wrap a
  placeholder/punctuation/tag-only template in `_()` — `"%1: %2"`,
  `"%1: %2 ..."`, `"<b>%1</b>"` have nothing to translate and would enter
  every locale's catalogue as dead entries. Join such values with plain
  concatenation instead (`label .. ": " .. summary`); the same guard test
  flags wordless msgids in shipped sources.
- Never use `_` as a discarded loop variable in a block that calls `_()`;
  `test/test_gettext_loop_shadow.lua` guards this rule.
- After changing msgids or language tables, run the offline `make check-langs`
  check.
- `helper/ai_translate.py` validates placeholder and markup slots; its
  `--check-data` mode backs `make check-langs`. The optional
  `helper/review_translations.py` LLM review can surface wrong-language or
  wrong-meaning entries.
- Put locale-specific terminology, style, and model-confusion notes in
  `l10n/<lang>/ai_note.txt`, not in helper scripts. Use an English language
  name as an additional model anchor when an endonym is ambiguous.
- Translation scripts update `.mo` files in the `assistant` domain; committed
  `.mo` files are part of the plugin.
