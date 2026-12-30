#!/usr/bin/env bash
# =============================================================================
# 移除 deploy.sh 部署的轉導頁(Ubuntu 24.04)
# =============================================================================
#
# 用法(在專案資料夾 bot-gate-site/ 裡執行):
#
#   設定區跟 deploy.sh 一模一樣,可以直接貼 deploy.sh 的設定,或在指令後面帶跟 deploy.sh 一樣的「名稱=值」:
#     sudo sh un_deploy.sh                                   # 用下面設定區的 GATE_DOMAIN
#     sudo sh un_deploy.sh GATE_DOMAIN=go.example.com        # 移除這個轉導頁網域
#     sudo sh un_deploy.sh 'GATE_DOMAIN=*.example.com'       # 移除萬用網域(要加單引號)
#     sudo sh un_deploy.sh ALL=1                             # 移除這台所有轉導頁網域和判斷程式
#   移除只看 GATE_DOMAIN,其他設定(TARGET_URL、GATE_PATHS、GATE_STYLE、CDN_IP_HEADER…)照樣接受,但不會用到
#   (GATE_PATHS 寫在網域的設定檔裡,移除網域就一起移除;只想拿掉路徑限制,改 GATE_PATHS 後重跑 deploy.sh)。
#   執行前會列出要移除的東西並要你輸入 yes;不想被問(例如寫在自動化流程裡)加 YES=1。
#
# 會移除的東西:
#   - 這個轉導頁網域的 nginx 設定 /etc/nginx/conf.d/bot-gate-<網域>.conf,然後 nginx -t、reload
#     (萬用網域 *.example.com 的檔名是 bot-gate-_.example.com.conf;只移除萬用網域那一個,
#      另外部署的子網域(例如 go.example.com)不會一起移除)
#   - 如果這是這台最後一個轉導頁網域(或 ALL=1),再移除 deploy.sh 建的其他東西:
#       nginx 共用設定  /etc/nginx/conf.d/bot-gate-upstream.conf、/etc/nginx/snippets/bot-gate.conf、
#                       /etc/nginx/snippets/cdn-realip.conf
#       判斷程式        systemd 服務 bot-gate、/opt/bot-gate/(程式、金鑰、判斷紀錄)、botgate 帳號
#       其他            /etc/logrotate.d/bot-gate、/etc/bot-gate/(deploy.sh 的紀錄)
#       OpenResty       只有當初是 deploy.sh 裝的才移除(套件、套件庫設定、金鑰);主機原本就有的不動
#     還有其他轉導頁網域時,這些都留著(其他網域還在用)
#
# 不會移除的東西:
#   - nginx 本身和其他網站的設定(nginx 只移除轉導頁的設定)
#   - 備份 /var/backups/bot-gate/:移除前會把要刪的設定和判斷紀錄另外備份一份到這裡,
#     確定不需要了再自己刪:sudo rm -rf /var/backups/bot-gate
#   - DNS、CDN 後台的設定:網域還指到這台的話,移除後訪客會看到 nginx 的預設網站,記得一起處理
#
# 移除後想再裝回來:照原本的方式跑 deploy.sh(會產生新的金鑰)。
# =============================================================================

# ---------------------------- 要改的設定 ----------------------------
# gi 的正式網域 / 首頁網址尚未定,以下為範例,移除前改成要移除的網域
GATE_DOMAIN="go.gi.example.com"    # 轉導頁網域(發出去的連結用這個),DNS 要指到這台;可以寫 *.example.com
TARGET_URL="https://www.gi.example.com/gi" # 判斷完要轉去的首頁:http(s):// 開頭,可以有路徑,不能有 ? 或 #
HTTP_PORT=80                          # nginx 對外的 HTTP port(CDN 回源連這個 port)
# 只讓這些路徑當轉導頁,其他路徑回 403(空白分隔,例:"/ccc" 或 "/ccc /ddd");空白 = 整個網域都是轉導頁
GATE_PATHS="/gi"
# 轉頁畫面風格(移除用不到,跟 deploy.sh 一樣放著方便直接貼設定)
GATE_STYLE="gi"

