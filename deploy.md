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
├─ html/gate-ai.html、gate-oh.html        ← 其他風格的轉頁頁面(轉導頁 server 設 $bg_style ai / oh 時用)
├─ lua/bot_guard/config.lua               ← 金鑰(secret)、門檻、秒數等設定
├─ conf/nginx.conf                        ← 判斷程式自己的 nginx 設定
├─ logs/error.log                         ← 判斷紀錄(log),要設定輪替(第 6 節)
└─ tmp/                                   ← 暫存資料夾(logs/ 和 tmp/ 要給 botgate 帳號寫)
/etc/systemd/system/bot-gate.service      ← 開機自動啟動判斷程式
/etc/nginx/conf.d/bot-gate-upstream.conf  ← 專案的 nginx/bot-gate-upstream.conf
/etc/nginx/snippets/bot-gate.conf         ← 專案的 nginx/bot-gate.conf
/etc/nginx/snippets/cdn-realip.conf      ← 專案的 nginx/cdn-realip.conf(前面有 CDN 時才放:從 CDN 標頭取訪客 IP,步驟 3.5 第 4 點)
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
- [ ] **CDN**:轉導頁網域前面有沒有 CDN、用哪一家(不一定是 Cloudflare,也可以沒有)。有 CDN 時真實 IP 和國家碼都要從 CDN 拿,只要指定標頭名稱,**不用準備 CDN 的 IP 網段資料**;設定見步驟 3.5 第 4 點(各家 CDN、沒有 CDN 都在那裡)。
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
       # (選用)轉頁畫面風格:ai = html/gate-ai.html、oh = html/gate-oh.html;沒設用 gate.html(見 README「轉頁畫面風格」)
       # set $bg_style ai;
       include /etc/nginx/snippets/cdn-realip.conf;    # 前面有 CDN 才加這行(第 4 點);沒有 CDN 就刪掉
       include /etc/nginx/snippets/bot-gate.conf;
   }
   ```

   還沒有憑證的話,先只放 `listen 80` 那個 server(把 `return 301` 那行換成 `set` 和 `include` 那兩行),再跑 `sudo certbot --nginx -d go.example.com` 讓 certbot 自動加上 HTTPS。

3. 首頁網域的 server 不用動。

4. CDN 的設定(轉導頁網域前面有 CDN 時;預設以 Cloudflare 為例,換成其他 CDN 見 c):

   不管用哪一家 CDN,轉導頁網域都要做到下面這幾件事:

   | 要做到 | 沒做到會怎樣 |
   |---|---|
   | **還原訪客的真實 IP**:nginx 從 CDN 帶的標頭取訪客 IP(一定要做;只要指定標頭名稱,不用 CDN 的 IP 網段,見 a) | nginx 看到的都是 CDN 機器的 IP,判斷程式把所有訪客當成少數幾個 IP,很快全部被當成太頻繁,每個人一打開都是滑塊 |
   | **CDN 到主機這段也走 HTTPS** | `link` 變成 `http://` 開頭,只在 HTTPS 才做的檢查(`Sec-Fetch-*`、Client Hints)失效 |
   | **轉導頁不快取**:`/gate-assets/` 以外的路徑都不快取(判斷程式回的 `Cache-Control: no-store` 要照做) | 訪客拿到別人的轉頁頁面,裡面的驗證碼只能用一次,大家都走 3 秒保底被標 `judge=f` |
   | **原樣轉給主機**:Host(訪客打的網域)、網址參數、Cookie、所有請求標頭(User-Agent、Accept-Language、Sec-Fetch-*、Sec-CH-UA 等) | Host 被換掉:瀏覽器回報的同源檢查失敗,大家都被標 `judge=f`;參數沒帶:`from=` 不見;標頭被拿掉:真人被加分、容易出滑塊;Cookie 沒帶:滑塊通過、假量紀錄都失效 |
   | **允許 POST**(`/bg/verify`、`/bg/slider`) | 瀏覽器回報送不到,大家都走保底被標 `judge=f` |
   | **不改寫頁面的 HTML / JavaScript**(JS 最佳化、延遲載入之類的功能關掉) | 轉頁頁面的偵測可能失效 |
   | (選用)**帶國家碼標頭** | 沒有的話「IP 國家 vs 瀏覽器時區」這項自動跳過,少一項檢查,其他照常 |

   **a. 還原真實 IP:不用配置 CDN 的 IP 資料(網段)**

   CDN 本來就會把訪客的 IP 放在標頭裡轉過來,nginx 只要知道「從哪個標頭拿」就好,**不用向 CDN 要 IP 網段、也不用定期更新網段清單**,CDN 後台也不用為這件事加任何設定。專案裡的 `nginx/cdn-realip.conf` 已經寫好,預設是 Cloudflare 的標頭:

   ```bash
   sudo cp nginx/cdn-realip.conf /etc/nginx/snippets/
   ```

   然後在轉導頁網域的 `server { }` 裡、`include .../bot-gate.conf;` 的**上一行**加:

   ```nginx
   include /etc/nginx/snippets/cdn-realip.conf;
   ```

   - **只能放在轉導頁的 server 裡,不要放到 `conf.d/`**:這個檔案相信任何來源帶的 IP 標頭,放在 `conf.d/` 會作用在這台 nginx 的所有網站,其他網站用 IP 做的限制(`allow` / `deny` 等)就能被假造繞過。
   - **沒有 CDN 就不要 include**:沒有 CDN 時 nginx 看到的就是訪客 IP;多 include 這行反而讓訪客可以自己帶標頭假造 IP。
   - **已知代價**(使用者決定接受,見 README「其他說明」):因為不檢查是不是真的從 CDN 來,有人繞過 CDN 直接連主機、自己帶這個標頭,就能假造 IP,「同一段 IP 太頻繁 → 滑塊」和「滑塊失敗上限」對它無效。瀏覽器偵測、計算挑戰、滑塊本身照常有效,一般訪客不受影響。
   - 換 CDN 時只要改檔案裡 `real_ip_header` 那一行(標頭名稱見 c 的表)。

   **b. Cloudflare**:

   - 還原真實 IP:照 a 放 `cdn-realip.conf`,預設就是 Cloudflare 的標頭 `CF-Connecting-IP`,不用改。
   - Cloudflare 後台(轉導頁網域的設定):

   | 位置 | 設定 | 為什麼 |
   |---|---|---|
   | DNS | 轉導頁網域的紀錄開啟代理(橘色雲朵) | 沒開代理就沒經過 Cloudflare,國家碼和真實 IP 都沒有 |
   | SSL/TLS → 概觀 | 加密模式選 **Full (strict)** | 選 Flexible 的話 Cloudflare 到主機這段是 HTTP。Full (strict) 需要主機上有有效憑證(certbot 申請的就可以) |
   | 網路 → IP 地理位置 | 開啟(預設就是開的) | 判斷程式靠它給的國家碼 `CF-IPCountry` 比對「IP 國家 vs 瀏覽器時區」(`config.lua` 的 `country_var` 預設就是這個) |
   | 速度 → 最佳化 → Rocket Loader | 關閉 | 它會改寫頁面的 JavaScript,可能干擾轉頁頁面的偵測 |
   | 快取規則 | 不要對轉導頁網域設「全部快取(Cache Everything)」 | Cloudflare 預設不快取 HTML,維持預設即可 |

   其他項目(Host、標頭、Cookie 原樣轉、允許 POST)Cloudflare 預設就符合。

   **c. 換成其他 CDN**(或沒有 CDN)時,改這三個地方:

   1. **真實 IP**:`/etc/nginx/snippets/cdn-realip.conf` 的 `real_ip_header` 改成那家的標頭(下表)。沒有 CDN 就不要 include 這個檔案。
   2. **國家碼**:改專案裡 `config.lua` 的 `country_var`,寫法是 `http_` + 標頭名稱(小寫、`-` 換成 `_`),例如標頭 `CloudFront-Viewer-Country` 寫成 `http_cloudfront_viewer_country`;改完照步驟 3.3 複製上去、`sudo systemctl reload bot-gate`。CDN 沒有國家碼就不用改(沒有這個標頭時自動跳過)。
   3. **`Via` 標頭**:有些 CDN(例如 CloudFront)會在每個請求加 `Via`,判斷程式會把它當成「經過代理」,每個訪客都 +15 分,容易出滑塊。d 的檢查看到 `proxy_headers` 時,在 `/etc/nginx/snippets/bot-gate.conf` 的 `location / { }` 裡加一行 `proxy_set_header Via "";`(代價:訪客自己經過代理的這個痕跡也看不到了)。**注意**:之後更新這個檔案時要記得再加回去。
   4. CDN 後台照上面「要做到」的表逐項設定。

   | CDN | 訪客 IP 標頭(`real_ip_header`) | 國家碼(`country_var`) | 後台要特別注意 |
   |---|---|---|---|
   | Cloudflare | `CF-Connecting-IP`(預設) | `http_cf_ipcountry`(預設) | 見 b |
   | AWS CloudFront | `X-Forwarded-For` | `http_cloudfront_viewer_country` | 預設會快取、只允許 GET / HEAD、不轉大部分標頭(User-Agent 會變成 `Amazon CloudFront`)、Host 會換成來源主機。轉導頁的行為(behavior):cache policy 選 `CachingDisabled`、origin request policy 選 `AllViewerAndCloudFrontHeaders-2022-06`(會帶 Host、Cookie、參數、所有標頭和國家碼)、允許的方法選含 POST 的那組、來源通訊協定選 HTTPS only(主機憑證要包含轉導頁網域)。會加 `Via`(第 3 點) |
   | Fastly | `X-Forwarded-For` | 沒有現成的標頭:VCL 的 `vcl_recv` 加 `set req.http.X-Country-Code = client.geo.country_code;`,`country_var` 設 `http_x_country_code` | 轉導頁路徑設成不快取(pass);來源設定不要改寫 Host |
   | Akamai | `True-Client-IP`(要在 property 開啟) | 請 Akamai 管理員用 EdgeScape 的 `country_code` 另外帶一個兩碼國碼的標頭,`country_var` 設那個標頭 | 轉導頁路徑不快取;Forward Host Header 選 Incoming Host Header |
   | 其他 CDN、負載平衡器 | 問 CDN 用哪個標頭帶訪客 IP;不知道就用 `X-Forwarded-For` | 問 CDN 有沒有國家碼標頭 | 照「要做到」的表逐項確認 |
   | 沒有 CDN | 不用設(不 include `cdn-realip.conf`) | 不用改(沒有國家碼,這項自動跳過) | HTTPS 在既有 nginx 做即可 |

   用 `X-Forwarded-For` 時,`cdn-realip.conf` 會取最後一個 IP(CDN 自己加上去的那個;前面的是訪客可以亂填的)。CDN 有多層轉送(分層快取、shielding)時最後一個可能是 CDN 自己的 IP,以 d 的檢查為準,不對就改用那家只放訪客 IP 的標頭。

   各家後台的選項名稱會改版,以上以 2026 年的介面為準;設好後以 d 的檢查結果為準。

   **d. 設好後確認**(套用第 5 點之後):手機用行動網路(不要連 Wi-Fi)開一次 `https://go.example.com/?from=test`,看判斷紀錄 `sudo grep bot_guard /opt/bot-gate/logs/error.log | tail -5` 那一次的 `bot_guard gate`:

   | 看什麼 | 正常 | 不正常時 |
   |---|---|---|
   | `ip=` | 手機的 IP(手機上查「我的 IP」對照) | 是 CDN 的 IP:還原真實 IP 沒設好(a) |
   | `reasons=` | 空的 | `proxy_headers`:CDN 加了 `Via`(c 第 3 點);`no_accept_language`、`accept_without_html`、`no_accept_encoding`、`chromium_without_sec_fetch`:CDN 沒把標頭原樣轉過來 |
   | 手機最後到的網址 | `link=https://…` 開頭、沒有 `judge=f` | `link=http://`:CDN 到主機不是 HTTPS;有 `judge=f`:看是不是被快取、沒允許 POST、或 Host 被換掉 |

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
| 真實 IP、CDN 設定 | 用手機網路開轉導頁,看判斷紀錄的 `ip=`、`reasons=`(步驟 3.5 第 4 點 d) | `ip=` 是手機的 IP(可以在手機上查「我的 IP」對照),不是 CDN 的 IP(Cloudflare 例如 `172.68.`、`162.158.` 開頭);`reasons=` 是空的 |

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
| 換首頁網址 | 改轉導頁 server 的 `$bg_target_url` → `sudo nginx -t && sudo systemctl reload nginx`(判斷程式不用動)。要避開首頁的 CDN 快取可以寫成 `https://*.example.com/`(每次轉到隨機子網域,首頁那邊要先設好萬用 DNS / 憑證,見 README「首頁用隨機子網域」) |
| 換轉頁畫面風格 | 改轉導頁 server 的 `$bg_style`(沒設 = `gate.html`)→ `sudo nginx -t && sudo systemctl reload nginx` |
| 換連結預覽卡片 | 改轉導頁 server 的 `$bg_preview_title` / `$bg_preview_desc` / `$bg_preview_image` → `sudo nginx -t && sudo systemctl reload nginx`。各平台會快取卡片,已經貼過的連結不一定馬上更新(FB 可用「分享偵錯工具」重新抓) |
| 再加一個轉導頁網域 | DNS 指到主機 → 照步驟 3.5 第 2 點再加一個 server(自己的 `server_name`、憑證、`set $bg_target_url`),同樣 `include` `cdn-realip.conf`(有 CDN 時)和 `bot-gate.conf` → `sudo nginx -t && sudo systemctl reload nginx`;CDN 照第 4 點設定。判斷程式不用動 |
| 調門檻、秒數 | 改 `/opt/bot-gate/lua/bot_guard/config.lua`(設定說明見 README「常用設定」)→ `sudo systemctl reload bot-gate` |
| 更新程式 | 專案裡改好 → `sudo cp -r sidecar/. /opt/bot-gate/` → `sudo systemctl reload bot-gate`(reload 不中斷服務,頻率計數會保留);`nginx/bot-gate.conf` 改過的話,`bot-gate-upstream.conf` 也要一起更新(新的 `$bg_*` 變數的預設值在那裡,不然 `nginx -t` 會說 unknown variable);`gate.js`、`gate.css` 改過的話,頁面引用的網址會自動換版本號,不用清 CDN 快取 |
| 換金鑰 | 建議每 3 個月一次,或程式碼給了外部的人、人員交接時:`openssl rand -hex 32` 產生新的 64 碼 → 改專案裡 `config.lua` 的 `secret` → 複製到 `/opt/bot-gate/lua/bot_guard/config.lua` → `sudo systemctl reload bot-gate`(不用 restart)。換的那一刻正在轉頁中的人會被要求重新整理一次。可以在行事曆設提醒 |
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
| 很多人一打開就是滑塊,log 裡大家 IP 都一樣(而且是 CDN 的 IP)、reasons 有 `rate_hard` | 沒有還原真實 IP:轉導頁的 server 裡沒有 `include /etc/nginx/snippets/cdn-realip.conf;`,或 `real_ip_header` 不是這家 CDN 的標頭(步驟 3.5 第 4 點) |
| `link` 是 `http://` 開頭 | CDN 到主機這段是 HTTP:Cloudflare 的 SSL 模式是 Flexible,改成 Full (strict);其他 CDN 把來源通訊協定改成 HTTPS(步驟 3.5 第 4 點) |
| 每個訪客的 reasons 都有 `proxy_headers` | CDN 在請求加了 `Via` 標頭(CloudFront 等),見步驟 3.5 第 4 點 c 第 3 點 |
| 每個訪客的 reasons 都有 `no_accept_language`、`no_accept_encoding` 之類 | CDN 沒把瀏覽器的標頭原樣轉給主機,照步驟 3.5 第 4 點的表設定(CloudFront 要用 `AllViewer…` 的 origin request policy) |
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
