-- 所有可調整參數集中在這裡
local _M = {
    -- 金鑰:替轉頁頁面發出的一次性驗證碼(challenge、滑塊)蓋章(HMAC),收回來時檢查,
    -- 讓機器程式沒辦法自己做驗證碼。跟 HTTPS 憑證無關。
    -- 要定期換(建議每 3 個月,或程式碼外流、人員交接時):換成 16 個字以上的隨機文字
    -- (例如 openssl rand -hex 32 的結果)→ systemctl reload bot-gate。換的那一刻正在轉頁的人要重新整理一次。
    -- 拿得到這份程式碼的人就知道金鑰,所以程式碼不要公開。
    secret              = "1110d5758add45764f4bc724e9eb4b2391144e03920ac449e97ef85ff804e4fc",

    -- 首頁網址不在這裡:設在既有 nginx 每個轉導頁 server 的 $bg_target_url

    challenge_ttl       = 120,        -- 轉頁 challenge 有效秒數
    min_solve_seconds   = 0.8,        -- 從拿到轉頁到回報,最少要經過的秒數(太快=腳本)

    pow_bits            = 15,         -- 工作量證明難度(前導 0 位元數),一般流量
    pow_bits_suspicious = 17,         -- 伺服器初評可疑時加難度

    -- 保底轉頁:轉頁幾秒後仍未判定完成,JS 直接轉到首頁並加 judge=f(標記為假量)。設 0 可停用。
    fallback_seconds    = 3,

    -- 假量 cookie:被標 judge=f 時轉導頁寫入,有效期間再來轉導頁就直接給滑塊,滑過就清掉
    fake_cookie         = "bg_fake",
    fake_ttl            = 24 * 3600,

    -- 滑塊通過 cookie:同一段 IP 打太多次(超過 rate_gate_hard)時,一打開就是滑塊;
    -- 滑過的瀏覽器發這張 cookie,有效期間內不再被強制滑塊(還是會跑一般的自動判斷)
    pass_cookie         = "bg_pass",
    pass_ttl            = 30 * 60,

    -- 連結預覽:連結貼在 LINE、FB、Telegram 等地方時,平台的預覽機器人會來抓標題和圖片。
    -- 它們不會跑 JavaScript、過不了轉頁,所以給一個只有預覽資訊的小頁面(不轉頁、不含首頁網址)。
    -- UA 含下面任一字串就當成預覽機器人(小寫比對);上線後 log 裡看到新的預覽機器人再補
    preview_bots        = {
        "facebookexternalhit", "facebookcatalog", "twitterbot", "telegrambot",
        "slackbot-linkexpanding", "slack-imgproxy", "discordbot", "whatsapp",
        "linkedinbot", "skypeuripreview", "line-poker", "pinterestbot", "redditbot",
    },
    -- 預覽卡片的預設內容;每個轉導頁可以在 nginx 用 $bg_preview_title / _desc / _image 各自設定
    preview_title       = "點這裡前往網站",
    preview_description = "",
    preview_image       = "",          -- 圖片要完整網址(https://…),空的就不放圖

    -- 轉到首頁時加的參數名稱:link=訪客點的轉導頁連結、judge=f(假量)
    link_param          = "link",
    judge_param         = "judge",

    -- 分數門檻
    slider_score        = 40,         -- 總分 >= 此值:不自動轉頁,改顯示滑動驗證
    hard_block_score    = 100,        -- 伺服器端初評 >= 此值:直接 403(自報身分的爬蟲/AI)

    -- 滑塊
    slider_tolerance    = 0.035,      -- 對位容許誤差(佔軌道長度比例)
    slider_ttl          = 180,
    slider_max_fail     = 5,          -- 同一 IP 區段 + 同一個瀏覽器,視窗內失敗到這個次數就改帶 judge=f 轉走
    slider_fail_window  = 600,        -- 失敗計數視窗(秒)

    -- 頻率:每個 IP 區段(IPv4 前三碼)每分鐘打轉導頁的次數
    rate_window         = 60,
    rate_gate_soft      = 20,         -- 超過加分
    rate_gate_hard      = 60,         -- 超過就不自動轉頁,頁面一打開直接給滑塊

    -- 是否用 X-Forwarded-Proto 判斷 HTTPS(影響 link 網址的開頭、要不要檢查 Sec-Fetch / Client Hints)。
    -- 不用改這裡:sidecar/conf/nginx.conf 的 init_by_lua 會設成 true(只聽本機,標頭一定由既有 nginx 覆寫)
    trust_forwarded_proto = false,

    -- 國家碼標頭:CDN 查 IP 所在國家後帶的兩碼國碼,預設是 Cloudflare 的 CF-IPCountry。沒有這個標頭時「IP 國家 vs 時區」這項自動跳過
    -- 寫成 ngx.var 的變數名稱:http_ + 小寫 + 底線,例如 CloudFront 的 CloudFront-Viewer-Country 寫成 http_cloudfront_viewer_country
    -- (各家 CDN 見 deploy.md 步驟 3.5 第 4 點 c)
    country_var         = "http_cf_ipcountry",

    -- 是否在 error.log 記錄每次判定原因(調參時很有用)
    log_decisions       = true,
}

return _M
