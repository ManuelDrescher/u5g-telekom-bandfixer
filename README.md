<p align="center"> <img src="assets/menu.png" alt="" width="400"></p>
<table>
  <tr>
    <td align="center" width="50%">
      <img src="assets/n28_lock.png" alt="" width="100%"><br>
      <sub><b>4G/LTE with 5G n28 (even though n1 is available, U5G stays stuck on n28)</b></sub>
    </td>
    <td align="center" width="50%">
      <img src="assets/n1_lock.png" alt="" width="100%"><br>
      <sub><b>4G/LTE , U5G forced to 5G n1</b></sub>
    </td>
  </tr>
</table>

# u5gmax-bandfixer

> [!IMPORTANT]
> **4G/LTE Band 1 (`B1`) (2,100 MHz) to 5G `n1` migration:**
>
> 4G/LTE Band 1 (`B1`) (2,100 MHz) is still active at select sites. While 4G/5G Dynamic Spectrum Sharing (DSS) on this frequency is currently being shut down to prioritize 5G (`n1`), pure 4G/LTE Band 1 (`B1`) remains operational at older 4G-only towers, indoor repeaters, and sites awaiting hardware upgrades.
> At sites where the migration has been completed, 4G/LTE Band 1 (`B1`) is no longer available.
> 
> Consequently, a sudden drop in bandwidth can occur at a migrated site. In cases where 4G/LTE Band 1 (`B1`) was previously combined with 5G `n28` (leaving U5G stuck on `n28`), the removal of 4G/LTE Band 1 (`B1`) results in an entire frequency band missing afterward.

---

## Persistent LTE/5G band enforcement for the UniFi U5G-Max modem, managed automatically from your UCG/UDM.

Works natively with both newer UniFi Network versions (PostgreSQL) and older versions (MongoDB) — the right database backend is detected automatically.

> [!NOTE]
> **Important:** Before making any band changes, it is strongly recommended to check which frequency bands are supported by your mobile carrier **and** which bands your local cell tower actually provides — otherwise you risk losing connectivity. Don't worry if this happens: simply open the interactive management menu via `u5gmax-bandfixer` (**3) Configure bands**) — or call `u5gmax-bandfixer bands` directly — and switch to a band configuration that works with your local tower. A helpful tool for checking local towers and bands is [CellMapper](https://www.cellmapper.net/).

---

## Why This Exists

On many 5G networks, the 700 MHz band (**n28**, 2×10 MHz) penetrates walls much better than higher-capacity mid-band frequencies. As a result, the UniFi U5G-Max frequently locks onto **n28** for signal strength and stays stuck there, even when faster **n78** (3.6 GHz) or **n1** (2100 MHz) or 4G/LTE carrier aggregation (**B1/B3/B7/B32**) are available, resulting in significantly lower throughput.

Enforcing band preferences manually on the U5G-Max is not enough because:

- **No UniFi UI support:** UniFi Network does not expose cellular band locking for the U5G-Max.
- **Silent controller resets:** On provisioning or reconfiguration events, the UniFi controller pushes a default radio config that re-enables all bands.
- **Ephemeral modem storage (`tmpfs`):** The U5G-Max runs in volatile memory — SSH keys, host keys, and manual `uiwwand-ctl` changes are wiped on every modem reboot.

`u5gmax-bandfixer` solves this permanently from the UCG/UDM persistent `/data/` partition with an **Interactive Band Builder**.

---

## Interactive Band Builder

During installation — and at any time afterwards from the interactive management menu (`u5gmax-bandfixer` → **3) Configure bands**, or directly via `u5gmax-bandfixer bands`) — the **Interactive Band Builder** guides you through selecting the exact bands to enforce:

1. **Step 1/2 — 4G/LTE Bands:** Toggle preferred 4G/LTE bands (`B1`, `B3`, `B7`, `B8`, `B20`, `B32`), toggle all/none (`a` / `n`), or toggle any additional 4G/LTE band via `b` (e.g. `b28`, `b42`).
2. **Step 2/2 — 5G NR Bands:** Toggle preferred 5G bands (`n1`, `n28`, `n78`), add any other band via `n` (e.g. `n3`, `n7`, `n77`), or select none (`n`) for pure 4G/LTE -only mode (`mode=lte`). You can also optionally configure separate band lists for **5G SA** and **5G NSA**.
   
