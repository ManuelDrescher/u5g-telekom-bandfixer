#!/bin/bash
# on-boot.sh — Boot-time persistence & immediate band enforcement after gateway reboot

set -euo pipefail
exec </dev/null

DATA_DIR="/data/u5gmax-bandfixer"
SCRIPT_DEST="$DATA_DIR/band-fix.sh"
LOG_FILE="$DATA_DIR/band-fix.log"

log() {
    [ -d "$DATA_DIR" ] || mkdir -p "$DATA_DIR" 2>/dev/null || return 0
    printf '[%s] on-boot: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$(printf '%s' "$*" | tr -d '\r\n' | tr -cd '[:print:]')" >> "$LOG_FILE"
}

[ -f "$DATA_DIR/lib.sh" ] || { log "lib.sh not found — skipping"; exit 0; }
[ -f "$SCRIPT_DEST" ]     || { log "band-fix.sh not found — skipping"; exit 0; }

# shellcheck source=lib.sh
source "$DATA_DIR/lib.sh"
ensure_tmp_dir

BOOT_LOCK_ACQUIRED=0
BOOT_LOCK_USE_FLOCK=0
LOCK_BASE="/run"
[ -d "$LOCK_BASE" ] && [ -w "$LOCK_BASE" ] || LOCK_BASE="$TMP_DIR"
BOOT_LOCK_DIR="${LOCK_BASE}/${APP_NAME}-boot.lock"
BOOT_LOCK_FILE="${LOCK_BASE}/${APP_NAME}-boot.flock"

cleanup_boot() {
    lib_cleanup_tmp
    if [ "$BOOT_LOCK_USE_FLOCK" -eq 0 ] && [ "$BOOT_LOCK_ACQUIRED" -eq 1 ] && [ -n "${BOOT_LOCK_DIR:-}" ]; then
        rm -rf -- "${BOOT_LOCK_DIR:?}" 2>/dev/null || true
    fi
}
trap cleanup_boot EXIT INT TERM

if command -v flock >/dev/null 2>&1; then
    BOOT_LOCK_USE_FLOCK=1
    exec 8>"$BOOT_LOCK_FILE"
    if ! flock -n 8; then
        log "Another on-boot instance is already running — exiting"
        exit 0
    fi
    BOOT_LOCK_ACQUIRED=1
else
    if ! mkdir "$BOOT_LOCK_DIR" 2>/dev/null; then
        _bpid=""
        [ -f "$BOOT_LOCK_DIR/pid" ] && _bpid=$(cat "$BOOT_LOCK_DIR/pid" 2>/dev/null || true)
        if [[ "$_bpid" =~ ^[0-9]+$ ]] && [ "$_bpid" -gt 0 ] && kill -0 "$_bpid" 2>/dev/null; then
            log "Another on-boot instance is already running (pid $_bpid) — exiting"
            exit 0
        fi
        rm -rf -- "${BOOT_LOCK_DIR:?}" 2>/dev/null || true
        mkdir "$BOOT_LOCK_DIR" 2>/dev/null || exit 0
    fi
    BOOT_LOCK_ACQUIRED=1
    printf '%s\n' "$$" > "$BOOT_LOCK_DIR/pid"
fi

if [ -f "$CONFIG" ]; then
    # shellcheck source=/dev/null
    source "$CONFIG" 2>/dev/null || true
    refresh_repo_urls
    resolve_band_config 2>/dev/null || true
fi

# Restore main cron job if wiped by a UniFi OS firmware update (or migrate legacy hourly schedule)
if [ ! -f "$CRON_FILE" ]; then
    log "Cron job missing — restoring..."
    write_main_cron
    log "Cron job restored"
elif grep -qE "^5 \* \* \* \* root ${DATA_DIR}/band-fix\.sh" "$CRON_FILE" 2>/dev/null; then
    write_main_cron
    log "Cron job migrated from hourly (:05) to every 5 min (*/5)"
fi

# Maintain optional persistent boot hook if /data/on_boot.d exists
ensure_on_boot_hook

# Restore recurring reboot cron job (daily / weekly) if wiped by a firmware update
if [ ! -f "$REBOOT_CRON_FILE" ] && [ -n "${REBOOT_TIME:-}" ] && [ -n "${REBOOT_SCHEDULE:-}" ]; then
    if validate_reboot_time "$REBOOT_TIME"; then
        _h=$(printf '%s' "$REBOOT_TIME" | cut -d: -f1)
        _m=$(printf '%s' "$REBOOT_TIME" | cut -d: -f2)
        _tz=$(date +%Z | tr -d '[:space:]')
        [ -n "$_tz" ] || _tz=$(date +%z)
        if [ "$REBOOT_SCHEDULE" = "daily" ]; then
            write_cron_atomic "$REBOOT_CRON_FILE" << EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
${_m} ${_h} * * * root ${DATA_DIR}/reboot-modem.sh >> ${LOG_FILE} 2>&1
EOF
            log "Reboot schedule restored: daily $REBOOT_TIME ($_tz)"
        elif [ "$REBOOT_SCHEDULE" = "weekly" ] && validate_reboot_days "${REBOOT_DAYS:-}"; then
            write_cron_atomic "$REBOOT_CRON_FILE" << EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
