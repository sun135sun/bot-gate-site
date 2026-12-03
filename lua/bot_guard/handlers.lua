local cjson        = require "cjson.safe"
local resty_sha256 = require "resty.sha256"
local rstr         = require "resty.string"
local bit          = require "bit"
local cfg          = require "bot_guard.config"
local util         = require "bot_guard.util"
local score        = require "bot_guard.score"

local _M = {}
local TEMPLATE

---------------------------------------------------------------------------
-- 啟動
---------------------------------------------------------------------------
function _M.init(prefix)
    if prefix:sub(-1) ~= "/" then prefix = prefix .. "/" end

    if not cfg.secret or #cfg.secret < 16 then
        -- 在 master 產生,fork 出來的 worker 共用同一把
        cfg.secret = rstr.to_hex(require("resty.random").bytes(32))
        ngx.log(ngx.WARN, "bot_guard: BOTGUARD_SECRET not set, using a random secret (cookies reset on restart)")
    end

    score.load_lists(prefix)

    local f = assert(io.open(prefix .. "html/gate.html", "r"))
    TEMPLATE = f:read("*a")
    f:close()
end

---------------------------------------------------------------------------
-- 小工具
---------------------------------------------------------------------------
local function json_out(tbl, status)
    ngx.status = status or 200
    ngx.header.content_type = "application/json; charset=utf-8"
    ngx.header["Cache-Control"] = "no-store"
    ngx.print(cjson.encode(tbl))
    return ngx.exit(ngx.OK)
end

local function read_json()
    if ngx.req.get_method() ~= "POST" then return nil end
    -- 同源檢查:瀏覽器的 fetch 一定帶 Origin
    local origin = ngx.var.http_origin
    if origin then
        local host = origin:match("^https?://([^/]+)$")
        if host ~= ngx.var.http_host then return nil end
    end
    ngx.req.read_body()
    local b = ngx.req.get_body_data()
    if not b then return nil end
    local j = cjson.decode(b)
    if type(j) ~= "table" then return nil end
    return j
end

local function log_decision(stage, total, reasons)
    if not cfg.log_decisions then return end
    ngx.log(ngx.NOTICE, "bot_guard ", stage, " ip=", ngx.var.remote_addr,
            " score=", total, " reasons=", table.concat(reasons, ","),
            " ua=", ngx.var.http_user_agent or "-")
end

local function leading_zero_bits(bin)
    local n = 0
    for i = 1, #bin do
        local b = bin:byte(i)
        if b == 0 then
            n = n + 8
        else
            local m = 128
            while bit.band(b, m) == 0 do
                n = n + 1
                m = bit.rshift(m, 1)
            end
            return n
        end
    end
    return n
end

local function pow_ok(id, nonce, bits)
    if type(nonce) ~= "string" or not nonce:match("^%d+$") or #nonce > 10 then return false end
    local sha = resty_sha256:new()
    sha:update(id .. ":" .. nonce)
    return leading_zero_bits(sha:final()) >= bits
end

local function cookie_attrs()
    return util.is_https() and "; Path=/; SameSite=Lax; Secure" or "; Path=/; SameSite=Lax"
end

local function clear_flag_cookie()
    return cfg.flag_cookie .. "=; Max-Age=0" .. cookie_attrs()
end

local function set_pass_cookie()
    local tok = util.pack({
        k  = "pass",
        e  = ngx.time() + cfg.pass_ttl,
        ip = util.ip_bucket(),
        ua = util.ua_hash(),
    })
    ngx.header["Set-Cookie"] = {
        cfg.cookie_name .. "=" .. tok .. "; Max-Age=" .. cfg.pass_ttl .. "; HttpOnly" .. cookie_attrs(),
        clear_flag_cookie(),   -- 通過驗證就清掉「未驗證」標記
    }
end

local function new_slider()
    local id     = util.rand_id()
    local target = math.floor((0.35 + util.rand_float() * 0.5) * 10000) / 10000
    ngx.shared.bg_nonce:set("sl:" .. id, target, cfg.slider_ttl)
    return {
        action = "slider",
        sid    = util.pack({ k = "sl", id = id, ip = util.ip_bucket(), ua = util.ua_hash(), t = ngx.now() }),
        target = target,
    }
end

local function same_client(t)
    return t.ip == util.ip_bucket() and t.ua == util.ua_hash()
end

---------------------------------------------------------------------------
-- location / :需要通行 cookie
---------------------------------------------------------------------------
function _M.protect()
    local tok = ngx.var["cookie_" .. cfg.cookie_name]
    local p = tok and util.unpack(tok)
    if p and p.k == "pass" and type(p.e) == "number" and p.e > ngx.time() and same_client(p) then
        -- 已驗證:若殘留「未驗證」標記就順手清掉
        if ngx.var["cookie_" .. cfg.flag_cookie] then
            ngx.header["Set-Cookie"] = clear_flag_cookie()
        end
        return
    end

    -- 保底轉頁:轉頁 N 秒內沒判定完,帶 bg_t 暫行憑證進來 → 標記為未驗證流量
    local bt = ngx.var.arg_bg_t
    if bt then
        local pv = util.unpack(ngx.unescape_uri(bt))
        if pv and pv.k == "prov" and type(pv.e) == "number" and pv.e > ngx.time()
           and same_client(pv)
           and (ngx.req.is_internal()
                or ngx.shared.bg_nonce:add("prov:" .. pv.id, true, cfg.provisional_ttl)) then
            ngx.header["Cache-Control"] = "no-store"
            ngx.header["X-Robots-Tag"]  = "noindex, nofollow"
            ngx.header["Set-Cookie"]    = cfg.flag_cookie .. "=unverified; Max-Age=60" .. cookie_attrs()
            log_decision("provisional", -1, { "timeout_fallback" })
            if cfg.provisional_serve_real then return end
            return ngx.exec("/_unverified.html")
        end
    end

    ngx.header["Cache-Control"] = "no-store"
    return ngx.redirect("/go?r=" .. ngx.escape_uri(ngx.var.request_uri), 302)
