#!/bin/bash
# uninstall.sh — Completely remove u5gmax-telekom-bandfixer from the Cloud Gateway

set -euo pipefail

APP_NAME="u5gmax-telekom-bandfixer"
DATA_DIR="/data/u5gmax-telekom-bandfixer"
CRON_FILE="/etc/cron.d/u5gmax-telekom-bandfixer"
REBOOT_CRON_FILE="/etc/cron.d/u5gmax-telekom-bandfixer-reboot"
CLI_DEST="/usr/local/sbin/u5gmax-telekom-bandfixer"
SSH_KEY="$DATA_DIR/id_ed25519"
KNOWN_HOSTS="$DATA_DIR/known_hosts"
CONFIG="$DATA_DIR/config"

[ "$(id -u)" -eq 0 ] || { echo "Must be run as root." >&2; exit 1; }

echo "=== ${APP_NAME} uninstaller ==="
echo ""

# Best-effort: remove SSH public key from U5G-Max before deleting local key
if [ -f "$DATA_DIR/lib.sh" ] && [ -f "$CONFIG" ] && [ -f "$SSH_KEY" ] && [ -f "$KNOWN_HOSTS" ]; then
    # shellcheck source=lib.sh
    source "$DATA_DIR/lib.sh"
    # shellcheck source=/dev/null
    source "$CONFIG" 2>/dev/null || true

    U5G_IP=$(db_get_u5g_ip 2>/dev/null) || U5G_IP=""
    if ! validate_ip "$U5G_IP" && [ -f "$LAST_IP_FILE" ]; then
        U5G_IP=$(strip_nonprintable "$(cat "$LAST_IP_FILE" 2>/dev/null || true)")
    fi

    if validate_ip "$U5G_IP" && validate_ssh_user "${SSH_USER:-}"; then
        echo "Removing SSH key from U5G-Max ($U5G_IP)..."
        PUB_KEY=$(awk '{print $1, $2}' "${SSH_KEY}.pub" 2>/dev/null) || PUB_KEY=""
        if [ -n "$PUB_KEY" ]; then
            _TMP=$(mktemp /tmp/.u5g-uninstall-XXXXXX)
            chmod 600 "$_TMP"
            printf '%s\n' "$PUB_KEY" > "$_TMP"
            _rm_cmd='
                KEY=$(cat)
                for f in "$HOME/.ssh/authorized_keys" /etc/dropbear/authorized_keys; do
                    if [ -f "$f" ]; then
                        grep -vxF "$KEY" "$f" > "${f}.tmp" || true
                        chmod 600 "${f}.tmp"
                        mv "${f}.tmp" "$f"
                    fi
                done
            '
            ssh -i "$SSH_KEY" \
                -o BatchMode=yes \
                -o ConnectTimeout=10 \
                -o StrictHostKeyChecking=yes \
                -o "UserKnownHostsFile=$KNOWN_HOSTS" \
                "${SSH_USER}@${U5G_IP}" "$_rm_cmd" \
                < "$_TMP" 2>/dev/null && echo "SSH key removed from U5G-Max" || \
                echo "Warning: could not remove key from U5G-Max (modem offline?)"
            rm -f "$_TMP"
        fi
    fi
fi

[ -f "$CRON_FILE" ]        && rm -f "$CRON_FILE"        && echo "Removed cron job: $CRON_FILE"
[ -f "$REBOOT_CRON_FILE" ] && rm -f "$REBOOT_CRON_FILE" && echo "Removed reboot cron job: $REBOOT_CRON_FILE"
[ -f "$CLI_DEST" ]         && rm -f "$CLI_DEST"         && echo "Removed CLI binary: $CLI_DEST"
[ -d "$DATA_DIR" ]         && rm -rf "$DATA_DIR"        && echo "Removed data directory: $DATA_DIR"

echo ""
echo "Done. ${APP_NAME} has been completely removed."
echo "Note: Current modem band settings are not reverted — they will reset to defaults on the next modem reboot."