# 轉導頁前面有 CDN 時填訪客 IP 的標頭,沒有 CDN 留空白(沒有 CDN 時千萬不要亂填,不然訪客可以自己帶標頭假造 IP):
#   Cloudflare: CF-Connecting-IP   Akamai: True-Client-IP   CloudFront、Fastly、其他: X-Forwarded-For
CDN_IP_HEADER=""
# 國家碼標頭(選用),空白 = 用 config.lua 的預設(Cloudflare 的 CF-IPCountry,沒有這個標頭時自動跳過這項檢查)
#   例:CloudFront 填 CloudFront-Viewer-Country
COUNTRY_HEADER=""
# CDN 會在請求加 Via 標頭(例如 CloudFront)時設 1,不然每個訪客都 +15 分(見 deploy.md 3.5 第 4 點 c)
STRIP_VIA=0

SIDECAR_PORT=5088                     # 判斷程式只聽本機的這個 port,跟別的程式衝突才要改
# --------------------------------------------------------------------

# 用 sh 執行時(Ubuntu 的 sh 是 dash)改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -euo pipefail

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[32mOK\033[0m  %s\n' "$*"; }
warn() { printf '    \033[33m注意\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m失敗:%s\033[0m\n' "$*" >&2; exit 1; }

# 接受跟 deploy.sh 一樣的參數(同一行指令改個檔名就能用),另外多 ALL、YES
ALL=0
YES=0
for arg in "$@"; do
    case "$arg" in
        GATE_DOMAIN=*|TARGET_URL=*|HTTP_PORT=*|GATE_PATHS=*|GATE_STYLE=*|CDN_IP_HEADER=*|COUNTRY_HEADER=*|STRIP_VIA=*|SIDECAR_PORT=*|\
        ROTATE_SECRET=*|FORCE=*|ALL=*|YES=*)
            printf -v "${arg%%=*}" '%s' "${arg#*=}" ;;
        -h|--help) sed -n '2,/^# -* 要改的設定 -*$/p' "$0" | sed '$d'; exit 0 ;;
        *) die "看不懂的參數:$arg(格式是 名稱=值)" ;;
    esac
done
[[ "$ALL" =~ ^[01]$ ]] || die "ALL 只能是 0 或 1"
[[ "$YES" =~ ^[01]$ ]] || die "YES 只能是 0 或 1"

if [ "$(id -u)" -ne 0 ]; then exec sudo bash "$0" "$@"; fi

# 跟 deploy.sh 用同一把鎖:不能一邊部署一邊移除
mkdir -p /run/lock
exec 9>/run/lock/bot-gate-deploy.lock
flock -n 9 || die "deploy.sh 或 un_deploy.sh 正在執行,等它跑完再試"

