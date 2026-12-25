local CONFIGURATION = {
    -- No `provider` key needed. The active provider is the one marked with
    -- `default = true` below (switch providers anytime from the plugin's
    -- Settings UI or provider switch menu).

    -- Provider-specific settings
    --
    -- NAMING PATTERN: Configuration keys follow the format {handler}_{description}
    -- - The part BEFORE the first underscore determines which API handler is used
    -- - The part AFTER the underscore is just a descriptive name (can be anything)
    --
    -- Only 4 handlers are supported for new configurations:
    --   openai, anthropic, gemini, responses
    -- Any OpenAI-compatible endpoint (DeepSeek, OpenRouter, Grok, Perplexity,
    -- Ollama, Mistral, ...) uses the `openai` handler with its own base_url,
    -- e.g. `openai_deepseek`, `openai_openrouter`.
    --
    -- DISPLAY NAME: add a `display_name` field to any provider. It is shown in
    -- the menu and settings UI instead of the raw key.
    --
    -- LEGACY KEYS: old standalone keys like `deepseek`, `openrouter`, `groq`,
    -- `mistral`, `ollama`, `gemma`, `gigachat` still work for backward
    -- compatibility, but do not use them for new configurations — use the
    -- `openai_*` form with `display_name` instead.
    --
    -- UI-ADDED PROVIDERS: You can also add providers directly from the plugin's
    -- Settings UI (Tools -> AI Assistant -> Settings -> Provider Settings -> Provider API).
    -- UI-added providers are saved to the plugin's settings file (not here) and
    -- merged with this configuration at startup. They support the same protocols:
    -- openai, anthropic, gemini, responses.
    --
    -- NOTE: no `additional_parameters` needed for basic usage. The handlers use
    -- sensible defaults; only add that field if you need to pass extra API
    -- options (temperature, max_tokens, etc.).
    --
    provider_settings = {
        openai = {
            default = true,          -- optional, used when `provider` above is not set
            visible = true,          -- optional, if set to false, will not shown in the provider switch
            model = "gpt-5.4-mini",  -- model list: https://platform.openai.com/docs/models
            base_url = "https://api.openai.com/v1",
            api_key = "your-openai-api-key",
            -- Optional: uncomment to pass extra API options.
            -- additional_parameters = {
            --     temperature = 0.7,
            --     top_p = 1.0,
            --     max_tokens = 4096,
            -- },
            -- Optional: extra HTTP headers for gateways and proxies that need them,
            -- e.g. Cloudflare AI Gateway's Workers AI route. Applies to `openai`
            -- handler providers; file configuration only (UI providers do not
            -- store it). Content-Type, Authorization and transport headers cannot
            -- be overridden.
            -- extra_headers = {
            --     ["cf-aig-gateway-id"] = "default",
            -- },
        },
        openai_deepseek = {
            display_name = "DeepSeek", -- shown in menu instead of "openai_deepseek"
            model = "deepseek-v4-flash",   -- model list: https://api-docs.deepseek.com/quickstart/first_api_call
            base_url = "https://api.deepseek.com/v1",
            api_key = "your-deepseek-api-key",
        },
        openai_openrouter = {
            display_name = "OpenRouter", -- shown in menu instead of "openai_openrouter"
            model = "openrouter/free", -- model list: https://openrouter.ai/models?order=top-weekly
            base_url = "https://openrouter.ai/api/v1",
            api_key = "your-openrouter-api-key",
            -- Per-model parameter presets (optional).
            -- When you switch models via Settings -> Browse Models, the matching
            -- entry here fully replaces `additional_parameters` for that model
            -- (no partial merge). Models without an entry keep the shared
            -- `additional_parameters` above.
            -- Because of full replacement, every key a model needs must be
            -- repeated in its preset.
            model_parameters = {
                -- Switching to this model via Browse Models applies this preset:
                -- ["qwen/qwen3-next-80b-a3b:free"] = {
                --     temperature = 0.7,
                --     max_tokens = 6000,
                --     reasoning = { effort = "high" },
                -- },
                -- An empty table ({}) discards all shared parameters for that
                -- model — use it only if the model needs no extra parameters:
                -- ["model/that-needs-nothing:free"] = {},
            }
        },
        openai_grok = {
            display_name = "Grok (xAI)", -- shown in menu instead of "openai_grok"
            model = "grok-4-latest",       -- alias tracks the latest Grok 4 release, see: https://docs.x.ai/developers/models
            base_url = "https://api.x.ai/v1",
            api_key = "your-grok-api-key",
        },
        openai_perplexity = {
            display_name = "Perplexity",
            visible = false,          -- optional, if set to false, will not shown in the provider switch
            model = "sonar-pro",      -- model list: https://docs.perplexity.ai/guides/model-cards
            base_url = "https://api.perplexity.ai",
            api_key = "pplx-your-api-key",
        },
        openai_ollama = {
            display_name = "Ollama (local)",
            visible = false,          -- optional, if set to false, will not shown in the provider switch
            model = "your-preferred-model",         -- model list: https://ollama.com/library
            base_url = "your-ollama-api-endpoint",  -- ex: "http://localhost:11434/v1"
            api_key = "ollama",
        },
        anthropic = {
            visible = true,                    -- optional, if set to false, will not shown in the provider switch
            model = "claude-3-5-haiku-latest", -- model list: https://docs.anthropic.com/en/docs/about-claude/models
            base_url = "https://api.anthropic.com/v1",
            api_key = "your-anthropic-api-key",
            -- NOTE: the Anthropic API requires max_tokens — copy the
            -- additional_parameters pattern from `openai` above and set it.
        },
        gemini = {
            model = "gemini-flash-latest", -- model list: https://ai.google.dev/gemini-api/docs/models , ex: gemini-2.5-pro , gemini-2.5-flash
            base_url = "https://generativelanguage.googleapis.com/v1beta/models/",
            api_key = "your-gemini-api-key",
        },
        -- OpenAI Responses API — newer /v1/responses endpoint with built-in tools
        -- Built-in web_search: set use_websearch = "builtin" in plugin settings
        -- (no external search server needed). The API handles search directly.
        responses_openai = {
            display_name = "OpenAI Responses",
            visible = false,       -- optional, set to true to show in provider switch
            model = "gpt-4o-mini", -- model list: https://platform.openai.com/docs/models
            base_url = "https://api.openai.com/v1",
            api_key = "your-openai-api-key",
        },
    },

    -- External web-search servers (Model Context Protocol, Streamable HTTP).
    -- Add any MCP-compatible search service by pasting its endpoint URL; the
    -- plugin discovers its search/fetch tools. The API key can be embedded in
    -- the URL query string (or omitted where the server offers a free tier).
    -- Alternatively add/edit servers from Settings -> WebSearch API.
    -- Useful presets:
    --   Exa:       https://mcp.exa.ai/mcp
    --   Tavily:    https://mcp.tavily.com/mcp/?tavilyApiKey=your-tavily-api-key
    --              (without an account, use headers = { ["X-Tavily-Access-Mode"] = "keyless" })
    --   Firecrawl: https://mcp.firecrawl.dev/v2/mcp
    -- Optional fields per server: display_name, headers (extra HTTP headers,
    -- e.g. {"Authorization" = "Bearer ..."}), tools (explicit allowlist of
    -- remote tool names; overrides the default search/fetch selection).
    mcp_servers = {
        -- exa = {
        --     display_name = "Exa",
        --     url = "https://mcp.exa.ai/mcp",
        -- },
        -- tavily = {
        --     display_name = "Tavily",
        --     url = "https://mcp.tavily.com/mcp/?tavilyApiKey=your-tavily-api-key",
        -- },
    },

    -- Optional features
    features = {
        -- system_prompt = "You are a helpful AI assistant. Always respond in Markdown format.", -- Custom system prompt for the AI ("Ask" button) to override the default, to disable set to nil
        updater_disabled = false,              -- Set to true to disable update check.
        update_check_url = "https://api.github.com/repos/omer-faruq/assistant.koplugin/releases/latest", -- URL for checking latest release
        -- The OTA dialog also accepts user/repo (fork, main branch) or user/repo@branch/tag.
        ota_github_url = "https://codeload.github.com/omer-faruq/assistant.koplugin", -- Full codeload URL prefix for OTA updates (appends /zip/refs/{heads|tags}/{version})
        default_folder_for_logs = nil,         -- Set the default folder for auto saved logs, nil for the same folder as the book, ex: "/mnt/onboard/logs/" for Kobo , "/mnt/us/documents/logs/" for Kindle
        max_text_length_for_analysis = 100000, -- maximum bytes of highlights, notes and notebook context sent for annotation analysis
        -- These are prompts defined in `core/prompts.lua`, can be overriden here.
        -- each prompt shown as a button in the main dialog.
        -- The `order` determines the position in the main popup.
        -- The `show_on_main_popup` determines if the prompt is shown in the main popup
        -- The `show_on_dictionary_popup` determines if the prompt is shown in the dictionary popup ( max 3 including the built-in ones)
        -- Set `visible = false` to hide the prompt from all popups.
        -- Available placeholders to use in the prompts: {user_input},{highlight},{title},{author},{language},{progress},{chapter},{koreader_version}
        -- Per-prompt override `include_book_metadata_context = true/false` (deep-merged over the built-in defaults below).
        -- When true, locally available book metadata (title, author, current reading position incl. chapter,
        -- description and a bounded table of contents) is statically prepended to the prompt. This is gated
        -- by the global master switch "Add Book Metadata as Context" in the plugin settings menu (enabled
        -- by default); that switch is NOT set in configuration.lua. This flag only controls the static
        -- metadata prepend; it does not control the on-demand local book tools.
        -- Book passages are not attached by this flag; when a book is open, local tools can retrieve them
        -- on demand.
        -- Built-in defaults: include_book_metadata_context = true for term_xray, explain, historical_context, summarize, key_points, ELI5 and flashcards;
        -- false for translate, vocabulary, grammar, wikipedia, simplify, dictionary, quick_note and others.
        -- Per-prompt override `use_book_tools = true/false`: whether the model may retrieve book passages
        -- on demand with the local book tools. Independent of include_book_metadata_context above.
        -- Built-in defaults: true for term_xray, summarize, key_points, ELI5, explain, historical_context,
        -- flashcards and dictionary; false for translate, vocabulary, grammar, wikipedia, simplify,
        -- identify_book, quick_note and others. Custom prompts that do not set it get false.
        -- Per-prompt override `show_suggestions = true/false` -- whether to append follow-up questions after this prompt (requires global Show Follow-up Questions enabled).
        -- Built-in defaults: true for key_points, ELI5, explain, historical_context,
        -- wikipedia and term_xray; false for dictionary, quick_note, vocabulary,
        -- grammar, translate, summarize, simplify, flashcards and identify_book.
        prompts = {

            -- hide some prompts to keep the UI clean
            -- simplify           = { visible = false, }, -- hide from everywhere

            --
            -- example of adding a user-defined prompt:
            -- myprompt = { text ="Prompt Title", system_prompt = "you are a helpful assistant.", user_prompt = "describe the following text in detail: {highlight}", order = 50, show_on_main_popup = true, },

        },

        book_level_prompts = {
            -- for an example of a user-defined book-level prompt, see: https://github.com/omer-faruq/assistant.koplugin/wiki/configuration#5-book-level-custom-prompts
            -- Book-level prompts seed local book metadata on the first call by default
            -- (gated by the same global switch); set include_book_metadata_context = false
            -- on a prompt to opt out.
        },

        -- AI Recap configuration
        -- If you want to override the default prompts, you can uncomment and modify the following lines:
        -- recap_config = {
        --   system_prompt = "",
        --   user_prompt = ""
        -- },
        -- xray_config = {
        --   max_book_text_calls = 8, -- per-request cap on text-bearing book tool calls (search/read); X-Ray defaults to 8
        -- },
    }
}

return CONFIGURATION
