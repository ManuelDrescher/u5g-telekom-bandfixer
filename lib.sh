#!/bin/bash
# lib.sh — Shared helpers for u5gmax-telekom-bandfixer (PostgreSQL & MongoDB)

VERSION="2.3.0"
APP_NAME="u5gmax-telekom-bandfixer"
REPO_OWNER="ManuelDrescher"
REPO_NAME="u5g-telekom-bandfixer"
: "${REPO_BRANCH:=main}"
REPO_RAW_BASE="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}"

DATA_DIR="/data/u5gmax-telekom-bandfixer"
TMP_DIR="$DATA_DIR/tmp"
CONFIG="$DATA_DIR/config"
SSH_KEY="$DATA_DIR/id_ed25519"
KNOWN_HOSTS="$DATA_DIR/known_hosts"
LOG_FILE="$DATA_DIR/band-fix.log"
LAST_IP_FILE="$DATA_DIR/last_ip.txt"
ICCID_CACHE_FILE="$DATA_DIR/iccid_cache.txt"
CRON_FILE="/etc/cron.d/u5gmax-telekom-bandfixer"
REBOOT_CRON_FILE="/etc/cron.d/u5gmax-telekom-bandfixer-reboot"
CLI_DEST="/usr/local/sbin/u5gmax-telekom-bandfixer"

# Default DB settings (can be overridden in config)
: "${DB_MODE:=auto}"
: "${PG_HOST:=/run/postgresql}"
: "${PG_PORT:=5434}"
: "${PG_DB:=unifi-network}"
: "${MONGO_URI:=localhost:27117/ace}"

# --- Sanitization & quoting ---
strip_nonprintable() {
    printf '%s' "${1:-}" | tr -d '\r\n' | tr -cd '[:print:]'
}

shell_quote() {
    local val="${1:-}"
    printf "'%s'" "$(printf '%s' "$val" | sed "s/'/'\\\\''/g")"
}

# --- Validators (return 0 = valid, 1 = invalid) ---
validate_ip() {
    local ip
    ip=$(strip_nonprintable "${1:-}")
    printf '%s' "$ip" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$' || return 1
    local IFS='.' o1 o2 o3 o4
    read -r o1 o2 o3 o4 <<< "$ip"
    [ "$o1" -le 255 ] && [ "$o2" -le 255 ] && [ "$o3" -le 255 ] && [ "$o4" -le 255 ] 2>/dev/null
}

validate_ssh_user() {
    printf '%s' "${1:-}" | grep -qE '^[a-zA-Z0-9_-]{1,32}$'
}

validate_iccid() {
    printf '%s' "${1:-}" | grep -qE '^[0-9]{18,20}$'
}

ensure_tmp_dir() {
    mkdir -p "$TMP_DIR"
    chmod 700 "$TMP_DIR"
}

# --- Verified script download (HTTP fail check + bash syntax check + atomic replace) ---
download_verified_script() {
    local _url="$1" _dest="$2" _mode="${3:-755}" _tmp
    ensure_tmp_dir
    _tmp=$(mktemp "$TMP_DIR/.dl-XXXXXX")
    if ! curl -fsSL --connect-timeout 15 --max-time 60 "$_url" -o "$_tmp"; then
        rm -f "$_tmp"
        return 1
    fi
    if [ ! -s "$_tmp" ] || ! bash -n "$_tmp" 2>/dev/null; then
        rm -f "$_tmp"
        return 1
    fi
    chmod "$_mode" "$_tmp"
    mv "$_tmp" "$_dest"
    chmod "$_mode" "$_dest"
    return 0
}

# --- Atomic, permission-preserving config writers (always chmod 600) ---
config_write_atomic() {
    local target="$1"
    ensure_tmp_dir
    local tmpf
    tmpf=$(mktemp "$TMP_DIR/.cfg-XXXXXX")
    chmod 600 "$tmpf"
    cat > "$tmpf"
    chmod 600 "$tmpf"
    mv "$tmpf" "$target"
    chmod 600 "$target"
}

config_set_kv() {
    local key="$1" val="$2"
    ensure_tmp_dir
    local tmpf
    tmpf=$(mktemp "$TMP_DIR/.cfg-XXXXXX")
    chmod 600 "$tmpf"
    if [ -f "$CONFIG" ]; then
        grep -v "^${key}=" "$CONFIG" > "$tmpf" || true
    fi
    printf '%s=%s\n' "$key" "$(shell_quote "$val")" >> "$tmpf"
    chmod 600 "$tmpf"
    mv "$tmpf" "$CONFIG"
    chmod 600 "$CONFIG"
}

