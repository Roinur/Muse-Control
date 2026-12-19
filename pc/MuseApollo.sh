#!/usr/bin/env bash
# MuseApollo.sh — Control a Windows PC (Apollo/Sunshine + headless unlock + TP-Link cold boot) over Tailscale SSH.
#
# Usage:
#   PC_HOST=100.x.x.x PC_USER=youruser bash MuseApollo.sh              # Start/ensure Apollo + verify port
#   PC_HOST=100.x.x.x PC_USER=youruser bash MuseApollo.sh status       # Show Apollo, port, and lock-screen status
#   PC_HOST=100.x.x.x PC_USER=youruser bash MuseApollo.sh check-lock   # Check if Windows is locked, unlocked, or showing a popup
#   WIN_PIN=1234 bash MuseApollo.sh unlock                             # Headlessly unlock Windows lock screen via SYSTEM task
#   WIN_PIN=1234 bash MuseApollo.sh boot-unlock                        # TP-Link power-cycle -> wait SSH -> Apollo -> unlock
#   bash MuseApollo.sh boot                                            # TP-Link power-cycle -> wait SSH -> start Apollo
#   bash MuseApollo.sh restart                                         # Restart ApolloService
#   bash MuseApollo.sh stop                                            # Stop ApolloService
#   bash MuseApollo.sh shutdown                                        # Graceful Windows shutdown (5s delay)
#
# Exit codes for 'unlock' / 'boot-unlock':
#   0 = Unlocked (or already unlocked) and ready
#   2 = Windows is showing an interactive popup (e.g., OOBE / Windows Backup)
#   3 = Still on the lock screen (wrong PIN or extra dialog)
#   1 = Technical error (SSH/PIN/service)
#
# Environment variables:
#   PC_HOST=100.x.x.x               # Required: Windows PC Tailscale IP or MagicDNS name
#   PC_USER=your-windows-user       # Required: Windows OpenSSH username
#   APOLLO_PORT=48989               # Optional: Apollo base port (Web UI = APOLLO_PORT + 1)
#   SSH_KEY=~/.ssh/id_ed25519       # Optional: SSH private key path (uses IdentitiesOnly=yes)
#   SSH_PROXY_CMD="..."             # Optional: custom ProxyCommand if running inside a proxied VM
#   WIN_PIN=...                     # Required for 'unlock'/'boot-unlock' (written to temp file, immediately deleted)
#   TPLINK_EMAIL / TPLINK_PASS / TPLINK_PLUG_NAME=PC  (required for 'boot'/'boot-unlock')

set -euo pipefail

PC_HOST="${PC_HOST:-}"
PC_USER="${PC_USER:-}"
APOLLO_PORT="${APOLLO_PORT:-48989}"
APOLLO_WEB_PORT="$((APOLLO_PORT + 1))"
SSH_CONNECT_TIMEOUT="${SSH_CONNECT_TIMEOUT:-8}"
BOOT_WAIT_SECONDS="${BOOT_WAIT_SECONDS:-120}"

log()  { printf '[MuseApollo] %s\n' "$*"; }
fail() { printf '[MuseApollo] ERROR: %s\n' "$*" >&2; exit 1; }

require_config() {
  [[ -n "$PC_HOST" ]] || fail "PC_HOST is not set. Export PC_HOST=<tailscale-ip-or-dns> first."
  [[ -n "$PC_USER" ]] || fail "PC_USER is not set. Export PC_USER=<windows-username> first."
}

SSH_OPTS=(
  -o BatchMode=yes
  -o ConnectTimeout="$SSH_CONNECT_TIMEOUT"
  -o StrictHostKeyChecking=accept-new
)
if [[ -n "${SSH_KEY:-}" ]]; then
  SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
fi
if [[ -n "${SSH_PROXY_CMD:-}" ]]; then
  SSH_OPTS+=(-o "ProxyCommand=${SSH_PROXY_CMD}")
fi

