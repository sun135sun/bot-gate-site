"""用 Playwright 打自己的站,確認自動化流量會被擋成滑動驗證(或保底轉頁後首頁自動關閉)。
pip install playwright && playwright install chromium
python tests/test_playwright.py http://127.0.0.1:8080/
"""
import sys
from playwright.sync_api import sync_playwright

url = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8080/"

with sync_playwright() as p:
    for headless in (True, False):
        browser = p.chromium.launch(headless=headless)
        page = browser.new_page()
        page.goto(url)
        page.wait_for_timeout(4500)
        state = page.evaluate("document.getElementById('card')?.dataset.state || 'no-card'")
        print(f"headless={headless}  url={page.url}  state={state}")
        # 預期:state=challenge(出滑塊)或 url=about:blank(保底轉頁後被關閉)
        browser.close()
