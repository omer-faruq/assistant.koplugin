# Architecture

KOReader plugin adding AI assistant features: 10+ providers, OpenAI Responses API, translations, summaries, X-Ray/Recap, tool-assisted Term X-Ray, web-search tools, quick notes, custom prompts.

## Request flow

`main.lua` → `Assistant:query` → `Querier:query` → exactly one handler `query` → optional tool loop (`ToolExecutor`) → results shown in `ResultViewer` / `dialogs/dialog.lua`.

## Core

- `main.lua` — slim plugin entry: init, dispatcher actions, on*/onClose/onFlushSettings entry points and config guard. Keeps only KOReader entry points; all other logic lives in owning modules and is invoked directly; no thin Assistant delegates. Where a top-level require would cycle (settings_menu<->provider/search/provider dialogs) or break headless loads (hooks/settings_menu), use function-local inline require following existing precedent. `feature/book_actions.lua` owns book features, identification and the FileManager long-press row; `core/hooks.lua` owns all KOReader monkey patches; `dialogs/settings_menu.lua` owns the main menu, provider dialog and help/about dialogs. Providers and web-search tools are added through `Registry.showProviderDialog` / `SearchRegistry.showWebSearchDialog`.
- `_meta.lua` — development version (`X.Y.Z-dev`), manually bumped on `main` after a release tag; CI rewrites the packaged value from the release tag.
- `core/querier.lua` (`Querier`) — loads handlers, drives stream/non-stream paths, runs bounded web-search and book-tool loops, and parses SSE into one unified format.
- `core/tool_executor.lua` (`ToolExecutor`) — normalizes tool-calling across the `openai`/`anthropic`/`gemini` wire formats; selects/cleans/dispatches MCP search tools and builds provider tool definitions.
- `core/mcp_client.lua` (`McpClient`) — Streamable HTTP MCP client: JSON-RPC over short POSTs, JSON/SSE response decoding, optional `Mcp-Session-Id`, `tools/list` pagination, `tools/call` with one 404 re-initialize retry.
- `core/search_tools.lua` — UI-free helpers for `use_websearch` values (`isMcpId`, `isEnabledMode`, display-name/masking helpers).

## Module map

- `feature/book_actions.lua` owns book actions, identification, and the
  FileManager long-press row. `feature/lookup.lua` routes selection lookups;
  `feature/notebook.lua` displays notebook entries.
- `core/hooks.lua` owns KOReader monkey patches. `core/config.lua` owns the
  effective configuration.
- `dialogs/` contains the ask and result dialogs, feature and dictionary views,
  provider settings, model picker, quick notes, and settings menu.
- `utils/text.lua`, `utils/net.lua`, `utils/doc.lua`, and `utils/base.lua`
  provide shared rendering, network, document, and runtime helpers.

The `main.lua` entry point stays limited to KOReader lifecycle and dispatcher
callbacks. See `development.md` for the complete module-boundary and direct
require rules.

## API handlers (`api_handlers/`)

`base.lua` (`BaseHandler`) provides `SyncOptions`, `makeRequest`/`backgroundRequest`, `normalizeBaseUrl`, `getModelsUrl`, and `parseToolCalls`; every handler implements `query`. Handlers use metatable inheritance: `BaseHandler:new{...}` with `self.__index = self` (e.g. `local H = BaseHandler:new{ name = "x" }`).

- `openai.lua` — `Authorization: Bearer`, `/chat/completions`; set `base_url` for any OpenAI-compatible endpoint. Legacy standalone names (`deepseek`, `groq`, `mistral`, `ollama`, `openrouter`) resolve to it via `BaseHandler.resolveHandlerName`.
- `anthropic.lua` — `x-api-key` + `anthropic-version` headers, `/v1/messages`.
- `gemini.lua` — API key as query param, `{base_url}/{model}:generateContent`.
- `responses.lua` — OpenAI `/v1/responses` with built-in `web_search`/`file_search`/function tools.
- Deltas: `gigachat.lua` (OAuth token), `gemma.lua` (picks OpenAI/Gemini parent by `base_url`; strips `<thought>`).

### Handler discovery

`Querier` scans `api_handlers/` at runtime. File providers use config keys `{handler}_{description}` (the prefix before the first underscore selects the handler, e.g. `openai_perplexity` → `openai`). UI providers use stable IDs `custom:N` plus a `provider.handler` field naming the handler. Legacy standalone names resolve through `BaseHandler.resolveHandlerName` before the module lookup, so old keys keep working without a handler file of their own. `Registry.HANDLERS` allows only `openai`/`anthropic`/`gemini`/`responses` — thin wrappers and deltas are **not** UI-selectable.

### New providers & tool calling

- OpenAI-compatible → use the `openai` handler with the provider's `base_url`.
- Custom auth/shape → extend `BaseHandler` (`query`/`SyncOptions`/`FetchModels`) and route parsing through `self:parseToolCalls(...)`.
- Route all tool-call logic through `ToolExecutor` — it already normalizes the three wire formats; do not duplicate per provider.

## Registries

`core/provider_registry.lua` (`Registry`) and `core/search_registry.lua` (`SearchRegistry`) manage UI-configured providers and web-search tools stored as JSON in settings. Lifecycle, storage keys, validation and config rules: **`registries.md`**.

## Term X-Ray

`dialogs/dict.lua` sends the highlighted term and book metadata without
precomputing surrounding passages or preloading current-page text. It authorizes
the bounded book tools and lets the model choose search terms and relevant
pages. `utils/text.lua` owns the UTF-8-safe excerpt clipping used by the
Dictionary result display.