# Reads PowerShell code from stdin, encodes as UTF-16LE Base64, and executes over SSH.
run_ps() {
  local encoded
  if command -v python3 >/dev/null 2>&1; then
    encoded="$(python3 -c 'import sys,base64; print(base64.b64encode(sys.stdin.read().encode("utf-16le")).decode())')"
  elif command -v iconv >/dev/null 2>&1; then
    encoded="$(iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n')"
  else
    fail "Neither python3 nor iconv is available to encode PowerShell commands."
  fi
  ssh "${SSH_OPTS[@]}" "${PC_USER}@${PC_HOST}" \
    "powershell.exe -NoProfile -NonInteractive -EncodedCommand ${encoded}"
}

check_tcp_port() {
  local host="$1" port="$2"
  if command -v nc >/dev/null 2>&1; then
    nc -z -w 3 "$host" "$port" >/dev/null 2>&1
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import socket,sys; s=socket.create_connection((sys.argv[1], int(sys.argv[2])), 3); s.close()' "$host" "$port" >/dev/null 2>&1
  else
    timeout 3 bash -c "exec 3<>/dev/tcp/${host}/${port}" >/dev/null 2>&1
  fi
}

check_ssh_ready() {
  ssh "${SSH_OPTS[@]}" "${PC_USER}@${PC_HOST}" "echo OK" >/dev/null 2>&1
}

wait_for_ssh() {
  local waited=0
  log "Waiting for ${PC_HOST} to respond on SSH (max ${BOOT_WAIT_SECONDS}s)..."
  while (( waited < BOOT_WAIT_SECONDS )); do
    if check_ssh_ready; then
      log "SSH ready after ${waited}s."
      return 0
    fi
    sleep 4
    waited=$((waited + 4))
  done
  fail "Host (${PC_HOST}) did not respond on SSH within ${BOOT_WAIT_SECONDS}s."
}

power_cycle_plug() {
  [[ -n "${TPLINK_EMAIL:-}" && -n "${TPLINK_PASS:-}" ]] || \
    fail "For 'boot', TPLINK_EMAIL and TPLINK_PASS must be set (with tplink-cloud-api installed)."
  command -v python3 >/dev/null 2>&1 || fail "python3 is required for TP-Link smart plug control."

  log "Power-cycling TP-Link plug (${TPLINK_PLUG_NAME:-PC})..."
  python3 - <<'PY'
import asyncio, os, sys
from tplinkcloud import TPLinkDeviceManager

async def main():
    dm = TPLinkDeviceManager(os.environ["TPLINK_EMAIL"], os.environ["TPLINK_PASS"])
    name = os.environ.get("TPLINK_PLUG_NAME", "PC")
    plug = await dm.find_device(name)
    if not plug:
        sys.exit(f"Could not find TP-Link plug named '{name}'.")
    if hasattr(plug, "get_power_usage_realtime"):
        usage = await plug.get_power_usage_realtime()
        watts = getattr(usage, "power_mw", 0) / 1000
        if watts > 15:
            print(f"Plug already drawing {watts:.1f} W — PC appears to be powered on, skipping power cycle.")
            return
    await plug.power_off()
    await asyncio.sleep(5)
    await plug.power_on()
    print("Power cycle complete — waiting for PC to boot.")

asyncio.run(main())
PY
}

ensure_apollo() {
  local mode="${1:-start}" # start | restart
  log "Connecting to ${PC_USER}@${PC_HOST} to ensure Apollo (${mode})..."

  if [[ "$mode" == "restart" ]]; then
    run_ps <<'PS1'
$ErrorActionPreference = 'Stop'
$sun = Get-Service SunshineService -ErrorAction SilentlyContinue
if ($sun -and $sun.Status -ne 'Stopped') { Stop-Service SunshineService -Force -ErrorAction SilentlyContinue }
$ap = Get-Service ApolloService -ErrorAction Stop
if ($ap.StartType -ne 'Automatic') { Set-Service ApolloService -StartupType Automatic }
Restart-Service ApolloService -Force
$ap.WaitForStatus('Running', [TimeSpan]::FromSeconds(15))
$ap = Get-Service ApolloService
Write-Output ("ApolloService: {0} ({1})" -f $ap.Status, $ap.StartType)
PS1
  else
    run_ps <<'PS1'
$ErrorActionPreference = 'Stop'
$sun = Get-Service SunshineService -ErrorAction SilentlyContinue
if ($sun -and $sun.Status -ne 'Stopped') { Stop-Service SunshineService -Force -ErrorAction SilentlyContinue }
$ap = Get-Service ApolloService -ErrorAction Stop
if ($ap.StartType -ne 'Automatic') { Set-Service ApolloService -StartupType Automatic }
if ($ap.Status -ne 'Running') { Start-Service ApolloService }
$ap.WaitForStatus('Running', [TimeSpan]::FromSeconds(15))
$ap = Get-Service ApolloService
Write-Output ("ApolloService: {0} ({1})" -f $ap.Status, $ap.StartType)
PS1
  fi

  log "Verifying port ${APOLLO_PORT} over Tailscale..."
  local tries=0
  while (( tries < 10 )); do
    if check_tcp_port "$PC_HOST" "$APOLLO_PORT"; then
      log "READY! Apollo is listening on ${PC_HOST}:${APOLLO_PORT}"
      log "Web UI (local on PC): https://localhost:${APOLLO_WEB_PORT}"
      return 0
    fi
    sleep 1
    tries=$((tries + 1))
  done
  fail "ApolloService is running but port ${APOLLO_PORT} is not reachable on ${PC_HOST}."
}

