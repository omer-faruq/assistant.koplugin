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
- Credential fields are trimmed and validated in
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
- Wrap user-facing strings in `_()` and plurals in `N_()`. Gettext msgids must
  contain only ASCII human-readable words and the custom `<b>` tag; never put
  Unicode punctuation, symbols, emoji, or real markup inside a msgid. Build
  real markup outside gettext with `T()` placeholders or concatenation, and
  keep translated templates contiguous inside `T(_("..."))`.
- Never use `_` as a discarded loop variable in a body that calls `_()`; it
  shadows the gettext function. The ASCII and loop-shadow rules are guarded by
  `test/test_gettext_ascii_msgids.lua` and `test/test_gettext_loop_shadow.lua`.

## UI and notifications

- Dialog cancellation/close actions go on the left; primary actions go on the
  right. Use Title Case labels, leaving short words such as `to`, `for`, `as`,
  `and`, and `in` lowercase.
- Use `Notification:notify(msg, Notification.SOURCE_ALWAYS_SHOW)` for
  transient success. Show errors, failures, and acknowledgements with
  `UIManager:show(InfoMessage:new{...})`.
- Prefer existing dialog and result-viewer scaffolding. See `ui-dialogs.md`
  before building widget trees.

## Lua style and comments

- Target Lua 5.1 / LuaJIT 2.1. Use `string.buffer` in hot loops.
- Use four spaces, never tabs (vendored `lib/` retains upstream formatting).
- Name modules and functions in `snake_case`, classes in `PascalCase`, methods
  in `camelCase`, and constants in `UPPER_CASE`.
- New functions with more than three parameters document every parameter and
  return value in EmmyLua style (`---@param name type description`,
  `---@return type description`).
- Comments describe current behavior, not history. Keep doc comments to 1-3
  lines and inline comments only where the code cannot express the reason.
  Delete comments that merely restate code.
