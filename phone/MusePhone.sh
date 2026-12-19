#!/usr/bin/env bash
# MusePhone.sh — Control an Android phone over Tailscale (no USB cable needed).
#
# =============================================================================
# 1. BROWSER SCRCPY STREAM (runs directly on the phone via Termux + Cloudflare)
# =============================================================================
#   bash MusePhone.sh screen          # Starts ws-scrcpy-web + auth-proxy + cloudflared on the phone
#                                     # Issues a fresh one-time password; auto-stops after idle/max timeout.
#   bash MusePhone.sh stop            # Stops tunnel, auth-proxy & ws-scrcpy-web on the phone (0% battery)
#
#   (Aliases: 'direct-start' = screen, 'direct-stop' / 'web-stop' = stop)
#
# =============================================================================
# 2. HEADLESS ADB / CLI FOR AGENTS (Termux SSH + Shizuku rish, no public tunnel)
# =============================================================================
#   bash MusePhone.sh status                      # Checks SSH, Shizuku rish, battery, screen, ADB 5555, Termux:Boot & tunnel
#   bash MusePhone.sh screenshot [out.png]        # Captures screen (default: /tmp/muse-phone-screen.png)
#   bash MusePhone.sh ui-dump [out.xml]           # Dumps UI hierarchy XML (buttons/bounds/text)
#   bash MusePhone.sh tap <x> <y>                 # Taps coordinate (x, y)
#   bash MusePhone.sh swipe <x1> <y1> <x2> <y2> [ms]
#   bash MusePhone.sh key <KEYCODE>               # e.g. WAKEUP, HOME, BACK, ENTER, POWER, APP_SWITCH
#   bash MusePhone.sh text <text>                 # Types ASCII text (spaces handled automatically)
#   bash MusePhone.sh open <package_or_url>       # Opens URL (https://...) or launches Android package
#   bash MusePhone.sh rish <command...>           # Runs arbitrary uid=2000 shell command via Shizuku
#   bash MusePhone.sh ssh <command...>            # Runs regular Termux command over SSH
#   bash MusePhone.sh push <local> <remote>       # Uploads file to phone over SSH
#   bash MusePhone.sh pull <remote> <local>       # Downloads file from phone over SSH
#   bash MusePhone.sh install <local.apk>         # Silent APK install via rish (pm install -r)
#
# =============================================================================
# 3. USB RECOVERY VIA WINDOWS PC (after a phone reboot while plugged into PC)
# =============================================================================
#   bash MusePhone.sh usb-rearm                   # SSHs to PC -> runs adb tcpip 5555 + starts Shizuku over USB
#
# =============================================================================
# CONFIGURATION (environment variables)
# =============================================================================
#   PHONE_HOST=100.x.x.x              # Required: Android phone Tailscale IP or MagicDNS
#   PHONE_USER=u0_aXXX                # Required: Termux username (run 'whoami' in Termux)
#   PHONE_SSH_PORT=8022               # Termux sshd port
#   PHONE_ADB_PORT=5555               # Phone local ADB TCP port
#   PHONE_USB_SERIAL=                 # Optional: specific USB serial for usb-rearm (auto-detects if empty)
#   PC_HOST=100.x.x.x                 # Required for usb-rearm: Windows PC Tailscale IP
#   PC_USER=your-windows-user         # Required for usb-rearm: Windows OpenSSH username
#   PHONE_WEB_DOMAIN=                 # Optional: custom Cloudflare Tunnel hostname (empty = quick trycloudflare.com tunnel)
#   PHONE_CF_TUNNEL=muse-phone        # Named Cloudflare Tunnel name (used if ~/.cloudflared/config.yml exists)
#   MUSE_TAB_TITLE="Phone Remote"     # Browser tab title & window header
#   MUSE_THEME_COOKIE_DOMAIN=         # Optional: shared cookie domain (e.g. .example.com)
#   SSH_KEY=~/.ssh/id_ed25519         # SSH private key (auto-detected)
#   TUNNEL_PROXY=auto                 # Derives :3130 from HTTPS_PROXY if set, or use 'direct'
#   IDLE_MINUTES=15                   # Auto-shutdown after inactivity (minutes)
#   MAX_MINUTES=60                    # Hard max session duration (minutes)

set -euo pipefail

PHONE_HOST="${PHONE_HOST:-}"
PHONE_USER="${PHONE_USER:-}"
PHONE_SSH_PORT="${PHONE_SSH_PORT:-8022}"
PHONE_ADB_PORT="${PHONE_ADB_PORT:-5555}"
PHONE_USB_SERIAL="${PHONE_USB_SERIAL:-}"
PC_HOST="${PC_HOST:-}"
PC_USER="${PC_USER:-}"
SSH_CONNECT_TIMEOUT="${SSH_CONNECT_TIMEOUT:-10}"

TUNNEL_PROXY="${TUNNEL_PROXY:-auto}"
if [[ "${TUNNEL_PROXY}" == "auto" && -n "${HTTPS_PROXY:-}" ]]; then
  TUNNEL_PROXY="$(printf '%s' "$HTTPS_PROXY" | sed -E 's|:([0-9]+)(/?)$|:3130\2|')"
fi
export TUNNEL_PROXY

if [[ -z "${SSH_KEY:-}" && -f "${HOME}/.ssh/id_ed25519" ]]; then
  SSH_KEY="${HOME}/.ssh/id_ed25519"
fi

PHONE_WEB_DOMAIN="${PHONE_WEB_DOMAIN:-}"
PHONE_CF_TUNNEL="${PHONE_CF_TUNNEL:-muse-phone}"
PHONE_WS_DIR="${PHONE_WS_DIR:-ws-scrcpy-web}"
WS_SCRCPY_PORT="${WS_SCRCPY_PORT:-8000}"
AUTH_PROXY_PORT="${AUTH_PROXY_PORT:-8001}"
MUSE_TAB_TITLE="${MUSE_TAB_TITLE:-Phone Remote}"
MUSE_THEME_COOKIE_DOMAIN="${MUSE_THEME_COOKIE_DOMAIN:-}"
IDLE_MINUTES="${IDLE_MINUTES:-15}"
MAX_MINUTES="${MAX_MINUTES:-60}"

STATE_DIR="${MUSE_PHONE_STATE_DIR:-${HOME}/.local/share/muse-phone}"
BRIDGE_JS="${STATE_DIR}/net-bridge.mjs"
PROXY_JS="${STATE_DIR}/auth-proxy.mjs"

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR" 2>/dev/null || true

log()  { printf '[MusePhone] %s\n' "$*"; }
warn() { printf '[MusePhone] VARNING: %s\n' "$*" >&2; }
fail() { printf '[MusePhone] FEL: %s\n' "$*" >&2; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "Kommandot '$1' saknas i miljön."
}

# ---------------------------------------------------------------------------
# Inbäddade Node-hjälpare (0 externa npm-paket, bara Node stdlib)
# ---------------------------------------------------------------------------
ensure_helpers() {
  require_cmd node

  cat > "${BRIDGE_JS}.tmp" <<'EOF_BRIDGE'
#!/usr/bin/env node
// net-bridge.mjs — Minimal TCP-dialer & portkoll för Tailscale-proxyn (HTTP CONNECT / SOCKS5 / direct).
import net from 'node:net';

const [, , mode, ...args] = process.argv;
const proxySpec = (process.env.TUNNEL_PROXY || 'auto').trim();

function parseHostPort(raw, defaultPort) {
  const cleaned = raw.replace(/^(http|https|socks5|socks|auto):\/\//i, '');
  let auth = null;
  let hostPort = cleaned;
  const atIdx = cleaned.lastIndexOf('@');
  if (atIdx !== -1) {
    auth = cleaned.slice(0, atIdx);
    hostPort = cleaned.slice(atIdx + 1);
  }
  const slashIdx = hostPort.indexOf('/');
  if (slashIdx !== -1) hostPort = hostPort.slice(0, slashIdx);
  const colonIdx = hostPort.lastIndexOf(':');
  if (colonIdx === -1) return { host: hostPort, port: defaultPort, auth };
  return {
    host: hostPort.slice(0, colonIdx),
    port: Number(hostPort.slice(colonIdx + 1)) || defaultPort,
    auth,
  };
}

function connectDirect(targetHost, targetPort, timeoutMs) {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ host: targetHost, port: targetPort });
    let settled = false;
    const timer = setTimeout(() => {
      if (!settled) {
        settled = true;
        sock.destroy();
        reject(new Error(`Timeout mot ${targetHost}:${targetPort}`));
      }
    }, timeoutMs);
    sock.once('connect', () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({ socket: sock, leftover: Buffer.alloc(0) });
    });
    sock.once('error', (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(err);
    });
  });
}

function connectHttpProxy(proxy, targetHost, targetPort, timeoutMs) {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ host: proxy.host, port: proxy.port });
    let settled = false;
    let buf = Buffer.alloc(0);
    const finishErr = (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      sock.destroy();
      reject(err);
    };
    const timer = setTimeout(() => finishErr(new Error('HTTP-proxy timeout')), timeoutMs);

    sock.once('error', finishErr);
    sock.once('close', () => finishErr(new Error('HTTP-proxy stängde anslutningen före svar')));
    sock.once('connect', () => {
      let req = `CONNECT ${targetHost}:${targetPort} HTTP/1.1\r\nHost: ${targetHost}:${targetPort}\r\n`;
      if (proxy.auth) {
        req += `Proxy-Authorization: Basic ${Buffer.from(proxy.auth).toString('base64')}\r\n`;
      }
      req += '\r\n';
      sock.write(req);
    });

    const onData = (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      const idx = buf.indexOf('\r\n\r\n');
      if (idx === -1) {
        if (buf.length > 16384) finishErr(new Error('För stort HTTP-proxysvar'));
        return;
      }
      sock.removeListener('data', onData);
      const statusLine = buf.subarray(0, idx).toString('latin1').split('\r\n')[0] || '';
      if (!/^HTTP\/1\.[01]\s+200\b/.test(statusLine)) {
        finishErr(new Error(`HTTP-proxy nekade CONNECT: ${statusLine}`));
        return;
      }
      settled = true;
      clearTimeout(timer);
      resolve({ socket: sock, leftover: buf.subarray(idx + 4) });
    };
    sock.on('data', onData);
  });
}

function connectSocks5Proxy(proxy, targetHost, targetPort, timeoutMs) {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ host: proxy.host, port: proxy.port });
    let settled = false;
    let stage = 'greeting';
    let buf = Buffer.alloc(0);
    const finishErr = (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      sock.destroy();
      reject(err);
    };
    const timer = setTimeout(() => finishErr(new Error('SOCKS5-proxy timeout')), timeoutMs);

    sock.once('error', finishErr);
    sock.once('close', () => finishErr(new Error('SOCKS5-proxy stängde anslutningen')));
    sock.once('connect', () => sock.write(Buffer.from([0x05, 0x01, 0x00])));

    const sendConnect = () => {
      const portBuf = Buffer.alloc(2);
      portBuf.writeUInt16BE(targetPort, 0);
      if (net.isIPv4(targetHost)) {
        const ipBytes = Buffer.from(targetHost.split('.').map(Number));
        sock.write(Buffer.concat([Buffer.from([0x05, 0x01, 0x00, 0x01]), ipBytes, portBuf]));
      } else {
        const hostBuf = Buffer.from(targetHost, 'utf8');
        if (hostBuf.length > 255) return finishErr(new Error('Värdnamn för långt för SOCKS5'));
        sock.write(Buffer.concat([Buffer.from([0x05, 0x01, 0x00, 0x03, hostBuf.length]), hostBuf, portBuf]));
      }
    };

    const onData = (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      if (stage === 'greeting') {
        if (buf.length < 2) return;
        if (buf[0] !== 0x05 || buf[1] !== 0x00) {
          finishErr(new Error(`Inte SOCKS5 utan auth (svar: ${buf[0]},${buf[1]})`));
          return;
        }
        buf = buf.subarray(2);
        stage = 'connect';
        sendConnect();
      }
      if (stage === 'connect') {
        if (buf.length < 4) return;
        if (buf[0] !== 0x05 || buf[1] !== 0x00) {
          finishErr(new Error(`SOCKS5 CONNECT misslyckades (kod: ${buf[1]})`));
          return;
        }
        let need = 0;
        if (buf[3] === 0x01) need = 10;
        else if (buf[3] === 0x03) {
          if (buf.length < 5) return;
          need = 5 + buf[4] + 2;
        } else if (buf[3] === 0x04) need = 22;
        else return finishErr(new Error(`Okänd SOCKS5 ATYP: ${buf[3]}`));

        if (buf.length < need) return;
        sock.removeListener('data', onData);
        settled = true;
        clearTimeout(timer);
        resolve({ socket: sock, leftover: buf.subarray(need) });
      }
    };
    sock.on('data', onData);
  });
}