## UI / Dialogs

- `dialogs/dialog.lua` — Ask AI popup + result formatting.
- `core/hooks.lua` — centralized, idempotent KOReader monkey patches.
- `dialogs/feature.lua` — book features: Recap/X-Ray/annotations.
- `dialogs/dict.lua` — AI Dictionary + Term X-Ray.
- `dialogs/provider.lua` — provider/model settings (`ProviderDialog`, via `Assistant:showProviderDialog`).
- `dialogs/settings_menu.lua` — settings menu builders (`genMenuSettings`/`genDictionaryOutputMenu`); the top-level MCP Server entry comes from `SearchRegistry.getMcpServerMenuItem` (server rows from `getMcpServerMenuItems`, Add line from `getAddMcpServerMenuItem`) plus main menu, provider dialog and help/about dialogs.
- `dialogs/model_picker.lua` — `showPickerDialog`/`fetchModels`; call inside `Trapper:wrap`.
- `dialogs/viewer.lua` (`ResultViewer`) — scrollable result viewer.
- `dialogs/stream_dialog.lua` (`StreamDialog`) — streaming response composing window with a live status row.
- `dialogs/quicknote.lua` — quick-note capture; `core/updater.lua` — GitHub release check; `dialogs/mdparser.lua` — hoedown → markdown.lua fallback.

## Config

`core/config.lua` (`Config` at `assistant.config`) owns the effective `CONFIGURATION`, built from `configuration.lua` + UI registries via `config:buildEffectiveConfig()`. Getters: `getFeature` / `getProvider` / `getProviderSettings` / `getFeatures` / `isProviderEnabled` / `getActiveProviderId`; mutators: `setProvider` / `deleteProvider` / `setSearchTool` / `deleteSearchTool`; errors: `getLoadError`/`setLoadError`/`clearLoadError`; statics: `loadRawConfig`/`getConfigPath`/`getMetaPath`/`testConfigFile`. Access rules: `registries.md`.

## Shared utils & gettext

- `utils/base.lua` — slim core: metatable attrs, JSON default, and shared path joining.
- `utils/text.lua` — UTF-8-safe truncation, selection cleanup, PTF bold, page-text flattening, single-message renderer.
- `utils/net.lua` — `httpRequest`, JSON fetch, headers, error messages, online guard.
- `utils/doc.lua` — book metadata, chapter/page reading, reading position, identification, and dialog field validation.
- `core/book_tools.lua` — bounded read-only document tools exposed to models.
- `feature/lookup.lua` — selection routing: `lookup_mode_for_selection` (CJK runs are measured in characters, not words, because `koutil.splitToWords` collapses a CJK run into one token) and `resolve_translate_route` (whether a short selection may prompt the explainer), plus `showTranslateOrDictionary`.
- `core/gettext.lua` — isolated MO shim, `textdomain "assistant"`, reads `l10n/*/assistant.mo` (MO, not PO); exposes the same `_`/`N_`/`C_`/`NC_` API as upstream, keeping plugin strings out of KOReader's core catalog.
- `core/prompts.lua` — prompt templates.
- Helpers: prefer `koutil.tableGetValue`, `koutil.tableDeepCopy`/`tableSize`/`tableEquals` over manual table loops; `util.orderedPairs(t)` for deterministic key order. Error handling returns `nil, err` (or `false, err` for HTTP); callers check the first return value.
- Formatting: bold runs via `utils/text.bold_format(T(_("<b>Header:</b> %1"), val))`; message metadata via `utils/base.set_attr`/`get_attr` for fields that must not serialize into API bodies (`use_websearch`, `is_context`, `search_keywords`).
- **PLUGIN_DIR**: runtime constant `utils/base.PLUGIN_DIR` computed in `main.lua` from its own source path with `lfs` existence checks + `DataStorage`/install-dir fallbacks; used by gettext (`l10n`) and mdparser (`lib`). OTA target remains `DataStorage:getFullDataDir()/plugins` (writable).
- **Dependencies**: none beyond KOReader's standard libraries; the optional `hoedown` native library has a pure-Lua fallback. License: GPL-3.0 (see `LICENSE`).

## Key files

| Path | Purpose |
|---|---|
| `main.lua` | Slim plugin entry, dispatcher actions, init, delegates |
| `feature/book_actions.lua` | Book features, identification flow, FileManager row |
| `core/querier.lua` | Core query engine, handler loading, SSE parsing, tool loop |
| `api_handlers/base.lua` | Handler base class |
| `core/provider_registry.lua` | UI provider add/edit/merge/validate |
| `core/search_registry.lua` | UI MCP search-server add/edit/delete/merge/validate |
| `core/mcp_client.lua` | Remote MCP Streamable HTTP client |
| `core/config.lua` | Effective `CONFIGURATION` |
| `configuration.sample.lua` | Config template — update this, not `configuration.lua` |
| `core/gettext.lua` | MO shim (assistant domain) |
| `utils/base.lua` | Slim core: `PLUGIN_DIR`, attrs, JSON default |
| `utils/text.lua` | Text helpers + single-message renderer |
| `utils/net.lua` | HTTP/fetch, headers, error messages |
| `utils/doc.lua` | Book/page extraction, online guard, field trim |
| `feature/lookup.lua` | Selection routing: lookup mode + explainer route |
| `core/updater.lua` | GitHub release check |
