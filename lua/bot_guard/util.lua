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

-- ── 用戶識別:IP 區段 + UA 雜湊(cookie 綁定用) ─────────────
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

-- 只允許站內相對路徑,避免 open redirect
-- 1. 擋所有控制字元(%c = 0x00–0x1F、0x7F):瀏覽器解析網址時會刪掉 Tab / 換行,
--    "/\t/evil.com" 會變成 "//evil.com" 而跳到外站
-- 2. 擋反斜線:瀏覽器把 "\" 當成 "/","/\evil.com" 一樣會變成外站
-- 3. 擋轉頁本身(/go、/go?…)與 /bg/ 驗證端點,避免導回轉頁形成迴圈;
--    /gossip 這類只是開頭相同的正常路徑要放行
function _M.safe_path(r)
    if type(r) ~= "string" or r == "" then return "/" end
    if r:sub(1, 1) ~= "/" or r:sub(1, 2) == "//" or r:find("[%c\\]") then return "/" end
    local head = r:sub(1, 4)
    if r == "/go" or head == "/go?" or head == "/go#" or head == "/bg/" then return "/" end
    return r:sub(1, 512)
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

-- ── IPv4 CIDR 清單(依第一個 octet 分桶) ───────────────────
local function ip4_to_int(ip)
    local a, b, c, d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not a then return nil end
    a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
    if a > 255 or b > 255 or c > 255 or d > 255 then return nil end
    return ((a * 256 + b) * 256 + c) * 256 + d
end

function _M.load_cidrs(path)
    local list, count = {}, 0
    local f = io.open(path, "r")
    if not f then
        ngx.log(ngx.WARN, "bot_guard: cannot open list ", path)
        return list, 0
    end
    for line in f:lines() do
        line = line:gsub("#.*", ""):match("^%s*(.-)%s*$")
        local ip, bits = line:match("^([%d%.]+)/(%d+)$")
        if not ip then
            ip = line:match("^([%d%.]+)$")
            bits = ip and "32"
        end
        local n = ip and ip4_to_int(ip)
        bits = tonumber(bits)
        if n and bits and bits >= 0 and bits <= 32 then
            local size  = 2 ^ (32 - bits)
            local net   = n - (n % size)
            local first = math.floor(net / 16777216)
            local last  = math.floor((net + size - 1) / 16777216)
            for o = first, last do
                list[o] = list[o] or {}
                local bucket = list[o]
                bucket[#bucket + 1] = { net, size }
            end
            count = count + 1
        end
    end
    f:close()
    return list, count
end

function _M.cidr_match(list, ip)
    local n = ip and ip4_to_int(ip)
    if not n then return false end
    local bucket = list[math.floor(n / 16777216)]
    if not bucket then return false end
    for i = 1, #bucket do
        local e = bucket[i]
        if n >= e[1] and n < e[1] + e[2] then return true end
    end
    return false
end

return _M
