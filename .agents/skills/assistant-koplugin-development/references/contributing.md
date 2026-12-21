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

- `_meta.lua` contains the next development version in `X.Y.Z-dev` format
  (for example, `1.23.0-dev`).
- Tag `vX.Y.Z` on the release commit. CI strips the leading `v` and rewrites
  the packaged `_meta.lua` to that stable version; the repository keeps its
  `X.Y.Z-dev` value until release. After release, bump to the next planned
  SemVer development version and commit (increment major, minor, or patch as
  appropriate, resetting lower components to zero).
- The release workflow packages with `.releaseignore` and creates a GitHub
  release. CI does not run the test suite, so local verification remains
  necessary.
