-- 風險評分:分數越高越可疑
local cfg  = require "bot_guard.config"
local util = require "bot_guard.util"

local _M = {}

local DC_LIST, RESI_LIST = {}, {}

function _M.load_lists(prefix)
    local n1, n2
    DC_LIST, n1   = util.load_cidrs(prefix .. cfg.datacenter_list)
    RESI_LIST, n2 = util.load_cidrs(prefix .. cfg.resi_proxy_list)
    ngx.log(ngx.NOTICE, "bot_guard: loaded ", n1, " datacenter / ", n2, " residential-proxy ranges")
end

-- 自報身分的 AI 爬蟲 / AI 助理抓取器
local AI_UA = {
    "gptbot", "chatgpt%-user", "oai%-searchbot", "claudebot", "claude%-web", "claude%-user",
    "claude%-searchbot", "anthropic%-ai", "perplexitybot", "perplexity%-user", "ccbot",
    "bytespider", "amazonbot", "applebot%-extended", "google%-extended", "googleother",
    "cohere%-ai", "cohere%-training", "diffbot", "youbot", "meta%-externalagent",
    "meta%-externalfetcher", "facebookbot", "imagesiftbot", "timpibot", "omgili",
    "ai2bot", "duckassistbot", "mistralai%-user", "petalbot", "scrapy", "firecrawl",
    "crawl4ai", "jina", "brightbot", "novaact",
}

-- 一般爬蟲、HTTP 函式庫、自動化工具
local BOT_UA = {
    "bot[%W_]", "bot$", "crawl", "spider", "slurp", "headless", "phantomjs", "selenium",
    "playwright", "puppeteer", "python", "aiohttp", "httpx", "curl/", "wget", "go%-http",
    "java/", "okhttp", "node%-fetch", "undici", "axios", "libwww", "httpclient",
    "postmanruntime", "insomnia", "colly", "nutch", "lighthouse",
}

local function hv(h, name)
    local v = h[name]
    if type(v) == "table" then v = v[1] end
    return v
end

local function ua_platform(ua)
    if ua:find("android", 1, true) then return "Android" end
    if ua:find("windows", 1, true) then return "Windows" end
    if ua:find("cros", 1, true) then return "Chrome OS" end
    if ua:find("iphone", 1, true) or ua:find("ipad", 1, true) then return "iOS" end
    if ua:find("mac os x", 1, true) then return "macOS" end
    if ua:find("linux", 1, true) then return "Linux" end
    return nil
end

