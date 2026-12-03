-- 所有可調整參數集中在這裡
local _M = {
    -- HMAC 金鑰:從環境變數讀取;沒設定時 handlers.init 會在啟動時產生隨機值
    secret              = os.getenv("BOTGUARD_SECRET"),

    cookie_name         = "bg_pass",
    pass_ttl            = 6 * 3600,   -- 通行 cookie 有效秒數

    challenge_ttl       = 120,        -- 轉頁 challenge 有效秒數
    min_solve_seconds   = 0.8,        -- 從拿到轉頁到回報,最少要經過的秒數(太快=腳本)

    pow_bits            = 15,         -- 工作量證明難度(前導 0 位元數),一般流量
    pow_bits_suspicious = 17,         -- 伺服器初評可疑時加難度

    -- 保底轉頁:轉頁幾秒後仍未判定完成,就帶一次性「暫行憑證」進首頁,
    -- 首頁會被標記為未驗證(假流量)並自動關閉。設 0 可停用。
    fallback_seconds    = 3,
    provisional_ttl     = 20,         -- 暫行憑證有效秒數(只能用一次)
    flag_cookie         = "bg_flag",  -- 給首頁 JS 讀的標記 cookie(非 HttpOnly)
    -- false(建議):暫行憑證只拿得到一個「空殼首頁」(同網址,只有關閉腳本),真正內容不外流
    -- true:照常給真首頁,只靠首頁 JS 自行關閉(不跑 JS 的爬蟲仍能讀到內容)
    provisional_serve_real = false,

    -- 分數門檻
    slider_score        = 40,         -- 總分 >= 此值:不自動轉頁,改顯示滑動驗證
    hard_block_score    = 100,        -- 伺服器端初評 >= 此值:直接 403(自報身分的爬蟲/AI)

    -- 滑塊
    slider_tolerance    = 0.035,      -- 對位容許誤差(佔軌道長度比例)
    slider_ttl          = 180,
    slider_max_fail     = 5,          -- 視窗內最多失敗次數
    slider_fail_window  = 600,        -- 失敗計數視窗(秒)

    -- 頻率:每個 IP 區段每分鐘打 /go 的次數
    rate_window         = 60,
    rate_gate_soft      = 20,         -- 超過加分
    rate_gate_hard      = 60,         -- 超過直接 429

    -- 前面有 TLS 終結的 LB / CDN 時設 true:改用 X-Forwarded-Proto 判斷 HTTPS
    -- (影響 cookie 的 Secure 與 Sec-Fetch / Client Hints 評分)。
    -- 只有在 LB 一定會覆寫此標頭時才能開,否則用戶端可以自己偽造
    trust_forwarded_proto = false,

    -- 國家碼標頭(Cloudflare 為 CF-IPCountry;沒有 CDN 可設 nil 或改用 GeoIP 模組變數)
    -- 寫成 ngx.var 的變數名稱:http_ + 小寫 + 底線
    country_var         = "http_cf_ipcountry",

    -- 網段清單(相對 prefix)
    datacenter_list     = "data/datacenter_cidrs.txt",
    resi_proxy_list     = "data/residential_proxy_cidrs.txt",

    -- 是否在 error.log 記錄每次判定原因(調參時很有用)
    log_decisions       = true,
}

return _M