${_m} ${_h} * * ${REBOOT_DAYS} root ${DATA_DIR}/reboot-modem.sh >> ${LOG_FILE} 2>&1
EOF
            log "Reboot schedule restored: weekly ($REBOOT_DAYS) $REBOOT_TIME ($_tz)"
        fi
    else
        log "WARNING: Invalid REBOOT_TIME in config — skipping reboot cron restore"
    fi
fi

# Restore CLI binary from /data/ (or GitHub fallback with syntax validation)
CLI_SRC="$DATA_DIR/u5gmax-bandfixer.sh"
if [ ! -f "$CLI_DEST" ]; then
    _cli_dir=$(dirname "$CLI_DEST")
    mkdir -p "$_cli_dir"
    if [ -f "$CLI_SRC" ]; then
        _cli_tmp=$(mktemp "${_cli_dir}/.u5gmax-cli-XXXXXX")
        lib_register_tmp "$_cli_tmp"
        cp "$CLI_SRC" "$_cli_tmp"
        chmod 755 "$_cli_tmp"
        mv "$_cli_tmp" "$CLI_DEST"
        chmod 755 "$CLI_DEST"
        lib_unregister_tmp "$_cli_tmp"
        log "CLI command restored from $CLI_SRC"
    elif command -v curl >/dev/null 2>&1; then
        if download_verified_script "${REPO_RAW_BASE}/u5gmax-bandfixer.sh" "$CLI_DEST" 755; then
            log "CLI command restored from GitHub (${REPO_OWNER}/${REPO_NAME})"
        else
            log "CLI restore from GitHub failed"
        fi
    fi
fi

_sshpass_tried=0
_ensure_sshpass_once() {
    [ "$_sshpass_tried" -eq 0 ] || return 0
    command -v sshpass >/dev/null 2>&1 && return 0
    _sshpass_tried=1
    command -v apt-get >/dev/null 2>&1 || return 0
    log "sshpass missing (firmware update?) — attempting reinstall..."
    local _aout _aerr
    _aout=$(mktemp "$TMP_DIR/.apt-out-XXXXXX")
    _aerr=$(mktemp "$TMP_DIR/.apt-err-XXXXXX")
    lib_register_tmp "$_aout" "$_aerr"
    _run_bg_timeout 60 "$_aout" "$_aerr" env DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
    if _run_bg_timeout 90 "$_aout" "$_aerr" env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq sshpass; then
        log "sshpass reinstalled successfully"
    else
        log "WARNING: sshpass reinstall failed — SSH self-heal may require manual 'apt-get install -y sshpass'"
    fi
    rm -f "$_aout" "$_aerr"
    lib_unregister_tmp "$_aout" "$_aerr"
}

# Poll until U5G-Max is reachable and band-fix succeeds (max 10 minutes)
log "Waiting for U5G-Max (UMBBE*) to become reachable..."
SECONDS=0
_max_wait=600
_last_log=-30

while [ "$SECONDS" -lt "$_max_wait" ]; do
    IP=""
    _ip_src=""
    if ensure_db_backend 2>/dev/null; then
        IP=$(db_get_u5g_ip 2>/dev/null) || IP=""
        validate_ip "$IP" && _ip_src="UniFi DB"
    fi
    if ! validate_ip "$IP" && [ -f "$LAST_IP_FILE" ]; then
        IP=$(strip_nonprintable "$(cat "$LAST_IP_FILE" 2>/dev/null || true)")
        validate_ip "$IP" && _ip_src="cached last_ip"
    fi

    if validate_ip "$IP"; then
        _ks=$(mktemp "$TMP_DIR/.boot-ks-XXXXXX")
        lib_register_tmp "$_ks"
        if _keyscan_bg "$IP" "$_ks"; then
            rm -f "$_ks"
            lib_unregister_tmp "$_ks"
            _ensure_sshpass_once
            log "U5G-Max reachable at $IP (source: ${_ip_src:-unknown}) after ${SECONDS}s — running band-fix..."
            _bf_rc=0
            "$SCRIPT_DEST" >> "$LOG_FILE" 2>&1 || _bf_rc=$?
            if [ "$_bf_rc" -eq 0 ]; then
                log "Boot fix applied successfully (total ${SECONDS}s)"
                exit 0
            elif [ "$_bf_rc" -eq 1 ]; then
                log "ERROR: band-fix exited with fatal error (exit 1) — aborting boot poll (check logs)"
                exit 1
            fi
            log "band-fix not ready yet (exit $_bf_rc, ${SECONDS}s elapsed) — retrying in 15s..."
            sleep 15
            continue
        fi
        rm -f "$_ks"
        lib_unregister_tmp "$_ks"
        if [ $((SECONDS - _last_log)) -ge 30 ]; then
            log "U5G-Max ($IP) SSH not reachable yet (${SECONDS}s/${_max_wait}s) — retrying in 10s..."
            _last_log=$SECONDS
        fi
        sleep 10
    else
        if [ $((SECONDS - _last_log)) -ge 30 ]; then
            log "UniFi DB / U5G-Max IP not ready yet (${SECONDS}s/${_max_wait}s) — retrying in 5s..."
            _last_log=$SECONDS
        fi
        sleep 5
    fi
done

log "U5G-Max did not become ready within 10 minutes — band-fix will run via 5-min cron"
