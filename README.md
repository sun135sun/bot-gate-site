# 轉導頁(bot-gate)說明

發給對方的連結先到「轉導頁」,轉導頁在 1 秒左右判斷訪客是真人還是機器程式,再把人轉到首頁,並在網址上加參數讓首頁做流量統計。

這份文件給維運(MIS)看:怎麼運作、首頁網址在哪裡改、有哪些功能和介面、怎麼測試。線上安裝步驟另見 [`deploy.md`](deploy.md)。

> 流程圖用文字畫在程式碼區塊裡,任何 Markdown 檢視器都看得到;要用等寬字型看(中文字佔兩格),線條才會對齊。

## 目錄

1. [流程](#1-流程)
2. [設定首頁](#2-設定首頁)
3. [功能說明](#3-功能說明)
4. [API 說明](#4-api-說明)
5. [測試說明](#5-測試說明)
6. [部署說明](#6-部署說明)
7. [其他說明](#7-其他說明)

### 名詞

| 名詞           | 意思                                                                                     |
| -------------- | ---------------------------------------------------------------------------------------- |
| 轉導頁         | 發給對方的連結,例如 `https://go.example.com/index.html?from=Qaws1`。負責判斷、再轉到首頁 |
| 首頁           | 判斷完要轉過去的網站,例如 `https://www.example.com/`(跟轉導頁不同網域)                   |
| 假量           | 判斷為「有問題的流量」(多半是機器程式)。仍會轉到首頁,但網址加 `judge=f` 標記             |
| 滑動驗證(滑塊) | 判斷不確定時,請訪客把滑塊拖到指定位置,用拖曳軌跡判斷是不是真人                           |
| nginx          | 主機上原本就在跑的網頁伺服器,負責 HTTPS 憑證,把轉導頁的請求轉給 OpenResty                |
| OpenResty      | 跑判斷程式的伺服器(nginx 加上 Lua 程式),只給本機的 nginx 連                              |
| log            | 判斷紀錄,每次判斷的分數和原因都會寫在 OpenResty 的 error log                             |

---

## 1. 流程

### 1.1 架構

```
訪客的瀏覽器
   │ 1. 點連結 https://go.example.com/index.html?from=Qaws1
   │
   ▼
┌─────────────────────── 主機 ────────────────────────┐
│ 既有 nginx(轉導頁網域 go.example.com,HTTPS 照舊)    │
│    │ 2. 整個轉給判斷程式                            │
│    │                                                │
│    ▼                                                │
│ OpenResty 判斷程式(127.0.0.1:5088,只給本機連)       │
│                                                     │
└─────────────────────────────────────────────────────┘
   │ 3. 回轉頁頁面;判斷完由瀏覽器自己轉過去
   │
   ▼
首頁 https://www.example.com/?link=…&from=Qaws1(首頁不用改)

※ 判斷程式掛掉時:nginx 回一個小頁面,直接帶人到首頁(帶原參數和 link,不會有 judge)
```

- 首頁完全不用改,也不做任何檢查;首頁只會收到網址參數。
- 每次點連結都一定會經過轉導頁(沒有「這次免檢查」的機制)。
- 判斷程式(OpenResty)掛掉時,nginx 直接把人轉到首頁,連結不會整個打不開。

### 1.2 判斷流程

```
訪客點連結 https://go.example.com/index.html?from=Qaws1
                              │
                              │ ① 伺服器先看請求本身(User-Agent、標頭、頻率)
                              │    AI 爬蟲、curl 等程式 → 直接 403(看起來是瀏覽器的改給滑塊)
                              │    連結預覽機器人 → 只有標題圖片的預覽小頁面
                              │    有假量 cookie、或太頻繁 → 跳過②,直接滑動驗證
                              │
                              ▼
      瀏覽器:環境檢查 + 運算(頁面顯示後才開始,約 1 秒)
                              │ ② POST /bg/verify
                              │
        ┌─────────────────────┼─────────────────────────┐
    總分 < 40            總分 >= 40              3 秒內沒判定完
        │                     │                         │
  進度條 1.2 秒           滑動驗證                寫假量 cookie
  +「立即前往」        POST /bg/slider                  │
        │             ┌───────┴───────┐                 │
        │           通過          失敗 5 次             │
        │             │               └────────────────►┤
        ▼             ▼                                 ▼
   首頁 + link   首頁 + link                  首頁 + link + judge=f
              (清掉假量 cookie)
```

訪客最後只會遇到下面四種結果:

| 結果     | 什麼時候                               | 訪客看到                                                 | 轉到的網址                         |
| -------- | -------------------------------------- | -------------------------------------------------------- | ---------------------------------- |
| 自動轉頁 | 判斷是真人(總分 < 40)                  | 轉頁畫面 + 進度條,約 1 秒後自動進首頁                    | 首頁 + 原參數 + `link`             |
| 滑動驗證 | 判斷不確定(總分 ≥ 40)、之前被判過假量、同一段 IP 打太多次,或分數很高但看起來是瀏覽器 | 「請完成驗證」滑塊,滑對了才進首頁 | 通過:同上 |
| 假量     | 3 秒內判斷不完,或滑塊失敗到上限        | 直接被轉到首頁                                           | 首頁 + 原參數 + `link` + `judge=f` |
| 拒絕 | AI 爬蟲、curl / Python 等程式(不是瀏覽器) | 一行文字 `Access denied`(403) | 不轉 |
| 連結預覽 | LINE、FB、Telegram 等貼連結時來抓預覽的機器人(不是人) | 預覽卡片顯示標題、說明、圖片 | 不轉 |

### 1.3 一次正常訪問的過程

```
 瀏覽器         nginx       OpenResty     首頁
    │             │             │           │
    │────────────►│             │           │    ① 打開轉導頁連結 /index.html?from=Qaws1
    │             │────────────►│           │    ② nginx 整個轉給判斷程式
    │◄────────────┼─────────────│           │    ③ 回轉頁頁面(含一次性驗證碼)
    │             │             │           │    ④ 頁面顯示後,瀏覽器做運算 + 環境檢查(約 1 秒)
    │─────────────┼────────────►│           │    ⑤ POST /bg/verify 送出結果(經過 nginx)
    │◄────────────┼─────────────│           │    ⑥ 通過,回傳首頁網址
    │             │             │           │    ⑦ 進度條 1.2 秒
    │─────────────┼─────────────┼──────────►│    ⑧ 打開首頁 /?link=…&from=Qaws1(來源 = 轉導頁連結)
    │             │             │           │
```

---

## 2. 設定首頁

每個轉導頁網域判斷完要轉去哪個首頁,設在 **nginx 轉導頁網域的 server 區塊**(主要設定):

```nginx
server {
    server_name go.example.com;                        # 轉導頁網域
    set $bg_target_url https://www.example.com/;       # ← 這個轉導頁的首頁
    include /etc/nginx/snippets/bot-gate.conf;
}
```

- 一個 nginx 可以有好幾個轉導頁網域,各自設不同的首頁(例如 `go-a` 轉 a 站、`go-b` 轉 b 站),共用同一個判斷程式。
- 這行**一定要設**:判斷程式掛掉時,nginx 也是用它直接把人轉到首頁。
- 本機測試在 `demo/nginx-site.conf`:轉導頁 8080 → 首頁 8090、轉導頁 8082 → 首頁 8091。

首頁**只設在 nginx 這一個地方**,判斷程式不用改。

| 規則 | 說明 |
|---|---|
| 格式 | 要 `http://` 或 `https://` 開頭,可以有路徑(例如 `https://www.example.com/landing`),**不能有 `?` 或 `#`** |
| 隨機子網域(可選) | 網域最前面寫 `*.`(例如 `https://*.example.com/`):每次轉走時,訪客的瀏覽器把 `*` 換成 6 碼隨機小寫英數(`https://k3x9qa.example.com/?link=…`),見下方「首頁用隨機子網域」 |
| 本機測試的值 | 專案裡現在是 `http://localhost:…`,**上線前一定要改** |
| 沒設或格式不對 | 那個轉導頁會顯示「此轉導頁還沒有設定首頁網址,請聯絡網站管理員」(HTTP 421),log 有一行 `首頁網址沒有設定或格式不對`;不會轉到錯的地方 |
| 改完怎麼生效 | `sudo nginx -t && sudo systemctl reload nginx`;本機 `docker compose restart web` |

確認有沒有改到:用瀏覽器開轉導頁,看最後轉到哪裡;或看判斷紀錄,每次打開轉導頁的那一行(`bot_guard gate`)最後會記 `target=這次要轉去的首頁`。

### 首頁用隨機子網域(可選)

首頁前面有 CDN、改了首頁訪客卻還看到舊的:首頁網址的網域最前面寫 `*.`,每次轉過去都是沒用過的網域,CDN 和瀏覽器都沒有它的快取,訪客一定拿到最新的首頁。

```nginx
set $bg_target_url https://*.example.com/;      # 轉走時變成 https://k3x9qa.example.com/?link=…
```

| 項目 | 說明 |
|---|---|
| 誰換 `*` | 訪客的瀏覽器(`gate.js`,判斷程式掛掉時是 nginx 的保底小頁面),每次轉走換一次。判斷程式、log 的 `target=`、頁面資料裡都還是 `*`;`link`、`judge` 等參數不受影響 |
| 寫法限制 | `*` 只能在網域最前面、後面至少兩層網域(`*.com` 不行);寫在其他地方(`www.*.com`、路徑裡)當成格式不對(421) |
| 首頁那邊要先準備 | DNS 萬用紀錄 `*.example.com`、CDN 接受 `*.example.com`、憑證涵蓋 `*.example.com`(萬用憑證只涵蓋一層,`a.b.example.com` 不行,所以 `*` 後面直接接首頁網域)、首頁 nginx 的 `server_name` 有 `*.example.com` |
| 代價 | 每個訪客的網域都不一樣:首頁和它用到的圖片、JS(相對路徑)在 CDN 都快取不到,全部回源;首頁的 cookie、localStorage 也不會跨次保留,除非首頁把 cookie 設在 `.example.com` |
| `deploy.sh` | `'TARGET_URL=https://*.example.com/'`(指令裡要加單引號) |

### 連結預覽卡片(可選)

連結貼在 LINE 群組、FB、Telegram 等地方時,平台的預覽機器人會來抓標題和圖片。它們不會跑 JavaScript、過不了轉頁,所以轉導頁給它們一個只有預覽資訊的小頁面(不轉頁、不含首頁網址)。每個轉導頁可以在 nginx 設自己的卡片內容,沒設就用 `config.lua` 的預設值(標題「點這裡前往網站」):

```nginx
server {
    server_name go.example.com;
    set $bg_target_url    https://www.example.com/;
    set $bg_preview_title "活動名稱";                          # 卡片標題
    set $bg_preview_desc  "活動說明";                          # 卡片說明
    set $bg_preview_image https://www.example.com/og.jpg;     # 卡片圖片(完整網址,建議 1200×630)
    include /etc/nginx/snippets/bot-gate.conf;
}
```

各平台會快取預覽卡片,改了內容後已經貼過的連結不一定馬上更新(FB 可以用「分享偵錯工具」重新抓)。

### 轉頁畫面風格(可選)

同一台主機的多個轉導頁網域共用一個判斷程式,但轉頁畫面可以各用各的風格(配合各自的首頁)。每個轉導頁在 nginx 設 `$bg_style`,沒設就用預設的 `gate.html`:

```nginx
server {
    server_name go.example.com;
    set $bg_target_url https://www.example.com/;
    set $bg_style      ai;          # 用 sidecar/html/gate-ai.html + gate-assets/gate-ai.css
    include /etc/nginx/snippets/bot-gate.conf;
}
```

| 項目 | 說明 |
| ---- | ---- |
| 現有的風格 | 沒設 = `gate.html` + `gate.css`(原始版,跟著系統淺色 / 深色);`ai` = `gate-ai.html` + `gate-ai.css`(白灰長板);`oh` = `gate-oh.html` + `gate-oh.css`(黑底橘色) |
| 新增風格 | 複製 `gate.html` 成 `gate-<名稱>.html`、`gate.css` 成 `gate-assets/gate-<名稱>.css`,html 裡的 css 網址改成 `gate-<名稱>.css`;名稱只能小寫英數字。頁面文字、結構(id)要跟 `gate.html` 一樣,`gate.js` 共用 |
| 名稱打錯 / 檔案不在 | 轉導頁照常運作、改用 `gate.html`,判斷紀錄有 `的風格 … 找不到` |
| 改完怎麼生效 | 改 nginx:`sudo nginx -t && sudo systemctl reload nginx`;新增或改了頁面檔案:複製到 `/opt/bot-gate/` 後 `sudo systemctl reload bot-gate`。用 `deploy.sh` 的話設 `GATE_STYLE=名稱` 重跑 |

### 轉到首頁的網址長什麼樣子

首頁網址 + 參數,順序是:`link` → 轉導頁連結上原本的參數 → `judge`(假量時)。轉導頁本身的路徑(例如 `/index.html`)不會帶過去。

| 參數    | 什麼時候加   | 值                                      |
| ------- | ------------ | --------------------------------------- |
| `link`  | 每次         | 訪客點的轉導頁連結,完全照原樣(URL 編碼) |
| `judge` | 被判成假量時 | `f`                                     |

例:首頁設 `https://www.example.com/`,發出去的連結是 `https://go.example.com/index.html?from=Qaws1`

```
正常:  https://www.example.com/?link=https%3A%2F%2Fgo.example.com%2Findex.html%3Ffrom%3DQaws1&from=Qaws1
假量:  https://www.example.com/?link=https%3A%2F%2Fgo.example.com%2Findex.html%3Ffrom%3DQaws1&from=Qaws1&judge=f
```

---

## 3. 功能說明

| 功能             | 做什麼                                                               | 相關設定(`sidecar/lua/bot_guard/config.lua`)      |
| ---------------- | -------------------------------------------------------------------- | ------------------------------------------------- |
| 自動判斷         | 伺服器看請求、瀏覽器做運算和環境檢查,加總分數決定自動轉頁或滑塊      | `slider_score = 40`                               |
| 擋明顯的機器程式 | 自報身分的 AI 爬蟲(GPTBot、ClaudeBot…)、curl、Python 等程式直接 403;分數很高但看起來是瀏覽器的(可能是真人被誤判)改給滑塊 | `hard_block_score = 100` |
| 連結預覽 | 連結貼在 LINE、FB、Telegram 等地方時,預覽機器人拿到只有標題、說明、圖片的小頁面(不轉頁、不含首頁網址),卡片正常顯示 | `preview_bots`、`preview_title` 等;nginx 的 `$bg_preview_*` |
| 頻率限制 | 同一段 IP(IPv4 前三碼相同)每分鐘超過 20 次加分、超過 60 次不自動轉頁、一打開直接給滑塊(不會整段 IP 被擋掉);滑過的瀏覽器拿到通過 cookie,30 分鐘內不再被強制滑塊 | `rate_gate_soft`、`rate_gate_hard`、`pass_ttl` |
| 滑動驗證         | 不確定時請訪客拖滑塊,看位置和拖曳軌跡是不是像人手                    | `slider_max_fail = 5`、`slider_fail_window = 600` |
| 3 秒保底 | 3 秒內判斷不完(網路慢、被干擾、送出判斷失敗)就不再等,標成假量直接轉到首頁,不會卡在錯誤畫面 | `fallback_seconds = 3`(設 0 關閉) |
| 假量標記         | 假量的網址加 `judge=f`,首頁之後可以用它排除或做其他處理              | `judge_param`                                     |
| 假量 cookie      | 被判假量時記一張 cookie(24 小時),下次再來直接給滑塊;滑過就清掉       | `fake_cookie`、`fake_ttl`                         |
| 來源參數 | 網址加 `link=原本的轉導頁連結`;首頁收到的來源(Referer)也是轉導頁連結,假量時是「轉導頁連結 + `judge=f`」 | `link_param` |
| 保底轉址 | 判斷程式掛掉時,nginx 直接帶人到首頁(帶原參數和 `link`,沒經過判斷所以不會有 `judge`) | nginx 的 `$bg_target_url` |
| 不被搜尋引擎收錄 | 轉導頁網域的 `robots.txt` 全擋,頁面也標 `noindex`                    | —                                                 |

改 `config.lua` 後要重新載入:本機 `docker compose up -d --build --force-recreate`,線上 `sudo systemctl reload bot-gate`。

---

## 4. API 說明

轉導頁網域上的網址。`/bg/*` 是轉頁頁面自己的 JavaScript 呼叫的,不是給外部系統用的。

| 方法 | 路徑                                        | 用途                                | 回應                                                   |
| ---- | ------------------------------------------- | ----------------------------------- | ------------------------------------------------------ |
| GET | 任意路徑(例如 `/`、`/index.html`)+ 任意參數 | 轉導頁 | 200 轉頁頁面(太頻繁或分數很高的瀏覽器一打開就是滑塊;預覽機器人拿到預覽小頁面);403 拒絕;421 沒設首頁 |
| POST | `/bg/verify`                                | 送出運算結果和環境資料,取得判斷結果 | JSON,見下方                                            |
| POST | `/bg/slider`                                | 送出滑塊位置和拖曳軌跡              | JSON,見下方                                            |
| GET  | `/gate-assets/*`                            | 轉頁頁面用的 JS、CSS                | 靜態檔(快取 1 小時)                                    |
| GET  | `/robots.txt`                               | 告訴搜尋引擎不要收錄                | `Disallow: /`                                          |
| GET  | `/favicon.ico`                              | 瀏覽器自動要的圖示                  | 404(刻意不當成一次訪問)                                |

### `POST /bg/verify`

送出(JSON):

| 欄位 | 內容                                                      |
| ---- | --------------------------------------------------------- |
| `c`  | 轉頁頁面裡的一次性驗證碼(伺服器簽章,120 秒內、只能用一次) |
| `n`  | 運算(PoW)的答案                                           |
| `s`  | 瀏覽器環境資料                                            |

回應:

| HTTP            | 內容                                             | 意思 / 頁面怎麼做                                 |
| --------------- | ------------------------------------------------ | ------------------------------------------------- |
| 200             | `{"action":"go","url":"首頁網址…","delay":1200}` | 通過,1.2 秒後轉到 `url`                           |
| 200             | `{"action":"slider","sid":"…","target":0.62}`    | 要滑動驗證,`target` 是目標位置(0–1)               |
| 200 / 400 / 409 | `{"action":"reload"}`                            | 驗證碼過期、換了網路或瀏覽器、重複送出 → 重新整理 |
| 400             | `{"action":"block"}`                             | 格式不對、不是同網站送的 → 顯示錯誤               |

### `POST /bg/slider`

送出(JSON):`sid`(滑塊驗證碼)、`x`(放開的位置,0–1)、`w`(滑軌寬度 px)、`track`(拖曳軌跡,每點 `[毫秒, x, y]`)。

| HTTP | 內容                                                                                | 意思 / 頁面怎麼做                           |
| ---- | ----------------------------------------------------------------------------------- | ------------------------------------------- |
| 200  | `{"ok":true,"url":"首頁網址…"}`                                                     | 通過,清掉假量 cookie,0.5 秒後轉到 `url`     |
| 200  | `{"ok":false,"action":"slider","sid":"…","target":…,"msg":"驗證未通過,請再試一次"}` | 沒過,換新目標再滑                           |
| 200  | `{"ok":false,"action":"judge","url":"首頁網址…&judge=f"}`                           | 失敗到上限 → 寫假量 cookie,轉到 `url`       |
| 400  | `{"ok":false,"action":"reload"}` 或 `"block"`                                       | 驗證碼不對 → 重新整理 / 格式不對 → 顯示錯誤 |

### 給首頁的資料

首頁不需要呼叫任何 API,只要讀網址參數:

| 資料       | 怎麼拿                                                      | 內容                                               |
| ---------- | ----------------------------------------------------------- | -------------------------------------------------- |
| 原本的參數 | 網址參數(例如 `from`)                                       | 轉導頁連結上的參數照樣帶過來(`link`、`judge` 除外) |
| `link`     | 網址參數                                                    | 訪客點的轉導頁連結,原樣                            |
| `judge`    | 網址參數                                                    | 假量時是 `f`,正常時沒有這個參數                    |
| 來源 | 瀏覽器送的 Referer(Google Analytics 等統計工具看的就是這個) | 轉導頁連結,原樣;假量時是「轉導頁連結 + `judge=f`」(例如 `https://go.example.com/index.html?from=Qaws1&judge=f`) |

### Cookie

| 名稱      | 網域       | 有效    | 內容                                                                 |
| --------- | ---------- | ------- | -------------------------------------------------------------------- |
| `bg_fake` | 轉導頁網域 | 24 小時 | 值是 `1`,代表這個瀏覽器被判過假量;由轉頁頁面的 JavaScript 寫入和清除 |
| `bg_pass` | 轉導頁網域 | 30 分鐘 | 滑塊通過時伺服器發的(HttpOnly、有簽章、綁 IP 區段 + 瀏覽器);有它的話,同一段 IP 打太多次時這個瀏覽器不會被強制滑塊 |

---

## 5. 測試說明

本機用 Docker 測試，不用動線上主機。分成三件事，照順序看：

| 步驟 | 做什麼 | 什麼時候做 |
| ---- | ------ | ---------- |
| [5.1 安裝](#51-安裝第一次做一次) | 裝 Docker、確認 port 沒被佔用 | 第一次做一次 |
| [5.2 自動測試](#52-自動測試跑完自己結束不用開網址) | 一行指令跑完所有檢查，看結果是不是全部 `PASS` | 改了程式、上線前 |
| [5.3 自己用瀏覽器看](#53-自己用瀏覽器看開站--開網址--收掉) | 把網站開起來，用自己的瀏覽器開網址看畫面 | 想看轉頁畫面、手動試滑塊時 |

> **自動測試和自己用瀏覽器看是兩件事**:自動測試會在 Docker 裡自己開瀏覽器測、測完網站就關掉,跑完**不用、也開不了**任何網址;要自己開網址看,要另外照 5.3 把網站開起來。

本機有三份測試設定(都在 `bot-gate-site` 資料夾裡),指令差在 `-f 檔名`:

| 測什麼 | 設定檔 | 指令裡寫 | 轉導頁(開這個網址) | 判斷完會轉到的首頁 |
| ------ | ------ | -------- | ------------------- | ------------------ |
| 判斷程式本身(分數、滑塊、頻率、CDN,所有網站共用) | `docker-compose.yml` | 不用寫 `-f` | http://localhost:8080/index.html?from=Qaws1 <br> http://localhost:8082/index.html?from=Qaws1(第二個轉導頁) | http://localhost:8090/ <br> http://localhost:8091/ |
| ai 網站(`deploy_ai.sh` 的設定:風格 `ai`、只開 `/ddd`) | `docker-compose-ai.yml` | `-f docker-compose-ai.yml` | http://localhost:8087/ddd?from=Qaws1 | http://localhost:8092/ai |
| oh 網站(`deploy_oh.sh` 的設定:風格 `oh`、只開 `/cc`) | `docker-compose-oh.yml` | `-f docker-compose-oh.yml` | http://localhost:8088/cc?from=Qaws1 | http://localhost:8093/ohohoh |

首頁是測試用的假首頁,會把收到的 `from`、`link`、`judge` 顯示出來。

### 5.1 安裝(第一次做一次)

1. 裝 Docker:Mac / Windows 裝 [Docker Desktop](https://www.docker.com/products/docker-desktop/);Linux 裝 Docker Engine + compose plugin。不用裝 nginx、OpenResty、Python 或瀏覽器,全部在 Docker 裡。
2. 打開 Docker Desktop,等左下角顯示 Engine running。之後每次測試前 Docker Desktop 都要開著,沒開會出現 `Cannot connect to the Docker daemon`。
3. 確認裝好了(有印出版本就對了):

   ```bash
   docker compose version
   ```

4. 進到專案資料夾(有 `docker-compose.yml` 的那一層),**之後所有指令都在這裡打**:

   ```bash
   cd bot-gate-site
   ```

5. 確認這些 port 沒被其他程式佔用:8080、8082、8090、8091(判斷程式)、8087、8092(ai)、8088、8093(oh)。被佔用時開站會出現 `port is already allocated`。

第一次跑會下載 nginx、OpenResty 和測試用的瀏覽器(Playwright,約 2 GB),要等幾分鐘;之後就快了。

### 5.2 自動測試(跑完自己結束,不用開網址)

每次都是兩行指令,以 ai 網站為例:

```bash
# 第 1 行:先把之前開著的收掉。只是收掉,不會測試、也不會開站;本來就沒開也照打,不會出錯
docker compose -f docker-compose-ai.yml --profile test down

# 第 2 行:重新建立、開站、跑測試,測完全部自動停下來
docker compose -f docker-compose-ai.yml --profile test up --build --force-recreate --abort-on-container-exit --exit-code-from test
```

測 oh 把兩行的 `docker-compose-ai.yml` 換成 `docker-compose-oh.yml`;測判斷程式本身把 `-f docker-compose-ai.yml` 整段拿掉:

```bash
docker compose --profile test down
docker compose --profile test up --build --force-recreate --abort-on-container-exit --exit-code-from test
```

**看結果**:

- 畫面會印很多行,`test-1 |` 開頭的是測試結果,每一項一行 `PASS` 或 `FAIL`。
- 最後出現 `test-1 exited with code 0` = **全部通過**;不是 0 = 有失敗,往上找 `FAIL` 那行,後面會寫實際拿到什麼。
- 中間有一段 `CancelledError` 開頭的錯誤訊息是正常的:測試故意讓網路卡住再關掉瀏覽器時印的,不影響結果。
- 跑完網站已經停了,這時開 http://localhost:8087 之類的網址是打不開的;要看畫面照 5.3。

**為什麼要這樣打**:

- 第 1 行:如果之前用 5.3 開著網站,直接跑第 2 行,判斷程式的容器有可能在重建途中被停掉,測試會中斷(`exit code 137`)。
- `--force-recreate` 不能省:頻率計數存在判斷程式的記憶體,測試會把它打到上限,不重開的話 60 秒內重跑,轉導頁一打開就是滑塊,其他測試會失敗。
- `--build`:轉頁頁面、css、Lua 程式是建立時複製進去的,改了程式要重新建立才會用到新的。

**測試內容**:

| 設定檔 | 測試 | 檢查 |
| ------ | ---- | ---- |
| `docker-compose.yml` | `tests/test_playwright.py`(真的 Chrome 瀏覽器) | 自動化瀏覽器會被擋(無頭 403、有頭出滑塊);3 秒保底轉到首頁 + `judge=f` 並寫假量 cookie;首頁收到的來源是轉導頁連結;有假量 cookie 直接出滑塊;像人手的拖曳能通過滑塊並清掉假量 cookie;頁面還沒顯示時(Chrome 預先載入)不偵測;首頁設成 `*.` 時轉走的網域換成 6 碼隨機子網域、每次不同(demo 的 8086) |
| `docker-compose.yml` | `tests/test_smoke.py`(只打 HTTP) | 首頁網址的組法(參數、`link`、`judge`)、不會被拿去轉到別的網站、AI 爬蟲和 curl 403、假量 cookie、滑塊失敗到上限、安全標頭、頻率超限直接滑塊 |
| `docker-compose-ai.yml`、`docker-compose-oh.yml` | `tests/test_site.py` | 轉頁風格對、首頁網址對、開放的路徑和底下的路徑是轉導頁、其他路徑 403、判斷程式自己的路徑開著 |
| `docker-compose-ai.yml`、`docker-compose-oh.yml` | `tests/test_playwright.py` | 用真的瀏覽器在這個網站的轉頁畫面走一遍保底、滑塊 |

### 5.3 自己用瀏覽器看(開站 → 開網址 → 收掉)

以 ai 網站為例(oh、判斷程式本身一樣,換 `-f` 和網址,見上面 5. 的表格)。

**1. 開站**

```bash
docker compose -f docker-compose-ai.yml up -d --build --wait
```

等最後出現 `Container bot-gate-ai-web-1  Healthy`、回到可以打字的狀態,就開好了(`--wait` 會等判斷程式起來;沒等就開網址,判斷程式還沒好,會直接跳到首頁、看不到轉頁畫面)。網站會一直開在背景,關掉終端機也一樣,用完記得第 4 步收掉。

**2. 開網址**

用自己的瀏覽器(Chrome、Safari 都可以)開:

| 開這個網址 | 應該看到 |
| ---------- | -------- |
| http://localhost:8087/ddd?from=Qaws1 | ai 的轉頁畫面(白灰長板),約 1 秒後跳到 http://localhost:8092/ai?link=…&from=Qaws1,首頁顯示收到的 `from`、`link`,沒有 `judge` |
| http://localhost:8087/ (沒開放的路徑) | `403 Forbidden`(ai 只開 `/ddd`,oh 只開 `/cc`) |
| http://localhost:8092/ai | 直接看假首頁(沒經過轉導頁,所以沒有 `link`) |

**3. 試各種情況**(網址以 ai 為例)

| 要試什麼 | 怎麼做 | 預期 |
| -------- | ------ | ---- |
| 假量 → 滑塊 | 開發者工具(F12)→ Application → Cookies → `http://localhost:8087` 新增 `bg_fake` = `1`,再開一次轉導頁網址 | 直接出滑塊;滑對後轉到首頁,`bg_fake` 被清掉 |
| 擋工具 | `curl -A "GPTBot/1.2" "http://localhost:8087/ddd?from=test"` | `Access denied` |
| 判斷程式掛掉 | `docker compose -f docker-compose-ai.yml stop sidecar` 後開轉導頁網址,測完 `docker compose -f docker-compose-ai.yml start sidecar` | 不出現轉頁畫面,直接到首頁(有原參數和 `link`,沒有 `judge`) |
| 看判斷紀錄 | `docker compose -f docker-compose-ai.yml logs -f sidecar`(按 Ctrl+C 離開) | 每次訪問的分數和原因(見 [7.3 看 log](#73-看-log)) |
| 不同轉導頁轉不同首頁 | 判斷程式本身那份(`docker compose up -d --build --wait`)開 http://localhost:8082/index.html?from=Qaws1 | 轉到 http://localhost:8091/(第二個首頁),`link` 是 `localhost:8082` 的連結 |

**4. 收掉**

```bash
docker compose -f docker-compose-ai.yml down
```

**常見狀況**:

| 狀況 | 原因 / 怎麼辦 |
| ---- | ------------- |
| 網址打不開(連線被拒) | 網站沒開,或剛跑完自動測試(測完會自己停)→ 照第 1 步開站 |
| 沒看到轉頁畫面,直接到首頁 | 判斷程式還沒起來或停掉了 → 開站指令要加 `--wait`;或看 `docker compose -f docker-compose-ai.yml ps`,`sidecar` 要是 `Up` |
| 一打開就是滑塊 | 短時間開太多次(同一段 IP 60 秒超過 60 次),或之前試假量留下 `bg_fake` cookie → 刪掉 cookie,或第 4 步收掉再第 1 步重開 |
| 改了頁面、css 沒變 | 開站指令要有 `--build`,瀏覽器重新整理 |
| `Network bot-gate-ai_default Error`(`was found but has incorrect label`) | 同一個網站同時被兩個視窗開站 / 收掉(例如一邊在跑自動測試),網路被另一邊建了一半 → 先 `docker compose -f docker-compose-ai.yml down`,還是一樣就 `docker network rm bot-gate-ai_default`,再重新開站 |

### 5.4 其他網站設定和注意事項

- ai、oh 那兩份只測「這個網站的設定」;判斷邏輯(分數、滑塊、頻率、CDN)的完整測試在 `docker-compose.yml`。三份的 port、專案名稱都不一樣,可以同時開。
- ai、oh 跟線上刻意不同:首頁換成本機網址(線上的 `*.` 隨機子網域由 `docker-compose.yml` 的 8086 測);沒有 CDN(CDN 的行為由 `docker-compose.yml` 的 8084 / 8085 測)。
- **改了 `deploy_xx.sh` 的 `GATE_STYLE`、`GATE_PATHS`,`demo/site-xx.conf` 要一起改。**
- 新增網站:複製一份 `docker-compose-oh.yml`、`demo/site-oh.conf`,把 `oh`、port(轉導頁、首頁各一個,跟其他網站錯開)、`/cc`、首頁路徑換成新網站的,再把它加到 5. 的表格。
- 「真人正常通過」這條路沒辦法完全自動化(自動化瀏覽器本來就會被判可疑),上線前請用自己的手機和電腦各走一次。
- 金鑰(`config.lua` 的 `secret`,64 碼隨機文字)寫在程式裡,拿得到程式碼的人都看得到;上線前要換一把自己的,之後定期換(`deploy.md` 步驟 3.2、第 6 節)。這把金鑰是判斷程式替驗證碼蓋章用的,跟 HTTPS 憑證無關。
- 從本機對線上跑測試:`python tests/test_smoke.py https://go.example.com`(會打到頻率上限,接下來 1 分鐘你這段 IP 打開轉導頁都會直接是滑塊)。

---

## 6. 部署說明

詳細步驟見 [`deploy.md`](deploy.md)。重點:

1. 主機上裝 OpenResty(跟既有 nginx 分開,不影響原本的網站),判斷程式放 `/opt/bot-gate/`,用 systemd 服務 `bot-gate` 跑。
2. 既有 nginx 新增一個轉導頁網域的 server 區塊,`include` 專案裡 `nginx/` 的設定片段。首頁網域的設定不用改。
3. 上線前:在轉導頁的 nginx server 設首頁網址 `$bg_target_url`、換 `config.lua` 的金鑰 `secret`(跟 HTTPS 無關,之後每 3 個月換一次)、有 CDN 時的設定(指定訪客 IP 的標頭名稱,不用 CDN 的 IP 網段資料;CDN 到主機也走 HTTPS;轉導頁不快取。各家 CDN 和沒有 CDN 怎麼設見 `deploy.md` 步驟 3.5 第 4 點)。HTTPS 照原本的方式設定即可。

---

## 7. 其他說明

### 7.1 檔案

| 路徑                                                  | 用途                                                             |
| ----------------------------------------------------- | ---------------------------------------------------------------- |
| `sidecar/`                                            | 部署到主機的判斷程式(整個資料夾放到 `/opt/bot-gate/`)            |
| `sidecar/html/gate.html` | 轉頁頁面;頁面上方顯示的名稱(預設「連線確認」)在這裡改。首頁網址不在這裡,設在 nginx(第 2 節) |
| `sidecar/html/gate-ai.html`、`gate-oh.html`(+ `gate-assets/` 同名的 css) | 其他風格的轉頁頁面(nginx 設 `$bg_style ai` / `oh` 的轉導頁用),見「轉頁畫面風格」 |
| `sidecar/html/gate-assets/gate.js`、`gate.css`        | 轉頁頁面的程式和樣式:環境檢查、運算、滑塊、3 秒保底、假量 cookie |
| `sidecar/lua/bot_guard/config.lua`                    | 金鑰(`secret`)、所有門檻、秒數、參數名稱                         |
| `sidecar/lua/bot_guard/score.lua`                     | 評分規則、滑塊軌跡判斷                                           |
| `sidecar/lua/bot_guard/handlers.lua`                  | 轉導頁、`/bg/verify`、`/bg/slider` 的處理,組首頁網址             |
| `sidecar/lua/bot_guard/util.lua`                      | 簽章、IP 區段等小工具                                            |
| `sidecar/conf/nginx.conf`                             | 判斷程式的路由設定                                               |
| `sidecar/bot-gate.service`                            | systemd 服務檔                                                   |
| `nginx/bot-gate-upstream.conf`、`nginx/bot-gate.conf` | 給既有 nginx 的設定片段                                          |
| `nginx/cdn-realip.conf` | 前面有 CDN 時從 CDN 標頭取訪客真實 IP(只填標頭名稱,不用 IP 網段;預設 Cloudflare) |
| `demo/nginx-site.conf` | 本機測試用的 nginx 設定(轉導頁 8080 → 首頁 8090、轉導頁 8082 → 首頁 8091) |
| `demo/site-ai.conf`、`demo/site-oh.conf` | 各網站單獨測試用的 nginx 設定(照 `deploy_ai.sh`、`deploy_oh.sh`,見 5.) |
| `demo/site/index.html`                                | 本機測試用的首頁,會顯示收到的參數                                |
| `tests/`                                              | 自動測試                                                         |
| `docker/Dockerfile`、`docker-compose.yml`             | 本機一鍵測試                                                     |
| `docker-compose-ai.yml`、`docker-compose-oh.yml`      | 各網站單獨測試(見 5.)                                          |
| `deploy.md`                                           | 線上部署教學                                                     |

### 7.2 常用設定(`config.lua`)

| 設定                                     | 預設                | 說明                                                                                                                           |
| ---------------------------------------- | ------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| `secret`                                 | 64 碼隨機文字       | 金鑰,替驗證碼蓋章用(跟 HTTPS 無關)。至少 16 碼;上線前換一把自己的,之後每 3 個月換一次(`openssl rand -hex 32` 產生,改完 reload) |
| `slider_score`                           | 40                  | 總分到這裡就出滑塊                                                                                                             |
| `hard_block_score`                       | 100                 | 伺服器初評到這裡直接 403                                                                                                       |
| `fallback_seconds`                       | 3                   | 幾秒內判斷不完就當假量;網路慢的使用者多時可拉長到 5–6,設 0 關閉                                                                |
| `rate_gate_soft` / `rate_gate_hard`      | 20 / 60             | 同一段 IP 每分鐘打轉導頁的次數:超過 soft 加 30 分、超過 hard 直接給滑塊                                                            |
| `slider_max_fail` / `slider_fail_window` | 5 / 600 | 同一段 IP + 同一個瀏覽器滑塊失敗幾次就當假量 / 計數多久歸零(秒) |
| `fake_ttl`                               | 86400               | 假量 cookie 有效秒數(24 小時)                                                                                                  |
| `pass_ttl` | 1800 | 滑塊通過 cookie 有效秒數(30 分鐘):這段時間同一段 IP 再怎麼頻繁,這個瀏覽器都不會被強制滑塊 |
| `preview_bots` | facebookexternalhit、twitterbot、telegrambot… | 連結預覽機器人的 UA 關鍵字;log 裡看到新的(`bot_guard gate` 被 403 的預覽機器人)再補 |
| `preview_title` / `preview_description` / `preview_image` | 「點這裡前往網站」/ 空 / 空 | 預覽卡片的預設內容;每個轉導頁可以在 nginx 用 `$bg_preview_title` / `_desc` / `_image` 各自設定 |
| `link_param` / `judge_param`             | `link` / `judge`    | 帶給首頁的參數名稱                                                                                                             |
| `pow_bits` / `pow_bits_suspicious`       | 15 / 17             | 瀏覽器運算的難度(可疑時加難)                                                                                                   |
| `country_var` | CDN 帶的國家碼標頭(預設 Cloudflare 的 `CF-IPCountry`) | 用來比對「IP 國家 vs 瀏覽器時區」。CDN 查 IP 所在國家後用標頭帶過來;換 CDN 時改成那家的標頭(`deploy.md` 步驟 3.5 第 4 點 c);沒有這個標頭這項自動跳過 |

### 7.3 看 log

- 本機:`docker compose logs -f sidecar`
- 線上:`sudo tail -f /opt/bot-gate/logs/error.log | grep bot_guard`

每次判斷一行,例如:

```
bot_guard verify ip=1.2.3.4 score=40 reasons=zero_outer_window ua=Mozilla/5.0 ...
```

| 欄位                                   | 意思                                                                                            |
| -------------------------------------- | ----------------------------------------------------------------------------------------------- |
| `gate` / `verify` / `slider` / `judge` | 哪個階段:打開轉導頁 / 瀏覽器回報 / 滑塊 / 滑塊失敗到上限被標假量                                |
| `score`                                | 這個階段的分數(`verify` 是伺服器 + 瀏覽器的總分;`slider` 是 0 通過、1 失敗)                     |
| `reasons`                              | 命中的項目代號,對照 [7.4 分數說明](#74-分數說明);`slider` 的 `human=3` 代表像人手的特徵中了幾項 |
| `target` | 只有 `gate` 那行有:這次要轉去的首頁(nginx 的 `$bg_target_url`),`-` 代表沒設 |

3 秒保底是瀏覽器直接轉走的,log 裡看不到;要看首頁收到 `judge=f` 的比例。

log 每次進站約 1 KB,不會自己變小;線上要設定每天輪替、留 14 天自動刪除(`deploy.md` 步驟 3.6、6.1)。

### 7.4 分數說明

分數越高越可疑,只加不減。下表的「代號」就是 log 裡 `reasons` 的名稱。

**門檻**

| 條件                                | 結果              |
| ----------------------------------- | ----------------- |
| 伺服器端分數 ≥ 100 | 看起來是瀏覽器(UA 有 `Mozilla/5.0`、不是自報 AI 爬蟲、不是 headless)→ 直接給滑塊;其他 → 403 |
| 同一段 IP 60 秒內打轉導頁超過 60 次 | 不自動轉頁,一打開直接給滑塊 |
| 伺服器端分數 ≥ 40                   | 運算難度 15 → 17  |
| 總分(伺服器端 + 瀏覽器端)< 40       | 通過,自動轉到首頁 |
| 總分 ≥ 40                           | 滑動驗證          |

**伺服器端(打開轉導頁時,只看 HTTP 請求)**

| 代號                            | 分數 | 條件                                              |
| ------------------------------- | ---- | ------------------------------------------------- |
| `no_ua`                         | 100  | 沒有 User-Agent                                   |
| `ai_ua:<名稱>`                  | 100  | User-Agent 含 AI 爬蟲名稱(下方清單)               |
| `bot_ua:<關鍵字>`               | 80   | User-Agent 含一般爬蟲、程式工具的關鍵字(下方清單) |
| `headless_client_hint`          | 80   | `Sec-CH-UA` 含 `Headless`                         |
| `non_browser_ua`                | 40   | User-Agent 不含 `Mozilla/5.0`                     |
| `platform_hint_mismatch`        | 40   | Chrome 系瀏覽器回報的作業系統跟 User-Agent 對不上 |
| `no_accept_language`            | 30   | 沒有 `Accept-Language`                            |
| `rate_soft`                     | 30   | 同一段 IP 60 秒內超過 20 次                       |
| `rate_hard` | 0 | 同一段 IP 60 秒內超過 60 次:不加分,直接給滑塊 |
| `chromium_without_sec_fetch`    | 25   | Chrome 系、HTTPS,但沒有 `Sec-Fetch-Mode`          |
| `accept_without_html`           | 20   | `Accept` 沒有 `text/html`                         |
| `no_accept_encoding`            | 15   | 沒有 `Accept-Encoding`                            |
| `chromium_without_client_hints` | 15   | Chrome 系、HTTPS,但沒有 `Sec-CH-UA`               |
| `proxy_headers`                 | 15   | 有 `Via`、`X-Proxy-ID`、`Proxy-Connection`        |

- AI 爬蟲清單:GPTBot、ChatGPT-User、OAI-SearchBot、ClaudeBot、Claude-Web、Claude-User、Claude-SearchBot、anthropic-ai、PerplexityBot、Perplexity-User、CCBot、Bytespider、Amazonbot、Applebot-Extended、Google-Extended、GoogleOther、cohere-ai、cohere-training、Diffbot、YouBot、meta-externalagent、meta-externalfetcher、FacebookBot、ImagesiftBot、Timpibot、omgili、AI2Bot、DuckAssistBot、MistralAI-User、PetalBot、Scrapy、Firecrawl、Crawl4AI、Jina、BrightBot、NovaAct。
- 一般爬蟲 / 工具關鍵字:`bot`、crawl、spider、slurp、headless、phantomjs、selenium、playwright、puppeteer、python、aiohttp、httpx、curl/、wget、go-http、java/、okhttp、node-fetch、undici、axios、libwww、httpclient、PostmanRuntime、insomnia、colly、nutch、lighthouse。
- `Sec-Fetch-*`、`Sec-CH-UA` 只在 HTTPS 檢查:Chrome 在 HTTP 網站本來就不送。

**瀏覽器端(轉頁頁面回報的環境資料)**

| 代號                           | 分數 | 條件                                                                              |
| ------------------------------ | ---- | --------------------------------------------------------------------------------- |
| `no_signals`                   | 100  | 沒有回報任何環境資料                                                              |
| `automation_globals`           | 100  | 有自動化工具留下的痕跡(Playwright、Puppeteer、Selenium 等)                        |
| `navigator_webdriver`          | 80   | 瀏覽器自己標示「被程式控制中」                                                    |
| `headless_ua`                  | 80   | User-Agent 含 `headless`                                                          |
| `untrusted_events`             | 60   | 頁面上有程式模擬的滑鼠、鍵盤事件                                                  |
| `webdriver_getter_tampered`    | 50   | 「被程式控制」的標示被改寫過(隱藏自動化的外掛常見)                                |
| `ua_mismatch`                  | 50   | 瀏覽器回報的 User-Agent 跟 HTTP 送的不同                                          |
| `software_webgl`               | 40   | 用軟體畫圖(沒有顯示卡),雲端主機、headless 常見                                    |
| `zero_outer_window`            | 40   | 視窗外框寬高是 0                                                                  |
| `zero_screen`                  | 40   | 螢幕寬或高是 0                                                                    |
| `uadata_platform_mismatch`     | 40   | 瀏覽器回報的作業系統跟 User-Agent 對不上                                          |
| `solved_too_fast`              | 40   | 打開到回報不到 0.8 秒(程式才這麼快)                                               |
| `no_navigator_languages`       | 30   | 瀏覽器沒有語言設定                                                                |
| `missing_window_chrome`        | 30   | 說自己是 Chrome 但缺少 Chrome 才有的物件(LINE、FB 等 App 內建瀏覽器也會中,見 7.6) |
| `permission_inconsistent`      | 30   | 通知權限的回報前後矛盾(舊版 headless 的特徵)                                      |
| `cdp_runtime_enabled`          | 25   | 有開發者工具連線的痕跡(自動化工具常見;自己開 F12 也會中,所以分數低)               |
| `timezone_geo_mismatch:<國家>` | 25   | IP 所在國家跟瀏覽器時區對不上(代理常見;需要 CDN 的國家碼)                         |
| `mobile_ua_without_touch`      | 25   | 說自己是手機但不能觸控                                                            |
| `no_plugins`                   | 20   | 桌機 Chrome 但沒有任何外掛                                                        |
| `no_webgl`                     | 15   | 完全不能畫 3D 圖                                                                  |
| `language_mismatch`            | 15   | HTTP 送的語言跟瀏覽器設定的語言不同                                               |

**實際例子**(本機測試的 log)

| 來源                | 分數                 | 命中項目                                                                        | 結果              |
| ------------------- | -------------------- | ------------------------------------------------------------------------------- | ----------------- |
| `GPTBot/1.2`        | 伺服器 270           | ai_ua + bot_ua + non_browser_ua + no_accept_language + accept_without_html      | 403               |
| `curl/8.5.0`        | 伺服器 170           | bot_ua + non_browser_ua + no_accept_language + accept_without_html              | 403               |
| Playwright 無頭模式 | 伺服器 110           | bot_ua:headless + no_accept_language                                            | 403               |
| Playwright 有頭模式 | 伺服器 0、瀏覽器 245 | navigator_webdriver + automation_globals + cdp_runtime_enabled + software_webgl | 滑塊              |
| 一般使用者的瀏覽器  | 預期 0               | —                                                                               | 約 1 秒後自動轉頁 |

最後一列是預期值;上線初期請看 log 裡真實使用者的分數,有常見誤判再調整。

### 7.5 滑動驗證怎麼判斷

先過基本檢查,任一項不符就失敗(log 代號在括號裡):

| 檢查                                              | 條件                                      |
| ------------------------------------------------- | ----------------------------------------- |
| 位置(`miss`)                                      | 放開的位置跟目標差距不超過滑軌長度的 3.5% |
| 點數(`point_count`)                               | 軌跡 8–1000 個點                          |
| 一致(`inconsistent`)                              | 回報的終點跟軌跡算出來的一致              |
| 時間(`duration`、`time_order`)                    | 拖曳 0.25–30 秒,時間不能倒退              |
| 格式(`bad_input`、`bad_point`、`too_few_samples`) | 資料格式正確、有效樣本至少 5 個           |

再看 4 個「像人手」的特徵,至少中 3 個才通過(log 記 `human=中了幾個`):

1. 上下有抖動(人手不可能完全水平)
2. 速度不是固定的
3. 每個點之間的時間間隔不規律
4. 先加速後減速(最快的那段在中間,不在頭尾)

同一段 IP 的同一個瀏覽器(User-Agent)失敗 5 次就不再給滑塊,直接標成假量轉走;計數從第一次失敗起算 10 分鐘後歸零。只算同一個瀏覽器:手機網路很多人共用同一段 IP,別人滑錯不會連累你。

### 7.6 限制與建議

- **防線是多項疊加**:瀏覽器的資料是瀏覽器自己回報的,高手可以偽造;滑塊也能用程式模擬人手拖曳通過(測試裡就做得到)。這套擋的是不肯花功夫的機器程式,不是專門針對這個網站寫的程式。
- **首頁不檢查**:知道首頁網址的人可以直接打開首頁,`judge=f` 也可以被刪掉。統計時把「沒有 `link`」(沒經過轉導頁)和「`judge=f`」(假量)一起排除。
- **判斷程式掛掉的期間沒有判斷**:nginx 保底把人直接帶到首頁,網址有 `link` 但不會有 `judge`,在首頁看起來跟正常流量一樣(包括機器程式)。要知道有沒有發生過,看 nginx 的 error log 有沒有 `connect() to 127.0.0.1:5088 failed`。
- **假量的來源**:被判成假量時,轉導頁會先把自己的網址加上 `judge=f` 再轉走(只改網址列,不重新載入),所以首頁收到的來源是「轉導頁連結 + `judge=f`」;正常流量的來源就是原本的連結。
- **來源(Referer)的例外**:轉導頁是 HTTPS、首頁是 HTTP 時,瀏覽器不送來源;判斷程式掛掉、由 nginx 直接轉時,來源是訪客點連結的那個網站。訪客更早是從哪個網站點進轉導頁的,首頁看不到。
- **網路慢的真人可能被標假量**:3 秒內等不到結果就會被標 `judge=f`。上線初期看首頁收到 `judge=f` 的比例,偏高時拉長 `fallback_seconds`。
- **LINE、FB 等 App 內建瀏覽器**:會中 `missing_window_chrome`(+30),單獨不會出滑塊,再加一項就會。目前不改,上線後看 log 裡這項的比例再決定。
- **行動網路共用 IP**:同一段 IP 每分鐘超過 20 次就加分、超過 60 次一打開就是滑塊(不會被整段擋掉,真人滑過就能進首頁)。活動連結短時間大量擴散時可能讓很多真人多滑一次,看 log 裡 `rate_soft` / `rate_hard` 調整設定。
- **前面有 CDN**:nginx 一定要還原真實 IP(轉導頁 server 裡 include `nginx/cdn-realip.conf`,只要填 CDN 用哪個標頭帶 IP,不用 CDN 的 IP 網段;`deploy.md` 步驟 3.5 第 4 點),不然所有人都是 CDN 的 IP,很快就全部被當成太頻繁、一打開都是滑塊;CDN 到主機也要走 HTTPS(Cloudflare 用 Full (strict));轉導頁不能被 CDN 快取;Host、標頭、Cookie 要原樣轉給主機、要允許 POST。會在請求加 `Via` 的 CDN(例如 CloudFront)要在 nginx 拿掉這個標頭,不然每個人都 +15 分。
- **HTTP 部署少兩項檢查**:`Sec-Fetch-*`、`Sec-CH-UA` 只在 HTTPS 檢查。
- **不驗證 IP 標頭是不是 CDN 帶的**:為了不用維護 CDN 的 IP 網段,nginx 直接相信 CDN 的 IP 標頭。繞過 CDN 直接連主機、自己帶這個標頭的程式可以假造 IP,頻率限制和滑塊失敗上限對它無效;瀏覽器偵測、計算挑戰、滑塊本身照常有效,經過 CDN 的流量不受影響。之後真的在 log 看到大量假造的 IP,再考慮加回 CDN 網段清單、或讓 CDN 帶密鑰標頭。
- **不檢查 IP 清單**:資料中心、代理的 IP 清單要一直更新,目前不做;代理改靠「IP 國家 vs 時區」(需要 CDN 帶國家碼)。要加回可參考 git 第一個 commit(`2a8e517`)。
- **會擋搜尋引擎**:轉導頁網域不會被 Google 收錄(首頁不受影響)。
- **滑塊不能用鍵盤操作**:有無障礙需求時要另外提供驗證方式。
