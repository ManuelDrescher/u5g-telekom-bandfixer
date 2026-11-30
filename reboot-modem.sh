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

ensure_tmp_dir

[ -f "$CONFIG" ] || { log "ERROR: config not found at $CONFIG — aborting"; exit 1; }
# shellcheck source=/dev/null
source "$CONFIG"
: "${SSH_USER:?CONFIG missing SSH_USER}"
: "${REBOOT_SCHEDULE:?CONFIG missing REBOOT_SCHEDULE}"

# Remove one-time schedule safely while keeping config mode 600
if [ "$REBOOT_SCHEDULE" = "once" ]; then
    rm -f "$REBOOT_CRON_FILE"
    config_del_prefix "REBOOT_"
    log "One-time schedule executed — cron entry and config keys removed"
else
    log "Recurring ($REBOOT_SCHEDULE) schedule — keeping cron entry"
fi

# Resolve current modem IP (DB-first, fallback last_ip.txt)
U5G_IP=$(db_get_u5g_ip 2>/dev/null) || U5G_IP=""
if ! validate_ip "$U5G_IP"; then
    [ -f "$LAST_IP_FILE" ] && U5G_IP=$(strip_nonprintable "$(cat "$LAST_IP_FILE" 2>/dev/null || true)")
fi
validate_ip "$U5G_IP" || { log "ERROR: no valid U5G-Max IP found — aborting"; exit 1; }

SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS")

# Send reboot command
log "Sending reboot command to U5G-Max at $U5G_IP..."
_rout=$(mktemp "$TMP_DIR/.reboot-out-XXXXXX")
_rerr=$(mktemp "$TMP_DIR/.reboot-err-XXXXXX")

printf '{"method":"reboot"}\n' | _ssh_bg "$_rout" "$_rerr" "${SSH_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "uiwwand-ctl" || true
_resp=$(cat "$_rout" 2>/dev/null || true)

if printf '%s' "$_resp" | grep -q '"result"'; then
    log "Reboot command accepted via uiwwand-ctl"
else
    log "uiwwand-ctl reboot did not confirm (response: $(strip_nonprintable "${_resp:-empty}")) — trying SSH reboot..."
    printf '' | _ssh_bg "$_rout" "$_rerr" "${SSH_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "reboot" || true
    log "SSH reboot command sent"
fi
rm -f "$_rout" "$_rerr"

# Minimum boot duration for U5G-Max (~5 minutes)
log "Waiting 300s for modem reboot cycle..."
sleep 300

# After a reboot, modem tmpfs wipes host keys and authorized_keys.
# Poll using DB IP + ssh-keyscan (TCP port 22 readiness) instead of key auth.
log "Polling for U5G-Max SSH daemon (max 10 min)..."
_elapsed=0
_online=0
_poll_ip="$U5G_IP"

while [ "$_elapsed" -lt 600 ]; do
    _db_ip=$(db_get_u5g_ip 2>/dev/null) || _db_ip=""
    if validate_ip "$_db_ip"; then
        _poll_ip="$_db_ip"
    fi

    _ks=$(mktemp "$TMP_DIR/.reboot-ks-XXXXXX")
    if _keyscan_bg "$_poll_ip" "$_ks"; then
        rm -f "$_ks"
        _online=1
        log "U5G-Max SSH daemon reachable at $_poll_ip after $((300 + _elapsed))s"
        break
    fi
    rm -f "$_ks"

    log "Modem not reachable yet at $_poll_ip — retrying in 20s (${_elapsed}s into poll)..."
    sleep 20
    _elapsed=$((_elapsed + 20))
done

if [ "$_online" -eq 0 ]; then
    log "WARNING: U5G-Max did not respond within 15 min — hourly cron will take over"
    exit 0
fi

# Give uiwwand a moment to finish initializing, then invoke band-fix.sh (handles key reinstall + band fix)
log "Waiting 15s for uiwwand initialization, then running band-fix.sh..."
sleep 15
[ -f "$BAND_FIX" ] || { log "ERROR: band-fix.sh not found at $BAND_FIX"; exit 1; }

if bash "$BAND_FIX" >> "$LOG_FILE" 2>&1; then
    log "Post-reboot band-fix complete"
else
    log "First post-reboot band-fix attempt returned error — retrying in 45s..."
    sleep 45
    bash "$BAND_FIX" >> "$LOG_FILE" 2>&1 || log "WARNING: Second post-reboot band-fix attempt failed — hourly cron will retry"
fi
