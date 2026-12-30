#!/usr/bin/env bash
# =============================================================================
# 轉導頁一鍵部署(Ubuntu 24.04,主機上已經有或還沒裝 nginx 都可以)
# =============================================================================
#
# 用法(在專案資料夾 bot-gate-site/ 裡執行):
#
#   1. 改下面「要改的設定」那幾行(至少 GATE_DOMAIN、TARGET_URL),或在指令後面用「名稱=值」帶:
#        sudo sh deploy.sh
#        sudo sh deploy.sh GATE_DOMAIN=go.example.com TARGET_URL=https://www.example.com/
#   2. 跑完最後會印出檢查結果;全部 OK 就裝好了。
#
# 會做的事(重跑也安全,重跑 = 更新程式):
#   1. 沒裝 nginx 就裝(apt 的 nginx);已經有的 nginx 不動它原本的網站
#   2. 裝 OpenResty(判斷程式用,跟 nginx 分開,只聽 127.0.0.1:SIDECAR_PORT),關掉它自帶要搶 80 port 的服務
#   3. 判斷程式複製到 /opt/bot-gate/,建 botgate 帳號,用 systemd 服務 bot-gate 跑
#      - 金鑰(config.lua 的 secret):第一次裝自動產生一把新的;重跑時沿用線上那把(不會讓正在轉頁的人失效)。
#        要換金鑰:sudo sh deploy.sh ROTATE_SECRET=1
#   4. nginx 新增轉導頁網域的設定:/etc/nginx/conf.d/bot-gate-<網域>.conf(每個網域一個檔案)
#      - 這台只開 HTTP(HTTP_PORT),不用憑證:HTTPS 由前面的 CDN 處理
#      - 前面有 CDN:填 CDN_IP_HEADER(訪客 IP 的標頭名稱),不用 CDN 的 IP 網段資料
#      - 改設定前會先備份到 /var/backups/bot-gate/,nginx -t 沒過就自動還原、不 reload
#   5. 設定 log 輪替(/etc/logrotate.d/bot-gate,每天一份、留 14 天)
#   6. 檢查:判斷程式、轉導頁、AI 爬蟲會不會被擋、首頁網址對不對
#
# HTTPS 在 CDN 設定(這支腳本不處理憑證):
#   - 訪客 → CDN 用 HTTPS;CDN → 這台用 HTTP(Cloudflare:SSL/TLS 加密模式選「彈性 Flexible」;
#     CloudFront:來源通訊協定選 HTTP only;其他 CDN:回源用 HTTP、port 跟 HTTP_PORT 一樣)
#   - CDN 設定「一律使用 HTTPS」(http 自動轉 https):這台只有 HTTP,沒辦法自己把訪客轉到 https
#   - 判斷程式靠 CDN 帶的 X-Forwarded-Proto 知道訪客用的是 https(沒帶就當成 https),
#     所以 link 是 https:// 開頭、只在 HTTPS 做的檢查照常
#   - 代價:CDN 到這台這段沒有加密(deploy.md 手動部署建議的是 CDN 到主機也走 HTTPS,這支腳本為了不用管憑證改成這樣)
#   - 沒有 CDN 時轉導頁就只有 HTTP,只適合測試;正式上線沒有 CDN 的話照 deploy.md 手動設憑證
#
# 多個轉導頁網域:每個網域各跑一次,只換 GATE_DOMAIN、TARGET_URL,判斷程式共用一個:
#   sudo sh deploy.sh GATE_DOMAIN=go1.example.com TARGET_URL=https://www.a.com/
#   sudo sh deploy.sh GATE_DOMAIN=go2.example.com TARGET_URL=https://www.b.com/
#   每個網域只多一個 /etc/nginx/conf.d/bot-gate-<網域>.conf,其他檔案共用。
#
# 萬用網域(某個網域底下所有子網域都是轉導頁):GATE_DOMAIN 寫成 *.example.com(指令裡要加單引號):
#   sudo sh deploy.sh 'GATE_DOMAIN=*.example.com' TARGET_URL=https://www.example.com/
#   - 設定檔是 /etc/nginx/conf.d/bot-gate-_.example.com.conf(* 換成 _)
#   - a.example.com、a.b.example.com 都會進轉導頁;example.com 本身不會(要的話另外部署一次 GATE_DOMAIN=example.com)
#   - 已經寫在 nginx 裡的完整網域優先:同一台已經有 www.example.com 的網站,或用 deploy.sh 另外部署了
#     go.example.com(可以轉到不同首頁),這些網域照原本的設定,不會進萬用網域的轉導頁
#   - DNS、CDN 也要設萬用紀錄(Cloudflare:新增名稱 * 的 A 紀錄、打開代理);CDN 的免費憑證通常只涵蓋
#     一層子網域(a.example.com 可以,a.b.example.com 的 HTTPS 會失敗),發出去的連結用一層的就好
#   - 首頁網域不能被萬用網域包進去(例如首頁 www.example.com 的 DNS 也指到這台),不然會一直轉回轉導頁
#   - 移除:sudo sh un_deploy.sh 'GATE_DOMAIN=*.example.com'
#
#   注意:CDN_IP_HEADER、COUNTRY_HEADER、STRIP_VIA、SIDECAR_PORT 寫進的是共用檔案,所有轉導頁網域
#   只能用同一組值(建議直接改在下面的設定區,指令只帶 GATE_DOMAIN、TARGET_URL)。
#   這台已經有其他轉導頁網域、這次的值又跟上次不一樣時,腳本會列出差異並停止(不然先前的網域會被默默改掉);
#   確定要一起改掉所有網域的設定,加 FORCE=1 再跑。上次的值記在 /etc/bot-gate/deploy.env。
#   同一時間只能跑一個 deploy.sh(第二個會直接停止)。
# 首頁網域的 nginx 設定不用改,這支腳本也不會動它。
#
# 只讓某些路徑當轉導頁(例如只有 go.example.com/ccc):GATE_PATHS 填路徑,其他路徑一律回 403:
#   sudo sh deploy.sh GATE_DOMAIN=go.example.com TARGET_URL=https://www.example.com/ GATE_PATHS=/ccc
#   - 也可以直接寫在網域後面:'GATE_DOMAIN=*.example.com/ccc'(跟 GATE_PATHS=/ccc 一樣):
#     go1.example.com/ccc、go2.example.com/ccc 都會轉頁,go1.example.com/ 和其他路徑回 403
#   - 多個路徑用空白隔開(指令裡要加引號):'GATE_PATHS=/ccc /ddd',全部轉到同一個 TARGET_URL
#   - /ccc 包含底下的路徑:/ccc、/ccc/、/ccc/abc 都是轉導頁;/cccd、/ 會回 403;路徑分大小寫
#   - 判斷程式自己要用的 /bg/、/gate-assets/、/robots.txt、/favicon.ico 一定會開著,不能拿來當 GATE_PATHS
#   - 空白(預設)= 跟以前一樣,整個網域每個路徑都是轉導頁
#   - 每個轉導頁網域各自設定;萬用網域設了的話,底下每個子網域都只有這些路徑是轉導頁
#
# 轉頁畫面風格(同一台的多個轉導頁網域各用各的):GATE_STYLE 填風格名稱:
#   sudo sh deploy.sh GATE_DOMAIN=go.example.com TARGET_URL=https://www.example.com/ GATE_STYLE=ai
#   - 空白(預設)= sidecar/html/gate.html + gate-assets/gate.css(原始版)
#   - ai = sidecar/html/gate-ai.html + gate-assets/gate-ai.css(白灰長板),oh = gate-oh.html + gate-oh.css(黑底橘色),gi = gate-gi.html + gate-gi.css(藍白卡片)
#   - 要新增風格就照這個檔名多放一組(名稱只能小寫英數字)
#   - 每個轉導頁網域各自設定,寫進該網域的 /etc/nginx/conf.d/bot-gate-<網域>.conf($bg_style)
#   - 判斷程式是共用的,重跑 deploy.sh 會更新所有網域用的頁面檔案;之前用舊版 deploy.sh 部署、
#     設定檔裡沒有 $bg_style 的網域會用 gate.html,要換風格就用那個網域的設定加 GATE_STYLE 重跑一次
#
# 首頁用隨機子網域(避開首頁的 CDN 快取,讓訪客一定看到最新的首頁):TARGET_URL 網域最前面寫 *.:
#   sudo sh deploy.sh GATE_DOMAIN=go.example.com 'TARGET_URL=https://*.home.com/'
#   - 每次轉去首頁時,瀏覽器把 * 換成 6 碼隨機小寫英數:https://k3x9qa.home.com/?link=…
#   - 首頁那邊要先準備好(這支腳本不會動首頁):DNS 萬用紀錄 *.home.com、CDN 接受 *.home.com、
#     憑證涵蓋 *.home.com、首頁 nginx 的 server_name 有 *.home.com
#   - 每個訪客的網域都不一樣:CDN 快取不到首頁和它用到的圖片 / JS(全部回源),首頁的 cookie、
#     localStorage 也不會跨次保留(除非首頁把 cookie 設在 .home.com)
#   - * 只能在網域最前面、後面至少兩層網域(*.com 不行)
#
# 換首頁網址 / 換 CDN / 改 GATE_PATHS / 改 GATE_STYLE:改設定後重跑一次。
# 預覽卡片標題等選用設定:直接改 /etc/nginx/conf.d/bot-gate-<網域>.conf 裡的 $bg_preview_*,
#   但重跑 deploy.sh 會覆寫這個檔案,改了的話之後重跑前要先抄下來。
#
# 換判斷程式的 port(SIDECAR_PORT;只有「這台已經部署過、要從舊 port 換到新 port」才照這個做,新主機直接部署就好):
#   1. 先確認新 port 沒有別的程式在用(沒有輸出 = 空的):
#        sudo ss -ltnp | grep ':5088 '
#   2. 這台每個轉導頁網域用的部署腳本,SIDECAR_PORT 都改成同一個新 port(例如 deploy_ai.sh、deploy_oh.sh 都改)
#   3. 第一個網域加 FORCE=1 重跑,其他網域照常重跑:
#        sudo sh deploy_ai.sh FORCE=1
#        sudo sh deploy_oh.sh
#      - 為什麼要 FORCE=1:port 是所有網域共用的,這台還有其他網域、port 又跟上次部署的不一樣時,腳本會停下來
#        (避免默默改到其他網域);FORCE=1 = 確定所有網域一起換
#      - 第一個跑完,判斷程式和 nginx 就已經換到新 port(所有網域一起生效);其他網域重跑是確認沒問題、記錄一致
#      - 切換那幾秒(判斷程式換好、nginx 還沒 reload)訪客會不經判斷直接到首頁,挑流量少的時候換
#   - 也可以先用 un_deploy.sh 把所有網域移除再重新部署,這樣不用 FORCE=1;但金鑰會重新產生,
#     而且移除到裝好之間轉導頁網域會連到 nginx 預設網站(不會轉首頁),停機時間比較長
#
# 移除某個轉導頁網域:
#   sudo rm /etc/nginx/conf.d/bot-gate-<網域>.conf && sudo nginx -t && sudo systemctl reload nginx
# 整個停用判斷程式(轉導頁會直接帶人去首頁):sudo systemctl disable --now bot-gate
#
# 詳細原理、各家 CDN 的後台設定、常見問題見 deploy.md、README.md(這支腳本照 deploy.md 的步驟自動化)。
# =============================================================================

