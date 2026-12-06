<table>
  <tr>
    <td align="center" width="50%">
      <img src="assets/B3_n28.png" alt="4G/LTE B3 anchor with 5G n28" width="100%"><br>
      <sub><b>4G/LTE B3 anchor with 5G n28</b></sub>
    </td>
    <td align="center" width="50%">
      <img src="assets/B3_n1_lock.png" alt="4G/LTE B3 anchor with 5G n1 forced" width="100%"><br>
      <sub><b>4G/LTE B3 anchor with 5G n1 forced</b></sub>
    </td>
  </tr>
</table>

# u5gmax-telekom-bandfixer

> [!IMPORTANT]
> **Deutsche Telekom — LTE Band 1 (2,100 MHz) / 5G n1 Update (May 2026):**
>
> LTE Band 1 (2,100 MHz) is still active at select Telekom sites. While Telekom shut down 4G/5G Dynamic Spectrum Sharing (DSS) on this frequency in **May 2026** to prioritize 5G (**n1**), pure LTE Band 1 (**B1**) remains operational at older 4G-only towers, indoor repeaters, and sites awaiting hardware upgrades.
>
> Please note that this can lead to a general reduction in bandwidth if your connection previously used 4G/LTE carrier aggregation on Band 1 (**B1**) combined with 5G: once Band 1 (**B1**) is moved exclusively to 5G (**n1**) at your tower, the modem profile-logic may prevent the previously LTE-based Band 1 (**B1**) from being utilized on 5G (**n1**), and/or the modem may not (yet) support aggregating that combination.

---

## Persistent LTE/5G band enforcement for the UniFi U5G-Max modem on Deutsche Telekom (Germany), managed automatically from your UCG/UDM.

Works natively with both newer UniFi Network versions (PostgreSQL) and older versions (MongoDB) — the right database backend is detected automatically.

