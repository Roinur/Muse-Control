# Muse Control

Self-hosted remote control toolkits for **Windows PC** and **Android phone**, designed to be driven by an AI agent (such as Muse) or any Linux/macOS shell over **Tailscale** — with zero router port-forwarding and zero third-party cloud lock-in.

## Architecture Overview

Both workflows follow the same core pattern — **key-only SSH over Tailscale** paired with a **local privileged bridge** and **self-destructing one-time secrets** — while optimizing interactive screen streaming for two different use cases:

| Layer | PC (`pc/MuseApollo.sh`) | Android (`phone/MusePhone.sh`) |
|---|---|---|
| **Control plane** | Tailscale SSH (`:22`) → Windows OpenSSH → UTF-16LE Base64 PowerShell | Tailscale SSH (`:8022`) → Termux `sshd` (via built-in `net-bridge.mjs` proxy/direct dialer) |
| **Privilege bridge** | Windows `SYSTEM` Scheduled Tasks (`MuseUnlockTask`, `MuseUnlockCheckTask`) | **Shizuku `rish` (`uid=2000`)** — full ADB shell (`input`, `screencap`, `uiautomator`, `am`, `pm`) without root |
| **One-time secret** | Temporary PIN file deleted immediately after unlock | 20-char session password written `0600` and `unlink()`-ed on proxy startup |
| **Recovery / Cold boot** | TP-Link Kasa smart plug power cycle (`< 15 W` guard) + BIOS power-on | `usb-rearm` (SSHs to PC → runs `adb tcpip 5555` + starts Shizuku via USB) or `muse-rearm` in Termux |
| **Manual screen stream** | **Apollo** (Sunshine fork, `:48989`) → native **Moonlight** over private Tailscale | **`ws-scrcpy-web`** (`:8000`) → **`auth-proxy.mjs`** (`:8001`) → **`cloudflared`** directly on the phone (any browser, zero client install) |
| **Lifecycle & security** | Private Tailscale-only service | Public URL gated by constant-time auth, HttpOnly+Secure cookie, CSWSH Origin check, brute-force lockout, 15m idle / 60m max auto-shutdown |

## Repository Layout

- [`pc/`](./pc/README.md) — `MuseApollo.sh` for headless Windows boot, unlock, service management, Apollo streaming, and graceful shutdown.
- [`phone/`](./phone/README.md) — `MusePhone.sh` (agent CLI + on-demand browser scrcpy with draggable/resizable window & Studio Matte light/dark UI) and `setup-phone.sh` (Termux + Shizuku + `Termux:Boot` installer).
- [`cloudflare-standby-worker/`](./cloudflare-standby-worker/README.md) — Optional zero-cost Cloudflare Worker that replaces Cloudflare's default **Error 1033** screen with a clean themed standby page whenever the phone tunnel is stopped.
- [`tests/test-musephone.mjs`](./tests/test-musephone.mjs) — Automated Node.js test suite for the embedded `net-bridge.mjs`, `auth-proxy.mjs`, theme injection, CSWSH protection, WebSocket proxying, and resize/drag script.

## Quickstart

1. Copy `.env.example` to `.env` (or export variables in your shell / agent environment):
   ```bash
   cp .env.example .env
   # Edit PC_HOST, PC_USER, PHONE_HOST, PHONE_USER, etc.
   ```
2. Follow the setup guides for each target:
   - **Windows PC:** [`pc/README.md`](./pc/README.md)
   - **Android Phone:** [`phone/README.md`](./phone/README.md)
   - **Optional Cloudflare Standby Page:** [`cloudflare-standby-worker/README.md`](./cloudflare-standby-worker/README.md)

## Running Tests

Requires Node.js 18+ and Bash:

```bash
bash -n pc/MuseApollo.sh phone/MusePhone.sh phone/setup-phone.sh
node tests/test-musephone.mjs
```

## Security Notes

- **Never commit `.env`, SSH private keys, PINs, or `wrangler.toml` with personal zone details.**
- Keep Termux `sshd` set to `PasswordAuthentication no` with only your agent's public key in `~/.ssh/authorized_keys`.
- `phone/MusePhone.sh`'s `auth-proxy.mjs` enforces:
  - Constant-time SHA-256 comparison on one-time passwords (`>= 10` chars) and session tokens
  - Immediate `unlink()` of the temporary password file on startup
  - `HttpOnly; SameSite=Lax; Secure` session cookies (stripped before forwarding upstream)
  - Strict `Origin` vs `Host` validation on WebSocket upgrades (blocks Cross-Site WebSocket Hijacking)
  - Brute-force rate limiting (60s lockout every 5 failures; full session shutdown at 20 failures)
  - Automatic idle (`IDLE_MINUTES=15`) and hard max (`MAX_MINUTES=60`) teardown via supervisor

## License

[MIT](./LICENSE)
