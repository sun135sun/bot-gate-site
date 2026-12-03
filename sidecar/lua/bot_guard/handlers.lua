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
        ngx.log(ngx.WARN, "bot_guard: BOTGUARD_SECRET not set, using a random secret (pending challenges reset on restart)")
    end

    local f = assert(io.open(prefix .. "html/gate.html", "r"))
    TEMPLATE = f:read("*a")
    f:close()

    -- 首頁網址寫在 gate.html 的 <meta name="bg-target" content="…">。
    -- 可以有路徑,不能有參數或 #(參數由轉導頁接上去;nginx 的保底轉址也是直接接 ?參數)。
    -- 只有網域時補一個 /,讓網址統一成 https://網域/?參數
    local t = TEMPLATE:match('<meta%s+name="bg%-target"%s+content="([^"]*)"') or ""
    if not t:match("^https?://[^/?#]+[^?#]*$") then
        error('bot_guard: gate.html 的 <meta name="bg-target" content="…"> 要設成首頁網址,'
              .. '例如 https://www.example.com/(不能有 ? 或 #),目前是:' .. t)
    end
    if not t:match("^https?://[^/]+/") then t = t .. "/" end
    cfg.target_url = t
    -- 範例值沒改就上線的話,所有訪客都會被轉到 localhost
    if t:match("^https?://localhost[:/]") or t:match("^https?://127%.") then
        ngx.log(ngx.WARN, "bot_guard: 首頁網址是本機位址 ", t, ",上線前要改 gate.html 的 bg-target")
    end
    ngx.log(ngx.NOTICE, "bot_guard: 首頁網址 ", t)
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

-- 訪客點的轉導頁網址(request_uri)。只接受 / 開頭、沒有控制字元的路徑,其他一律當成 /
local function clean_uri(r)
    if type(r) ~= "string" or r:sub(1, 1) ~= "/" or r:find("%c") then return "/" end
    return r:sub(1, 2048)
end