check_lock_state() {
  run_ps <<'PS1'
$ErrorActionPreference = 'Stop'
$res = 'C:\ProgramData\MuseUnlock\result.txt'
if (Test-Path $res) { Remove-Item $res -Force -ErrorAction SilentlyContinue }
Start-ScheduledTask -TaskName 'MuseUnlockCheckTask'
for ($i = 0; $i -lt 25; $i++) {
  Start-Sleep -Milliseconds 300
  if (Test-Path $res) {
    (Get-Content $res -Raw).Trim()
    exit 0
  }
}
Write-Output 'ERROR:CHECK_TIMEOUT'
PS1
}

unlock_windows() {
  local pin="${WIN_PIN:-}"
  if [[ -z "$pin" ]]; then
    fail "WIN_PIN is empty. Run e.g.: WIN_PIN=1234 bash MuseApollo.sh unlock"
  fi

  log "Checking lock-screen state on ${PC_HOST}..."
  local state
  state="$(check_lock_state | tr -d '\r')"
  case "$state" in
    ALREADY_UNLOCKED)
      log "Windows is already unlocked."
      return 0
      ;;
    POPUP_DETECTED:*)
      log "WARNING: Windows is displaying a popup (${state#POPUP_DETECTED:}) — check manually via Apollo (${PC_HOST}:${APOLLO_PORT})."
      return 2
      ;;
  esac

  log "Sending one-time PIN via SYSTEM task (never stored permanently)..."
  local pin_b64
  pin_b64="$(printf '%s' "$pin" | base64 | tr -d '\n')"
  local result
  result="$(run_ps <<PS1 | tr -d '\r'
\$ErrorActionPreference = 'Stop'
\$dir = 'C:\ProgramData\MuseUnlock'
\$pinPath = Join-Path \$dir '.pin.tmp'
\$resPath = Join-Path \$dir 'result.txt'
if (Test-Path \$resPath) { Remove-Item \$resPath -Force -ErrorAction SilentlyContinue }
\$bytes = [Convert]::FromBase64String('${pin_b64}')
[System.IO.File]::WriteAllBytes(\$pinPath, \$bytes)
Start-ScheduledTask -TaskName 'MuseUnlockTask'
for (\$i = 0; \$i -lt 60; \$i++) {
  Start-Sleep -Milliseconds 400
  if (Test-Path \$resPath) {
    (Get-Content \$resPath -Raw).Trim()
    exit 0
  }
}
if (Test-Path \$pinPath) { Remove-Item \$pinPath -Force -ErrorAction SilentlyContinue }
Write-Output 'ERROR:UNLOCK_TIMEOUT'
PS1
)"

  case "$result" in
    UNLOCKED)
      log "READY! Windows is unlocked."
      return 0
      ;;
    ALREADY_UNLOCKED)
      log "Windows was already unlocked."
      return 0
      ;;
    POPUP_DETECTED:*)
      log "WARNING: Windows is displaying a popup (${result#POPUP_DETECTED:}) — check via Apollo (${PC_HOST}:${APOLLO_PORT})."
      return 2
      ;;
    STILL_LOCKED:*)
      log "WARNING: Still on the lock screen (${result#STILL_LOCKED:}) — wrong PIN or extra dialog."
      return 3
      ;;
    *)
      fail "Unexpected response from MuseUnlock: ${result}"
      ;;
  esac
}

