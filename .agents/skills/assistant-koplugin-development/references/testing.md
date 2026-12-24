# Testing

The suite runs inside KOReader's LuaJIT runtime via `setupkoenv` with UI modules mocked, so no device or GUI is needed.

## Commands

- All modules: `./test/run.sh`
- Single module: `./test/run.sh mcp_client` (substring match on the `test_*.lua` name)
- Syntax (KOReader LuaJIT): `<KOReader root>/luajit -e "assert(loadfile('main.lua'))"`; first locate the KOReader installation because its bundled LuaJIT is not present before installation. **Never** use `luajit -bl` (the stripped build lacks `jit.*`).
- Standard Lua: `luac -p file.lua` (basic errors only, not LuaJIT constructs)
- UI widget test: `./test/runui.sh model_picker` (add `-w=1072 -h=1448 -d=300` or `-s=kobo-clara` to simulate a device)
- Visual/screenshot test: `SDL_VIDEODRIVER=dummy ./test/runui.sh ui/<script>` (see [Visual verification](#visual-verification-preferred-over-source-scans))
- Translation (only when explicitly requested): `cd l10n && make check-po`
- Static diagnostics: `./test/run_diagnose.sh [level]` — run after the unit suite (see [Static diagnostics](#static-diagnostics-lua-language-server))
- Before committing: `./test/run.sh`, then `./test/run_diagnose.sh` — CI ships without running tests.

## How it works

- `test/run.sh` currently `cd`s to `/usr/lib/koreader`, then runs `test/run_tests.lua`, which requires `setupkoenv`, adds the project root to `package.path`, discovers `test/test_*.lua` **alphabetically**, and exits non-zero on failure. This is a repository runner assumption, not a universal KOReader install path. If it does not match the host, locate/install the supported runtime or ask before changing the runner; do not substitute system Lua for KOReader's runtime.
- `test/helper.lua` stubs UI/widget modules, mocks `fetchJSON`, and exposes `assert.*` (`equal`, `notNil`, `isTrue`, `isFalse`, `matches`, `notMatches`) plus `runTests(name, tests)`.
- Each test file must end with `return helper.runTests("<name>", tests)`.

### `runTests` return contract (footgun)

`runTests` returns a **single result table** `{ passed, failed, errors }`, not multiple values. Lua 5.1's `require()` propagates only the first return value, so multiple returns would silently drop the failure counts and the runner would always report `0 failed` and exit `0`. If you change the contract, update `test/run_tests.lua` together with every `test/test_*.lua`.

## Adding a test

- Create `test/test_<module>.lua` following `test/test_mcp_client.lua`; auto-discovered, no registration.
- Keep files independent - they run alphabetically in one shared process.
- **Default to behavior tests.** Call the shipped module/function with concrete
  inputs and assert the observable result (return value, error, persisted/saved
  state, rendered output, UI effect). Use Arrange/Act/Assert or given/when/then;
  keep one behavior and one reason to fail per test, and name the test after
  the behavior.
- **Test the public contract, not the implementation.** Do not assert internal
  call order, private helpers, local table shape, module exports, default
  flags/constant values, catalog snapshots, prompt prose, UI copy, or broad
  whole-object equality unless that exact value is the contract a real bug would
  break. Use narrow assertions on the field/result under test.
- **Keep tests few and high-signal.** Before adding one, name the concrete
  bug/regression it catches. No tests for trivial glue, passthrough getters,
  or constants; no coverage-driven backfill or symmetric case matrices. Cover
  the happy path, real boundaries, failure paths, and each fixed bug once, then
  stop. Consolidate duplicate cases and table-driven copies.
- **Do not test a copy.** `require` the owning module; if logic is local in
  `main.lua` or a widget, extract it into its own module rather than copying it
  into the test. An inlined copy tests the copy, not the plugin: it stays green
  when production breaks and rots silently.
- **Mock only boundaries.** Replace slow, nondeterministic, or external
  collaborators (network, time, filesystem, KOReader UI) only where needed.
  Prefer real in-process collaborators when cheap, and assert the resulting
  state or user-visible effect rather than non-state-changing calls, mock
  interaction counts, or internal sequencing.
- **No code guards by default.** Never assert on source text (`io.open` +
  `src:find`, regex/count of code, exact variable assignments, comments,
  function names, or file layout) or mirror source constants. Such tests break
  on behavior-preserving renames/refactors and can pass when the feature is
  deleted. If the target is unreachable headlessly, either extract/shim the
  logic (see `test/test_filemanager_bookinfo.lua`) or verify it visually (see
  below) - do not grep. Otherwise drop the guard.
- **Documented footgun exception.** Literal source checks are retained only for
  mechanical hazards whose failure comes from source text itself and cannot be
  caught reliably at runtime: gettext `_` shadowing, non-ASCII msgids, and
  wordless placeholder-only msgids (`test/test_gettext_loop_shadow.lua`,
  `test/test_gettext_ascii_msgids.lua`), plus the cre wrapper binding check
  (`test/test_cre_calls.lua`). Keep these narrow and self-checked; do not cite
  this exception to add general source scans. A new exception needs a concrete
  historical failure mode.
- `test/` is excluded from release zips/OTA packages - source only, never shipped.

## Test-code cleanup (proportionality)

- The suite exists to catch regressions, not to inventory the source tree.
  Judge every test by one question: what production bug would make it fail? If
  the answer is only "the source changed" (rename, reformat, default value,
  wording, or catalog entry), delete it.
- Test code must be proportionate to the change it guards: a small fix does not
  earn large scaffolding. When a change carries more test code than production
  code, cut back to the smallest check that can go red - or to none at all when
  the maintainer accepts the trade-off. Do not preserve a weak guard merely
  because it was hard to write.
- Prefer one behavioral test at the lowest level that catches the bug over many
  snapshots, duplicates, or per-branch assertions. Remove obsolete tests when
  the behavior they guard changes; do not backfill unowned code to raise a
  coverage number. Coverage is diagnostic, not a target.
- Verification aids written to eyeball a fix (screenshot scripts, throwaway repro
  scripts) are deleted once the fix is confirmed and never committed. The
  permanent demos (`./test/runui.sh <name>`) are the manual re-check path.
- A dropped guard is a deliberate trade-off, not an oversight: say so in the
  commit message, and only bring a guard back when the behavior bites again.

## External guidance worth following

These are useful review references; the project-specific rules above win where
they differ.

- [Google Testing Blog: Test Behavior, Not Implementation](https://testing.googleblog.com/2013/08/testing-on-toilet-test-behavior-not.html)
  and [Change-Detector Tests Considered Harmful](https://testing.googleblog.com/2015/01/testing-on-toilet-change-detector-tests.html)
  — tests should survive behavior-preserving refactors; source-mirror tests add
  negative value. [Test Behaviors, Not Methods](https://testing.googleblog.com/2014/04/testing-on-toilet-test-behaviors-not.html)
  recommends naming tests after behaviors, not methods.
- [Google Testing Blog: Prefer Narrow Assertions in Unit Tests](https://testing.googleblog.com/2024/04/prefer-narrow-assertions-in-unit-tests.html)
  — assert only the relevant field/result; broad equality checks couple tests
  to unrelated changes.
- Google Testing Blog: [Testing State vs. Testing Interactions](https://testing.googleblog.com/2013/03/testing-on-toilet-testing-state-vs.html)
  and [Only Verify State-Changing Method Calls](https://testing.googleblog.com/2017/12/testing-on-toilet-only-verify-state.html)
  — prefer checking returned state/effects; verifying non-state-changing calls
  is brittle and gives false confidence.
- [The Practical Test Pyramid](https://martinfowler.com/articles/practical-test-pyramid.html)
  (Ham Vocke / Martin Fowler) — fast unit tests should verify observable
  behavior through the public interface, use Arrange/Act/Assert, avoid testing
  private/trivial code, and delete duplicate tests that add no confidence.
- [Kent C. Dodds: Testing Implementation Details](https://kentcdodds.com/blog/testing-implementation-details)
  — implementation-detail tests produce false negatives when refactoring and
  false positives when behavior breaks; test what users of the code observe.
- [Microsoft Learn: Best practices for writing unit tests](https://learn.microsoft.com/en-us/dotnet/core/testing/unit-testing-best-practices)
  — keep tests fast, isolated, repeatable, and self-checking; use minimal
  inputs, one Act per test, no logic in tests, and remember coverage percentage
  alone is not quality.

## Stub discipline

- A new `require` chain reaching a real KOReader widget module crashes the headless suite (the empty `android` stub makes `device.lua` pick the Android impl). Add a stub in `helper.lua`'s `stubs` table when one is pulled in: `device` needs `screen = { getWidth/getHeight }` for layout math; `buttontable`/`titlebar`/containers can be `{}`.
- Beware **duplicate keys in the `stubs` table constructor — the last entry silently wins**. Check for duplicates when adding a stub that already exists.

## Headless pitfalls

- `G_reader_settings` is a global created by `setupkoenv` / `run_tests.lua`. A bare `luajit -e "require('utils/base')"` outside `./test/run.sh` fails with `attempt to index global 'G_reader_settings' (a nil value)` (the `device`/`fontlist` chain). Verify modules via `assert(loadfile(...))` (syntax) or `./test/run.sh` (runtime); do **not** `require` UI-touching modules with raw `luajit -e`.
- Prefer `utils/base.PLUGIN_DIR` over `DataStorage:getDataDir().."/plugins/..."` directly; the latter diverges under `MULTIUSER`/extra_plugin_paths.

## Static guards (documented exceptions)

These mechanical invariants are intentionally enforced by source-scanning tests
rather than runtime checks, because the failure is caused by the source text
itself:

- `test/test_gettext_loop_shadow.lua` — no `_()` call inside a `for _,` loop body (`_` gets shadowed by the loop variable).
- `test/test_gettext_ascii_msgids.lua` — every `_()`/`N_()`/`C_()`/`NC_()` msgid is US-ASCII and contains at least one translatable word. Non-ASCII msgids trigger gettext's msgattrib header-loss bug and corrupt glyphs (commit `0353186`); the offenders spanned U+2011 (‑) through U+1F4A1 (💡). Put Unicode punctuation/symbols/emoji outside `_()`. Placeholder/punctuation/tag-only msgids (e.g. `"%1: %2"`) are not translation resources — they entered every locale's catalogue from `core/tool_executor.lua`'s tool-status strings; join such values with plain concatenation outside `_()`.
- `test/test_cre_calls.lua` — every `cre.<name>()` binding called by the plugin exists on the installed wrapper; missing bindings only crash at tap time.

Keep these guards narrow and include a scanner self-check where practical. Do
not treat this list as a precedent for adding more source scans.

## Static diagnostics (lua-language-server)

`./test/run_diagnose.sh` runs a `lua-language-server --check` pass over the source tree with `.luarc.json` — the same whole-project diagnostics an editor shows. Run it after Lua code changes and after the unit suite, not instead of it. If the script skips because no server is installed, use an available Lua LSP integration or report that the scan could not run.

- Default check level is `Warning`; pass a level to widen or narrow the scan: `./test/run_diagnose.sh Information`.
- The server is not part of KOReader's runtime. The script searches PATH and a few common per-user locations first; when none is found it prints `lua-language-server not found; skipping diagnostic scan.` and exits 0, so `./test/run.sh && ./test/run_diagnose.sh` is safe to always run.
- Clean scan exits 0; any problem exits non-zero, with the diagnostics printed before the `Diagnostic scan: problems found` line. Detailed logs and metadata go to `${TMPDIR:-/tmp}/assistant_luaserver_log` and `..._meta`.
- `workspace.ignoreDir` in `.luarc.json` keeps `l10n/`, `lib/` and `test/` out of the scan; a warning that still appears is worth fixing.

## UI test scripts

`test/wbuilder` bootstraps the KOReader UI framework and plugin path for isolated widget tests. A UI test requires `test/wbuilder`, shows widgets with `UIManager:show(...)`, and ends with `UIManager:run()`.

### Timer-driven UI and device responsiveness

For animations, delayed work, or periodic repaint, test behavior through the
shipped widget and KOReader's real `UIManager`, not only by scanning source:

- Verify cancellation behavior: after content arrives, the dialog closes, or
  an operation errors/cancels, the callback must not run again or schedule
  itself again.
- Exercise the event loop with a fake clock and a deliberately slow repaint.
  Assert that input polling still happens while callbacks are active; include
  the e-ink timing branch, and check that small status changes dirty only their
  own region.
- A desktop/fast-refresh pass is not evidence that an e-ink device remains
  responsive. Simulate the e-ink path in `runui`; if hardware is available,
  verify on the affected Kobo model as well.
- Use `test/ui/stream_animation_responsive.lua` as the project example and
  regression baseline:
  `SDL_VIDEODRIVER=dummy ./test/runui.sh -s=kobo-clara ui/stream_animation_responsive`.

### Visual verification (preferred over source scans)

Widgets can be rendered and captured headlessly, so UI wiring does not need to be asserted by grepping source. `test/screenshot.lua` shows a real widget, captures the framebuffer, and reduces it to numbers a test can assert on:

```sh
SDL_VIDEODRIVER=dummy ./test/runui.sh ui/markdown_render
```

- `screenshot.run(cases, opts)` — drive N cases, then quit with the process exit code.
- `screenshot.capture(name, dir)` — framebuffer → PNG → fingerprint.
- `screenshot.fingerprint(path)` — PNG path → metrics.
- `screenshot.fake(mod, value)` / `screenshot.restore()` — install/undo module fakes for the run.
- `screenshot.describe(fp)` — human-readable summary, for debugging a failed assertion.
- `screenshot.ink_between(fp, a, b)` — dark pixels in rows `a..b`.

A case is `{ name, shots = { { name, build|widget }, ... }, verify }`; `verify(ctx)` gets `ctx.shots` (shot name → fingerprint), `ctx.paths`, and `ctx.check(name, ok, detail)`. Fingerprints carry `w`/`h`, `ink_ratio`, `panel_ratio`, `marked_ratio`, `ink_rows`, `row_ink[]`, `first/last_marked_row`, `bands[]`, `grid`/`ink_grid`/`panel_grid` (8×4 density maps), and `panel_boxes[]` — the grey rectangles a styled block actually painted, merged vertically so glyph antialiasing never registers.

PNGs go to `M.OUTPUT_DIR` (default `/tmp/opencode/assistant_shots`, override with `ASSISTANT_SHOT_DIR`); **never into the repo**. Assertions must be perturbed once to confirm they can fail — a visual check that cannot go red is not a check. Examples: `test/ui/markdown_render.lua`, `test/ui/markdown_render_puremd.lua`, `test/ui/stream_status.lua`.

**A visual script must fail the build, and a passing run is the only way to tell.** `screenshot.run` propagates the failure as the process exit code (green → 0, any failed check → 1). If you write a visual script that does **not** go through `screenshot.run`, you must propagate it yourself: `UIManager:quit(code)` only records the code in `self._exit_code` and returns it — upstream `reader.lua` is what calls `os.exit`. Relying on `quit()` alone makes every run exit 0, so a failing check silently passes CI. This was a real defect here; do not reintroduce it. Confirm both directions: a green run exits 0, and after a one-line perturbation the run exits non-zero.

Dummy-driver gotchas: `setRunForeverMode()` is required or the empty-stack tick quits the process mid-run — end with `unsetRunForeverMode()` then `UIManager:quit(code)`. There is no `UIManager:forceLayout`; the call is `UIManager:forceRePaint()`. Widget names are current-version: `ScrollWidget`, not `VerticalScrollWidget`.

### Shared-process discipline

The suite runs every `test_*.lua` in one process, so a test that swaps modules or globals must restore them, including on failure:

- Save the original, and on cleanup put back what was there — if a module was **absent**, remove it; a blanket `= nil` leaks into later files.
- Clearing `package.preload` is not enough. `require` consults `package.loaded` **first**, so a module an earlier file already required must be cleared there too, or your fake is silently ignored (this bug only shows up in the unfiltered run — a single-file `./test/run.sh <name>` will pass).
- Therefore: **always confirm with the unfiltered `./test/run.sh` before committing**, never a single-file run alone.
