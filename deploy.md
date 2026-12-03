# 線上部署說明

把轉導頁裝到已經在跑 nginx 的主機上。這份文件給維運(MIS)照著做;轉導頁怎麼運作、有哪些功能,見 [`README.md`](README.md)。

> 以 Ubuntu / Debian、用 apt 裝的 nginx 為例,指令都要 root 權限(`sudo`)。圖用文字畫在程式碼區塊裡,用等寬字型看線條才會對齊。

## 目錄

1. [部署後的樣子](#1-部署後的樣子)
2. [部署前準備](#2-部署前準備)
3. [安裝步驟](#3-安裝步驟)
4. [上線後驗證](#4-上線後驗證)
5. [停用與回復](#5-停用與回復)
6. [日常維護](#6-日常維護)
7. [常見問題](#7-常見問題)
8. [限制](#8-限制)

### 名詞

| 名詞 | 意思 |
|---|---|
| 轉導頁網域 | 發給對方的連結用的網域,例如 `go.example.com`。只給轉導頁用 |
| 首頁網址 | 判斷完轉過去的地方,例如 `https://www.example.com/` |
| 既有 nginx | 主機上原本就在跑的網頁伺服器(服務名稱 `nginx`),負責 80 / 443 和 HTTPS 憑證 |
| 判斷程式 | OpenResty 跑的轉導頁程式(服務名稱 `bot-gate`),只聽本機的 `127.0.0.1:8081`,不碰 HTTPS |
| HTTPS 憑證 | 給既有 nginx 用,跟訪客的瀏覽器加密連線。照你們原本的方式設定(certbot、買的憑證、CDN 都可以) |
| 金鑰(`secret`) | 寫在判斷程式的設定檔 `config.lua`,**跟 HTTPS 無關**。一串隨機文字,用來替轉頁頁面發出的「一次性驗證碼」蓋章,收回來時檢查章對不對,確保驗證碼是判斷程式自己發的、沒被改過 |
| 專案 | 這份程式碼的資料夾 `bot-gate-site/`,下面的指令都在這個資料夾裡執行 |

---

## 1. 部署後的樣子

```
                             訪客
                               │ https://go.example.com/index.html?from=Qaws1
                               │
                               ▼
┌───────────────────────── 這台主機 ──────────────────────────┐
│ 既有 nginx(服務名稱 nginx,對外 80 / 443)                    │
│   轉導頁網域 go.example.com:整個轉給 127.0.0.1:8081         │
│   其他網站(含首頁,如果也在這台):原本的設定,不改             │
│                              │                              │
│                              │                              │
│                              ▼                              │
│ OpenResty 判斷程式(服務名稱 bot-gate,127.0.0.1:8081)        │
│   只給本機的 nginx 連,外面連不到                            │
│   程式在 /opt/bot-gate/,判斷紀錄在 /opt/bot-gate/logs/      │
│                                                             │
└─────────────────────────────────────────────────────────────┘
                               │ 判斷完,訪客的瀏覽器自己轉過去
                               │
                               ▼
        首頁 https://www.example.com/?link=…&from=Qaws1
          (首頁可以在這台,也可以在別的主機;都不用改)
```

- 既有 nginx 只多一個轉導頁網域的設定,其他網站完全不動。
- 判斷程式掛掉時,nginx 直接把人帶到首頁(帶原參數和 `link`,不會有 `judge`),連結不會整個打不開。

檔案放在哪裡:

```
/opt/bot-gate/                            ← 專案的 sidecar/ 整個複製過來
├─ html/gate.html                         ← 轉頁頁面(頁面名稱可改)
├─ lua/bot_guard/config.lua               ← 金鑰(secret)、門檻、秒數等設定
├─ conf/nginx.conf                        ← 判斷程式自己的 nginx 設定
├─ logs/error.log                         ← 判斷紀錄(log),要設定輪替(第 6 節)
└─ tmp/                                   ← 暫存資料夾(logs/ 和 tmp/ 要給 botgate 帳號寫)
/etc/systemd/system/bot-gate.service      ← 開機自動啟動判斷程式
/etc/nginx/conf.d/bot-gate-upstream.conf  ← 專案的 nginx/bot-gate-upstream.conf
/etc/nginx/snippets/bot-gate.conf         ← 專案的 nginx/bot-gate.conf
/etc/nginx/conf.d/cloudflare-realip.conf  ← 專案的 nginx/cloudflare-realip.conf(還原真實 IP)
/etc/nginx/conf.d/go.example.com.conf     ← 新增:轉導頁網域的 server(步驟 3.5)
/etc/logrotate.d/bot-gate                 ← log 輪替設定(第 6 節)
```

專案裡其他資料夾(`demo/`、`docker/`、`tests/`)只在本機測試用,不用上線。

---

## 2. 部署前準備

- [ ] **轉導頁網域**:DNS 已經指到這台主機。這個網域只給轉導頁用,不能放別的網站(`/bg/*`、`/gate-assets/*` 以外的每個路徑都會被當成轉導頁)。
- [ ] **HTTPS 憑證**:轉導頁網域的憑證,或準備用 certbot 自動申請(步驟 3.5)。
- [ ] **首頁網址**:每個轉導頁網域要轉去的首頁,例如 `https://www.example.com/`。可以有路徑,不能有 `?` 或 `#`。不同轉導頁可以轉不同首頁。
- [ ] **首頁不會用到 `link`、`judge` 這兩個參數名稱**(轉導頁會加上去,見 README「轉到首頁的網址長什麼樣子」)。
- [ ] **Cloudflare**:轉導頁網域要放在 Cloudflare 後面(DNS 開啟代理,橘色雲朵),國家碼和真實 IP 都靠它;Cloudflare 的設定見步驟 3.5 第 4 點。
- [ ] **本機先測過一次**:`docker compose --profile test up --build --force-recreate --abort-on-container-exit --exit-code-from test` 全部通過(見 README「測試說明」)。

---

## 3. 安裝步驟

| 步驟 | 做什麼 |
|---|---|
| [3.1](#31-安裝-openresty) | 安裝 OpenResty(跟既有 nginx 分開) |
| [3.2](#32-在專案裡改設定金鑰頁面名稱) | 在專案裡換一把自己的金鑰(頁面名稱可選) |
| [3.3](#33-放檔案) | 複製判斷程式到 `/opt/bot-gate/` |
| [3.4](#34-啟動判斷程式) | 用 systemd 啟動判斷程式 |
| [3.5](#35-接到既有-nginx) | 既有 nginx 新增轉導頁網域 |
| [3.6](#36-設定-log-輪替) | 設定 log 輪替,避免判斷紀錄把硬碟塞滿 |

### 3.1 安裝 OpenResty

**在做什麼**:裝判斷程式要用的 OpenResty。它裝在 `/usr/local/openresty/`,不會動到既有 nginx 的程式和設定。

```bash
sudo apt-get -y install --no-install-recommends wget gnupg ca-certificates lsb-release
wget -O - https://openresty.org/package/pubkey.gpg | sudo gpg --dearmor -o /usr/share/keyrings/openresty.gpg
# Ubuntu;Debian 把網址裡的 ubuntu 換成 debian;ARM 主機(arm64)網址是 .../package/arm64/ubuntu
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/openresty.gpg] http://openresty.org/package/ubuntu $(lsb_release -sc) main" \
  | sudo tee /etc/apt/sources.list.d/openresty.list
sudo apt-get update
sudo apt-get -y install openresty

# 套件自帶的 openresty 服務預設要搶 80 port,會跟既有 nginx 衝突(啟動失敗是正常的),關掉不用
sudo systemctl disable --now openresty
```

**完成的樣子**:`openresty -v` 印出版本。其他發行版見 https://openresty.org/en/linux-packages.html 。

### 3.2 在專案裡改設定(金鑰、頁面名稱)

**在做什麼**:在**專案裡**改好再複製上去(步驟 3.3)。直接改線上的檔案,下次更新程式時會被蓋掉。首頁網址不在這裡,設在 nginx(步驟 3.5)。

**1. 金鑰**:打開 `sidecar/lua/bot_guard/config.lua`,換掉 `secret` 那一行引號裡的值:

```lua
    secret              = "這裡換成新產生的 64 碼隨機文字",
```

新的金鑰用這個指令產生(會印出 64 碼,由 0–9、a–f 組成):

```bash
openssl rand -hex 32
```

金鑰是什麼:

- 判斷程式發「一次性驗證碼」給訪客時用來蓋章的一串隨機文字,收回來時檢查章對不對,讓機器程式沒辦法自己捏造驗證碼。**跟 HTTPS 憑證無關**,不用給任何人。
- 長度:專案裡現在是 64 碼(建議維持 64 碼);至少要 16 碼,太短判斷程式會拒絕啟動。
- 為什麼上線前要換:專案裡的值,拿得到這份程式碼的人都看得到。知道金鑰就能自己做驗證碼,繞過伺服器初評和運算這兩道檢查。
- 之後要**定期換**(建議每 3 個月,或程式碼給了外部的人、人員交接時),步驟見第 6 節「換金鑰」。

| 金鑰的狀況 | 結果 |
|---|---|
| 16 碼以上 | 正常 |
| 空白或少於 16 碼 | 判斷程式拒絕啟動,log 有 `config.lua 的 secret(金鑰)要設成 16 個字以上的隨機文字`;這段時間轉導頁保底直接轉到首頁 |
| 外洩(程式碼給了別人) | 對方可以自己做驗證碼;換一把新的就失效 |

**2. 頁面名稱(可選)**:轉頁頁面上方顯示的名稱預設是「連線確認」,要換成你們的網站名稱就改 `gate.html` 裡 `class="brand"` 那一行。

**完成的樣子**:`config.lua` 的 `secret` 是剛產生的新值。

### 3.3 放檔案

**在做什麼**:把判斷程式複製到 `/opt/bot-gate/`,建一個專用帳號 `botgate` 來跑它(不用 root 跑比較安全;這個帳號只能寫 `logs/` 和 `tmp/`,其他檔案改不了)。

```bash
sudo mkdir -p /opt/bot-gate
sudo cp -r sidecar/. /opt/bot-gate/

sudo useradd --system --no-create-home --shell /usr/sbin/nologin botgate
sudo mkdir -p /opt/bot-gate/logs /opt/bot-gate/tmp
sudo chown -R botgate:botgate /opt/bot-gate/logs /opt/bot-gate/tmp
```

**完成的樣子**:`ls /opt/bot-gate/` 看得到 `conf`、`html`、`lua`、`logs`、`tmp`。

### 3.4 啟動判斷程式

**在做什麼**:用 systemd 把判斷程式設成服務 `bot-gate`,開機自動啟動。

```bash
sudo cp /opt/bot-gate/bot-gate.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now bot-gate
```

**完成的樣子**:

```bash
sudo systemctl status bot-gate                                              # active (running)
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8081/gate-assets/gate.css   # 200
```

`bot-gate.service` 假設 OpenResty 指令在 `/usr/bin/openresty`(官方套件的位置),不同的話改 `ExecStart` 那兩行。

### 3.5 接到既有 nginx

**在做什麼**:既有 nginx 新增轉導頁網域,整個轉給判斷程式。首頁網域的設定**不用改**。

HTTPS 照你們原本的方式設定就好(certbot、買的憑證、CDN 都可以),判斷程式不管 HTTPS,只要轉導頁網域的 server 裡有 `include /etc/nginx/snippets/bot-gate.conf;` 那行。下面的範例用 certbot 的憑證路徑,換成你們自己的即可。

1. 放兩個設定片段:

   ```bash
   sudo cp nginx/bot-gate-upstream.conf /etc/nginx/conf.d/
   sudo mkdir -p /etc/nginx/snippets
   sudo cp nginx/bot-gate.conf /etc/nginx/snippets/
   ```

   官方套件和 Debian / Ubuntu 的 `nginx.conf` 都會讀 `conf.d/*.conf`。如果你的 `nginx.conf` 沒有,就把 `bot-gate-upstream.conf` 的內容貼到 `http { }` 裡。

2. 新增轉導頁網域的設定檔 `/etc/nginx/conf.d/go.example.com.conf`(Debian 習慣放 `sites-available/` 再連到 `sites-enabled/`):

   ```nginx
   server {
       listen 80;
       server_name go.example.com;
       return 301 https://$host$request_uri;
   }

   server {
       listen 443 ssl;
       http2 on;                                   # nginx 1.25 以前改成 listen 443 ssl http2;
       server_name go.example.com;
       ssl_certificate     /etc/letsencrypt/live/go.example.com/fullchain.pem;
       ssl_certificate_key /etc/letsencrypt/live/go.example.com/privkey.pem;

       # 這個轉導頁網域判斷完要轉去的首頁(一定要設;首頁只設在這裡,沒設的話轉導頁會顯示錯誤)
       set $bg_target_url https://www.example.com/;
       # (選用)連結貼在 LINE、FB 等地方時的預覽卡片,沒設就用 config.lua 的預設標題
       # set $bg_preview_title "活動名稱";
       # set $bg_preview_desc  "活動說明";
       # set $bg_preview_image https://www.example.com/og.jpg;
       include /etc/nginx/snippets/bot-gate.conf;
   }
   ```

   還沒有憑證的話,先只放 `listen 80` 那個 server(把 `return 301` 那行換成 `set` 和 `include` 那兩行),再跑 `sudo certbot --nginx -d go.example.com` 讓 certbot 自動加上 HTTPS。

3. 首頁網域的 server 不用動。

4. Cloudflare 的設定(轉導頁網域在 Cloudflare 後面):

   **a. 還原訪客的真實 IP(一定要做)**:經過 Cloudflare 之後,nginx 看到的來源都是 Cloudflare 的機器。不還原的話,判斷程式會把所有訪客當成少數幾個 IP,很快就全部被當成太頻繁,每個人一打開都是滑塊。專案裡已經整理好 Cloudflare 的網段:

   ```bash
   sudo cp nginx/cloudflare-realip.conf /etc/nginx/conf.d/
   ```

   這份網段來自 https://www.cloudflare.com/ips-v4 和 https://www.cloudflare.com/ips-v6 ,Cloudflare 很少改,建議每半年對一次(第 6 節)。只信任這些網段:別人直接連主機、自己帶 `CF-Connecting-IP` 標頭是沒用的。

   **b. Cloudflare 後台**(轉導頁網域的設定):

   | 位置 | 設定 | 為什麼 |
   |---|---|---|
   | DNS | 轉導頁網域的紀錄開啟代理(橘色雲朵) | 沒開代理就沒經過 Cloudflare,國家碼和真實 IP 都沒有 |
   | SSL/TLS → 概觀 | 加密模式選 **Full (strict)** | 選 Flexible 的話 Cloudflare 到主機這段是 HTTP,`link` 會變成 `http://` 開頭,幾項只在 HTTPS 才做的檢查也會失效。Full (strict) 需要主機上有有效憑證(certbot 申請的就可以) |
   | 網路 → IP 地理位置 | 開啟(預設就是開的) | 判斷程式靠它給的國家碼 `CF-IPCountry` 比對「IP 國家 vs 瀏覽器時區」 |
   | 速度 → 最佳化 → Rocket Loader | 關閉 | 它會改寫頁面的 JavaScript,可能干擾轉頁頁面的偵測 |

5. 檢查並套用:

   ```bash
   sudo nginx -t && sudo systemctl reload nginx
   ```

**完成的樣子**:`nginx -t` 顯示 `syntax is ok`、`test is successful`。

### 3.6 設定 log 輪替

**在做什麼**:判斷紀錄 `/opt/bot-gate/logs/error.log` 每次有人打開轉導頁都會多幾行,不會自己變小。用系統內建的 logrotate 每天換一個新檔、舊檔壓縮、留 14 天後自動刪除(記什麼、多大見 [6.1](#61-判斷紀錄log))。

新增 `/etc/logrotate.d/bot-gate`:

```
/opt/bot-gate/logs/error.log {
    su botgate botgate
    daily
    rotate 14
    compress
    delaycompress
    missingok
    notifempty
    postrotate
        [ -f /opt/bot-gate/logs/nginx.pid ] && kill -USR1 $(cat /opt/bot-gate/logs/nginx.pid)
    endscript
}
```

| 這行 | 意思 |
|---|---|
| `su botgate botgate` | 用判斷程式的帳號做輪替(log 資料夾屬於這個帳號) |
| `daily` | 每天換一次 |
| `rotate 14` | 留 14 份舊檔,更舊的自動刪除 |
| `compress`、`delaycompress` | 舊檔壓縮成 `.gz`(昨天那份先不壓,方便直接看) |
| `missingok`、`notifempty` | 檔案不在或是空的就跳過,不報錯 |
| `postrotate … kill -USR1 …` | 通知判斷程式改寫新檔(不中斷服務) |

**完成的樣子**:`sudo logrotate -d /etc/logrotate.d/bot-gate` 沒有 `error`(`-d` 只模擬,不會真的動檔案)。隔天 `ls /opt/bot-gate/logs/` 會看到 `error.log` 和 `error.log.1`。

接著做第 4 節的驗證。

---

## 4. 上線後驗證

| 檢查 | 指令 / 做法 | 預期 |
|---|---|---|
| 轉導頁打得開 | `curl -s -o /dev/null -w '%{http_code}\n' "https://go.example.com/?from=test"` | `200` |
| 會擋 AI 爬蟲 | `curl -s -o /dev/null -w '%{http_code}\n' -A "GPTBot/1.2" "https://go.example.com/?from=test"` | `403` |
| 首頁網址對 | `curl -s "https://go.example.com/?from=test" -A "Mozilla/5.0" -H "Accept-Language: zh-TW" \| grep -o '"jf":"[^"]*"'` | `"jf":"https:\/\/www.example.com\/?link=...&from=test&judge=f"`(JSON 會把 `/` 寫成 `\/`) |
| 真人走一次 | 手機和電腦各用無痕視窗開 `https://go.example.com/?from=test` | 轉頁約 1 秒後到 `https://www.example.com/?link=...&from=test` |
| 判斷紀錄 | `sudo tail -f /opt/bot-gate/logs/error.log \| grep bot_guard` | 每次訪問有 `bot_guard gate`、`bot_guard verify` 的紀錄(怎麼看見 README「看 log」) |
| 真實 IP | 用手機網路開轉導頁,看判斷紀錄的 `ip=` | 是手機的 IP(可以在手機上查「我的 IP」對照),不是 Cloudflare 的 IP(例如 `172.68.`、`162.158.` 開頭) |

也可以從本機對線上跑自動測試(會打到頻率上限,接下來 1 分鐘你這段 IP 打開轉導頁都會直接是滑塊):

```bash
python tests/test_smoke.py https://go.example.com
```

---

## 5. 停用與回復

| 想做的事 | 怎麼做 | 結果 |
|---|---|---|
| 暫時停用判斷 | `sudo systemctl stop bot-gate`(恢復:`start`) | 轉導頁直接帶人到首頁(帶原參數和 `link`,沒有 `judge`) |
| 完全拿掉轉導頁 | 轉導頁 server 裡 `include` 那行換成 `return 302 https://www.example.com/$is_args$args;`,然後 `sudo nginx -t && sudo systemctl reload nginx`、`sudo systemctl disable --now bot-gate` | 連結還能用,直接轉到首頁 |

---

## 6. 日常維護

| 要做的事 | 怎麼做 |
|---|---|
| 換首頁網址 | 改轉導頁 server 的 `$bg_target_url` → `sudo nginx -t && sudo systemctl reload nginx`(判斷程式不用動) |
| 換連結預覽卡片 | 改轉導頁 server 的 `$bg_preview_title` / `$bg_preview_desc` / `$bg_preview_image` → `sudo nginx -t && sudo systemctl reload nginx`。各平台會快取卡片,已經貼過的連結不一定馬上更新(FB 可用「分享偵錯工具」重新抓) |
| 再加一個轉導頁網域 | DNS 指到主機 → 照步驟 3.5 第 2 點再加一個 server(自己的 `server_name`、憑證、`set $bg_target_url`),同樣 `include /etc/nginx/snippets/bot-gate.conf;` → `sudo nginx -t && sudo systemctl reload nginx`;Cloudflare 照第 4 點設定。判斷程式不用動 |
| 調門檻、秒數 | 改 `/opt/bot-gate/lua/bot_guard/config.lua`(設定說明見 README「常用設定」)→ `sudo systemctl reload bot-gate` |
| 更新程式 | 專案裡改好 → `sudo cp -r sidecar/. /opt/bot-gate/` → `sudo systemctl reload bot-gate`(reload 不中斷服務,頻率計數會保留);`gate.js`、`gate.css` 改過的話,頁面引用的網址會自動換版本號,不用清 Cloudflare 快取 |
| 換金鑰 | 建議每 3 個月一次,或程式碼給了外部的人、人員交接時:`openssl rand -hex 32` 產生新的 64 碼 → 改專案裡 `config.lua` 的 `secret` → 複製到 `/opt/bot-gate/lua/bot_guard/config.lua` → `sudo systemctl reload bot-gate`(不用 restart)。換的那一刻正在轉頁中的人會被要求重新整理一次。可以在行事曆設提醒 |
| 對 Cloudflare 網段 | 每半年一次:打開 https://www.cloudflare.com/ips-v4 、ips-v6,跟 `/etc/nginx/conf.d/cloudflare-realip.conf` 比對,有新的就補上 → `sudo nginx -t && sudo systemctl reload nginx` |
| 看誤擋 | `grep bot_guard /opt/bot-gate/logs/error.log`,看 `reasons=`(怎麼看見 README「看 log」);另外看首頁收到 `judge=f` 的比例,偏高時把 `fallback_seconds` 拉長到 5–6 |

### 6.1 判斷紀錄(log)

`/opt/bot-gate/logs/error.log` 記這些:

| 內容 | 什麼時候寫 | 範例 |
|---|---|---|
| 判斷紀錄 | 每次打開轉導頁(`gate`)、瀏覽器回報(`verify`)、每次滑塊(`slider`)、滑塊失敗到上限(`judge`) | `bot_guard verify ip=1.2.3.4 score=0 reasons= ua=Mozilla/5.0 ...` |
| 啟動、重新載入 | 開機、`reload`、`restart` 時,幾十行 | `gracefully shutting down`、`signal process started` |
| 錯誤和警告 | 設定錯誤、程式出錯時 | `init_by_lua error: ...`、`首頁網址沒有設定或格式不對` |

**會多大**:判斷紀錄每行約 300–400 bytes。一般訪客一次進站寫 2 行(`gate` + `verify`),被擋的機器程式 1 行,滑塊每滑一次多 1 行,所以大約**每次進站 1 KB**:

| 每天進站次數 | 每天增加 | 設了 3.6 的輪替後,硬碟上大約佔(留 14 天、壓縮) |
|---|---|---|
| 1 萬 | 約 10 MB | 約 30 MB |
| 10 萬 | 約 100 MB | 約 300 MB |
| 100 萬 | 約 1 GB | 約 3 GB |

(壓縮後通常剩十分之一左右;實際大小看 User-Agent 長短。)

**要不要維護**:要,但只要做一次 —— 步驟 3.6 的 logrotate 設好後會每天自動輪替、自動刪除 14 天前的檔案,不用手動刪。**沒設的話檔案會一直長大,直到硬碟滿**。平常只要偶爾 `df -h` 看硬碟、`ls -lh /opt/bot-gate/logs/` 看大小。

**其他注意**:

- 紀錄裡有訪客的 IP 和瀏覽器資訊(User-Agent),屬於個人資料。留幾天要符合公司的規定,改 `rotate 14` 的數字即可。
- 想少記一點:`config.lua` 的 `log_decisions = false` 會關掉每次判斷的紀錄,只留啟動和錯誤訊息(代價是看不到誤擋原因,調門檻時再打開)。
- 既有 nginx 自己的 log(`/var/log/nginx/`)由系統原本的 logrotate 處理,不用另外設。

## 7. 常見問題

| 症狀 | 原因 / 處理 |
|---|---|
| `systemctl status bot-gate` 顯示 `config.lua 的 secret(金鑰)要設成 16 個字以上` | 金鑰空白或太短。`openssl rand -hex 32` 產生一把,改 `config.lua` 的 `secret`(步驟 3.2) |
| 轉導頁顯示「此轉導頁還沒有設定首頁網址」,log 有 `首頁網址沒有設定或格式不對` | 那個轉導頁 server 沒有 `set $bg_target_url`,或寫錯格式(要 `https://` 開頭、不能有 `?`、`#`)。改好後 `sudo nginx -t && sudo systemctl reload nginx`(步驟 3.5) |
| 轉導頁沒出現轉頁畫面,一打開就到首頁 | 判斷程式沒在跑(nginx error log 有 `connect() to 127.0.0.1:8081 failed`),這是保底行為,這段時間沒有判斷。看 `sudo systemctl status bot-gate` |
| 很多人一打開就是滑塊,log 裡大家 IP 都一樣(而且是 Cloudflare 的 IP)、reasons 有 `rate_hard` | 沒有還原真實 IP:`/etc/nginx/conf.d/cloudflare-realip.conf` 沒放、或 Cloudflare 新增了網段(步驟 3.5 第 4 點) |
| `link` 是 `http://` 開頭 | Cloudflare 的 SSL 模式是 Flexible,改成 Full (strict)(步驟 3.5 第 4 點) |
| 活動連結擴散時很多人一打開就是滑塊,log 的 reasons 有 `rate_hard`,IP 都不一樣但前三碼相同 | 行動網路很多人共用同一段 IP,調高 `config.lua` 的 `rate_gate_soft`、`rate_gate_hard` |
| `link` 的網址開頭是 `http://` | 轉導頁前面還有一層負責 HTTPS 的負載平衡器,nginx 以為是 http。把 `bot-gate.conf` 的 `X-Forwarded-Proto` 改成負載平衡器給的值 |
| RHEL / CentOS:`connect() to 127.0.0.1:8081 failed (13: Permission denied)` | SELinux 不讓 nginx 連本機 port:`sudo setsebool -P httpd_can_network_connect 1` |
| 監控工具(UptimeRobot、curl 等)檢查轉導頁一直是 403 | 監控工具本身就是程式,會被當成機器程式擋掉。改監控 `https://轉導頁網域/robots.txt`(一定回 200,而且會經過 nginx 和判斷程式),或監控時帶一般瀏覽器的 User-Agent 和 `Accept-Language` |
| 連結貼在群組沒有預覽卡片,或卡片顯示「正在前往首頁…」 | 那個平台的預覽機器人不在 `config.lua` 的 `preview_bots` 裡。看 log 裡那次的 `ua=`,把它的關鍵字(小寫)加進 `preview_bots` → `sudo systemctl reload bot-gate` |
| 想改成判斷程式掛掉時顯示錯誤頁,而不是直接轉首頁 | 刪掉 `bot-gate.conf` 裡的 `proxy_intercept_errors on;` 和 `error_page 500 502 503 504 = @bg_down;` |

---

## 8. 限制

- 首頁不做任何檢查:知道首頁網址的人可以直接打開首頁,跳過轉導頁(網址不會有 `link`)。
- `judge=f` 只是參數,拿到的人可以自己刪掉。統計時要把「沒有 `link`」和「`judge=f`」一起排除。
- 判斷程式掛掉的期間,nginx 保底帶到首頁的流量有 `link`、沒有 `judge`,在首頁看起來跟正常流量一樣;要看 nginx error log 才知道有沒有發生。
- 其他限制(擋搜尋引擎、滑塊不能用鍵盤…)見 README「限制與建議」。