# ---------------------------- 要改的設定 ----------------------------
# gi 的正式網域 / 首頁網址尚未定,以下為範例,部署前改成真的
GATE_DOMAIN="go.gi.example.com"    # 轉導頁網域(發出去的連結用這個),DNS 要指到這台;可以寫 *.example.com(見上面「萬用網域」)
TARGET_URL="https://www.gi.example.com/gi" # 判斷完要轉去的首頁:http(s):// 開頭,可以有路徑,不能有 ? 或 #;網域可以寫 *.home.com(見上面「隨機子網域」)
HTTP_PORT=80                          # nginx 對外的 HTTP port(CDN 回源連這個 port)
# 只讓這些路徑當轉導頁,其他路徑回 403(空白分隔,例:"/ccc" 或 "/ccc /ddd");空白 = 整個網域都是轉導頁
GATE_PATHS="/gi"                         # 也可以寫在網域後面:GATE_DOMAIN="*.example.com/ccc"
# 轉頁畫面風格:空白 = gate.html(原始版);ai、oh、gi = gate-ai.html、gate-oh.html、gate-gi.html(sidecar/html/gate-<名稱>.html + gate-assets/gate-<名稱>.css)
GATE_STYLE="gi"

# 轉導頁前面有 CDN 時填訪客 IP 的標頭,沒有 CDN 留空白(沒有 CDN 時千萬不要亂填,不然訪客可以自己帶標頭假造 IP):
#   Cloudflare: CF-Connecting-IP   Akamai: True-Client-IP   CloudFront、Fastly、其他: X-Forwarded-For
CDN_IP_HEADER=""
# 國家碼標頭(選用),空白 = 用 config.lua 的預設(Cloudflare 的 CF-IPCountry,沒有這個標頭時自動跳過這項檢查)
#   例:CloudFront 填 CloudFront-Viewer-Country
COUNTRY_HEADER=""
# CDN 會在請求加 Via 標頭(例如 CloudFront)時設 1,不然每個訪客都 +15 分(見 deploy.md 3.5 第 4 點 c)
STRIP_VIA=0

