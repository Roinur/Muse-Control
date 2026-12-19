#!/usr/bin/env bash
# setup-phone.sh — All-in-one Termux setup for controlling an Android device over Tailscale + Shizuku.
#
# Run inside Termux on your Android device:
#   termux-setup-storage
#   MUSE_PUBKEY="ssh-ed25519 AAAA... your-key" bash ~/storage/downloads/setup-phone.sh
#
# After a device reboot, simply run in Termux:
#   muse-rearm

set -euo pipefail

MUSE_PUBKEY="${MUSE_PUBKEY:-}"
ADB_PORT="${ADB_PORT:-5555}"
SSH_PORT="${SSH_PORT:-8022}"
MODE="${1:-full}"

if [[ -t 1 ]]; then
  C_BLUE='\033[1;34m'
  C_GREEN='\033[1;32m'
  C_YELLOW='\033[1;33m'
  C_RED='\033[1;31m'
  C_RESET='\033[0m'
else
  C_BLUE='' C_GREEN='' C_YELLOW='' C_RED='' C_RESET=''
fi

step() { printf '\n%b==> %s%b\n' "$C_BLUE" "$*" "$C_RESET"; }
ok()   { printf '%b[OK]%b %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%b[NOTE]%b %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
err()  { printf '%b[ERR]%b %s\n' "$C_RED" "$C_RESET" "$*" >&2; }

if [[ -z "${PREFIX:-}" || ! -d "${PREFIX:-/nonexistent}" ]]; then
  err "This script must be run inside Termux on an Android device."
  exit 1
fi

port_open() {
  local port="$1"
  timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${port}" >/dev/null 2>&1
}

set_sshd_opt() {
  local key="$1" val="$2" cfg="$3"
  if grep -Eq "^[[:space:]]*#?[[:space:]]*${key}[[:space:]]+" "$cfg"; then
    sed -Ei "s|^[[:space:]]*#?[[:space:]]*${key}[[:space:]]+.*|${key} ${val}|" "$cfg"
  else
    printf '\n%s %s\n' "$key" "$val" >> "$cfg"
  fi
}

# ---------------------------------------------------------------------------
# 1. Upgrade Termux & install OpenSSH + ADB
# ---------------------------------------------------------------------------
install_packages() {
  step "1/5 — Upgrading Termux and installing OpenSSH + ADB"
  pkg update -y
  DEBIAN_FRONTEND=noninteractive pkg upgrade -y \
    -o Dpkg::Options::="--force-confold"
  DEBIAN_FRONTEND=noninteractive pkg install -y \
    -o Dpkg::Options::="--force-confold" \
    openssh android-tools
  ok "Termux upgraded and openssh + android-tools installed."
}

# ---------------------------------------------------------------------------
# 2. Configure key-only SSH + Termux:Boot auto-start
# ---------------------------------------------------------------------------
setup_ssh() {
  step "2/5 — Configuring key-only Termux SSH + Termux:Boot"

  mkdir -p "${HOME}/.ssh"
  chmod 700 "${HOME}/.ssh"
  touch "${HOME}/.ssh/authorized_keys"
  chmod 600 "${HOME}/.ssh/authorized_keys"

  if [[ -z "$MUSE_PUBKEY" && ! -s "${HOME}/.ssh/authorized_keys" ]]; then
    printf '  Paste the SSH public key for your agent/host (e.g. ssh-ed25519 AAAA...):\n'
    read -r -p "  MUSE_PUBKEY: " MUSE_PUBKEY
  fi

  if [[ -n "$MUSE_PUBKEY" ]]; then
    if grep -Fq "$MUSE_PUBKEY" "${HOME}/.ssh/authorized_keys"; then
      ok "SSH public key already present in authorized_keys."
    else
      printf '%s\n' "$MUSE_PUBKEY" >> "${HOME}/.ssh/authorized_keys"
      ok "Added SSH public key to authorized_keys."
    fi
  elif [[ -s "${HOME}/.ssh/authorized_keys" ]]; then
    ok "Keeping existing authorized_keys."
  else
    warn "No SSH public key configured yet — add one to ~/.ssh/authorized_keys before connecting."
  fi

  local sshd_cfg="${PREFIX}/etc/ssh/sshd_config"
  if [[ -f "$sshd_cfg" ]]; then
    set_sshd_opt "PubkeyAuthentication" "yes" "$sshd_cfg"
    set_sshd_opt "PasswordAuthentication" "no" "$sshd_cfg"
    set_sshd_opt "KbdInteractiveAuthentication" "no" "$sshd_cfg"
    set_sshd_opt "Port" "$SSH_PORT" "$sshd_cfg"
    ok "Password authentication disabled in sshd_config (port ${SSH_PORT})."
  else
    warn "Could not find ${sshd_cfg} — verify openssh is installed."
  fi

  ssh-keygen -A >/dev/null 2>&1 || true

  # Auto-start sshd on device boot via Termux:Boot
  mkdir -p "${HOME}/.termux/boot"
  cat > "${HOME}/.termux/boot/start-sshd.sh" <<'EOF_BOOT'
#!/data/data/com.termux/files/usr/bin/sh
termux-wake-lock
pgrep -x sshd >/dev/null 2>&1 || sshd
EOF_BOOT
  chmod 700 "${HOME}/.termux/boot/start-sshd.sh"

  pkill -x sshd >/dev/null 2>&1 || true
  sleep 0.3
  termux-wake-lock >/dev/null 2>&1 || true
  sshd

  if port_open "$SSH_PORT"; then
    ok "Termux sshd is running on port ${SSH_PORT} (user: $(whoami))."
  else
    err "sshd failed to start on port ${SSH_PORT}. Try 'sshd -D -e' to inspect errors."
  fi
}

# ---------------------------------------------------------------------------
# 3. Enable adb tcpip 5555 without USB (run BEFORE Shizuku!)
# ---------------------------------------------------------------------------
detect_mdns_connect_port() {
  adb start-server >/dev/null 2>&1 || true
  sleep 0.5
  local wifi_ip=""
  if command -v ip >/dev/null 2>&1; then
    wifi_ip="$(ip -4 addr show wlan0 2>/dev/null | awk '/inet / {split($2,a,"/"); print a[1]; exit}' || true)"
  fi
  local services
  services="$(adb mdns services 2>/dev/null | grep '_adb-tls-connect\._tcp' || true)"
  [[ -n "$services" ]] || return 0
  if [[ -n "$wifi_ip" ]]; then
    printf '%s\n' "$services" \
      | grep -F "$wifi_ip:" \
      | awk '{print $NF}' | awk -F: '{print $NF}' \
      | grep -E '^[0-9]{4,5}$' | head -n 1 || true
  else
    printf '%s\n' "$services" \
      | awk '{print $NF}' | awk -F: '{print $NF}' \
      | grep -E '^[0-9]{4,5}$' | head -n 1 || true
  fi
}

setup_adb_tcpip() {
  step "3/5 — Enabling adb tcpip ${ADB_PORT} (before Shizuku so adbd does not pause Shizuku)"

  if port_open "$ADB_PORT"; then
    ok "ADB is already listening on port ${ADB_PORT}."
    return 0
  fi

  printf '\n'
  printf '  Open Settings -> System -> Developer options -> Wireless debugging\n'
  printf '  (Tip: use split-screen next to Termux so pairing codes stay visible.)\n\n'

  local do_adb=""
  read -r -p "Enable adb tcpip ${ADB_PORT} now? [Y/n]: " do_adb
  if [[ "${do_adb,,}" == "n" ]]; then
    warn "Skipping adb tcpip ${ADB_PORT} (you can run 'muse-rearm' later)."
    return 0
  fi

  local need_pair=""
  read -r -p "Do you need to pair Termux with Wireless debugging? (first time only) [y/N]: " need_pair
  if [[ "${need_pair,,}" == "y" || "${need_pair,,}" == "j" ]]; then
    printf '  Tap "Pair device with pairing code" in Wireless debugging.\n'
    local pair_port="" pair_code=""
    read -r -p "  Pairing port (digits after colon): " pair_port
    read -r -p "  6-digit pairing code: " pair_code
    if [[ "$pair_port" =~ ^[0-9]+$ && "$pair_code" =~ ^[0-9]+$ ]]; then
      adb pair "127.0.0.1:${pair_port}" "$pair_code" || warn "Pairing reported an error — double-check port/code if connect fails."
    else
      warn "Invalid port or code — continuing."
    fi
  fi

  local detected_port=""
  detected_port="$(detect_mdns_connect_port)"
  local main_port=""
  if [[ -n "$detected_port" ]]; then
    ok "Auto-detected Wireless debugging port ${detected_port}."
    read -r -p "  Press Enter to use ${detected_port} (or type a different port): " main_port
    main_port="${main_port:-$detected_port}"
  else
    printf '  Check "IP address & Port" on the Wireless debugging screen.\n'
    read -r -p "  Main port (digits after colon): " main_port
  fi

  if [[ ! "$main_port" =~ ^[0-9]+$ ]]; then
    warn "No valid port provided — skipping adb tcpip ${ADB_PORT}."
    return 0
  fi

  if adb connect "127.0.0.1:${main_port}"; then
    sleep 0.5
    if adb -s "127.0.0.1:${main_port}" tcpip "$ADB_PORT"; then
      adb disconnect "127.0.0.1:${main_port}" >/dev/null 2>&1 || true
      local tries=0
      while (( tries < 10 )); do
        if port_open "$ADB_PORT"; then
          ok "DONE! ADB is now listening on port ${ADB_PORT} (works over Tailscale until next reboot)."
          return 0
        fi
        sleep 0.5
        tries=$((tries + 1))
      done
    else
      warn "adb tcpip ${ADB_PORT} failed — verify Wireless debugging is enabled and paired."
    fi
  else
    warn "Could not connect to 127.0.0.1:${main_port} — try 'muse-rearm' again."
  fi

  warn "Port ${ADB_PORT} is not open yet — try running 'muse-rearm'."
}

# ---------------------------------------------------------------------------
# 4. Find & install Shizuku rish
# ---------------------------------------------------------------------------
find_shizuku_dir() {
  local d
  for d in \
    "${HOME}/storage/downloads" \
    "${HOME}/storage/downloads"/* \
    "/sdcard/Download" \
    "/sdcard/Download"/* \
    "/sdcard/Documents" \
    "/sdcard/Documents"/* \
    "/sdcard" \
    "${HOME}"; do
    if [[ -f "${d}/rish" && -f "${d}/rish_shizuku.dex" ]]; then
      printf '%s\n' "$d"
      return 0
    fi
  done
  return 1
}

check_rish_working() {
  command -v rish >/dev/null 2>&1 && [[ "$(rish -c 'id -u' </dev/null 2>&1 | tr -d '\r\n' || true)" == "2000" ]]
}

setup_rish() {
  step "4/5 — Setting up Shizuku (rish) for uid=2000 shell commands"

  if check_rish_working; then
    ok "Shizuku rish is already active (uid=2000)."
    return 0
  fi

  if [[ ! -d "${HOME}/storage/downloads" ]]; then
    warn "Termux needs storage access — requesting permission now..."
    termux-setup-storage || true
    read -r -p "Press Enter after granting storage access: " _
  fi

  local src_dir=""
  if [[ ! -x "${PREFIX}/bin/rish" || ! -f "${PREFIX}/bin/rish_shizuku.dex" ]]; then
    while true; do
      if src_dir="$(find_shizuku_dir)"; then
        ok "Found exported Shizuku files in ${src_dir}."
        rm -f "${PREFIX}/bin/rish" "${PREFIX}/bin/rish_shizuku.dex"
        cp "${src_dir}/rish" "${PREFIX}/bin/rish"
        cp "${src_dir}/rish_shizuku.dex" "${PREFIX}/bin/rish_shizuku.dex"
        sed -i -e 's/"PKG"/"com.termux"/g' -e '2i export RISH_APPLICATION_ID="com.termux"' "${PREFIX}/bin/rish"
        chmod 700 "${PREFIX}/bin/rish"
        chmod 400 "${PREFIX}/bin/rish_shizuku.dex"
        ok "Installed rish into ${PREFIX}/bin/rish (RISH_APPLICATION_ID=com.termux, dex chmod 400)."
        break
      fi

      printf '\n'
      warn "Could not find 'rish' + 'rish_shizuku.dex' in Download yet."
      printf '  In the Shizuku app:\n'
      printf '  1. Start Shizuku via Wireless debugging\n'
      printf '  2. Tap "Use Shizuku in terminal apps" -> "Export files" -> save in Download\n\n'
      local ans=""
      read -r -p "Press Enter once exported (or 's' to skip for now): " ans
      if [[ "${ans,,}" == "s" ]]; then
        warn "Skipping rish for now — run 'muse-rearm' once exported."
        return 0
      fi
    done
  else
    ok "rish files already installed in ${PREFIX}/bin/."
  fi

  if check_rish_working; then
    ok "TEST PASSED: rish responds as uid=2000(shell)."
  else
    warn "rish is installed but Shizuku service is not active yet."
    printf '  Open the Shizuku app and start via Wireless debugging.\n'
    local retry=""
    read -r -p "  Press Enter once Shizuku is running (or 's' to continue): " retry
    if [[ "${retry,,}" != "s" ]] && check_rish_working; then
      ok "TEST PASSED: rish responds as uid=2000(shell)."
    fi
  fi
}

# ---------------------------------------------------------------------------
# 5. Install 'muse-rearm' shortcut for future reboots
# ---------------------------------------------------------------------------
install_rearm_shortcut() {
  step "5/5 — Installing 'muse-rearm' shortcut in Termux"
  mkdir -p "${HOME}/.local/share/muse-phone"
  local saved="${HOME}/.local/share/muse-phone/setup-phone.sh"
  if [[ -f "$0" && "$(realpath "$0" 2>/dev/null || echo "$0")" != "$saved" ]]; then
    cp "$0" "$saved"
    chmod +x "$saved"
  fi
  cat > "${PREFIX}/bin/muse-rearm" <<EOF_REARM
#!/usr/bin/env bash
exec bash "${saved}" rearm "\$@"
EOF_REARM
  chmod +x "${PREFIX}/bin/muse-rearm"
  ok "Installed! After a reboot, just run: muse-rearm"
}

print_summary() {
  printf '\n'
  printf '============================================================\n'
  printf '  SUMMARY — Android Device Setup for Muse Control\n'
  printf '============================================================\n'
  printf '  Termux user (PHONE_USER): %s\n' "$(whoami)"
  if port_open "$SSH_PORT"; then
    printf '  Termux SSH (port %s):   OK\n' "$SSH_PORT"
  else
    printf '  Termux SSH (port %s):   NOT RUNNING\n' "$SSH_PORT"
  fi
  if check_rish_working; then
    printf '  Shizuku rish (uid=2000):  OK\n'
  else
    printf '  Shizuku rish (uid=2000):  NOT ACTIVE (open Shizuku)\n'
  fi
  if port_open "$ADB_PORT"; then
    printf '  ADB TCP (port %s):      OK (ready for ws-scrcpy-web)\n' "$ADB_PORT"
  else
    printf '  ADB TCP (port %s):      NOT ACTIVE (run: muse-rearm)\n' "$ADB_PORT"
  fi
  printf '============================================================\n'
  printf '  One-time Android settings checklist:\n'
  printf '  * Battery -> Unrestricted for: Tailscale, Termux, Termux:Boot, Shizuku\n'
  printf '  * Open Termux:Boot once so Android enables BOOT_COMPLETED\n'
  printf '  * Android 14+: allow SYSTEM_ALERT_WINDOW & disable phantom process killer\n'
  printf '============================================================\n'
}

case "$MODE" in
  full)
    install_packages
    setup_ssh
    setup_adb_tcpip
    setup_rish
    install_rearm_shortcut
    print_summary
    ;;
  rearm)
    setup_ssh
    setup_adb_tcpip
    setup_rish
    print_summary
    ;;
  *)
    err "Unknown mode '${MODE}'. Use: full | rearm"
    exit 1
    ;;
esac
