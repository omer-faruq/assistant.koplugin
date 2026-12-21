# Contributing and Releases

## Build and verification

There is no build step; Lua files run directly. Run the full test suite and
Lua Language Server diagnostics before committing. See `testing.md` for the
runtime requirements, UI tests, headless limitations, and diagnostic behavior.

## Git and commit conventions

- Work on `main`. Use Conventional Commits, one topic per commit:
  `fix:`, `refactor:`, `add:`, `feat:`, `test:`, or `docs:`.
- Write imperative subjects with a lowercase first word and no trailing
  period. Join two facets with `;`.
- In the body, explain why first, then what changed. Wrap prose at about 76
  columns. Use bullets for multi-topic `docs:` and `test:` commits.
- Keep commit messages ASCII (`->`, `-`, `...`).
- Commit only when asked. Amend small same-topic follow-ups only while the tip
  is unpushed. Never rewrite a pushed commit; append a new commit instead.

## Versioning and release

- `_meta.lua` contains the development version `X.Y-dev`.
- Tag `vX.Y` on the release commit. CI rewrites the packaged `_meta.lua` from
  the tag; the repository stays on the `X.Y-dev` version until the release.
  Then bump to `X.(Y+1)-dev` and commit.
- The release workflow packages with `.releaseignore` and creates a GitHub
  pre-release. CI does not run the test suite, so local verification remains
  necessary.
