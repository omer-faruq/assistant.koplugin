-- Behavior tests for dialogs/provider_import: URL/key recognition from a
-- text selection and the zero-provider gate.
local helper = require("test.helper")
local assert = helper.assert
local Import = require("dialogs/provider_import")

local tests = {}
local function test(name, fn)
    tests[#tests + 1] = { name = name, fn = fn }
end

test("URL and key on separate lines are recognized", function()
    local parsed, err = Import.parseSelection("https://api.example.com/v1\nsk-abc123456789")
    assert.equal(err, nil)
    assert.equal(parsed.base_url, "https://api.example.com/v1")
    assert.equal(parsed.api_key, "sk-abc123456789")
    assert.equal(parsed.host, "api.example.com")
    assert.equal(parsed.suggested_handler, "openai")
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