async function dial(targetHost, targetPort, timeoutMs = 8000) {
  const lower = proxySpec.toLowerCase();
  if (lower === 'direct' || lower === 'none' || lower === 'off' || lower === 'auto') {
    return connectDirect(targetHost, targetPort, timeoutMs);
  }
  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    return connectHttpProxy(parseHostPort(proxySpec, 3130), targetHost, targetPort, timeoutMs);
  }
  if (lower.startsWith('socks5://') || lower.startsWith('socks://')) {
    return connectSocks5Proxy(parseHostPort(proxySpec, 3130), targetHost, targetPort, timeoutMs);
  }
  const proxy = parseHostPort(proxySpec, 3130);
  try {
    return await connectHttpProxy(proxy, targetHost, targetPort, timeoutMs);
  } catch {
    return connectSocks5Proxy(proxy, targetHost, targetPort, timeoutMs);
  }
}

async function main() {
  if (mode === 'dial') {
    const [host, portStr] = args;
    const port = Number(portStr);
    if (!host || !port) process.exit(2);
    const { socket, leftover } = await dial(host, port, 10000);
    socket.on('error', () => process.exit(1));
    socket.on('close', () => process.exit(0));
    if (leftover.length > 0) process.stdout.write(leftover);
    socket.pipe(process.stdout);
    process.stdin.pipe(socket);
    process.stdin.on('end', () => socket.end());
    return;
  }

  if (mode === 'check') {
    const [host, portStr, timeoutStr] = args;
    const port = Number(portStr);
    const timeoutMs = Number(timeoutStr) || 4000;
    if (!host || !port) process.exit(2);
    const { socket } = await dial(host, port, timeoutMs);
    socket.destroy();
    process.exit(0);
  }

  console.error('Användning: net-bridge.mjs <dial|check> <host> <port>');
  process.exit(2);
}

main().catch((err) => {
  console.error(`[net-bridge] ${err.message}`);
  process.exit(1);
});
EOF_BRIDGE
  mv "${BRIDGE_JS}.tmp" "$BRIDGE_JS"
  chmod 700 "$BRIDGE_JS"

  cat > "${PROXY_JS}.tmp" <<'EOF_PROXY'
#!/usr/bin/env node
// auth-proxy.mjs — Beroendefri autentiseringsproxy framför ws-scrcpy-web på mobilen.
// Skyddar både HTTP och WebSocket-uppgraderingar med engångslösenord + HttpOnly-cookie,
// kontrollerar Origin mot Host (stoppar CSWSH), rate-limitar felaktiga försök och
// stänger ner hela sessionen automatiskt vid inaktivitet eller maxtid.
import http from 'node:http';
import net from 'node:net';
import crypto from 'node:crypto';
import fs from 'node:fs';

const LISTEN_PORT = Number(process.env.AUTH_PROXY_PORT || 8001);
const UPSTREAM_PORT = Number(process.env.WS_SCRCPY_PORT || 8000);
const UPSTREAM_HOST = '127.0.0.1';
const IDLE_MS = Math.max(1, Number(process.env.IDLE_MINUTES || 15)) * 60_000;
const MAX_MS = Math.max(5, Number(process.env.MAX_MINUTES || 60)) * 60_000;
const PASS_FILE = process.env.MUSE_PASS_FILE || '';
const COOKIE_NAME = 'muse_phone_sess';
const THEME_COOKIE = 'muse_theme';
const THEME_COOKIE_DOMAIN = (process.env.MUSE_THEME_COOKIE_DOMAIN || '').trim().toLowerCase();
const TAB_TITLE = process.env.MUSE_TAB_TITLE || 'Phone Remote';
const MAX_HTML_INJECT_BYTES = 2 * 1024 * 1024;

function loadPassword() {
  if (PASS_FILE) {
    const pw = fs.readFileSync(PASS_FILE, 'utf8').trim();
    try { fs.unlinkSync(PASS_FILE); } catch {}
    return pw;
  }
  return (process.env.MUSE_AUTH_PASS || '').trim();
}

const PASSWORD = loadPassword();
if (!PASSWORD || PASSWORD.length < 10) {
  console.error('[auth-proxy] FEL: Saknar giltigt engångslösenord (>= 10 tecken).');
  process.exit(1);
}

const PASSWORD_HASH = crypto.createHash('sha256').update(PASSWORD).digest();
const SESSION_TOKEN = crypto.randomBytes(32).toString('hex');
const SESSION_HASH = crypto.createHash('sha256').update(SESSION_TOKEN).digest();

const startedAt = Date.now();
let lastActivity = Date.now();
let activeWs = 0;
let failedAttempts = 0;
let lockedUntil = 0;
const MAX_TOTAL_FAILURES = 20;

function touch() { lastActivity = Date.now(); }

function safeEqualText(candidate, expectedHash) {
  if (typeof candidate !== 'string' || !candidate) return false;
  const h = crypto.createHash('sha256').update(candidate).digest();
  return crypto.timingSafeEqual(h, expectedHash);
}

