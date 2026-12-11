"""不用瀏覽器的冒煙測試:只用 Python 標準函式庫打轉導頁,檢查伺服器端的規則。
python tests/test_smoke.py http://127.0.0.1:8080
環境變數 GATE_TARGET:這個轉導頁在 nginx 設的首頁($bg_target_url),預設 http://localhost:8090/。
環境變數 SECOND_GATE="第二個轉導頁網址 它的首頁"(選用):多測「不同轉導頁轉到不同首頁」。
環境變數 SECOND_STYLE="第二個轉導頁的風格名稱"(選用,要跟 SECOND_GATE 一起設):多測「不同轉導頁用不同轉頁畫面」。
環境變數 MISSING_GATE="沒設首頁的轉導頁網址"(選用):多測「沒設首頁 → 421 錯誤」。
有任何一項失敗就回傳 exit code 1。

注意:最後一項會把轉導頁打到頻率上限(同一個 IP 區段 60 秒內打開都直接是滑塊),
所以要放在最後跑;重跑前先重啟 OpenResty(docker compose 用 --force-recreate)。
"""
import json
import os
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


TARGET = os.environ.get("GATE_TARGET", "http://localhost:8090/")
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
    # 參數順序:link、原本的參數、judge
    order = [k for k, _ in urllib.parse.parse_qsl(urllib.parse.urlparse(d["jf"]).query)]
    assert order == ["link", "from", "judge"], order


@case("轉導頁的路徑不帶到首頁;link 是訪客點的連結原樣")
def _():
    s, _, body = get("/index.html?from=Qaws1&x=1")
    assert s == 200, f"status={s}"
    target, q = split_url(gate_data(body)["jf"])
    assert target == TARGET, gate_data(body)["jf"]
    assert q == {"from": "Qaws1", "x": "1", "link": BASE + "/index.html?from=Qaws1&x=1", "judge": "f"}, q


def css_of(body):
    """轉頁 HTML 引用的 css 檔名(gate.css / gate-<風格>.css)"""
    m = re.search(r'href="/gate-assets/(gate[a-z0-9-]*\.css)\?v=[0-9a-f]{10}"', body)
    assert m, "轉頁 HTML 裡找不到 css(或版本號沒換掉)"
    return m.group(1)


@case("沒設風格的轉導頁用預設的 gate.html;訪客自己帶 X-BG-Style 沒用")
def _():
    _, _, body = get("/?from=ST", dict(BROWSER_HEADERS, **{"X-BG-Style": "oh"}))
    assert css_of(body) == "gate.css", css_of(body)
    gate_data(body)


@case("訪客自己帶 X-BG-Target 偽造首頁 → 沒用,還是 nginx 設的首頁")
def _():
    _, _, body = get("/?from=SP", dict(BROWSER_HEADERS, **{"X-BG-Target": "https://evil.com/"}))
    target, _ = split_url(gate_data(body)["jf"])
    assert target == TARGET, gate_data(body)["jf"]


SECOND = os.environ.get("SECOND_GATE", "").split()
if len(SECOND) == 2:
    @case("第二個轉導頁網域轉到它自己的首頁(nginx 的 $bg_target_url)")
    def _():
        base2, target2 = SECOND
        req = urllib.request.Request(base2 + "/index.html?from=G2", headers=BROWSER_HEADERS)
        with OPENER.open(req, timeout=10) as r:
            d = gate_data(r.read().decode("utf-8"))
        target, q = split_url(d["jf"])
        assert target == target2, d["jf"]
        assert q == {"from": "G2", "link": base2 + "/index.html?from=G2", "judge": "f"}, q

    STYLE2 = os.environ.get("SECOND_STYLE")
    if STYLE2:
        @case("第二個轉導頁用它在 nginx 設的轉頁風格($bg_style),css 也拿得到")
        def _():
            base2 = SECOND[0]
            req = urllib.request.Request(base2 + "/?from=G2S", headers=BROWSER_HEADERS)
            with OPENER.open(req, timeout=10) as r:
                body = r.read().decode("utf-8")
            assert css_of(body) == f"gate-{STYLE2}.css", css_of(body)
            gate_data(body)  # 頁面資料照樣塞進去
            with OPENER.open(urllib.request.Request(base2 + f"/gate-assets/gate-{STYLE2}.css"), timeout=10) as r:
                assert r.status == 200 and "text/css" in r.headers["Content-Type"], r.headers["Content-Type"]


