-- 所有可調整參數集中在這裡
local _M = {
    -- HMAC 金鑰(簽 challenge、滑塊 token):從環境變數讀取;沒設定時 handlers.init 會在啟動時產生隨機值
    secret              = os.getenv("BOTGUARD_SECRET"),

    -- 首頁網址不在這裡:寫在 html/gate.html 的 <meta name="bg-target">,啟動時由 handlers.init 讀進 target_url

    challenge_ttl       = 120,        -- 轉頁 challenge 有效秒數
    min_solve_seconds   = 0.8,        -- 從拿到轉頁到回報,最少要經過的秒數(太快=腳本)

    pow_bits            = 15,         -- 工作量證明難度(前導 0 位元數),一般流量
    pow_bits_suspicious = 17,         -- 伺服器初評可疑時加難度

    -- 保底轉頁:轉頁幾秒後仍未判定完成,JS 直接轉到首頁並加 judge=f(標記為假量)。設 0 可停用。
    fallback_seconds    = 3,

    -- 假量 cookie:被標 judge=f 時轉導頁寫入,有效期間再來轉導頁就直接給滑塊,滑過就清掉
    fake_cookie         = "bg_fake",
    fake_ttl            = 24 * 3600,

    -- 轉到首頁時加的參數名稱:link=訪客點的轉導頁連結、judge=f(假量)
    link_param          = "link",
    judge_param         = "judge",

    -- 分數門檻
    slider_score        = 40,         -- 總分 >= 此值:不自動轉頁,改顯示滑動驗證
    hard_block_score    = 100,        -- 伺服器端初評 >= 此值:直接 403(自報身分的爬蟲/AI)

    -- 滑塊
    slider_tolerance    = 0.035,      -- 對位容許誤差(佔軌道長度比例)
    slider_ttl          = 180,
    slider_max_fail     = 5,          -- 視窗內失敗到這個次數就改帶 judge=f 轉走
    slider_fail_window  = 600,        -- 失敗計數視窗(秒)

    -- 頻率:每個 IP 區段每分鐘打 /go 的次數
    rate_window         = 60,
    rate_gate_soft      = 20,         -- 超過加分
    rate_gate_hard      = 60,         -- 超過直接 429

    -- 是否用 X-Forwarded-Proto 判斷 HTTPS(影響 link 網址的開頭、要不要檢查 Sec-Fetch / Client Hints)。
    -- 不用改這裡:sidecar/conf/nginx.conf 的 init_by_lua 會設成 true(只聽本機,標頭一定由既有 nginx 覆寫)
    trust_forwarded_proto = false,

    -- 國家碼標頭(Cloudflare 為 CF-IPCountry;沒有 CDN 可設 nil 或改用 GeoIP 模組變數)
    -- 寫成 ngx.var 的變數名稱:http_ + 小寫 + 底線
    country_var         = "http_cf_ipcountry",

    -- 是否在 error.log 記錄每次判定原因(調參時很有用)
    log_decisions       = true,
}

return _M