> [!NOTE]
> If your initial band selection doesn't meet your expectations, don't be discouraged: try testing different band combinations via the interactive management menu (`u5gmax-bandfixer` → **3) Configure bands**, or directly with `u5gmax-bandfixer bands`).
>
> In my case, my cell tower provides 4G/LTE + 5G `n1` + `n28` and **no** `n78`. My regular 5G connection gets stuck on `n28`.
>
> If I don't disable `n78` in addition to `n28` via the **Interactive Band Builder** (so only `n1` is enabled), the U5G does not negotiate the optimal 4G/LTE carrier aggregation...for whatever reason. In other words, even if my cell tower doesn't provide `n78` at all, I still need to disable it in order to achieve full aggregation and bandwidth.
>
> Unfortunately, I am not a senior mobile communications engineer.
>
> In summary, some "trial and error" may be required to find the optimal settings for your location (which is also due to the internal modem logic).

---

## Everything Handled Automatically

- **Automatic database detection (`lib.sh`):** Queries the local UniFi Network database (PostgreSQL on newer versions, MongoDB on older versions) for any adopted `UMBBE*` device and its site's Device SSH credentials.
- **2-minute band enforcement (`band-fix.sh`):** Runs every 2 minutes via cron (`*/2 * * * *`), reads the live SIM ICCID via `get-sim-state`, checks `get-radio-pref` against your configured bands, applies `set-radio-pref` only when non-compliant, and verifies the result after a brief commit pause (with automatic retry for transient modem/daemon errors).
- **3G/WCDMA fallback recovery (`band-fix.sh`):** Checks `get-radio-status` on every run. If the modem ever gets stuck on `WCDMA`, it forces the configured radio mode (`5gnr,lte` or `lte`), polls up to 60 seconds for reregistration, and then re-verifies band compliance.
- **Self-healing after modem reboots & IP/credential changes (`band-fix.sh`):** Because the U5G-Max runs on `tmpfs`, a modem reboot erases its SSH host keys and `authorized_keys` (and may assign a new WAN/LAN IP). When SSH fails, `band-fix.sh` polls the UniFi database for the updated IP, syncs rotated UniFi device SSH credentials if they changed, verifies the target IP directly against the local UniFi database, rescans the host key, reinstalls the public key (into both `/etc/dropbear/authorized_keys` for Dropbear and `~/.ssh/authorized_keys`, regenerating `.pub` automatically if needed), and continues enforcing bands.
- **Firmware-update & gateway-reboot persistence (`on-boot.sh`):** Triggered via `@reboot` (and automatically hooked into Community-Tool `/data/on_boot.d/` if present), restores `/etc/cron.d/u5gmax-bandfixer`, recurring reboot schedules, `/usr/local/sbin/u5gmax-bandfixer`, and `sshpass` if a UniFi OS update wiped them, then polls up to 10 minutes until the U5G-Max is reachable via SSH and `band-fix.sh` succeeds. *(Note: After a full UniFi OS rootfs upgrade without Community-Tool `/data/on_boot.d`, running `bash /data/u5gmax-bandfixer/on-boot.sh` once restores everything immediately from `/data/`.)*
- **Scheduled modem reboots (`reboot-modem.sh`):** Supports one-time, daily, and weekly reboots (useful if your carrier's PPPoE/mobile IP renewal drifts into daytime hours). Verifies SSH connectivity beforehand (self-healing via `band-fix.sh` if keys or IP changed), removes one-time schedules only after the reboot command succeeds, waits 60 seconds for shutdown, polls TCP port 22 via `ssh-keyscan` (up to 14 min with periodic DB IP refresh), and invokes `band-fix.sh` with up to 12 automatic retries (~3 min) to self-heal SSH and re-apply bands as soon as the modem is back online.
- **Cron-safe execution & housekeeping:** Uses a kernel `flock` singleton lock in `/run` (with atomic `mkdir` fallback) for both `band-fix.sh` and `on-boot.sh` so overlapping runs never collide, wraps database, SSH, and `ssh-keyscan` calls in hard `SIGKILL` timeouts, keeps ephemeral I/O scratch files in RAM (`/run/u5gmax-bandfixer`, `chmod 700`) to avoid flash wear on `/data`, and rotates `band-fix.log` once it exceeds 512 KB.

### Recovery & Re-Enforcement Timings

How quickly your band configuration is re-applied once the hardware has finished booting *(note: a full U5G-Max hardware reboot itself takes ~2–5 minutes before SSH/port 22 comes back up)*:
> So, don't panic if the modifications aren't immediately re-applied after a restart...just wait some minutes.

| Scenario | Time Until Bands Are Re-Applied | How It Works |
| :--- | :--- | :--- |
| **Gateway reboot only** *(modem stays online)* | **~5–15 seconds** | `on-boot.sh` uses the cached modem IP immediately, verifies SSH port 22, and runs `band-fix.sh` without waiting for the UniFi DB to finish booting. |
| **Gateway + modem reboot** *(e.g. power outage)* | **~15–45 seconds** *(after modem boot & UniFi DB ready)* | `on-boot.sh` polls port 22 every 10s (up to 10 min), then invokes `band-fix.sh` to self-heal the SSH key and enforce bands — automatically retrying every 15s on transient UniFi DB, `uiwwand`, or `modem busy` states. |
| **Scheduled modem reboot** *(`reboot-modem.sh`)* | **~20–45 seconds** *(after modem boot)* | Self-heals SSH beforehand if needed, waits 60s for shutdown, polls port 22 every 10s (up to 14 min), pauses 10s for `uiwwand`, then runs `band-fix.sh` with up to 12 automatic 15s retries (~3 min; 2-min cron as fallback). |
| **Manual / unplanned modem reboot** *(UniFi UI, crash, power cycle)* | **~10 seconds to max. 2 minutes** *(avg. ~1 min after modem boot)* | Caught on the next `*/2` cron tick; `band-fix.sh` self-heals the wiped SSH key, re-applies bands, and verifies after a 2s commit pause. |
| **Silent controller reset / UniFi Network app update** | **~5 seconds to max. 2 minutes** *(avg. ~1 min)* | App updates do not touch `/etc/cron.d/` or `sshpass`; any band reset is detected on the next `*/2` cron tick, corrected immediately, and verified after a 2s commit pause. |
| **U5G-Max modem firmware update** | **~10 seconds to max. 2 minutes** *(avg. ~1 min after modem boot)* | **Fully automatic.** Modem `tmpfs` wipe is caught on the next `*/2` cron tick; `band-fix.sh` self-heals the SSH key and restores bands. |
| **3G / WCDMA fallback** *(modem temporarily stuck on 3G)* | **+10 to max. 60 seconds** | Forces configured radio mode (`5gnr,lte` or `lte`) and polls `get-radio-status` every 10s until LTE/5G reregisters, then enforces and verifies bands. |
| **⚠️ UniFi OS firmware upgrade (UCG/UDM)** *(full rootfs image upgrade)* | **⚠️ One-time manual trigger required** *(~10–30s; automatic only with Community-Tool `/data/on_boot.d`)* | A full UniFi OS image upgrade wipes `/etc/cron.d/`, `/usr/local/sbin/`, and `sshpass`, while `/data/u5gmax-bandfixer/` stays intact. Run `bash /data/u5gmax-bandfixer/on-boot.sh` **once** after the upgrade to restore everything automatically (no re-install needed). |

> [!IMPORTANT]
> **UniFi OS Firmware Upgrade vs. App / Modem Updates:**
> - **UniFi Network app updates** and **U5G-Max modem firmware updates** are handled **100% automatically**.
> - **UniFi OS firmware upgrades on the gateway (UCG/UDM)** rewrite the root filesystem and remove `/etc/cron.d/u5gmax-bandfixer`, `/usr/local/sbin/u5gmax-bandfixer`, and `sshpass`. Your settings, keys, and scripts on `/data/u5gmax-bandfixer/` remain untouched — simply run the following command **once** after a UniFi OS upgrade to restore everything immediately *(not needed if Community-Tool `/data/on_boot.d/` is installed)*:
>   ```bash
>   bash /data/u5gmax-bandfixer/on-boot.sh
>   ```


---

## Requirements

- **UCG/UDM** with root SSH access
- **UniFi U5G-Max** (any `UMBBE*` model) adopted in UniFi Network
- `python3` and `curl` available on the UCG/UDM (preinstalled on UniFi OS)
- `sshpass` (installed automatically via `apt-get` during setup if not already present)
> [!CAUTION]
> **Device SSH must be enabled** in UniFi Network (**Settings → Updates → Application "Network" → Device Updates → Device SSH Authentication**).

---

<a id="installation"></a>
## <img src="assets/heading-installation.svg" alt="Installation" height="28">

### Option 1: Direct one-line install from GitHub (recommended)

SSH into your UCG/UDM as `root` and run:

```bash
curl -fsSL https://raw.githubusercontent.com/ManuelDrescher/u5gmax-bandfixer/main/install.sh | bash
```

All interactive prompts read directly from `/dev/tty`, so the Interactive Band Builder works cleanly even when piped through `bash`.

### What `install.sh` Does

1. Detects your UniFi database backend (PostgreSQL or MongoDB).
2. Launches the **Interactive Band Builder** so you can choose your 4G/LTE and 5G NR bands.
3. Installs `sshpass` if missing.
4. Reads the UniFi Device SSH username/password and the adopted U5G-Max IP from the database.
5. Generates a dedicated `ed25519` SSH key pair, scans the modem's host key, and installs the public key on the U5G-Max (`/etc/dropbear/authorized_keys` and `~/.ssh/authorized_keys`).
6. Reads the active SIM ICCID and writes `/data/u5gmax-bandfixer/config` (mode `600`).
7. Downloads (with `curl -fsSL` + `bash -n` syntax validation) and installs all scripts to `/data/u5gmax-bandfixer/` and the CLI to `/usr/local/sbin/u5gmax-bandfixer`.
8. Creates `/etc/cron.d/u5gmax-bandfixer` (`@reboot` + every 2 minutes) and runs the initial band fix immediately.

---

## Interactive Management Menu

The easiest and recommended way to control and monitor `u5gmax-bandfixer` is the built-in **interactive management menu**. Just run:

```bash
u5gmax-bandfixer
```

It displays a live status dashboard — active bands, database backend, U5G-Max IP, cron status, last run/result, **live serving 5G/4G/LTE band & signal quality**, and reboot schedule — and gives you one-key access to every function:

```text
╔════════════════════════════════════════════════════╗
║                  u5gmax-bandfixer                  ║
║          LTE/5G Band Fixer — UniFi U5G-Max         ║
╠════════════════════════════════════════════════════╣
  Bands:        LTE: 1,3,7,8,20,32 | 5G: 1
  Database:     PostgreSQL (/run/postgresql:5434/unifi-network)
  U5G-Max IP:   192.168.1.x
  Cron:         active (every 2 min)
  Last run:     2026-05-01 12:00:01
  Result:       ✓ Compliant
  Signal/Band:  5G NSA n1, 4G/LTE B3+B7 · 82% (Good)
  Reboot:       not scheduled
╠════════════════════════════════════════════════════╣
  1) Force band check & fix now
  2) Show current band status
  3) Configure bands (Interactive Band Builder)
  4) Show logs
  5) Reinstall SSH key on U5G-Max
  6) Schedule modem reboot (once / daily / weekly)
  7) System diagnostics (DB, SSH, permissions)
  8) Update scripts from GitHub
  9) Uninstall
  0) Exit
╚════════════════════════════════════════════════════╝
```

### Direct CLI Parameters

Prefer skipping the menu? Every menu action can also be invoked directly from the shell by passing its parameter:

| Command | Menu Option | Description |
| :--- | :--- | :--- |
| `u5gmax-bandfixer` | **Main Menu** | Open the interactive management menu (recommended). |
| `u5gmax-bandfixer check` | `1)` | Run `band-fix.sh` immediately to check and enforce configured bands. |
| `u5gmax-bandfixer status` | `2)` | Query the modem live and display radio mode + 4G/LTE / 5G SA / 5G NSA compliance, with an option to apply the fix immediately on mismatch. |
| `u5gmax-bandfixer bands` | `3)` | Launch the **Interactive Band Builder** directly to change your 4G/LTE / 5G NR bands and optionally apply immediately. |
| `u5gmax-bandfixer logs` | `4)` | Display the last 50 lines of `band-fix.log` with an option to `tail -f` live. |
| `u5gmax-bandfixer reinstall-key` | `5)` | Refresh UniFi SSH credentials from the database, rescan the modem host key, and reinstall the SSH public key on the U5G-Max. |
| `u5gmax-bandfixer reboot-schedule` | `6)` | Create, modify, or cancel a one-time, daily, or weekly modem reboot schedule (uses the gateway's local system timezone). |
| `u5gmax-bandfixer diag` | `7)` | Run system diagnostics: verify configured bands, DB backend, detected modem model/IP, Device SSH state, `config` permissions (`600`), and live SSH connectivity. |
| `u5gmax-bandfixer update` | `8)` | Download the latest scripts from GitHub (verified via `curl -fsSL` and `bash -n` before replacing any file). |
| `u5gmax-bandfixer uninstall` | `9)` | Interactively confirm and completely remove the tool from the UCG/UDM. |

---

## Security & Hardening Notes

- **Key-based SSH:** Normal operation uses a dedicated `ed25519` key pair (`chmod 600`) with `IdentitiesOnly=yes`, `StrictHostKeyChecking=yes`, and a local `known_hosts` file.
- **Protected configuration:** All config updates are written atomically via `mktemp` inside a `chmod 700` temp directory, single-quoted against shell expansion, and locked to `chmod 600` (root-only). The SIM ICCID is cached separately in `iccid_cache.txt` rather than mutating `config` with `sed -i`.
- **Verified self-healing:** Before ever sending the UniFi controller SSH password via `sshpass` (read from a temporary `chmod 600` file in RAM under `/run/u5gmax-bandfixer`, never passed on the command line), `band-fix.sh` re-verifies the target IP directly against the local UniFi database.
- **Strict input validation & log sanitization:** IP addresses (including octet range `0–255`), SSH usernames, band lists, and SIM ICCIDs are strictly validated before use; log messages strip CR/LF and non-printable characters to prevent log injection.
- **Verified downloads:** All remote script fetches use `curl -fsSL` and pass `bash -n` syntax validation before replacing local scripts.

---

## Troubleshooting

1. **Run diagnostics first** (via `u5gmax-bandfixer` → **7) System diagnostics**, or directly via parameter):
   ```bash
   u5gmax-bandfixer diag
   ```
2. **Inspect the log** (via `u5gmax-bandfixer` → **4) Show logs**, or directly):
   ```bash
   tail -n 100 /data/u5gmax-bandfixer/band-fix.log
   ```