show_status() {
  if ! check_ssh_ready; then
    log "PC (${PC_HOST}): OFFLINE / unreachable over SSH"
    exit 1
  fi
  run_ps <<'PS1'
$ap = Get-Service ApolloService -ErrorAction SilentlyContinue
$sun = Get-Service SunshineService -ErrorAction SilentlyContinue
Write-Output ("Host: {0}" -f $env:COMPUTERNAME)
if ($ap)  { Write-Output ("ApolloService:   {0} ({1})" -f $ap.Status, $ap.StartType) } else { Write-Output "ApolloService:   Missing" }
if ($sun) { Write-Output ("SunshineService: {0} ({1})" -f $sun.Status, $sun.StartType) } else { Write-Output "SunshineService: Missing" }
PS1
  local lock_state
  lock_state="$(check_lock_state | tr -d '\r' || true)"
  log "Lock-screen state: ${lock_state:-Unknown}"
  if check_tcp_port "$PC_HOST" "$APOLLO_PORT"; then
    log "Port ${PC_HOST}:${APOLLO_PORT}: OPEN (ready for Moonlight/Artemis)"
  else
    log "Port ${PC_HOST}:${APOLLO_PORT}: CLOSED"
    exit 1
  fi
}

stop_apollo() {
  log "Stopping ApolloService on ${PC_HOST}..."
  run_ps <<'PS1'
Stop-Service ApolloService -Force -ErrorAction SilentlyContinue
$ap = Get-Service ApolloService -ErrorAction SilentlyContinue
if ($ap) { Write-Output ("ApolloService: {0}" -f $ap.Status) }
PS1
}

shutdown_pc() {
  log "Shutting down ${PC_HOST} in 5 seconds..."
  run_ps <<'PS1'
shutdown.exe /s /t 5 /c "Shutdown via MuseApollo"
PS1
  log "Shutdown command sent."
}

CMD="${1:-start}"
case "$CMD" in
  -h|--help|help)
    sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
esac

require_config

case "$CMD" in
  start)
    check_ssh_ready || fail "Cannot reach ${PC_USER}@${PC_HOST} over SSH. Is the PC on? (Run 'boot' if TP-Link is configured.)"
    ensure_apollo start
    ;;
  restart)
    check_ssh_ready || fail "Cannot reach ${PC_USER}@${PC_HOST} over SSH."
    ensure_apollo restart
    ;;
  status)
    show_status
    ;;
  check-lock)
    check_ssh_ready || fail "Cannot reach ${PC_USER}@${PC_HOST} over SSH."
    state="$(check_lock_state | tr -d '\r')"
    log "Lock-screen state: ${state}"
    case "$state" in
      ALREADY_UNLOCKED) exit 0 ;;
      POPUP_DETECTED:*) exit 2 ;;
      LOCKED:*) exit 3 ;;
      *) exit 1 ;;
    esac
    ;;
  unlock)
    check_ssh_ready || fail "Cannot reach ${PC_USER}@${PC_HOST} over SSH."
    unlock_windows
    ;;
  boot)
    if check_ssh_ready; then
      log "PC already responds on SSH — skipping power cycle."
    else
      power_cycle_plug
      wait_for_ssh
    fi
    ensure_apollo start
    ;;
  boot-unlock)
    if check_ssh_ready; then
      log "PC already responds on SSH — skipping power cycle."
    else
      power_cycle_plug
      wait_for_ssh
    fi
    ensure_apollo start
    unlock_windows
    ;;
  stop)
    check_ssh_ready || fail "Cannot reach ${PC_USER}@${PC_HOST} over SSH."
    stop_apollo
    ;;
  shutdown)
    check_ssh_ready || fail "Cannot reach ${PC_USER}@${PC_HOST} over SSH."
    shutdown_pc
    ;;
  *)
    fail "Unknown command '$CMD'. Use: start | status | check-lock | unlock | boot | boot-unlock | restart | stop | shutdown"
    ;;
esac
