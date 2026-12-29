-- Behavior tests for dialogs/provider_import: URL/key recognition from a
-- text selection and the zero-provider gate.
local helper = require("test.helper")
local assert = helper.assert
local Import = require("dialogs/provider_import")

local tests = {}
local function test(name, fn)
    tests[#tests + 1] = { name = name, fn = fn }
end

test("provider URL and key on separate lines are recognized", function()
    local parsed, err = Import.parseSelection("https://api.example.com/v1\nsk-abc123456789")
    assert.equal(err, nil)
    assert.equal(parsed.target, "provider")
    assert.equal(parsed.base_url, "https://api.example.com/v1")
    assert.equal(parsed.api_key, "sk-abc123456789")
    assert.equal(parsed.host, "api.example.com")
    assert.equal(parsed.suggested_handler, "openai")
end)

test("Tavily URL receives a separate key in its query without losing existing parameters", function()
    local parsed, err = Import.parseSelection(
        "MCP URL: https://mcp.tavily.com/mcp?mode=fast\nAPI Key: tvly-abc123456789")
    assert.equal(err, nil)
    assert.equal(parsed.target, "mcp")
    assert.equal(parsed.base_url,
        "https://mcp.tavily.com/mcp?mode=fast&tavilyApiKey=tvly-abc123456789")
    assert.equal(parsed.api_key, "tvly-abc123456789")
end)

test("Exa URL receives a separate key using Exa's query parameter", function()
    local parsed = Import.parseSelection("https://mcp.exa.ai/mcp\nexa_key_abc123456")
    assert.equal(parsed.base_url, "https://mcp.exa.ai/mcp?exaApiKey=exa_key_abc123456")
end)

test("scheme-less known MCP host is recognized", function()
    local parsed = Import.parseSelection("mcp.tavily.com/mcp")
    assert.equal("mcp", parsed.target)
    assert.equal("https://mcp.tavily.com/mcp", parsed.base_url)
end)

test("SerpApi URL receives a separate key as a path segment", function()
    local parsed = Import.parseSelection("https://mcp.serpapi.com/mcp\nserpapi123456789")
    assert.equal(parsed.target, "mcp")
    assert.equal(parsed.base_url, "https://mcp.serpapi.com/serpapi123456789/mcp")
end)

test("custom MCP URL with embedded credentials is accepted unchanged", function()
    local url = "https://search.example/rpc?token=embedded-secret"
    local parsed, err = Import.parseSelection("MCP_SERVER_URL: " .. url)
    assert.equal(err, nil)
    assert.equal(parsed.target, "mcp")
    assert.equal(parsed.base_url, url)
    assert.equal(parsed.api_key, nil)
end)

test("custom MCP URL does not guess where a separate key belongs", function()
    local parsed, err = Import.parseSelection(
        "MCP URL: https://search.example/rpc\nsecret-key-123456")
    assert.equal(parsed, nil)
    assert.equal(err, "unsupported_mcp_key")
end)

test("an MCP URL with a separate key does not join whitespace-separated tokens", function()
    local parsed = Import.parseSelection(
        "https://mcp.tavily.com/mcp\ntvly-abc123 456789")
    assert.equal(parsed.api_key, "tvly-abc123")
    assert.equal(parsed.base_url,
        "https://mcp.tavily.com/mcp?tavilyApiKey=tvly-abc123")
end)

test("same-line URL and key with a label are recognized", function()
    local parsed = Import.parseSelection("API: https://api.example.com/v1 KEY: sk-abc123456789")
    assert.equal(parsed.base_url, "https://api.example.com/v1")
    assert.equal(parsed.api_key, "sk-abc123456789")
end)

test("a name word on the key's line is not merged into the key", function()
    local parsed = Import.parseSelection("https://api.senseaudio.cn/v1\nSENSEAUDIO sk-abc123456789")
    assert.equal(parsed.base_url, "https://api.senseaudio.cn/v1")
    assert.equal(parsed.api_key, "sk-abc123456789")
end)

test("extra selected prose around the key is ignored", function()
    local parsed = Import.parseSelection("my provider notes https://api.example.com/v1 sk-abc123456789 trailing words here")
    assert.equal(parsed.api_key, "sk-abc123456789")
end)

test("a glued label prefix is not merged into the key", function()
    local parsed = Import.parseSelection("https://api.example.com/v1 KEY:sk-abc123456789")
    assert.equal(parsed.api_key, "sk-abc123456789")
end)

test("scheme-less URL gets https and keeps its path", function()
    local parsed = Import.parseSelection("api.example.com/v1\nsk-abc123456789")
    assert.equal(parsed.base_url, "https://api.example.com/v1")
end)

test("key written before the URL is still found", function()
    local parsed = Import.parseSelection("sk-abc123456789 https://api.example.com/v1")
    assert.equal(parsed.api_key, "sk-abc123456789")
    assert.equal(parsed.base_url, "https://api.example.com/v1")
end)

test("a /responses suffix suggests the responses handler", function()
    local parsed = Import.parseSelection("https://api.example.com/v1/responses\nsk-abc123456789")
    assert.equal(parsed.suggested_handler, "responses")
end)

test("an anthropic host suggests the anthropic handler", function()
    local parsed = Import.parseSelection("https://api.anthropic.com/v1\nsk-ant-abc123456789")
    assert.equal(parsed.suggested_handler, "anthropic")
end)

test("a v1beta/models URL suggests gemini and is kept intact", function()
    local url = "https://generativelanguage.googleapis.com/v1beta/models"
    local parsed = Import.parseSelection(url .. "\nAIzaSyD1234567890abcd")
    assert.equal(parsed.base_url, url)
    assert.equal(parsed.suggested_handler, "gemini")
end)

test("text without a URL reports no_url", function()
    local parsed, err = Import.parseSelection("just some ordinary selected passage here")
    assert.equal(parsed, nil)
    assert.equal(err, "no_url")
end)

test("a URL without a key reports no_key", function()
    local parsed, err = Import.parseSelection("https://api.example.com/v1")
    assert.equal(parsed, nil)
    assert.equal(err, "no_key")
end)

test("empty selection reports empty", function()
    local parsed, err = Import.parseSelection("  \n ")
    assert.equal(parsed, nil)
    assert.equal(err, "empty")
end)

test("hasAiProvider ignores MCP search servers", function()
    local function assistant_with(settings)
        return {
            config = {
                getProviderSettings = function() return settings end,
            },
        }
    end
    assert.isFalse(Import.hasAiProvider(assistant_with({})))
    assert.isFalse(Import.hasAiProvider(assistant_with({ ["mcp:1"] = {}, ["mcp:file:exa"] = {} })))
    assert.isTrue(Import.hasAiProvider(assistant_with({ ["custom:1"] = {} })))
end)

return helper.runTests("provider_import", tests)