function escapeHtml(text) {
  return String(text || '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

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

function stripProxyCookie(cookieHeader) {
  if (!cookieHeader) return '';
  return cookieHeader
    .split(';')
    .map((p) => p.trim())
    .filter((p) => p && !p.startsWith(`${COOKIE_NAME}=`) && !p.startsWith(`${THEME_COOKIE}=`))
    .join('; ');
}

function hasValidSession(req) {
  const cookies = parseCookies(req.headers.cookie);
  return safeEqualText(cookies[COOKIE_NAME] || '', SESSION_HASH);
}

function parseBoolParam(raw) {
  const v = String(raw || '').trim().toLowerCase();
  if (v === '1' || v === 'true' || v === 'dark' || v === 'studio:dark') return true;
  if (v === '0' || v === 'false' || v === 'light' || v === 'studio:light') return false;
  return null;
}

function resolveTheme(req) {
  const cookies = parseCookies(req.headers.cookie);
  const fromCookie = parseBoolParam(cookies[THEME_COOKIE]);
  let dark = fromCookie !== null ? fromCookie : true;
  let fromQuery = false;
  try {
    const u = new URL(req.url || '/', 'http://127.0.0.1');
    const qDark = parseBoolParam(u.searchParams.get('dark'));
    if (qDark !== null) {
      dark = qDark;
      fromQuery = true;
    }
  } catch {}
  return { dark, fromQuery };
}

function buildThemeCookieHeader(req, theme) {
  const domain = THEME_COOKIE_DOMAIN ? `; Domain=${THEME_COOKIE_DOMAIN}` : '';
  const secureFlag = isHttpsRequest(req) ? '; Secure' : '';
  return `${THEME_COOKIE}=${theme.dark ? 'dark' : 'light'}${domain}; Path=/; Max-Age=31536000; SameSite=Lax${secureFlag}`;
}

function appendSetCookie(headers, cookieStr) {
  const cur = headers['set-cookie'];
  if (!cur) headers['set-cookie'] = [cookieStr];
  else if (Array.isArray(cur)) headers['set-cookie'] = [...cur, cookieStr];
  else headers['set-cookie'] = [cur, cookieStr];
}

function normalizeHostPort(hostStr, protocol) {
  const raw = String(hostStr || '').trim().toLowerCase();
  if (!raw) return '';
  if (protocol === 'https:' && raw.endsWith(':443')) return raw.slice(0, -4);
  if (protocol === 'http:' && raw.endsWith(':80')) return raw.slice(0, -3);
  return raw;
}

function isSameOrigin(req, requireHeader) {
  const sfs = String(req.headers['sec-fetch-site'] || '').trim().toLowerCase();
  if (sfs === 'cross-site') return false;
  const origin = req.headers.origin;
  if (!origin) return !requireHeader;
  try {
    const u = new URL(origin);
    const reqHost = normalizeHostPort(req.headers.host, u.protocol);
    const origHost = normalizeHostPort(u.host, u.protocol);
    return Boolean(reqHost && origHost && reqHost === origHost);
  } catch {
    return false;
  }
}

function isHttpsRequest(req) {
  const xfp = String(req.headers['x-forwarded-proto'] || '').toLowerCase();
  if (xfp.includes('https')) return true;
  const cfv = String(req.headers['cf-visitor'] || '').toLowerCase();
  if (cfv.includes('"https"')) return true;
  const orig = String(req.headers.origin || '').toLowerCase();
  return orig.startsWith('https://');
}

function renderFaviconSvg(theme) {
  const dark = Boolean(theme.dark);
  const bg = dark ? '#202329' : '#fafaf9';
  const border = dark ? '#505660' : '#c7c7c8';
  const fg = dark ? '#f4f6f8' : '#18181a';
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect x="1.5" y="1.5" width="29" height="29" rx="7" fill="${bg}" stroke="${border}" stroke-width="2"/><rect x="10" y="6" width="12" height="20" rx="2.2" fill="none" stroke="${fg}" stroke-width="2"/><circle cx="16" cy="22" r="1.2" fill="${fg}"/></svg>`;
}

function renderLoginPage(theme, errorMsg = '') {
  const dark = Boolean(theme.dark);
  const iconQuery = dark ? '1' : '0';
  const errHtml = errorMsg
    ? `<div class="err" role="alert">${escapeHtml(errorMsg)}</div>`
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
<title>${escapeHtml(TAB_TITLE)}</title>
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
  html[data-dark="0"] .titlebar {
    min-height: 36px;
    padding: 6px 8px 6px 12px;
    border-bottom: 1px solid #d1d1d0;
    background: #fafaf9;
    color: #18181a;
  }
  html[data-dark="0"] .title-icon {
    background: #f0f0ef;
    color: #18181a;
    border-radius: 6px;
  }
  html[data-dark="0"] .ctrl { color: #56585e; }
  html[data-dark="0"] .win-body { background: #fafaf9; padding: 18px 20px 16px; }
  html[data-dark="0"] .intro { border-bottom: 1px solid #e2e2e0; }
  html[data-dark="0"] .app-badge {
    border: 1px solid #d1d1d0;
    border-radius: 9px;
    background: #ffffff;
    color: #18181a;
    box-shadow: 0 2px 8px rgba(0, 0, 0, 0.08);
  }
  html[data-dark="0"] .intro p { color: #66666b; }
  html[data-dark="0"] .field span { color: #2b2b30; }
  html[data-dark="0"] input[type="password"] {
    height: 32px;
    padding: 4px 10px;
    border: 1px solid #d1d1d0;
    border-radius: 7px;
    background: #ffffff;
    color: #18181a;
  }
  html[data-dark="0"] input[type="password"]:focus-visible {
    outline: 1px dotted #5d626b;
    outline-offset: 2px;
  }
  html[data-dark="0"] .btn-primary {
    min-width: 96px;
    height: 30px;
    padding: 0 14px;
    border: 1px solid #c9c9ca;
    border-radius: 7px;
    background: #f6f6f5;
    color: #18181a;
    font-weight: 500;
  }
  html[data-dark="0"] .btn-primary:hover { background: #e8e8e7; }
  html[data-dark="0"] .err {
    border: 1px solid #d49ba4;
    border-radius: 7px;
    background: #fdf2f3;
    color: #8c1d30;
  }
  html[data-dark="0"] .statusbar {
    padding: 6px 12px;
    border-top: 1px solid #d1d1d0;
    background: #f0f0ef;
    color: #66666b;
  }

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
  html[data-dark="1"] .titlebar {
    min-height: 36px;
    padding: 6px 8px 6px 12px;
    border-bottom: 1px solid #3c4149;
    background: #202329;
    color: #f4f6f8;
  }
  html[data-dark="1"] .title-icon {
    background: #2a2e35;
    color: #f4f6f8;
    border-radius: 6px;
  }
  html[data-dark="1"] .ctrl { color: #b9bec7; }
  html[data-dark="1"] .win-body { background: #1c1e22; padding: 18px 20px 16px; }
  html[data-dark="1"] .intro { border-bottom: 1px solid #30343c; }
  html[data-dark="1"] .app-badge {
    border: 1px solid #505660;
    border-radius: 9px;
    background: #30343b;
    color: #f4f6f8;
    box-shadow: 0 5px 14px rgba(0, 0, 0, 0.28), inset 0 1px rgba(255, 255, 255, 0.045);
  }
  html[data-dark="1"] .intro p { color: #b9bec7; }
  html[data-dark="1"] .field span { color: #d5d9e0; }
  html[data-dark="1"] input[type="password"] {
    height: 32px;
    padding: 4px 10px;
    border: 1px solid #53555b;
    border-radius: 7px;
    background: #292a2e;
    color: #ffffff;
  }
  html[data-dark="1"] input[type="password"]::placeholder { color: #8c919b; }
  html[data-dark="1"] input[type="password"]:focus-visible {
    outline: 1px dotted #aab2c0;
    outline-offset: 2px;
  }
  html[data-dark="1"] .btn-primary {
    min-width: 96px;
    height: 30px;
    padding: 0 14px;
    border: 1px solid #53555b;
    border-radius: 7px;
    background: #292a2e;
    color: #f4f6f8;
    font-weight: 500;
  }
  html[data-dark="1"] .btn-primary:hover {
    border-color: #676b74;
    background: #353941;
  }
  html[data-dark="1"] .err {
    border: 1px solid #6b353f;
    border-radius: 7px;
    background: #2b1d20;
    color: #f0b5bf;
  }
  html[data-dark="1"] .statusbar {
    padding: 6px 12px;
    border-top: 1px solid #3c4149;
    background: #202329;
    color: #b9bec7;
  }

  /* ---- Shared Structural Layout ---- */
  .win {
    width: min(430px, calc(100vw - 24px));
    overflow: hidden;
  }
  .titlebar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    user-select: none;
  }
  .title-left {
    display: flex;
    align-items: center;
    gap: 7px;
    min-width: 0;
  }
  .title-icon {
    display: inline-grid;
    place-items: center;
    width: 18px;
    height: 18px;
    flex: 0 0 auto;
  }
  .title-icon svg { width: 12px; height: 12px; }
  .title-text {
    font-size: 12px;
    font-weight: 600;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .win-controls {
    display: flex;
    align-items: center;
    gap: 4px;
    flex: 0 0 auto;
  }
  .ctrl {
    display: inline-grid;
    place-items: center;
    width: 22px;
    height: 20px;
  }
  .ctrl svg { width: 10px; height: 10px; }
  .intro {
    display: flex;
    align-items: center;
    gap: 12px;
    padding-bottom: 13px;
    margin-bottom: 14px;
  }
  .app-badge {
    display: grid;
    place-items: center;
    width: 38px;
    height: 38px;
    flex: 0 0 auto;
  }
  .app-badge svg { width: 19px; height: 19px; }
  .intro-copy { min-width: 0; }
  .intro h1 { margin: 0 0 2px; font-size: 14px; font-weight: 600; line-height: 1.25; }
  .intro p { margin: 0; font-size: 12px; line-height: 1.38; }
  form { display: grid; gap: 11px; }
  .field {
    display: grid;
    grid-template-columns: 88px minmax(0, 1fr);
    align-items: center;
    gap: 8px;
    font-size: 12px;
  }
  input[type="password"] {
    width: 100%;
    min-width: 0;
    font: inherit;
    font-size: 13px;
  }
  .actions {
    display: flex;
    justify-content: flex-end;
    margin-top: 2px;
  }
  .btn-primary {
    font: inherit;
    font-size: 12px;
    cursor: pointer;
  }
  .err {
    padding: 7px 9px;
    font-size: 11.5px;
    line-height: 1.35;
  }
  .statusbar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 10px;
    font-size: 11px;
  }
  .status-note {
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .theme-links {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    flex: 0 0 auto;
  }
  .theme-links a {
    color: inherit;
    text-decoration: none;
    opacity: 0.85;
  }
  .theme-links a:hover {
    text-decoration: underline;
    opacity: 1;
  }
  @media (max-width: 440px) {
    .field { grid-template-columns: 1fr; gap: 5px; }
    .statusbar { flex-wrap: wrap; }
  }
</style>
</head>
<body>
  <main class="win" aria-labelledby="win-title">
    <header class="titlebar">
      <span class="title-left">
        <span class="title-icon">${phoneSvg}</span>
        <span id="win-title" class="title-text">${escapeHtml(TAB_TITLE)}</span>
      </span>
      ${winControls}
    </header>
    <div class="win-body">
      <div class="intro">
        <div class="app-badge">${phoneSvg}</div>
        <div class="intro-copy">
          <h1>${escapeHtml(TAB_TITLE)}</h1>
          <p>Enter the one-time password to connect.</p>
        </div>
      </div>
      <form method="POST" action="/__muse_auth">
        ${errHtml}
        <label class="field" for="pw">
          <span>Password:</span>
          <input id="pw" type="password" name="password" placeholder="One-time password" autocomplete="off" autofocus required>
        </label>
        <div class="actions">
          <button type="submit" class="btn-primary">Connect</button>
        </div>
      </form>
    </div>
    <footer class="statusbar">
      <span class="status-note">One-time session · auto-closes</span>
      <nav class="theme-links" aria-label="Theme">
        <a href="/__muse_theme?dark=${dark ? '0' : '1'}">${dark ? 'Light' : 'Dark'}</a>
      </nav>
    </footer>
  </main>
</body>
</html>`;
}

function renderWsScrcpyThemeCss(theme) {
  const dark = Boolean(theme.dark);

  const sharedLayout = `
/* Hide unrelated LAN discovery / self-hosted banners & redundant theme button on remote stream */
.home-section,
.admin-scope-banner,
.first-run-banner,
.bookmark-reminder-banner,
.top-bar-indicators,
.theme-toggle {
  display: none !important;
}

/* Center device window just like the login window (only on list view, never on stream view) */
body.list {
  min-height: 100svh;
  display: grid;
  place-items: center;
  padding: 24px 16px;
  box-sizing: border-box;
  -webkit-font-smoothing: antialiased;
}
body.list .page-container {
  width: min(440px, 100%);
  padding: 0;
  margin: 0 auto;
}
body.list #devices {
  width: 100%;
  padding: 0;
  margin: 0;
  overflow: hidden;
}
#devices .device-list > div {
  display: block;
}
#devices .tracker-name {
  margin: 0;
  user-select: none;
  display: flex;
  align-items: center;
  justify-content: space-between;
}
#devices .empty-state-card {
  border: 0;
  border-radius: 0;
  padding: 28px 20px;
  margin: 0;
}

/* Clean window body instead of nested card + neon left stripe */
#devices .device-list div.device {
  border: 0;
  border-left: 0 !important;
  border-radius: 0;
  padding: 18px 20px 20px;
  margin: 0;
  box-shadow: none !important;
}
#devices .device-list div.device.active .device-name-text::before {
  content: "";
  display: inline-block;
  width: 7px;
  height: 7px;
  border-radius: 50%;
  background: var(--online-dot, #4ade80);
  margin-right: 7px;
  vertical-align: middle;
}

/* Clean device metadata table */
#devices table.device-info {
  width: 100%;
  border-collapse: collapse;
  margin: 0 0 16px;
  font-size: 12.5px;
}
#devices .device-info td {
  padding: 4px 0;
  vertical-align: middle;
}
#devices .device-info td.device-label {
  padding-right: 18px;
  font-size: 12px;
}
#devices .device-info tr:first-child td:last-child {
  font-size: 14px;
  font-weight: 600;
}
#devices .device-name-text {
  font-size: 14px;
  font-weight: 600;
}
#devices .device-serial {
  font-family: var(--font-mono);
  font-size: 12px;
}

/* Replace harsh 2x2 table grid with clean full-bleed button layout */
#devices .device-list div.device .services {
  display: grid;
  grid-template-columns: 1fr 1fr;
  grid-template-rows: auto;
  grid-auto-flow: dense;
  gap: 8px;
  border: 0;
  margin: 0;
  padding: 14px 0 0;
  border-top: 1px solid var(--win-divider);
}
#devices .device-list div.device .services > .desc-block {
  border: 0 !important;
  padding: 0;
  margin: 0;
  height: auto;
  display: flex;
  overflow: visible;
}
#devices .device-list div.device .services > .desc-block:has(:disabled) {
  display: none;
}
#devices .device-list div.device .services > .desc-block:has(a.link-stream) {
  grid-column: 1 / -1;
  order: -1;
}
#devices .device-list div.desc-block .action-button,
#devices .device-list div.desc-block a {
  width: 100%;
  min-height: 32px;
  padding: 0 12px;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  text-decoration: none;
  font-size: 12.5px;
  font-weight: 500;
  box-sizing: border-box;
  transition: background-color 0.12s, border-color 0.12s, color 0.12s;
}
#devices .device-list div.desc-block a.link-stream {
  min-height: 36px;
  font-weight: 600;
}

/* Clean secondary utility row (disconnect / turn off) */
#devices .device-list div.device .device-actions {
  display: grid;
  grid-template-columns: 1fr 1fr;
  gap: 8px;
  border: 0;
  margin-top: 10px;
  padding-top: 10px;
  border-top: 1px solid var(--win-divider);
}
#devices .device-list div.device .device-actions > .action-cell {
  border: 0 !important;
  padding: 0;
  height: auto;
  display: flex;
}
#devices .device-list .disconnect-btn,
#devices .device-list .sleep-wake-btn {
  width: 100%;
  min-width: 0;
  min-height: 30px;
  padding: 0 10px;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  font-size: 12px;
  font-weight: 500;
  box-sizing: border-box;
  transition: background-color 0.12s, border-color 0.12s, color 0.12s;
}

/* Settings gear button in top-right */
.settings-header {
  right: 14px;
  top: 14px;
  width: 32px;
  height: 32px;
}

/* Match modal windows (stream, file browser, config, settings) to active theme */
dialog.modal::backdrop {
  background: rgba(0, 0, 0, 0.52);
}
dialog.modal .modal-header {
  padding: 8px 12px;
}
dialog.modal .modal-title {
  font-size: 12.5px;
  font-weight: 600;
}
dialog.modal .modal-header-controls {
  gap: 8px;
}
dialog.connect-modal .modal-frame {
  position: relative;
  max-height: 98vh;
  max-width: 98vw;
}
dialog.connect-modal .modal-header {
  cursor: move;
  touch-action: none;
  user-select: none;
}
dialog.connect-modal .modal-body {
  background: #0d0e10;
  min-height: 0;
}
dialog.connect-modal .control-buttons-list {
  overflow-y: auto;
  max-height: 100%;
  scrollbar-width: thin;
}
.muse-resize-bar {
  display: inline-flex;
  align-items: center;
  gap: 3px;
  margin-right: 4px;
}
.muse-resize-btn {
  display: inline-grid;
  place-items: center;
  min-width: 22px;
  height: 21px;
  padding: 0 5px;
  font-size: 11px;
  line-height: 1;
  font-weight: 600;
  cursor: pointer;
  user-select: none;
}
.muse-resize-pct {
  min-width: 36px;
  font-variant-numeric: tabular-nums;
}
.muse-resize-grip {
  position: absolute;
  right: 0;
  bottom: 0;
  width: 16px;
  height: 16px;
  z-index: 20;
  cursor: nwse-resize;
  touch-action: none;
  opacity: 0.72;
}
.muse-resize-grip:hover { opacity: 1; }
`;

  if (dark) {
    return `/* Studio Matte Dark */
:root, :root[data-theme="dark"], :root[data-theme="light"] {
  color-scheme: dark;
  --main-bg-color: #141518;
  --stream-bg-color: #0d0e10;
  --header-bg-color: #202329;
  --controls-bg-color: rgba(28, 30, 34, 0.94);
  --control-buttons-bg-color: #202329;
  --svg-button-fill: #f4f6f8;
  --svg-checkbox-bg-color: #9ba3b0;
  --text-color: #f4f6f8;
  --text-color-light: #a6acb8;
  --text-shadow-color: transparent;
  --url-color: #9aa0aa;
  --accent-color: #c8cdd6;
  --accent-rgb: 200, 205, 214;
  --info-color: #aab2c0;
  --warning-color: #c89b54;
  --danger-color: #d9828b;
  --danger-hover-bg: rgba(217, 130, 139, 0.12);
  --success-color: #6bc48c;
  --success-hover-bg: rgba(107, 196, 140, 0.12);
  --link-color: #e4e7ed;
  --link-color-light: #b9bec7;
  --link-color-visited: #c8cdd6;
  --button-text-color: #f4f6f8;
  --button-border-color: #4f545e;
  --border-muted: #3c4149;
  --modal-divider: #3c4149;
  --settings-card-bg: #22252a;
  --device-border-color: #3c4149;
  --device-list-default-color: #1c1e22;
  --device-list-hover-color: #2b2f36;
  --section-border-color: #41464f;
  --win-divider: #2e323a;
  --online-dot: #5ec285;
}
${sharedLayout}
body {
  font-family: Inter, "SF Pro Text", "Segoe UI", sans-serif;
  background: radial-gradient(circle at 72% 10%, #303033 0%, #18181a 55%, #09090a 100%);
}
body.stream { background: var(--stream-bg-color); }
body.list #devices {
  border: 1px solid #41464f;
  border-radius: 14px;
  background: rgba(28, 30, 34, 0.97);
  box-shadow: 0 22px 65px rgba(0, 0, 0, 0.48), 0 0 0 1px rgba(255, 255, 255, 0.025);
}
#devices .tracker-name {
  padding: 11px 14px;
  font-size: 12px;
  font-weight: 600;
  background: #202329;
  border-bottom: 1px solid #3c4149;
  color: #f4f6f8;
}
#devices .device-list, #devices .device-list button, #devices .device-list a {
  font-family: Inter, "SF Pro Text", "Segoe UI", sans-serif;
}
#devices .device-list div.device { background: #1c1e22; }
#devices .device-list div.desc-block .action-button,
#devices .device-list div.desc-block a {
  border: 1px solid #4b505a;
  border-radius: 7px;
  background: #262930;
  color: #e8ebf0;
}
#devices .device-list div.desc-block .action-button:hover,
#devices .device-list div.desc-block a:hover {
  border-color: #636975;
  background: #31353e;
}
#devices .device-list div.desc-block a.link-stream {
  border-color: #626874;
  background: #32363f;
  color: #ffffff;
}
#devices .device-list div.desc-block a.link-stream:hover {
  border-color: #79808f;
  background: #3d424d;
}
#devices .device-list .disconnect-btn,
#devices .device-list .sleep-wake-btn {
  border: 1px solid #3f444d;
  border-radius: 7px;
  background: #22252b;
  color: #b9bec7;
}
#devices .device-list .disconnect-btn:hover:not(:disabled),
#devices .device-list .sleep-wake-btn.state-on:hover:not(:disabled) {
  border-color: #7c474f;
  background: #2e2023;
  color: #f0b5bf;
}
#devices .device-list .sleep-wake-btn.state-off:hover:not(:disabled) {
  border-color: #426d54;
  background: #1f2d25;
  color: #a9e4bf;
}
.settings-header {
  border: 1px solid #41464f;
  border-radius: 8px;
  background: #202329;
  color: #b9bec7;
}
.settings-header:hover { background: #2d3139; color: #f4f6f8; }
dialog.modal .modal-frame {
  font-family: Inter, "SF Pro Text", "Segoe UI", sans-serif;
  border: 1px solid #41464f;
  border-radius: 14px;
  background: #1c1e22;
  color: #f4f6f8;
  box-shadow: 0 22px 65px rgba(0, 0, 0, 0.55);
}
dialog.modal .modal-header {
  background: #202329;
  border-bottom: 1px solid #3c4149;
}
.muse-resize-btn {
  border: 1px solid #454a54;
  border-radius: 5px;
  background: #292d35;
  color: #e4e7ed;
}
.muse-resize-btn:hover { background: #363b45; border-color: #5d6472; }
.muse-resize-grip {
  background: linear-gradient(135deg, transparent 48%, #7b8290 48% 58%, transparent 58% 68%, #7b8290 68% 78%, transparent 78%);
}
dialog.modal .modal-frame button,
dialog.modal .modal-frame select,
dialog.modal .modal-frame input {
  font-family: Inter, "SF Pro Text", "Segoe UI", sans-serif;
}
`;
  }

  return `/* Studio Matte Light */
:root, :root[data-theme="dark"], :root[data-theme="light"] {
  color-scheme: light;
  --main-bg-color: #f2f2f0;
  --stream-bg-color: #e9e9e6;
  --header-bg-color: #fafaf9;
  --controls-bg-color: rgba(250, 250, 249, 0.95);
  --control-buttons-bg-color: #fafaf9;
  --svg-button-fill: #18181a;
  --svg-checkbox-bg-color: #4a4d54;
  --text-color: #18181a;
  --text-color-light: #66666b;
  --text-shadow-color: transparent;
  --url-color: #66666b;
  --accent-color: #242529;
  --accent-rgb: 36, 37, 41;
  --info-color: #494d55;
  --warning-color: #9a6320;
  --danger-color: #9f2d3c;
  --danger-hover-bg: rgba(159, 45, 60, 0.08);
  --success-color: #247846;
  --success-hover-bg: rgba(36, 120, 70, 0.08);
  --link-color: #18181a;
  --link-color-light: #5c5f66;
  --link-color-visited: #5c5f66;
  --button-text-color: #18181a;
  --button-border-color: #d1d1d0;
  --border-muted: #d1d1d0;
  --modal-divider: #d1d1d0;
  --settings-card-bg: #f0f0ef;
  --device-border-color: #d1d1d0;
  --device-list-default-color: #fafaf9;
  --device-list-hover-color: #ececeb;
  --section-border-color: #c7c7c8;
  --win-divider: #e3e3e1;
  --online-dot: #2f9659;
}
${sharedLayout}
body {
  font-family: Inter, "SF Pro Text", "Segoe UI", sans-serif;
  background: radial-gradient(circle at 78% 10%, #ffffff 0%, #f4f4f2 58%, #e7e7e4 100%);
}
body.stream { background: var(--stream-bg-color); }
body.list #devices {
  border: 1px solid #c7c7c8;
  border-radius: 14px;
  background: rgba(250, 250, 249, 0.96);
  box-shadow: 0 18px 55px rgba(0, 0, 0, 0.16), 0 2px 8px rgba(0, 0, 0, 0.08);
}
#devices .tracker-name {
  padding: 11px 14px;
  font-size: 12px;
  font-weight: 600;
  background: #fafaf9;
  border-bottom: 1px solid #d1d1d0;
  color: #18181a;
}
#devices .device-list, #devices .device-list button, #devices .device-list a {
  font-family: Inter, "SF Pro Text", "Segoe UI", sans-serif;
}
#devices .device-list div.device { background: #fafaf9; }
#devices .device-list div.desc-block .action-button,
#devices .device-list div.desc-block a {
  border: 1px solid #cfcfce;
  border-radius: 7px;
  background: #f5f5f4;
  color: #18181a;
}
#devices .device-list div.desc-block .action-button:hover,
#devices .device-list div.desc-block a:hover {
  border-color: #b7b7b6;
  background: #e9e9e7;
}
#devices .device-list div.desc-block a.link-stream {
  border-color: #202023;
  background: #222225;
  color: #ffffff;
}
#devices .device-list div.desc-block a.link-stream:hover {
  background: #333338;
}
#devices .device-list .disconnect-btn,
#devices .device-list .sleep-wake-btn {
  border: 1px solid #d5d5d3;
  border-radius: 7px;
  background: #f6f6f5;
  color: #55555a;
}
#devices .device-list .disconnect-btn:hover:not(:disabled),
#devices .device-list .sleep-wake-btn.state-on:hover:not(:disabled) {
  border-color: #d49ba4;
  background: #fdf2f3;
  color: #8c1d30;
}
#devices .device-list .sleep-wake-btn.state-off:hover:not(:disabled) {
  border-color: #94c7a7;
  background: #eff9f2;
  color: #1e6b3d;
}
.settings-header {
  border: 1px solid #c7c7c8;
  border-radius: 8px;
  background: #fafaf9;
  color: #55555a;
}
.settings-header:hover { background: #ebebea; color: #18181a; }
dialog.modal .modal-frame {
  font-family: Inter, "SF Pro Text", "Segoe UI", sans-serif;
  border: 1px solid #c7c7c8;
  border-radius: 14px;
  background: #fafaf9;
  color: #18181a;
  box-shadow: 0 18px 55px rgba(0, 0, 0, 0.2);
}
dialog.modal .modal-header {
  background: #f4f4f2;
  border-bottom: 1px solid #d1d1d0;
}
.muse-resize-btn {
  border: 1px solid #c9c9ca;
  border-radius: 5px;
  background: #ffffff;
  color: #18181a;
}
.muse-resize-btn:hover { background: #e9e9e7; }
.muse-resize-grip {
  background: linear-gradient(135deg, transparent 48%, #77777d 48% 58%, transparent 58% 68%, #77777d 68% 78%, transparent 78%);
}
dialog.modal .modal-frame button,
dialog.modal .modal-frame select,
dialog.modal .modal-frame input {
  font-family: Inter, "SF Pro Text", "Segoe UI", sans-serif;
}
`;
}

function renderStreamResizeJs() {
  return `(() => {
  const STORAGE_KEY = 'muse-phone-stream-vh';
  const MIN_PCT = 40;
  const MAX_PCT = 98;
  const DEFAULT_PCT = 90;

  function clampPct(v) {
    const n = Math.round(Number(v));
    if (!Number.isFinite(n)) return DEFAULT_PCT;
    return Math.max(MIN_PCT, Math.min(MAX_PCT, n));
  }

  let currentPct = DEFAULT_PCT;
  try {
    const saved = localStorage.getItem(STORAGE_KEY);
    if (saved) currentPct = clampPct(saved);
  } catch {}

  function readVideoDims(videoCanvas) {
    if (!videoCanvas) return { cw: 0, ch: 0 };
    const parent = videoCanvas.parentElement;
    if (parent) {
      const vw = parseFloat(parent.style.getPropertyValue('--video-width'));
      const vh = parseFloat(parent.style.getPropertyValue('--video-height'));
      if (vw > 0 && vh > 0) return { cw: vw, ch: vh };
    }
    if (videoCanvas.hasAttribute('width') && videoCanvas.hasAttribute('height')) {
      const cw = videoCanvas.width || 0;
      const ch = videoCanvas.height || 0;
      if (cw > 0 && ch > 0) return { cw, ch };
    }
    return { cw: 0, ch: 0 };
  }

  function applyDialog(dialog) {
    if (!dialog || !dialog.open) return;
    const frame = dialog.querySelector('.modal-frame');
    const videoCanvas = dialog.querySelector('.video-layer');
    const touchCanvas = dialog.querySelector('.touch-layer');
    const header = dialog.querySelector('.modal-header');
    const toolbar = dialog.querySelector('.control-buttons-list');
    const pctBtn = dialog.querySelector('.muse-resize-pct');
    const nextLabel = currentPct + '%';
    if (pctBtn && pctBtn.textContent !== nextLabel) pctBtn.textContent = nextLabel;
    if (!frame || !videoCanvas) return;

    const { cw, ch } = readVideoDims(videoCanvas);
    const headerH = header ? Math.ceil(header.getBoundingClientRect().height) : 38;
    const toolbarW = toolbar ? Math.ceil(toolbar.getBoundingClientRect().width) : 60;
    const availH = Math.max(200, window.innerHeight * 0.98 - headerH - 8);
    const availW = Math.max(160, window.innerWidth * 0.98 - toolbarW - 12);
    const targetH = Math.max(200, Math.min(availH, Math.round((window.innerHeight * currentPct) / 100) - headerH));

    const layers = [videoCanvas, touchCanvas].filter(Boolean);
    if (cw > 0 && ch > 0) {
      let finalH = targetH;
      let finalW = Math.round(finalH * (cw / ch));
      if (finalW > availW) {
        finalW = Math.round(availW);
        finalH = Math.round(finalW * (ch / cw));
      }
      const wPx = finalW + 'px';
      const hPx = finalH + 'px';
      for (const el of layers) {
        if (el.style.width !== wPx) el.style.width = wPx;
        if (el.style.height !== hPx) el.style.height = hPx;
        if (el.style.maxWidth !== 'none') el.style.maxWidth = 'none';
        if (el.style.maxHeight !== 'none') el.style.maxHeight = 'none';
      }
      if (toolbar && toolbar.style.maxHeight !== hPx) toolbar.style.maxHeight = hPx;
    } else {
      const mwPx = Math.round(availW) + 'px';
      const mhPx = Math.round(targetH) + 'px';
      for (const el of layers) {
        if (el.style.width !== '') el.style.width = '';
        if (el.style.height !== '') el.style.height = '';
        if (el.style.maxWidth !== mwPx) el.style.maxWidth = mwPx;
        if (el.style.maxHeight !== mhPx) el.style.maxHeight = mhPx;
      }
      if (toolbar && toolbar.style.maxHeight !== mhPx) toolbar.style.maxHeight = mhPx;
    }
  }

  let rafApply = 0;
  function scheduleApplyAll() {
    if (rafApply) return;
    rafApply = requestAnimationFrame(() => {
      rafApply = 0;
      document.querySelectorAll('dialog.connect-modal').forEach(applyDialog);
    });
  }

  function savePct(v) {
    currentPct = clampPct(v);
    try { localStorage.setItem(STORAGE_KEY, String(currentPct)); } catch {}
    scheduleApplyAll();
  }

  function enhanceDialog(dialog) {
    if (!dialog || dialog.dataset.museResizeBound === '1') return;
    const frame = dialog.querySelector('.modal-frame');
    const controls = dialog.querySelector('.modal-header-controls');
    if (!frame || !controls) return;
    dialog.dataset.museResizeBound = '1';

    const bar = document.createElement('div');
    bar.className = 'muse-resize-bar';

    const mkBtn = (label, title, cls, onClick) => {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'muse-resize-btn' + (cls ? ' ' + cls : '');
      b.textContent = label;
      b.title = title;
      b.addEventListener('click', (e) => { e.stopPropagation(); onClick(); });
      return b;
    };

    bar.appendChild(mkBtn('\u2212', 'Smaller window', '', () => savePct(currentPct - 10)));
    bar.appendChild(mkBtn(currentPct + '%', 'Reset size (90%)', 'muse-resize-pct', () => savePct(DEFAULT_PCT)));
    bar.appendChild(mkBtn('+', 'Larger window', '', () => savePct(currentPct + 10)));
    controls.prepend(bar);

    const grip = document.createElement('div');
    grip.className = 'muse-resize-grip';
    grip.title = 'Drag to resize (double-click to reset)';
    grip.addEventListener('dblclick', (e) => { e.stopPropagation(); savePct(DEFAULT_PCT); });

    let dragging = false;
    let startY = 0;
    let startX = 0;
    let startH = 0;
    let startW = 0;
    let aspect = 0.5;
    let headerH = 38;

    const header = dialog.querySelector('.modal-header');
    if (header) {
      let moving = false;
      let moveStartX = 0;
      let moveStartY = 0;
      let origLeft = 0;
      let origTop = 0;

      const clampPos = (x, y) => {
        const r = frame.getBoundingClientRect();
        const minX = Math.min(8, 80 - r.width);
        const maxX = Math.max(8, window.innerWidth - 80);
        const minY = 4;
        const maxY = Math.max(4, window.innerHeight - 40);
        return {
          x: Math.round(Math.max(minX, Math.min(maxX, x))),
          y: Math.round(Math.max(minY, Math.min(maxY, y))),
        };
      };

      header.addEventListener('dblclick', (e) => {
        if (e.target && e.target.closest && e.target.closest('button, .muse-resize-bar')) return;
        delete dialog.dataset.museMoved;
        dialog.style.margin = '';
        dialog.style.left = '';
        dialog.style.top = '';
      });

      header.addEventListener('pointerdown', (e) => {
        if (e.button !== 0) return;
        if (e.target && e.target.closest && e.target.closest('button, .muse-resize-bar')) return;
        e.preventDefault();
        const rect = dialog.getBoundingClientRect();
        origLeft = rect.left;
        origTop = rect.top;
        moveStartX = e.clientX;
        moveStartY = e.clientY;
        dialog.dataset.museMoved = '1';
        dialog.style.margin = '0';
        dialog.style.left = Math.round(origLeft) + 'px';
        dialog.style.top = Math.round(origTop) + 'px';
        moving = true;
        header.setPointerCapture(e.pointerId);
      });

      header.addEventListener('pointermove', (e) => {
        if (!moving) return;
        const pos = clampPos(origLeft + (e.clientX - moveStartX), origTop + (e.clientY - moveStartY));
        dialog.style.left = pos.x + 'px';
        dialog.style.top = pos.y + 'px';
      });

      const endMove = (e) => {
        if (!moving) return;
        moving = false;
        try { header.releasePointerCapture(e.pointerId); } catch {}
      };
      header.addEventListener('pointerup', endMove);
      header.addEventListener('pointercancel', endMove);
    }

    grip.addEventListener('pointerdown', (e) => {
      e.preventDefault();
      e.stopPropagation();
      const vc = dialog.querySelector('.video-layer');
      const hdr = dialog.querySelector('.modal-header');
      headerH = hdr ? Math.ceil(hdr.getBoundingClientRect().height) : 38;
      const rect = vc ? vc.getBoundingClientRect() : frame.getBoundingClientRect();
      startY = e.clientY;
      startX = e.clientX;
      startH = rect.height;
      startW = rect.width;
      const { cw, ch } = readVideoDims(vc);
      aspect = (cw > 0 && ch > 0) ? (cw / ch) : (startW / Math.max(1, startH));
      dragging = true;
      grip.setPointerCapture(e.pointerId);
    });

    grip.addEventListener('pointermove', (e) => {
      if (!dragging) return;
      const factor = dialog.dataset.museMoved === '1' ? 1 : 2;
      const dy = e.clientY - startY;
      const dx = e.clientX - startX;
      const hFromY = startH + dy * factor;
      const hFromX = (startW + dx * factor) / Math.max(0.2, aspect);
      const nextVideoH = Math.abs(dy) >= Math.abs(dx) ? hFromY : hFromX;
      const nextPct = clampPct(((nextVideoH + headerH) / Math.max(1, window.innerHeight)) * 100);
      if (nextPct !== currentPct) {
        currentPct = nextPct;
        scheduleApplyAll();
      }
    });

    const endDrag = (e) => {
      if (!dragging) return;
      dragging = false;
      try { grip.releasePointerCapture(e.pointerId); } catch {}
      savePct(currentPct);
    };
    grip.addEventListener('pointerup', endDrag);
    grip.addEventListener('pointercancel', endDrag);
    frame.appendChild(grip);

    // Watch canvas width/height attributes + .video --video-width/--video-height style updates (throttled via rAF)
    const dimObs = new MutationObserver(scheduleApplyAll);
    const bindMediaWatch = () => {
      const vc = dialog.querySelector('.video-layer');
      if (vc && vc.dataset.museCanvasWatched !== '1') {
        vc.dataset.museCanvasWatched = '1';
        dimObs.observe(vc, { attributes: true, attributeFilter: ['width', 'height'] });
        if (vc.parentElement && vc.parentElement.dataset.museBoxWatched !== '1') {
          vc.parentElement.dataset.museBoxWatched = '1';
          dimObs.observe(vc.parentElement, { attributes: true, attributeFilter: ['style'] });
        }
        scheduleApplyAll();
      }
    };
    bindMediaWatch();
    const innerObs = new MutationObserver((records) => {
      for (const rec of records) {
        if (rec.target && rec.target.closest && rec.target.closest('.muse-resize-bar')) continue;
        bindMediaWatch();
        scheduleApplyAll();
        break;
      }
    });
    const bodyEl = dialog.querySelector('.modal-body') || dialog;
    innerObs.observe(bodyEl, { childList: true, subtree: true });
    scheduleApplyAll();
  }

  let rafScan = 0;
  function scheduleScan() {
    if (rafScan) return;
    rafScan = requestAnimationFrame(() => {
      rafScan = 0;
      document.querySelectorAll('dialog.connect-modal').forEach(enhanceDialog);
    });
  }

  const rootObs = new MutationObserver(scheduleScan);
  const start = () => {
    scheduleScan();
    if (document.body) {
      rootObs.observe(document.body, { childList: true, attributes: true, subtree: true, attributeFilter: ['class', 'open'] });
    }
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start);
  else start();
  window.addEventListener('resize', scheduleApplyAll);
})();
`;
}

function buildUpstreamHeaders(reqHeaders, { isUpgrade = false, stripEncoding = false } = {}) {
  const drop = new Set([
    'host', 'origin', 'referer', 'cookie',
    'x-forwarded-for', 'x-forwarded-host', 'x-forwarded-proto', 'forwarded',
    'x-real-ip', 'x-original-host',
    'cf-connecting-ip', 'true-client-ip', 'cf-ray', 'cf-visitor', 'cf-ipcountry',
  ]);
  if (stripEncoding) drop.add('accept-encoding');
  const out = {};
  for (const [k, v] of Object.entries(reqHeaders)) {
    const lk = k.toLowerCase();
    if (drop.has(lk) || v === undefined) continue;
    out[k] = v;
  }
  out.host = `${UPSTREAM_HOST}:${UPSTREAM_PORT}`;
  if (reqHeaders.origin) {
    out.origin = `http://${UPSTREAM_HOST}:${UPSTREAM_PORT}`;
  }
  if (reqHeaders.referer) {
    try {
      const ref = new URL(reqHeaders.referer);
      out.referer = `http://${UPSTREAM_HOST}:${UPSTREAM_PORT}${ref.pathname}${ref.search}`;
    } catch {}
  }
  const cleanCookie = stripProxyCookie(reqHeaders.cookie);
  if (cleanCookie) out.cookie = cleanCookie;
  if (isUpgrade) {
    out.connection = reqHeaders.connection || 'Upgrade';
    out.upgrade = reqHeaders.upgrade || 'websocket';
  }
  return out;
}

function rewriteLocation(loc, req) {
  if (!loc) return loc;
  const localPrefix = new RegExp(`^https?://(127\\.0\\.0\\.1|localhost):${UPSTREAM_PORT}`, 'i');
  if (localPrefix.test(loc)) {
    const proto = isHttpsRequest(req) ? 'https' : 'http';
    const host = req.headers.host || `${UPSTREAM_HOST}:${LISTEN_PORT}`;
    return loc.replace(localPrefix, `${proto}://${host}`);
  }
  return loc;
}

function handleLoginPost(req, res) {
  const theme = resolveTheme(req);
  if (!isSameOrigin(req, false)) {
    res.writeHead(403, { 'Content-Type': 'text/plain; charset=utf-8', 'Cache-Control': 'no-store' });
    return res.end('Forbidden Origin.');
  }
  if (Date.now() < lockedUntil) {
    res.writeHead(429, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' });
    return res.end(renderLoginPage(theme, 'Too many failed attempts. Please wait 60 seconds.'));
  }

  let body = '';
  let tooLarge = false;
  req.on('data', (chunk) => {
    if (tooLarge) return;
    body += chunk.toString('utf8');
    if (body.length > 4096) {
      tooLarge = true;
      res.writeHead(413, { 'Content-Type': 'text/plain; charset=utf-8' });
      res.end('Payload too large.');
      req.destroy();
    }
  });
  req.on('end', () => {
    if (tooLarge) return;
    const params = new URLSearchParams(body);
    const pw = (params.get('password') || '').trim();
    if (!safeEqualText(pw, PASSWORD_HASH)) {
      failedAttempts += 1;
      if (failedAttempts >= MAX_TOTAL_FAILURES) {
        res.writeHead(403, { 'Content-Type': 'text/plain; charset=utf-8' });
        res.end('Session closed due to too many failed login attempts.');
        console.error('[auth-proxy] SECURITY: Too many failed login attempts — shutting down session.');
        setTimeout(() => shutdown('brute-force'), 150);
        return;
      }
      if (failedAttempts % 5 === 0) lockedUntil = Date.now() + 60_000;
      res.writeHead(401, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' });
      return res.end(renderLoginPage(theme, 'Incorrect one-time password. Please try again.'));
    }

    failedAttempts = 0;
    touch();
    const secureFlag = isHttpsRequest(req) ? '; Secure' : '';
    res.writeHead(303, {
      'Set-Cookie': `${COOKIE_NAME}=${SESSION_TOKEN}; HttpOnly; SameSite=Lax; Path=/${secureFlag}`,
      Location: '/',
      'Cache-Control': 'no-store',
    });
    res.end();
  });
}

const server = http.createServer((req, res) => {
  const urlPath = (req.url || '/').split('?')[0];

  if (req.method === 'GET' && urlPath === '/__muse_status') {
    res.writeHead(200, {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
      'X-Robots-Tag': 'noindex, nofollow',
    });
    return res.end('{"online":true}');
  }
  if (req.method === 'GET' && urlPath === '/__muse_theme') {
    const theme = resolveTheme(req);
    res.writeHead(303, {
      'Set-Cookie': buildThemeCookieHeader(req, theme),
      Location: '/',
      'Cache-Control': 'no-store',
    });
    return res.end();
  }
  if (req.method === 'GET' && urlPath === '/__muse_theme.css') {
    const theme = resolveTheme(req);
    res.writeHead(200, {
      'Content-Type': 'text/css; charset=utf-8',
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
    });
    return res.end(renderWsScrcpyThemeCss(theme));
  }
  if (req.method === 'GET' && urlPath === '/__muse_resize.js') {
    res.writeHead(200, {
      'Content-Type': 'application/javascript; charset=utf-8',
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
    });
    return res.end(renderStreamResizeJs());
  }
  if (req.method === 'GET' && (urlPath === '/__muse_favicon.svg' || urlPath === '/favicon.ico' || urlPath === '/favicon.png')) {
    const theme = resolveTheme(req);
    res.writeHead(200, {
      'Content-Type': 'image/svg+xml; charset=utf-8',
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
    });
    return res.end(renderFaviconSvg(theme));
  }
  if (req.method === 'POST' && urlPath === '/__muse_auth') {
    return handleLoginPost(req, res);
  }
  if (req.method === 'POST' && urlPath === '/__muse_logout') {
    if (!isSameOrigin(req, false)) {
      res.writeHead(403);
      return res.end();
    }
    res.writeHead(303, {
      'Set-Cookie': `${COOKIE_NAME}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0`,
      Location: '/',
      'Cache-Control': 'no-store',
    });
    return res.end();
  }

  const theme = resolveTheme(req);

  if (!hasValidSession(req)) {
    const headers = {
      'Content-Type': 'text/html; charset=utf-8',
      'Cache-Control': 'no-store',
      'X-Robots-Tag': 'noindex, nofollow',
    };
    if (theme.fromQuery) headers['Set-Cookie'] = buildThemeCookieHeader(req, theme);
    res.writeHead(401, headers);
    return res.end(renderLoginPage(theme));
  }

  touch();
  let upstreamPath = req.url || '/';
  if (req.method === 'GET' && urlPath === '/' && theme.fromQuery) {
    try {
      const u = new URL(upstreamPath, 'http://127.0.0.1');
      u.searchParams.delete('mode');
      u.searchParams.delete('dark');
      upstreamPath = u.pathname + (u.search || '');
    } catch {}
  }

  const acceptHdr = String(req.headers.accept || '').toLowerCase();
  const wantHtml = req.method === 'GET' && (urlPath === '/' || urlPath.endsWith('.html') || acceptHdr.includes('text/html'));

  const upstreamReq = http.request(
    {
      hostname: UPSTREAM_HOST,
      port: UPSTREAM_PORT,
      method: req.method,
      path: upstreamPath,
      headers: buildUpstreamHeaders(req.headers, { stripEncoding: wantHtml }),
    },
    (upstreamRes) => {
      const headers = { ...upstreamRes.headers };
      if (headers.location) headers.location = rewriteLocation(headers.location, req);
      headers['x-robots-tag'] = 'noindex, nofollow';
      if (theme.fromQuery) appendSetCookie(headers, buildThemeCookieHeader(req, theme));

      const ct = String(upstreamRes.headers['content-type'] || '').toLowerCase();
      const ce = String(upstreamRes.headers['content-encoding'] || '').toLowerCase();
      const shouldInjectTheme =
        req.method === 'GET' &&
        (upstreamRes.statusCode || 502) === 200 &&
        ct.includes('text/html') &&
        (!ce || ce === 'identity');

      if (!shouldInjectTheme) {
        res.writeHead(upstreamRes.statusCode || 502, headers);
        upstreamRes.pipe(res);
        return;
      }

      const chunks = [];
      let totalBytes = 0;
      let bypassed = false;
      upstreamRes.on('data', (chunk) => {
        if (bypassed) {
          res.write(chunk);
          return;
        }
        totalBytes += chunk.length;
        if (totalBytes > MAX_HTML_INJECT_BYTES) {
          bypassed = true;
          res.writeHead(upstreamRes.statusCode || 200, headers);
          for (const prev of chunks) res.write(prev);
          chunks.length = 0;
          res.write(chunk);
          return;
        }
        chunks.push(chunk);
      });
      upstreamRes.on('end', () => {
        if (bypassed) {
          res.end();
          return;
        }
        let html = Buffer.concat(chunks).toString('utf8');
        const iconQuery = theme.dark ? '1' : '0';
        html = html.replace(/<link\b[^>]*rel=["'][^"']*icon[^"']*["'][^>]*>/gi, '');
        if (/<title\b[^>]*>[\s\S]*?<\/title>/i.test(html)) {
          html = html.replace(/<title\b[^>]*>[\s\S]*?<\/title>/i, `<title>${escapeHtml(TAB_TITLE)}</title>`);
        }
        const headInject = `<link rel="icon" type="image/svg+xml" href="/__muse_favicon.svg?t=${iconQuery}"><link rel="stylesheet" href="/__muse_theme.css"><script defer src="/__muse_resize.js"></script>`;
        if (/<\/head>/i.test(html)) html = html.replace(/<\/head>/i, `${headInject}</head>`);
        else html += headInject;
        const outBuf = Buffer.from(html, 'utf8');
        delete headers['content-length'];
        delete headers.etag;
        headers['content-length'] = String(outBuf.length);
        headers['cache-control'] = 'no-store';
        res.writeHead(upstreamRes.statusCode || 200, headers);
        res.end(outBuf);
      });
      upstreamRes.on('error', () => {
        if (!res.headersSent) res.writeHead(502);
        res.end();
      });
    }
  );

  upstreamReq.on('error', () => {
    if (!res.headersSent) {
      res.writeHead(502, { 'Content-Type': 'text/plain; charset=utf-8' });
      res.end('ws-scrcpy-web svarar inte lokalt på 127.0.0.1:' + UPSTREAM_PORT);
    } else {
      res.end();
    }
  });

  req.pipe(upstreamReq);
});

server.on('upgrade', (req, clientSocket, head) => {
  if (!hasValidSession(req)) {
    clientSocket.write('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n');
    clientSocket.destroy();
    return;
  }
  if (!isSameOrigin(req, true)) {
    clientSocket.write('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n');
    clientSocket.destroy();
    return;
  }
  if (/[\r\n]/.test(req.url || '') || /[\r\n]/.test(req.method || '')) {
    clientSocket.write('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
    clientSocket.destroy();
    return;
  }

  touch();
  const upstreamSocket = net.createConnection({ host: UPSTREAM_HOST, port: UPSTREAM_PORT });
  let counted = false;
  let connected = false;

  const closeBoth = () => {
    if (counted) {
      counted = false;
      activeWs = Math.max(0, activeWs - 1);
    }
    clientSocket.destroy();
    upstreamSocket.destroy();
  };

  upstreamSocket.once('connect', () => {
    connected = true;
    counted = true;
    activeWs += 1;
    const headers = buildUpstreamHeaders(req.headers, { isUpgrade: true });
    let rawReq = `${req.method} ${req.url} HTTP/1.1\r\n`;
    for (const [k, v] of Object.entries(headers)) {
      if (Array.isArray(v)) {
        for (const item of v) rawReq += `${k}: ${String(item).replace(/[\r\n]+/g, '')}\r\n`;
      } else {
        rawReq += `${k}: ${String(v).replace(/[\r\n]+/g, '')}\r\n`;
      }
    }
    rawReq += '\r\n';
    upstreamSocket.write(rawReq);
    if (head && head.length > 0) upstreamSocket.write(head);

    clientSocket.on('data', touch);
    upstreamSocket.on('data', touch);
    clientSocket.pipe(upstreamSocket);
    upstreamSocket.pipe(clientSocket);
  });

  upstreamSocket.on('error', () => {
    if (!connected && !clientSocket.destroyed) {
      clientSocket.write('HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n');
    }
    closeBoth();
  });
  clientSocket.on('error', closeBoth);
  upstreamSocket.on('close', closeBoth);
  clientSocket.on('close', closeBoth);
});

let shuttingDown = false;
function shutdown(reason) {
  if (shuttingDown) return;
  shuttingDown = true;
  console.log(`[auth-proxy] Stänger ner (${reason})...`);
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 1000).unref();
}

const watchdog = setInterval(() => {
  const now = Date.now();
  if (now - startedAt >= MAX_MS) {
    shutdown('max-sessionstid');
  } else if (activeWs === 0 && now - lastActivity >= IDLE_MS) {
    shutdown('inaktivitet');
  } else if (now - lastActivity >= IDLE_MS * 2) {
    shutdown('tyst-websocket-timeout');
  }
}, 15_000);
watchdog.unref();

process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));

server.listen(LISTEN_PORT, '127.0.0.1', () => {
  console.log(`[auth-proxy] Lyssnar på 127.0.0.1:${LISTEN_PORT} -> 127.0.0.1:${UPSTREAM_PORT} (idle=${Math.round(IDLE_MS / 60_000)}m, max=${Math.round(MAX_MS / 60_000)}m)`);
});
EOF_PROXY
  mv "${PROXY_JS}.tmp" "$PROXY_JS"
  chmod 700 "$PROXY_JS"
}

# ---------------------------------------------------------------------------
# SSH & rish mot mobilen över Tailscale
# ---------------------------------------------------------------------------
build_ssh_opts() {
  SSH_OPTS=(
    -p "$PHONE_SSH_PORT"
    -o BatchMode=yes
    -o ConnectTimeout="$SSH_CONNECT_TIMEOUT"
    -o StrictHostKeyChecking=accept-new
  )
  if [[ -n "${SSH_KEY:-}" ]]; then
    SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
  fi
  if [[ -n "${SSH_PROXY_CMD:-}" ]]; then
    SSH_OPTS+=(-o "ProxyCommand=${SSH_PROXY_CMD}")
  elif [[ "${TUNNEL_PROXY}" != "direct" && "${TUNNEL_PROXY}" != "none" && "${TUNNEL_PROXY}" != "off" && "${TUNNEL_PROXY}" != "auto" ]]; then
    [[ "$BRIDGE_JS" != *"'"* ]] || fail "Ogiltigt apostroftecken i STATE_DIR."
    SSH_OPTS+=(-o "ProxyCommand=node '${BRIDGE_JS}' dial %h %p")
  fi
}

check_phone_port() {
  local port="$1" timeout_ms="${2:-3500}"
  node "$BRIDGE_JS" check "$PHONE_HOST" "$port" "$timeout_ms" >/dev/null 2>&1
}

require_phone_config() {
  [[ -n "$PHONE_HOST" ]] || fail "PHONE_HOST is not set. Export PHONE_HOST=<phone-tailscale-ip> first."
  [[ -n "$PHONE_USER" ]] || fail "PHONE_USER is not set. Export PHONE_USER=<termux-whoami> first."
}

run_ssh() {
  require_phone_config
  ensure_helpers
  build_ssh_opts
  ssh "${SSH_OPTS[@]}" "${PHONE_USER}@${PHONE_HOST}" "$@"
}

# Kör godtyckligt skalkommando via Shizuku rish (uid=2000) utan citatteckenproblem.
# Obs: rish utan TTY skriver utdata till stderr i Android/Shizuku -> slå ihop 2>&1!
run_rish() {
  local cmd="$1"
  local b64
  b64="$(printf '%s' "$cmd" | base64 | tr -d '\n')"
  run_ssh "rish -c 'eval \"\$(printf %s ${b64} | base64 -d)\"' </dev/null 2>&1"
}

run_pc_ps() {
  [[ -n "$PC_HOST" ]] || fail "PC_HOST is not set (required for usb-rearm)."
  [[ -n "$PC_USER" ]] || fail "PC_USER is not set (required for usb-rearm)."
  ensure_helpers
  local pc_ssh_opts=(
    -o BatchMode=yes
    -o ConnectTimeout="$SSH_CONNECT_TIMEOUT"
    -o StrictHostKeyChecking=accept-new
  )
  if [[ -n "${SSH_KEY:-}" ]]; then
    pc_ssh_opts+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
  fi
  if [[ -n "${SSH_PROXY_CMD:-}" ]]; then
    pc_ssh_opts+=(-o "ProxyCommand=${SSH_PROXY_CMD}")
  elif [[ "${TUNNEL_PROXY}" != "direct" && "${TUNNEL_PROXY}" != "none" && "${TUNNEL_PROXY}" != "off" && "${TUNNEL_PROXY}" != "auto" ]]; then
    [[ "$BRIDGE_JS" != *"'"* ]] || fail "Ogiltigt apostroftecken i STATE_DIR."
    pc_ssh_opts+=(-o "ProxyCommand=node '${BRIDGE_JS}' dial %h %p")
  fi
  local encoded
  encoded="$(node -e 'import("node:fs").then((fs)=>{const s=fs.readFileSync(0,"utf8");console.log(Buffer.from(s,"utf16le").toString("base64"));})')"
  ssh "${pc_ssh_opts[@]}" "${PC_USER}@${PC_HOST}" \
    "powershell.exe -NoProfile -NonInteractive -EncodedCommand ${encoded}"
}

cmd_usb_rearm() {
  ensure_helpers
  log "Ansluter till Windows-PC (${PC_USER}@${PC_HOST}) för att återaktivera ADB 5555 + Shizuku via USB..."
  run_pc_ps <<PS1
\$ErrorActionPreference = 'Stop'
\$adbCandidates = @(  $env:ADB_PATH,
  "$env:LOCALAPPDATA\Android\Sdk\platform-tools\adb.exe",
  'C:\platform-tools\adb.exe'
)
\$adb = \$adbCandidates | Where-Object { Test-Path \$_ } | Select-Object -First 1
if (-not \$adb) { \$adb = (Get-Command adb -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
if (-not \$adb) { throw 'Hittade ingen adb.exe på Windows-PC:n.' }

& \$adb start-server | Out-Null
\$lines = & \$adb devices | Select-Object -Skip 1 | Where-Object { \$_ -match '\s+device$' }
\$target = '${PHONE_USB_SERIAL}'
\$match = \$lines | Where-Object { \$_ -match "^(\$target)\s+device$" } | Select-Object -First 1
if (-not \$match) {
  # Fallback till första anslutna USB-enheten (ej TCP-adress med kolon)
  \$match = \$lines | Where-Object { \$_ -notmatch ':' } | Select-Object -First 1
}
if (-not \$match) {
  Write-Output 'ERROR: Hittade ingen auktoriserad USB-mobil på PC:n (kolla USB-kabeln eller om adb.exe har låst sig).'
  exit 2
}
\$serial = (\$match -split '\s+')[0]
Write-Output "Hittade USB-enhet: \$serial"
& \$adb -s \$serial tcpip ${PHONE_ADB_PORT}
Start-Sleep -Seconds 2
Write-Output 'Startar Shizuku via USB-ADB...'
& \$adb -s \$serial shell sh /sdcard/Android/data/moe.shizuku.privileged.api/start.sh
Write-Output 'USB-rearm klar!'
PS1
  sleep 1
  cmd_status
}

# ---------------------------------------------------------------------------
# DEL 1: Scrcpy i webbläsaren (direkt på mobilen via Cloudflare Tunnel)
# ---------------------------------------------------------------------------
cmd_screen_stop() {
  ensure_helpers
  log "Stänger ner ws-scrcpy-web, auth-proxy och cloudflared på mobilen..."
  run_ssh 'sh -s' <<'EOF_STOP'
D="${HOME}/.local/share/muse-phone"
for f in supervisor.pid cloudflared.pid auth-proxy.pid ws-scrcpy.pid; do
  if [ -f "$D/$f" ]; then
    pid="$(cat "$D/$f" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
      sleep 0.3
      kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    fi
    rm -f "$D/$f"
  fi
done
rm -f "$D/.session.pass" "$D/direct.url"
EOF_STOP
  log "Klart! Alla webbtjänster och tunnlar på mobilen är stoppade."
}

cmd_screen_start() {
  ensure_helpers

  local one_time_pass
  one_time_pass="$(node -e '
    import("node:crypto").then(({randomBytes})=>{
      const alpha="ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
      const bytes=randomBytes(20);
      let s="";
      for (let i=0;i<20;i++) s += alpha[bytes[i] % alpha.length];
      console.log(s.match(/.{1,5}/g).join("-"));
    });
  ')"

  log "Synkar auth-proxy.mjs, Termux:Boot och engångslösenord till mobilen..."
  run_ssh 'mkdir -p "$HOME/.local/share/muse-phone" "$HOME/.termux/boot" && chmod 700 "$HOME/.local/share/muse-phone" && cat > "$HOME/.local/share/muse-phone/auth-proxy.mjs" && chmod 700 "$HOME/.local/share/muse-phone/auth-proxy.mjs" && if [ ! -x "$HOME/.termux/boot/start-sshd.sh" ]; then printf "%s\n" "#!/data/data/com.termux/files/usr/bin/sh" "termux-wake-lock" "pgrep -x sshd >/dev/null 2>&1 || sshd" > "$HOME/.termux/boot/start-sshd.sh" && chmod 700 "$HOME/.termux/boot/start-sshd.sh"; fi' < "$PROXY_JS"
  printf '%s\n' "$one_time_pass" | run_ssh 'umask 077; cat > "$HOME/.local/share/muse-phone/.session.pass"'

  log "Startar ws-scrcpy-web + auth-proxy + cloudflared (${PHONE_WEB_DOMAIN}) direkt på mobilen..."
  local remote_url
  remote_url="$(run_ssh "PHONE_WS_DIR='${PHONE_WS_DIR}' PHONE_CF_TUNNEL='${PHONE_CF_TUNNEL}' PHONE_WEB_DOMAIN='${PHONE_WEB_DOMAIN}' WS_SCRCPY_PORT='${WS_SCRCPY_PORT}' AUTH_PROXY_PORT='${AUTH_PROXY_PORT}' IDLE_MINUTES='${IDLE_MINUTES}' MAX_MINUTES='${MAX_MINUTES}' MUSE_TAB_TITLE='${MUSE_TAB_TITLE}' MUSE_THEME_COOKIE_DOMAIN='${MUSE_THEME_COOKIE_DOMAIN}' bash -s" <<'EOF_START'
set -euo pipefail
D="${HOME}/.local/share/muse-phone"
WS_DIR="${HOME}/${PHONE_WS_DIR}"
BIN_DIR="${PREFIX:-/data/data/com.termux/files/usr}/bin"

kill_pf() {
  local pf="$D/$1"
  if [ -f "$pf" ]; then
    local pid
    pid="$(cat "$pf" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
      sleep 0.3
      kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    fi
    rm -f "$pf"
  fi
}

start_phone_bg() {
  local pf="$D/$1" lf="$D/$2"
  shift 2
  if command -v setsid >/dev/null 2>&1; then
    setsid "$@" >"$lf" 2>&1 </dev/null &
  else
    nohup "$@" >"$lf" 2>&1 </dev/null &
  fi
  echo $! > "$pf"
}

wait_port() {
  local port="$1" tries="${2:-40}" i=0
  while [ "$i" -lt "$tries" ]; do
    if timeout 1 bash -c "exec 3<>/dev/tcp/127.0.0.1/${port}" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.4
    i=$((i + 1))
  done
  return 1
}

# 1. Städa ev. tidigare session
kill_pf supervisor.pid
kill_pf cloudflared.pid
kill_pf auth-proxy.pid
kill_pf ws-scrcpy.pid

# 2. Anslut lokal ADB mot mobilen själv (0.2 ms)
adb start-server >/dev/null 2>&1 || true
adb connect 127.0.0.1:5555 >/dev/null 2>&1 || true

# 3. Starta ws-scrcpy-web lokalt på mobilen
if [ ! -f "${WS_DIR}/dist/index.js" ]; then
  echo "ERROR: Hittade inte ${WS_DIR}/dist/index.js på mobilen" >&2
  exit 1
fi
(
  cd "$WS_DIR"
  start_phone_bg ws-scrcpy.pid ws-scrcpy.log \
    env HOST=127.0.0.1 WS_SCRCPY_HOST=127.0.0.1 WS_SCRCPY_WEB_PORT="${WS_SCRCPY_PORT}" PORT="${WS_SCRCPY_PORT}" \
        ADB_PATH="${BIN_DIR}/adb" PATH="${BIN_DIR}:${PATH}" \
    node dist/index.js
)
wait_port "${WS_SCRCPY_PORT}" 40 || { tail -n 20 "$D/ws-scrcpy.log" >&2 || true; exit 1; }

# 4. Starta auth-proxy på 127.0.0.1:8001
start_phone_bg auth-proxy.pid auth-proxy.log \
  env AUTH_PROXY_PORT="${AUTH_PROXY_PORT}" WS_SCRCPY_PORT="${WS_SCRCPY_PORT}" \
      IDLE_MINUTES="${IDLE_MINUTES}" MAX_MINUTES="${MAX_MINUTES}" \
      MUSE_PASS_FILE="$D/.session.pass" MUSE_TAB_TITLE="${MUSE_TAB_TITLE}" MUSE_THEME_COOKIE_DOMAIN="${MUSE_THEME_COOKIE_DOMAIN}" \
  node "$D/auth-proxy.mjs"
wait_port "${AUTH_PROXY_PORT}" 25 || { tail -n 20 "$D/auth-proxy.log" >&2 || true; exit 1; }
proxy_pid="$(cat "$D/auth-proxy.pid")"
ws_pid="$(cat "$D/ws-scrcpy.pid")"

# 5. Starta Cloudflare Tunnel (Named Tunnel via config.yml + PHONE_WEB_DOMAIN, annars Quick Tunnel)
rm -f "$D/cloudflared.log"
url=""
if [ -n "${PHONE_WEB_DOMAIN}" ] && [ -n "${PHONE_CF_TUNNEL}" ] && [ -f "${HOME}/.cloudflared/config.yml" ]; then
  start_phone_bg cloudflared.pid cloudflared.log \
    cloudflared tunnel --no-autoupdate --config "${HOME}/.cloudflared/config.yml" run "${PHONE_CF_TUNNEL}"
  cf_pid="$(cat "$D/cloudflared.pid")"
  i=0
  while [ "$i" -lt 30 ]; do
    if grep -Eq 'Registered tunnel connection|Connection .* registered' "$D/cloudflared.log" 2>/dev/null; then
      url="https://${PHONE_WEB_DOMAIN}"
      break
    fi
    if ! kill -0 "$cf_pid" 2>/dev/null; then
      tail -n 20 "$D/cloudflared.log" >&2 || true
      exit 1
    fi
    sleep 0.5
    i=$((i + 1))
  done
  [ -n "$url" ] || url="https://${PHONE_WEB_DOMAIN}"
else
  start_phone_bg cloudflared.pid cloudflared.log \
    cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:${AUTH_PROXY_PORT}"
  cf_pid="$(cat "$D/cloudflared.pid")"
  i=0
  while [ "$i" -lt 40 ]; do
    url="$(grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' "$D/cloudflared.log" 2>/dev/null | grep -v '^https://api\.trycloudflare\.com$' | head -n 1 || true)"
    [ -n "$url" ] && break
    if ! kill -0 "$cf_pid" 2>/dev/null; then
      tail -n 20 "$D/cloudflared.log" >&2 || true
      exit 1
    fi
    sleep 0.5
    i=$((i + 1))
  done
fi

if [ -z "$url" ]; then
  tail -n 20 "$D/cloudflared.log" >&2 || true
  exit 1
fi
printf '%s\n' "$url" > "$D/direct.url"

# 6. Auto-stängning: när auth-proxy slocknar (idle/maxtid/fel), döda cloudflared & ws-scrcpy-web!
start_phone_bg supervisor.pid supervisor.log bash -c '
  proxy_pid="$1"; cf_pid="$2"; ws_pid="$3"; d="$4"
  while kill -0 "$proxy_pid" 2>/dev/null; do sleep 3; done
  for pid in "$cf_pid" "$ws_pid"; do
    if kill -0 "$pid" 2>/dev/null; then
      kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
      sleep 0.4
      kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    fi
  done
  rm -f "$d/cloudflared.pid" "$d/ws-scrcpy.pid" "$d/auth-proxy.pid" "$d/supervisor.pid" "$d/direct.url"
' _ "$proxy_pid" "$cf_pid" "$ws_pid" "$D"

printf '%s\n' "$url"
EOF_START
  )"

  [[ -n "$remote_url" ]] || fail "Kunde inte starta scrcpy-tunneln på mobilen."
  printf '\n'
  printf '============================================================\n'
  printf '  MusePhone — Remote Phone Screen Ready!\n'
  printf '============================================================\n'
  printf '  URL:              %s  \n' "$remote_url"
  printf '  Engångslösenord:  %s\n' "$one_time_pass"
  printf '  Auto-stängning:   %s min inaktivitet (max %s min)\n' "$IDLE_MINUTES" "$MAX_MINUTES"
  printf '  Stäng manuellt:   bash %s stop\n' "$0"
  printf '============================================================\n'
}

# ---------------------------------------------------------------------------
# DEL 2: Status & ADB/CLI-kommandon för Muse (SSH + Shizuku rish)
# ---------------------------------------------------------------------------
cmd_status() {
  require_phone_config
  ensure_helpers
  log "Mobil: ${PHONE_HOST} (SSH:${PHONE_SSH_PORT}, ADB:${PHONE_ADB_PORT}, proxy:${TUNNEL_PROXY})"

  if check_phone_port "$PHONE_SSH_PORT" 3500; then
    log "Termux SSH (${PHONE_SSH_PORT}): ÖPPEN"
    local info
    if info="$(run_ssh 'sh -s' <<'EOF_STATUS' 2>/dev/null
echo "Termux user: $(whoami)"
if command -v rish >/dev/null 2>&1; then
  uid_out="$(rish -c 'id -u' </dev/null 2>&1 | tr -d '\r\n' || true)"
  if [ "$uid_out" = "2000" ]; then
    echo "Shizuku rish: OK (uid=2000)"
    bat="$(rish -c "dumpsys battery | grep -E 'level:|status:' | tr '\n' ' '" </dev/null 2>&1 | tr -d '\r' || true)"
    scr="$(rish -c "dumpsys power | grep -m1 'mWakefulness=' || true" </dev/null 2>&1 | tr -d '\r' || true)"
    [ -n "$bat" ] && echo "Batteri: $bat"
    [ -n "$scr" ] && echo "Skärm: $scr"
  else
    echo "Shizuku rish: EJ AKTIV (öppna Shizuku -> Starta på mobilen)"
  fi
else
  echo "Shizuku rish: SAKNAS i Termux PATH"
fi
D="${HOME}/.local/share/muse-phone"
web_state="STOPPAD"
if [ -f "$D/cloudflared.pid" ] && kill -0 "$(cat "$D/cloudflared.pid" 2>/dev/null || echo 0)" 2>/dev/null; then
  u="$(cat "$D/direct.url" 2>/dev/null || echo 'aktiv')"
  web_state="KÖR ($u)"
fi
echo "Scrcpy-tunnel på mobilen: $web_state"
mkdir -p "$HOME/.termux/boot"
if [ ! -x "$HOME/.termux/boot/start-sshd.sh" ]; then
  printf '%s\n' '#!/data/data/com.termux/files/usr/bin/sh' 'termux-wake-lock' 'pgrep -x sshd >/dev/null 2>&1 || sshd' > "$HOME/.termux/boot/start-sshd.sh"
  chmod 700 "$HOME/.termux/boot/start-sshd.sh"
fi
echo "Termux:Boot autostart: OK (~/.termux/boot/start-sshd.sh)"
EOF_STATUS
    )"; then
      printf '%s\n' "$info" | sed 's/^/  /'
    else
      warn "Port ${PHONE_SSH_PORT} svarar, men SSH-inloggning misslyckades."
    fi
  else
    log "Termux SSH (${PHONE_SSH_PORT}): NÅR INTE MOBILEN"
  fi

  if check_phone_port "$PHONE_ADB_PORT" 3500; then
    log "ADB TCP (${PHONE_ADB_PORT}): ÖPPEN (redo för scrcpy)"
  else
    log "ADB TCP (${PHONE_ADB_PORT}): STÄNGD (kör 'muse-rearm' i Termux efter omstart)"
  fi
}

cmd_screenshot() {
  local out="${1:-/tmp/muse-phone-screen.png}"
  log "Tar skärmdump -> ${out}..."
  # Skriv till fil via rish och läs via vanlig SSH-stdout (100 % binärsäkert oavsett rish stderr-beteende)
  run_rish "screencap -p /data/local/tmp/muse-screen.png && chmod 644 /data/local/tmp/muse-screen.png" >/dev/null
  run_ssh "cat /data/local/tmp/muse-screen.png" > "${out}.tmp"
  run_rish "rm -f /data/local/tmp/muse-screen.png" >/dev/null || true
  [[ -s "${out}.tmp" ]] || { rm -f "${out}.tmp"; fail "Tom skärmdump (är Shizuku igång?)."; }
  mv "${out}.tmp" "$out"
  log "Sparade skärmdump: ${out} ($(wc -c < "$out") bytes)"
}

cmd_ui_dump() {
  local out="${1:-/tmp/muse-phone-ui.xml}"
  log "Dumpar UI-hierarki -> ${out}..."
  run_rish "uiautomator dump /data/local/tmp/muse-ui.xml >/dev/null && chmod 644 /data/local/tmp/muse-ui.xml" >/dev/null
  run_ssh "cat /data/local/tmp/muse-ui.xml" > "${out}.tmp"
  run_rish "rm -f /data/local/tmp/muse-ui.xml" >/dev/null || true
  [[ -s "${out}.tmp" ]] || { rm -f "${out}.tmp"; fail "Tom UI-dump (är skärmen vaken och upplåst?)."; }
  mv "${out}.tmp" "$out"
  log "Sparade UI-dump: ${out} ($(wc -c < "$out") bytes)"
}

cmd_tap() {
  local x="${1:-}" y="${2:-}"
  [[ "$x" =~ ^[0-9]+$ && "$y" =~ ^[0-9]+$ ]] || fail "Användning: tap <x> <y> (heltal)"
  run_rish "input tap ${x} ${y}"
}

cmd_swipe() {
  local x1="${1:-}" y1="${2:-}" x2="${3:-}" y2="${4:-}" ms="${5:-300}"
  [[ "$x1" =~ ^[0-9]+$ && "$y1" =~ ^[0-9]+$ && "$x2" =~ ^[0-9]+$ && "$y2" =~ ^[0-9]+$ && "$ms" =~ ^[0-9]+$ ]] \
    || fail "Användning: swipe <x1> <y1> <x2> <y2> [ms]"
  run_rish "input swipe ${x1} ${y1} ${x2} ${y2} ${ms}"
}

cmd_key() {
  local k="${1:-}"
  [[ "$k" =~ ^[A-Za-z0-9_]+$ ]] || fail "Användning: key <KEYCODE> (t.ex. WAKEUP, HOME, BACK, ENTER)"
  if [[ "$k" =~ ^[0-9]+$ || "$k" == KEYCODE_* ]]; then
    run_rish "input keyevent ${k}"
  else
    run_rish "input keyevent KEYCODE_${k^^}"
  fi
}

cmd_text() {
  [[ $# -ge 1 ]] || fail "Användning: text <sträng>"
  local escaped q
  escaped="$(printf '%s' "$*" | sed 's/ /%s/g')"
  printf -v q '%q' "$escaped"
  run_rish "input text ${q}"
}

cmd_open() {
  local target="${1:-}"
  [[ -n "$target" ]] || fail "Användning: open <https://... eller paketnamn>"
  local q
  printf -v q '%q' "$target"
  if [[ "$target" == *"://"* ]]; then
    run_rish "am start -a android.intent.action.VIEW -d ${q}"
  else
    [[ "$target" =~ ^[A-Za-z0-9._]+$ ]] || fail "Ogiltigt paketnamn: ${target}"
    run_rish "monkey -p ${target} -c android.intent.category.LAUNCHER 1"
  fi
}

cmd_push() {
  local src="${1:-}" dst="${2:-}"
  [[ -f "$src" && -n "$dst" ]] || fail "Användning: push <lokal_fil> <fjärr_sökväg>"
  local qdst
  printf -v qdst '%q' "$dst"
  log "Laddar upp ${src} -> ${dst}..."
  run_ssh "cat > ${qdst}" < "$src"
  log "Klart."
}

cmd_pull() {
  local src="${1:-}" dst="${2:-}"
  [[ -n "$src" && -n "$dst" ]] || fail "Användning: pull <fjärr_sökväg> <lokal_fil>"
  local qsrc
  printf -v qsrc '%q' "$src"
  log "Laddar ner ${src} -> ${dst}..."
  run_ssh "cat ${qsrc}" > "$dst"
  log "Klart ($(wc -c < "$dst") bytes)."
}

cmd_install_apk() {
  local apk="${1:-}"
  [[ -f "$apk" ]] || fail "Användning: install <sökväg/till/app.apk>"
  local size
  size="$(wc -c < "$apk" | tr -d ' ')"
  log "Installerar ${apk} (${size} bytes) tyst via Shizuku rish..."
  run_ssh "rish -c 'pm install -r -S ${size}'" < "$apk"
}

# ---------------------------------------------------------------------------
# Kommando-dispatcher
# ---------------------------------------------------------------------------
CMD="${1:-status}"
shift || true

case "$CMD" in
  screen|direct-start)     cmd_screen_start ;;
  stop|direct-stop|web-stop) cmd_screen_stop ;;
  usb-rearm)               cmd_usb_rearm ;;
  status)                  cmd_status ;;
  ssh)                     [[ $# -ge 1 ]] || fail "Användning: ssh <kommando...>"; run_ssh "$*" ;;
  rish)                    [[ $# -ge 1 ]] || fail "Användning: rish <kommando...>"; run_rish "$*" ;;
  screenshot|screen-shot)  cmd_screenshot "$@" ;;
  ui-dump|uidump)          cmd_ui_dump "$@" ;;
  tap)                     cmd_tap "$@" ;;
  swipe)                   cmd_swipe "$@" ;;
  key)                     cmd_key "$@" ;;
  text)                    cmd_text "$@" ;;
  open)                    cmd_open "$@" ;;
  push)                    cmd_push "$@" ;;
  pull)                    cmd_pull "$@" ;;
  install)                 cmd_install_apk "$@" ;;
  -h|--help|help)          sed -n '2,50p' "$0" | sed 's/^# \{0,1\}//' ;;
  *)                       fail "Okänt kommando '${CMD}'. Kör 'bash $0 --help' för lista." ;;
esac
