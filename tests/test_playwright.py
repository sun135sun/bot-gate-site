"""用 Playwright(真的 Chromium)打轉導頁:
1. 自動化瀏覽器不會被自動轉走:無頭模式被 403,有頭模式停在滑塊
2. 3 秒內沒判定完 → 轉到「首頁 + link + judge=f」,並寫入假量 cookie;首頁收到的來源(Referer)是轉導頁連結
3. 有假量 cookie 再來 → 一打開就是滑塊,不跑偵測
4. 像人手的拖曳(y 抖動、先加速後減速、間隔不規律)→ 滑塊通過,清掉假量 cookie,轉到「首頁 + link」
5. 預先載入(prerender)時不偵測、3 秒保底不跑,真的顯示後才開始
6. 送出判斷(/bg/verify)連線失敗 → 不卡在錯誤畫面,照 3 秒保底轉到「首頁 + judge=f」
7. (有設環境變數 WILDCARD_GATE 時)首頁設成 http://*.home.test/ 的轉導頁:轉走時 * 換成 6 碼隨機小寫英數,
   每次都不一樣
pip install playwright && playwright install chromium
python tests/test_playwright.py http://127.0.0.1:8080/
有頭模式需要畫面;在沒有螢幕的 Linux / 容器裡用 xvfb-run 執行,或加 --headless-only。
環境變數 GATE_TARGET:這個轉導頁在 nginx 設的首頁($bg_target_url),預設 http://localhost:8090/。
首頁的請求會被攔下來回假內容,所以不需要首頁真的連得到。
有任何一項失敗就回傳 exit code 1。
"""
import json
import math
import random
import os
import re
import sys
from playwright.sync_api import sync_playwright

args = [a for a in sys.argv[1:] if not a.startswith("--")]
base = (args[0] if args else "http://127.0.0.1:8080/").rstrip("/")
headless_only = "--headless-only" in sys.argv
modes = (True,) if headless_only else (True, False)
TARGET = os.environ.get("GATE_TARGET", "http://localhost:8090/")

fails = 0


def report(ok, msg):
    global fails
    fails += 0 if ok else 1
    print(f"{'PASS' if ok else 'FAIL'} {msg}")


def card_state(page):
    return page.evaluate("document.getElementById('card')?.dataset.state || 'no-card'")


