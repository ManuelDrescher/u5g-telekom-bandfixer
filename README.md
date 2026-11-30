# u5gmax-telekom-bandfixer

Persistente LTE/5G-Bandsteuerung für das **UniFi U5G-Max** vom UniFi Cloud Gateway (UCG Fiber, UDM Pro/SE) — optimiert für **Telekom Deutschland** (sperrt langsames 700-MHz-`n28`) und kompatibel mit **UniFi Network PostgreSQL** (Port `5434`, `unifi-network`) sowie **MongoDB** (`27117/ace`).

Repository: `https://github.com/ManuelDrescher/u5g-telekom-bandfixer`

## Installation direkt auf dem UCG (per `curl`)

Als `root` per SSH auf dem UniFi Cloud Gateway ausführen:

```bash
curl -fsSL https://raw.githubusercontent.com/ManuelDrescher/u5g-telekom-bandfixer/main/install.sh | bash
```

Alternativ lokal nach `git clone`:

```bash
git clone https://github.com/ManuelDrescher/u5g-telekom-bandfixer.git
cd u5g-telekom-bandfixer
bash install.sh
```

## Enthaltene Telekom-Profile

| Profil | LTE (`lte_band`) | 5G SA (`nr5g_sa_band`) | 5G NSA (`nr5g_nsa_band`) | Zweck |
| :--- | :--- | :--- | :--- | :--- |
| **Telekom DE (Empfohlen)** | `1,3,7,8,20,32` | `1,78` | `1,78` | Sperrt `n28`, behält B8/B20 als NSA-Anker/Ausfallschutz |
| **Telekom DE (Mid/High-Only)** | `1,3,7,32` | `1,78` | `1,78` | Sperrt `n28` sowie Low-Band LTE (B8/B20) |
| **Custom** | frei wählbar | frei wählbar | frei wählbar | Individuelle Band-Auswahl |

(Odido NL und Free Mobile FR sind ebenfalls enthalten.)

## Bedienung nach der Installation

Interaktives Menü öffnen:

```bash
u5gmax-telekom-bandfixer
```

Direkte Unterbefehle:

```bash
u5gmax-telekom-bandfixer check            # Band-Prüfung & Fix sofort ausführen
u5gmax-telekom-bandfixer status           # Aktuelle Band-Konfiguration anzeigen
u5gmax-telekom-bandfixer profile          # ISP-Profil wechseln
u5gmax-telekom-bandfixer logs             # Log anzeigen / live verfolgen
u5gmax-telekom-bandfixer reinstall-key    # SSH-Key auf U5G-Max neu installieren
u5gmax-telekom-bandfixer reboot-schedule  # Geplanten Modem-Reboot einrichten
u5gmax-telekom-bandfixer diag             # System-Diagnose (DB, SSH, Rechte)
u5gmax-telekom-bandfixer update           # Skripte aus GitHub aktualisieren (mit Syntaxcheck)
u5gmax-telekom-bandfixer uninstall        # Vollständig deinstallieren
```

## Wichtige Pfade auf dem Cloud Gateway

- Skripte & Konfiguration: `/data/u5gmax-telekom-bandfixer/` (`config` und SSH-Key mit `chmod 600`)
- CLI-Befehl: `/usr/local/sbin/u5gmax-telekom-bandfixer`
- Cronjobs: `/etc/cron.d/u5gmax-telekom-bandfixer` (on-boot + stündlich um `:05`) und ggf. `/etc/cron.d/u5gmax-telekom-bandfixer-reboot`
- Logdatei: `/data/u5gmax-telekom-bandfixer/band-fix.log` (automatische Rotation ab 512 KB)
