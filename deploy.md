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
| 判斷程式 | OpenResty 跑的轉導頁程式(服務名稱 `bot-gate`),只聽本機的 `127.0.0.1:8081` |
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
        首頁 https://www.example.com/?from=Qaws1&link=…
          (首頁可以在這台,也可以在別的主機;都不用改)
```

- 既有 nginx 只多一個轉導頁網域的設定,其他網站完全不動。
- 判斷程式掛掉時,nginx 直接把人轉到首頁(帶原參數,沒有 `link`),連結不會整個打不開。

檔案放在哪裡:

```
/opt/bot-gate/                            ← 專案的 sidecar/ 整個複製過來
├─ html/gate.html                         ← 首頁網址(bg-target)
├─ lua/bot_guard/config.lua               ← 門檻、秒數等設定
├─ conf/nginx.conf                        ← 判斷程式自己的 nginx 設定
└─ logs/error.log                         ← 判斷紀錄(log)
/etc/bot-gate.env                         ← 金鑰 BOTGUARD_SECRET(只有 root 能讀)
/etc/systemd/system/bot-gate.service      ← 開機自動啟動判斷程式
/etc/nginx/conf.d/bot-gate-upstream.conf  ← 專案的 nginx/bot-gate-upstream.conf
/etc/nginx/snippets/bot-gate.conf         ← 專案的 nginx/bot-gate.conf
/etc/nginx/conf.d/go.example.com.conf     ← 新增:轉導頁網域的 server(步驟 3.5)
```

專案裡其他資料夾(`demo/`、`docker/`、`tests/`)只在本機測試用,不用上線。

---

## 2. 部署前準備

- [ ] **轉導頁網域**:DNS 已經指到這台主機。這個網域只給轉導頁用,不能放別的網站(`/bg/*`、`/gate-assets/*` 以外的每個路徑都會被當成轉導頁)。
- [ ] **HTTPS 憑證**:轉導頁網域的憑證,或準備用 certbot 自動申請(步驟 3.5)。
- [ ] **首頁網址**:確定完整網址,例如 `https://www.example.com/`。可以有路徑,不能有 `?` 或 `#`。
- [ ] **首頁不會用到 `link`、`judge` 這兩個參數名稱**(轉導頁會加上去,見 README「轉到首頁的網址長什麼樣子」)。
- [ ] **前面有沒有 CDN / 負載平衡器**(例如 Cloudflare):有的話步驟 3.5 第 4 點要設定還原真實 IP,不然所有人都是同一個 IP,很快就全部被擋。
- [ ] **本機先測過一次**:`docker compose --profile test up --build --force-recreate --abort-on-container-exit --exit-code-from test` 全部通過(見 README「測試說明」)。

---

## 3. 安裝步驟

| 步驟 | 做什麼 |
|---|---|
| [3.1](#31-安裝-openresty) | 安裝 OpenResty(跟既有 nginx 分開) |
| [3.2](#32-改首頁網址) | 在專案裡改首頁網址 |
| [3.3](#33-放檔案設定金鑰) | 複製判斷程式到 `/opt/bot-gate/`、設定金鑰 |
| [3.4](#34-啟動判斷程式) | 用 systemd 啟動判斷程式 |
| [3.5](#35-接到既有-nginx) | 既有 nginx 新增轉導頁網域 |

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

### 3.2 改首頁網址

**在做什麼**:在**專案裡**改首頁網址再部署。直接改線上的檔案,下次更新程式時會被蓋掉。

打開 `sidecar/html/gate.html`,改第 10 行:

```html
<meta name="bg-target" content="https://www.example.com/">
```

**完成的樣子**:這行不是 `http://localhost:8090/`(那是本機測試用的值)。

### 3.3 放檔案、設定金鑰

**在做什麼**:把判斷程式複製到 `/opt/bot-gate/`,建一個專用帳號來跑它,並產生一把金鑰(簽驗證碼用)。

```bash
# 程式
sudo mkdir -p /opt/bot-gate
sudo cp -r sidecar/. /opt/bot-gate/

# 用專用帳號跑,只有 logs 可以寫
sudo useradd --system --no-create-home --shell /usr/sbin/nologin botgate
sudo mkdir -p /opt/bot-gate/logs
sudo chown -R botgate:botgate /opt/bot-gate/logs

# 金鑰:沒設的話每次重啟會換一把,正在轉頁中的人要重新整理
echo "BOTGUARD_SECRET=$(openssl rand -hex 32)" | sudo tee /etc/bot-gate.env >/dev/null
sudo chmod 600 /etc/bot-gate.env
```

**完成的樣子**:`grep bg-target /opt/bot-gate/html/gate.html` 顯示正式的首頁網址。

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
grep 首頁網址 /opt/bot-gate/logs/error.log                                   # 首頁網址 https://www.example.com/
```

`bot-gate.service` 假設 OpenResty 指令在 `/usr/bin/openresty`(官方套件的位置),不同的話改 `ExecStart` 那兩行。

### 3.5 接到既有 nginx

**在做什麼**:既有 nginx 新增轉導頁網域,整個轉給判斷程式。首頁網域的設定**不用改**。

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

       # 首頁網址,跟 gate.html 的 bg-target 一樣(判斷程式掛掉時直接轉過去用)
       set $bg_target_url https://www.example.com/;
       include /etc/nginx/snippets/bot-gate.conf;
   }
   ```

   還沒有憑證的話,先只放 `listen 80` 那個 server(把 `return 301` 那行換成 `set` 和 `include` 那兩行),再跑 `sudo certbot --nginx -d go.example.com` 讓 certbot 自動加上 HTTPS。

3. 首頁網域的 server 不用動。

4. 前面有 CDN / 負載平衡器的話,要還原訪客的真實 IP(判斷程式拿的是 nginx 看到的 IP)。例如 Cloudflare:

   ```nginx
   # 放在 http 或轉導頁的 server 裡
   set_real_ip_from 173.245.48.0/20;   # Cloudflare 公布的所有網段都要列
   real_ip_header CF-Connecting-IP;
   ```

5. 檢查並套用:

   ```bash
   sudo nginx -t && sudo systemctl reload nginx
   ```

**完成的樣子**:`nginx -t` 顯示 `syntax is ok`、`test is successful`,接著做第 4 節的驗證。

---

## 4. 上線後驗證

| 檢查 | 指令 / 做法 | 預期 |
|---|---|---|
| 轉導頁打得開 | `curl -s -o /dev/null -w '%{http_code}\n' "https://go.example.com/?from=test"` | `200` |
| 會擋 AI 爬蟲 | `curl -s -o /dev/null -w '%{http_code}\n' -A "GPTBot/1.2" "https://go.example.com/?from=test"` | `403` |
| 首頁網址對 | `curl -s "https://go.example.com/?from=test" -A "Mozilla/5.0" -H "Accept-Language: zh-TW" \| grep -o '"jf":"[^"]*"'` | `"jf":"https:\/\/www.example.com\/?from=test&link=...&judge=f"`(JSON 會把 `/` 寫成 `\/`) |
| 真人走一次 | 手機和電腦各用無痕視窗開 `https://go.example.com/?from=test` | 轉頁約 1 秒後到 `https://www.example.com/?from=test&link=...` |
| 判斷紀錄 | `sudo tail -f /opt/bot-gate/logs/error.log \| grep bot_guard` | 每次訪問有 `bot_guard gate`、`bot_guard verify` 的紀錄(怎麼看見 README「看 log」) |

也可以從本機對線上跑自動測試(會打到頻率上限,你的 IP 會被擋 1 分鐘):

```bash
python tests/test_smoke.py https://go.example.com
```

---

## 5. 停用與回復

| 想做的事 | 怎麼做 | 結果 |
|---|---|---|
| 暫時停用判斷 | `sudo systemctl stop bot-gate`(恢復:`start`) | 轉導頁直接轉到首頁(帶原參數,沒有 `link`) |
| 完全拿掉轉導頁 | 轉導頁 server 裡 `include` 那行換成 `return 302 https://www.example.com/$is_args$args;`,然後 `sudo nginx -t && sudo systemctl reload nginx`、`sudo systemctl disable --now bot-gate` | 連結還能用,直接轉到首頁 |

---

## 6. 日常維護

| 要做的事 | 怎麼做 |
|---|---|
| 換首頁網址 | 專案裡改 `gate.html` 的 `bg-target` → 複製到 `/opt/bot-gate/html/` → `sudo systemctl reload bot-gate`;轉導頁 server 的 `$bg_target_url` 也改 → `sudo nginx -t && sudo systemctl reload nginx` |
| 調門檻、秒數 | 改 `/opt/bot-gate/lua/bot_guard/config.lua`(設定說明見 README「常用設定」)→ `sudo systemctl reload bot-gate` |
| 更新程式 | 專案裡改好 → `sudo cp -r sidecar/. /opt/bot-gate/` → `sudo systemctl reload bot-gate`(reload 不中斷服務,頻率計數會保留) |
| 換金鑰 | 改 `/etc/bot-gate.env` → `sudo systemctl restart bot-gate`(只影響正在轉頁中的人,要重新整理) |
| 看誤擋 | `grep bot_guard /opt/bot-gate/logs/error.log`,看 `reasons=`;另外看首頁收到 `judge=f` 的比例,偏高時把 `fallback_seconds` 拉長到 5–6 |
| log 輪替 | `/opt/bot-gate/logs/error.log` 會一直長大,加一個 logrotate 設定(見下方) |

```
# /etc/logrotate.d/bot-gate
/opt/bot-gate/logs/error.log {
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

---

## 7. 常見問題

| 症狀 | 原因 / 處理 |
|---|---|
| `systemctl status bot-gate` 顯示 `bg-target ... 要設成首頁網址` | `gate.html` 的 `<meta name="bg-target">` 不見了或格式不對(要 `https://` 開頭,不能有 `?`、`#`) |
| log 有 `首頁網址是本機位址` | `gate.html` 的 `bg-target` 還是本機測試用的 `http://localhost:8090/`,改成正式首頁再 reload(步驟 3.2) |
| 轉導頁一打開就跳到首頁、網址沒有 `link` | 判斷程式沒在跑(nginx error log 有 `connect() to 127.0.0.1:8081 failed`),這是保底行為。看 `sudo systemctl status bot-gate` |
| 很多人被 429,log 裡大家 IP 都一樣 | 前面有 CDN / 負載平衡器但沒還原真實 IP(步驟 3.5 第 4 點) |
| 活動連結擴散時有人被 429,log 裡 IP 都不一樣但前三碼相同 | 行動網路很多人共用同一段 IP,調高 `config.lua` 的 `rate_gate_soft`、`rate_gate_hard` |
| `link` 的網址開頭是 `http://` | 轉導頁前面還有一層負責 HTTPS 的負載平衡器,nginx 以為是 http。把 `bot-gate.conf` 的 `X-Forwarded-Proto` 改成負載平衡器給的值 |
| RHEL / CentOS:`connect() to 127.0.0.1:8081 failed (13: Permission denied)` | SELinux 不讓 nginx 連本機 port:`sudo setsebool -P httpd_can_network_connect 1` |
| 想改成判斷程式掛掉時顯示錯誤頁,而不是直接轉首頁 | 刪掉 `bot-gate.conf` 裡的 `proxy_intercept_errors on;` 和 `error_page 500 502 503 504 = @bg_down;` |

---

## 8. 限制

- 首頁不做任何檢查:知道首頁網址的人可以直接打開首頁,跳過轉導頁(網址不會有 `link`)。
- `judge=f` 只是參數,拿到的人可以自己刪掉。統計時要把「沒有 `link`」和「`judge=f`」一起排除。
- 判斷程式掛掉的那段時間,正在轉頁中的人會看到錯誤訊息,重新整理就會直接轉到首頁。
- 其他限制(擋搜尋引擎、滑塊不能用鍵盤…)見 README「限制與建議」。