APP=/opt/bot-gate
STATE_DIR=/etc/bot-gate
BACKUP_DIR="/var/backups/bot-gate/uninstall-$(date +%Y%m%d-%H%M%S)-$$"   # 加 PID:同一秒跑兩次也不會共用
UPSTREAM_CONF=/etc/nginx/conf.d/bot-gate-upstream.conf
SHARED_NGINX=("$UPSTREAM_CONF" /etc/nginx/snippets/bot-gate.conf /etc/nginx/snippets/cdn-realip.conf)
GATE_DOMAIN=${GATE_DOMAIN%%/*}                       # 跟 deploy.sh 一樣接受 *.example.com/ccc,移除只看網域
GATE_DOMAIN=${GATE_DOMAIN,,}                         # deploy.sh 也是用小寫存檔名
site_conf_of() { echo "/etc/nginx/conf.d/bot-gate-${1//[^A-Za-z0-9.-]/_}.conf"; }
# 這台所有 deploy.sh 建的轉導頁網域設定檔
all_sites() { ls /etc/nginx/conf.d/bot-gate-*.conf 2>/dev/null | grep -vxF "$UPSTREAM_CONF" || true; }

# =============================================================================
say "0. 確認要移除什麼"
# =============================================================================
if [ "$ALL" = 1 ]; then
    mapfile -t remove_sites < <(all_sites)
else
    [ "$GATE_DOMAIN" != "go.example.com" ] || die "請指定要移除的轉導頁網域:GATE_DOMAIN=…(或 ALL=1 全部移除)"
    # 跟 deploy.sh 一樣:一般網域,或萬用網域 *.example.com
    [[ "$GATE_DOMAIN" =~ ^(\*\.[a-z0-9][a-z0-9-]*\.)?[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] \
        || die "GATE_DOMAIN 格式不對:$GATE_DOMAIN(萬用網域寫成 *.example.com)"
    site=$(site_conf_of "$GATE_DOMAIN")
    remove_sites=()
    if [ -f "$site" ]; then
        # 只刪 deploy.sh 產生的檔案:名稱剛好一樣、但是別人手寫的設定不碰
        grep -q "由 deploy.sh" "$site" || die "$site 不是 deploy.sh 產生的,不刪(要刪請自己處理)"
        remove_sites=("$site")
    else
        warn "找不到 $site(這個網域沒有用 deploy.sh 部署,或已經移除了)"
    fi
fi
# 移除後還剩下的轉導頁網域
mapfile -t remaining < <(all_sites | grep -vxF -f <(printf '%s\n' "${remove_sites[@]:-}") || true)
remove_all=0
[ ${#remaining[@]} -eq 0 ] && remove_all=1

# 列出這次要刪的東西(只列實際存在的)
plan=()
for f in "${remove_sites[@]:-}"; do [ -n "$f" ] && plan+=("nginx 設定  $f"); done
if [ $remove_all = 1 ]; then
    for f in "${SHARED_NGINX[@]}"; do [ -e "$f" ] && plan+=("nginx 設定  $f"); done
    { systemctl cat bot-gate >/dev/null 2>&1 || [ -e /etc/systemd/system/bot-gate.service ]; } && plan+=("服務        bot-gate(停止並移除)")
    [ -d "$APP" ] && plan+=("判斷程式    $APP/(含金鑰、判斷紀錄;判斷紀錄會先備份)")
    id botgate >/dev/null 2>&1 && plan+=("帳號        botgate")
    [ -e /etc/logrotate.d/bot-gate ] && plan+=("log 輪替    /etc/logrotate.d/bot-gate")
    if [ -e "$STATE_DIR/openresty-installed-by-deploy" ]; then
        plan+=("OpenResty   套件 openresty 和它的套件庫設定(當初是 deploy.sh 裝的)")
    fi
    [ -d "$STATE_DIR" ] && plan+=("紀錄        $STATE_DIR/")
fi
[ ${#plan[@]} -gt 0 ] || { ok "沒有要移除的東西"; exit 0; }

echo "    這次會移除:"
printf '      - %s\n' "${plan[@]}"
if [ $remove_all = 0 ]; then
    echo "    這台還有其他轉導頁網域,判斷程式和共用設定會留著:"
    printf '      %s\n' "${remaining[@]}"
fi
if [ -n "$(command -v openresty || true)" ] && [ $remove_all = 1 ] && [ ! -e "$STATE_DIR/openresty-installed-by-deploy" ]; then
    echo "    OpenResty 不是 deploy.sh 裝的(或是舊版 deploy.sh 裝的),不移除;確定不需要的話:sudo apt-get remove openresty"
fi
echo "    移除的設定和判斷紀錄會先備份到 $BACKUP_DIR"

if [ "$YES" != 1 ]; then
    [ -t 0 ] || die "要確認才能移除:在終端機執行並輸入 yes,或加 YES=1"
    read -r -p "    確定要移除嗎?輸入 yes 繼續:" answer
    [ "$answer" = yes ] || die "已取消,沒有移除任何東西"
fi

backup() {                  # 用法:backup 檔案或資料夾…(不存在的略過)
    local f
    for f in "$@"; do
        [ -e "$f" ] || continue
        mkdir -p "$BACKUP_DIR$(dirname "$f")"
        cp -a "$f" "$BACKUP_DIR$f"
    done
}

# =============================================================================
say "1. 移除 nginx 設定"
# =============================================================================
nginx_files=("${remove_sites[@]:-}")
[ $remove_all = 0 ] || nginx_files+=("${SHARED_NGINX[@]}")
removed_nginx=()
for f in "${nginx_files[@]}"; do
    [ -n "$f" ] && [ -e "$f" ] || continue
    backup "$f"; rm -f "$f"; removed_nginx+=("$f")
done
if [ ${#removed_nginx[@]} -gt 0 ] && command -v nginx >/dev/null; then
    if ! nginx -t 2>/tmp/bot-gate-nginx-t.log; then
        # 還有別的設定在用這些檔案(例如手動照 deploy.md 加的 include):放回去,不 reload
        cat /tmp/bot-gate-nginx-t.log >&2
        for f in "${removed_nginx[@]}"; do cp -a "$BACKUP_DIR$f" "$f"; done
        die "移除後 nginx 設定檢查沒過(上面是錯誤訊息),已經把檔案放回去、沒有 reload。
    常見原因:其他 nginx 設定還 include 了這些檔案,先把那些 include 拿掉再跑一次"
    fi
    if systemctl is-active -q nginx; then systemctl reload nginx; fi
    for f in "${removed_nginx[@]}"; do ok "已移除 $f"; done
else
    ok "沒有要移除的 nginx 設定"
fi

if [ $remove_all = 0 ]; then
    echo
    printf '\033[1;32m移除完成。\033[0m 判斷程式和共用設定還在服務其他轉導頁網域。\n'
    exit 0
fi

# =============================================================================
say "2. 移除判斷程式"
# =============================================================================
if systemctl cat bot-gate >/dev/null 2>&1 || [ -e /etc/systemd/system/bot-gate.service ]; then
    systemctl disable --now bot-gate >/dev/null 2>&1 || true
    backup /etc/systemd/system/bot-gate.service
    rm -f /etc/systemd/system/bot-gate.service
    systemctl daemon-reload
    systemctl reset-failed bot-gate >/dev/null 2>&1 || true
    ok "已停止並移除服務 bot-gate"
fi
if [ -d "$APP" ]; then
    # 判斷紀錄(個資,但可能還要查)和設定(含金鑰)先備份;程式本身專案裡就有,不用備份
    backup "$APP/logs" "$APP/lua/bot_guard/config.lua" "$APP/conf/nginx.conf"
    rm -rf "$APP"
    ok "已移除 $APP(判斷紀錄和設定備份在 $BACKUP_DIR$APP)"
fi
if id botgate >/dev/null 2>&1; then
    userdel botgate >/dev/null 2>&1 || warn "botgate 帳號刪不掉(可能還有程式用這個帳號在跑):sudo userdel botgate"
    id botgate >/dev/null 2>&1 || ok "已移除帳號 botgate"
fi
if [ -e /etc/logrotate.d/bot-gate ]; then
    backup /etc/logrotate.d/bot-gate
    rm -f /etc/logrotate.d/bot-gate
    ok "已移除 /etc/logrotate.d/bot-gate"
fi

# =============================================================================
say "3. 移除 OpenResty(只移除 deploy.sh 裝的)"
# =============================================================================
if [ -e "$STATE_DIR/openresty-installed-by-deploy" ]; then
    export DEBIAN_FRONTEND=noninteractive
    # remove 不 purge:套件自己的設定檔留著,之後再裝不用重設;--auto-remove 一起移除只為它裝的相依套件
    apt-get remove -y -q --auto-remove openresty >/dev/null || warn "移除 openresty 套件失敗,可以自己執行:sudo apt-get remove openresty"
    rm -f /etc/apt/sources.list.d/openresty.list /usr/share/keyrings/openresty.gpg
    ok "已移除 OpenResty 和它的套件庫設定"
else
    ok "OpenResty 不是 deploy.sh 裝的,不動"
fi

# =============================================================================
say "4. 移除 deploy.sh 的紀錄"
# =============================================================================
if [ -d "$STATE_DIR" ]; then
    backup "$STATE_DIR"
    rm -rf "$STATE_DIR"
    ok "已移除 $STATE_DIR"
fi

echo
printf '\033[1;32m移除完成。\033[0m\n'
cat <<EOF
  nginx 本身和其他網站沒有動。
  備份在 $BACKUP_DIR,確定不需要了:sudo rm -rf /var/backups/bot-gate
  網域的 DNS、CDN 設定記得一起處理(還指到這台的話,訪客會看到 nginx 的預設網站)。
EOF