> [!NOTE]
> The script also works with other carriers, though the preset bands are tailored for Deutsche Telekom (Germany). Alternatively, you can use the **Interactive Band Builder** at any time.
>
> **Important:** Before making any band changes, it is strongly recommended to check which frequency bands are supported by your mobile carrier **and** which bands your local cell tower actually provides — otherwise you risk losing connectivity. A helpful tool for checking local towers and bands is [CellMapper](https://www.cellmapper.net/).

---

## Why This Exists

On Deutsche Telekom's 5G network, the 700 MHz band (**n28**, 2×10 MHz) penetrates walls much better than higher-capacity mid-band frequencies. As a result, the UniFi U5G-Max frequently locks onto **n28** for signal strength and stays stuck there, even when faster **n78** (3.6 GHz) or **n1** (2100 MHz) or LTE carrier aggregation (**B1/B3/B7/B32**) are available, resulting in significantly lower throughput.

Enforcing band preferences manually on the U5G-Max is not enough because:

- **No UniFi UI support:** UniFi Network does not expose cellular band locking for the U5G-Max.
- **Silent controller resets:** On provisioning or reconfiguration events, the UniFi controller pushes a default radio config that re-enables all bands.
- **Ephemeral modem storage (`tmpfs`):** The U5G-Max runs in volatile memory — SSH keys, host keys, and manual `uiwwand-ctl` changes are wiped on every modem reboot.

`u5gmax-telekom-bandfixer` solves this permanently from the UCG/UDM persistent `/data/` partition with **4 Telekom DE presets** plus an **Interactive Custom Band Builder**.

---

## Telekom DE Band Profiles & Custom Band Builder

Four Telekom-specific presets and an interactive custom band builder are built in (five options in total), and you can switch or customize them at any time via `u5gmax-telekom-bandfixer profile`:

| # | Profile | LTE (`lte_band`) | 5G SA (`nr5g_sa_band`) | 5G NSA (`nr5g_nsa_band`) | Best For |
| :- | :--- | :--- | :--- | :--- | :--- |
| **1** | Telekom DE (Recommended — Block n28) *(default)* | `1,3,7,8,20,32` | `1,78` | `1,78` | Towers with `n78` or strong `n1`. Blocks `n28` while keeping `B8`/`B20` for coverage and LTE fallback. |
| **2** | Telekom DE (Mid/High-Only) | `1,3,7,32` | `1,78` | `1,78` | Strong mid-band locations where the modem otherwise stays anchored on low-band `B20` or `B8`. |
| **3** | Telekom DE (4CA LTE-Only) | `1,3,7,8,20,32` | `off` *(mode=`lte`)* | `off` *(mode=`lte`)* | Pure 4G/LTE carrier aggregation with 5G and 3G disabled. Note: omits 2100 MHz on towers where Band 1 moved exclusively to 5G `n1`. |
| **4** | Telekom DE (All Bands + 3G Lock) | `1,3,7,8,20,32` | `1,28,78` | `1,28,78` | Default behavior **(as without the script)**, but 3G fallback is blocked. |
| **5** | Custom (Interactive Band Builder) | *User-selected* | *User-selected* | *User-selected* | Custom selection of LTE and 5G bands via the interactive menu. |

> [!IMPORTANT]
> **Towers with 5G `n1` + `n28` only (following the May 2026 LTE Band 1 → 5G `n1` migration mentioned above):**
>
> If your connected cell tower **only** provides **`n1`** and **`n28`** on 5G (alongside 4G/LTE), the U5G-Max may lock onto **`n28`**, apparently due to missing modem profile logic, and will not use **`n1`** at all.
>
> To force the significantly faster 5G **`n1`** band, use **Option 5 — Custom (Interactive Band Builder)**:
> 1. Explicitly **deselect LTE Band 1 (`B1`)** in the 4G/LTE band selection.
> 2. Enable **only `n1`** in the 5G NR band selection.
>
> With this configuration, the U5G-Max will switch to and use the significantly faster 5G **`n1`** band.

---

## What It Does & How the Scripts Work Together

All persistent files live on the UCG/UDM under `/data/u5gmax-telekom-bandfixer/`. Rather than installing anything permanently on the modem, the UCG/UDM monitors and configures the U5G-Max over SSH via `uiwwand-ctl`.

```
UCG/UDM (/data/u5gmax-telekom-bandfixer/ — persistent)
├── lib.sh                        Shared DB layer (PostgreSQL + MongoDB), profiles, custom builder, atomic config
├── band-fix.sh                   Core enforcement engine (runs every 5 min via cron)
├── on-boot.sh                    Boot persistence & firmware-update self-restore (@reboot cron)
├── reboot-modem.sh               Scheduled modem reboot with post-reboot recovery
├── u5gmax-telekom-bandfixer.sh   Interactive CLI (installed to /usr/local/sbin/u5gmax-telekom-bandfixer)
├── uninstall.sh                  Clean removal of keys, cron jobs, CLI, and data directory
├── config                        Settings & cached device SSH credentials (chmod 600, root-only)
├── id_ed25519 / id_ed25519.pub   Dedicated SSH key pair for passwordless modem access
├── known_hosts                   Pinned SSH host key of the U5G-Max
├── last_ip.txt                   Cached modem IP address
├── iccid_cache.txt               Cached active SIM ICCID
└── band-fix.log                  Timestamped audit log (auto-rotated at 512 KB)
          │
          │  SSH (ed25519 key-based)
          ▼
UniFi U5G-Max (any adopted UMBBE* hardware revision)
└── uiwwand-ctl                   Reads SIM/radio status & enforces radio mode + selected bands
```

### Everything Handled Automatically

- **Automatic database detection (`lib.sh`):** Queries the local UniFi Network database (PostgreSQL on newer versions, MongoDB on older versions) for any adopted `UMBBE*` device and its site's Device SSH credentials.
- **5-minute band enforcement (`band-fix.sh`):** Runs every 5 minutes via cron (`*/5 * * * *`), reads the live SIM ICCID via `get-sim-state`, checks `get-radio-pref` against the active profile or custom selection, applies `set-radio-pref` only when non-compliant, and verifies the result immediately.
- **3G/WCDMA fallback recovery (`band-fix.sh`):** Checks `get-radio-status` on every run. If the modem ever gets stuck on `WCDMA`, it forces the configured radio mode (`5gnr,lte` or `lte`), polls up to 60 seconds for reregistration, and then re-verifies band compliance.
- **Self-healing after modem reboots & IP/credential changes (`band-fix.sh`):** Because the U5G-Max runs on `tmpfs`, a modem reboot erases its SSH host keys and `authorized_keys` (and may assign a new WAN/LAN IP). When SSH fails, `band-fix.sh` polls the UniFi database for the updated IP, syncs rotated UniFi device SSH credentials if they changed, verifies the target IP directly against the local UniFi database, rescans the host key, reinstalls the public key (into both `/etc/dropbear/authorized_keys` for Dropbear and `~/.ssh/authorized_keys`), and continues enforcing bands.
- **Firmware-update & gateway-reboot persistence (`on-boot.sh`):** Triggered via `@reboot`, restores `/etc/cron.d/u5gmax-telekom-bandfixer`, recurring reboot schedules, and `/usr/local/sbin/u5gmax-telekom-bandfixer` if a UniFi OS update wiped them, then polls up to 10 minutes until the U5G-Max is reachable via SSH and `band-fix.sh` succeeds.
- **Scheduled modem reboots (`reboot-modem.sh`):** Supports one-time, daily, and weekly reboots (useful if your Telekom PPPoE/mobile IP renewal drifts into daytime hours). After sending the reboot command and waiting 60 seconds for the reboot cycle to start, it polls TCP port 22 via `ssh-keyscan` (since the old SSH key is wiped on reboot) and invokes `band-fix.sh` with automatic retries to self-heal SSH and re-apply bands as soon as the modem is back online.
- **Cron-safe execution & housekeeping:** Uses an atomic `mkdir` singleton lock in `/run` (with stale-PID cleanup) so overlapping runs never collide, wraps database, SSH, and `ssh-keyscan` calls in hard `SIGKILL` timeouts, and rotates `band-fix.log` once it exceeds 512 KB.

### Recovery & Re-Enforcement Timings

How quickly your band profile is re-applied once the hardware has finished booting *(note: a full U5G-Max hardware reboot itself takes ~2–5 minutes before SSH/port 22 comes back up)*:

| Scenario | Time Until Bands Are Re-Applied | How It Works |
| :--- | :--- | :--- |
| **Gateway reboot only** *(modem stays online)* | **~5–15 seconds** | `on-boot.sh` uses the cached modem IP immediately, verifies SSH port 22, and runs `band-fix.sh` without waiting for the UniFi DB to finish booting. |
| **Gateway + modem reboot** *(e.g. power outage)* | **~10–30 seconds** *(after modem boot)* | `on-boot.sh` polls port 22 every 10s, then invokes `band-fix.sh` to reinstall the SSH key and enforce bands (retrying every 15s while `uiwwand` initializes). |
| **Scheduled modem reboot** *(`reboot-modem.sh`)* | **~15–30 seconds** *(after modem boot)* | Waits 60s for shutdown, polls port 22 every 10s, pauses 10s for `uiwwand`, then runs `band-fix.sh` with automatic 15s retries. |
| **Manual / unplanned modem reboot** *(UniFi UI, crash, power cycle)* | **~5 seconds to max. 5 minutes** *(avg. ~2.5 min after modem boot)* | Caught on the next `*/5` cron tick; `band-fix.sh` self-heals the wiped SSH key and re-applies bands in ~3–5s. |
| **Silent controller reset** *(UniFi resets bands without reboot)* | **~2 seconds to max. 5 minutes** *(avg. ~2.5 min)* | Detected on the next `*/5` cron tick and corrected immediately (~1–2s). |
| **3G / WCDMA fallback** *(modem temporarily stuck on 3G)* | **+10 to max. 60 seconds** | Forces configured radio mode (`5gnr,lte` or `lte`) and polls `get-radio-status` every 10s until LTE/5G reregisters, then enforces bands. |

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
curl -fsSL https://raw.githubusercontent.com/ManuelDrescher/u5g-telekom-bandfixer/main/install.sh | bash
```

All interactive prompts read directly from `/dev/tty`, so profile selection works cleanly even when piped through `bash`.

### What `install.sh` Does

1. Detects your UniFi database backend (PostgreSQL or MongoDB).
2. Prompts you to choose one of the **4 Telekom DE presets** or launch the **Interactive Custom Band Builder**.
3. Installs `sshpass` if missing.
4. Reads the UniFi Device SSH username/password and the adopted U5G-Max IP from the database.
5. Generates a dedicated `ed25519` SSH key pair, scans the modem's host key, and installs the public key on the U5G-Max (`/etc/dropbear/authorized_keys` and `~/.ssh/authorized_keys`).
6. Reads the active SIM ICCID and writes `/data/u5gmax-telekom-bandfixer/config` (mode `600`).
7. Downloads (with `curl -fsSL` + `bash -n` syntax validation) and installs all scripts to `/data/u5gmax-telekom-bandfixer/` and the CLI to `/usr/local/sbin/u5gmax-telekom-bandfixer`.
8. Creates `/etc/cron.d/u5gmax-telekom-bandfixer` (`@reboot` + every 5 minutes) and runs the initial band fix immediately.

---

## Usage & CLI Subcommands

Open the interactive management menu (shows active database backend, U5G-Max IP, cron status, last result, live serving 5G/LTE band & signal quality, and reboot schedule):

```bash
u5gmax-telekom-bandfixer
```

Or run any action directly from the shell:

| Command | Description |
| :--- | :--- |
| `u5gmax-telekom-bandfixer` | Open the interactive management menu. |
| `u5gmax-telekom-bandfixer check` | Run `band-fix.sh` immediately to check and enforce configured bands. |
| `u5gmax-telekom-bandfixer status` | Query the modem live and display radio mode + LTE / 5G SA / 5G NSA compliance, with an option to apply the fix immediately on mismatch. |
| `u5gmax-telekom-bandfixer profile` | Switch between the 4 Telekom DE presets or launch the **Interactive Custom Band Builder** and optionally apply immediately. |
| `u5gmax-telekom-bandfixer logs` | Display the last 50 lines of `band-fix.log` with an option to `tail -f` live. |
| `u5gmax-telekom-bandfixer reinstall-key` | Refresh UniFi SSH credentials from the database, rescan the modem host key, and reinstall the SSH public key on the U5G-Max. |
| `u5gmax-telekom-bandfixer reboot-schedule` | Create, modify, or cancel a one-time, daily, or weekly modem reboot schedule (uses the gateway's local system timezone). |
| `u5gmax-telekom-bandfixer diag` | Run system diagnostics: verify active profile, DB backend, detected modem model/IP, Device SSH state, `config` permissions (`600`), and live SSH connectivity. |
| `u5gmax-telekom-bandfixer update` | Download the latest scripts from GitHub (verified via `curl -fsSL` and `bash -n` before replacing any file). |
| `u5gmax-telekom-bandfixer uninstall` | Interactively confirm and completely remove the tool from the UCG/UDM. |

---

## Security & Hardening Notes

- **Key-based SSH:** Normal operation uses a dedicated `ed25519` key pair (`chmod 600`) with `StrictHostKeyChecking=yes` and a local `known_hosts` file.
- **Protected configuration:** All config updates are written atomically via `mktemp` inside a `chmod 700` temp directory, single-quoted against shell expansion, and locked to `chmod 600` (root-only). The SIM ICCID is cached separately in `iccid_cache.txt` rather than mutating `config` with `sed -i`.
- **Verified self-healing:** Before ever sending the UniFi controller SSH password via `sshpass` (read from a temporary `chmod 600` file, never passed on the command line), `band-fix.sh` re-verifies the target IP directly against the local UniFi database.
- **Strict input validation & log sanitization:** IP addresses (including octet range `0–255`), SSH usernames, band lists, and SIM ICCIDs are strictly validated before use; log messages strip CR/LF and non-printable characters to prevent log injection.
- **Verified downloads:** All remote script fetches use `curl -fsSL` and pass `bash -n` syntax validation before replacing local scripts.

---

## Troubleshooting

1. **Run diagnostics first:**
   ```bash
   u5gmax-telekom-bandfixer diag
   ```
2. **Inspect the log:**
   ```bash
   tail -n 100 /data/u5gmax-telekom-bandfixer/band-fix.log
   ```
3. **Common issues:**
   - *Device SSH disabled:* Enable Device SSH in UniFi Network (**Settings → Updates → Application "Network" → Device Updates → Device SSH Authentication**) and verify a username and password are set.
   - *Modem unreachable right after reboot:* The U5G-Max takes ~5 minutes to boot and initialize its SIM/radio daemon; wait and re-run `u5gmax-telekom-bandfixer check`.
   - *Different PostgreSQL port:* If your UniFi OS uses a non-default PostgreSQL port, set `PG_PORT` in `/data/u5gmax-telekom-bandfixer/config` (default is `5434`).

---

## Uninstall

Either use the CLI:

```bash
u5gmax-telekom-bandfixer uninstall
```

Or run the uninstaller directly:

```bash
bash /data/u5gmax-telekom-bandfixer/uninstall.sh
```

This removes the SSH key from the U5G-Max (best-effort), deletes both cron files (`/etc/cron.d/u5gmax-telekom-bandfixer` and `/etc/cron.d/u5gmax-telekom-bandfixer-reboot`), removes `/usr/local/sbin/u5gmax-telekom-bandfixer`, and deletes `/data/u5gmax-telekom-bandfixer/`.
> [!CAUTION]
> Active modem band settings remain in effect until the next modem reboot.

---

## Disclaimer

* Not affiliated with Ubiquiti Inc. or Deutsche Telekom AG. Use at your own risk. Originally inspired by community [u5gmax-bandfix](https://github.com/royrijpma/u5gmax-bandfix) workflows and redesigned for Deutsche Telekom DE and UniFi Network PostgreSQL support.
* Created with the assistance of Gemini Coding.