config_del_prefix() {
    local prefix="$1"
    [ -f "$CONFIG" ] || return 0
    ensure_tmp_dir
    local tmpf
    tmpf=$(mktemp "$TMP_DIR/.cfg-XXXXXX")
    chmod 600 "$tmpf"
    grep -v "^${prefix}" "$CONFIG" > "$tmpf" || true
    chmod 600 "$tmpf"
    mv "$tmpf" "$CONFIG"
    chmod 600 "$CONFIG"
}

# --- Cron-safe timeout wrapper (background process + explicit SIGKILL) ---
# Standard `timeout` and signal propagation are unreliable inside UCG Fiber cron.
_run_bg_timeout() {
    local _secs="$1" _out="$2" _err="$3"; shift 3
    local _rc=0
    : > "$_out"
    : > "$_err"
    "$@" < /dev/null > "$_out" 2> "$_err" &
    local _pid=$!
    ( sleep "$_secs" && kill -9 "$_pid" 2>/dev/null ) &
    local _kpid=$!
    { wait "$_pid" 2>/dev/null; } || _rc=$?
    kill "$_kpid" 2>/dev/null || true
    wait "$_kpid" 2>/dev/null || true
    return "$_rc"
}

# Run SSH with guaranteed 20s timeout; drains caller stdin before backgrounding.
_ssh_bg() {
    local _out="$1" _err="$2"; shift 2
    ensure_tmp_dir
    local _rc=0 _in
    _in=$(mktemp "$TMP_DIR/.ssh-in-XXXXXX")
    chmod 600 "$_in"
    cat > "$_in"
    : > "$_out"
    : > "$_err"
    ssh "$@" < "$_in" > "$_out" 2> "$_err" &
    local _pid=$!
    ( sleep 20 && kill -9 "$_pid" 2>/dev/null ) &
    local _kpid=$!
    { wait "$_pid" 2>/dev/null; } || _rc=$?
    kill "$_kpid" 2>/dev/null || true
    wait "$_kpid" 2>/dev/null || true
    rm -f "$_in"
    return "$_rc"
}

# Run ssh-keyscan with guaranteed 15s timeout.
_keyscan_bg() {
    local _ip="$1" _out="$2"
    ensure_tmp_dir
    local _err _rc=0
    _err=$(mktemp "$TMP_DIR/.ks-err-XXXXXX")
    _run_bg_timeout 15 "$_out" "$_err" ssh-keyscan -T 10 "$_ip" || _rc=$?
    rm -f "$_err"
    [ "$_rc" -eq 0 ] && [ -s "$_out" ]
}

# --- Install SSH public key on U5G-Max (supports both Dropbear uid=0 & OpenSSH) ---
# Dropbear on U5G-Max runs the UniFi SSH admin as uid=0 and reads
# /etc/dropbear/authorized_keys rather than ~/.ssh/authorized_keys.
# Writing idempotently to both locations handles Dropbear and OpenSSH alike.
modem_install_pubkey() {
    local _user="$1" _ip="$2" _pass="$3"
    local _err_var="${4:-}"
    [ -f "${SSH_KEY}.pub" ] || return 1
    ensure_tmp_dir

    local _pf _out _err _rc=0
    _pf=$(mktemp "$TMP_DIR/.sshpass-XXXXXX")
    _out=$(mktemp "$TMP_DIR/.pk-out-XXXXXX")
    _err=$(mktemp "$TMP_DIR/.pk-err-XXXXXX")
    chmod 600 "$_pf"
    printf '%s' "$_pass" > "$_pf"

    local _remote_cmd='
        PUBKEY=$(cat)
        [ -n "$PUBKEY" ] || exit 1
        mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
        touch "$HOME/.ssh/authorized_keys" && chmod 600 "$HOME/.ssh/authorized_keys"
        grep -qxF "$PUBKEY" "$HOME/.ssh/authorized_keys" || printf "%s\n" "$PUBKEY" >> "$HOME/.ssh/authorized_keys"
        if [ -d /etc/dropbear ]; then
            touch /etc/dropbear/authorized_keys && chmod 600 /etc/dropbear/authorized_keys
            grep -qxF "$PUBKEY" /etc/dropbear/authorized_keys || printf "%s\n" "$PUBKEY" >> /etc/dropbear/authorized_keys
        fi
    '

    sshpass -f "$_pf" ssh \
        -o StrictHostKeyChecking=yes \
        -o "UserKnownHostsFile=$KNOWN_HOSTS" \
        -o ConnectTimeout=10 \
        "${_user}@${_ip}" "$_remote_cmd" < "${SSH_KEY}.pub" > "$_out" 2> "$_err" &
    local _pid=$!
    ( sleep 25 && kill -9 "$_pid" 2>/dev/null ) &
    local _kpid=$!
    { wait "$_pid" 2>/dev/null; } || _rc=$?
    kill "$_kpid" 2>/dev/null || true
    wait "$_kpid" 2>/dev/null || true

    if [ -n "$_err_var" ]; then
        local _emsg=""
        [ -s "$_err" ] && _emsg=$(strip_nonprintable "$(tail -n 1 "$_err")")
        printf -v "$_err_var" '%s' "$_emsg"
    fi

    rm -f "$_pf" "$_out" "$_err"
    return "$_rc"
}

