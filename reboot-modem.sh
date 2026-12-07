#!/bin/bash
# reboot-modem.sh — Scheduled one-time, daily, or weekly U5G-Max reboot & band re-enforcement

set -euo pipefail
exec </dev/null

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

BAND_FIX="$DATA_DIR/band-fix.sh"

log() {
    printf '[%s] reboot-modem: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$(strip_nonprintable "$*")" >> "$LOG_FILE"
}

ensure_run_tmp_dir
trap 'lib_cleanup_tmp' EXIT INT TERM

[ -f "$CONFIG" ] || { log "ERROR: config not found at $CONFIG — aborting"; exit 1; }
# shellcheck source=/dev/null
source "$CONFIG"
: "${SSH_USER:?CONFIG missing SSH_USER}"
validate_ssh_user "$SSH_USER" || { log "ERROR: invalid SSH_USER in config — aborting"; exit 1; }
: "${REBOOT_SCHEDULE:?CONFIG missing REBOOT_SCHEDULE}"
ensure_db_backend 2>/dev/null || true

# Resolve current modem IP (DB-first, fallback last_ip.txt)
U5G_IP=$(db_get_u5g_ip 2>/dev/null) || U5G_IP=""
if ! validate_ip "$U5G_IP"; then
    [ -f "$LAST_IP_FILE" ] && U5G_IP=$(strip_nonprintable "$(cat "$LAST_IP_FILE" 2>/dev/null || true)")
fi
validate_ip "$U5G_IP" || { log "ERROR: no valid U5G-Max IP found — aborting"; exit 1; }

SSH_OPTS=(-i "$SSH_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS")

_rout=$(mktemp "$RUN_TMP_DIR/.reboot-out-XXXXXX")
_rerr=$(mktemp "$RUN_TMP_DIR/.reboot-err-XXXXXX")
lib_register_tmp "$_rout" "$_rerr"

# Ensure SSH is working before sending reboot (self-heals wiped keys / IP changes)
if ! _ssh_bg "$_rout" "$_rerr" "${SSH_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "exit 0" < /dev/null; then
    log "SSH pre-check failed at $U5G_IP — running band-fix.sh for SSH self-heal..."
    if [ -f "$BAND_FIX" ]; then
        bash "$BAND_FIX" >> "$LOG_FILE" 2>&1 || true
    fi
    _healed_ip=$(db_get_u5g_ip 2>/dev/null) || _healed_ip=""
    if ! validate_ip "$_healed_ip" && [ -f "$LAST_IP_FILE" ]; then
        _healed_ip=$(strip_nonprintable "$(cat "$LAST_IP_FILE" 2>/dev/null || true)")
    fi
    validate_ip "$_healed_ip" && U5G_IP="$_healed_ip"
    if ! _ssh_bg "$_rout" "$_rerr" "${SSH_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "exit 0" < /dev/null; then
        _pre_err=$(strip_nonprintable "$(tail -n 1 "$_rerr" 2>/dev/null || true)")
        rm -f "$_rout" "$_rerr"
        lib_unregister_tmp "$_rout" "$_rerr"
        log "ERROR: U5G-Max unreachable at $U5G_IP even after self-heal${_pre_err:+ ($_pre_err)} — aborting scheduled reboot"
        exit 1
    fi
fi

# Send reboot command
log "Sending reboot command to U5G-Max at $U5G_IP..."
_ssh_bg "$_rout" "$_rerr" "${SSH_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "uiwwand-ctl" <<< '{"method":"reboot"}' || true
_resp=$(cat "$_rout" 2>/dev/null || true)

if json_result_ok "$_resp"; then
    log "Reboot command accepted via uiwwand-ctl"
