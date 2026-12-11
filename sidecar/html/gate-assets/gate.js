/* 轉頁:環境偵測 + 工作量證明 + 滑動驗證 */
(() => {
  'use strict';

  const $ = (id) => document.getElementById(id);
  const card = $('card');
  const data = JSON.parse($('bg-data').textContent);
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const setState = (s) => { card.dataset.state = s; };
  let decided = false;            // 伺服器已回覆判定結果

  // ── 行為事件(isTrusted=false 代表腳本合成的事件) ─────────────
  const ev = { mm: 0, pd: 0, kd: 0, ts: 0, sc: 0, ut: 0 };
  const watch = (type, key) => addEventListener(type, (e) => {
    ev[key]++;
    if (!e.isTrusted) ev.ut++;
  }, { passive: true, capture: true });
  watch('mousemove', 'mm'); watch('pointerdown', 'pd'); watch('keydown', 'kd');
  watch('touchstart', 'ts'); watch('scroll', 'sc');

  // ── 假量 cookie:被判成假量時寫入,下次來轉導頁伺服器會直接給滑塊;滑塊通過就清掉 ──
  const secure = location.protocol === 'https:' ? '; Secure' : '';
  const markFake = () => {
    document.cookie = `${data.fk.n}=1; Max-Age=${data.fk.ttl}; Path=/; SameSite=Lax${secure}`;
  };
  const clearFake = () => {
    document.cookie = `${data.fk.n}=; Max-Age=0; Path=/; SameSite=Lax${secure}`;
  };
  // 首頁看到的來源(Referer)也要帶 judge=f:瀏覽器把「轉走那一刻的網址」當成來源,
  // 所以先用 history.replaceState 把網址列改成「原網址 + judge=f」(同一個網站可以改、不會重新載入)再轉走。
  // 只動 judge 這個參數,其他參數照原本的字串保留(不用 URLSearchParams,避免改掉原本的編碼)
  const markReferrer = () => {
    try {
      const jn = data.jn || 'judge';
      const keep = location.search.slice(1).split('&').filter((p) => {
        if (!p) return false;
        let k = p.split('=')[0];
        try { k = decodeURIComponent(k); } catch (_) { /* 編碼壞掉就照原樣比 */ }
        return k !== jn;
      });
      keep.push(jn + '=f');
      history.replaceState(history.state, '', location.pathname + '?' + keep.join('&') + location.hash);
    } catch (_) { /* 改不了就算了,不影響轉走 */ }
  };
  // 首頁網址設成 https://*.example.com/ 時,轉走前把 * 換成 6 碼隨機小寫英數(abc123.example.com):
  // 每次轉過去都是沒看過的網域,CDN / 瀏覽器沒有這個網域的快取,訪客一定拿到最新的首頁。
  // 在瀏覽器換、不在伺服器換:伺服器和頁面資料維持原本的首頁網址,其他程式不用改。
  // 只換「://*.」開頭這一種寫法(伺服器只接受 * 在網域最前面);首頁網域要有萬用 DNS 和萬用憑證
  const landing = (url) => {
    if (typeof url !== 'string' || !/^https?:\/\/\*\./.test(url)) return url;
    const abc = 'abcdefghijklmnopqrstuvwxyz0123456789';
    const n = new Uint8Array(6);
    crypto.getRandomValues(n);
    const sub = Array.from(n, (b) => abc[b % abc.length]).join('');
    return url.replace('://*.', `://${sub}.`);
  };
  // 被判成假量:寫 cookie,來源加 judge=f,轉到「首頁 + link + 原參數 + judge=f」
  const goJudged = (url) => { markFake(); markReferrer(); location.replace(landing(url)); };

  // ── SHA-256(純 JS,http 環境也能用) ──────────────────────────
  const K = new Uint32Array([
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2]);
  const W = new Uint32Array(64);
  const enc = new TextEncoder();
  const rotr = (x, n) => (x >>> n) | (x << (32 - n));

  function sha256(str) {
    const bytes = enc.encode(str);
    const len = bytes.length;
    const total = ((len + 9 + 63) >> 6) << 6;
    const m = new Uint8Array(total);
    m.set(bytes); m[len] = 0x80;
    const dv = new DataView(m.buffer);
    dv.setUint32(total - 4, (len * 8) >>> 0);
    dv.setUint32(total - 8, Math.floor((len * 8) / 4294967296));
    let h0 = 0x6a09e667, h1 = 0xbb67ae85, h2 = 0x3c6ef372, h3 = 0xa54ff53a,
        h4 = 0x510e527f, h5 = 0x9b05688c, h6 = 0x1f83d9ab, h7 = 0x5be0cd19;
    for (let o = 0; o < total; o += 64) {
      for (let i = 0; i < 16; i++) W[i] = dv.getUint32(o + i * 4);
      for (let i = 16; i < 64; i++) {
        const a = W[i - 15], b = W[i - 2];
        const s0 = rotr(a, 7) ^ rotr(a, 18) ^ (a >>> 3);
        const s1 = rotr(b, 17) ^ rotr(b, 19) ^ (b >>> 10);
        W[i] = (W[i - 16] + s0 + W[i - 7] + s1) >>> 0;
      }
      let a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
      for (let i = 0; i < 64; i++) {
        const t1 = (h + (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) + ((e & f) ^ (~e & g)) + K[i] + W[i]) >>> 0;
        const t2 = ((rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) + ((a & b) ^ (a & c) ^ (b & c))) >>> 0;
        h = g; g = f; f = e; e = (d + t1) >>> 0; d = c; c = b; b = a; a = (t1 + t2) >>> 0;
      }
      h0 = (h0 + a) >>> 0; h1 = (h1 + b) >>> 0; h2 = (h2 + c) >>> 0; h3 = (h3 + d) >>> 0;
      h4 = (h4 + e) >>> 0; h5 = (h5 + f) >>> 0; h6 = (h6 + g) >>> 0; h7 = (h7 + h) >>> 0;
    }
    return [h0, h1, h2, h3, h4, h5, h6, h7];
  }
  const leadingZeroBits = (w) => {
    let n = 0;
    for (const x of w) { if (x === 0) { n += 32; continue; } return n + Math.clz32(x); }
    return n;
  };

  // 分段計算,避免卡住畫面
  function pow(id, bits) {
    return new Promise((resolve) => {
      let n = 0;
      const step = () => {
        const end = n + 4000;
        for (; n < end; n++) {
          if (leadingZeroBits(sha256(id + ':' + n)) >= bits) return resolve(n);
        }
        setTimeout(step, 0);
      };
      step();
    });
  }

  // ── 瀏覽器環境偵測 ───────────────────────────────────────────
  function detectCDP() {
    // Playwright / Puppeteer 開啟 Runtime.enable 時,console 序列化會讀取 stack
    let hit = false;
    try {
      const e = new Error();
      Object.defineProperty(e, 'stack', { configurable: true, get() { hit = true; return ''; } });
      console.debug(e);
    } catch (_) { /* ignore */ }
    return hit;
  }

  async function collect() {
    const n = navigator, s = {};
    s.ua = n.userAgent;
    s.wd = n.webdriver === true;
    s.lang = n.language || '';
    s.langs = Array.from(n.languages || []).slice(0, 5);
    s.plugins = n.plugins ? n.plugins.length : -1;
    s.hw = n.hardwareConcurrency || 0;
    s.mem = n.deviceMemory || 0;
    s.touch = n.maxTouchPoints || 0;
    try { s.tz = Intl.DateTimeFormat().resolvedOptions().timeZone || ''; } catch (_) { s.tz = ''; }
    s.tzo = new Date().getTimezoneOffset();
    s.scr = [screen.width, screen.height, screen.availWidth, screen.availHeight, screen.colorDepth];
    s.win = [outerWidth, outerHeight, innerWidth, innerHeight, devicePixelRatio || 1];
    s.chrome = !!window.chrome;

    // 自動化框架留下的全域變數
    const keys = ['__playwright__binding__', '__pwInitScripts', '__playwright_target__',
      '_playwrightBinding', '__puppeteer_evaluation_script__', 'callPhantom', '_phantom',
      '__nightmare', 'domAutomation', 'domAutomationController', '_Selenium_IDE_Recorder',
      '_selenium', 'calledSelenium', '__webdriver_script_fn', '__driver_evaluate',
      '__webdriver_evaluate', '__selenium_evaluate', '__fxdriver_evaluate',
      '__driver_unwrapped', '__webdriver_unwrapped', '__selenium_unwrapped',
      '__fxdriver_unwrapped', '__lastWatirAlert', '__lastWatirConfirm', '__lastWatirPrompt'];
    s.auto = keys.filter((k) => k in window);
    try {
      for (const k of Object.keys(window)) if (/^cdc_|^\$cdc_|^\$wdc_/.test(k)) s.auto.push(k);
      for (const k of Object.keys(document)) if (/^cdc_|^\$cdc_|^\$wdc_/.test(k)) s.auto.push(k);
    } catch (_) { /* ignore */ }
    if (document.documentElement.getAttribute('webdriver') !== null) s.auto.push('attr:webdriver');
    s.auto = s.auto.slice(0, 8);

    // stealth 外掛常改寫 navigator.webdriver 的 getter
    try {
      const d = Object.getOwnPropertyDescriptor(Navigator.prototype, 'webdriver');
      s.wdTamper = d && d.get ? !/\[native code\]/.test(Function.prototype.toString.call(d.get)) : (s.chrome && !d);
      if (Object.getOwnPropertyDescriptor(navigator, 'webdriver')) s.wdTamper = true;
    } catch (_) { /* ignore */ }

    // WebGL 渲染器(headless / 雲端常是 SwiftShader、llvmpipe)
    try {
      const c = document.createElement('canvas');
      const gl = c.getContext('webgl') || c.getContext('experimental-webgl');
      if (gl) {
        const dbg = gl.getExtension('WEBGL_debug_renderer_info');
        s.gl = dbg ? gl.getParameter(dbg.UNMASKED_VENDOR_WEBGL) + '|' + gl.getParameter(dbg.UNMASKED_RENDERER_WEBGL)
                   : String(gl.getParameter(gl.RENDERER));
      } else s.gl = 'none';
    } catch (_) { s.gl = 'err'; }

    // 舊版 headless:Notification 被拒但 permissions 說 prompt
    try {
      if (window.Notification && n.permissions) {
        const p = await n.permissions.query({ name: 'notifications' });
        s.permq = Notification.permission === 'denied' && p.state === 'prompt';
      }
    } catch (_) { /* ignore */ }

    try {
      if (n.userAgentData) {
        s.uad = { m: n.userAgentData.mobile, p: n.userAgentData.platform,
                  b: (n.userAgentData.brands || []).map((b) => b.brand).join(',') };
      }
    } catch (_) { /* ignore */ }

    s.cdp = detectCDP();
    return s;
  }

  async function post(url, body) {
    const res = await fetch(url, {
      method: 'POST', credentials: 'same-origin', cache: 'no-store',
      headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body),
    });
    return res.json();
  }

  // ── 結果:正常流量 ───────────────────────────────────────────
  function goHome(url, delay) {
    url = landing(url);   // 按鈕和自動轉走用同一個網址
    setState('ok');
    $('title').textContent = '确认完成';
    $('desc').textContent = '即将为你前往首页…';
    const btn = $('goNow');
    btn.href = url;
    $('go').hidden = false;
    const fill = $('barFill');
    fill.style.transition = `width ${delay}ms linear`;
    requestAnimationFrame(() => requestAnimationFrame(() => { fill.style.width = '100%'; }));
    setTimeout(() => location.replace(url), delay);
  }

  function fail(msg) {
    setState('blocked');
    $('title').textContent = '暂时无法前往';
    $('desc').textContent = '';
    const e = $('err'); e.textContent = msg; e.hidden = false;
  }

  // ── 結果:可疑流量 → 滑動驗證 ────────────────────────────────
  let slide = null;

  function showSlider(res) {
    setState('challenge');
    $('title').textContent = '请完成验证';
    $('desc').textContent = '需要确认你不是自动程式。';
    $('go').hidden = true;                    // 不提供「立即前往」
    $('slider').hidden = false;
    slide = { sid: res.sid, target: res.target };
    layoutTarget();
  }

  const track = $('track'), knob = $('knob'), fillEl = $('fill'), target = $('target');
  const range = () => track.clientWidth - knob.offsetWidth - 2;

  function layoutTarget() {
    if (!slide) return;
    target.style.left = (1 + slide.target * range()) + 'px';
  }
  addEventListener('resize', layoutTarget);

  function moveKnob(px) {
    const r = range();
    const x = Math.max(0, Math.min(r, px));
    knob.style.left = x + 'px';
    fillEl.style.width = (x + knob.offsetWidth / 2) + 'px';
    knob.setAttribute('aria-valuenow', String(Math.round((x / r) * 100)));
    return x;
  }

  // 事件實際發生的時間。合併送出的移動事件(getCoalescedEvents)各有自己的 timeStamp,
  // 用處理當下的 performance.now() 會整批同一個時間,伺服器算速度、取樣間隔會失真。
  // 舊瀏覽器的 timeStamp 是 1970 年起算的毫秒數(跟 performance.now() 不同基準),那種就退回 performance.now()
  const evTime = (e) => {
    const now = performance.now();
    return e.timeStamp > 0 && e.timeStamp <= now + 1000 ? e.timeStamp : now;
  };

  let drag = null;
  knob.addEventListener('pointerdown', (e) => {
    if (!slide || track.classList.contains('busy')) return;
    e.preventDefault();
    knob.setPointerCapture(e.pointerId);
    drag = { sx: e.clientX, sy: e.clientY, t0: evTime(e), pts: [[0, 0, 0]], x: 0 };
    $('sliderMsg').textContent = '';
  });
  knob.addEventListener('pointermove', (e) => {
    if (!drag) return;
    const list = e.getCoalescedEvents ? e.getCoalescedEvents() : [e];
    for (const p of (list.length ? list : [e])) {
      // 時間不能比上一點早:伺服器看到時間倒退會直接判失敗(time_order)
      const last = drag.pts[drag.pts.length - 1][0];
      const pt = [Math.max(last, Math.round(evTime(p) - drag.t0)),
                  Math.round(p.clientX - drag.sx), Math.round(p.clientY - drag.sy)];
      // 上限 900 點(伺服器收 1000 點內)。滿了以後改成覆寫最後一點,
      // 讓終點一直跟著游標;不然 1000Hz 滑鼠拖約 1 秒就滿,伺服器比對終點會判成 inconsistent
      if (drag.pts.length < 900) drag.pts.push(pt);
      else drag.pts[drag.pts.length - 1] = pt;
    }
    drag.x = moveKnob(e.clientX - drag.sx);
  });
  const end = async () => {
    if (!drag) return;
    const d = drag; drag = null;
    const r = range();
    const ratio = d.x / r;
    if (ratio < 0.05) { moveKnob(0); return; }
    track.classList.add('busy');
    $('sliderMsg').textContent = '验证中…';
    try {
      const res = await post('/bg/slider', { sid: slide.sid, x: ratio, w: r, track: d.pts });
      if (res.ok) {
        clearFake();
        $('slider').hidden = true;
        setState('ok');
        $('title').textContent = '验证完成';
        $('desc').textContent = '正在前往首页…';
        setTimeout(() => location.replace(landing(res.url || '/')), 500);
        return;
      }
      // 失敗次數到上限:當成假量
      if (res.action === 'judge') { goJudged(res.url); return; }
      if (res.action === 'block') { $('slider').hidden = true; fail(res.msg || '尝试次数过多,请稍后再试。'); return; }
      if (res.action === 'reload') { location.reload(); return; }
      slide = { sid: res.sid, target: res.target };
      track.classList.add('shake');
      setTimeout(() => track.classList.remove('shake'), 400);
      $('sliderMsg').textContent = res.msg || '验证未通过,请再试一次';
      moveKnob(0); layoutTarget();
    } catch (_) {
      $('sliderMsg').textContent = '网路错误,请再试一次';
      moveKnob(0);
    } finally {
      track.classList.remove('busy');
    }
  };
  knob.addEventListener('pointerup', end);
  knob.addEventListener('pointercancel', end);

  // ── 等頁面真的顯示給使用者看再開始 ───────────────────────────
  // Chrome 會在網址列打字時先在背景載入(prerender)去過的網址、或在背景分頁先把頁面載好。
  // 這時頁面還沒畫出來,視窗外框寬高是 0:直接偵測會被當成 headless(zero_outer_window +40 → 滑塊),
  // 3 秒保底也會在使用者還沒看到頁面時就把人標成假量。所以偵測和保底計時都從「真的顯示」開始算
  const isShown = () => !document.prerendering && document.visibilityState === 'visible';
  const whenShown = () => new Promise((resolve) => {
    if (isShown()) { resolve(); return; }
    const check = () => {
      if (!isShown()) return;
      document.removeEventListener('prerenderingchange', check);
      document.removeEventListener('visibilitychange', check);
      resolve();
    };
    document.addEventListener('prerenderingchange', check);
    document.addEventListener('visibilitychange', check);
  });
  // 顯示後再等兩個畫面:剛切到前面的第一個畫面,視窗大小這類數值可能還沒更新
  const nextFrames = () => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));

  // ── 主流程 ───────────────────────────────────────────────────
  whenShown().then(nextFrames).then(async () => {
    // 有假量 cookie:伺服器直接給滑塊,不跑偵測
    if (data.sl) {
      decided = true;
      showSlider(data.sl);
      return;
    }

    // 三秒保底:還沒判定完就直接轉到「首頁 + judge=f」(網址由伺服器先放在頁面裡,不用再問伺服器)
    if (data.jf && data.fb > 0) {
      setTimeout(() => { if (!decided) goJudged(data.jf); }, data.fb * 1000);
    }

    const t0 = performance.now();
    try {
      const [nonce, sig] = await Promise.all([pow(data.id, data.d), collect()]);
      const wait = 900 - (performance.now() - t0);
      if (wait > 0) await sleep(wait);
      sig.ev = ev;
      const res = await post('/bg/verify', { c: data.c, n: String(nonce), s: sig });
      decided = true;
      if (res.action === 'go') goHome(res.url || '/', res.delay || 1200);
      else if (res.action === 'slider') showSlider(res);
      else if (res.action === 'reload') location.reload();
      else fail('无法完成连线确认,请稍后再试。');
    } catch (_) {
      // 連線失敗(手機網路抖動、判斷程式剛好重啟):有 3 秒保底的話不取消,時間到照保底轉走,
      // 不讓真人卡在錯誤畫面;保底關掉(fallback_seconds = 0)才顯示錯誤
      if (data.jf && data.fb > 0) return;
      decided = true;
      fail('连线发生问题,请重新整理页面。');
    }
  });
})();
