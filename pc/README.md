# PC Control (`MuseApollo.sh`)

Controls a Windows PC over **Tailscale SSH** with support for:
- **Apollo / Sunshine** streaming service management (`start`, `restart`, `stop`, `status`)
- **Headless lock-screen inspection & unlock** via Windows `SYSTEM` Scheduled Tasks (`check-lock`, `unlock`)
- **Unattended cold boot** via a TP-Link Kasa smart plug + BIOS *"Restore on AC Power Loss"* (`boot`, `boot-unlock`)
- **Graceful shutdown** (`shutdown`)

## Prerequisites on Windows PC

1. **Tailscale** installed and running as an unattended service (so SSH is reachable at boot before login).
2. **Windows OpenSSH Server** enabled with key-based authentication (`administrators_authorized_keys` for admin accounts).
3. **Apollo** (`ApolloService`) installed for Moonlight / Artemis streaming over Tailscale.
4. *(Optional, for `unlock` / `check-lock`)* Windows Scheduled Tasks named **`MuseUnlockTask`** and **`MuseUnlockCheckTask`** running as `NT AUTHORITY\SYSTEM`, reading a one-time PIN from `C:\ProgramData\MuseUnlock\.pin.tmp`, immediately deleting it, and writing status (`UNLOCKED`, `ALREADY_UNLOCKED`, `POPUP_DETECTED:...`, `STILL_LOCKED:...`) to `C:\ProgramData\MuseUnlock\result.txt`.
5. *(Optional, for `boot` / `boot-unlock`)* A TP-Link Kasa smart plug (with `pip install tplink-cloud-api` on the controlling host) and BIOS set to **Power On after AC Power Loss**.

## Usage

```bash
export PC_HOST="100.x.x.x"        # Tailscale IP or MagicDNS
export PC_USER="your-windows-user"
export SSH_KEY="$HOME/.ssh/id_ed25519"

bash pc/MuseApollo.sh status
bash pc/MuseApollo.sh start
bash pc/MuseApollo.sh check-lock
WIN_PIN="1234" bash pc/MuseApollo.sh unlock
WIN_PIN="1234" bash pc/MuseApollo.sh boot-unlock
bash pc/MuseApollo.sh stop
bash pc/MuseApollo.sh shutdown
```

### Exit Codes (`unlock` / `boot-unlock` / `check-lock`)

| Code | Meaning |
|---|---|
| `0` | Unlocked and ready |
| `2` | Windows is showing an interactive popup (e.g., OOBE / Backup dialog) |
| `3` | Still on the lock screen (wrong PIN or additional prompt) |
| `1` | Technical error (SSH/timeout/service) |
