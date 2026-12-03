# OpenResty 轉頁過濾範例

首頁前面放一個「轉頁」:正常瀏覽器約 1 秒後自動進首頁;Playwright / headless、AI 爬蟲、住宅代理等可疑流量則**不自動轉頁、不顯示「立即前往」**,只給滑動驗證。

## 流程

```
使用者 → /  ──(沒有通行 cookie)──302──► /go 轉頁
                                          │ ① Lua 伺服器端初評(UA、標頭、IP 清單、頻率)
                                          │    自報 AI/爬蟲 → 直接 403
                                          ▼
                                   瀏覽器 JS:環境偵測 + 工作量證明(PoW)
                                          │ ② POST /bg/verify
                         ┌────────────────┼──────────────────┐
                     分數 < 40         分數 >= 40        3 秒內沒判定完
                         │                │                  │
          設通行 cookie,進度條 1.2 秒    滑動驗證           帶 ?bg_t=暫行憑證 轉去首頁
          + 「立即前往首頁」按鈕          POST /bg/slider    Lua 標記 bg_flag=unverified
                         │                │ 軌跡分析通過      首頁 home-guard.js 偵測到
                         ▼                ▼                  → 隱藏、關閉頁面
                        首頁             首頁
```

## 檔案

| 路徑 | 用途 |
|---|---|
| `conf/nginx.conf` | 路由:`/` 受保護、`/go` 轉頁、`/bg/verify`、`/bg/slider`、內部 `/_unverified.html` |
| `lua/bot_guard/config.lua` | 所有門檻、秒數、清單路徑 |
| `lua/bot_guard/score.lua` | 伺服器端評分、前端訊號評分、滑動軌跡分析 |
| `lua/bot_guard/handlers.lua` | 各 location 的處理邏輯、簽章 token、cookie |
| `lua/bot_guard/util.lua` | HMAC 簽章、IP 區段、CIDR 比對 |
| `html/gate.html` + `gate-assets/gate.js/.css` | 轉頁畫面、偵測、PoW、滑塊 |
| `html/gate-assets/home-guard.js` | 首頁守門:看到未驗證標記就關閉頁面 |
| `html/_unverified.html` | 保底轉頁時給的空殼首頁(真內容不外流) |
| `data/*.txt` | 資料中心 / 住宅代理 IPv4 網段 |
| `tests/test_playwright.py` | 用 Playwright 自測 |

## 啟動

```bash
export BOTGUARD_SECRET=$(openssl rand -hex 32)
mkdir -p logs
openresty -p "$PWD" -c conf/nginx.conf
# 改設定後:openresty -p "$PWD" -c conf/nginx.conf -s reload
```

開 `http://localhost:8080/`。判定原因會記在 `logs/error.log`(`bot_guard gate/verify/slider/provisional ...`),調門檻時看這個。

快速自測:
```bash
curl -i localhost:8080/                       # 302 → /go
curl -i -A "GPTBot/1.2" localhost:8080/go     # 403
python tests/test_playwright.py               # 預期 state=challenge 或 about:blank
```

## 判斷依據

**伺服器端(不需 JS)**:自報 AI 爬蟲 UA(GPTBot、ClaudeBot、PerplexityBot、CCBot、Bytespider…)、HTTP 函式庫 UA、缺 `Accept-Language` / `Sec-Fetch-*`、Client Hints 帶 Headless 或平台與 UA 矛盾、資料中心/住宅代理網段、同一 IP 區段頻率。

**瀏覽器端**:`navigator.webdriver`、Playwright/Puppeteer/Selenium 全域變數、被改寫的 webdriver getter(stealth 外掛)、CDP `Runtime.enable` 痕跡、SwiftShader/llvmpipe 軟體渲染、外框 0×0、無語系、無 plugins、手機 UA 卻無觸控、前後端 UA 不一致、UA-CH 平台矛盾、**出口 IP 國家 vs 瀏覽器時區不符(住宅代理最常見的破綻)**、腳本合成事件(`isTrusted=false`)、解題過快。

**滑動驗證**:對位誤差、終點與軌跡一致、y 軸抖動、非等速、取樣間隔不規律、先加速後減速(4 項需符合 3 項),一次性目標、失敗次數上限。

所有 token(challenge、滑塊、暫行憑證、通行 cookie)都是 HMAC 簽章並綁定 IP 區段 + UA,challenge 與暫行憑證只能用一次。

## 三秒保底轉頁

`fallback_seconds = 3`:轉頁 3 秒後仍未拿到判定,JS 帶 `bg_t`(伺服器簽的一次性暫行憑證,20 秒有效)進首頁。Lua 驗證憑證後放行但寫入 `bg_flag=unverified`,首頁的 `home-guard.js` 讀到就隱藏並關閉頁面(瀏覽器不允許關閉時改導 `about:blank`)。

- 預設 `provisional_serve_real = false`:暫行憑證拿到的是同網址的空殼頁,因為憑證寫在轉頁 HTML 裡,不跑 JS 的爬蟲也能把它取出來直接打首頁;用空殼頁才不會把真內容送出去。設成 `true` 才是「給真首頁、只靠前端自己關」。
- `home-guard.js` 必須是首頁 `<head>` 中第一個、同步載入的 script,其他頁面也要加。
- 通過驗證後伺服器會清掉 `bg_flag`,不會誤關。
- 設 `fallback_seconds = 0` 可停用。

**注意**:網路很慢的真實使用者(例如訊號差的手機)也可能 3 秒內等不到 `/bg/verify` 回應而被關掉。上線初期看 log 裡 `provisional` 的比例,必要時把秒數拉長到 5–6 秒。

## 限制與建議

- 前端訊號都由瀏覽器回報,高手可以偽造;真正的防線是「多項訊號 + PoW 成本 + 滑塊軌跡 + 頻率」疊加,不是單一項目。
- 住宅代理用的是真實家用 IP,公開清單抓不到,需要商業 IP 情資餵進 `residential_proxy_cidrs.txt`;時區/語系不符是沒有情資時最有效的補強。國家碼預設讀 Cloudflare 的 `CF-IPCountry`,沒用 CDN 可改接 GeoIP2 模組變數(`config.country_var`)。
- TLS 指紋(JA3/JA4)對抓 Playwright 很有效,但 nginx 原生拿不到,可在前面加 Cloudflare / HAProxy 等能提供 JA4 的層,把結果放進標頭給 Lua 評分。
- 這會擋掉 Googlebot 等搜尋引擎(`/robots.txt` 也預設 Disallow)。要做 SEO 的話,需要用反查 DNS 驗證後放行搜尋引擎。
- 滑塊無法用鍵盤完成,有無障礙需求時要提供替代驗證(例如 email 連結)。
- 前面有 CDN/LB 時一定要設 `real_ip_header`,否則所有人都是同一個 IP。
- 前面有 TLS 終結的 CDN/LB 時,在 `config.lua` 設 `trust_forwarded_proto = true`(改讀 `X-Forwarded-Proto`),cookie 才會加 `Secure`,也才會檢查 `Sec-Fetch-*` / Client Hints。只有 LB 一定會覆寫這個標頭時才能開。
- `Sec-Fetch-*` 與 Client Hints 只有 HTTPS 才會檢查(Chrome 在一般 HTTP 網站本來就不送),所以用 HTTP 部署時少了這兩項訊號。
- 封鎖時只有頻率超限回 429(帶 `Retry-After`),自報爬蟲等其他情況一律回 403。
- 這份範例在沒有 OpenResty 的環境撰寫,前端 SHA-256 已對照標準實作驗證;Lua 部分上線前請先在測試機跑過一輪。