---------------------------------------------------------------------------
-- 伺服器端初評(只看 HTTP 請求本身,不需要 JS)
---------------------------------------------------------------------------
function _M.server_score()
    local h  = ngx.req.get_headers(64)
    local ua = (hv(h, "user-agent") or ""):lower()
    local s, why = 0, {}
    local function add(n, r) s = s + n; why[#why + 1] = r end

    if ua == "" then add(100, "no_ua") end

    for _, p in ipairs(AI_UA) do
        if ua:find(p) then add(100, "ai_ua:" .. p:gsub("%%", "")); break end
    end
    for _, p in ipairs(BOT_UA) do
        if ua:find(p) then add(80, "bot_ua:" .. p:gsub("%%", "")); break end
    end

    if ua ~= "" and not ua:find("mozilla/5.0", 1, true) then add(40, "non_browser_ua") end

    -- 真瀏覽器導覽請求一定會帶的標頭
    if not hv(h, "accept-language") then add(30, "no_accept_language") end
    local accept = hv(h, "accept") or ""
    if not accept:find("text/html", 1, true) then add(20, "accept_without_html") end
    if not hv(h, "accept-encoding") then add(15, "no_accept_encoding") end

    -- Chromium 系:Sec-Fetch-* 與 Client Hints 只在安全來源(HTTPS 或 localhost)才會送,
    -- 一般 HTTP 網站的真 Chrome 也不會帶,所以只在 HTTPS 下檢查,否則每個 Chrome 使用者都被加分
    local is_chromium = ua:find("chrome/", 1, true) and not ua:find("firefox", 1, true)
    local ch_ua = (hv(h, "sec-ch-ua") or ""):lower()
    if ch_ua:find("headless", 1, true) then add(80, "headless_client_hint") end
    if is_chromium then
        if util.is_https() then
            if not hv(h, "sec-fetch-mode") then add(25, "chromium_without_sec_fetch") end
            if ch_ua == "" then add(15, "chromium_without_client_hints") end
        end
        -- UA 說 Windows,Client Hint 平台卻是 Linux(常見於雲端 headless 改 UA)
        local chp = (hv(h, "sec-ch-ua-platform") or ""):gsub('"', "")
        local up  = ua_platform(ua)
        if chp ~= "" and up and chp ~= up then add(40, "platform_hint_mismatch") end
    end

    -- 經過代理的痕跡(若你自己的架構前面有 CDN,用 realip 後這些標頭仍可能存在,自行斟酌)
    if hv(h, "via") or hv(h, "x-proxy-id") or hv(h, "proxy-connection") then
        add(15, "proxy_headers")
    end

    -- IP 信譽
    local ip = ngx.var.remote_addr
    if util.cidr_match(DC_LIST, ip) then add(40, "datacenter_ip") end
    if util.cidr_match(RESI_LIST, ip) then add(60, "residential_proxy_ip") end

    -- 頻率
    -- 第三個回傳值 rate_limited:呼叫端只在頻率超限時回 429,其他封鎖一律 403。
    -- 不能用總分判斷,AI UA + bot UA 再缺幾個標頭就會超過 200
    local rate_limited = false
    local hits = util.incr("bg_rate", "g:" .. util.ip_bucket(), cfg.rate_window)
    if hits > cfg.rate_gate_hard then add(200, "rate_hard"); rate_limited = true
    elseif hits > cfg.rate_gate_soft then add(30, "rate_soft") end

    return s, why, rate_limited
end

---------------------------------------------------------------------------
-- 前端回報的瀏覽器環境 + 行為
---------------------------------------------------------------------------
local TZ_BY_COUNTRY = {
    TW = { "Asia/Taipei" }, HK = { "Asia/Hong_Kong" }, MO = { "Asia/Macau" },
    JP = { "Asia/Tokyo" }, KR = { "Asia/Seoul" }, SG = { "Asia/Singapore" },
    CN = { "Asia/Shanghai", "Asia/Urumqi", "Asia/Chongqing", "Asia/Harbin" },
    MY = { "Asia/Kuala_Lumpur", "Asia/Kuching" }, TH = { "Asia/Bangkok" },
    VN = { "Asia/Ho_Chi_Minh", "Asia/Saigon", "Asia/Bangkok" }, PH = { "Asia/Manila" },
    US = { "America/", "Pacific/Honolulu" }, CA = { "America/" },
    GB = { "Europe/London" }, DE = { "Europe/Berlin" }, FR = { "Europe/Paris" },
    NL = { "Europe/Amsterdam" }, AU = { "Australia/" },
}

local function str(v, max)
    if type(v) ~= "string" then return "" end
    return v:sub(1, max or 400)
end

local function tz_matches(cc, tz)
    local list = TZ_BY_COUNTRY[cc]
    if not list or tz == "" then return true end   -- 不在表內就不判斷
    for _, p in ipairs(list) do
        if tz:sub(1, #p) == p then return true end
    end
    return false
end

function _M.client_score(s, age)
    local sc, why = 0, {}
    local function add(n, r) sc = sc + n; why[#why + 1] = r end
    if type(s) ~= "table" then return 100, { "no_signals" } end

    local hua  = ngx.var.http_user_agent or ""
    local lua_ = hua:lower()
    local is_mobile = lua_:find("mobile", 1, true) or lua_:find("android", 1, true)
                      or lua_:find("iphone", 1, true)
    local is_chrome_desktop = lua_:find("chrome/", 1, true) and not is_mobile

    -- 自動化框架痕跡
    if s.wd == true then add(80, "navigator_webdriver") end
    if type(s.auto) == "table" and #s.auto > 0 then add(100, "automation_globals") end
    if s.wdTamper == true then add(50, "webdriver_getter_tampered") end
    if s.cdp == true then add(25, "cdp_runtime_enabled") end      -- DevTools 開著也會觸發,權重低
    if lua_:find("headless", 1, true) or str(s.ua):lower():find("headless", 1, true) then
        add(80, "headless_ua")
    end

    -- 前後端 UA 不一致(只改 HTTP 標頭的爬蟲)
    if str(s.ua) ~= hua:sub(1, 400) then add(50, "ua_mismatch") end

    -- 渲染環境
    local gl = str(s.gl):lower()
    if gl:find("swiftshader", 1, true) or gl:find("llvmpipe", 1, true)
       or gl:find("mesa offscreen", 1, true) then
        add(40, "software_webgl")
    elseif gl == "none" then
        add(15, "no_webgl")
    end

    local win = type(s.win) == "table" and s.win or {}
    if win[1] == 0 and win[2] == 0 then add(40, "zero_outer_window") end
    local scr = type(s.scr) == "table" and s.scr or {}
    if scr[1] == 0 or scr[2] == 0 then add(40, "zero_screen") end

    if type(s.langs) ~= "table" or #s.langs == 0 then add(30, "no_navigator_languages") end
    if is_chrome_desktop and s.plugins == 0 then add(20, "no_plugins") end
    if lua_:find("chrome/", 1, true) and s.chrome == false then add(30, "missing_window_chrome") end
    if s.permq == true then add(30, "permission_inconsistent") end
    if is_mobile and s.touch == 0 then add(25, "mobile_ua_without_touch") end

    -- UA-CH 平台 vs UA 字串
    if type(s.uad) == "table" then
        local p  = str(s.uad.p, 40)
        local up = ua_platform(lua_)
        if p ~= "" and up and p ~= up and not (up == "iOS") then add(40, "uadata_platform_mismatch") end
    end

    -- 語系:Accept-Language 第一順位 vs navigator.language
    local al = (ngx.var.http_accept_language or ""):match("^%s*([%a]+)")
    local nl = str(s.lang, 20):match("^([%a]+)")
    if al and nl and al:lower() ~= nl:lower() then add(15, "language_mismatch") end

    -- 住宅代理常見特徵:出口 IP 的國家 vs 瀏覽器時區不同
    local cc = cfg.country_var and ngx.var[cfg.country_var]
    if cc and cc ~= "" and not tz_matches(cc:upper(), str(s.tz, 64)) then
        add(25, "timezone_geo_mismatch:" .. cc)
    end

    -- 行為
    local ev = type(s.ev) == "table" and s.ev or {}
    if type(ev.ut) == "number" and ev.ut > 0 then add(60, "untrusted_events") end

    if age < cfg.min_solve_seconds then add(40, "solved_too_fast") end

    return sc, why
end

---------------------------------------------------------------------------
-- 滑動軌跡分析
---------------------------------------------------------------------------
local function mean_std(a)
    local n = #a
    if n == 0 then return 0, 0 end
    local m = 0
    for i = 1, n do m = m + a[i] end
    m = m / n
    local v = 0
    for i = 1, n do v = v + (a[i] - m) ^ 2 end
    return m, math.sqrt(v / n)
end

function _M.check_slide(j, target)
    local x, w, tr = tonumber(j.x), tonumber(j.w), j.track
    if not x or not w or w < 80 or w > 3000 or type(tr) ~= "table" then return false, "bad_input" end
    if math.abs(x - target) > cfg.slider_tolerance then return false, "miss" end

    local n = #tr
    if n < 8 or n > 1000 then return false, "point_count" end
    for i = 1, n do
        local p = tr[i]
        if type(p) ~= "table" or type(p[1]) ~= "number"
           or type(p[2]) ~= "number" or type(p[3]) ~= "number" then
            return false, "bad_point"
        end
    end

    -- 回報的終點必須和軌跡一致
    local moved = (tr[n][2] - tr[1][2]) / w
    if math.abs(moved - x) > 0.06 then return false, "inconsistent" end

    local dur = tr[n][1] - tr[1][1]
    if dur < 250 or dur > 30000 then return false, "duration" end

    local vs, dts = {}, {}
    local ymin, ymax = math.huge, -math.huge
    for i = 1, n do
        local y = tr[i][3]
        if y < ymin then ymin = y end
        if y > ymax then ymax = y end
    end
    for i = 2, n do
        local dt = tr[i][1] - tr[i - 1][1]
        if dt < 0 then return false, "time_order" end
        if dt > 0 then
            vs[#vs + 1]  = (tr[i][2] - tr[i - 1][2]) / dt
            dts[#dts + 1] = dt
        end
    end
    if #vs < 5 then return false, "too_few_samples" end

    local human = 0
    -- 1. 手不可能完全水平:y 軸有抖動
    if ymax - ymin >= 1 then human = human + 1 end
    -- 2. 速度不是等速
    local vm, vsd = mean_std(vs)
    if vm ~= 0 and math.abs(vsd / vm) > 0.35 then human = human + 1 end
    -- 3. 取樣間隔不規律
    local _, dsd = mean_std(dts)
    if dsd > 1.0 then human = human + 1 end
    -- 4. 先加速後減速:最高速不在頭尾
    local peak_i, peak_v = 1, -1
    for i = 1, #vs do
        local a = math.abs(vs[i])
        if a > peak_v then peak_v, peak_i = a, i end
    end
    local rel = peak_i / #vs
    if rel > 0.1 and rel < 0.9 then human = human + 1 end

    return human >= 3, "human=" .. human
end

return _M
