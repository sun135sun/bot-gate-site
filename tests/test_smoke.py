"""不用瀏覽器的冒煙測試:只用 Python 標準函式庫打轉導頁,檢查伺服器端的規則。
python tests/test_smoke.py http://127.0.0.1:8080
首頁網址從轉導頁的 <meta name="bg-target"> 讀(跟伺服器用的是同一個值)。
有任何一項失敗就回傳 exit code 1。

注意:最後一項會把轉導頁打到頻率上限(同一個 IP 區段 60 秒內會一直 429),
所以要放在最後跑;重跑前先重啟 OpenResty(docker compose 用 --force-recreate)。
"""
import json
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

BASE = (sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8080").rstrip("/")
BROWSER_UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
              "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
BROWSER_HEADERS = {
    "User-Agent": BROWSER_UA,
    "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
    "Accept-Language": "zh-TW,zh;q=0.9,en;q=0.8",
}
JSON_HEADERS = dict(BROWSER_HEADERS, **{"Content-Type": "application/json"})


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def get(path, headers=None, method="GET", data=None):
    req = urllib.request.Request(BASE + path, headers=headers or BROWSER_HEADERS,
                                 method=method, data=data)
    try:
        with OPENER.open(req, timeout=10) as r:
            return r.status, r.headers, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read().decode("utf-8", "replace")


def post_json(path, obj, headers=JSON_HEADERS):
    s, h, body = get(path, headers, "POST", json.dumps(obj).encode())
    return s, h, json.loads(body)


def gate_data(body):
    """取出轉頁 HTML 裡伺服器塞的 JSON(__BG_DATA__ 的位置)"""
    m = re.search(r'id="bg-data"[^>]*>(.*?)</script>', body, re.S)
    assert m, "轉頁 HTML 裡找不到 bg-data"
    return json.loads(m.group(1))


def split_url(url):
    """網址 → (? 前面的部分, 參數 dict)"""
    u = urllib.parse.urlparse(url)
    return f"{u.scheme}://{u.netloc}{u.path}", {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}


def read_target():
    """首頁網址:轉導頁 HTML 裡的 <meta name="bg-target">"""
    _, _, body = get("/")
    m = re.search(r'<meta\s+name="bg-target"\s+content="([^"]*)"', body)
    assert m, "轉導頁沒有 bg-target"
    return m.group(1)


TARGET = read_target()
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


@case("轉導頁:給轉頁頁面,帶 challenge 和保底用的 judge=f 網址")
def _():
    s, h, body = get("/?from=Qaws1")
    assert s == 200, f"status={s}"
    assert h["Cache-Control"] == "no-store", h["Cache-Control"]
    # 首頁看到的來源要是完整的轉導頁連結
    assert h["Referrer-Policy"] == "no-referrer-when-downgrade", h["Referrer-Policy"]
    d = gate_data(body)
    assert d.get("c") and d.get("id") and not d.get("sl"), d
    target, q = split_url(d["jf"])
    assert target == TARGET, d["jf"]
    assert q == {"from": "Qaws1", "link": BASE + "/?from=Qaws1", "judge": "f"}, q


@case("轉導頁的路徑不帶到首頁;link 是訪客點的連結原樣")
def _():
    s, _, body = get("/index.html?from=Qaws1&x=1")
    assert s == 200, f"status={s}"
    target, q = split_url(gate_data(body)["jf"])
    assert target == TARGET, gate_data(body)["jf"]
    assert q == {"from": "Qaws1", "x": "1", "link": BASE + "/index.html?from=Qaws1&x=1", "judge": "f"}, q


@case("連結上自己帶的 link、judge 不會帶到首頁參數;link 仍是原樣")
def _():
    _, _, body = get("/?from=A&judge=t&link=fake")
    _, q = split_url(gate_data(body)["jf"])
    assert q == {"from": "A", "link": BASE + "/?from=A&judge=t&link=fake", "judge": "f"}, q


@case("不會被拿去轉到別的網站(open redirect)")
def _():
    for bad in ("//evil.com/x", "/%5Cevil.com", "/@evil.com", "/%09/evil.com"):
        s, _, body = get(bad)
        assert s == 200, f"{bad} status={s}"
        target, _ = split_url(gate_data(body)["jf"])
        assert target == TARGET, f"{bad} → {gate_data(body)['jf']}"


@case("自報 AI 爬蟲(GPTBot)→ 403,不是 429")
def _():
    s, _, _ = get("/?from=Qaws1", {"User-Agent": "GPTBot/1.2"})
    assert s == 403, f"status={s}"


@case("curl 預設 UA → 403")
def _():
    s, _, _ = get("/", {"User-Agent": "curl/8.5.0"})
    assert s == 403, f"status={s}"


@case("有假量 cookie → 頁面直接給滑塊,不給 challenge")
def _():
    s, _, body = get("/?from=F1", dict(BROWSER_HEADERS, Cookie="bg_fake=1"))
    assert s == 200, f"status={s}"
    d = gate_data(body)
    assert d.get("sl", {}).get("sid") and not d.get("c"), d


@case("直接打 /bg/verify 但帶假量 cookie → 還是滑塊")
def _():
    _, _, body = get("/?from=F2")
    d = gate_data(body)
    s, _, res = post_json("/bg/verify", {"c": d["c"], "n": "0", "s": {}},
                          dict(JSON_HEADERS, Cookie="bg_fake=1"))
    assert s == 200 and res.get("action") == "slider", f"status={s} {res}"


@case("滑塊失敗到上限 → judge=f 網址;網址只用 token 裡的,不信前端傳的")
def _():
    _, _, body = get("/?from=S1")
    d = gate_data(body)
    # PoW 故意給錯 → 直接進滑塊
    s, _, res = post_json("/bg/verify", {"c": d["c"], "n": "0", "s": {}, "r": "https://evil.com/"})
    assert s == 200 and res.get("action") == "slider", f"verify status={s} {res}"
    for i in range(1, 8):
        # 故意滑錯位置
        s, _, res = post_json("/bg/slider", {"sid": res["sid"], "x": res["target"] + 0.5, "w": 300,
                                             "track": [], "r": "https://evil.com/"})
        if res.get("action") == "judge":
            break
        assert res.get("action") == "slider", f"第 {i} 次 {res}"
    assert res.get("action") == "judge" and i == 5, f"第 {i} 次 {res}"
    target, q = split_url(res["url"])
    assert target == TARGET, res["url"]
    assert q == {"from": "S1", "link": BASE + "/?from=S1", "judge": "f"}, q


@case("/bg/verify 亂送 → 400")
def _():
    s, _, _ = get("/bg/verify", JSON_HEADERS, "POST", b'{"c":"x"}')
    assert s == 400, f"status={s}"
    s, _, _ = get("/bg/verify", JSON_HEADERS, "GET")
    assert s == 400, f"GET status={s}"


@case("/bg/verify 跨站 Origin → 400")
def _():
    s, _, _ = get("/bg/verify", dict(JSON_HEADERS, Origin="https://evil.com"), "POST", b'{}')
    assert s == 400, f"status={s}"


@case("靜態檔有安全標頭;robots.txt 全擋;favicon 不算進站")
def _():
    s, h, _ = get("/gate-assets/gate.js")
    assert s == 200, f"gate.js status={s}"
    assert h["X-Content-Type-Options"] == "nosniff", h["X-Content-Type-Options"]
    assert h["Referrer-Policy"] == "no-referrer-when-downgrade", h["Referrer-Policy"]
    s, _, body = get("/robots.txt")
    assert s == 200 and "Disallow: /" in body, f"robots status={s}"
    s, _, body = get("/favicon.ico")
    assert s == 404 and "bg-data" not in body, f"favicon status={s}"


@case("頻率超限 → 429 + Retry-After(放最後)")
def _():
    last = None
    for _ in range(70):
        s, h, _ = get("/")
        last = (s, h)
        if s == 429:
            break
    s, h = last
    assert s == 429, f"打了 70 次還是 {s}"
    assert h["Retry-After"], "沒有 Retry-After"


fails = 0
for ok, name, msg in results:
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else f"\n     {msg}"))
    fails += 0 if ok else 1
print(f"\n{len(results) - fails}/{len(results)} 通過")
sys.exit(1 if fails else 0)