SIDECAR_PORT=5088                    # 判斷程式只聽本機的這個 port,跟別的程式衝突才要改;已經部署過要換 port 見上面「換判斷程式的 port」
# --------------------------------------------------------------------

# 用 sh 執行時(Ubuntu 的 sh 是 dash)改用 bash 重跑:下面用到 bash 的語法
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -euo pipefail

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[32mOK\033[0m  %s\n' "$*"; }
warn() { printf '    \033[33m注意\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m失敗:%s\033[0m\n' "$*" >&2; exit 1; }

# 指令後面帶的「名稱=值」覆蓋上面的設定。只接受認得的名稱,避免打錯字卻以為有設到
ROTATE_SECRET=0
FORCE=0
for arg in "$@"; do
    case "$arg" in
        GATE_DOMAIN=*|TARGET_URL=*|HTTP_PORT=*|GATE_PATHS=*|GATE_STYLE=*|CDN_IP_HEADER=*|COUNTRY_HEADER=*|STRIP_VIA=*|SIDECAR_PORT=*|ROTATE_SECRET=*|FORCE=*)
            printf -v "${arg%%=*}" '%s' "${arg#*=}" ;;
        -h|--help) sed -n '2,/^# -* 要改的設定 -*$/p' "$0" | sed '$d'; exit 0 ;;
        *) die "看不懂的參數:$arg(格式是 名稱=值,可用的名稱見檔案開頭的設定)" ;;
    esac
done

# 要 root:用一般帳號跑時自動加 sudo 重跑(參數原樣帶過去)
if [ "$(id -u)" -ne 0 ]; then exec sudo bash "$0" "$@"; fi

# 同一時間只跑一個:兩個同時跑會互相蓋掉共用檔案和備份,nginx -t 失敗時也可能還原到對方的檔案
mkdir -p /run/lock
exec 9>/run/lock/bot-gate-deploy.lock
flock -n 9 || die "另一個 deploy.sh 正在執行,等它跑完再試"