with sync_playwright() as p:
    # 1. 一般情況
    for headless in modes:
        browser = p.chromium.launch(headless=headless)
        page = browser.new_page()
        page.route(TARGET + "**", lambda route: route.fulfill(body="home"))
        page.goto(base + "/?from=PW0")
        page.wait_for_timeout(4500)
        state = card_state(page)
        # 不可以被自動轉到首頁(沒有 judge=f 的那種)
        auto_passed = page.url.startswith(TARGET) and "judge=f" not in page.url
        report(not auto_passed and state in ("challenge", "no-card"),
               f"headless={headless}  url={page.url}  state={state}")
        browser.close()

    browser = p.chromium.launch(headless=headless_only)
    ctx = browser.new_context()
    page = ctx.new_page()
    home_referers = []

    def fake_home(route):
        home_referers.append(route.request.headers.get("referer"))
        route.fulfill(body="home")

    page.route(TARGET + "**", fake_home)

    # 2. 3 秒保底:讓 /bg/verify 一直不回應
    page.route("**/bg/verify", lambda route: None)   # 不處理 = 請求一直卡著
    page.goto(base + "/index.html?from=PW1")
    page.wait_for_timeout(4500)
    fake = [c for c in ctx.cookies() if c["name"] == "bg_fake"]
    ok = (page.url.startswith(TARGET + "?link=") and page.url.endswith("&from=PW1&judge=f")
          and len(fake) == 1)
    report(ok, f"保底轉頁  url={page.url}  bg_fake={'有' if fake else '沒有'}")
    # 首頁(和它的統計)看到的來源 = 發出去的轉導頁連結,假量時再加上 judge=f
    ref = home_referers[-1] if home_referers else None
    report(ref == base + "/index.html?from=PW1&judge=f", f"假量時首頁收到的來源  referer={ref}")

    # 3. 帶著假量 cookie 再來:直接滑塊,不會打 /bg/verify
    page.unroute("**/bg/verify")
    verify_calls = []
    page.on("request", lambda r: verify_calls.append(r.url) if "/bg/verify" in r.url else None)
    page.goto(base + "/?from=PW2")
    page.wait_for_timeout(1500)
    state = card_state(page)
    report(state == "challenge" and not verify_calls and page.url.startswith(base),
           f"假量 cookie 直接滑塊  state={state}  verify 呼叫={len(verify_calls)}")

    # 4. 像人手的拖曳 → 通過
    target = page.evaluate("JSON.parse(document.getElementById('bg-data').textContent).sl.target")
    rng = page.evaluate("(() => { const t = document.getElementById('track'), k = document.getElementById('knob');"
                        " return t.clientWidth - k.offsetWidth - 2; })()")
    box = page.locator("#knob").bounding_box()
    x0, y0 = box["x"] + box["width"] / 2, box["y"] + box["height"] / 2
    dist = target * rng
    random.seed(7)
    with page.expect_response("**/bg/slider") as resp_info:
        page.mouse.move(x0, y0)
        page.mouse.down()
        steps = 40
        for i in range(1, steps + 1):
            # 先加速後減速 + y 抖動 + 不規律的間隔
            x = dist * (1 - math.cos(math.pi * i / steps)) / 2
            page.mouse.move(x0 + x, y0 + random.uniform(-2, 2))
            page.wait_for_timeout(random.randint(8, 25))
        page.mouse.up()
    resp = resp_info.value
    res = resp.json()
    times = [pt[0] for pt in json.loads(resp.request.post_data)["track"]]
    report(res.get("ok") is True and res.get("url", "").startswith(TARGET + "?link=")
           and res.get("url", "").endswith("&from=PW2") and "judge=" not in res.get("url", ""),
           f"像人手的拖曳通過  url={res.get('url')}  點數={len(times)}  不同時間值={len(set(times))}")
    page.wait_for_timeout(1000)
    fake = [c for c in ctx.cookies() if c["name"] == "bg_fake"]
    report(not fake and page.url.startswith(TARGET), f"通過後清掉假量 cookie  url={page.url}  bg_fake={'有' if fake else '沒有'}")
    ref = home_referers[-1] if home_referers else None
    report(ref == base + "/?from=PW2", f"正常通過時首頁收到的來源沒有 judge  referer={ref}")
    browser.close()

    # 5. 預先載入(prerender)/ 背景分頁:頁面還沒顯示時不偵測、3 秒保底也不能跑
    #    用 init script 假裝 document.prerendering = true,過 4 秒再「切過去」
    browser = p.chromium.launch(headless=headless_only)
    ctx = browser.new_context()
    ctx.add_init_script("""
      window.__pre = true;
      Object.defineProperty(Document.prototype, 'prerendering', { configurable: true, get() { return window.__pre; } });
    """)
    page = ctx.new_page()
    page.route(TARGET + "**", lambda route: route.fulfill(body="home"))
    calls = []
    page.on("request", lambda r: calls.append(r.url) if "/bg/verify" in r.url else None)
    page.goto(base + "/?from=PRE")
    page.wait_for_timeout(4000)
    before = (len(calls), page.url)
    page.evaluate("window.__pre = false; document.dispatchEvent(new Event('prerenderingchange'))")
    page.wait_for_timeout(2500)
    report(before == (0, base + "/?from=PRE") and len(calls) == 1 and page.url.startswith(base),
           f"預先載入時不偵測  顯示前 verify={before[0]} url={before[1]}  顯示後 verify={len(calls)}")
    browser.close()

    # 6. /bg/verify 連線失敗(網路斷掉)
    browser = p.chromium.launch(headless=headless_only)
    ctx = browser.new_context()
    page = ctx.new_page()
    page.route(TARGET + "**", lambda route: route.fulfill(body="home"))
    page.route("**/bg/verify", lambda route: route.abort("failed"))
    page.goto(base + "/?from=PW3")
    page.wait_for_timeout(4500)
    fake = [c for c in ctx.cookies() if c["name"] == "bg_fake"]
    report(page.url.startswith(TARGET + "?link=") and page.url.endswith("&from=PW3&judge=f") and len(fake) == 1,
           f"verify 連線失敗照保底轉走  url={page.url}  bg_fake={'有' if fake else '沒有'}")
    browser.close()

    # 7. 首頁是隨機子網域:用 3 秒保底的路徑測(gate.js 轉走前都經過同一個 landing())
    WILDCARD = os.environ.get("WILDCARD_GATE")
    if WILDCARD:
        home_re = re.compile(r"^http://[a-z0-9]{6}\.home\.test/")
        urls = []
        for i in range(2):
            browser = p.chromium.launch(headless=headless_only)
            page = browser.new_page()
            page.route(home_re, lambda route: route.fulfill(body="home"))
            page.route("**/bg/verify", lambda route: None)
            page.goto(WILDCARD.rstrip("/") + f"/?from=WC{i}")
            page.wait_for_timeout(4500)
            urls.append(page.url)
            browser.close()
        ok = (all(home_re.match(u) and u.endswith(f"&from=WC{i}&judge=f") for i, u in enumerate(urls))
              and urls[0].split("/")[2] != urls[1].split("/")[2])
        report(ok, f"首頁隨機子網域  {urls[0]}  {urls[1]}")

sys.exit(1 if fails else 0)