MISSING = os.environ.get("MISSING_GATE")
if MISSING:
    @case("轉導頁在 nginx 沒設首頁 → 421 錯誤畫面,不會轉到別的地方")
    def _():
        req = urllib.request.Request(MISSING + "/?from=M1", headers=BROWSER_HEADERS)
        try:
            with OPENER.open(req, timeout=10) as r:
                s, body = r.status, r.read().decode("utf-8")
        except urllib.error.HTTPError as e:
            s, body = e.code, e.read().decode("utf-8")
        assert s == 421 and "沒有設定首頁網址" in body and "bg-data" not in body, f"status={s}"


WILDCARD = os.environ.get("WILDCARD_GATE")
if WILDCARD:
    @case("首頁設成 http://*.home.test/:伺服器照原樣放進頁面(* 由瀏覽器轉走前換成隨機子網域)")
    def _():
        req = urllib.request.Request(WILDCARD + "/?from=W1", headers=BROWSER_HEADERS)
        with OPENER.open(req, timeout=10) as r:
            d = gate_data(r.read().decode("utf-8"))
        target, q = split_url(d["jf"])
        assert target == "http://*.home.test/", d["jf"]
        assert q == {"from": "W1", "link": WILDCARD + "/?from=W1", "judge": "f"}, q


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


@case("自報 AI 爬蟲(GPTBot)→ 403")
def _():
    s, _, _ = get("/?from=Qaws1", {"User-Agent": "GPTBot/1.2"})
    assert s == 403, f"status={s}"


@case("型號裡有 bot 的手機(Cubot)不會被當成機器程式")
def _():
    ua = "Mozilla/5.0 (Linux; Android 12; CUBOT X50) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"
    s, _, body = get("/?from=CB", dict(BROWSER_HEADERS, **{"User-Agent": ua}))
    d = gate_data(body)
    # 伺服器初評沒加分:一般難度的運算(15),不是可疑時的 17
    assert s == 200 and d.get("c") and d.get("d") == 15, f"status={s} d={d.get('d')}"


@case("連結預覽機器人 → 只有預覽標籤的小頁面,不轉頁、不含首頁網址")
def _():
    for ua in ("Twitterbot/1.0", "facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)",
               "TelegramBot (like TwitterBot)"):
        s, h, body = get("/?from=PV", {"User-Agent": ua})
        assert s == 200, f"{ua} status={s}"
        assert 'property="og:title" content="點這裡前往網站"' in body, f"{ua} 沒有預設標題"
        assert "bg-data" not in body and TARGET not in body, f"{ua} 拿到轉頁頁面或首頁網址"
        # 跟轉頁頁面同一個網址,不能讓 CDN 共用快取(不然真人會拿到這頁)
        assert (h.get("Cache-Control") or "").startswith("private"), h.get("Cache-Control")


if len(SECOND) == 2:
    @case("第二個轉導頁的預覽卡片用它在 nginx 設的標題、說明、圖片")
    def _():
        req = urllib.request.Request(SECOND[0] + "/?from=PV2", headers={"User-Agent": "Discordbot/2.0"})
        with OPENER.open(req, timeout=10) as r:
            body = r.read().decode("utf-8")
        assert 'property="og:title" content="第二個活動"' in body, body[:300]
        assert 'property="og:description" content="這是第二個轉導頁的預覽說明"' in body
        assert 'property="og:image" content="http://localhost:8091/og.png"' in body


@case("分數很高但看起來是瀏覽器 → 不擋,直接給滑塊;AI 爬蟲裝成瀏覽器還是 403")
def _():
    # python 關鍵字 +80、沒帶語系 +30 = 110,但 UA 有 Mozilla/5.0、不是 AI、不是 headless
    s, _, body = get("/?from=HS", {"User-Agent": "Mozilla/5.0 (X11; Linux x86_64) python-requests/2.31",
                                   "Accept": "text/html"})
    assert s == 200 and gate_data(body).get("sl"), f"status={s}"
    s, _, _ = get("/?from=HS2", {"User-Agent": "Mozilla/5.0 (compatible; GPTBot/1.2; +https://openai.com/gptbot)"})
    assert s == 403, f"GPTBot 裝成瀏覽器 status={s}"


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


@case("同一段 IP 的另一個瀏覽器不受別人滑錯的影響")
def _():
    # 上一項已經讓 BROWSER_UA 滑錯到上限;換一個瀏覽器(同一段 IP)第一次滑錯,要照常給新滑塊,不能直接標假量
    other = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    h = dict(BROWSER_HEADERS, **{"User-Agent": other})
    _, _, body = get("/?from=S2", h)
    d = gate_data(body)
    hj = dict(JSON_HEADERS, **{"User-Agent": other})
    _, _, res = post_json("/bg/verify", {"c": d["c"], "n": "0", "s": {}}, hj)
    assert res.get("action") == "slider", res
    _, _, res = post_json("/bg/slider", {"sid": res["sid"], "x": res["target"] + 0.5, "w": 300, "track": []}, hj)
    assert res.get("action") == "slider" and res.get("ok") is False, res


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


