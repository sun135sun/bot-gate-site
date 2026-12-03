/* 首頁守門:放在 <head> 最前面「同步」載入(不要 defer/async)
 * 轉頁保底(三秒內未判定完)進來的流量會帶 bg_t 參數,伺服器同時下發
 * bg_flag=unverified 標記 cookie → 這裡偵測到就立刻隱藏並關閉頁面。 */
(() => {
  'use strict';
  // 先把網址上的 bg_t 拿掉,避免被分享、收藏或重新整理時重用
  try {
    const u = new URL(location.href);
    if (u.searchParams.has('bg_t')) {
      u.searchParams.delete('bg_t');
      history.replaceState(null, '', u.pathname + u.search + u.hash);
    }
  } catch (_) { /* ignore */ }

  const flagged = /(?:^|;\s*)bg_flag=unverified(?:;|$)/.test(document.cookie);
  if (!flagged) return;

  // 判定為假流量:不渲染、停止載入、關閉
  document.documentElement.style.display = 'none';
  try { window.stop(); } catch (_) { /* ignore */ }
  try { window.open('', '_self'); window.close(); } catch (_) { /* ignore */ }
  // 瀏覽器不允許關閉非腳本開啟的分頁時,改導到空白頁
  setTimeout(() => { location.replace('about:blank'); }, 30);
})();
