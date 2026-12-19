import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import net from 'node:net';
import http from 'node:http';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const scriptText = fs.readFileSync(path.join(repoRoot, 'phone', 'MusePhone.sh'), 'utf8');

function extractHeredoc(marker) {
  const re = new RegExp(`<<'${marker}'\\n([\\s\\S]*?)\\n${marker}\\n`);
  const m = scriptText.match(re);
  assert.ok(m, `Could not extract heredoc ${marker}`);
  return m[1] + '\n';
}

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'muse-control-test-'));
const bridgePath = path.join(tmpDir, 'net-bridge.mjs');
const proxyPath = path.join(tmpDir, 'auth-proxy.mjs');
fs.writeFileSync(bridgePath, extractHeredoc('EOF_BRIDGE'), 'utf8');
fs.writeFileSync(proxyPath, extractHeredoc('EOF_PROXY'), 'utf8');

function runNode(args, env = {}) {
  return new Promise((resolve) => {
    const p = spawn(process.execPath, args, { env: { ...process.env, ...env } });
    let out = '', err = '';
    p.stdout.on('data', (d) => (out += d.toString()));
    p.stderr.on('data', (d) => (err += d.toString()));
    p.on('close', (code) => resolve({ code, out, err }));
  });
}

async function syntaxCheck(file) {
  const r = await runNode(['--check', file]);
  assert.equal(r.code, 0, `Syntax check failed for ${file}: ${r.err}`);
}

function getFreePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.listen(0, '127.0.0.1', () => {
      const { port } = s.address();
      s.close(() => resolve(port));
    });
    s.on('error', reject);
  });
}

async function testNetBridge() {
  const echoServer = net.createServer((sock) => {
    sock.on('error', () => {});
    sock.write('BANNER-HELLO\n');
    sock.on('data', (d) => sock.write(Buffer.from('ECHO:' + d.toString())));
  });
  await new Promise((r) => echoServer.listen(0, '127.0.0.1', r));
  const echoPort = echoServer.address().port;

  const httpProxy = net.createServer((client) => {
    client.on('error', () => {});
    let buf = Buffer.alloc(0);
    const onData = (c) => {
      buf = Buffer.concat([buf, c]);
      const idx = buf.indexOf('\r\n\r\n');
      if (idx === -1) return;
      client.removeListener('data', onData);
      const line = buf.subarray(0, idx).toString().split('\r\n')[0];
      const m = line.match(/^CONNECT\s+([^:]+):(\d+)\s+HTTP\/1\.1$/);
      if (!m) { client.end('HTTP/1.1 400 Bad Request\r\n\r\n'); return; }
      const up = net.createConnection({ host: m[1], port: Number(m[2]) }, () => {
        client.write('HTTP/1.1 200 Connection established\r\n\r\n');
        const rest = buf.subarray(idx + 4);
        if (rest.length) up.write(rest);
        up.pipe(client);
        client.pipe(up);
      });
      up.on('error', () => client.destroy());
      client.on('error', () => up.destroy());
    };
    client.on('data', onData);
  });
  await new Promise((r) => httpProxy.listen(0, '127.0.0.1', r));
  const httpProxyPort = httpProxy.address().port;

  const socks5Proxy = net.createServer((client) => {
    client.on('error', () => {});
    let stage = 0;
    let buf = Buffer.alloc(0);
    const onData = (c) => {
      buf = Buffer.concat([buf, c]);
      if (stage === 0) {
        if (buf.length < 3) return;
        if (buf[0] !== 0x05) { client.destroy(); return; }
        buf = buf.subarray(2 + buf[1]);
        client.write(Buffer.from([0x05, 0x00]));
        stage = 1;
      }
      if (stage === 1) {
        if (buf.length < 4) return;
        let host, port, need;
        if (buf[3] === 0x01) {
          need = 10;
          if (buf.length < need) return;
          host = `${buf[4]}.${buf[5]}.${buf[6]}.${buf[7]}`;
          port = buf.readUInt16BE(8);
        } else if (buf[3] === 0x03) {
          if (buf.length < 5) return;
          const len = buf[4];
          need = 5 + len + 2;
          if (buf.length < need) return;
          host = buf.subarray(5, 5 + len).toString('utf8');
          port = buf.readUInt16BE(5 + len);
        }
        client.removeListener('data', onData);
        const up = net.createConnection({ host, port }, () => {
          client.write(Buffer.from([0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0]));
          const rest = buf.subarray(need);
          if (rest.length) up.write(rest);
          up.pipe(client);
          client.pipe(up);
        });
        up.on('error', () => client.destroy());
        client.on('error', () => up.destroy());
      }
    };
    client.on('data', onData);
  });
  await new Promise((r) => socks5Proxy.listen(0, '127.0.0.1', r));
  const socks5Port = socks5Proxy.address().port;

  try {
    let r = await runNode([bridgePath, 'check', '127.0.0.1', String(echoPort)], { TUNNEL_PROXY: 'direct' });
    assert.equal(r.code, 0, 'direct check failed');

    r = await runNode([bridgePath, 'check', '127.0.0.1', String(echoPort)], { TUNNEL_PROXY: `http://127.0.0.1:${httpProxyPort}` });
    assert.equal(r.code, 0, `http proxy check failed: ${r.err}`);

    r = await runNode([bridgePath, 'check', '127.0.0.1', String(echoPort)], { TUNNEL_PROXY: `socks5://127.0.0.1:${socks5Port}` });
    assert.equal(r.code, 0, `socks5 IPv4 check failed: ${r.err}`);
    r = await runNode([bridgePath, 'check', 'localhost', String(echoPort)], { TUNNEL_PROXY: `socks5://127.0.0.1:${socks5Port}` });
    assert.equal(r.code, 0, `socks5 domain check failed: ${r.err}`);

    r = await runNode([bridgePath, 'check', '127.0.0.1', String(echoPort)], { TUNNEL_PROXY: `127.0.0.1:${socks5Port}` });
    assert.equal(r.code, 0, `auto-detect socks5 failed: ${r.err}`);

    const dialProc = spawn(process.execPath, [bridgePath, 'dial', '127.0.0.1', String(echoPort)], {
      env: { ...process.env, TUNNEL_PROXY: `http://127.0.0.1:${httpProxyPort}` },
    });
    const received = await new Promise((resolve, reject) => {
      let data = '';
      dialProc.stdout.on('data', (chunk) => {
        data += chunk.toString();
        if (data.includes('BANNER-HELLO\n') && !data.includes('ECHO:')) dialProc.stdin.write('PING');
        if (data.includes('ECHO:PING')) { dialProc.kill(); resolve(data); }
      });
      dialProc.on('error', reject);
      setTimeout(() => { dialProc.kill(); reject(new Error('dial timeout, got: ' + data)); }, 3000);
    });
    assert.ok(received.includes('BANNER-HELLO\n') && received.includes('ECHO:PING'), `Unexpected dial data: ${received}`);
    console.log('PASS: net-bridge.mjs (direct, HTTP CONNECT, SOCKS5 IPv4/domain, auto-detect, dial+banner)');
  } finally {
    echoServer.close();
    httpProxy.close();
    socks5Proxy.close();
  }
}

