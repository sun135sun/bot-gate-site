local cjson        = require "cjson.safe"
local resty_sha256 = require "resty.sha256"
local bit          = require "bit"
local cfg          = require "bot_guard.config"
local util         = require "bot_guard.util"
local score        = require "bot_guard.score"

local _M = {}
local PREFIX
-- 轉頁頁面(風格名稱 → 已換好版本號的 HTML);"" = 預設的 gate.html。false = 找不到,不再重讀
local TEMPLATES = {}

-- 首頁網址的格式:http(s):// 開頭,可以有路徑,不能有參數或 #
-- (參數由轉導頁接上去;nginx 的保底轉址也是直接接 ?參數)。只有網域時補一個 /,統一成 https://網域/?參數。
-- 網域最前面可以是 *.(https://*.example.com/):原樣放進頁面,由瀏覽器轉走前換成隨機子網域(gate.js 的 landing),
-- 避開首頁的 CDN 快取。* 出現在其他地方(www.*.com、路徑)瀏覽器不會換、會轉到壞掉的網址,所以當成格式不對
-- 格式不對回傳 nil
local function normalize_target(t)
    if type(t) ~= "string" or not t:match("^https?://[^/?#]+[^?#]*$") then return nil end
    if t:gsub("^(https?://)%*%.", "%1", 1):find("*", 1, true) then return nil end
    if not t:match("^https?://[^/]+/") then t = t .. "/" end
    return t
end

---------------------------------------------------------------------------
-- 啟動
---------------------------------------------------------------------------
function _M.init(prefix)
    if prefix:sub(-1) ~= "/" then prefix = prefix .. "/" end

    -- 金鑰沒填或太短就不啟動:短的金鑰容易被猜出來,猜到就能自己做驗證碼
    if type(cfg.secret) ~= "string" or #cfg.secret < 16 then
        error("bot_guard: config.lua 的 secret(金鑰)要設成 16 個字以上的隨機文字")
    end

    PREFIX = prefix
    TEMPLATES = {}
    -- 預設頁面啟動時就讀:檔案壞了直接啟動失敗,不要等到有人開轉導頁才發現
    TEMPLATES[""] = assert(_M.load_template(""), "bot_guard: 讀不到 html/gate.html 或 html/gate-assets/gate.css")
end

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

-- 讀一個風格的轉頁頁面:"" = gate.html + gate.css,其他名稱 = gate-<名稱>.html + gate-<名稱>.css
-- (css 由 html 自己引用,這裡只拿來算版本號)。讀不到回傳 nil
-- 版本號:gate.js / css 會被瀏覽器和 CDN 快取 1 小時。更新程式後如果拿到「新的頁面 + 舊的 JS」,
-- 頁面資料格式對不上就會壞掉,所以網址後面加上依檔案內容算的版本號:檔案一改網址就變,不用手動清快取
function _M.load_template(name)
    local base = PREFIX .. "html/" .. (name == "" and "gate" or ("gate-" .. name))
    local html = read_file(base .. ".html")
    local js   = read_file(PREFIX .. "html/gate-assets/gate.js")
    local css  = read_file(PREFIX .. "html/gate-assets/" .. (name == "" and "gate" or ("gate-" .. name)) .. ".css")
    if not (html and js and css) then return nil end
    return (html:gsub("__BG_VER__", ngx.md5(js .. css):sub(1, 10)))
end

-- 這次請求要用的頁面:轉導頁網域在 nginx 設的 $bg_style,用 X-BG-Style 標頭帶過來(跟 X-BG-Target 一樣,
-- 訪客自己帶的會被 nginx 蓋掉)。讓同一台的多個轉導頁網域各用各的風格。
-- 1. 沒設 → gate.html
-- 2. 名稱只接受小寫英數字(會拼成檔名,不能有 / 或 ..)
-- 3. 第一次用到才讀檔,之後每個 worker 自己記著(改了檔案要 reload 才會重讀)
-- 4. 名稱不對或檔案不在 → 寫 error log(檔案不在的話每個 worker 只寫第一次)、改用 gate.html,
--    訪客照樣能轉頁(deploy.sh 部署前已檢查過檔案,這裡只防手動改錯)
local function template()
    local name = ngx.var.http_x_bg_style or ""
    if name == "" then return TEMPLATES[""] end
    local t = TEMPLATES[name]
    if t == nil then
        local valid = #name <= 32 and name:match("^[a-z0-9]+$")
        t = valid and _M.load_template(name) or false
        -- 只記合法的名稱:名稱亂掉時每次都寫 log(設定錯了要看得到),也不會一直記新名字占記憶體
        if valid then TEMPLATES[name] = t end
        if not t then
            ngx.log(ngx.ERR, "bot_guard: 轉導頁 ", ngx.var.http_host or "-", " 的風格 ", name,
                    " 找不到 html/gate-", name, ".html 或 gate-assets/gate-", name, ".css(nginx 的 $bg_style),改用 gate.html")
        end
    end
    return t or TEMPLATES[""]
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

-- extra:附加在 reasons 後面的欄位(例如 gate 階段記這次轉去的首頁)
local function log_decision(stage, total, reasons, extra)
    if not cfg.log_decisions then return end
    ngx.log(ngx.NOTICE, "bot_guard ", stage, " ip=", ngx.var.remote_addr,
            " score=", total, " reasons=", table.concat(reasons, ","),
            extra and (" " .. extra) or "",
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

-- 這次請求要轉去的首頁:轉導頁網域在 nginx 設的 $bg_target_url,用 X-BG-Target 標頭帶過來。
-- 首頁只設在 nginx 一個地方,一個判斷程式可以服務多個轉導頁網域、各轉各的首頁。
-- 這個標頭可以信任:判斷程式只聽本機,nginx/bot-gate.conf 一定會用 proxy_set_header 覆寫,訪客自己帶的會被蓋掉。
-- 沒設或格式不對回傳 nil(呼叫端顯示錯誤,不會轉到錯的地方)
local function target_url()
    local h = ngx.var.http_x_bg_target
    local t = normalize_target(h)
    if not t then
        ngx.log(ngx.ERR, "bot_guard: 轉導頁 ", ngx.var.http_host or "-", " 的首頁網址沒有設定或格式不對",
                "(nginx 轉導頁 server 的 $bg_target_url):", h or "(沒有)")
    end
    return t
end

-- 轉到首頁的網址:首頁網址(home)+ link + 轉導頁連結的參數 + (被標記時)judge=f(順序照使用者指定)
-- 1. 首頁網址固定用設定值,轉導頁的路徑不接過去(轉導頁的 /index.html 不是首頁的路徑),
--    所以也不會被拿去轉到別的網站(open redirect)
-- 2. 帶過去的參數先拿掉 link、judge:避免重複,也避免有人自己在連結上帶 judge=…
-- 3. link 放訪客點的轉導頁連結,完全照原樣(含 scheme、host、路徑、所有參數),首頁拿來算來源流量
local function landing_url(home, r, judged)
    r = clean_uri(r)
    local strip = { [cfg.link_param] = true, [cfg.judge_param] = true }
    local keep = {}
    for piece in (r:match("%?([^#]*)") or ""):gmatch("[^&]+") do
        if not strip[ngx.unescape_uri(piece:match("^[^=]*"))] then keep[#keep + 1] = piece end
    end
    local link = (util.is_https() and "https://" or "http://") .. (ngx.var.http_host or "") .. r
    local out = { cfg.link_param .. "=" .. ngx.escape_uri(link) }
    for _, p in ipairs(keep) do out[#out + 1] = p end
    if judged then out[#out + 1] = cfg.judge_param .. "=f" end
    return home .. "?" .. table.concat(out, "&")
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

-- 滑塊通過 cookie:伺服器簽章(HttpOnly),綁 IP 區段 + 瀏覽器,別人偽造不了、拿去別的地方也沒用
local function cookie_attrs()
    return "; Path=/; HttpOnly; SameSite=Lax" .. (util.is_https() and "; Secure" or "")
end

local function set_pass_cookie()
    local tok = util.pack({ k = "sp", e = ngx.time() + cfg.pass_ttl, ip = util.ip_bucket(), ua = util.ua_hash() })
    ngx.header["Set-Cookie"] = cfg.pass_cookie .. "=" .. tok .. "; Max-Age=" .. cfg.pass_ttl .. cookie_attrs()
end

local function has_pass_cookie()
    local tok = ngx.var["cookie_" .. cfg.pass_cookie]
    local p = tok and util.unpack(tok)
    return p ~= nil and p.k == "sp" and type(p.e) == "number" and p.e > ngx.time()
           and p.ip == util.ip_bucket() and p.ua == util.ua_hash()
end

-- 連結預覽機器人(LINE、FB、Telegram 等貼連結時來抓標題和圖片的):UA 含 config.preview_bots 任一字串。
-- 回傳命中的字串,不是就回傳 nil
local function preview_bot()
    local ua = (ngx.var.http_user_agent or ""):lower()
    for _, p in ipairs(cfg.preview_bots) do
        if ua:find(p, 1, true) then return p end
    end
end

local function html_escape(s)
    return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

-- 給預覽機器人的小頁面:只有預覽卡片用的 og 標籤,不轉頁、不含首頁網址
-- (任何程式假裝成預覽機器人也只拿得到標題和圖片)。
-- 標題 / 說明 / 圖片:nginx 轉導頁 server 設的 $bg_preview_*(用 X-BG-Preview-* 帶過來)優先,沒有用 config.lua 預設
local function preview_page(bot)
    local function pick(var, default)
        local v = ngx.var[var]
        if v and v ~= "" then return v end
        return default or ""
    end
    local title = pick("http_x_bg_preview_title", cfg.preview_title)
    local desc  = pick("http_x_bg_preview_desc", cfg.preview_description)
    local image = pick("http_x_bg_preview_image", cfg.preview_image)
    local url   = (util.is_https() and "https://" or "http://") .. (ngx.var.http_host or "")
                  .. clean_uri(ngx.var.request_uri)
    log_decision("preview", 0, { "preview_bot:" .. bot })

    local m = {
        '<!doctype html><html lang="zh-Hant"><head><meta charset="utf-8">',
        '<meta name="robots" content="noindex, nofollow">',
        '<title>', html_escape(title), '</title>',
        '<meta property="og:type" content="website">',
        '<meta property="og:title" content="', html_escape(title), '">',
        '<meta property="og:url" content="', html_escape(url), '">',
        '<meta name="twitter:card" content="', image ~= "" and "summary_large_image" or "summary", '">',
    }
    if desc ~= "" then
        m[#m + 1] = '<meta name="description" content="' .. html_escape(desc) .. '">'
        m[#m + 1] = '<meta property="og:description" content="' .. html_escape(desc) .. '">'
    end
    if image ~= "" then
        m[#m + 1] = '<meta property="og:image" content="' .. html_escape(image) .. '">'
    end
    m[#m + 1] = '</head><body></body></html>'

    -- 預覽平台本來就會快取卡片;給 10 分鐘,改了標題圖片後不用等太久。
    -- 用 private 不用 public:同一個網址真人拿的是轉頁頁面,CDN 若照 public 快取這頁(快取不分 User-Agent),
    -- 之後的真人會拿到這個不會轉頁的小頁面
    ngx.header["Cache-Control"] = "private, max-age=600"
    ngx.header.content_type = "text/html; charset=utf-8"
    ngx.print(table.concat(m))
end

-- 假量 cookie:轉導頁的 JS 判定假量(3 秒沒判定完、滑塊失敗到上限)時寫入,伺服器只讀。
-- 不簽章:有這張 cookie 只會讓自己多一道滑塊,偽造沒有好處
local function has_fake_cookie()
    return ngx.var["cookie_" .. cfg.fake_cookie] ~= nil
end

---------------------------------------------------------------------------
-- 轉導頁(轉導頁網域的每個路徑都是轉頁)
-- 0. 連結預覽機器人 → 只有預覽資訊的小頁面(不評分、不轉頁)
-- 1. 伺服器端初評 >= hard_block_score:
--    看起來是瀏覽器(可能是真人被誤判,例如型號名稱特殊)→ 直接給滑塊,讓他自己證明;
--    其他(自報 AI 爬蟲、curl / Python 等程式工具、headless)→ 403
-- 2. 有假量 cookie、或同一段 IP 打太多次(超過 rate_gate_hard)→ 不跑自動判斷,頁面一打開就是滑塊。
--    打太多次的情況,這個瀏覽器最近滑塊通過過(有滑塊通過 cookie)就不強制滑塊,走一般判斷
-- 3. 其他 → 轉頁頁面(PoW + 環境偵測,結果送 /bg/verify)
-- 頁面裡另外放「首頁 + judge=f」的網址:3 秒內沒判定完時由 JS 直接轉過去,不再經過伺服器
-- (會超時通常就是伺服器或網路慢,這時候再打一次伺服器也一樣慢)
---------------------------------------------------------------------------
function _M.gate()
    ngx.header["Cache-Control"] = "no-store"
    ngx.header["X-Robots-Tag"]  = "noindex, nofollow"

    local bot = preview_bot()
    if bot then return preview_page(bot) end

    local home = target_url()
    local ss, why, rate_limited, browser_like = score.server_score()
    if has_fake_cookie() then why[#why + 1] = "fake_cookie" end
    if rate_limited and has_pass_cookie() then
        rate_limited = false
        why[#why + 1] = "slider_passed"
    end
    local high = ss >= cfg.hard_block_score
    if high and browser_like then why[#why + 1] = "high_score_slider" end
    log_decision("gate", ss, why, "target=" .. (home or "-"))

    if high and not browser_like then
        -- 自報身分的爬蟲、程式工具:403 叫它別再來
        ngx.status = 403
        ngx.header.content_type = "text/plain; charset=utf-8"
        ngx.say("Access denied")
        return ngx.exit(ngx.OK)
    end

    -- 首頁沒設:顯示錯誤。用 421 不用 5xx:nginx 遇到 5xx 會保底轉到 $bg_target_url,而它就是沒設的那個
    if not home then
        ngx.status = 421
        ngx.header.content_type = "text/plain; charset=utf-8"
        ngx.say("此轉導頁還沒有設定首頁網址,請聯絡網站管理員。")
        return ngx.exit(ngx.OK)
    end

    local r = clean_uri(ngx.var.request_uri)
    local data = {
        jf = landing_url(home, r, true),
        fb = cfg.fallback_seconds,
        fk = { n = cfg.fake_cookie, ttl = cfg.fake_ttl },
        jn = cfg.judge_param,
    }
    if has_fake_cookie() or rate_limited or high then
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
    local html = template():gsub("__BG_DATA__", function() return json end)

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
    local home = target_url()
    if not home then return json_out({ action = "block" }, 421) end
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
        return json_out({ action = "go", url = landing_url(home, r, false), delay = 1200 })
    end

    -- 可疑:不自動轉頁、不給「立即前往」,改滑動驗證
    return json_out(new_slider(r))
end

---------------------------------------------------------------------------
-- /bg/slider :滑動驗證
-- 1. 通過 → 轉到首頁 + link(轉導頁的 JS 會清掉假量 cookie)
-- 2. 失敗 → 計一次失敗(同一 IP 區段 + 同一個瀏覽器,從第一次失敗起算 slider_fail_window 秒),給新目標
--    加上瀏覽器(UA):手機網路很多人共用同一段 IP,只用 IP 算的話,一個機器程式滑錯 5 次,
--    同一段 IP 的真人第一次滑就會被標假量
-- 3. 失敗次數到 slider_max_fail → 不再給滑塊,轉到首頁 + link + judge=f(JS 會寫假量 cookie)
--    計數放伺服器端:放在頁面裡的話重新整理就歸零了
---------------------------------------------------------------------------
local function slider_judge(home, r)
    log_decision("judge", -1, { "slider_max_fail" })
    return json_out({ ok = false, action = "judge", url = landing_url(home, r, true) })
end

function _M.slider()
    local j = read_json()
    if not j then return json_out({ ok = false, action = "block" }, 400) end

    local st = util.unpack(j.sid)
    if not (st and st.k == "sl" and same_client(st)) then
        return json_out({ ok = false, action = "reload" }, 400)
    end
    local r = clean_uri(st.r)
    -- home = 首頁網址;下面的 target 是滑塊的目標位置,兩個不要搞混
    local home = target_url()
    if not home then return json_out({ ok = false, action = "block" }, 421) end

    local fkey  = "sf:" .. util.ip_bucket() .. ":" .. util.ua_hash()
    local fails = ngx.shared.bg_rate:get(fkey) or 0
    if fails >= cfg.slider_max_fail then return slider_judge(home, r) end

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
        set_pass_cookie()
        return json_out({ ok = true, url = landing_url(home, r, false) })
    end

    if util.incr("bg_rate", fkey, cfg.slider_fail_window) >= cfg.slider_max_fail then
        return slider_judge(home, r)
    end
    local nxt = new_slider(r)
    nxt.ok, nxt.msg = false, "驗證未通過,請再試一次"
    return json_out(nxt)
end

return _M
