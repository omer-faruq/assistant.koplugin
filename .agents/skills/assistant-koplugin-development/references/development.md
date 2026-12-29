# Development Rules

## Project principles

- Prefer existing project or KOReader capabilities before adding dependencies.
  Check the relevant Skill reference, upstream source, and type definitions
  before implementing a helper.
- Choose durable designs and follow mature patterns from KOReader plugins and
  widgets.
- The plugin ships and updates atomically. Internal APIs may be changed freely;
  update all call sites together. Do not preserve internal compatibility,
  version fallbacks, migrations, or shims.
- Target the latest stable KOReader release specified by the project. Do not
  adapt code to old or hypothetical APIs.

## Repository and secrets

- Never read or modify `configuration.lua`; it is gitignored and may contain
  real credentials. Update `configuration.sample.lua` for template changes.
- Keep upstream KOReader files read-only.
- Exclude `l10n/` from ordinary code searches and reads. For translation work,
  follow `translations.md` and read `l10n/README.md` first.

## Module boundaries and dependencies

- `main.lua` contains KOReader entry points only: initialization, menu/action
  registration, lifecycle callbacks, event handlers, and configuration guards.
  Put behavior in the owning module; avoid thin Assistant delegates.
- Require the owning module directly. Split modules by domain and keep
  responsibilities explicit.
- Where a top-level require would create a cycle or break headless loads, use a
  function-local require following the existing project pattern.
- Reuse KOReader helpers when available in the discovered installation or
  matching upstream source. Remove a local helper when replacing it with an
  upstream helper.

## Configuration and registries

- Read and write effective `CONFIGURATION` only through `assistant.config`
  getters and mutators. Do not access `CONFIGURATION.features` or
  `provider_settings` directly.
- Provider and search UI CRUD goes through `Registry` and `SearchRegistry`.
  Never write `ui_providers` or `ui_search_tools` settings directly.
- Credential/URL fields are trimmed and validated in
  `Registry.validate` / `SearchRegistry.validate`; do not normalize them in
  handlers or while building headers. See `registries.md`.

## Data, errors, and formatting

- Use `rapidjson`, never `dkjson` or `cjson`. JSON null is `rapidjson.null`;
  compare against both `nil` and `rapidjson.null`, and use
  `utils/base.json_default` for defaults.
- Use `koutil.tableGetValue(t, ...)` for nested reads, including API responses.
  Do not chain unchecked table fields. `koutil.tableMerge(t1, t2)` mutates
  `t1` and returns `nil`.
- Return `nil, err` for errors (or `false, err` for HTTP helpers); callers
  check the first return value.
- Use `T = require("ffi/util").template`. Format bold runs through
  `utils/text.bold_format(T(_("<b>Header:</b> %1"), value))`.
- Store non-serialized message metadata with `utils/base.set_attr` and
  `utils/base.get_attr`.
- String matching: KOReader offers no general regex API to plugins. A
  requirement phrased as a regex should be translated to an equivalent
  Lua pattern first; Lua patterns / plain `find(..., true)` suffice for
  plugin string work.
  Crengine's SRELL regex is reachable only through an open document's
  `findText`/`checkRegex`, and the bundled LPeg (`common/lpeg.so` +
  `re.lua`) is a PEG engine with a regex-like front-end, not a regex
  engine; it measured roughly 8x slower than plain finds on short URL
  matching (~350ns vs ~45ns per match, local LuaJIT micro-benchmark),
  with extra load risk. Benchmark before reaching for either.
- Wrap user-facing prose that benefits from localization in `_()` and plurals
  in `N_()`. Keep fixed protocol/API names, product names, model identifiers,
  and code/config examples literal when translation would add no value or could
  change their meaning. Gettext msgids must contain only ASCII human-readable
  words and the custom `<b>` tag, and must contain at least one actual word —
  never put Unicode punctuation, symbols, emoji, or real markup inside a msgid,
  and never wrap a template of only placeholders, punctuation, and tags
  (`"%1: %2"`, `"%1 - %2 ..."`) in `_()`: it has nothing to translate. Build
  real markup outside gettext with `T()` placeholders or concatenation, join
  placeholder-only values with plain concatenation, and keep translated
  templates contiguous inside `T(_("..."))`.
