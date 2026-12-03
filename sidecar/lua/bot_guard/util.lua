local cjson        = require "cjson.safe"
local resty_random = require "resty.random"
local rstr         = require "resty.string"
local bit          = require "bit"
local cfg          = require "bot_guard.config"

local _M = {}

-- ── base64url ─────────────────────────────────────────────
function _M.b64u(s)
    local r = ngx.encode_base64(s):gsub("%+", "-"):gsub("/", "_"):gsub("=+$", "")
    return r
end

function _M.unb64u(s)
    s = s:gsub("%-", "+"):gsub("_", "/")
    local pad = #s % 4
    if pad > 0 then s = s .. string.rep("=", 4 - pad) end
    return ngx.decode_base64(s)
end

-- ── 簽章 token:base64url(json) . base64url(hmac) ──────────
local function sign(body)
    return _M.b64u(ngx.hmac_sha1(cfg.secret, body))
end

local function consteq(a, b)
    if #a ~= #b then return false end
    local r = 0
    for i = 1, #a do
        r = bit.bor(r, bit.bxor(a:byte(i), b:byte(i)))
    end
    return r == 0
end

function _M.pack(tbl)
    local body = _M.b64u(cjson.encode(tbl))
    return body .. "." .. sign(body)
end

function _M.unpack(token)
    if type(token) ~= "string" or #token > 2048 then return nil end
    local body, sig = token:match("^([%w%-_]+)%.([%w%-_]+)$")
    if not body then return nil end
    if not consteq(sig, sign(body)) then return nil end
    local raw = _M.unb64u(body)
    if not raw then return nil end
    local t = cjson.decode(raw)
    if type(t) ~= "table" then return nil end
    return t
end

-- ── 用戶識別:IP 區段 + UA 雜湊(challenge、滑塊 token 綁定用;IP 區段也用在頻率限制) ─
-- IPv4 取 /24、IPv6 取 /64,手機切換基地台時較不會失效
function _M.ip_bucket()
    local b = ngx.var.binary_remote_addr or ""
    if #b == 4 then return rstr.to_hex(b:sub(1, 3)) end
    return rstr.to_hex(b:sub(1, 8))
end

function _M.ua_hash()
    return ngx.md5(ngx.var.http_user_agent or ""):sub(1, 16)
end

function _M.rand_id()
    return rstr.to_hex(resty_random.bytes(16))
end

-- 0~1 之間的隨機小數(用密碼學亂數,不依賴 math.randomseed)
function _M.rand_float()
    local b = resty_random.bytes(4)
    local n = ((b:byte(1) * 256 + b:byte(2)) * 256 + b:byte(3)) * 256 + b:byte(4)
    return n / 4294967295
end

function _M.incr(dict_name, key, ttl)
    local v = ngx.shared[dict_name]:incr(key, 1, 0, ttl)
    return v or 0
end

-- 是否為 HTTPS。前面有 TLS 終結的 LB / CDN 時,nginx 看到的 scheme 是 http,
-- 要開 trust_forwarded_proto 改讀 X-Forwarded-Proto。
-- 預設不信任:這個標頭用戶端可以自己帶,偽造成 http 就能避開 HTTPS 才做的評分項目
function _M.is_https()
    if ngx.var.scheme == "https" then return true end
    if cfg.trust_forwarded_proto then
        local p = ngx.var.http_x_forwarded_proto
        return p ~= nil and p:lower() == "https"
    end
    return false
end

return _M
