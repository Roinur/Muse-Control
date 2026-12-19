# Android Phone Control (`MusePhone.sh` + `setup-phone.sh`)

Two complementary modes for controlling an unrooted Android phone over Tailscale:

1. **Headless CLI / Agent Control (no public exposure):**
   Uses **Termux SSH** (`:8022`) + **Shizuku `rish`** (`uid=2000`) for screenshots, UI hierarchy dumps, taps, swipes, text input, app launching, file transfer, and silent APK installs.
2. **On-Demand Browser Screen Mirroring (`screen` / `stop`):**
   Runs **`ws-scrcpy-web`** (`:8000`), an embedded zero-dependency **`auth-proxy.mjs`** (`:8001`), and **`cloudflared`** directly on the phone in Termux. No PC needs to be powered on, latency stays minimal (browser → nearest Cloudflare PoP → phone), and the supervisor tears down every process when idle or stopped.

### Built-in Browser UI Enhancements (`auth-proxy.mjs`)
- **Studio Matte theme (Dark & Light):** Clean neutral UI via `?dark=0|1` or cookie (`muse_theme`, optionally shared across subdomains via `MUSE_THEME_COOKIE_DOMAIN`).
- **Focused device view:** Hides irrelevant LAN-discovery banners and centers the connected device cleanly.
- **Draggable & resizable stream window:** Drag by the titlebar (double-click to re-center), resize via `− / % / +` buttons or bottom-right corner grip (`40%`–`98%` height), keeping exact touch coordinates across portrait and landscape rotations.
- **Custom tab title & Studio Matte SVG favicon** (`MUSE_TAB_TITLE`).

## 1. One-Time Phone Setup (Termux)

Install **Termux** (from F-Droid), **Termux:Boot** (same signing source as Termux), **Shizuku**, and **Tailscale** on your Android device, then copy `phone/setup-phone.sh` to your Downloads folder and run inside Termux:

```bash
termux-setup-storage
MUSE_PUBKEY="ssh-ed25519 AAAA... your-key" bash ~/storage/downloads/setup-phone.sh
```

What `setup-phone.sh` does (in the exact order required so `adb tcpip 5555` does not pause Shizuku):
1. Upgrades Termux (`pkg upgrade`) and installs `openssh` + `android-tools`.
2. Configures key-only `sshd` on port `8022` and creates `~/.termux/boot/start-sshd.sh`.
3. Enables `adb tcpip 5555` via local Wireless Debugging.
4. Copies exported Shizuku `rish` + `rish_shizuku.dex` into `$PREFIX/bin`, patches `RISH_APPLICATION_ID="com.termux"`, and sets `chmod 400` on the `.dex` file (required on Android 14+ ART).
5. Installs the `muse-rearm` command for quick recovery after future phone reboots.

### Android 14+ Reliability Checklist (one-time via ADB)
- Set Battery usage to **Unrestricted** for: `Tailscale`, `Termux`, `Termux:Boot`, `Shizuku`.
- Open **Termux:Boot** once so Android clears its stopped state.
- Grant `SYSTEM_ALERT_WINDOW` and disable the Phantom Process Killer so background daemons are never killed with `Signal 9`:
  ```bash
  adb shell appops set com.termux SYSTEM_ALERT_WINDOW allow
  adb shell appops set com.termux.boot SYSTEM_ALERT_WINDOW allow
  adb shell settings put global settings_enable_monitor_phantom_procs false
  adb shell device_config set_sync_disabled_for_tests persistent
  adb shell device_config put activity_manager max_phantom_processes 2147483647
  ```

### Optional: On-Device `ws-scrcpy-web` + `cloudflared` (for `screen`)
Inside Termux:
- Install `nodejs-lts` and `cloudflared`.
- Place a prebuilt `ws-scrcpy-web` (`dist/index.js` + `node_modules`) in `~/ws-scrcpy-web` (on Android ARM64 where `velopack` has no prebuilt binary, replace `node_modules/velopack` with a minimal no-op stub).
- Either leave `PHONE_WEB_DOMAIN` empty for instant `trycloudflare.com` Quick Tunnels, or configure a Named Cloudflare Tunnel in `~/.cloudflared/config.yml` pointing to `http://127.0.0.1:8001`.

## 2. Usage from Agent / Host

```bash
export PHONE_HOST="100.x.x.x"     # Phone Tailscale IP
export PHONE_USER="u0_aXXX"       # From 'whoami' in Termux
export SSH_KEY="$HOME/.ssh/id_ed25519"

# Check status
bash phone/MusePhone.sh status

# Start/stop on-demand browser screen mirror
bash phone/MusePhone.sh screen
bash phone/MusePhone.sh stop

# Headless CLI control (no public tunnel opened)
bash phone/MusePhone.sh screenshot /tmp/phone.png
bash phone/MusePhone.sh ui-dump /tmp/ui.xml
bash phone/MusePhone.sh tap 540 1200
bash phone/MusePhone.sh key HOME
bash phone/MusePhone.sh open https://example.com
bash phone/MusePhone.sh install ./app-release.apk

# Recover ADB 5555 + Shizuku after reboot while plugged into your Windows PC
PC_HOST="100.y.y.y" PC_USER="your-windows-user" bash phone/MusePhone.sh usb-rearm
```