- Never use `_` as a discarded loop variable in a body that calls `_()`; it
  shadows the gettext function. The ASCII/wordless-msgid and loop-shadow
  rules are guarded by `test/test_gettext_ascii_msgids.lua` and
  `test/test_gettext_loop_shadow.lua`.
- Those source-text mechanics are intentional literal source guards; do
  not treat them as a precedent for adding general code guards. See
  `references/testing.md` for the behavior-first testing rules.

## UI and notifications

- Dialog cancellation/close actions go on the left; primary actions go on the
  right. Use Title Case labels, leaving short words such as `to`, `for`, `as`,
  `and`, and `in` lowercase.
- Use `Notification:notify(msg, Notification.SOURCE_ALWAYS_SHOW)` for
  transient success. Show errors, failures, and acknowledgements with
  `UIManager:show(InfoMessage:new{...})`.
- Prefer existing dialog and result-viewer scaffolding. See `ui-dialogs.md`
  before building widget trees.

### Scheduled UI callbacks, animations, and refreshes

- Wait screens should be static by default. Add a spinner or periodic repaint
  only for a clear user benefit; do not animate merely to fill the wait.
- Before changing a timer-driven UI, inspect the matching KOReader
  `ui/uimanager.lua` and device refresh code. Understand how `scheduleIn`,
  `unschedule`, dirty regions, repaint, and `handleInput` interact; a timer
  callback is not independent of rendering or input polling.
- `UIManager:scheduleIn` returns no handle. Preserve the callback function and
  pass that same function to `UIManager:unschedule`. For a recurring callback,
  keep an explicit active/closed flag, check it before doing UI work and before
  scheduling the next tick, and deactivate it before unscheduling.
- A dialog owns its scheduled work. Stop and unschedule callbacks before
  closing the dialog or interrupting its operation, and on every terminal path:
  first content, normal completion, user cancellation, errors, empty/tool-only
  results, exceptions, and early returns. Do not rely on the happy path or on
  closing a widget to cancel its timers.
- Invalidate only the smallest region that changed; do not repaint a whole
  dialog for a small animated glyph. E-ink refreshes can block for longer than
  a timer interval. Repeated dirtying can keep UIManager's task loop busy,
  delay touch polling, and prevent suspend even when the callback interval
  looks modest. Choose an interval based on measured device behavior, not
  desktop assumptions.

The regression history is instructive: `5873802` introduced waiting animation
in both non-stream and stream paths; PR #175 (`37f382a`) removed the flashing
non-stream animation but left the stream path. `7d0f22b` fixed the recurring
callback that `scheduleIn` had failed to cancel, which kept Kobo's EPD timer
active during suspend. `624ddf7` fixed touch/input starvation caused by frequent
whole-dialog refreshes on a slow e-ink display. Review these changes before
reintroducing timer-driven waiting UI; fixing one path does not establish that
parallel UI paths are safe.

## Lua style and comments

- Target Lua 5.1 / LuaJIT 2.1. Accumulate text in a `string.buffer`
  (`strbuf.new()` + `put()`) wherever possible — logs, transcripts, streamed
  chunks, multi-part bodies — instead of a line table joined with
  `table.concat` or repeated `..` concatenation; it avoids quadratic copying
  in hot loops. Peek at a live buffer with `tostring(buf)`; use `get()` only
  when consuming it for good, since it empties the buffer.
- Use four spaces, never tabs (vendored `lib/` retains upstream formatting).
- Name modules and functions in `snake_case`, classes in `PascalCase`, methods
  in `camelCase`, and constants in `UPPER_CASE`.
- New functions with more than three parameters document every parameter and
  return value in EmmyLua style (`---@param name type description`,
  `---@return type description`).
- Comments describe current behavior, not history. Keep doc comments to 1-3
  lines and inline comments only where the code cannot express the reason.
  Delete comments that merely restate code.
