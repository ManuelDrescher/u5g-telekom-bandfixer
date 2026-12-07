#!/bin/bash
# lib.sh — Shared helpers for u5gmax-bandfixer (PostgreSQL & MongoDB)

APP_NAME="u5gmax-bandfixer"
REPO_OWNER="ManuelDrescher"
REPO_NAME="u5gmax-bandfixer"
: "${REPO_BRANCH:=main}"
refresh_repo_urls() {
    if [[ ! "${REPO_BRANCH:-}" =~ ^[A-Za-z0-9._/-]+$ ]] || [[ "$REPO_BRANCH" == *..* ]]; then
        REPO_BRANCH="main"
    fi
    # shellcheck disable=SC2034
    REPO_RAW_BASE="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}"
}
refresh_repo_urls

DATA_DIR="/data/u5gmax-bandfixer"
TMP_DIR="$DATA_DIR/tmp"
RUN_TMP_DIR="/run/${APP_NAME}"
CONFIG="$DATA_DIR/config"
SSH_KEY="$DATA_DIR/id_ed25519"
KNOWN_HOSTS="$DATA_DIR/known_hosts"
LOG_FILE="$DATA_DIR/band-fix.log"
# shellcheck disable=SC2034
LAST_IP_FILE="$DATA_DIR/last_ip.txt"
# shellcheck disable=SC2034
ICCID_CACHE_FILE="$DATA_DIR/iccid_cache.txt"
CRON_FILE="/etc/cron.d/u5gmax-bandfixer"
# shellcheck disable=SC2034
REBOOT_CRON_FILE="/etc/cron.d/u5gmax-bandfixer-reboot"
# shellcheck disable=SC2034
CLI_DEST="/usr/local/sbin/u5gmax-bandfixer"
# shellcheck disable=SC2034
ON_BOOT_HOOK="/data/on_boot.d/99-u5gmax-bandfixer.sh"

# Default DB settings (can be overridden in config)
: "${DB_MODE:=auto}"
: "${PG_HOST:=/run/postgresql}"
: "${PG_PORT:=5434}"
: "${PG_DB:=unifi-network}"
: "${MONGO_URI:=localhost:27117/ace}"

# Configured bands (populated by the Interactive Band Builder)
: "${CUSTOM_LTE:=}"
: "${CUSTOM_NR5G_SA:=}"
: "${CUSTOM_NR5G_NSA:=}"

# --- Centralized temporary-file cleanup registry ---
_LIB_TMP_FILES=()

lib_register_tmp() {
    _LIB_TMP_FILES+=("$@")
}

lib_unregister_tmp() {
    local _target _f _drop
    local -a _keep=()
    for _f in "${_LIB_TMP_FILES[@]}"; do
        _drop=0
        for _target in "$@"; do
            if [ "$_f" = "$_target" ]; then
                _drop=1
                break
            fi
        done
        [ "$_drop" -eq 0 ] && _keep+=("$_f")
    done
    _LIB_TMP_FILES=("${_keep[@]}")
}

lib_cleanup_tmp() {
    local _f
    for _f in "${_LIB_TMP_FILES[@]}"; do
        [ -n "$_f" ] && rm -rf -- "$_f" 2>/dev/null || true
    done
    _LIB_TMP_FILES=()
}

# --- Sanitization & quoting ---
strip_nonprintable() {
    printf '%s' "${1:-}" | tr -d '\r\n' | tr -cd '[:print:]'
}

shell_quote() {
    local val="${1:-}"
    local sq="'\\''"
    printf "'%s'" "${val//\'/$sq}"
}

