-- test_net_gzip.lua
-- Behavior tests for gzip response decompression in NetUtils.httpRequest:
-- a fake socket.http.request feeds gzipped bodies (plain, named-header,
-- empty, corrupt) through the real request path.
local helper = require("test.helper")
local assert = helper.assert
local NetUtils = helper.NetUtils

local function test(name, fn)
    return { name = name, fn = fn }
end

local http = require("socket.http")
-- The headless stubs for socket/socketutil/socket.url are empty tables;
-- NetUtils captured those same tables, so patch in minimal behavior for
-- the duration of each test (and restore afterwards).
local socket_mod = require("socket")
local socketurl_mod = require("socket.url")
local socketutil_mod = require("socketutil")
local ffi = require("ffi")
pcall(ffi.cdef, [[
typedef unsigned char Bytef;
typedef Bytef Byte;
typedef unsigned long uLong;
typedef unsigned long uLongf;
typedef unsigned int uInt;
int uncompress(Bytef *, uLongf *, const Bytef *, uLong);
uLong crc32(uLong, const Bytef *, uInt);
]])

local PLAIN_BODY = '{"hello":"KOReader gzip world","n":42}'
-- gzip.compress(PLAIN_BODY, mtime=0)
local GZ_PLAIN = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\xab\x56\xca\x48\xcd\xc9\xc9\x57\xb2\x52\xf2\xf6\x0f\x4a\x4d\x4c\x49\x2d\x52\x48\xaf\xca\x2c\x50\x28\xcf\x2f\xca\x49\x51\xd2\x51\xca\x53\xb2\x32\x31\xaa\x05\x00\x77\xe6\xe8\x55\x26\x00\x00\x00"
-- same payload with an FNAME header field ("payload.json")
local GZ_NAMED = "\x1f\x8b\x08\x08\x00\x00\x00\x00\x00\xff\x70\x61\x79\x6c\x6f\x61\x64\x2e\x6a\x73\x6f\x6e\x00\xab\x56\xca\x48\xcd\xc9\xc9\x57\xb2\x52\xf2\xf6\x0f\x4a\x4d\x4c\x49\x2d\x52\x48\xaf\xca\x2c\x50\x28\xcf\x2f\xca\x49\x51\xd2\x51\xca\x53\xb2\x32\x31\xaa\x05\x00\x77\xe6\xe8\x55\x26\x00\x00\x00"
-- gzip.compress(b"", mtime=0)
local GZ_EMPTY = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\x03\x00\x00\x00\x00\x00\x00\x00\x00\x00"
-- GZ_PLAIN with one deflate byte flipped
local GZ_CORRUPT = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\xab\x56\x35\x48\xcd\xc9\xc9\x57\xb2\x52\xf2\xf6\x0f\x4a\x4d\x4c\x49\x2d\x52\x48\xaf\xca\x2c\x50\x28\xcf\x2f\xca\x49\x51\xd2\x51\xca\x53\xb2\x32\x31\xaa\x05\x00\x77\xe6\xe8\x55\x26\x00\x00\x00"

local function withFakeGzipResponse(body, fn)
    local saved = {
        request = http.request,
        skip = socket_mod.skip,
        parse = socketurl_mod.parse,
        set_timeout = socketutil_mod.set_timeout,
        reset_timeout = socketutil_mod.reset_timeout,
        table_sink = socketutil_mod.table_sink,
        timeout_code = socketutil_mod.TIMEOUT_CODE,
        ssl_code = socketutil_mod.SSL_HANDSHAKE_CODE,
        sink_code = socketutil_mod.SINK_TIMEOUT_CODE,
    }
    socket_mod.skip = function(_, ...) return ... end
    socketurl_mod.parse = function(url)
        return { scheme = url:match("^(%w+)://") }
    end
    socketutil_mod.set_timeout = function() end
    socketutil_mod.reset_timeout = function() end
    socketutil_mod.table_sink = function(t)
        return function(chunk)
            if chunk then t[#t + 1] = chunk end
            return 1
        end
    end
    socketutil_mod.TIMEOUT_CODE = "timeout"
    socketutil_mod.SSL_HANDSHAKE_CODE = "wantread"
    socketutil_mod.SINK_TIMEOUT_CODE = "sink timeout"
    http.request = function(request)
        local headers = {
            ["content-length"] = tostring(#body),
            ["content-encoding"] = "gzip",
            ["content-type"] = "application/json",
        }
        local half = math.ceil(#body / 2)
        request.sink(body:sub(1, half))
        request.sink(body:sub(half + 1))
        request.sink(nil)
        return 1, headers, "HTTP/1.1 200 OK"
    end
    local ok, err = pcall(fn)
    http.request = saved.request
    socket_mod.skip = saved.skip
    socketurl_mod.parse = saved.parse
    socketutil_mod.set_timeout = saved.set_timeout
    socketutil_mod.reset_timeout = saved.reset_timeout
    socketutil_mod.table_sink = saved.table_sink
    socketutil_mod.TIMEOUT_CODE = saved.timeout_code
    socketutil_mod.SSL_HANDSHAKE_CODE = saved.ssl_code
    socketutil_mod.SINK_TIMEOUT_CODE = saved.sink_code
    if not ok then error(err, 0) end
end

local tests = {
    test("httpRequest decompresses a gzipped response body", function()
        withFakeGzipResponse(GZ_PLAIN, function()
            local ok, code, content = NetUtils.httpRequest("http://example.com/data", 5, 5)
            assert.isTrue(ok)
            assert.equal(content, PLAIN_BODY)
        end)
    end),

    test("httpRequest decompresses gzip with an FNAME header field", function()
        withFakeGzipResponse(GZ_NAMED, function()
            local ok, code, content = NetUtils.httpRequest("http://example.com/data", 5, 5)
            assert.isTrue(ok)
            assert.equal(content, PLAIN_BODY)
        end)
    end),

    test("httpRequest returns an empty body for an empty gzip payload", function()
        withFakeGzipResponse(GZ_EMPTY, function()
            local ok, code, content = NetUtils.httpRequest("http://example.com/data", 5, 5)
            assert.isTrue(ok)
            assert.equal(content, "")
        end)
    end),

    test("httpRequest reports a decompress error for corrupt gzip data", function()
        withFakeGzipResponse(GZ_CORRUPT, function()
            local ok, code = NetUtils.httpRequest("http://example.com/data", 5, 5)
            assert.isFalse(ok)
            assert.equal(code, NetUtils.HANDLERCODE.CODE_DECOMPRESS_ERROR)
        end)
    end),
}

return helper.runTests("net gzip", tests)