-- 轉到首頁的網址:首頁網址(target_url)+ 轉導頁連結的參數 + link + (被標記時)judge=f
-- 1. 首頁網址固定用設定值,轉導頁的路徑不接過去(轉導頁的 /index.html 不是首頁的路徑),
--    所以也不會被拿去轉到別的網站(open redirect)
-- 2. 帶過去的參數先拿掉 link、judge:避免重複,也避免有人自己在連結上帶 judge=…
-- 3. link 放訪客點的轉導頁連結,完全照原樣(含 scheme、host、路徑、所有參數),首頁拿來算來源流量
local function landing_url(r, judged)
    r = clean_uri(r)
    local strip = { [cfg.link_param] = true, [cfg.judge_param] = true }
    local keep = {}
    for piece in (r:match("%?([^#]*)") or ""):gmatch("[^&]+") do
        if not strip[ngx.unescape_uri(piece:match("^[^=]*"))] then keep[#keep + 1] = piece end
    end
    local link = (util.is_https() and "https://" or "http://") .. (ngx.var.http_host or "") .. r
    keep[#keep + 1] = cfg.link_param .. "=" .. ngx.escape_uri(link)
    if judged then keep[#keep + 1] = cfg.judge_param .. "=f" end
    return cfg.target_url .. "?" .. table.concat(keep, "&")
end

local function same_client(t)
    return t.ip == util.ip_bucket() and t.ua == util.ua_hash()
end

-- r(轉導頁連結)簽在 token 裡,不相信前端回傳的網址
local function new_slider(r)
    local id     = util.rand_id()
    local target = math.floor((0.35 + util.rand_float() * 0.5) * 10000) / 10000
    ngx.shared.bg_nonce:set("sl:" .. id, target, cfg.slider_ttl)
    return {
        action = "slider",
        sid    = util.pack({ k = "sl", id = id, ip = util.ip_bucket(), ua = util.ua_hash(), t = ngx.now(), r = r }),
        target = target,
    }
end

-- 假量 cookie:轉導頁的 JS 判定假量(3 秒沒判定完、滑塊失敗到上限)時寫入,伺服器只讀。
-- 不簽章:有這張 cookie 只會讓自己多一道滑塊,偽造沒有好處
local function has_fake_cookie()
    return ngx.var["cookie_" .. cfg.fake_cookie] ~= nil
end

---------------------------------------------------------------------------
-- 轉導頁(轉導頁網域的每個路徑都是轉頁)
-- 1. 伺服器端初評 >= hard_block_score → 403(頻率超限 429)
-- 2. 有假量 cookie → 不跑自動判斷,頁面一打開就是滑塊
-- 3. 其他 → 轉頁頁面(PoW + 環境偵測,結果送 /bg/verify)
-- 頁面裡另外放「首頁 + judge=f」的網址:3 秒內沒判定完時由 JS 直接轉過去,不再經過伺服器
-- (會超時通常就是伺服器或網路慢,這時候再打一次伺服器也一樣慢)
---------------------------------------------------------------------------
function _M.gate()
    ngx.header["Cache-Control"] = "no-store"
    ngx.header["X-Robots-Tag"]  = "noindex, nofollow"

    local ss, why, rate_limited = score.server_score()
    if has_fake_cookie() then why[#why + 1] = "fake_cookie" end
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

    local r = clean_uri(ngx.var.request_uri)
    local data = {
        jf = landing_url(r, true),
        fb = cfg.fallback_seconds,
        fk = { n = cfg.fake_cookie, ttl = cfg.fake_ttl },
    }
    if has_fake_cookie() then
        data.sl = new_slider(r)
    else
        local id = util.rand_id()
        data.id  = id
        data.d   = (ss >= cfg.slider_score) and cfg.pow_bits_suspicious or cfg.pow_bits
        data.c   = util.pack({
            k = "ch", id = id, ip = util.ip_bucket(), ua = util.ua_hash(),
            t = ngx.now(), ss = ss, d = data.d, r = r,
        })
    end

    local json = (cjson.encode(data):gsub("<", "\\u003c"))
    local html = TEMPLATE:gsub("__BG_DATA__", function() return json end)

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

    local r = clean_uri(ch.r)
    -- 有假量 cookie 一律滑塊(正常流程不會走到這裡,轉頁頁面直接給滑塊;這裡擋直接打 API 的)
    if has_fake_cookie() then return json_out(new_slider(r)) end

    if not pow_ok(ch.id, j.n, ch.d) then
        log_decision("verify", -1, { "bad_pow" })
        return json_out(new_slider(r))
    end

    local cs, why = score.client_score(j.s, age)
    local total = (ch.ss or 0) + cs
    log_decision("verify", total, why)

    if total < cfg.slider_score then
        return json_out({ action = "go", url = landing_url(r, false), delay = 1200 })
    end

    -- 可疑:不自動轉頁、不給「立即前往」,改滑動驗證
    return json_out(new_slider(r))
end

---------------------------------------------------------------------------
-- /bg/slider :滑動驗證
-- 1. 通過 → 轉到首頁 + link(轉導頁的 JS 會清掉假量 cookie)
-- 2. 失敗 → 計一次失敗(同一 IP 區段,從第一次失敗起算 slider_fail_window 秒),給新目標
-- 3. 失敗次數到 slider_max_fail → 不再給滑塊,轉到首頁 + link + judge=f(JS 會寫假量 cookie)
--    計數放伺服器端:放在頁面裡的話重新整理就歸零了
---------------------------------------------------------------------------
local function slider_judge(r)
    log_decision("judge", -1, { "slider_max_fail" })
    return json_out({ ok = false, action = "judge", url = landing_url(r, true) })
end

function _M.slider()
    local j = read_json()
    if not j then return json_out({ ok = false, action = "block" }, 400) end

    local st = util.unpack(j.sid)
    if not (st and st.k == "sl" and same_client(st)) then
        return json_out({ ok = false, action = "reload" }, 400)
    end
    local r = clean_uri(st.r)

    local bucket = util.ip_bucket()
    local fails  = ngx.shared.bg_rate:get("sf:" .. bucket) or 0
    if fails >= cfg.slider_max_fail then return slider_judge(r) end

    local dict   = ngx.shared.bg_nonce
    local target = dict:get("sl:" .. st.id)
    if not target then
        local nxt = new_slider(r)
        nxt.ok, nxt.msg = false, "驗證已逾時,請再滑一次"
        return json_out(nxt)
    end
    dict:delete("sl:" .. st.id)   -- 一次性

    local ok, why = score.check_slide(j, target)
    log_decision("slider", ok and 0 or 1, { why })

    if ok then
        return json_out({ ok = true, url = landing_url(r, false) })
    end

    if util.incr("bg_rate", "sf:" .. bucket, cfg.slider_fail_window) >= cfg.slider_max_fail then
        return slider_judge(r)
    end
    local nxt = new_slider(r)
    nxt.ok, nxt.msg = false, "驗證未通過,請再試一次"
    return json_out(nxt)
end

return _M
