#!/bin/bash
# u5gmax-telekom-bandfixer installer
# Run directly from your UniFi Cloud Gateway shell:
#   curl -fsSL https://raw.githubusercontent.com/ManuelDrescher/u5g-telekom-bandfixer/main/install.sh | bash
# Or locally from a cloned repository:
#   bash install.sh

set -euo pipefail

_KH_TMP=""
_STAGE_DIR=""
cleanup_installer() {
    [ -n "${_KH_TMP:-}" ] && rm -f -- "$_KH_TMP" 2>/dev/null || true
    [ -n "${_STAGE_DIR:-}" ] && rm -rf -- "${_STAGE_DIR:?}" 2>/dev/null || true
    if [ "$(type -t lib_cleanup_tmp)" = "function" ]; then
        lib_cleanup_tmp
    fi
}
trap cleanup_installer EXIT INT TERM

# Wrap the entire script in main() so bash reads the full stream before executing
# when invoked via `curl ... | bash`.
main() {
    local REPO_OWNER="ManuelDrescher"
    local REPO_NAME="u5g-telekom-bandfixer"
    local REPO_BRANCH="${REPO_BRANCH:-main}"
    local REPO_RAW_BASE="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}"
    local DATA_DIR="/data/u5gmax-telekom-bandfixer"
    local RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m' BOLD='\033[1m' NC='\033[0m'

    msg()  { printf '%b%s%b\n' "$BOLD" "$*" "$NC"; }
    ok()   { printf '%b✓ %s%b\n' "$GREEN" "$*" "$NC"; }
    warn() { printf '%b⚠ %s%b\n' "$YELLOW" "$*" "$NC"; }
    die()  { printf '%b✗ ERROR: %s%b\n' "$RED" "$*" "$NC" >&2; exit 1; }

    msg ""
    msg "=== u5gmax-telekom-bandfixer installer ==="
    msg ""

    # --- Prerequisite checks ---
    [ "$(id -u)" -eq 0 ] || die "Must be run as root."
    command -v ssh         >/dev/null 2>&1 || die "ssh not found."
    command -v ssh-keygen  >/dev/null 2>&1 || die "ssh-keygen not found."
    command -v ssh-keyscan >/dev/null 2>&1 || die "ssh-keyscan not found."
    command -v python3     >/dev/null 2>&1 || die "python3 not found."

    mkdir -p "$DATA_DIR"
    touch "$DATA_DIR/.write_test" 2>/dev/null || die "Cannot write to $DATA_DIR (check /data mount)."
    rm -f "$DATA_DIR/.write_test"

    # --- Locate source: local checkout or remote GitHub download (curl | bash) ---
    local INSTALLER_DIR="" USE_LOCAL=0
    if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
        INSTALLER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
        if [ -n "$INSTALLER_DIR" ] && [ -f "$INSTALLER_DIR/lib.sh" ]; then
            USE_LOCAL=1
        fi
    fi

    if [ "$USE_LOCAL" -eq 1 ]; then
        ok "Install source: local ($INSTALLER_DIR)"
        # shellcheck source=lib.sh
        source "$INSTALLER_DIR/lib.sh"
    else
        command -v curl >/dev/null 2>&1 || die "curl not found (required for remote installation)."
        msg "Downloading lib.sh from GitHub (${REPO_OWNER}/${REPO_NAME}@${REPO_BRANCH})..."
        _STAGE_DIR=$(mktemp -d /tmp/.u5gmax-stage-XXXXXX)
        chmod 700 "$_STAGE_DIR"
        if ! curl -fsSL --connect-timeout 15 --max-time 60 "${REPO_RAW_BASE}/lib.sh" -o "${_STAGE_DIR}/lib.sh"; then
            die "Failed to download lib.sh (${REPO_RAW_BASE}/lib.sh). Ensure the repository is public and pushed to branch '${REPO_BRANCH}'."
        fi
        if [ ! -s "${_STAGE_DIR}/lib.sh" ] || ! bash -n "${_STAGE_DIR}/lib.sh" 2>/dev/null; then
            die "Downloaded lib.sh is empty or failed syntax validation."
        fi
        # shellcheck source=lib.sh
        source "${_STAGE_DIR}/lib.sh"
        ok "Install source: GitHub (${REPO_OWNER}/${REPO_NAME}@${REPO_BRANCH}, v${VERSION})"
    fi

    ensure_tmp_dir

    # --- Detect UniFi database backend (PostgreSQL or MongoDB) ---
    msg "Checking UniFi database..."
    local ACTIVE_DB="none"
    if ensure_db_backend 2>/dev/null; then
        ACTIVE_DB="$_DETECTED_DB"
    fi
    if [ "$ACTIVE_DB" = "none" ]; then
        die "Neither PostgreSQL ($PG_HOST:$PG_PORT/$PG_DB) nor MongoDB ($MONGO_URI) is reachable."
    fi
    # Persist explicit 'postgres' mode to skip boot-time probing; keep 'auto' for MongoDB to allow seamless future PG upgrades
    if [ "$ACTIVE_DB" = "postgres" ] && [ "$DB_MODE" = "auto" ]; then
        DB_MODE="postgres"
    fi
    ok "Database detected: $(db_backend_label)"
    msg ""

    # --- Select Telekom DE profile or Custom Interactive Builder (reads safely from /dev/tty) ---
    msg "Select your Telekom DE band profile:"
    printf '  %b1)%b Telekom DE (Recommended — Block n28)     — LTE B1/3/7/8/20/32, 5G n1/78\n' "$BOLD" "$NC"
    printf '  %b2)%b Telekom DE (Mid/High-Only)               — LTE B1/3/7/32,      5G n1/78\n' "$BOLD" "$NC"
    printf '  %b3)%b Telekom DE (4CA LTE-Only)                — LTE B1/3/7/8/20/32, 5G off (mode=lte)\n' "$BOLD" "$NC"
    printf '  %b4)%b Telekom DE (All Bands + 3G Lock)         — LTE B1/3/7/8/20/32, 5G n1/28/78\n' "$BOLD" "$NC"
    printf '  %b5)%b Custom (Interactive Band Builder)        — Pick your own LTE & 5G bands\n' "$BOLD" "$NC"
    printf '\n'
    local _PROFILE_CHOICE=""
    read_tty _PROFILE_CHOICE "  Choose [1]: " || true

    case "${_PROFILE_CHOICE:-1}" in
        1|"") PROFILE="telekom";         resolve_band_profile ;;
        2)    PROFILE="telekom_high";    resolve_band_profile ;;
        3)    PROFILE="telekom_lte_4ca"; resolve_band_profile ;;
        4)    PROFILE="telekom_all";     resolve_band_profile ;;
        5)    prompt_custom_bands || die "Custom band selection cancelled." ;;
        *)    die "Invalid choice — run install.sh again." ;;
    esac

    ok "Profile: $PROFILE_NAME (Mode: $REQUIRED_MODE | LTE: $LTE_REQUIRED | 5G SA: ${NR5G_SA_REQUIRED:-none} | 5G NSA: ${NR5G_NSA_REQUIRED:-none})"
    msg ""

    # --- Ensure sshpass is available ---
    if ! command -v sshpass >/dev/null 2>&1; then
        warn "sshpass not found — attempting install via apt-get..."
        apt-get update -qq < /dev/null 2>/dev/null || true
        apt-get install -y -qq sshpass < /dev/null 2>/dev/null || \
            die "Failed to install sshpass. Run manually: apt-get update && apt-get install -y sshpass"
    fi
    ok "sshpass available"

    # --- Read device SSH credentials from UniFi DB ---
    msg "Reading device SSH credentials from UniFi (${ACTIVE_DB})..."
    local SSH_ENABLED SSH_USER SSH_PASS
    SSH_ENABLED=$(db_get_ssh_enabled 2>/dev/null) || SSH_ENABLED=""
    if [ "$SSH_ENABLED" = "false" ]; then
        warn "x_ssh_enabled is 'false' in UniFi — enable Device SSH under Settings -> Updates -> Application \"Network\" -> Device Updates -> Device SSH Authentication if login fails."
    fi

    SSH_USER=$(db_get_ssh_user 2>/dev/null) || SSH_USER=""
    SSH_PASS=$(db_get_ssh_pass 2>/dev/null) || SSH_PASS=""

    [ -n "$SSH_USER" ] || die "Could not read SSH username from UniFi DB. Is Device SSH enabled?"
    [ -n "$SSH_PASS" ] || die "Could not read SSH password from UniFi DB."
    validate_ssh_user "$SSH_USER" || die "Invalid SSH username from DB: '$(strip_nonprintable "$SSH_USER")'"
    ok "SSH user: $SSH_USER"

    # --- Detect U5G-Max ---
    msg "Querying UniFi DB for U5G-Max..."
    local U5G_IP MODEM_MODEL
    U5G_IP=$(db_get_u5g_ip 2>/dev/null) || U5G_IP=""
    MODEM_MODEL=$(db_get_u5g_model 2>/dev/null) || MODEM_MODEL="UMBBE*"
    [ -n "$U5G_IP" ] || die "No adopted U5G-Max (UMBBE*) found in UniFi DB."
    validate_ip "$U5G_IP" || die "Invalid IP address from DB: '$(strip_nonprintable "$U5G_IP")'"
    ok "U5G-Max found: ${MODEM_MODEL:-UMBBE*} @ $U5G_IP"

    # --- Generate / verify SSH key pair ---
    msg "Checking SSH key..."
    if [ -f "$SSH_KEY" ]; then
        warn "SSH key already exists at $SSH_KEY — keeping existing key"
        if [ ! -f "${SSH_KEY}.pub" ]; then
            ssh-keygen -y -f "$SSH_KEY" > "${SSH_KEY}.pub"
            ok "Regenerated missing public key: ${SSH_KEY}.pub"
        fi
    else
        ssh-keygen -t ed25519 -f "$SSH_KEY" -N "" -q -C "${APP_NAME}@$(hostname)" < /dev/null
        ok "SSH key generated: $SSH_KEY"
    fi
    chmod 600 "$SSH_KEY"
    chmod 644 "${SSH_KEY}.pub"

    # --- Scan modem host key atomically ---
    msg "Scanning U5G-Max SSH host key ($U5G_IP)..."
    _KH_TMP=$(mktemp "$TMP_DIR/.kh-XXXXXX")
    if ! _keyscan_bg "$U5G_IP" "$_KH_TMP"; then
        die "Host key scan failed for $U5G_IP — is the modem reachable via SSH?"
    fi
    chmod 600 "$_KH_TMP"
    mv "$_KH_TMP" "$KNOWN_HOSTS"
    _KH_TMP=""
    chmod 600 "$KNOWN_HOSTS"
    ok "Host key stored: $KNOWN_HOSTS"

    local -a SSH_STRICT_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS")

    # --- Install public key on U5G-Max (Dropbear /etc/dropbear/authorized_keys + ~/.ssh/authorized_keys) ---
    msg "Installing SSH public key on U5G-Max (${SSH_USER}@${U5G_IP})..."
    if ssh "${SSH_STRICT_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "exit 0" < /dev/null 2>/dev/null; then
        warn "SSH key already installed on U5G-Max — skipping"
    else
        local _pk_err=""
        if ! modem_install_pubkey "$SSH_USER" "$U5G_IP" "$SSH_PASS" _pk_err; then
            die "Failed to install SSH public key on U5G-Max${_pk_err:+ ($_pk_err)} — check Device SSH credentials and connectivity to $U5G_IP."
        fi

        ssh "${SSH_STRICT_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "exit 0" < /dev/null || \
            die "Key-based SSH login failed after installing public key."
        ok "SSH key installed successfully"
    fi

    # --- Read SIM ICCID ---
    msg "Reading SIM ICCID from U5G-Max..."
    local ICCID
    ICCID=$(printf '{"method":"get-sim-state"}\n' \
        | ssh "${SSH_STRICT_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "uiwwand-ctl" 2>/dev/null \
        | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['result']['iccid'])" 2>/dev/null) || ICCID=""
    ICCID=$(strip_nonprintable "$ICCID")

    [ -n "$ICCID" ] || die "Could not read ICCID — is the SIM initialized? Retry in 2 minutes."
    validate_iccid "$ICCID" || die "Unexpected ICCID format: '$ICCID'"
    ok "ICCID: $ICCID"

    # --- Preserve existing reboot schedule on re-install ---
    local _prev_rtime="" _prev_rsched="" _prev_rdays=""
    if [ -f "$CONFIG" ]; then
        _prev_rtime=$(
            # shellcheck source=/dev/null
            source "$CONFIG" 2>/dev/null || true
            printf '%s' "${REBOOT_TIME:-}"
        )
        _prev_rsched=$(
            # shellcheck source=/dev/null
            source "$CONFIG" 2>/dev/null || true
            printf '%s' "${REBOOT_SCHEDULE:-}"
        )
        _prev_rdays=$(
            # shellcheck source=/dev/null
            source "$CONFIG" 2>/dev/null || true
            printf '%s' "${REBOOT_DAYS:-}"
        )
    fi

    # --- Write config atomically (single-quoted, chmod 600) ---
    msg "Writing configuration..."
    {
        printf '# %s config — generated by install.sh (%s)\n' "$APP_NAME" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
        printf 'REPO_BRANCH=%s\n' "$(shell_quote "$REPO_BRANCH")"
        printf 'DB_MODE=%s\n' "$(shell_quote "$DB_MODE")"
        printf 'PG_HOST=%s\n' "$(shell_quote "$PG_HOST")"
        printf 'PG_PORT=%s\n' "$(shell_quote "$PG_PORT")"
        printf 'PG_DB=%s\n' "$(shell_quote "$PG_DB")"
        printf 'MONGO_URI=%s\n' "$(shell_quote "$MONGO_URI")"
        printf 'SSH_USER=%s\n' "$(shell_quote "$SSH_USER")"
        printf 'SSH_PASS=%s\n' "$(shell_quote "$SSH_PASS")"
        printf 'MODEM_MODEL=%s\n' "$(shell_quote "${MODEM_MODEL:-UMBBE*}")"
        printf 'PROFILE=%s\n' "$(shell_quote "$PROFILE")"
        if [ "$PROFILE" = "custom" ]; then
            printf 'CUSTOM_LTE=%s\n' "$(shell_quote "$CUSTOM_LTE")"
            printf 'CUSTOM_NR5G_SA=%s\n' "$(shell_quote "$CUSTOM_NR5G_SA")"
            printf 'CUSTOM_NR5G_NSA=%s\n' "$(shell_quote "$CUSTOM_NR5G_NSA")"
        fi
        if [ -n "$_prev_rtime" ] && [ -n "$_prev_rsched" ] && validate_reboot_time "$_prev_rtime"; then
            printf 'REBOOT_TIME=%s\n' "$(shell_quote "$_prev_rtime")"
            printf 'REBOOT_SCHEDULE=%s\n' "$(shell_quote "$_prev_rsched")"
            if [ "$_prev_rsched" = "weekly" ] && validate_reboot_days "$_prev_rdays"; then
                printf 'REBOOT_DAYS=%s\n' "$(shell_quote "$_prev_rdays")"
            fi
        fi
    } | config_write_atomic "$CONFIG"

    printf '%s\n' "$ICCID" | config_write_atomic "$ICCID_CACHE_FILE"
    printf '%s\n' "$U5G_IP" | config_write_atomic "$LAST_IP_FILE"
    ok "Config written (mode 600): $CONFIG"

    # --- Install scripts to /data/ and CLI to /usr/local/sbin/ ---
    msg "Installing scripts..."
    local _f _cp_tmp
    for _f in lib.sh band-fix.sh on-boot.sh reboot-modem.sh uninstall.sh u5gmax-telekom-bandfixer.sh; do
        if [ "$USE_LOCAL" -eq 1 ]; then
            [ -f "$INSTALLER_DIR/$_f" ] || die "Missing local source file: $INSTALLER_DIR/$_f"
            bash -n "$INSTALLER_DIR/$_f" 2>/dev/null || die "Syntax error in $INSTALLER_DIR/$_f"
            if [ ! "$INSTALLER_DIR/$_f" -ef "$DATA_DIR/$_f" ]; then
                _cp_tmp=$(mktemp "$TMP_DIR/.inst-XXXXXX")
                lib_register_tmp "$_cp_tmp"
                cp "$INSTALLER_DIR/$_f" "$_cp_tmp"
                chmod 755 "$_cp_tmp"
                mv "$_cp_tmp" "$DATA_DIR/$_f"
                lib_unregister_tmp "$_cp_tmp"
            fi
            chmod 755 "$DATA_DIR/$_f"
        else
            if [ "$_f" = "lib.sh" ] && [ -f "${_STAGE_DIR}/lib.sh" ]; then
                _cp_tmp=$(mktemp "$TMP_DIR/.inst-XXXXXX")
                lib_register_tmp "$_cp_tmp"
                cp "${_STAGE_DIR}/lib.sh" "$_cp_tmp"
                chmod 755 "$_cp_tmp"
                mv "$_cp_tmp" "$DATA_DIR/lib.sh"
                chmod 755 "$DATA_DIR/lib.sh"
                lib_unregister_tmp "$_cp_tmp"
            else
                download_verified_script "${REPO_RAW_BASE}/${_f}" "$DATA_DIR/$_f" 755 || \
                    die "Download or syntax verification failed: ${REPO_RAW_BASE}/${_f}"
            fi
        fi
    done

    mkdir -p "$(dirname "$CLI_DEST")"
    _cp_tmp=$(mktemp "$TMP_DIR/.cli-XXXXXX")
    lib_register_tmp "$_cp_tmp"
    cp "$DATA_DIR/u5gmax-telekom-bandfixer.sh" "$_cp_tmp"
    chmod 755 "$_cp_tmp"
    mv "$_cp_tmp" "$CLI_DEST"
    chmod 755 "$CLI_DEST"
    lib_unregister_tmp "$_cp_tmp"
    ok "Scripts installed to $DATA_DIR and $CLI_DEST"

    # --- Install cron job ---
    msg "Installing cron job..."
    write_main_cron
    ok "Cron job installed: $CRON_FILE (on-boot + every 5 min)"

    # --- Apply initial band fix ---
    msg ""
    msg "Running initial band fix..."
    local _bf_rc=0
    "$DATA_DIR/band-fix.sh" || _bf_rc=$?
    if [ "$_bf_rc" -eq 2 ]; then
        warn "Initial band fix deferred (modem offline or initializing — cron will retry automatically every 5 min)."
    elif [ "$_bf_rc" -ne 0 ]; then
        die "Initial band fix failed (exit $_bf_rc) — check $LOG_FILE."
    fi

    printf '\n'
    ok "${APP_NAME} installed successfully!"
    printf '\n'
    printf '  Database:    %s\n' "$(db_backend_label)"
    printf '  Profile:     %s\n' "$PROFILE_NAME"
    printf '  U5G-Max:     %s (%s)\n' "$U5G_IP" "${MODEM_MODEL:-UMBBE*}"
    printf '  ICCID:       %s\n' "$ICCID"
    printf '  Config:      %s (chmod 600)\n' "$CONFIG"
    printf '  Log file:    %s\n' "$LOG_FILE"
    printf '\n'
    printf '  Open menu:   %s\n' "$APP_NAME"
    printf '  Watch logs:  tail -f %s\n' "$LOG_FILE"
    printf '  Uninstall:   bash %s/uninstall.sh\n\n' "$DATA_DIR"
}

main "$@"