@case("頻率超限 → 不回 429,頁面一打開直接給滑塊(放最後)")
def _():
    d = None
    for i in range(1, 71):
        s, _, body = get("/?from=R%d" % i)
        assert s == 200, f"第 {i} 次 status={s}"
        d = gate_data(body)
        if d.get("sl"):
            break
    assert d.get("sl", {}).get("sid") and not d.get("c"), f"打了 {i} 次還沒變成直接滑塊"
    # 給滑塊的同時,保底網址照樣在(滑塊失敗到上限時用)
    assert d.get("jf"), d


def human_track(target, w=300, n=30, seed=7):
    """照 score.check_slide 的規則做一條像人手的軌跡:先加速後減速、y 抖動、間隔不規律"""
    import math, random
    rnd = random.Random(seed)
    dist, t, pts = target * w, 0, [[0, 0, 0]]
    for i in range(1, n + 1):
        t += rnd.randint(12, 24)
        pts.append([t, round(dist * (1 - math.cos(math.pi * i / n)) / 2), rnd.choice([-2, -1, 1, 2])])
    return pts


@case("頻率超限時滑塊通過 → 拿到通過 cookie,這個瀏覽器不再被強制滑塊(放最後)")
def _():
    ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    h = dict(BROWSER_HEADERS, **{"User-Agent": ua})
    _, _, body = get("/?from=P1", h)
    d = gate_data(body)
    assert d.get("sl"), f"還在頻率上限內,應該直接是滑塊:{d}"
    sl = d["sl"]
    s, hh, res = post_json("/bg/slider", {"sid": sl["sid"], "x": sl["target"], "w": 300,
                                          "track": human_track(sl["target"])}, dict(JSON_HEADERS, **{"User-Agent": ua}))
    assert res.get("ok") is True, f"像人手的滑塊沒通過:{res}"
    cookie = next((c for c in (hh.get_all("Set-Cookie") or []) if c.startswith("bg_pass=")), None)
    assert cookie and "HttpOnly" in cookie, cookie
    # 帶著通過 cookie:一般判斷(有 challenge,不是直接滑塊)
    _, _, body = get("/?from=P2", dict(h, Cookie=cookie.split(";")[0]))
    d = gate_data(body)
    assert d.get("c") and not d.get("sl"), d
    # 沒帶 cookie、或 cookie 給別的瀏覽器用:還是直接滑塊
    _, _, body = get("/?from=P3", h)
    assert gate_data(body).get("sl"), "沒帶 cookie 應該還是滑塊"
    _, _, body = get("/?from=P4", dict(BROWSER_HEADERS, Cookie=cookie.split(";")[0]))
    assert gate_data(body).get("sl"), "cookie 綁瀏覽器,換一個瀏覽器用應該無效"


CDN = os.environ.get("CDN_GATE", "").split()
if len(CDN) == 2:
    # 接在頻率超限之後:這台測試機的 IP 區段已經超限(打開直接是滑塊),
    # 換成 CDN 標頭帶的別段 IP 就不受影響 → 證明判斷程式用的是標頭裡的 IP
    import socket

    def gate_sl(base, extra):
        req = urllib.request.Request(base + "/?from=CDN", headers=dict(BROWSER_HEADERS, **extra))
        with OPENER.open(req, timeout=10) as r:
            return bool(gate_data(r.read().decode("utf-8")).get("sl"))

    @case("前面有 CDN(cdn-realip.conf):訪客 IP 從 CF-Connecting-IP 拿")
    def _():
        assert gate_sl(CDN[0], {}), "沒帶標頭應該用連線 IP(已超限 → 滑塊)"
        assert not gate_sl(CDN[0], {"CF-Connecting-IP": "198.51.100.7"}), "標頭裡的 IP 沒被採用"

    @case("前面有 CDN(X-Forwarded-For):取最後一個 IP(CDN 加的),前面訪客亂填的不算")
    def _():
        host, port = urllib.parse.urlparse(CDN[1]).netloc.split(":")
        with socket.create_connection((host, int(port)), timeout=5) as s:
            me = s.getsockname()[0]          # nginx 看到的連線 IP(已超限)
        assert not gate_sl(CDN[1], {"X-Forwarded-For": "10.1.1.1, 198.51.100.8"}), "沒取到最後一個 IP"
        assert gate_sl(CDN[1], {"X-Forwarded-For": f"198.51.100.9, {me}"}), "取到了最前面訪客亂填的 IP"


fails = 0
for ok, name, msg in results:
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else f"\n     {msg}"))
    fails += 0 if ok else 1
print(f"\n{len(results) - fails}/{len(results)} 通過")
sys.exit(1 if fails else 0)
