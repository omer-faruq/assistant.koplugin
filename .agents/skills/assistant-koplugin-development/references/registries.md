# Registries & Config

Two registries own everything configured from the UI. Both store JSON in `LuaSettings` and are merged with file-based config into the effective `CONFIGURATION`.

## Hard rules

- Do all UI provider/search CRUD through `Registry`/`SearchRegistry`. **Never** call `settings:saveSetting("ui_providers"/"ui_search_tools", ...)` directly.
- Read/write `CONFIGURATION` only via `assistant.config` (`getFeature`/`getProvider`/`getProviderSettings`/`getFeatures`/`isProviderEnabled`/`getActiveProviderId`/`setProvider`/`deleteProvider`/`setSearchTool`/`deleteSearchTool`/`buildEffectiveConfig`). Never read `CONFIGURATION.features`/`provider_settings` directly, and never write `CONFIGURATION.provider_settings[key]` by hand.
- File providers/tools live in `configuration.lua` (gitignored, holds secrets) — never read/modify it; update `configuration.sample.lua` only.
- Normalize credentials here: `Registry.validate` / `SearchRegistry.validate` trim `display_name`/`model`/`base_url`/`api_key` and reject **internal** whitespace. Shared normalization lives in `utils/doc.validate_credential_field` (trim + required/scheme/whitespace checks) and `utils/doc.trimDialogFields`; both registries route their credential checks through it. Do not scatter trims through handlers or header construction.

## Provider Registry (`core/provider_registry.lua`, `Registry`)

- Storage: `ui_providers` JSON. `Registry.load` reads it; `Registry.merge(file_config, ui_data)` combines file + UI providers into `CONFIGURATION.provider_settings`. File providers get `source="file"`, `immutable=true`; UI providers get `source="ui"`, `custom:N` (auto-incrementing). `main.lua` init builds the effective config.
- Config keys: file `{handler}_{description}`; UI `custom:N`. `display_name` drives the Settings radio and main-menu label (not the config key).
- `Registry.validate(record)` checks `display_name`, `handler` (must match an `api_handlers/` file), `model` (blank → `"auto"`), `base_url` (`http(s)://`, no whitespace), `api_key` (no whitespace).
- `Registry.installProvider(assistant, …)` — add + save + update in-memory config + load into the querier. `Registry.updateProvider` validates a candidate before mutating, so a rejected edit leaves the stored record untouched.
- `Registry.delete(data, id)` / `Registry.is_deletable(provider)` — only `source=="ui"` providers are editable/deletable.
- Gemini `base_url` must keep the `/models` segment (`FetchModels` GETs base_url; `query` POSTs `{base_url}/{model}:generateContent`). OpenAI-compatible Gemini endpoints use the `openai` handler.
- `Registry.showParametersDialog` is the reference hand-built dialog (no input field) — see `ui-dialogs.md`.

## Search Registry (`core/search_registry.lua`, `SearchRegistry`)

- External web search is MCP-only except for built-in providers: `core/mcp_client.lua` speaks Streamable HTTP to remote servers, and `core/deepseek_search.lua` speaks DeepSeek's Search REST API behind the same `listTools`/`callTool` client surface. The fixed REST engines were removed.
- Storage: `ui_search_tools` JSON (schema v2), keyed by stable ids `mcp:<n>` (UI), `mcp:file:<name>` (configuration.lua `mcp_servers`), and `native:<name>` (built-in providers, e.g. `native:deepseek`). MCP record: `{ display_name, url, headers?, tools? }`; built-in record: `{ display_name, kind, api_key, base_url? }`. API keys normally live in the URL query string. `use_websearch` values are `none | builtin | mcp:<id> | native:<name>`.
- `SearchTools.NATIVE_PROVIDERS` / `NATIVE_PROVIDER_ORDER` define the built-in providers; `isNativeId`/`nativeId`/`nativeName` are the id helpers, and `isEnabledMode` accepts `builtin`, MCP ids and native ids (any other value fails closed).
- `load`/`save`/`merge`/`validate`/`upsert`/`installSearchTool`/`delete`/`deleteSearchTool`/`is_deletable` mirror the provider registry's `source`/`immutable` pattern (file servers `source="file"`, immutable; only UI servers are deletable; deleting the active server resets `use_websearch` to `none`).
- `validate` requires an http(s) URL (plain http only for local/private hosts), derives a blank `display_name` from the URL host, and validates optional `headers`/`tools`.
- `ToolExecutor.getMcpSession` caches a per-assistant session (client + selected tool list) keyed by server id and invalidated when the record's url/headers/tools change; `ToolExecutor.selectMcpTools` filters `tools/list` to read-only search/fetch-style tools unless the record's `tools` allowlist overrides it; `loadMcpTools` runs discovery behind a dismissable "Connecting..." message.

## Credential input

Both the provider and search dialogs read fields through `DocUtils.trimDialogFields`; `Registry.validate`/`SearchRegistry.validate` are the authoritative normalization gate (the Web Search dialog relies on `SearchRegistry.validate` via `installSearchTool` instead of duplicating required-field checks). This stops a pasted key/URL carrying a trailing `\n`/space from producing a malformed auth header (HTTP 401) or URL.
