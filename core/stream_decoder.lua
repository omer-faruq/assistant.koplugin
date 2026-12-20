-- core/stream_decoder.lua
-- Probe-only, per-protocol SSE decoders that normalize a single decoded
-- event into a small common shape. These are NOT wired into Querier yet;
-- they exist to lock down the protocol facts before any stream refactor.
local M = {}

local function reasoning_key(delta)
    if type(delta) ~= "table" then return nil end
    for k, v in pairs(delta) do
        if type(v) == "string" and k:sub(1, 6) == "reason" then
            return k
        end
    end
    return nil
end

function M.decode_openai(event)
    event = event or {}
    local choices = event.choices or {}
    local choice = choices[1] or {}
    local delta = choice.delta or {}
    local rk = reasoning_key(delta)
    return {
        text = delta.content,
        reasoning = rk and delta[rk] or nil,
        reasoning_key = rk,
        tool_calls = delta.tool_calls,
        finish_reason = choice.finish_reason,
    }
end

function M.decode_anthropic(event)
    event = event or {}
    local t = event.type
    if t == "content_block_start" then
        local cb = event.content_block
        if type(cb) == "table" and cb.type == "tool_use" then
            return { tool_call_start = { id = cb.id, name = cb.name, index = event.index } }
        end
        return {}
    elseif t == "content_block_delta" then
        local d = event.delta or {}
        if d.type == "text_delta" then
            return { text = d.text }
        elseif d.type == "thinking_delta" then
            return { reasoning = d.thinking }
        elseif d.type == "input_json_delta" then
            return { tool_args_delta = d.partial_json, index = event.index }
        elseif d.type == "signature_delta" then
            return { signature = d.signature }
        end
        return {}
    elseif t == "message_delta" then
        local d = (event.delta or {})
        return { stop_reason = d.stop_reason }
    end
    return {}
end

function M.decode_gemini(event)
    event = event or {}
    local cand = ((event.candidates or {})[1]) or {}
    local parts = ((cand.content or {}).parts) or {}
    local text, reasoning, tool_call
    for _, p in ipairs(parts) do
        if type(p) == "table" then
            if type(p.text) == "string" then
                if p.thought then reasoning = p.text else text = p.text end
            end
            if type(p.functionCall) == "table" then
                local fc = p.functionCall
                tool_call = { id = fc.id or fc.name, name = fc.name, args = fc.args }
            end
        end
    end
    return { text = text, reasoning = reasoning, tool_call = tool_call, finish_reason = cand.finishReason }
end

function M.decode_responses(event)
    event = event or {}
    local t = event.type
    if t == "response.output_text.delta" then
        return { text = event.delta }
    elseif t == "response.function_call_arguments.delta" then
        return { tool_args_delta = event.delta, item_id = event.item_id }
    elseif type(t) == "string" and t:find("^response%.reasoning") and event.delta then
        return { reasoning = event.delta }
    elseif t == "response.output_item.added" then
        local item = event.item
        if type(item) == "table" and item.type == "function_call" then
            return { tool_call_start = { id = item.id, call_id = item.call_id, name = item.name } }
        end
        return {}
    elseif t == "response.function_call_arguments.done" then
        return { tool_call_done = true, item_id = event.item_id, arguments = event.arguments }
    elseif t == "response.completed" then
        return { done = true }
    end
    return {}
end

return M