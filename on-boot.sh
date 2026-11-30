#!/bin/bash
# on-boot.sh — Boot-time persistence & immediate band enforcement after gateway reboot

set -euo pipefail
exec </dev/null

DATA_DIR="/data/u5gmax-telekom-bandfixer"
SCRIPT_DEST="$DATA_DIR/band-fix.sh"
LOG_FILE="$DATA_DIR/band-fix.log"

log() {
    printf '[%s] on-boot: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$(printf '%s' "$*" | tr -d '\r\n')" >> "$LOG_FILE"
}

[ -f "$DATA_DIR/lib.sh" ] || { log "lib.sh not found — skipping"; exit 0; }
[ -f "$SCRIPT_DEST" ]     || { log "band-fix.sh not found — skipping"; exit 0; }

# shellcheck source=lib.sh
source "$DATA_DIR/lib.sh"
ensure_tmp_dir

if [ -f "$CONFIG" ]; then
    # shellcheck source=/dev/null
    source "$CONFIG" 2>/dev/null || true
    resolve_band_profile 2>/dev/null || true
fi

# Restore main cron job if wiped by a UniFi OS firmware update
if [ ! -f "$CRON_FILE" ]; then
    log "Cron job missing — restoring..."
    cat > "$CRON_FILE" << EOF
# ${APP_NAME}: Telekom DE band enforcement for UniFi U5G-Max (${PROFILE_NAME:-Telekom DE})
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
@reboot root ${DATA_DIR}/on-boot.sh >> ${LOG_FILE} 2>&1
5 * * * * root ${DATA_DIR}/band-fix.sh >> ${LOG_FILE} 2>&1
EOF
    chmod 644 "$CRON_FILE"
    log "Cron job restored"
fi

# Restore recurring reboot cron job (daily / weekly) if wiped by a firmware update
if [ ! -f "$REBOOT_CRON_FILE" ] && [ -n "${REBOOT_TIME:-}" ] && [ -n "${REBOOT_SCHEDULE:-}" ]; then
    _h=$(printf '%s' "$REBOOT_TIME" | cut -d: -f1)
    _m=$(printf '%s' "$REBOOT_TIME" | cut -d: -f2)
    _tz=$(date +%Z)
    if [ "$REBOOT_SCHEDULE" = "daily" ]; then
        printf 'SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n%s %s * * * root %s/reboot-modem.sh >> %s 2>&1\n' \
            "$_m" "$_h" "$DATA_DIR" "$LOG_FILE" > "$REBOOT_CRON_FILE"
        chmod 644 "$REBOOT_CRON_FILE"
        log "Reboot schedule restored: daily $REBOOT_TIME ($_tz)"
    elif [ "$REBOOT_SCHEDULE" = "weekly" ] && [ -n "${REBOOT_DAYS:-}" ]; then
        printf 'SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n%s %s * * %s root %s/reboot-modem.sh >> %s 2>&1\n' \
            "$_m" "$_h" "$REBOOT_DAYS" "$DATA_DIR" "$LOG_FILE" > "$REBOOT_CRON_FILE"
        chmod 644 "$REBOOT_CRON_FILE"
        log "Reboot schedule restored: weekly ($REBOOT_DAYS) $REBOOT_TIME ($_tz)"
    fi
fi

# Restore CLI binary from /data/ (or GitHub fallback with syntax validation)
CLI_SRC="$DATA_DIR/u5gmax-telekom-bandfixer.sh"
if [ ! -f "$CLI_DEST" ]; then
    if [ -f "$CLI_SRC" ]; then
        cp "$CLI_SRC" "$CLI_DEST"
        chmod 755 "$CLI_DEST"
        log "CLI command restored from $CLI_SRC"
    elif command -v curl >/dev/null 2>&1; then
        if download_verified_script "${REPO_RAW_BASE}/u5gmax-telekom-bandfixer.sh" "$CLI_DEST" 755; then
            log "CLI command restored from GitHub (${REPO_OWNER}/${REPO_NAME})"
        else
            log "CLI restore from GitHub failed"
        fi
    fi
fi

# Poll UniFi DB until U5G-Max appears (max 10 minutes)
log "Waiting for U5G-Max (UMBBE*) in UniFi DB..."
i=1
while [ "$i" -le 20 ]; do
    _DETECTED_DB=""
    IP=$(db_get_u5g_ip 2>/dev/null) || IP=""
    if validate_ip "$IP"; then
        log "U5G-Max online at $IP ($(db_backend_label)) — running band-fix..."
        "$SCRIPT_DEST" >> "$LOG_FILE" 2>&1 && \
            log "Boot fix applied successfully" || \
            log "band-fix exited with error (will retry via hourly cron)"
        exit 0
    fi
    log "Not ready yet (attempt $i/20) — waiting 30s..."
    sleep 30
    i=$((i + 1))
done

log "U5G-Max did not appear within 10 minutes — band-fix will run via hourly cron"
