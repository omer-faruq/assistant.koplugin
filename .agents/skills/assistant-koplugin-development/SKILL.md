---
name: assistant-koplugin-development
description: Use when making changes in the assistant.koplugin repository, especially KOReader UI, networking, async work, API handlers, configuration, tests, translations, or releases. Includes project-specific conventions and environment discovery.
---

# assistant.koplugin Development

Follow these conventions when implementing or reviewing code in this plugin.
The plugin targets the latest KOReader stable, currently `2026.07.1`. Locate
the local KOReader installation before relying on its runtime or source tree;
do not assume a platform or install path. Never modify the KOReader
installation or add compatibility code for older versions.

## Environment and upstream API discovery

- Check whether KOReader is installed and determine its actual root from the
  current environment. Use the installed package's file list or executable
  location where available; do not assume `/usr/lib/koreader/`.
- The KOReader-bundled `luajit` is part of that installation. Resolve it from
  the discovered KOReader root; do not assume it exists when KOReader is absent
  or substitute an unrelated system Lua runtime for KOReader tests.
- If no matching local runtime is available, inspect the matching stable
  release on the official `koreader/koreader` GitHub repository, or ask
  DeepWiki about that repository and release when the integration is available.
  Install the matching KOReader package when environment setup is authorized
  and practical. If the target release or API behavior remains uncertain, ask
  rather than guessing.
- When KOReader is installed, inspect its widget and plugin source as the
  primary reference. The installation is read-only.

## Read the relevant project guide

- UI, dialogs, layout, MuPDF rendering: `references/ui-dialogs.md`
- Module ownership, request flow, handlers, config:
  `references/architecture.md`
- Provider/search settings and credential validation:
  `references/registries.md`
- Tests, stubs, headless runtime, and UI test runner: `references/testing.md`
- Project-wide implementation rules and invariants:
  `references/development.md`
- Git, versioning, and release workflow: `references/contributing.md`
- Translation and gettext workflow: `references/translations.md`

These references contain the project's implementation guidance. Read the
relevant reference before changing that area.

## KOReader UI

- Reuse existing plugin scaffolding (`ResultViewer`, `dialogs/dialog.lua`,
  `Registry`) and KOReader widgets. Before building a widget tree, inspect
  current examples under `<KOReader root>/frontend/ui/widget/` and
  `<KOReader root>/plugins/`. If the runtime is not installed, use the matching
  upstream source release instead.
- `InputDialog` always creates an `InputText`; use the established manual
  dialog pattern for checkbox-only or picker forms.
- In hand-built trees, containers need positional children. Modal input
  containers need paint/close hooks that mark the right region dirty. Keep
  widget references local to each dialog, and declare locals before callbacks
  close over them. Give `CheckButton` an explicit width when its parent cannot
  calculate one.
- Put cancel/close buttons on the left and actions on the right. Use
  `Notification:notify(..., Notification.SOURCE_ALWAYS_SHOW)` for transient
  success; show errors and acknowledgements with `InfoMessage`.
- Widget construction alone does not prove a dialog works: repaint it and
  exercise callbacks with `./test/runui.sh`. Prefer visual tests over source
  scans.
- Keep wait screens static unless animation has a clear user benefit. Before
  adding or changing a waiting animation or periodic repaint, read
  `references/development.md`'s scheduled-UI rules and the regression history
  it cites; e-ink refreshes can flash, drain the battery, or starve touch input.
- MuPDF's HTML/CSS renderer is not a browser. Use only its supported properties
  and verify RTL or glyph changes with the UI tests described in
  `references/ui-dialogs.md`.
- Choose UI icons from the measured safe-symbol list in
  `references/ui-dialogs.md`; don't assume a Unicode emoji will render in
  KOReader. For a new glyph, verify it in the actual UI/result-rendering path
  with a KOReader screenshot before adopting it.

## Networking and async work

- Reuse `utils/net.lua` and `api_handlers/base.lua`; do not add parallel socket
  or HTTP plumbing. `NetUtils.httpRequest` is synchronous and must not block
  the UI thread.