else
    log "uiwwand-ctl reboot did not confirm (response: $(strip_nonprintable "${_resp:-empty}")) — trying SSH reboot..."
    if _ssh_bg "$_rout" "$_rerr" "${SSH_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "reboot" < /dev/null; then
        log "SSH reboot command sent"
    else
        _rem_err=$(strip_nonprintable "$(tail -n 1 "$_rerr" 2>/dev/null || true)")
        rm -f "$_rout" "$_rerr"
        lib_unregister_tmp "$_rout" "$_rerr"
        log "ERROR: SSH reboot failed${_rem_err:+ ($_rem_err)} — aborting scheduled reboot"
        exit 1
    fi
fi
rm -f "$_rout" "$_rerr"
lib_unregister_tmp "$_rout" "$_rerr"

# Remove one-time schedule only after reboot command succeeded (keeps config mode 600)
if [ "$REBOOT_SCHEDULE" = "once" ]; then
    rm -f "$REBOOT_CRON_FILE"
    config_del_prefix "REBOOT_"
    log "One-time schedule executed — cron entry and config keys removed"
else
    log "Recurring ($REBOOT_SCHEDULE) schedule — keeping cron entry"
fi

# Wait for modem to drop SSH and begin rebooting (avoid false positive before shutdown)
log "Waiting 60s for modem reboot cycle to start..."
sleep 60

# After a reboot, modem tmpfs wipes host keys and authorized_keys.
# Poll using TCP port 22 readiness (ssh-keyscan) and periodic DB IP refresh.
log "Polling for U5G-Max SSH daemon (max 14 min)..."
SECONDS=0
_max_poll=840
_online=0
_poll_ip="$U5G_IP"
_last_db_check=0
_last_log=-30

while [ "$SECONDS" -lt "$_max_poll" ]; do
    if [ $((SECONDS - _last_db_check)) -ge 30 ]; then
        _db_ip=$(db_get_u5g_ip 2>/dev/null) || _db_ip=""
        if validate_ip "$_db_ip"; then
            _poll_ip="$_db_ip"
        fi
        _last_db_check=$SECONDS
    fi

    _ks=$(mktemp "$RUN_TMP_DIR/.reboot-ks-XXXXXX")
    lib_register_tmp "$_ks"
    if _keyscan_bg "$_poll_ip" "$_ks"; then
        rm -f "$_ks"
        lib_unregister_tmp "$_ks"
        _online=1
        log "U5G-Max SSH daemon reachable at $_poll_ip after $((60 + SECONDS))s"
        break
    fi
    rm -f "$_ks"
    lib_unregister_tmp "$_ks"

    if [ $((SECONDS - _last_log)) -ge 30 ]; then
        log "Modem not reachable yet at $_poll_ip — retrying (${SECONDS}s into poll)..."
        _last_log=$SECONDS
    fi
    sleep 10
done

if [ "$_online" -eq 0 ]; then
    log "WARNING: U5G-Max did not respond within 15 min — 2-min cron will take over"
    exit 0
fi

# Give uiwwand a moment to initialize, then invoke band-fix.sh with retries for transient boot states
log "Waiting 10s for uiwwand initialization, then running band-fix.sh..."
sleep 10
[ -f "$BAND_FIX" ] || { log "ERROR: band-fix.sh not found at $BAND_FIX"; exit 1; }

_attempt=1
_max_attempts=12
while [ "$_attempt" -le "$_max_attempts" ]; do
    _bf_rc=0
    bash "$BAND_FIX" >> "$LOG_FILE" 2>&1 || _bf_rc=$?
    if [ "$_bf_rc" -eq 0 ]; then
        log "Post-reboot band-fix complete (attempt $_attempt/$_max_attempts)"
        exit 0
    elif [ "$_bf_rc" -eq 1 ]; then
        log "ERROR: Post-reboot band-fix exited with fatal error (exit 1) — aborting retries"
        exit 1
    fi
    if [ "$_attempt" -lt "$_max_attempts" ]; then
        log "Post-reboot band-fix not ready (exit $_bf_rc, attempt $_attempt/$_max_attempts) — retrying in 15s..."
        sleep 15
    fi
    _attempt=$((_attempt + 1))
done
log "WARNING: Post-reboot band-fix did not complete after $_max_attempts attempts — 2-min cron will retry"