# --- Validators (return 0 = valid, 1 = invalid) ---
validate_ip() {
    local ip="${1:-}"
    [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
    local IFS='.' o1 o2 o3 o4
    read -r o1 o2 o3 o4 <<< "$ip"
    [ "$((10#$o1))" -le 255 ] && [ "$((10#$o2))" -le 255 ] && [ "$((10#$o3))" -le 255 ] && [ "$((10#$o4))" -le 255 ]
}

validate_ssh_user() {
    [[ "${1:-}" =~ ^[a-zA-Z0-9_-]{1,32}$ ]]
}

validate_iccid() {
    [[ "${1:-}" =~ ^[0-9]{18,20}$ ]]
}

validate_reboot_time() {
    [[ "${1:-}" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]
}

validate_reboot_days() {
    [[ "${1:-}" =~ ^[0-6](,[0-6])*$ ]]
}

# Normalize, deduplicate, and sort a comma-separated list of band numbers (e.g. "3, 1, 3" -> "1,3").
normalize_band_list() {
    local raw="${1:-}"
    raw=$(printf '%s' "$raw" | tr -d '[:space:]')
    [ -z "$raw" ] && return 0
    [[ "$raw" =~ ^[0-9]{1,3}(,[0-9]{1,3})*$ ]] || return 1
    local -a _arr=() _norm=()
    local _tok _num _out
    IFS=',' read -ra _arr <<< "$raw"
    for _tok in "${_arr[@]}"; do
        _num=$((10#$_tok))
        [ "$_num" -ge 1 ] && [ "$_num" -le 255 ] || return 1
        _norm+=("$_num")
    done
    _out=$(printf '%s\n' "${_norm[@]}" | sort -nu | paste -sd, -)
    printf '%s' "$_out"
}

ensure_tmp_dir() {
    mkdir -p "$TMP_DIR"
    chmod 700 "$TMP_DIR"
}

# RAM-backed scratch directory for ephemeral I/O temp files (avoids flash wear on /data; falls back to TMP_DIR)
ensure_run_tmp_dir() {
    local _rdir="/run/${APP_NAME}"
    if [ -d "/run" ] && [ -w "/run" ] && [ ! -L "$_rdir" ] && mkdir -p "$_rdir" 2>/dev/null && chmod 700 "$_rdir" 2>/dev/null; then
        RUN_TMP_DIR="$_rdir"
    else
        ensure_tmp_dir
        RUN_TMP_DIR="$TMP_DIR"
    fi
}

write_cron_atomic() {
    local target="$1"
    local _dir tmpf
    _dir=$(dirname "$target")
    if [ -d "$_dir" ] && [ -w "$_dir" ]; then
        tmpf=$(mktemp "${_dir}/.u5gmax-cron-XXXXXX")
    else
        ensure_tmp_dir
        tmpf=$(mktemp "$TMP_DIR/.cron-XXXXXX")
    fi
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        trap 'rm -f -- "${tmpf:-}" 2>/dev/null || true' EXIT INT TERM
    else
        lib_register_tmp "$tmpf"
    fi
    cat > "$tmpf"
    chmod 644 "$tmpf"
    mv "$tmpf" "$target"
    chmod 644 "$target"
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        tmpf=""
    else
        lib_unregister_tmp "$tmpf"
    fi
}

write_main_cron() {
    write_cron_atomic "$CRON_FILE" << EOF
# ${APP_NAME}: LTE/5G band enforcement for UniFi U5G-Max
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
@reboot root ${DATA_DIR}/on-boot.sh >> ${LOG_FILE} 2>&1
*/2 * * * * root ${DATA_DIR}/band-fix.sh >> ${LOG_FILE} 2>&1
EOF
}

cron_needs_migration() {
    [ -f "$CRON_FILE" ] && grep -qE "^(\*/5|5) \* \* \* \* root ${DATA_DIR}/band-fix\.sh" "$CRON_FILE" 2>/dev/null
}

# Install optional persistent boot hook if /data/on_boot.d (udm-boot / unifios-utilities) exists
ensure_on_boot_hook() {
    local _hook_dir
    _hook_dir=$(dirname "$ON_BOOT_HOOK")
    [ -d "$_hook_dir" ] && [ -w "$_hook_dir" ] || return 0
    local _htmp
    _htmp=$(mktemp "${_hook_dir}/.u5gmax-hook-XXXXXX")
    lib_register_tmp "$_htmp"
    cat > "$_htmp" << EOF
#!/bin/bash
# Persistent boot hook for ${APP_NAME} (non-blocking)
[ -x "${DATA_DIR}/on-boot.sh" ] && nohup "${DATA_DIR}/on-boot.sh" >> "${LOG_FILE}" 2>&1 </dev/null &
EOF
    chmod 755 "$_htmp"
    mv "$_htmp" "$ON_BOOT_HOOK"
    chmod 755 "$ON_BOOT_HOOK"
    lib_unregister_tmp "$_htmp"
}

# --- Verified script download (HTTP fail check + bash syntax check + atomic replace) ---
download_verified_script() {
    local _url="$1" _dest="$2" _mode="${3:-755}" _tmp
    ensure_tmp_dir
    _tmp=$(mktemp "$TMP_DIR/.dl-XXXXXX")
    lib_register_tmp "$_tmp"
    if ! curl -fsSL --connect-timeout 15 --max-time 60 "$_url" -o "$_tmp"; then
        rm -f "$_tmp"
        lib_unregister_tmp "$_tmp"
        return 1
    fi
    if [ ! -s "$_tmp" ] || ! bash -n "$_tmp" 2>/dev/null; then
        rm -f "$_tmp"
        lib_unregister_tmp "$_tmp"
        return 1
    fi
    chmod "$_mode" "$_tmp"
    mv "$_tmp" "$_dest"
    chmod "$_mode" "$_dest"
    lib_unregister_tmp "$_tmp"
    return 0
}

# --- Atomic, permission-preserving config writers (always chmod 600) ---
config_write_atomic() {
    local target="$1"
    ensure_tmp_dir
    local tmpf
    tmpf=$(mktemp "$TMP_DIR/.cfg-XXXXXX")
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        trap 'rm -f -- "${tmpf:-}" 2>/dev/null || true' EXIT INT TERM
    else
        lib_register_tmp "$tmpf"
    fi
    chmod 600 "$tmpf"
    cat > "$tmpf"
    chmod 600 "$tmpf"
    mv "$tmpf" "$target"
    chmod 600 "$target"
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        tmpf=""
    else
        lib_unregister_tmp "$tmpf"
    fi
}

config_set_kv() {
    local key="$1" val="$2"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [[ "$val" != *$'\n'* && "$val" != *$'\r'* ]] || return 1
    ensure_tmp_dir
    local tmpf
    tmpf=$(mktemp "$TMP_DIR/.cfg-XXXXXX")
    lib_register_tmp "$tmpf"
    chmod 600 "$tmpf"
    if [ -f "$CONFIG" ]; then
        grep -v "^${key}=" "$CONFIG" > "$tmpf" || true
    fi
    printf '%s=%s\n' "$key" "$(shell_quote "$val")" >> "$tmpf"
    chmod 600 "$tmpf"
    mv "$tmpf" "$CONFIG"
    chmod 600 "$CONFIG"
    lib_unregister_tmp "$tmpf"
}

config_del_prefix() {
    local prefix="$1"
    [[ "$prefix" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [ -f "$CONFIG" ] || return 0
    ensure_tmp_dir
    local tmpf
    tmpf=$(mktemp "$TMP_DIR/.cfg-XXXXXX")
    lib_register_tmp "$tmpf"
    chmod 600 "$tmpf"
    grep -v "^${prefix}" "$CONFIG" > "$tmpf" || true
    chmod 600 "$tmpf"
    mv "$tmpf" "$CONFIG"
    chmod 600 "$CONFIG"
    lib_unregister_tmp "$tmpf"
}

# --- Cron-safe timeout wrapper (uses timeout if available, clean FD-safe fallback) ---
_run_bg_timeout() {
    local _secs="$1" _out="$2" _err="$3"; shift 3
    local _rc=0
    : > "$_out"
    : > "$_err"
    if command -v timeout >/dev/null 2>&1; then
        timeout -s KILL "$_secs" "$@" < /dev/null > "$_out" 2> "$_err" || _rc=$?
    else
        "$@" < /dev/null > "$_out" 2> "$_err" &
        local _pid=$!
        (
            exec < /dev/null > /dev/null 2>&1
            _spid=""
            trap '[ -n "$_spid" ] && kill "$_spid" 2>/dev/null; exit 0' TERM INT
            sleep "$_secs" &
            _spid=$!
            wait "$_spid" 2>/dev/null && kill -9 "$_pid" 2>/dev/null
        ) &
        local _kpid=$!
        { wait "$_pid" 2>/dev/null; } || _rc=$?
        kill "$_kpid" 2>/dev/null || true
        wait "$_kpid" 2>/dev/null || true
    fi
    return "$_rc"
}

# Run SSH with guaranteed 20s timeout; drains caller stdin before executing.
_ssh_bg() {
    local _out="$1" _err="$2"; shift 2
    ensure_run_tmp_dir
    local _rc=0 _in
    _in=$(mktemp "$RUN_TMP_DIR/.ssh-in-XXXXXX")
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        trap 'rm -f -- "${_in:-}" 2>/dev/null || true' EXIT INT TERM
    else
        lib_register_tmp "$_in"
    fi
    chmod 600 "$_in"
    cat > "$_in"
    : > "$_out"
    : > "$_err"
    if command -v timeout >/dev/null 2>&1; then
        timeout -s KILL 20 ssh "$@" < "$_in" > "$_out" 2> "$_err" || _rc=$?
    else
        ssh "$@" < "$_in" > "$_out" 2> "$_err" &
        local _pid=$!
        (
            exec < /dev/null > /dev/null 2>&1
            _spid=""
            trap '[ -n "$_spid" ] && kill "$_spid" 2>/dev/null; exit 0' TERM INT
            sleep 20 &
            _spid=$!
            wait "$_spid" 2>/dev/null && kill -9 "$_pid" 2>/dev/null
        ) &
        local _kpid=$!
        { wait "$_pid" 2>/dev/null; } || _rc=$?
        kill "$_kpid" 2>/dev/null || true
        wait "$_kpid" 2>/dev/null || true
    fi
    rm -f "$_in"
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        _in=""
    else
        lib_unregister_tmp "$_in"
    fi
    return "$_rc"
}

json_result_ok() {
    printf '%s' "${1:-}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    sys.exit(0 if isinstance(d, dict) and isinstance(d.get("result"), dict) and not d.get("error") else 1)
except Exception:
    sys.exit(1)
' 2>/dev/null
}

# Run ssh-keyscan with guaranteed 15s timeout.
_keyscan_bg() {
    local _ip="$1" _out="$2"
    ensure_run_tmp_dir
    local _err _rc=0
    _err=$(mktemp "$RUN_TMP_DIR/.ks-err-XXXXXX")
    lib_register_tmp "$_err"
    _run_bg_timeout 15 "$_out" "$_err" ssh-keyscan -T 10 -- "$_ip" || _rc=$?
    rm -f "$_err"
    lib_unregister_tmp "$_err"
    [ "$_rc" -eq 0 ] && [ -s "$_out" ]
}

# --- Install SSH public key on U5G-Max (supports both Dropbear uid=0 & OpenSSH) ---
modem_install_pubkey() {
    local _user="$1" _ip="$2" _pass="$3"
    local _err_var="${4:-}"
    if [ ! -f "${SSH_KEY}.pub" ]; then
        [ -f "$SSH_KEY" ] || return 1
        ssh-keygen -y -f "$SSH_KEY" > "${SSH_KEY}.pub" 2>/dev/null || return 1
        chmod 644 "${SSH_KEY}.pub"
    fi
    ensure_run_tmp_dir

    local _pf _out _err _rc=0
    _pf=$(mktemp "$RUN_TMP_DIR/.sshpass-XXXXXX")
    _out=$(mktemp "$RUN_TMP_DIR/.pk-out-XXXXXX")
    _err=$(mktemp "$RUN_TMP_DIR/.pk-err-XXXXXX")
    lib_register_tmp "$_pf" "$_out" "$_err"
    chmod 600 "$_pf" "$_out" "$_err"
    printf '%s' "$_pass" > "$_pf"

    # shellcheck disable=SC2016
    local _remote_cmd='
        PUBKEY=$(cat)
        [ -n "$PUBKEY" ] || exit 1
        mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
        touch "$HOME/.ssh/authorized_keys" && chmod 600 "$HOME/.ssh/authorized_keys"
        grep -qxF -- "$PUBKEY" "$HOME/.ssh/authorized_keys" || printf "%s\n" "$PUBKEY" >> "$HOME/.ssh/authorized_keys"
        if [ -d /etc/dropbear ] && [ -w /etc/dropbear ]; then
            touch /etc/dropbear/authorized_keys && chmod 600 /etc/dropbear/authorized_keys
            grep -qxF -- "$PUBKEY" /etc/dropbear/authorized_keys || printf "%s\n" "$PUBKEY" >> /etc/dropbear/authorized_keys
        fi
    '

    if command -v timeout >/dev/null 2>&1; then
        timeout -s KILL 25 sshpass -f "$_pf" ssh \
            -o IdentitiesOnly=yes \
            -o PubkeyAuthentication=no \
            -o StrictHostKeyChecking=yes \
            -o "UserKnownHostsFile=$KNOWN_HOSTS" \
            -o ConnectTimeout=10 \
            "${_user}@${_ip}" "$_remote_cmd" < "${SSH_KEY}.pub" > "$_out" 2> "$_err" || _rc=$?
    else
        sshpass -f "$_pf" ssh \
            -o IdentitiesOnly=yes \
            -o PubkeyAuthentication=no \
            -o StrictHostKeyChecking=yes \
            -o "UserKnownHostsFile=$KNOWN_HOSTS" \
            -o ConnectTimeout=10 \
            "${_user}@${_ip}" "$_remote_cmd" < "${SSH_KEY}.pub" > "$_out" 2> "$_err" &
        local _pid=$!
        (
            exec < /dev/null > /dev/null 2>&1
            _spid=""
            trap '[ -n "$_spid" ] && kill "$_spid" 2>/dev/null; exit 0' TERM INT
            sleep 25 &
            _spid=$!
            wait "$_spid" 2>/dev/null && kill -9 "$_pid" 2>/dev/null
        ) &
        local _kpid=$!
        { wait "$_pid" 2>/dev/null; } || _rc=$?
        kill "$_kpid" 2>/dev/null || true
        wait "$_kpid" 2>/dev/null || true
    fi

    if [ -n "$_err_var" ]; then
        local _emsg=""
        [ -s "$_err" ] && _emsg=$(strip_nonprintable "$(tail -n 1 "$_err")")
        printf -v "$_err_var" '%s' "$_emsg"
    fi

    rm -f "$_pf" "$_out" "$_err"
    lib_unregister_tmp "$_pf" "$_out" "$_err"
    return "$_rc"
}

# --- Database abstraction layer (PostgreSQL 14/apps + MongoDB fallback) ---
_psql_exec() {
    local _sql="$1"
    ensure_run_tmp_dir
    local _out _err _rc=0
    _out=$(mktemp "$RUN_TMP_DIR/.pg-out-XXXXXX")
    _err=$(mktemp "$RUN_TMP_DIR/.pg-err-XXXXXX")
    lib_register_tmp "$_out" "$_err"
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
    lib_unregister_tmp "$_out" "$_err"
    return "$_rc"
}

_mongo_exec() {
    local _js="$1"
    ensure_run_tmp_dir
    local _out _err _rc=0
    _out=$(mktemp "$RUN_TMP_DIR/.mg-out-XXXXXX")
    _err=$(mktemp "$RUN_TMP_DIR/.mg-err-XXXXXX")
    lib_register_tmp "$_out" "$_err"
    _run_bg_timeout 25 "$_out" "$_err" \
        mongo --quiet "$MONGO_URI" --eval "$_js" || _rc=$?
    if [ "$_rc" -eq 0 ]; then
        tr -d '\r\n' < "$_out"
    fi
    rm -f "$_out" "$_err"
    lib_unregister_tmp "$_out" "$_err"
    return "$_rc"
}

_DETECTED_DB=""
ensure_db_backend() {
    if [ "$DB_MODE" = "postgres" ] || [ "$DB_MODE" = "mongo" ]; then
        _DETECTED_DB="$DB_MODE"
        return 0
    fi
    if [ -n "$_DETECTED_DB" ]; then
        return 0
    fi
    if command -v psql >/dev/null 2>&1; then
        local _probe=""
        _probe=$(_psql_exec "SELECT 1;" 2>/dev/null) || true
        if [ "$_probe" = "1" ]; then
            _DETECTED_DB="postgres"
            return 0
        fi
    fi
    if command -v mongo >/dev/null 2>&1; then
        local _mprobe=""
        _mprobe=$(_mongo_exec 'print(1)' 2>/dev/null) || true
        if [ "$_mprobe" = "1" ]; then
            _DETECTED_DB="mongo"
            return 0
        fi
    fi
    return 1
}

detect_db_backend() {
    if ensure_db_backend; then
        printf '%s' "$_DETECTED_DB"
        return 0
    fi
    printf 'none'
    return 1
}

db_backend_label() {
    local _b="none"
    if ensure_db_backend 2>/dev/null; then
        _b="$_DETECTED_DB"
    fi
    case "$_b" in
        postgres) printf 'PostgreSQL (%s:%s/%s)' "$PG_HOST" "$PG_PORT" "$PG_DB" ;;
        mongo)    printf 'MongoDB (%s)' "$MONGO_URI" ;;
        *)        printf 'unreachable' ;;
    esac
}

db_get_u5g_ip() {
    local _res=""
    ensure_db_backend 2>/dev/null || return 1
    case "$_DETECTED_DB" in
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
    local _res=""
    ensure_db_backend 2>/dev/null || return 1
    case "$_DETECTED_DB" in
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
    local _field="$1" _res=""
    printf '%s' "$_field" | grep -qE '^[a-zA-Z0-9_]+$' || return 1
    ensure_db_backend 2>/dev/null || return 1
    case "$_DETECTED_DB" in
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

# --- Band configuration resolution (single source of truth) ---
# shellcheck disable=SC2034
resolve_band_config() {
    local _cl _csa _cnsa
    _cl=$(normalize_band_list "${CUSTOM_LTE:-}" 2>/dev/null) || _cl=""
    _csa=$(normalize_band_list "${CUSTOM_NR5G_SA:-}" 2>/dev/null) || _csa=""
    _cnsa=$(normalize_band_list "${CUSTOM_NR5G_NSA:-}" 2>/dev/null) || _cnsa=""
    if [ -z "$_cl" ]; then
        BAND_SUMMARY=""
        REQUIRED_MODE=""
        LTE_REQUIRED=""
        NR5G_SA_REQUIRED=""
        NR5G_NSA_REQUIRED=""
        return 1
    fi
    LTE_REQUIRED="$_cl"
    NR5G_SA_REQUIRED="$_csa"
    NR5G_NSA_REQUIRED="$_cnsa"
    if [ -z "$NR5G_SA_REQUIRED" ] && [ -z "$NR5G_NSA_REQUIRED" ]; then
        REQUIRED_MODE="lte"
        BAND_SUMMARY="LTE: ${LTE_REQUIRED} | 5G: off"
    else
        REQUIRED_MODE="5gnr,lte"
        if [ "$NR5G_SA_REQUIRED" = "$NR5G_NSA_REQUIRED" ]; then
            BAND_SUMMARY="LTE: ${LTE_REQUIRED} | 5G: ${NR5G_NSA_REQUIRED}"
        else
            BAND_SUMMARY="LTE: ${LTE_REQUIRED} | SA: ${NR5G_SA_REQUIRED:-none} | NSA: ${NR5G_NSA_REQUIRED:-none}"
        fi
    fi
    return 0
}

# --- Interactive TTY reader (works safely with curl | bash; returns non-zero on EOF) ---
read_tty() {
    local _var="$1" _prompt="${2:-}"
    if [ -n "$_prompt" ]; then
        printf '%s' "$_prompt" >&2
    fi
    if ( : < /dev/tty ) 2>/dev/null; then
        IFS= read -r "${_var?}" < /dev/tty
    else
        IFS= read -r "${_var?}"
    fi
}

# --- Interactive Band Builder ---
# Allows toggling common LTE & 5G NR bands (or entering extra bands like b42 / n40)
# and sets CUSTOM_LTE, CUSTOM_NR5G_SA, CUSTOM_NR5G_NSA.
prompt_band_builder() {
    local _b1=1 _b3=1 _b7=1 _b8=1 _b20=1 _b32=1
    local _extra_lte=""
    local _n1=1 _n28=0 _n78=1
    local _extra_nr=""

    # Pre-seed from existing selection if available
    if [ -n "${CUSTOM_LTE:-}" ]; then
        _b1=0; _b3=0; _b7=0; _b8=0; _b20=0; _b32=0
        _n1=0; _n28=0; _n78=0
        local -a _seed_lte_arr=()
        local _tok
        IFS=',' read -ra _seed_lte_arr <<< "$CUSTOM_LTE"
        for _tok in "${_seed_lte_arr[@]}"; do
            _tok=$(printf '%s' "$_tok" | tr -d '[:space:]')
            [ -n "$_tok" ] || continue
            case "$_tok" in
                1)  _b1=1 ;;
                3)  _b3=1 ;;
                7)  _b7=1 ;;
                8)  _b8=1 ;;
                20) _b20=1 ;;
                32) _b32=1 ;;
                *)  _extra_lte="${_extra_lte:+$_extra_lte,}$_tok" ;;
            esac
        done
        if [ -n "${CUSTOM_NR5G_NSA:-}${CUSTOM_NR5G_SA:-}" ]; then
            local _seed_nr="${CUSTOM_NR5G_NSA:-$CUSTOM_NR5G_SA}"
            local -a _seed_nr_arr=()
            IFS=',' read -ra _seed_nr_arr <<< "$_seed_nr"
            for _tok in "${_seed_nr_arr[@]}"; do
                _tok=$(printf '%s' "$_tok" | tr -d '[:space:]')
                [ -n "$_tok" ] || continue
                case "$_tok" in
                    1)  _n1=1 ;;
                    28) _n28=1 ;;
                    78) _n78=1 ;;
                    *)  _extra_nr="${_extra_nr:+$_extra_nr,}$_tok" ;;
                esac
            done
        fi
    fi

    _toggle_extra_band() {
        local _list="$1" _val="$2" _res="" _t
        local -a _arr=()
        local _found=0
        IFS=',' read -ra _arr <<< "$_list"
        for _t in "${_arr[@]}"; do
            [ -n "$_t" ] || continue
            if [ "$_t" = "$_val" ]; then
                _found=1
            else
                _res="${_res:+$_res,}$_t"
            fi
        done
        if [ "$_found" -eq 0 ]; then
            _res="${_res:+$_res,}$_val"
        fi
        printf '%s' "$_res"
    }

    _build_lte_str() {
        local _s=""
        [ "$_b1"  = 1 ] && _s="${_s:+$_s,}1"
        [ "$_b3"  = 1 ] && _s="${_s:+$_s,}3"
        [ "$_b7"  = 1 ] && _s="${_s:+$_s,}7"
        [ "$_b8"  = 1 ] && _s="${_s:+$_s,}8"
        [ "$_b20" = 1 ] && _s="${_s:+$_s,}20"
        [ "$_b32" = 1 ] && _s="${_s:+$_s,}32"
        [ -n "$_extra_lte" ] && _s="${_s:+$_s,}$_extra_lte"
        normalize_band_list "$_s" 2>/dev/null || true
    }

    _build_nr_str() {
        local _s=""
        [ "$_n1"  = 1 ] && _s="${_s:+$_s,}1"
        [ "$_n28" = 1 ] && _s="${_s:+$_s,}28"
        [ "$_n78" = 1 ] && _s="${_s:+$_s,}78"
        [ -n "$_extra_nr" ] && _s="${_s:+$_s,}$_extra_nr"
        normalize_band_list "$_s" 2>/dev/null || true
    }

    _mark() { [ "$1" = 1 ] && printf '✓' || printf ' '; }

    while true; do
        printf '\n\033[1m=== Interactive Band Builder ===\033[0m\n' >&2

        # --- Step 1/2: LTE Bands ---
        while true; do
            local _cur_lte
            _cur_lte=$(_build_lte_str)
            printf '\n\033[1mStep 1/2: Select LTE Bands\033[0m (toggle 1-6, \033[1mb<num>\033[0m=other band, \033[1ma\033[0m=all, \033[1mn\033[0m=none, or \033[1mEnter\033[0m to confirm):\n' >&2
            printf '  [%s] 1) B1   (2100 MHz — Mid-band capacity, legacy 4G-only sites)\n' "$(_mark "$_b1")" >&2
            printf '  [%s] 2) B3   (1800 MHz — Primary mid-band, 20+10 MHz)\n' "$(_mark "$_b3")" >&2
            printf '  [%s] 3) B7   (2600 MHz — High-band capacity)\n' "$(_mark "$_b7")" >&2
            printf '  [%s] 4) B8   (900 MHz  — Low-band coverage & CA)\n' "$(_mark "$_b8")" >&2
            printf '  [%s] 5) B20  (800 MHz  — Low-band coverage & NSA anchor)\n' "$(_mark "$_b20")" >&2
            printf '  [%s] 6) B32  (1500 MHz — Supplemental Downlink)\n' "$(_mark "$_b32")" >&2
            printf '  Active LTE bands: \033[1;36m%s\033[0m\n' "${_cur_lte:-(none selected)}" >&2

            local _in=""
            if ! read_tty _in "  Toggle [1-6 / b<num> / a / n / Enter]: "; then
                printf '\n' >&2
                return 1
            fi
            _in=$(printf '%s' "$_in" | tr '[:upper:]' '[:lower:]' | tr ',' ' ')

            if [ -z "$(printf '%s' "$_in" | tr -d '[:space:]')" ]; then
                if [ -z "$_cur_lte" ]; then
                    printf '\033[0;31m  At least one LTE band must be selected.\033[0m\n' >&2
                    continue
                fi
                break
            fi

            local -a _items=()
            local _item
            IFS=' ' read -ra _items <<< "$_in"
            for _item in "${_items[@]}"; do
                [ -n "$_item" ] || continue
                case "$_item" in
                    1) _b1=$((1 - _b1)) ;;
                    2) _b3=$((1 - _b3)) ;;
                    3) _b7=$((1 - _b7)) ;;
                    4) _b8=$((1 - _b8)) ;;
                    5) _b20=$((1 - _b20)) ;;
                    6) _b32=$((1 - _b32)) ;;
                    a|all)
                        _b1=1; _b3=1; _b7=1; _b8=1; _b20=1; _b32=1 ;;
                    n|none)
                        _b1=0; _b3=0; _b7=0; _b8=0; _b20=0; _b32=0; _extra_lte="" ;;
                    b[0-9]*)
                        local _bn="${_item#b}"
                        if [[ "$_bn" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$_bn))" -ge 1 ] && [ "$((10#$_bn))" -le 255 ]; then
                            _bn=$((10#$_bn))
                            case "$_bn" in
                                1)  _b1=$((1 - _b1)) ;;
                                3)  _b3=$((1 - _b3)) ;;
                                7)  _b7=$((1 - _b7)) ;;
                                8)  _b8=$((1 - _b8)) ;;
                                20) _b20=$((1 - _b20)) ;;
                                32) _b32=$((1 - _b32)) ;;
                                *)  _extra_lte=$(_toggle_extra_band "$_extra_lte" "$_bn") ;;
                            esac
                        else
                            printf '\033[0;33m  Ignored invalid band: %s\033[0m\n' "$_item" >&2
                        fi
                        ;;
                    *)
                        printf '\033[0;33m  Unknown option: %s (use 1-6, a, n, or b<num>)\033[0m\n' "$_item" >&2
                        ;;
                esac
            done
        done

        # --- Step 2/2: 5G NR Bands ---
        while true; do
            local _cur_nr
            _cur_nr=$(_build_nr_str)
            printf '\n\033[1mStep 2/2: Select 5G NR Bands\033[0m (toggle 1-3, \033[1mn<num>\033[0m=other band, \033[1ma\033[0m=all, \033[1mn\033[0m=none/4G-only, or \033[1mEnter\033[0m to confirm):\n' >&2
            printf '  [%s] 1) n1   (2100 MHz — Mid-band 5G NR)\n' "$(_mark "$_n1")" >&2
            printf '  [%s] 2) n28  (700 MHz  — Low-band, long range & strong uplink)\n' "$(_mark "$_n28")" >&2
            printf '  [%s] 3) n78  (3600 MHz — High-band C-Band, fastest if available)\n' "$(_mark "$_n78")" >&2
            printf '  Active 5G bands: \033[1;36m%s\033[0m\n' "${_cur_nr:-(none — 4G/LTE-only mode)}" >&2

            local _in5=""
            if ! read_tty _in5 "  Toggle [1-3 / n<num> / a / n / Enter]: "; then
                printf '\n' >&2
                return 1
            fi
            _in5=$(printf '%s' "$_in5" | tr '[:upper:]' '[:lower:]' | tr ',' ' ')

            if [ -z "$(printf '%s' "$_in5" | tr -d '[:space:]')" ]; then
                break
            fi

            local -a _items5=()
            local _item5
            IFS=' ' read -ra _items5 <<< "$_in5"
            for _item5 in "${_items5[@]}"; do
                [ -n "$_item5" ] || continue
                case "$_item5" in
                    1) _n1=$((1 - _n1)) ;;
                    2) _n28=$((1 - _n28)) ;;
                    3) _n78=$((1 - _n78)) ;;
                    a|all)
                        _n1=1; _n28=1; _n78=1 ;;
                    n|none)
                        _n1=0; _n28=0; _n78=0; _extra_nr="" ;;
                    n[0-9]*)
                        local _nn="${_item5#n}"
                        if [[ "$_nn" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$_nn))" -ge 1 ] && [ "$((10#$_nn))" -le 255 ]; then
                            _nn=$((10#$_nn))
                            case "$_nn" in
                                1)  _n1=$((1 - _n1)) ;;
                                28) _n28=$((1 - _n28)) ;;
                                78) _n78=$((1 - _n78)) ;;
                                *)  _extra_nr=$(_toggle_extra_band "$_extra_nr" "$_nn") ;;
                            esac
                        else
                            printf '\033[0;33m  Ignored invalid 5G band: %s\033[0m\n' "$_item5" >&2
                        fi
                        ;;
                    *)
                        printf '\033[0;33m  Unknown option: %s (use 1-3, a, n, or n<num>)\033[0m\n' "$_item5" >&2
                        ;;
                esac
            done
        done

        CUSTOM_LTE=$(_build_lte_str)
        local _nr_final
        _nr_final=$(_build_nr_str)
        CUSTOM_NR5G_SA="$_nr_final"
        CUSTOM_NR5G_NSA="$_nr_final"

        if [ -n "$_nr_final" ]; then
            local _same_sa=""
            read_tty _same_sa $'\n  Use same 5G bands ('"$_nr_final"') for both 5G SA and 5G NSA? [Y/n]: ' || return 1
            case "${_same_sa:-Y}" in
                [Nn]*)
                    local _sa_in="" _nsa_in=""
                    read_tty _sa_in  "  Enter 5G SA bands (comma-separated, e.g. 1,78 or empty for none): " || return 1
                    read_tty _nsa_in "  Enter 5G NSA bands (comma-separated, e.g. 1,28,78 or empty for none): " || return 1
                    if ! CUSTOM_NR5G_SA=$(normalize_band_list "$_sa_in"); then
                        printf '\033[0;33m  Invalid 5G SA band list — cleared.\033[0m\n' >&2
                        CUSTOM_NR5G_SA=""
                    fi
                    if ! CUSTOM_NR5G_NSA=$(normalize_band_list "$_nsa_in"); then
                        printf '\033[0;33m  Invalid 5G NSA band list — cleared.\033[0m\n' >&2
                        CUSTOM_NR5G_NSA=""
                    fi
                    ;;
                *) ;;
            esac
        fi

        resolve_band_config

        printf '\n\033[1m  Band Selection Summary:\033[0m\n' >&2
        printf '    Radio mode:     %s\n' "$REQUIRED_MODE" >&2
        printf '    LTE bands:      %s\n' "$LTE_REQUIRED" >&2
        printf '    5G SA bands:    %s\n' "${NR5G_SA_REQUIRED:-(none)}" >&2
        printf '    5G NSA bands:   %s\n' "${NR5G_NSA_REQUIRED:-(none)}" >&2

        local _ok_custom=""
        read_tty _ok_custom $'\n  Confirm this band selection? [Y/n]: ' || return 1
        case "${_ok_custom:-Y}" in
            [Yy]|"") return 0 ;;
            *) ;;
        esac
    done
}