end

---------------------------------------------------------------------------
-- /go :轉頁
---------------------------------------------------------------------------
function _M.gate()
    ngx.header["Cache-Control"] = "no-store"
    ngx.header["X-Robots-Tag"]  = "noindex, nofollow"

    local ss, why, rate_limited = score.server_score()
    log_decision("gate", ss, why)

    if ss >= cfg.hard_block_score then
        -- 429 只給頻率超限:爬蟲看到 429 會照 backoff 重試,對自報身分的爬蟲要回 403 叫它別再來
        ngx.header.content_type = "text/plain; charset=utf-8"
        if rate_limited then
            ngx.status = 429
            ngx.header["Retry-After"] = tostring(cfg.rate_window)
            ngx.say("Too many requests")
        else
            ngx.status = 403
            ngx.say("Access denied")
        end
        return ngx.exit(ngx.OK)
    end

    -- 已有效通行就直接放行
    local tok = ngx.var["cookie_" .. cfg.cookie_name]
    local p = tok and util.unpack(tok)
    local r = util.safe_path(ngx.var.arg_r and ngx.unescape_uri(ngx.var.arg_r))
    if p and p.k == "pass" and type(p.e) == "number" and p.e > ngx.time() and same_client(p) then
        return ngx.redirect(r, 302)
    end

    local id   = util.rand_id()
    local bits = (ss >= cfg.slider_score) and cfg.pow_bits_suspicious or cfg.pow_bits
    local challenge = util.pack({
        k = "ch", id = id, ip = util.ip_bucket(), ua = util.ua_hash(),
        t = ngx.now(), ss = ss, d = bits,
    })

    -- 保底用的一次性暫行憑證(只在 fallback_seconds 到期仍未判定時使用)
    local prov = cfg.fallback_seconds > 0 and util.pack({
        k = "prov", id = id, ip = util.ip_bucket(), ua = util.ua_hash(),
        e = ngx.time() + cfg.provisional_ttl,
    }) or nil

    local data = (cjson.encode({
        c = challenge, id = id, d = bits, r = r,
        p = prov, fb = cfg.fallback_seconds,
    }):gsub("<", "\\u003c"))
    local html = TEMPLATE:gsub("__BG_DATA__", function() return data end)

    ngx.header.content_type = "text/html; charset=utf-8"
    ngx.print(html)
end

---------------------------------------------------------------------------
-- /bg/verify :前端指紋 + PoW
---------------------------------------------------------------------------
function _M.verify()
    local j = read_json()
    if not j then return json_out({ action = "block" }, 400) end

    local ch = util.unpack(j.c)
    if not (ch and ch.k == "ch" and type(ch.t) == "number") then
        return json_out({ action = "reload" }, 400)
    end
    if not same_client(ch) then return json_out({ action = "reload" }, 400) end

    local age = ngx.now() - ch.t
    if age > cfg.challenge_ttl then return json_out({ action = "reload" }) end

    -- 一次性:防重放
    if not ngx.shared.bg_nonce:add("used:" .. ch.id, true, cfg.challenge_ttl) then
        return json_out({ action = "reload" }, 409)
    end

    if not pow_ok(ch.id, j.n, ch.d) then
        log_decision("verify", -1, { "bad_pow" })
        return json_out(new_slider())
    end

    local cs, why = score.client_score(j.s, age)
    local total = (ch.ss or 0) + cs
    log_decision("verify", total, why)

    if total < cfg.slider_score then
        set_pass_cookie()
        return json_out({ action = "go", url = util.safe_path(j.r), delay = 1200 })
    end

    -- 可疑:不自動轉頁、不給「立即前往」,改滑動驗證
    return json_out(new_slider())
end

---------------------------------------------------------------------------
-- /bg/slider :滑動驗證
---------------------------------------------------------------------------
function _M.slider()
    local j = read_json()
    if not j then return json_out({ ok = false, action = "block" }, 400) end

    local st = util.unpack(j.sid)
    if not (st and st.k == "sl" and same_client(st)) then
        return json_out({ ok = false, action = "reload" }, 400)
    end

    local bucket = util.ip_bucket()
    local fails  = ngx.shared.bg_rate:get("sf:" .. bucket) or 0
    if fails >= cfg.slider_max_fail then
        return json_out({ ok = false, action = "block", msg = "嘗試次數過多,請稍後再試" }, 429)
    end

    local dict   = ngx.shared.bg_nonce
    local target = dict:get("sl:" .. st.id)
    if not target then
        local nxt = new_slider()
        nxt.ok, nxt.msg = false, "驗證已逾時,請再滑一次"
        return json_out(nxt)
    end
    dict:delete("sl:" .. st.id)   -- 一次性

    local ok, why = score.check_slide(j, target)
    log_decision("slider", ok and 0 or 1, { why })

    if ok then
        set_pass_cookie()
        return json_out({ ok = true, url = util.safe_path(j.r) })
    end

    util.incr("bg_rate", "sf:" .. bucket, cfg.slider_fail_window)
    local nxt = new_slider()
    nxt.ok, nxt.msg = false, "驗證未通過,請再試一次"
    return json_out(nxt)
end

return _M
