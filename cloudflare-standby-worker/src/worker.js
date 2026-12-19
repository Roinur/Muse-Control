// muse-phone-standby — Cloudflare Worker that shows a clean Studio Matte standby window
// when the on-demand Cloudflare Tunnel on your phone is offline (Error 1033 / HTTP 530),
// and transparently passes through all HTTP and WebSocket traffic when the tunnel is live.

const THEME_COOKIE = 'muse_theme';

function parseCookies(cookieHeader) {
  const out = {};
  if (!cookieHeader) return out;
  for (const part of cookieHeader.split(';')) {
    const eq = part.indexOf('=');
    if (eq === -1) continue;
    const k = part.slice(0, eq).trim();
    const v = part.slice(eq + 1).trim();
    if (k) out[k] = v;
  }
  return out;
}

function escapeHtml(text) {
  return String(text || '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function parseBoolParam(raw) {
  const v = String(raw || '').trim().toLowerCase();
  if (v === '1' || v === 'true' || v === 'dark' || v === 'studio:dark') return true;
  if (v === '0' || v === 'false' || v === 'light' || v === 'studio:light') return false;
  return null;
}

function resolveTheme(request) {
  const cookies = parseCookies(request.headers.get('cookie') || '');
  const fromCookie = parseBoolParam(cookies[THEME_COOKIE]);
  let dark = fromCookie !== null ? fromCookie : true;
  let fromQuery = false;

  try {
    const u = new URL(request.url);
    const qDark = parseBoolParam(u.searchParams.get('dark'));
    if (qDark !== null) {
      dark = qDark;
      fromQuery = true;
    }
  } catch {}

  return { dark, fromQuery };
}

function buildThemeCookie(request, theme, env) {
  const u = new URL(request.url);
  const configuredDomain = String(env?.THEME_COOKIE_DOMAIN || '').trim().toLowerCase();
  const domain = configuredDomain ? `; Domain=${configuredDomain}` : '';
  const secure = u.protocol === 'https:' ? '; Secure' : '';
  return `${THEME_COOKIE}=${theme.dark ? 'dark' : 'light'}${domain}; Path=/; Max-Age=31536000; SameSite=Lax${secure}`;
}

function renderFaviconSvg(theme) {
  const dark = Boolean(theme.dark);
  const bg = dark ? '#202329' : '#fafaf9';
  const border = dark ? '#505660' : '#c7c7c8';
  const fg = dark ? '#f4f6f8' : '#18181a';
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect x="1.5" y="1.5" width="29" height="29" rx="7" fill="${bg}" stroke="${border}" stroke-width="2"/><rect x="10" y="6" width="12" height="20" rx="2.2" fill="none" stroke="${fg}" stroke-width="2"/><circle cx="16" cy="22" r="1.2" fill="${fg}"/></svg>`;
}

function renderStandbyPage(request, theme, env) {
  const dark = Boolean(theme.dark);
  const iconQuery = dark ? '1' : '0';
  const tabTitle = String(env?.TAB_TITLE || 'Phone Remote');
  const hostLabel = new URL(request.url).hostname;
  const homeUrl = String(env?.HOME_URL || '').trim();
  const homeLabel = String(env?.HOME_LABEL || 'Home').trim();
  const homeBtnHtml = /^https?:\/\//i.test(homeUrl)
    ? `<a class="btn" href="${escapeHtml(homeUrl)}">${escapeHtml(homeLabel)}</a>`
    : '';

  const phoneSvg = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="5" y="2" width="14" height="20" rx="2"/><path d="M12 18h.01"/></svg>`;
  const winControls = `<div class="win-controls" aria-hidden="true"><span class="ctrl"><svg viewBox="0 0 10 10"><path d="M2 7.5h6" stroke="currentColor" stroke-width="1.2" fill="none"/></svg></span><span class="ctrl"><svg viewBox="0 0 10 10"><rect x="2" y="2" width="6" height="6" stroke="currentColor" stroke-width="1.1" fill="none"/></svg></span><span class="ctrl ctrl-close"><svg viewBox="0 0 10 10"><path d="M2.2 2.2l5.6 5.6M7.8 2.2l-5.6 5.6" stroke="currentColor" stroke-width="1.25" fill="none"/></svg></span></div>`;

  return `<!doctype html>
<html lang="en" data-dark="${dark ? '1' : '0'}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex,nofollow">
<link rel="icon" type="image/svg+xml" href="/__muse_favicon.svg?t=${iconQuery}">
<title>${escapeHtml(tabTitle)}</title>
<style>
  *, *::before, *::after { box-sizing: border-box; }
  html, body { margin: 0; min-height: 100%; }
  body {
    min-height: 100svh;
    display: grid;
    place-items: center;
    padding: 16px;
    font-family: Inter, "SF Pro Text", "Segoe UI", sans-serif;
    -webkit-font-smoothing: antialiased;
  }

  /* ---- Studio Matte Light ---- */
  html[data-dark="0"] { color-scheme: light; }
  html[data-dark="0"] body {
    background: radial-gradient(circle at 78% 10%, #ffffff 0%, #f4f4f2 58%, #e7e7e4 100%);
    color: #18181a;
  }
  html[data-dark="0"] .win {
    border: 1px solid #c7c7c8;
    border-radius: 14px;
    background: rgba(250, 250, 249, 0.96);
    box-shadow: 0 18px 55px rgba(0, 0, 0, 0.16), 0 2px 8px rgba(0, 0, 0, 0.08);
  }
  html[data-dark="0"] .titlebar { border-bottom: 1px solid #d1d1d0; background: #fafaf9; color: #18181a; }
  html[data-dark="0"] .title-icon { background: #f0f0ef; color: #18181a; }
  html[data-dark="0"] .ctrl { color: #56585e; }
  html[data-dark="0"] .win-body { background: #fafaf9; }
  html[data-dark="0"] .intro { border-bottom: 1px solid #e2e2e0; }
  html[data-dark="0"] .app-badge { border: 1px solid #d1d1d0; background: #ffffff; color: #18181a; box-shadow: 0 2px 8px rgba(0, 0, 0, 0.08); }
  html[data-dark="0"] .intro-sub, html[data-dark="0"] .copy { color: #5c5c62; }
  html[data-dark="0"] .dot-off { background: #9b9ba2; }
  html[data-dark="0"] .btn { border: 1px solid #c9c9ca; background: #f6f6f5; color: #18181a; }
  html[data-dark="0"] .btn:hover { background: #e8e8e7; }
  html[data-dark="0"] .btn-primary { border-color: #202023; background: #222225; color: #ffffff; }
  html[data-dark="0"] .btn-primary:hover { background: #343438; }
  html[data-dark="0"] .statusbar { border-top: 1px solid #d1d1d0; background: #f0f0ef; color: #66666b; }

  /* ---- Studio Matte Dark ---- */
  html[data-dark="1"] { color-scheme: dark; }
  html[data-dark="1"] body {
    background: radial-gradient(circle at 72% 10%, #303033 0%, #18181a 55%, #09090a 100%);
    color: #f4f6f8;
  }
  html[data-dark="1"] .win {
    border: 1px solid #41464f;
    border-radius: 14px;
    background: rgba(28, 30, 34, 0.97);
    box-shadow: 0 22px 65px rgba(0, 0, 0, 0.48), 0 0 0 1px rgba(255, 255, 255, 0.025);
  }
  html[data-dark="1"] .titlebar { border-bottom: 1px solid #3c4149; background: #202329; color: #f4f6f8; }
  html[data-dark="1"] .title-icon { background: #2a2e35; color: #f4f6f8; }
  html[data-dark="1"] .ctrl { color: #b9bec7; }
  html[data-dark="1"] .win-body { background: #1c1e22; }
  html[data-dark="1"] .intro { border-bottom: 1px solid #30343c; }
  html[data-dark="1"] .app-badge { border: 1px solid #505660; background: #30343b; color: #f4f6f8; box-shadow: 0 5px 14px rgba(0, 0, 0, 0.28), inset 0 1px rgba(255, 255, 255, 0.045); }
  html[data-dark="1"] .intro-sub, html[data-dark="1"] .copy { color: #b9bec7; }
  html[data-dark="1"] .dot-off { background: #747a86; }
  html[data-dark="1"] .btn { border: 1px solid #454952; background: #23262c; color: #cfd4dd; }
  html[data-dark="1"] .btn:hover { border-color: #5b606b; background: #2d3138; color: #f4f6f8; }
  html[data-dark="1"] .btn-primary { border-color: #5c616c; background: #31353e; color: #ffffff; }
  html[data-dark="1"] .btn-primary:hover { border-color: #727886; background: #3c414c; }
  html[data-dark="1"] .statusbar { border-top: 1px solid #3c4149; background: #202329; color: #b9bec7; }

  /* ---- Shared Layout ---- */
  .win { width: min(430px, calc(100vw - 24px)); overflow: hidden; }
  .titlebar { min-height: 36px; padding: 6px 8px 6px 12px; display: flex; align-items: center; justify-content: space-between; gap: 8px; user-select: none; }
  .title-left { display: flex; align-items: center; gap: 7px; min-width: 0; }
  .title-icon { display: inline-grid; place-items: center; width: 18px; height: 18px; border-radius: 6px; flex: 0 0 auto; }
  .title-icon svg { width: 12px; height: 12px; }
  .title-text { font-size: 12px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .win-controls { display: flex; align-items: center; gap: 4px; flex: 0 0 auto; }
  .ctrl { display: inline-grid; place-items: center; width: 22px; height: 20px; }
  .ctrl svg { width: 10px; height: 10px; }
  .win-body { padding: 18px 20px 16px; }
  .intro { display: flex; align-items: center; gap: 12px; padding-bottom: 13px; margin-bottom: 13px; }
  .app-badge { display: grid; place-items: center; width: 38px; height: 38px; border-radius: 9px; flex: 0 0 auto; }
  .app-badge svg { width: 19px; height: 19px; }
  .intro-copy { min-width: 0; }
  .intro h1 { margin: 0 0 3px; font-size: 14px; font-weight: 600; line-height: 1.25; }
  .intro-sub { display: inline-flex; align-items: center; gap: 6px; margin: 0; font-size: 12px; line-height: 1.3; }
  .dot-off { width: 7px; height: 7px; border-radius: 50%; flex: 0 0 auto; }
  .copy { margin: 0 0 15px; font-size: 12.5px; line-height: 1.5; }
  .actions { display: flex; flex-wrap: wrap; justify-content: flex-end; gap: 8px; }
  .btn { height: 30px; padding: 0 14px; border-radius: 7px; display: inline-flex; align-items: center; justify-content: center; font: inherit; font-size: 12px; font-weight: 500; text-decoration: none; cursor: pointer; }
  .statusbar { padding: 6px 12px; display: flex; align-items: center; justify-content: space-between; gap: 10px; font-size: 11px; }
  .status-note { min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .theme-links { display: inline-flex; align-items: center; gap: 5px; flex: 0 0 auto; }
  .theme-links a { color: inherit; text-decoration: none; opacity: 0.85; }
  .theme-links a:hover { text-decoration: underline; opacity: 1; }
  @media (max-width: 440px) { .statusbar { flex-wrap: wrap; } }
</style>
</head>
<body>
  <main class="win" aria-labelledby="win-title">
    <header class="titlebar">
      <span class="title-left">
        <span class="title-icon">${phoneSvg}</span>
        <span id="win-title" class="title-text">${escapeHtml(tabTitle)}</span>
      </span>
      ${winControls}
    </header>
    <div class="win-body">
      <div class="intro">
        <div class="app-badge">${phoneSvg}</div>
        <div class="intro-copy">
          <h1>${escapeHtml(hostLabel)}</h1>
          <p class="intro-sub"><span class="dot-off" aria-hidden="true"></span>Tunnel is offline</p>
        </div>
      </div>
      <p class="copy">The phone screen stream runs on demand and shuts down automatically when idle. Start the tunnel from your agent and reload this tab.</p>
      <div class="actions">
        ${homeBtnHtml}
        <a class="btn btn-primary" href="/">Reload</a>
      </div>
    </div>
    <footer class="statusbar">
      <span class="status-note">Standby · Cloudflare Tunnel inactive</span>
      <nav class="theme-links" aria-label="Theme">
        <a href="/__muse_theme?dark=${dark ? '0' : '1'}">${dark ? 'Light' : 'Dark'}</a>
      </nav>
    </footer>
  </main>
</body>
</html>`;
}

function makeStandbyResponse(request, env) {
  const url = new URL(request.url);
  const theme = resolveTheme(request);

  if (request.method === 'GET' && url.pathname === '/__muse_theme') {
    return new Response(null, {
      status: 303,
      headers: {
        Location: '/',
        'Set-Cookie': buildThemeCookie(request, theme, env),
        'Cache-Control': 'no-store',
      },
    });
  }

  if (url.pathname === '/favicon.ico' || url.pathname === '/favicon.png' || url.pathname === '/__muse_favicon.svg') {
    return new Response(renderFaviconSvg(theme), {
      status: 200,
      headers: {
        'Content-Type': 'image/svg+xml; charset=utf-8',
        'Cache-Control': 'no-store',
        'X-Content-Type-Options': 'nosniff',
      },
    });
  }

  const accept = (request.headers.get('accept') || '').toLowerCase();
  const dest = (request.headers.get('sec-fetch-dest') || '').toLowerCase();
  const wantsHtml = request.method === 'GET' && (dest === 'document' || accept.includes('text/html') || url.pathname === '/');

  if (!wantsHtml) {
    return new Response(JSON.stringify({ online: false, status: 'standby' }), {
      status: 503,
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': 'no-store',
        'X-Robots-Tag': 'noindex, nofollow',
      },
    });
  }

  const headers = new Headers({
    'Content-Type': 'text/html; charset=utf-8',
    'Cache-Control': 'no-store',
    'X-Robots-Tag': 'noindex, nofollow',
  });
  if (theme.fromQuery) {
    headers.set('Set-Cookie', buildThemeCookie(request, theme, env));
  }

  return new Response(renderStandbyPage(request, theme, env), { status: 503, headers });
}

export default {
  async fetch(request, env) {
    if ((request.headers.get('upgrade') || '').toLowerCase() === 'websocket') {
      return fetch(request);
    }

    let response;
    try {
      response = await fetch(request);
    } catch {
      return makeStandbyResponse(request, env);
    }

    const ct = (response.headers.get('content-type') || '').toLowerCase();
    const isTunnelDown =
      response.status === 530 ||
      (response.status === 502 && ct.includes('text/html'));

    if (isTunnelDown) {
      try { await response.body?.cancel(); } catch {}
      return makeStandbyResponse(request, env);
    }

    return response;
  },
};