# 網域不分大小寫(nginx 也不分):統一用小寫,不然 GO.example.com 和 go.example.com 會變成兩個設定檔搶同一個網域
# 網域後面直接接路徑(*.example.com/ccc)= GATE_DOMAIN=*.example.com 加 GATE_PATHS=/ccc
if [[ "$GATE_DOMAIN" == */* ]]; then
    GATE_PATHS="/${GATE_DOMAIN#*/} $GATE_PATHS"
    GATE_DOMAIN=${GATE_DOMAIN%%/*}
fi
GATE_DOMAIN=${GATE_DOMAIN,,}                       # 路徑分大小寫,所以拆開後才把網域轉小寫
SRC="$(cd "$(dirname "$0")" && pwd)"
APP=/opt/bot-gate
# 檔名只留英數字 . -,其他換成 _:萬用網域 *.example.com → _.example.com(正常網域不會有 _,不會撞名)
SAFE_DOMAIN="${GATE_DOMAIN//[^A-Za-z0-9.-]/_}"
WILDCARD=0; [[ "$GATE_DOMAIN" == '*.'* ]] && WILDCARD=1
# 部署完檢查用的網域:萬用網域沒辦法直接連,挑一個子網域代表(不能是 nginx 裡已經有完整設定的名稱)
CHECK_HOST=$GATE_DOMAIN; [ $WILDCARD = 0 ] || CHECK_HOST="bg-deploy-check${GATE_DOMAIN#\*}"
SITE_CONF="/etc/nginx/conf.d/bot-gate-${SAFE_DOMAIN}.conf"
BACKUP_DIR="/var/backups/bot-gate/$(date +%Y%m%d-%H%M%S)-$$"   # 加 PID:同一秒跑兩次也不會共用同一個備份資料夾
STATE_FILE=/etc/bot-gate/deploy.env     # 上次成功部署用的共用設定,給下一次比對
# 專案裡附的示範金鑰:看到它就代表還沒換,要自動產生一把新的
DEMO_SECRET="1110d5758add45764f4bc724e9eb4b2391144e03920ac449e97ef85ff804e4fc"

# =============================================================================
say "0. 檢查設定"
# =============================================================================
[ -f "$SRC/sidecar/conf/nginx.conf" ] && [ -f "$SRC/nginx/bot-gate.conf" ] \
    || die "找不到專案檔案。deploy.sh 要放在 bot-gate-site/ 資料夾裡執行"

if [ -r /etc/os-release ]; then
    . /etc/os-release
    [ "${ID:-}" = "ubuntu" ] || die "這支腳本只支援 Ubuntu(偵測到 ${PRETTY_NAME:-未知});其他系統照 deploy.md 手動裝"
    [ "${VERSION_ID:-}" = "24.04" ] || warn "以 Ubuntu 24.04 為主,目前是 ${PRETTY_NAME},大致可用但沒測過"
fi

[ "$GATE_DOMAIN" != "go.example.com" ] || die "請先把 GATE_DOMAIN 改成你們的轉導頁網域"
# 一般網域,或萬用網域 *.<至少兩層的網域>(*.com 這種會包到別人的網域,不接受)
[[ "$GATE_DOMAIN" =~ ^(\*\.[a-z0-9][a-z0-9-]*\.)?[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] \
    || die "GATE_DOMAIN 格式不對:$GATE_DOMAIN(萬用網域只能寫成 *.example.com,* 只能在最前面)"
[ "$TARGET_URL" != "https://www.example.com/" ] || die "請先把 TARGET_URL 改成你們的首頁網址"
# 首頁網址會寫進 nginx 設定的 set 指令和保底頁的 JS 字串,所以擋掉空白、引號、錢字號、反斜線、分號
url_re='^https?://[^]?#[:space:]"'"'"'$\;{}[]+$'
[[ "$TARGET_URL" =~ $url_re ]] \
    || die "TARGET_URL 格式不對:要 http:// 或 https:// 開頭,不能有 ? # 空白 引號 \$ \\ ; { }"
# 隨機子網域:* 只能在網域最前面(判斷程式也只接受這樣,其他位置瀏覽器不會換),後面至少兩層網域
if [[ "$TARGET_URL" == *"*"* ]]; then
    [[ "$TARGET_URL" =~ ^https?://\*\.[A-Za-z0-9-]+\.[A-Za-z0-9.-]+(:[0-9]+)?(/[^*]*)?$ ]] \
        || die "TARGET_URL 的 * 只能寫在網域最前面、後面至少兩層網域,例如 https://*.home.com/"
    home_base=${TARGET_URL#*://\*.}; home_base=${home_base%%/*}; home_base=${home_base%:*}
    warn "首頁 $TARGET_URL 用隨機子網域:首頁的 DNS 萬用紀錄、CDN、憑證、nginx server_name 都要涵蓋 *.$home_base(這支腳本不會檢查)"
fi
# 首頁在轉導頁網域上:轉導頁網域的每個路徑都是轉導頁,判斷完又會轉回轉導頁,一直繞圈
target_host=${TARGET_URL#*://}; target_host=${target_host%%/*}; target_host=${target_host%:*}; target_host=${target_host,,}
if [ "$target_host" = "$GATE_DOMAIN" ]; then
    die "首頁 $TARGET_URL 跟轉導頁是同一個網域,會一直轉回轉導頁。首頁要用別的網域"
elif [ $WILDCARD = 1 ] && [[ "$target_host" == *"${GATE_DOMAIN#\*}" ]]; then
    # 首頁是萬用網域底下的子網域:要看 DNS / nginx 有沒有另外指定,這裡判斷不了,只提醒
    warn "首頁 $target_host 在萬用網域 $GATE_DOMAIN 底下:首頁網域的 DNS 要另外設(不能走萬用紀錄指到這台),
         或這台 nginx 裡已經有 $target_host 的網站,不然會一直轉回轉導頁"
fi
# GATE_PATHS:每個路徑 / 開頭、只能有英數字和 . _ ~ - /,結尾不加 /。
# 會組成 nginx 的正規表示式,所以字元要限制得嚴;判斷程式自己的路徑不能拿來用(那些一定要開著)
GATE_PATHS_RE=""
CHECK_PATH=/                                       # 部署後檢查用的路徑
read -ra gate_paths <<<"$GATE_PATHS"               # 用 read 拆:不用 for … in $GATE_PATHS,免得 * 之類被展開成檔名
if [ ${#gate_paths[@]} -gt 0 ]; then
    alts=()
    for gp in "${gate_paths[@]}"; do
        [[ "$gp" =~ ^(/[A-Za-z0-9._~-]+)+$ ]] \
            || die "GATE_PATHS 的「$gp」格式不對:要 / 開頭、結尾不加 /,只能有英數字和 . _ ~ - /(例:/ccc、/ccc/abc)"
        case "$gp" in
            /bg|/bg/*|/gate-assets|/gate-assets/*|/robots.txt|/favicon.ico)
                die "GATE_PATHS 不能用「$gp」:判斷程式自己要用這個路徑" ;;
        esac
        alts+=("${gp//./\\.}")                     # . 在正規表示式要跳脫
    done
    GATE_PATHS_RE=$(IFS='|'; echo "${alts[*]}")
    GATE_PATHS="${gate_paths[*]}"                  # 多餘的空白拿掉,顯示用
    CHECK_PATH=${gate_paths[0]}
fi
# GATE_STYLE 會拼成檔名、寫進 nginx 設定,只接受小寫英數字;兩個檔案都要在(判斷程式找不到會改用 gate.html,這裡先擋)
if [ -n "$GATE_STYLE" ]; then
    styles=$(cd "$SRC/sidecar/html" && ls gate-*.html 2>/dev/null | sed 's/^gate-//; s/\.html$//' | tr '\n' ' ' || true)
    [[ "$GATE_STYLE" =~ ^[a-z0-9]{1,32}$ ]] || die "GATE_STYLE 只能是小寫英數字:$GATE_STYLE(可用的風格:${styles:-沒有})"
    [ -f "$SRC/sidecar/html/gate-$GATE_STYLE.html" ] && [ -f "$SRC/sidecar/html/gate-assets/gate-$GATE_STYLE.css" ] \
        || die "找不到風格 $GATE_STYLE:要有 sidecar/html/gate-$GATE_STYLE.html 和 sidecar/html/gate-assets/gate-$GATE_STYLE.css(可用的風格:${styles:-沒有},空白 = gate.html)"
fi
for p in HTTP_PORT SIDECAR_PORT; do
    [[ "${!p}" =~ ^[0-9]+$ ]] && [ "${!p}" -ge 1 ] && [ "${!p}" -le 65535 ] || die "$p 不是正確的 port:${!p}"
done
[ -n "$CDN_IP_HEADER" ] || warn "沒有設 CDN_IP_HEADER(沒有 CDN):轉導頁只有 HTTP,只適合測試。正式上線要放在 CDN 後面,由 CDN 做 HTTPS"
for h in CDN_IP_HEADER COUNTRY_HEADER; do
    [ -z "${!h}" ] || [[ "${!h}" =~ ^[A-Za-z0-9-]+$ ]] || die "$h 只能是標頭名稱(英數字和 -):${!h}"
done
[[ "$STRIP_VIA" =~ ^[01]$ ]] || die "STRIP_VIA 只能是 0 或 1"
[[ "$FORCE" =~ ^[01]$ ]] || die "FORCE 只能是 0 或 1"

# 共用設定跟上次不一樣、而且這台還有其他轉導頁網域 → 停止,避免默默改到其他網域。
# 只有這次要部署的網域(或還沒有任何網域)時,改了就直接套用
SHARED_KEYS=(CDN_IP_HEADER COUNTRY_HEADER STRIP_VIA SIDECAR_PORT)
others=$(ls /etc/nginx/conf.d/bot-gate-*.conf 2>/dev/null \
         | grep -vxF -e "$SITE_CONF" -e /etc/nginx/conf.d/bot-gate-upstream.conf || true)
if [ -n "$others" ] && [ -f "$STATE_FILE" ] && [ "$FORCE" != 1 ]; then
    diffs=""
    for k in "${SHARED_KEYS[@]}"; do
        # 不用 source:只讀「名稱=值」,值照字面比對
        prev=$(sed -n "s/^$k=//p" "$STATE_FILE" | head -n1)
        [ "$prev" = "${!k}" ] || diffs+="      $k:上次=${prev:-(空白)},這次=${!k:-(空白)}"$'\n'
    done
    [ -z "$diffs" ] || die "這次的共用設定跟上次不一樣,會一起改到這台其他的轉導頁網域:
${diffs}    其他轉導頁網域的設定檔:
$(sed 's/^/      /' <<<"$others")
    - 只是要部署 / 更新這個網域:改成跟上次一樣的值再跑
    - 確定所有轉導頁網域都要換成這次的值:加 FORCE=1 再跑"
fi

# 同一個網域已經在別的 nginx 設定檔裡,兩個 server 會搶同一個網域(nginx 只會用其中一個)
if [ -d /etc/nginx ]; then
    # 網域放進正規表示式:. 和 * 都要跳脫
    dom_re=${GATE_DOMAIN//./\\.}; dom_re=${dom_re//\*/\\*}
    # server_name 可能跟 server { 寫在同一行,所以不限定在行首;網域不分大小寫
    dup=$(grep -RliE "(^|[[:space:];{])server_name[^;]*[[:space:]]${dom_re}([[:space:]]|;)" \
            /etc/nginx/conf.d /etc/nginx/sites-enabled 2>/dev/null | grep -vxF "$SITE_CONF" || true)
    [ -z "$dup" ] || die "網域 $GATE_DOMAIN 已經寫在其他 nginx 設定裡:$dup
    轉導頁網域只能給轉導頁用。確定要換掉的話,先把那個設定移走再跑一次"
    if [ $WILDCARD = 1 ]; then
        # 萬用網域底下已經有完整網域的設定:nginx 完整網域優先,那些網域不會進轉導頁。
        # 可能是故意的(首頁、另外部署的轉導頁),所以只列出來,不停止
        suffix_re=${dom_re#'\*'}                     # \*\.example\.com → \.example\.com
        sub=$(grep -RliE "(^|[[:space:];{])server_name[^;]*[[:space:]][a-z0-9-]+(\.[a-z0-9-]+)*${suffix_re}([[:space:]]|;)" \
                /etc/nginx/conf.d /etc/nginx/sites-enabled 2>/dev/null | grep -vxF "$SITE_CONF" || true)
        [ -z "$sub" ] || warn "這些設定檔裡有 $GATE_DOMAIN 底下的網域,那些網域照原本的設定、不會進這個轉導頁:
$(sed 's/^/           /' <<<"$sub")"
    fi
fi

# 判斷程式的 port 被別的程式占用 → 停止(bot-gate 自己占用沒關係)。
# 要用 ss -p 看是誰在聽,不能只看 bot-gate 有沒有在跑:換 SIDECAR_PORT 時 bot-gate 在跑(聽舊 port),
# 新 port 卻可能是別的程式的;那樣 reload 綁不到新 port、判斷程式默默留在舊設定,下次重開機就起不來。
# 聽 port 的有 master 和 worker,master 就是 systemd 的 MainPID(沒在跑時是 0)
if ss -Hltn "sport = :$SIDECAR_PORT" 2>/dev/null | grep -q .; then
    gate_pid=$(systemctl show -p MainPID --value bot-gate 2>/dev/null || true)
    if [ -z "$gate_pid" ] || [ "$gate_pid" = 0 ] \
       || ! ss -Hltnp "sport = :$SIDECAR_PORT" 2>/dev/null | grep -q "pid=$gate_pid,"; then
        die "port $SIDECAR_PORT 已經被其他程式使用,換一個 SIDECAR_PORT(所有轉導頁網域要用同一個值):
$(ss -Hltnp "sport = :$SIDECAR_PORT" 2>/dev/null | sed 's/^/      /')"
    fi
fi
ok "轉導頁 $GATE_DOMAIN${GATE_PATHS:+(只有 $GATE_PATHS,其他路徑 403)} → 首頁 $TARGET_URL(HTTP port $HTTP_PORT,CDN 標頭=${CDN_IP_HEADER:-沒有 CDN},風格=${GATE_STYLE:-預設 gate.html})"
# 判斷程式共用,這次會更新所有網域用的頁面檔案:列出其他網域各用哪個風格,舊版 deploy.sh 部署的(沒有 $bg_style)會用 gate.html
for f in $others; do
    st=$(sed -n 's/^[[:space:]]*set \$bg_style \([a-z0-9]*\);.*/\1/p' "$f" | head -1)
    d=$(sed -n 's/^[[:space:]]*server_name \([^;]*\);.*/\1/p' "$f" | head -1)
    if [ -n "$st" ]; then
        ok "這台的其他轉導頁 ${d:-$f}:風格=$st"
    else
        warn "這台的其他轉導頁 ${d:-$f}:設定檔裡沒有 \$bg_style,轉頁畫面會用預設的 gate.html;要用別的風格就用那個網域的設定加 GATE_STYLE 重跑"
    fi
done

# =============================================================================
say "1. 安裝 nginx、OpenResty"
# =============================================================================
export DEBIAN_FRONTEND=noninteractive
need_pkgs=()
command -v nginx   >/dev/null || need_pkgs+=(nginx)
command -v curl    >/dev/null || need_pkgs+=(curl)
command -v openssl >/dev/null || need_pkgs+=(openssl)
command -v gpg     >/dev/null || need_pkgs+=(gnupg)
if [ ${#need_pkgs[@]} -gt 0 ]; then
    apt-get update -q
    apt-get install -y -q --no-install-recommends ca-certificates "${need_pkgs[@]}"
fi
ok "nginx $(nginx -v 2>&1 | sed 's/.*nginx\///')"

if ! command -v openresty >/dev/null; then
    arch=$(dpkg --print-architecture)
    repo="http://openresty.org/package/ubuntu"
    [ "$arch" = arm64 ] && repo="http://openresty.org/package/arm64/ubuntu"
    curl -fsSL https://openresty.org/package/pubkey.gpg | gpg --dearmor --yes -o /usr/share/keyrings/openresty.gpg
    echo "deb [arch=$arch signed-by=/usr/share/keyrings/openresty.gpg] $repo ${VERSION_CODENAME:-noble} main" \
        > /etc/apt/sources.list.d/openresty.list
    apt-get update -q
    # 套件裝完會試著啟動自帶的 openresty 服務(要搶 80 port,跟 nginx 衝突)。
    # 用 policy-rc.d 暫時禁止安裝時啟動服務,裝完就拿掉
    had_policy=0; [ -e /usr/sbin/policy-rc.d ] && had_policy=1
    if [ $had_policy = 0 ]; then
        printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d; chmod +x /usr/sbin/policy-rc.d
        trap 'rm -f /usr/sbin/policy-rc.d' EXIT
    fi
    apt-get install -y -q --no-install-recommends openresty
    if [ $had_policy = 0 ]; then rm -f /usr/sbin/policy-rc.d; trap - EXIT; fi
    # 自帶的 openresty 服務不用(判斷程式用自己的 bot-gate 服務)。
    # 只在這次剛裝時關:主機原本就有 OpenResty 的話,它的服務可能在跑別的網站,不能動
    systemctl disable --now openresty >/dev/null 2>&1 || true
    # 記下 OpenResty 是 deploy.sh 裝的:un_deploy.sh 只移除自己裝的,不動主機原本就有的
    mkdir -p /etc/bot-gate && touch /etc/bot-gate/openresty-installed-by-deploy
fi
OPENRESTY_BIN=$(command -v openresty)
ok "OpenResty $("$OPENRESTY_BIN" -v 2>&1 | sed 's/.*openresty\///')"

# =============================================================================
say "2. 安裝判斷程式到 $APP"
# =============================================================================
# 金鑰:ROTATE_SECRET=1 → 新產生;線上已經有 → 沿用;專案裡已經換過 → 用專案的;還是示範金鑰 → 新產生
# 檔案不存在(第一次裝)時回空字串,不能讓 set -e 中止
read_secret() { sed -n 's/^[[:space:]]*secret[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$1" 2>/dev/null | head -n1 || true; }
src_secret=$(read_secret "$SRC/sidecar/lua/bot_guard/config.lua")
old_secret=$(read_secret "$APP/lua/bot_guard/config.lua")
# 線上判斷程式原本的 port:nginx 設定失敗還原時,判斷程式也要換回這個 port,兩邊才接得上
old_port=$(sed -n 's/.*listen 127\.0\.0\.1:\([0-9]*\);.*/\1/p' "$APP/conf/nginx.conf" 2>/dev/null | head -n1 || true)
if [ "$ROTATE_SECRET" = 1 ]; then
    secret=$(openssl rand -hex 32); secret_note="新產生(ROTATE_SECRET=1)"
elif [[ "$old_secret" =~ ^[A-Za-z0-9]{16,}$ ]] && [ "$old_secret" != "$DEMO_SECRET" ]; then
    secret=$old_secret; secret_note="沿用線上的金鑰"
elif [[ "$src_secret" =~ ^[A-Za-z0-9]{16,}$ ]] && [ "$src_secret" != "$DEMO_SECRET" ]; then
    secret=$src_secret; secret_note="用專案 config.lua 裡的金鑰"
else
    secret=$(openssl rand -hex 32); secret_note="新產生(專案裡是示範金鑰)"
fi

id botgate >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin botgate
mkdir -p "$APP"
cp -r "$SRC/sidecar/." "$APP/"
mkdir -p "$APP/logs" "$APP/tmp"
chown -R botgate:botgate "$APP/logs" "$APP/tmp"

# 改線上那份(專案裡的不動):金鑰、port、國家碼標頭
sed -i "s/^\([[:space:]]*secret[[:space:]]*=[[:space:]]*\)\"[^\"]*\"/\1\"$secret\"/" "$APP/lua/bot_guard/config.lua"
sed -i "s/listen 127\.0\.0\.1:[0-9]*;/listen 127.0.0.1:$SIDECAR_PORT;/" "$APP/conf/nginx.conf"
if [ -n "$COUNTRY_HEADER" ]; then
    cvar="http_$(printf '%s' "$COUNTRY_HEADER" | tr 'A-Z-' 'a-z_')"
    sed -i "s/^\([[:space:]]*country_var[[:space:]]*=[[:space:]]*\)\"[^\"]*\"/\1\"$cvar\"/" "$APP/lua/bot_guard/config.lua"
fi
[ "$(read_secret "$APP/lua/bot_guard/config.lua")" = "$secret" ] || die "寫入金鑰失敗,檢查 $APP/lua/bot_guard/config.lua 的 secret 那一行"
ok "程式已放到 $APP,金鑰:$secret_note"

# systemd:服務檔裡的 openresty 路徑換成實際位置
sed "s#/usr/bin/openresty#$OPENRESTY_BIN#g" "$APP/bot-gate.service" > /etc/systemd/system/bot-gate.service
systemctl daemon-reload
# 用 botgate 帳號檢查:用 root 跑的話 nginx 可能先建出 root 擁有的暫存資料夾,服務之後寫不進去
runuser -u botgate -- "$OPENRESTY_BIN" -p "$APP/" -c conf/nginx.conf -e /dev/null -t -q || die "判斷程式的設定檢查沒過(看上面的錯誤)"
if systemctl is-active -q bot-gate; then
    # reload 不中斷服務、保留頻率計數;port 改過的話 reload 也會換成新的 port
    systemctl reload bot-gate
else
    systemctl enable --now bot-gate
fi
systemctl enable -q bot-gate
for _ in $(seq 1 20); do
    code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$SIDECAR_PORT/gate-assets/gate.css" || true)
    [ "$code" = 200 ] && break; sleep 0.5          # 等服務起來,最多 10 秒
done
[ "$code" = 200 ] || die "判斷程式沒起來:sudo systemctl status bot-gate、sudo tail $APP/logs/error.log"
ok "判斷程式(bot-gate 服務)在 127.0.0.1:$SIDECAR_PORT 運作中"

# =============================================================================
say "3. 設定 nginx"
# =============================================================================
# 改之前先備份要覆寫的檔案;nginx -t 沒過就整批還原,不影響原本的網站。
# 內容一律用 < <(...) 餵進來,不能用管線(cmd | backup_then_write):
# 管線會讓函式跑在子 shell,written 清單帶不回來,失敗時就不知道要還原哪些檔案
written=()
backup_then_write() {      # 用法:backup_then_write 目的地 < <(產生內容的指令)
    local dst=$1
    if [ -e "$dst" ]; then mkdir -p "$BACKUP_DIR$(dirname "$dst")"; cp -a "$dst" "$BACKUP_DIR$dst"; fi
    written+=("$dst")
    mkdir -p "$(dirname "$dst")"
    cat > "$dst"
}
rollback() {
    local f
    for f in "${written[@]}"; do
        if [ -e "$BACKUP_DIR$f" ]; then cp -a "$BACKUP_DIR$f" "$f"; else rm -f "$f"; fi
    done
    # 這次改了判斷程式的 port:nginx 還原成舊 port 了,判斷程式也換回去
    if [ -n "$old_port" ] && [ "$old_port" != "$SIDECAR_PORT" ]; then
        sed -i "s/listen 127\.0\.0\.1:[0-9]*;/listen 127.0.0.1:$old_port;/" "$APP/conf/nginx.conf"
        systemctl reload bot-gate || true
        warn "判斷程式也換回原本的 port $old_port"
    fi
}
nginx_apply() {
    if ! nginx -t 2>/tmp/bot-gate-nginx-t.log; then
        cat /tmp/bot-gate-nginx-t.log >&2
        rollback
        die "nginx 設定檢查沒過,已還原成原本的設定(上面是錯誤訊息)"
    fi
    if systemctl is-active -q nginx; then systemctl reload nginx; else systemctl enable --now nginx; fi
}

# http 層的 upstream 和變數預設值(所有轉導頁網域共用)
upstream_conf() {
    sed "s/server 127\.0\.0\.1:[0-9]*;/server 127.0.0.1:$SIDECAR_PORT;/" "$SRC/nginx/bot-gate-upstream.conf"
    [ -n "$CDN_IP_HEADER" ] || return 0
    cat <<'EOF'

# deploy.sh 加的:HTTPS 在 CDN 做,CDN 到這台是 HTTP($scheme 永遠是 http)。
# 改用 CDN 帶的 X-Forwarded-Proto 告訴判斷程式訪客用的是什麼;CDN 沒帶就當成 https(CDN 要設定一律使用 HTTPS)
map $http_x_forwarded_proto $bg_fwd_proto {
    ""      https;
    default $http_x_forwarded_proto;
}
EOF
}
backup_then_write /etc/nginx/conf.d/bot-gate-upstream.conf < <(upstream_conf)

# 轉導頁 server 裡 include 的片段(專案的 bot-gate.conf,依設定改幾行)
snippet_edits=()
if [ -n "$CDN_IP_HEADER" ]; then
    snippet_edits+=(-e 's/proxy_set_header X-Forwarded-Proto \$scheme;/proxy_set_header X-Forwarded-Proto $bg_fwd_proto;   # deploy.sh:HTTPS 在 CDN 做/')
fi
if [ "$STRIP_VIA" = 1 ]; then
    # 在 location / 裡加一行把 CDN 加的 Via 拿掉
    snippet_edits+=(-e 's/^\([[:space:]]*\)proxy_set_header Connection "";/&\n\1proxy_set_header Via "";   # deploy.sh STRIP_VIA=1:CDN 會加 Via/')
fi
backup_then_write /etc/nginx/snippets/bot-gate.conf < <(sed "${snippet_edits[@]:-}" "$SRC/nginx/bot-gate.conf")
if [ -n "$CDN_IP_HEADER" ]; then
    backup_then_write /etc/nginx/snippets/cdn-realip.conf \
        < <(sed "s/^real_ip_header .*;/real_ip_header $CDN_IP_HEADER;/" "$SRC/nginx/cdn-realip.conf")
fi

# 主機有 IPv6 才聽 [::],沒有的話 nginx 會啟動失敗
has_v6=0; [ -s /proc/net/if_inet6 ] && has_v6=1
gate_body() {
    cat <<EOF
    # 判斷完要轉去的首頁(重跑 deploy.sh 時用 TARGET_URL 覆寫)
    set \$bg_target_url $TARGET_URL;
    # (選用)連結預覽卡片,沒設就用 config.lua 的預設標題。注意:重跑 deploy.sh 會覆寫這個檔案
    # set \$bg_preview_title "活動名稱";
    # set \$bg_preview_desc  "活動說明";
    # set \$bg_preview_image https://www.example.com/og.jpg;
EOF
    if [ -n "$GATE_STYLE" ]; then
        echo "    set \$bg_style $GATE_STYLE;     # 轉頁畫面用 gate-$GATE_STYLE.html(deploy.sh 的 GATE_STYLE)"
    else
        echo "    # 轉頁畫面用預設的 gate.html(deploy.sh 的 GATE_STYLE 空白);換風格用 GATE_STYLE 重跑"
    fi
    [ -z "$CDN_IP_HEADER" ] || echo "    include /etc/nginx/snippets/cdn-realip.conf;    # 前面有 CDN:訪客 IP 從 $CDN_IP_HEADER 拿"
    echo "    include /etc/nginx/snippets/bot-gate.conf;"
}
site_conf() {
    echo "# 轉導頁 $GATE_DOMAIN:由 deploy.sh 在 $(date '+%Y-%m-%d %H:%M') 產生。重跑 deploy.sh 會覆寫,手動改的地方要另外記下來"
    echo "# 只開 HTTP:HTTPS 由前面的 CDN 處理(CDN 回源用 HTTP 連這個 port)"
    echo "server {"
    echo "    listen $HTTP_PORT;"
    [ $has_v6 = 0 ] || echo "    listen [::]:$HTTP_PORT;"
    echo "    server_name $GATE_DOMAIN;"
    if [ -n "$GATE_PATHS_RE" ]; then
        # 寫在 server 層的 if 只有 return,在選 location 之前就擋掉,不會碰到 nginx「if 寫在 location 裡」的問題。
        # 用 $uri(已解碼、/./ 和 // 都整理過),/ccc/../x 這種繞不過去
        cat <<EOF
    # 只有 GATE_PATHS($GATE_PATHS)和底下的路徑是轉導頁,其他回 403。
    # /bg/、/gate-assets/、/robots.txt、/favicon.ico 是判斷程式自己要用的,一定要開著
    if (\$uri !~ "^(($GATE_PATHS_RE)(/.*)?|/bg/.*|/gate-assets/.*|/robots\.txt|/favicon\.ico)\$") {
        return 403;
    }
EOF
    fi
    gate_body
    echo "}"
}
backup_then_write "$SITE_CONF" < <(site_conf)
nginx_apply
ok "nginx 設定:$SITE_CONF$([ -d "$BACKUP_DIR" ] && echo "(舊檔備份在 $BACKUP_DIR)")"

# 記下這次套用的共用設定,下次部署(尤其是別的網域)時比對
mkdir -p "$(dirname "$STATE_FILE")"
{
    echo "# deploy.sh 上次成功部署($(date '+%Y-%m-%d %H:%M'),網域 $GATE_DOMAIN)套用的共用設定,下次部署會拿來比對。不要手動改"
    for k in "${SHARED_KEYS[@]}"; do echo "$k=${!k}"; done
} > "$STATE_FILE"
# 備份每跑一次多一份,只留最新 30 份(資料夾名稱是時間,排序就是新舊)
# 第一次部署還沒有備份時 ls 會失敗,|| true 免得 pipefail 讓腳本在這裡中止
{ ls -1d /var/backups/bot-gate/*/ 2>/dev/null | sort | head -n -30 | xargs -r rm -rf; } || true

# =============================================================================
say "4. 設定 log 輪替"
# =============================================================================
cat > /etc/logrotate.d/bot-gate <<'EOF'
# 判斷程式的判斷紀錄:每天一份、留 14 天、壓縮(由 deploy.sh 產生,說明見 deploy.md 3.6)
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
EOF
logrotate -d /etc/logrotate.d/bot-gate >/dev/null 2>&1 || warn "logrotate 設定檢查有問題:sudo logrotate -d /etc/logrotate.d/bot-gate"
ok "/etc/logrotate.d/bot-gate"

# =============================================================================
say "5. 檢查"
# =============================================================================
# 直接連本機(--resolve),不經過 DNS / CDN,只看轉導頁本身
base="http://$CHECK_HOST"; [ "$HTTP_PORT" = 80 ] || base="$base:$HTTP_PORT"
probe() { curl -s --max-time 10 --resolve "$CHECK_HOST:$HTTP_PORT:127.0.0.1" "$@"; }
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
fails=0
# 判斷程式會在只有網域的首頁網址後面補 /(https://www.a.com → https://www.a.com/),比對前照樣補
target_norm=$TARGET_URL; [[ "$TARGET_URL" =~ ^https?://[^/]+/ ]] || target_norm="$TARGET_URL/"
target_json=${target_norm//\//\\/}      # 頁面裡的 JSON 會把 / 寫成 \/
css="gate${GATE_STYLE:+-$GATE_STYLE}.css"     # 這個網域的轉頁頁面引用的 css
# systemctl reload nginx 回來時新設定不一定已經生效(新的 worker 還在起來),最多等 10 秒。
# 要等到頁面裡的首頁網址和風格都對了才算生效:只看 200 不準,舊設定或判斷程式連不上時的保底頁也是 200;
# 只看首頁網址也不準,重跑同一個網域時舊設定的首頁網址一樣,會檢查到舊設定(例如還沒換風格)
for _ in $(seq 1 20); do
    resp=$(probe -w '\n%{http_code}' -A "$UA" -H 'Accept-Language: zh-TW' -H 'Accept: text/html' "$base$CHECK_PATH?from=deploy-check" || true)
    code=${resp##*$'\n'}; body=${resp%$'\n'*}
    case "$body" in *"\"jf\":\"$target_json?"*"/gate-assets/$css?"*|*"/gate-assets/$css?"*"\"jf\":\"$target_json?"*) break ;; esac
    sleep 0.5
done
[ "$code" = 200 ] && ok "轉導頁打得開($code)" || { warn "轉導頁回 $code(預期 200)"; fails=1; }
case "$body" in
    *"\"jf\":\"$target_json?"*) ok "判斷完會轉到 $TARGET_URL" ;;
    *) warn "頁面裡找不到首頁網址 $TARGET_URL(nginx 是不是有別的設定也用了這個網域?)"; fails=1 ;;
esac
case "$body" in
    *"/gate-assets/$css?"*) ok "轉頁畫面風格:${GATE_STYLE:-預設}($css)" ;;
    *) warn "轉頁畫面沒有用 $css(sudo tail $APP/logs/error.log 看有沒有「找不到」風格的訊息)"; fails=1 ;;
esac
code=$(probe -o /dev/null -w '%{http_code}' -A "GPTBot/1.2" "$base$CHECK_PATH?from=deploy-check" || true)
[ "$code" = 403 ] && ok "AI 爬蟲會被擋(403)" || { warn "AI 爬蟲回 $code(預期 403)"; fails=1; }
if [ -n "$GATE_PATHS_RE" ]; then
    code=$(probe -o /dev/null -w '%{http_code}' -A "$UA" "$base/?from=deploy-check" || true)
    [ "$code" = 403 ] && ok "沒設定的路徑回 403(只有 $GATE_PATHS 是轉導頁)" || { warn "沒設定的路徑 / 回 $code(預期 403)"; fails=1; }
fi

echo
if [ $fails = 0 ]; then
    printf '\033[1;32m部署完成。\033[0m'
else
    printf '\033[1;33m部署完成,但有檢查沒過(見上面的「注意」)。\033[0m'
fi
if [ -n "$CDN_IP_HEADER" ]; then
    cat <<EOF

  轉導頁:  https://$CHECK_HOST$CHECK_PATH?from=test(經過 CDN)  → 首頁 $TARGET_URL
  判斷紀錄:sudo tail -f $APP/logs/error.log | grep bot_guard
  CDN 後台:HTTPS 在 CDN 做、回源用 HTTP 連這台的 $HTTP_PORT port(Cloudflare SSL 選「彈性 Flexible」)、
           一律使用 HTTPS、轉導頁不快取、允許 POST(其他項目見 deploy.md 步驟 3.5 第 4 點)
  接下來:  用手機(行動網路)和電腦的無痕視窗各開一次轉導頁,確認約 1 秒後到首頁;
           判斷紀錄那一次的 ip= 是手機的 IP(不是 CDN 的)、reasons= 是空的,
           首頁網址裡的 link= 是 https:// 開頭
EOF
else
    cat <<EOF

  轉導頁:  $base$CHECK_PATH?from=test   → 首頁 $TARGET_URL(只有 HTTP,沒有 CDN)
  判斷紀錄:sudo tail -f $APP/logs/error.log | grep bot_guard
  接下來:  用手機(行動網路)和電腦的無痕視窗各開一次轉導頁,確認約 1 秒後到首頁。
EOF
fi
if [ $WILDCARD = 1 ]; then
    echo "  萬用網域:$GATE_DOMAIN 底下任一子網域都是轉導頁(上面的 $CHECK_HOST 只是例子);DNS、CDN 要設萬用紀錄"
fi
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    echo "  防火牆: ufw 有開,確認 $HTTP_PORT port 有允許(sudo ufw status)"
fi
exit $fails