- For online user actions, follow the existing
  `NetUtils.runWhenOnlineFast(function() Trapper:wrap(function() ... end) end)`
  call pattern. Keep synchronous request work inside KOReader's trap/subprocess
  helpers so the UI stays responsive and the user can cancel.
- Use `NetUtils.fetchJSON` for JSON endpoints. It runs the request in a
  dismissable subprocess and returns `parsed, nil` or `nil, err`; pass the
  existing trap widget or a loading message where appropriate. For provider
  requests, use `BaseHandler:runNonStreamRequest` or `BaseHandler:makeRequest`
  rather than duplicating cancellation, retry, and error handling.
- Streaming handlers should return the callback produced by
  `BaseHandler:backgroundRequest` unchanged. The querier owns subprocess
  consumption, UI updates, and interruption; inspect `core/querier.lua` before
  changing that flow.
- `UIManager:scheduleIn` returns no task handle. Keep the callback function
  itself for `UIManager:unschedule`. For recurring callbacks, guard both work
  and rescheduling with an active/closed flag; deactivate and unschedule before
  closing or interrupting, and clean up on every completion, cancellation,
  exception, and early return. See `references/development.md` before adding
  any periodic UI update.
- Only yield from the KOReader coroutine/trapper flow that owns the operation.
  Resume through a scheduled UI callback, handle cancellation explicitly, and
  do not let a request or wait outlive its dialog.

## Project invariants

- Read and write effective configuration only through `assistant.config`.
  Provider/search UI CRUD goes through `Registry` / `SearchRegistry`; never
  write their settings keys directly. Never read or edit `configuration.lua`;
  update `configuration.sample.lua` instead.
- Use `rapidjson`; compare JSON null with `rapidjson.null`, and fall back via
  `utils/base.json_default`. Use `koutil.tableGetValue` for nested reads,
  including API responses, so malformed shapes do not crash the request flow.
- Wrap user-facing prose that benefits from localization in `_()`. Keep fixed
  protocol/API names, product names, model identifiers, and code/config
  examples literal when translating them would add no value or could change
  their meaning. Gettext msgids must be ASCII and contain at least one actual
  translatable word; keep emoji, symbols, and non-ASCII punctuation outside
  the translated string. A string of only placeholders, punctuation, and tags
  (e.g. `"%1: %2"`) is not a translation resource — join it with plain
  concatenation outside `_()`. Do not use `_` as a discarded loop variable in
  a body that calls `_()`.
- Keep `main.lua` to KOReader entry points and put behavior in its owning
  module. Follow existing LuaJIT/Lua 5.1 style and return `nil, err` for errors.
- Follow `references/development.md` for the complete invariant list,
  refactoring policy, naming style, and comment conventions.

## Testing

- Prefer behavior/function tests against shipped code: call it with concrete
  inputs and assert the observable result/state/effect. Keep one reason to fail
  per test, use narrow assertions, and keep the suite small and high-signal.
- Do not add source-text scans, code guards, constant/catalog snapshots, or
  prompt/UI copy assertions. They fail on behavior-preserving edits and miss
  real regressions. Only the documented mechanical footgun guards (gettext `_`
  shadowing, ASCII and wordless msgids, cre wrapper bindings) may scan source. Read
  `references/testing.md` before adding or cleaning up tests.

## Verification

- Syntax: `<KOReader root>/luajit -e "assert(loadfile('main.lua'))"` after
  locating the installed KOReader runtime.
- Unit/headless suite: `./test/run.sh` when the required KOReader runtime is
  available. This repository's runner currently expects a particular install
  location; inspect the script if that assumption does not match the host.
- UI: `./test/runui.sh <name>`; visual scripts use
  `SDL_VIDEODRIVER=dummy ./test/runui.sh ui/<script>`
- After Lua code changes, run `./test/run_diagnose.sh` to invoke Lua Language
  Server diagnostics. If it reports that the server is unavailable, use an
  available Lua LSP integration or report that diagnostics could not run; do
  not describe a skipped scan as a pass.
- Before committing, run the full `./test/run.sh`, not just a filtered module.
  Do not use raw `luajit -e "require(...)"` to load UI-touching modules outside
  the test harness.
