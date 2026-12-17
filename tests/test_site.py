"""單一網站的設定測試(docker-compose-ai.yml、docker-compose-oh.yml 用):
檢查這個轉導頁自己的設定有沒有生效:轉頁風格、開放路徑(GATE_PATHS,其他路徑 403)、首頁網址。
判斷邏輯本身(分數、滑塊、頻率、CDN)由 docker-compose.yml 的 test_smoke.py 測,這裡不重複。
python tests/test_site.py http://127.0.0.1:8087
環境變數:
  SITE_PATHS   開放的路徑,空白分隔(跟 deploy_xx.sh 的 GATE_PATHS 一樣);空白 = 整個網域
  SITE_STYLE   轉頁風格(跟 GATE_STYLE 一樣);空白 = gate.html
  GATE_TARGET  首頁網址(nginx 的 $bg_target_url)
有任何一項失敗就回傳 exit code 1。
"""
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

BASE = (sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8087").rstrip("/")
PATHS = os.environ.get("SITE_PATHS", "").split()
STYLE = os.environ.get("SITE_STYLE", "")
TARGET = os.environ["GATE_TARGET"]
CSS = f"gate-{STYLE}.css" if STYLE else "gate.css"
HEADERS = {
    "User-Agent": ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                   "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"),
    "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
    "Accept-Language": "zh-TW,zh;q=0.9,en;q=0.8",
}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def get(path, method="GET", data=None, headers=None):
    req = urllib.request.Request(BASE + path, headers=headers or HEADERS, method=method, data=data)
    try:
        with OPENER.open(req, timeout=10) as r:
            return r.status, r.headers, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read().decode("utf-8", "replace")


def check_gate(path, frm):
    """這個路徑要給轉頁頁面:風格對、首頁對、link 是訪客點的連結原樣"""
    s, _, body = get(f"{path}?from={frm}")
    assert s == 200, f"{path} status={s}"
    m = re.search(r'href="/gate-assets/(gate[a-z0-9-]*\.css)\?v=[0-9a-f]{10}"', body)
    assert m and m.group(1) == CSS, f"{path} css={m and m.group(1)},應該是 {CSS}"
    m = re.search(r'id="bg-data"[^>]*>(.*?)</script>', body, re.S)
    assert m, f"{path} 找不到 bg-data"
    u = urllib.parse.urlparse(json.loads(m.group(1))["jf"])
    assert f"{u.scheme}://{u.netloc}{u.path}" == TARGET, f"首頁={u.scheme}://{u.netloc}{u.path},應該是 {TARGET}"
    q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
    assert q == {"from": frm, "link": f"{BASE}{path}?from={frm}", "judge": "f"}, q


results = []


def case(name):
    def wrap(fn):
        try:
            fn()
            results.append((True, name, ""))
        except AssertionError as e:
            results.append((False, name, str(e)))
        except Exception as e:  # 連線錯誤等
            results.append((False, name, f"{type(e).__name__}: {e}"))
        return fn
    return wrap


@case(f"開放的路徑給轉頁頁面,風格 {CSS}、首頁 {TARGET}")
def _():
    for i, p in enumerate(PATHS or ["/"]):
        check_gate(p, f"S{i}")
        check_gate(p + "/abc", f"T{i}")      # 底下的路徑也是轉導頁


if PATHS:
    @case("沒開放的路徑回 403(首頁 /、名稱只是開頭一樣的路徑、其他檔案)")
    def _():
        for p in ["/", PATHS[0] + "x", "/index.html", "/x" + PATHS[0]]:
            s, _, _ = get(p + "?from=N")
            assert s == 403, f"{p} status={s},應該是 403"


@case("判斷程式自己的路徑一定開著(css、js、robots.txt、/bg/)")
def _():
    for p in [f"/gate-assets/{CSS}", "/gate-assets/gate.js", "/robots.txt"]:
        s, _, _ = get(p)
        assert s == 200, f"{p} status={s}"
    # 亂送的 /bg/verify 要由判斷程式回 400,不是被 nginx 的路徑限制擋成 403
    s, _, _ = get("/bg/verify", "POST", b"{}", dict(HEADERS, **{"Content-Type": "application/json"}))
    assert s == 400, f"/bg/verify status={s},應該是 400"


fails = 0
for ok, name, msg in results:
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else f"\n     {msg}"))
    fails += 0 if ok else 1
print(f"\n{len(results) - fails}/{len(results)} 通過")
sys.exit(1 if fails else 0)