# --- Database abstraction layer (PostgreSQL 14/apps + MongoDB fallback) ---
_psql_exec() {
    local _sql="$1"
    ensure_tmp_dir
    local _out _err _rc=0
    _out=$(mktemp "$TMP_DIR/.pg-out-XXXXXX")
    _err=$(mktemp "$TMP_DIR/.pg-err-XXXXXX")
    if command -v runuser >/dev/null 2>&1; then
        _run_bg_timeout 25 "$_out" "$_err" \
            runuser -u postgres -- env PGCONNECT_TIMEOUT=10 PGOPTIONS='-c statement_timeout=15000' \
            psql -X -q -t -A -h "$PG_HOST" -p "$PG_PORT" -d "$PG_DB" -c "$_sql" || _rc=$?
    else
        _run_bg_timeout 25 "$_out" "$_err" \
            su -s /bin/sh postgres -c \
            "PGCONNECT_TIMEOUT=10 PGOPTIONS='-c statement_timeout=15000' psql -X -q -t -A -h $(shell_quote "$PG_HOST") -p $(shell_quote "$PG_PORT") -d $(shell_quote "$PG_DB") -c $(shell_quote "$_sql")" || _rc=$?
    fi
    if [ "$_rc" -eq 0 ]; then
        tr -d '\r\n' < "$_out"
    fi
    rm -f "$_out" "$_err"
    return "$_rc"
}

_mongo_exec() {
    local _js="$1"
    ensure_tmp_dir
    local _out _err _rc=0
    _out=$(mktemp "$TMP_DIR/.mg-out-XXXXXX")
    _err=$(mktemp "$TMP_DIR/.mg-err-XXXXXX")
    _run_bg_timeout 25 "$_out" "$_err" \
        mongo --quiet "$MONGO_URI" --eval "$_js" || _rc=$?
    if [ "$_rc" -eq 0 ]; then
        tr -d '\r\n' < "$_out"
    fi
    rm -f "$_out" "$_err"
    return "$_rc"
}

_DETECTED_DB=""
detect_db_backend() {
    if [ "$DB_MODE" = "postgres" ] || [ "$DB_MODE" = "mongo" ]; then
        printf '%s' "$DB_MODE"
        return 0
    fi
    if [ -n "$_DETECTED_DB" ]; then
        printf '%s' "$_DETECTED_DB"
        return 0
    fi
    if command -v psql >/dev/null 2>&1; then
        local _probe=""
        _probe=$(_psql_exec "SELECT 1;" 2>/dev/null) || true
        if [ "$_probe" = "1" ]; then
            _DETECTED_DB="postgres"
            printf 'postgres'
            return 0
        fi
    fi
    if command -v mongo >/dev/null 2>&1; then
        local _mprobe=""
        _mprobe=$(_mongo_exec 'print(1)' 2>/dev/null) || true
        if [ "$_mprobe" = "1" ]; then
            _DETECTED_DB="mongo"
            printf 'mongo'
            return 0
        fi
    fi
    printf 'none'
    return 1
}