3. **Common issues:**
   - *Device SSH disabled:* Enable Device SSH in UniFi Network (**Settings → Updates → Application "Network" → Device Updates → Device SSH Authentication**) and verify a username and password are set.
   - *Modem unreachable right after reboot:* The U5G-Max takes ~5 minutes to boot and initialize its SIM/radio daemon; wait and trigger a check via `u5gmax-bandfixer` (**1) Force band check & fix now**) or directly via `u5gmax-bandfixer check`.
   - *Different PostgreSQL port:* If your UniFi OS uses a non-default PostgreSQL port, set `PG_PORT` in `/data/u5gmax-bandfixer/config` (default is `5434`).

---

## Uninstall

Open the interactive management menu (`u5gmax-bandfixer` → **9) Uninstall**), or invoke the uninstall parameter directly:

```bash
u5gmax-bandfixer uninstall
```

Or run the uninstaller directly:

```bash
bash /data/u5gmax-bandfixer/uninstall.sh
```

This removes the SSH key from the U5G-Max (best-effort), deletes both cron files (`/etc/cron.d/u5gmax-bandfixer` and `/etc/cron.d/u5gmax-bandfixer-reboot`), removes `/usr/local/sbin/u5gmax-bandfixer` (and `/data/on_boot.d/99-u5gmax-bandfixer.sh` if present), and deletes `/data/u5gmax-bandfixer/`.
> [!CAUTION]
> Active modem band settings remain in effect until the next modem reboot.

---

## Disclaimer

* Not affiliated with Ubiquiti Inc. or any mobile carrier. Use at your own risk. Originally inspired by community [u5gmax-bandfix](https://github.com/royrijpma/u5gmax-bandfix) workflows and redesigned with UniFi Network PostgreSQL support and an Interactive Band Builder.
* Created with the assistance of Gemini Coding.