async function testAuthProxy() {
  const upstreamPort = await getFreePort();
  const proxyPort = await getFreePort();
  const passFile = path.join(tmpDir, 'test.pass');
  const secretPass = 'AbCdE-12345-XyZ99-QwErT';
  fs.writeFileSync(passFile, secretPass + '\n', 'utf8');

  let lastUpstreamHeaders = null;
  let lastUpstreamUrl = null;
  const upstream = http.createServer((req, res) => {
    lastUpstreamHeaders = req.headers;
    lastUpstreamUrl = req.url;
    if (req.url === '/redirect') {
      res.writeHead(302, { Location: `http://127.0.0.1:${upstreamPort}/target` });
      return res.end();
    }
    if (req.url === '/' || req.url.startsWith('/index.html')) {
      const html = '<!doctype html><html><head><link rel="shortcut icon" href="/favicon.ico"><title>Android Power Tools</title></head><body class="list"><div id="devices"></div></body></html>';
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Content-Length': String(Buffer.byteLength(html)) });
      return res.end(html);
    }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ ok: true, host: req.headers.host, cookie: req.headers.cookie || null, xff: req.headers['x-forwarded-for'] || null }));
  });
  upstream.on('upgrade', (req, socket, head) => {
    socket.on('error', () => {});
    lastUpstreamHeaders = req.headers;
    socket.write(
      'HTTP/1.1 101 Switching Protocols\r\n' +
      'Upgrade: websocket\r\n' +
      'Connection: Upgrade\r\n\r\n'
    );
    if (head && head.length) socket.write(head);
    socket.on('data', (d) => socket.write(Buffer.from('WS-ECHO:' + d.toString())));
  });
  await new Promise((r) => upstream.listen(upstreamPort, '127.0.0.1', r));

  const proxyProc = spawn(process.execPath, [proxyPath], {
    env: {
      ...process.env,
      AUTH_PROXY_PORT: String(proxyPort),
      WS_SCRCPY_PORT: String(upstreamPort),
      MUSE_PASS_FILE: passFile,
      MUSE_TAB_TITLE: 'Phone Remote',
      MUSE_THEME_COOKIE_DOMAIN: '.example.com',
      IDLE_MINUTES: '5',
      MAX_MINUTES: '10',
    },
  });
  let proxyErr = '';
  proxyProc.stderr.on('data', (d) => (proxyErr += d.toString()));
  await new Promise((resolve, reject) => {
    const t = setTimeout(() => reject(new Error('auth-proxy startup timeout: ' + proxyErr)), 4000);
    proxyProc.stdout.on('data', (d) => {
      if (d.toString().includes('Lyssnar')) { clearTimeout(t); resolve(); }
    });
  });

  try {
    assert.equal(fs.existsSync(passFile), false, 'Password file was not unlinked on startup');

    const reqHttp = (opts, body = null) => new Promise((resolve, reject) => {
      const r = http.request({ host: '127.0.0.1', port: proxyPort, ...opts }, (res) => {
        let data = '';
        res.on('data', (c) => (data += c.toString()));
        res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body: data }));
      });
      r.on('error', reject);
      if (body) r.write(body);
      r.end();
    });

    // Status endpoint
    let res = await reqHttp({ method: 'GET', path: '/__muse_status' });
    assert.equal(res.status, 200);
    assert.equal(JSON.parse(res.body).online, true);

    // Unauthenticated GET -> 401 Studio Matte Dark default
    res = await reqHttp({ method: 'GET', path: '/' });
    assert.equal(res.status, 401);
    assert.ok(res.body.includes('/__muse_auth'));
    assert.ok(res.body.includes('data-dark="1"'));
    assert.ok(!res.body.includes('data-mode='));

    // Cookie theme sync across Studio Matte Light & Dark
    for (const [cookieVal, expDark] of [
      ['light', '0'],
      ['dark', '1'],
      ['studio:light', '0'],
      ['studio:dark', '1'],
    ]) {
      res = await reqHttp({ method: 'GET', path: '/', headers: { Cookie: `muse_theme=${cookieVal}` } });
      assert.equal(res.status, 401);
      assert.ok(res.body.includes(`data-dark="${expDark}"`), `Cookie ${cookieVal} not applied`);
    }

    // Query override sets configured cookie domain
    res = await reqHttp({
      method: 'GET',
      path: '/?dark=0',
      headers: { Host: 'phone.example.com', 'X-Forwarded-Proto': 'https' },
    });
    assert.equal(res.status, 401);
    const themeCookieHdr = (res.headers['set-cookie'] || [])[0] || '';
    assert.ok(themeCookieHdr.includes('muse_theme=light') && themeCookieHdr.includes('Domain=.example.com') && themeCookieHdr.includes('Secure'));

    // /__muse_theme switcher
    res = await reqHttp({
      method: 'GET',
      path: '/__muse_theme?dark=0',
      headers: { Host: 'phone.example.com', 'X-Forwarded-Proto': 'https' },
    });
    assert.equal(res.status, 303);
    assert.ok(((res.headers['set-cookie'] || [])[0] || '').includes('muse_theme=light'));

    // Theme CSS & favicon & resize script (Studio Matte Light & Dark only)
    for (const [cookieVal, marker] of [
      ['light', 'Studio Matte Light'],
      ['dark', 'Studio Matte Dark'],
    ]) {
      res = await reqHttp({ method: 'GET', path: '/__muse_theme.css', headers: { Cookie: `muse_theme=${cookieVal}` } });
      assert.equal(res.status, 200);
      assert.ok(res.body.includes(marker), `Missing ${marker}`);
      assert.ok(res.body.includes('Inter, "SF Pro Text"') && !res.body.includes('MS Sans Serif'));
    }

    res = await reqHttp({ method: 'GET', path: '/favicon.ico', headers: { Cookie: 'muse_theme=light' } });
    assert.equal(res.status, 200);
    assert.ok((res.headers['content-type'] || '').includes('image/svg+xml'));
    assert.ok(res.body.includes('#fafaf9') && !res.body.includes('linearGradient'));

    res = await reqHttp({ method: 'GET', path: '/__muse_resize.js' });
    assert.equal(res.status, 200);
    const resizePath = path.join(tmpDir, 'resize.js');
    fs.writeFileSync(resizePath, res.body, 'utf8');
    await syntaxCheck(resizePath);
    assert.ok(res.body.includes('muse-resize-grip') && res.body.includes('museMoved'));

    // Wrong password -> 401
    res = await reqHttp({
      method: 'POST', path: '/__muse_auth',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded', Host: 'phone.example.com', Origin: 'https://phone.example.com' },
    }, 'password=wrong-password-123');
    assert.equal(res.status, 401);

    // Correct password -> 303 + HttpOnly Secure cookie
    res = await reqHttp({
      method: 'POST', path: '/__muse_auth',
      headers: {
        'Content-Type': 'application/x-www-form-urlencoded',
        Host: 'phone.example.com',
        Origin: 'https://phone.example.com',
        'X-Forwarded-Proto': 'https',
      },
    }, 'password=' + encodeURIComponent(secretPass));
    assert.equal(res.status, 303);
    const setCookie = (res.headers['set-cookie'] || [])[0] || '';
    assert.ok(setCookie.includes('muse_phone_sess=') && setCookie.includes('HttpOnly') && setCookie.includes('Secure'));
    const sessionCookie = setCookie.split(';')[0];

    // Authenticated JSON -> strips proxy + theme cookies & XFF
    res = await reqHttp({
      method: 'GET', path: '/api/config',
      headers: {
        Host: 'phone.example.com',
        Cookie: `${sessionCookie}; muse_theme=light; app_pref=dark`,
        'X-Forwarded-For': '1.2.3.4',
      },
    });
    assert.equal(res.status, 200);
    const json = JSON.parse(res.body);
    assert.equal(json.host, `127.0.0.1:${upstreamPort}`);
    assert.equal(json.cookie, 'app_pref=dark');
    assert.equal(json.xff, null);

    // Authenticated HTML -> rewrites title/favicon, injects theme + resize script, strips query & accept-encoding upstream
    res = await reqHttp({
      method: 'GET', path: '/?dark=0',
      headers: {
        Host: 'phone.example.com',
        'X-Forwarded-Proto': 'https',
        Accept: 'text/html',
        'Accept-Encoding': 'gzip, br',
        Cookie: sessionCookie,
      },
    });
    assert.equal(res.status, 200);
    assert.ok(res.body.includes('<title>Phone Remote</title>'));
    assert.ok(!res.body.includes('Android Power Tools'));
    assert.ok(res.body.includes('/__muse_theme.css') && res.body.includes('/__muse_resize.js'));
    assert.equal(Number(res.headers['content-length']), Buffer.byteLength(res.body, 'utf8'));
    assert.equal(lastUpstreamUrl, '/');
    assert.equal(lastUpstreamHeaders['accept-encoding'], undefined);

    // Location rewrite
    res = await reqHttp({
      method: 'GET', path: '/redirect',
      headers: { Host: 'phone.example.com', 'X-Forwarded-Proto': 'https', Cookie: sessionCookie },
    });
    assert.equal(res.status, 302);
    assert.equal(res.headers.location, 'https://phone.example.com/target');

    // WebSocket CSWSH & echo
    const rawUpgrade = (headers) => new Promise((resolve, reject) => {
      const s = net.createConnection({ host: '127.0.0.1', port: proxyPort }, () => {
        let raw = 'GET /ws HTTP/1.1\r\n';
        for (const [k, v] of Object.entries(headers)) raw += `${k}: ${v}\r\n`;
        raw += 'Upgrade: websocket\r\nConnection: Upgrade\r\n\r\n';
        s.write(raw);
      });
      let out = '';
      s.on('data', (d) => {
        out += d.toString();
        if (out.includes('101 Switching Protocols')) s.write('HELLO-WS');
        if (out.includes('WS-ECHO:HELLO-WS')) { s.destroy(); resolve(out); }
      });
      s.on('close', () => resolve(out));
      s.on('error', reject);
    });

    let wsOut = await rawUpgrade({ Host: 'phone.example.com', Origin: 'https://phone.example.com' });
    assert.ok(wsOut.startsWith('HTTP/1.1 401'));
    wsOut = await rawUpgrade({ Host: 'phone.example.com', Origin: 'https://evil.example', Cookie: sessionCookie });
    assert.ok(wsOut.startsWith('HTTP/1.1 403'));
    wsOut = await rawUpgrade({ Host: 'phone.example.com', Origin: 'https://phone.example.com', Cookie: sessionCookie });
    assert.ok(wsOut.startsWith('HTTP/1.1 101') && wsOut.includes('WS-ECHO:HELLO-WS'));

    console.log('PASS: auth-proxy.mjs (status, themes, favicon, resize, pass unlink, CSWSH 403, WS 101)');
  } finally {
    proxyProc.kill();
    upstream.close();
  }
}

await syntaxCheck(bridgePath);
await syntaxCheck(proxyPath);
await testNetBridge();
await testAuthProxy();
fs.rmSync(tmpDir, { recursive: true, force: true });
console.log('ALL TESTS PASSED');