db_backend_label() {
    local _b
    _b=$(detect_db_backend 2>/dev/null) || _b="none"
    case "$_b" in
        postgres) printf 'PostgreSQL (%s:%s/%s)' "$PG_HOST" "$PG_PORT" "$PG_DB" ;;
        mongo)    printf 'MongoDB (%s)' "$MONGO_URI" ;;
        *)        printf 'unreachable' ;;
    esac
}

db_get_u5g_ip() {
    local _b _res=""
    _b=$(detect_db_backend 2>/dev/null) || return 1
    case "$_b" in
        postgres)
            _res=$(_psql_exec "SELECT COALESCE(NULLIF(ip, ''), inform_ip, '') FROM config.device WHERE model LIKE 'UMBBE%' AND adopted = true ORDER BY last_seen DESC NULLS LAST LIMIT 1;") || return 1
            ;;
        mongo)
            _res=$(_mongo_exec 'var d=db.device.findOne({model:/^UMBBE/}); print(d ? (d.ip || d.inform_ip || "") : "")') || return 1
            ;;
        *) return 1 ;;
    esac
    [ "$_res" = "null" ] && _res=""
    printf '%s' "$_res"
}

db_get_u5g_model() {
    local _b _res=""
    _b=$(detect_db_backend 2>/dev/null) || return 1
    case "$_b" in
        postgres)
            _res=$(_psql_exec "SELECT COALESCE(model, '') FROM config.device WHERE model LIKE 'UMBBE%' AND adopted = true ORDER BY last_seen DESC NULLS LAST LIMIT 1;") || return 1
            ;;
        mongo)
            _res=$(_mongo_exec 'var d=db.device.findOne({model:/^UMBBE/}); print(d ? (d.model || "") : "")') || return 1
            ;;
        *) return 1 ;;
    esac
    [ "$_res" = "null" ] && _res=""
    printf '%s' "$_res"
}

db_get_mgmt_field() {
    local _field="$1" _b _res=""
    printf '%s' "$_field" | grep -qE '^[a-zA-Z0-9_]+$' || return 1
    _b=$(detect_db_backend 2>/dev/null) || return 1
    case "$_b" in
        postgres)
            _res=$(_psql_exec "SELECT COALESCE((SELECT s.dynamic_part->>'${_field}' FROM config.setting s JOIN config.device d ON d.site_id = s.site_id WHERE s.key = 'mgmt' AND d.model LIKE 'UMBBE%' AND d.adopted = true ORDER BY d.last_seen DESC NULLS LAST LIMIT 1), (SELECT dynamic_part->>'${_field}' FROM config.setting WHERE key = 'mgmt' LIMIT 1), '');") || return 1
            ;;
        mongo)
            _res=$(_mongo_exec "var s=db.setting.findOne({key:'mgmt'}); print(s && s.${_field} !== undefined && s.${_field} !== null ? s.${_field} : '')") || return 1
            ;;
        *) return 1 ;;
    esac
    [ "$_res" = "null" ] && _res=""
    printf '%s' "$_res"
}

db_get_ssh_user()    { db_get_mgmt_field "x_ssh_username"; }
db_get_ssh_pass()    { db_get_mgmt_field "x_ssh_password"; }
db_get_ssh_enabled() { db_get_mgmt_field "x_ssh_enabled"; }

# --- Telekom DE profiles (single source of truth) ---
resolve_band_profile() {
    : "${PROFILE:=telekom}"
    case "$PROFILE" in
        telekom_high)
            PROFILE_NAME="Telekom DE (Mid/High-Only)"
            LTE_REQUIRED="1,3,7,32"
            NR5G_SA_REQUIRED="1,78"
            NR5G_NSA_REQUIRED="1,78"
            ;;
        *)
            PROFILE="telekom"
            PROFILE_NAME="Telekom DE (Recommended)"
            LTE_REQUIRED="1,3,7,8,20,32"
            NR5G_SA_REQUIRED="1,78"
            NR5G_NSA_REQUIRED="1,78"
            ;;
    esac
    return 0
}

# --- Interactive TTY reader (works safely with curl | bash) ---
read_tty() {
    local _var="$1" _prompt="${2:-}"
    if [ -n "$_prompt" ]; then
        printf '%s' "$_prompt" >&2
    fi
    if [ -r /dev/tty ]; then
        IFS= read -r "${_var?}" < /dev/tty || true
    elif [ -t 0 ]; then
        IFS= read -r "${_var?}" || true
    else
        printf -v "${_var?}" '%s' ""
    fi
}
