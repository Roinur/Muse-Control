# Cloudflare Standby Worker (`muse-phone-standby`)

When your phone's on-demand Cloudflare Tunnel is stopped, Cloudflare normally serves its default **Error 1033 (HTTP 530)** page.

This minimal zero-dependency Cloudflare Worker (runs on the **Cloudflare Free** plan) sits on your tunnel route (e.g. `phone.example.com/*`):
- **Tunnel offline (`530` / Error 1033 or `502` HTML):** Serves a clean **Studio Matte** standby window (dark & light) with a reload button, optional homepage link, and custom SVG favicon.
- **Tunnel online:** Passes all HTTP and WebSocket (`Upgrade: websocket`) traffic straight through to `auth-proxy.mjs` with ~1 ms edge overhead.
- **Non-HTML API callers:** Returns `503` JSON `{"online":false,"status":"standby"}` so dashboards can display a live online/standby dot.

## Deploy

1. Copy the example config and set your domain/zone:
   ```bash
   cp wrangler.toml.example wrangler.toml
   ```
2. Edit `wrangler.toml` (`pattern`, `zone_name`, and optional `[vars]` such as `TAB_TITLE`, `HOME_URL`, `THEME_COOKIE_DOMAIN`).
3. Deploy via Wrangler:
   ```bash
   npx wrangler deploy
   ```
