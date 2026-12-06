#!/bin/bash
# u5gmax-telekom-bandfixer — Interactive CLI for managing Telekom DE bands on UniFi U5G-Max
# Installed to /usr/local/sbin/u5gmax-telekom-bandfixer

set -euo pipefail

[ "$(id -u)" -eq 0 ] || {
    printf '\033[0;31m✗ ERROR: Must be run as root.\033[0m\n' >&2
    exit 1
}

DATA_DIR="/data/u5gmax-telekom-bandfixer"
if [ ! -f "$DATA_DIR/lib.sh" ]; then
    printf '\033[0;31m✗ ERROR: %s/lib.sh not found. Run install.sh first.\033[0m\n' "$DATA_DIR" >&2
    exit 1
fi
# shellcheck source=lib.sh
source "$DATA_DIR/lib.sh"
trap 'lib_cleanup_tmp' EXIT INT TERM

BAND_FIX="$DATA_DIR/band-fix.sh"

R='\033[0;31m'; G='\033[0;32m'; Y='\033[1;33m'
C='\033[0;36m'; W='\033[1;37m'; NC='\033[0m'; BOLD='\033[1m'

die()   { printf '%b✗ ERROR: %s%b\n' "$R" "$*" "$NC" >&2; exit 1; }
pause() { local _p; read_tty _p $'\nPress Enter to continue...' || true; }

load_config() {
    [ -f "$CONFIG" ] || die "Not installed ($CONFIG missing). Run install.sh first."
    # shellcheck source=/dev/null
    source "$CONFIG"
    : "${SSH_USER:?CONFIG missing SSH_USER}"
    validate_ssh_user "$SSH_USER" || die "Invalid SSH_USER in config."
    resolve_band_profile
}

if [ -f "$CONFIG" ]; then
    # shellcheck source=/dev/null
    source "$CONFIG" 2>/dev/null || true
    resolve_band_profile 2>/dev/null || true
    ensure_db_backend 2>/dev/null || true
fi

get_ip() {
    local _ip=""
    _ip=$(db_get_u5g_ip 2>/dev/null) || _ip=""
    if ! validate_ip "$_ip" && [ -f "$LAST_IP_FILE" ]; then
        _ip=$(strip_nonprintable "$(cat "$LAST_IP_FILE" 2>/dev/null || true)")
    fi
    validate_ip "$_ip" && printf '%s' "$_ip" || printf ''
}

get_last_run() {
    if [ -f "$LOG_FILE" ]; then
        grep -E "^\[" "$LOG_FILE" | tail -1 | grep -oE '^\[[0-9 :-]+\]' | tr -d '[]' || echo "never"
    else
        echo "never"
    fi
}

get_last_result() {
    [ -f "$LOG_FILE" ] || { printf "—"; return; }
    local line
    line=$(grep -E "\] (OK:|VERIFIED:|ERROR:|WARNING:)" "$LOG_FILE" | tail -1 || true)
    [ -z "$line" ] && { printf "—"; return; }
    if printf '%s' "$line" | grep -q "OK:"; then
        printf '%b✓ Compliant%b' "$G" "$NC"
    elif printf '%s' "$line" | grep -q "VERIFIED:"; then
        printf '%b✓ Fixed & verified%b' "$G" "$NC"
    elif printf '%s' "$line" | grep -q "WARNING: SSH"; then
        printf '%b⚠ Modem offline / SSH error%b' "$Y" "$NC"
    elif printf '%s' "$line" | grep -q "WCDMA"; then
        printf '%b⚠ WCDMA recovery%b' "$Y" "$NC"
    elif printf '%s' "$line" | grep -q "ERROR:"; then
        printf '%b✗ Error — see logs%b' "$R" "$NC"
    else
        printf '%b⚠ Warning — see logs%b' "$Y" "$NC"
    fi
}

cron_status() {
    if [ -f "$CRON_FILE" ]; then
        local _sched
        _sched=$(grep -E "root ${DATA_DIR}/band-fix\.sh" "$CRON_FILE" | awk '{print $1}' | head -1 || true)
        case "$_sched" in
            '*/'[0-9]*)
                printf 'active (every %s min)' "${_sched#*/}" ;;
            [0-9]|[0-9][0-9])
                printf 'active (hourly at :%02d)' "$((10#$_sched))" ;;
            *)
                echo "active" ;;
        esac
    else
        echo "NOT INSTALLED"
    fi
}

_parse_weekdays() {
    local _norm _tok
    local -a _toks=()
    local _mon=0 _tue=0 _wed=0 _thu=0 _fri=0 _sat=0 _sun=0
    _norm=$(printf '%s' "$1" | tr -d '[:space:]')
    IFS=',' read -ra _toks <<< "$_norm"
    for _tok in "${_toks[@]}"; do
        case "$_tok" in
            1) _mon=1 ;; 2) _tue=1 ;; 3) _wed=1 ;; 4) _thu=1 ;;
            5) _fri=1 ;; 6) _sat=1 ;; 7) _sun=1 ;; "") ;;
            *) return 1 ;;
        esac
    done
    local _out=""
    [ "$_mon" = 1 ] && _out="${_out:+$_out,}1"
    [ "$_tue" = 1 ] && _out="${_out:+$_out,}2"
    [ "$_wed" = 1 ] && _out="${_out:+$_out,}3"
    [ "$_thu" = 1 ] && _out="${_out:+$_out,}4"
    [ "$_fri" = 1 ] && _out="${_out:+$_out,}5"
    [ "$_sat" = 1 ] && _out="${_out:+$_out,}6"
    [ "$_sun" = 1 ] && _out="${_out:+$_out,}0"
    [ -n "$_out" ] || return 1
    printf '%s' "$_out"
}

_weekday_label() {
    local _tok
    local -a _toks=()
    local _mon=0 _tue=0 _wed=0 _thu=0 _fri=0 _sat=0 _sun=0
    IFS=',' read -ra _toks <<< "${1:-}"
    for _tok in "${_toks[@]}"; do
        case "$_tok" in
            1) _mon=1 ;; 2) _tue=1 ;; 3) _wed=1 ;; 4) _thu=1 ;;
            5) _fri=1 ;; 6) _sat=1 ;; 0) _sun=1 ;;
        esac
    done
    local _out=""
    [ "$_mon" = 1 ] && _out="${_out:+$_out,}Mon"
    [ "$_tue" = 1 ] && _out="${_out:+$_out,}Tue"
    [ "$_wed" = 1 ] && _out="${_out:+$_out,}Wed"
    [ "$_thu" = 1 ] && _out="${_out:+$_out,}Thu"
    [ "$_fri" = 1 ] && _out="${_out:+$_out,}Fri"
    [ "$_sat" = 1 ] && _out="${_out:+$_out,}Sat"
    [ "$_sun" = 1 ] && _out="${_out:+$_out,}Sun"
    printf '%s' "$_out"
}

get_reboot_status() {
    if [ -f "$CONFIG" ]; then
        # shellcheck source=/dev/null
        source "$CONFIG" 2>/dev/null || true
    fi
    local _rtime="${REBOOT_TIME:-}" _rsched="${REBOOT_SCHEDULE:-}"
    if [ -z "$_rtime" ] || [ ! -f "$REBOOT_CRON_FILE" ]; then
        printf "not scheduled"
    elif [ "$_rsched" = "weekly" ]; then
        printf '%b⚠ weekly %s %s (%s)%b' "$Y" "$(_weekday_label "${REBOOT_DAYS:-}")" "$_rtime" "$(date +%Z)" "$NC"
    else
        printf '%b⚠ %s %s (%s)%b' "$Y" "$_rsched" "$_rtime" "$(date +%Z)" "$NC"
    fi
}

# --- Live serving band & signal summary ---
SIGNAL_SUMMARY="—"
SIGNAL_OK=0
SIGNAL_TS=0

refresh_signal_summary() {
    local ip raw _u=""
    SIGNAL_TS=$(date +%s); SIGNAL_OK=0
    if [ -f "$CONFIG" ]; then
        _u=$(
            # shellcheck source=/dev/null
            . "$CONFIG" 2>/dev/null || true
            printf '%s' "${SSH_USER:-}"
        )
        if validate_ssh_user "$_u"; then
            SSH_USER="$_u"
        fi
    fi
    ip=$(get_ip)
    if [ -z "$ip" ]; then
        SIGNAL_SUMMARY="${R}modem offline${NC}"
        return 0
    fi
    if [ -z "${SSH_USER:-}" ] || [ ! -f "$SSH_KEY" ] || [ ! -f "$KNOWN_HOSTS" ]; then
        SIGNAL_SUMMARY="${Y}unavailable${NC}"
        return 0
    fi
    local _sout _serr
    _sout=$(mktemp "$TMP_DIR/.sig-out-XXXXXX")
    _serr=$(mktemp "$TMP_DIR/.sig-err-XXXXXX")
    lib_register_tmp "$_sout" "$_serr"
    printf '{"method":"get-radio-status"}\n' | _ssh_bg "$_sout" "$_serr" \
        -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 \
        -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS" \
        "${SSH_USER}@${ip}" uiwwand-ctl || true
    raw=$(cat "$_sout" 2>/dev/null || true)
    rm -f "$_sout" "$_serr"
    lib_unregister_tmp "$_sout" "$_serr"
    if [ -z "$raw" ]; then
        SIGNAL_SUMMARY="${Y}unavailable${NC}"
        return 0
    fi
    SIGNAL_SUMMARY=$(printf '%s' "$raw" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)["result"]
except Exception:
    print("unavailable")
    sys.exit()
mode = d.get("mode", "?")
nr, lte = [], []
for c in d.get("ca-nr") or []:
    b = "n" + str(c["band"])
    if b not in nr: nr.append(b)
for c in d.get("ca-lte") or []:
    b = "B" + str(c["band"])
    if b not in lte: lte.append(b)
pct = d.get("signal-percent")
desc = (d.get("signal", "") or "").split(" signal")[0]
parts = []
if nr: parts.append(mode + " " + "+".join(nr))
if lte: parts.append("LTE " + "+".join(lte))
if not parts and mode != "?": parts.append(mode)
if not parts and pct is None:
    print("unavailable")
else:
    suffix = " · " + str(pct) + "% (" + desc + ")" if pct is not None else ""
    print(", ".join(parts) + suffix)
' 2>/dev/null) || SIGNAL_SUMMARY=""
    if [ -z "$SIGNAL_SUMMARY" ]; then
        SIGNAL_SUMMARY="${Y}unavailable${NC}"
    fi
    case "$SIGNAL_SUMMARY" in *unavailable*|*offline*) ;; *) SIGNAL_OK=1 ;; esac
    return 0
}

maybe_refresh_signal() {
    [ "$SIGNAL_OK" = 1 ] && return 0
    if [ $(( $(date +%s) - SIGNAL_TS )) -ge 30 ]; then
        refresh_signal_summary
    fi
    return 0
}

print_header() {
    local u5g_ip cron last_run result reboot_status db_lbl
    u5g_ip=$(get_ip)
    [ -n "$u5g_ip" ] || u5g_ip="${R}offline${NC}"
    cron=$(cron_status)
    last_run=$(get_last_run)
    result=$(get_last_result)
    reboot_status=$(get_reboot_status)
    db_lbl=$(db_backend_label)

    clear
    printf '%b' "$C"
    printf '╔════════════════════════════════════════════════════╗\n'
    printf '║       u5gmax-telekom-bandfixer  v%-10s        ║\n' "$VERSION"
    printf '║         Telekom DE Band Fixer — UniFi U5G-Max      ║\n'
    printf '╠════════════════════════════════════════════════════╣\n'
    printf '%b' "$NC"
    printf '  %bProfile:%b      %s\n' "$W" "$NC" "${PROFILE_NAME:-Telekom DE}"
    printf '  %bDatabase:%b     %s\n' "$W" "$NC" "$db_lbl"
    printf '  %bU5G-Max IP:%b   %b\n' "$W" "$NC" "$u5g_ip"
    printf '  %bCron:%b         %s\n' "$W" "$NC" "$cron"
    printf '  %bLast run:%b     %s\n' "$W" "$NC" "$last_run"
    printf '  %bResult:%b       %b\n' "$W" "$NC" "$result"
    if [ "$SIGNAL_OK" -eq 1 ]; then
        printf '  %bSignal/Band:%b  %s\n' "$W" "$NC" "$SIGNAL_SUMMARY"
    else
        printf '  %bSignal/Band:%b  %b\n' "$W" "$NC" "$SIGNAL_SUMMARY"
    fi
    printf '  %bReboot:%b       %b\n' "$W" "$NC" "$reboot_status"
    printf '%b' "$C"
    printf '╠════════════════════════════════════════════════════╣\n'
    printf '%b' "$NC"
}

print_menu() {
    printf '  %b1)%b Force band check & fix now\n' "$W" "$NC"
    printf '  %b2)%b Show current band status\n' "$W" "$NC"
    printf '  %b3)%b Switch band profile / Custom band builder\n' "$W" "$NC"
    printf '  %b4)%b Show logs\n' "$W" "$NC"
    printf '  %b5)%b Reinstall SSH key on U5G-Max\n' "$W" "$NC"
    printf '  %b6)%b Schedule modem reboot (once / daily / weekly)\n' "$W" "$NC"
    printf '  %b7)%b System diagnostics (DB, SSH, permissions)\n' "$W" "$NC"
    printf '  %b8)%b Update scripts from GitHub\n' "$W" "$NC"
    printf '  %b9)%b Uninstall\n' "$W" "$NC"
    printf '  %b0)%b Exit\n' "$W" "$NC"
    printf '%b' "$C"
    printf '╚════════════════════════════════════════════════════╝\n'
    printf '%b' "$NC"
}

# --- Actions ---
action_force_check() {
    printf '\n%bRunning band check...%b\n\n' "$Y" "$NC"
    [ -f "$BAND_FIX" ] || die "band-fix.sh not found at $BAND_FIX"
    local _rc=0
    bash "$BAND_FIX" || _rc=$?
    if [ "$_rc" -eq 0 ]; then
        printf '\n%b✓ Done.%b\n' "$G" "$NC"
    elif [ "$_rc" -eq 2 ]; then
        printf '\n%b⚠ Modem offline or still initializing — retry shortly (see logs).%b\n' "$Y" "$NC"
    else
        printf '\n%b✗ Check failed — see logs.%b\n' "$R" "$NC"
    fi
    pause
}

action_band_status() {
    load_config
    local u5g_ip iccid current
    u5g_ip=$(get_ip)
    [ -n "$u5g_ip" ] || { printf '\n%bU5G-Max not found in UniFi database.%b\n' "$R" "$NC"; pause; return; }

    local -a ssh_opts=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS")

    printf '\n%bQuerying U5G-Max (%s)...%b\n' "$Y" "$u5g_ip" "$NC"
    if ! ssh "${ssh_opts[@]}" "${SSH_USER}@${u5g_ip}" "exit 0" < /dev/null 2>/dev/null; then
        local _heal=""
        read_tty _heal "SSH connection failed — run self-heal via band-fix.sh? [Y/n]: " || { pause; return; }
        case "${_heal:-Y}" in
            [Yy]|"") bash "$BAND_FIX" || true ;;
            *) pause; return ;;
        esac
        load_config
        u5g_ip=$(get_ip)
        if ! ssh "${ssh_opts[@]}" "${SSH_USER}@${u5g_ip}" "exit 0" < /dev/null 2>/dev/null; then
            printf '%bSSH still unreachable.%b\n' "$R" "$NC"
            pause; return
        fi
    fi

    iccid=$(printf '{"method":"get-sim-state"}\n' \
        | ssh "${ssh_opts[@]}" "${SSH_USER}@${u5g_ip}" "uiwwand-ctl" 2>/dev/null \
        | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['result']['iccid'])" 2>/dev/null) || iccid=""
    iccid=$(strip_nonprintable "$iccid")
    if [ -z "$iccid" ] && [ -f "$ICCID_CACHE_FILE" ]; then
        iccid=$(strip_nonprintable "$(cat "$ICCID_CACHE_FILE" 2>/dev/null || true)")
    fi
    validate_iccid "$iccid" || { printf '%bCould not read ICCID.%b\n' "$R" "$NC"; pause; return; }

    current=$(printf '{"method":"get-radio-pref","params":{"iccid":"%s"}}\n' "$iccid" \
        | ssh "${ssh_opts[@]}" "${SSH_USER}@${u5g_ip}" "uiwwand-ctl" 2>/dev/null) || \
        { printf '%bCould not read band config from modem.%b\n' "$R" "$NC"; pause; return; }

    printf '\n%bProfile:%b %s\n' "$W" "$NC" "$PROFILE_NAME"
    printf '%bICCID:%b   %s\n\n' "$W" "$NC" "$iccid"

    local _pyrc=0
    printf '%s' "$current" | python3 -c '
import json, sys

def _bands(s):
    return {int(b) for b in s.split(",") if b.strip().isdigit()}

req_mode = sys.argv[1]
REQUIRED = {
    "lte_band": _bands(sys.argv[2]),
}
if req_mode == "5gnr,lte":
    REQUIRED["nr5g_sa_band"]  = _bands(sys.argv[3])
    REQUIRED["nr5g_nsa_band"] = _bands(sys.argv[4])

GREEN, RED, BOLD, NC = "\033[0;32m", "\033[0;31m", "\033[1m", "\033[0m"
ok = True
try:
    data = json.loads(sys.stdin.read())
    result = data.get("result", {})
    mode = result.get("mode", "")
    if mode == req_mode:
        note = "3G/WCDMA disabled" if req_mode == "5gnr,lte" else "4G/LTE-only mode"
        print(f"  {BOLD}Radio mode   :{NC} {mode}  → {GREEN}✓ ok ({note}){NC}\n")
    else:
        empty = "(empty)"
        print(f"  {BOLD}Radio mode   :{NC} {mode or empty}  → {RED}✗ expected {req_mode}{NC}\n")
        ok = False
    labels = {
        "lte_band":      "LTE bands     ",
        "nr5g_sa_band":  "NR5G SA bands ",
        "nr5g_nsa_band": "NR5G NSA bands",
    }
    for key, req in REQUIRED.items():
        val = result.get(key, "")
        actual = _bands(val) if val else set()
        extra = sorted(actual - req)
        missing = sorted(req - actual)
        if actual == req:
            status = f"{GREEN}✓ compliant{NC}"
        else:
            parts = []
            if extra:   parts.append(f"extra={extra}")
            if missing: parts.append(f"missing={missing}")
            status = f"{RED}✗ Non-compliant — " + ", ".join(parts) + f"{NC}"
            ok = False
        empty = "(empty)"
        print(f"  {BOLD}{labels[key]}:{NC} {val or empty}")
        print(f"                  → {status}\n")
except Exception as e:
    print(f"Parse error: {e}")
    ok = False
sys.exit(0 if ok else 1)
' "$REQUIRED_MODE" "$LTE_REQUIRED" "$NR5G_SA_REQUIRED" "$NR5G_NSA_REQUIRED" || _pyrc=$?

    if [ "$_pyrc" -ne 0 ]; then
        local _confirm=""
        read_tty _confirm "  Non-compliant bands detected. Apply '${PROFILE_NAME}' fix now? [Y/n]: " || { pause; return; }
        case "${_confirm:-Y}" in
            [Yy]|"") bash "$BAND_FIX" && printf '\n%b✓ Fix applied.%b\n' "$G" "$NC" || printf '\n%b✗ Fix failed — see logs.%b\n' "$R" "$NC" ;;
            *) printf "Skipped.\n" ;;
        esac
    fi
    pause
}

_write_profile_to_config() {
    ensure_tmp_dir
    local _tmp
    _tmp=$(mktemp "$TMP_DIR/.prof-XXXXXX")
    lib_register_tmp "$_tmp"
    chmod 600 "$_tmp"
    grep -vE '^(PROFILE|PROFILE_NAME|REQUIRED_MODE|LTE_REQUIRED|NR5G_SA_REQUIRED|NR5G_NSA_REQUIRED|CUSTOM_LTE|CUSTOM_NR5G_SA|CUSTOM_NR5G_NSA)=' "$CONFIG" > "$_tmp" || true
    {
        printf 'PROFILE=%s\n' "$(shell_quote "$PROFILE")"
        if [ "$PROFILE" = "custom" ]; then
            printf 'CUSTOM_LTE=%s\n' "$(shell_quote "$CUSTOM_LTE")"
            printf 'CUSTOM_NR5G_SA=%s\n' "$(shell_quote "$CUSTOM_NR5G_SA")"
            printf 'CUSTOM_NR5G_NSA=%s\n' "$(shell_quote "$CUSTOM_NR5G_NSA")"
        fi
    } >> "$_tmp"
    chmod 600 "$_tmp"
    mv "$_tmp" "$CONFIG"
    chmod 600 "$CONFIG"
    lib_unregister_tmp "$_tmp"
}

action_switch_profile() {
    load_config
    printf '\n%bSwitch band profile%b\n\n' "$Y" "$NC"
    printf '  %b1)%b Telekom DE (Recommended — Block n28)     — LTE B1/3/7/8/20/32, 5G n1/78\n' "$W" "$NC"
    printf '  %b2)%b Telekom DE (Mid/High-Only)               — LTE B1/3/7/32,      5G n1/78\n' "$W" "$NC"
    printf '  %b3)%b Telekom DE (4CA LTE-Only)                — LTE B1/3/7/8/20/32, 5G off (mode=lte)\n' "$W" "$NC"
    printf '  %b4)%b Telekom DE (All Bands + 3G Lock)         — LTE B1/3/7/8/20/32, 5G n1/28/78\n' "$W" "$NC"
    printf '  %b5)%b Custom (Interactive Band Builder)        — Pick your own LTE & 5G bands\n' "$W" "$NC"
    printf '  %b0)%b Cancel\n' "$W" "$NC"
    printf '\n  Current: %b%s%b\n\n' "$W" "$PROFILE_NAME" "$NC"
    local _PCHOICE=""
    read_tty _PCHOICE "  Choose: " || return

    case "$_PCHOICE" in
        1) PROFILE="telekom";         resolve_band_profile ;;
        2) PROFILE="telekom_high";    resolve_band_profile ;;
        3) PROFILE="telekom_lte_4ca"; resolve_band_profile ;;
        4) PROFILE="telekom_all";     resolve_band_profile ;;
        5) prompt_custom_bands || return ;;
        0) return ;;
        *) printf '%bInvalid choice.%b\n' "$R" "$NC"; pause; return ;;
    esac

    _write_profile_to_config

    printf '\n%b✓ Profile switched to: %s%b\n' "$G" "$PROFILE_NAME" "$NC"
    printf '  Radio mode:     %b%s%b\n' "$W" "$REQUIRED_MODE" "$NC"
    printf '  LTE bands:      %b%s%b\n' "$W" "$LTE_REQUIRED" "$NC"
    printf '  NR5G SA bands:  %b%s%b\n' "$W" "${NR5G_SA_REQUIRED:-(none)}" "$NC"
    printf '  NR5G NSA bands: %b%s%b\n' "$W" "${NR5G_NSA_REQUIRED:-(none)}" "$NC"
    local _run=""
    read_tty _run "  Apply band fix now? [Y/n]: " || return
    case "${_run:-Y}" in
        [Yy]|"") action_force_check ;;
    esac
}

action_show_logs() {
    printf '\n%bLast 50 lines of %s:%b\n\n' "$Y" "$LOG_FILE" "$NC"
    if [ -f "$LOG_FILE" ]; then
        tail -n 50 "$LOG_FILE"
        printf "\n"
        local _follow=""
        read_tty _follow "Follow log live? [y/N]: " || return
        if [[ "$_follow" =~ ^[Yy]$ ]]; then
            printf '%bPress Ctrl+C to stop.%b\n\n' "$Y" "$NC"
            (
                trap 'exit 0' INT
                tail -f "$LOG_FILE"
            ) || true
        fi
    else
        printf "(no log file yet)\n"
        pause
    fi
}

action_reinstall_key() {
    load_config
    local u5g_ip ssh_user ssh_pass
    u5g_ip=$(db_get_u5g_ip 2>/dev/null) || u5g_ip=""
    validate_ip "$u5g_ip" || { printf '\n%bU5G-Max not found in UniFi DB.%b\n' "$R" "$NC"; pause; return; }

    printf '\n%bReinstalling SSH key on U5G-Max (%s)...%b\n' "$Y" "$u5g_ip" "$NC"
    ssh_user=$(db_get_ssh_user 2>/dev/null) || ssh_user=""
    ssh_pass=$(db_get_ssh_pass 2>/dev/null) || ssh_pass=""
    [ -n "$ssh_user" ] && validate_ssh_user "$ssh_user" && SSH_USER="$ssh_user" && config_set_kv "SSH_USER" "$SSH_USER"
    [ -n "$ssh_pass" ] && SSH_PASS="$ssh_pass" && config_set_kv "SSH_PASS" "$SSH_PASS"
    [ -n "${SSH_PASS:-}" ] || { printf '%bCould not read SSH password from UniFi DB.%b\n' "$R" "$NC"; pause; return; }

    ensure_tmp_dir
    local _kh _pk_err=""
    _kh=$(mktemp "$TMP_DIR/.cli-kh-XXXXXX")
    lib_register_tmp "$_kh"
    if ! _keyscan_bg "$u5g_ip" "$_kh"; then
        rm -f "$_kh"
        lib_unregister_tmp "$_kh"
        printf '%bHost key scan failed (modem offline?).%b\n' "$R" "$NC"
        pause; return
    fi
    chmod 600 "$_kh"
    mv "$_kh" "$KNOWN_HOSTS"
    chmod 600 "$KNOWN_HOSTS"
    lib_unregister_tmp "$_kh"

    if modem_install_pubkey "$SSH_USER" "$u5g_ip" "$SSH_PASS" _pk_err; then
        printf '%b✓ SSH key reinstalled successfully.%b\n' "$G" "$NC"
        printf '%s\n' "$u5g_ip" | config_write_atomic "$LAST_IP_FILE"
    else
        printf '%b✗ Failed%s — check connectivity and SSH credentials.%b\n' \
            "$R" "${_pk_err:+ ($_pk_err)}" "$NC"
    fi
    pause
}

action_schedule_reboot() {
    load_config
    local _rtime="" _rsched="" _rdays="" _sub="" _tz
    _tz=$(date +%Z)

    if [ -n "${REBOOT_TIME:-}" ] && [ -f "$REBOOT_CRON_FILE" ]; then
        if [ "${REBOOT_SCHEDULE:-}" = "weekly" ]; then
            printf "\nCurrently scheduled: weekly %s %s (%s)\n\n" "$(_weekday_label "${REBOOT_DAYS:-}")" "$REBOOT_TIME" "$_tz"
        else
            printf "\nCurrently scheduled: %s %s (%s)\n\n" "$REBOOT_SCHEDULE" "$REBOOT_TIME" "$_tz"
        fi
        printf "  1) Cancel scheduled reboot\n"
        printf "  2) Change time\n"
        printf "  3) Change schedule type\n"
        printf "  0) Back\n\n"
        read_tty _sub "  Choose: " || return
        case "$_sub" in
            1)
                rm -f "$REBOOT_CRON_FILE"
                config_del_prefix "REBOOT_"
                printf '\n%b✓ Scheduled reboot cancelled.%b\n' "$G" "$NC"
                pause; return ;;
            2)
                _rsched="${REBOOT_SCHEDULE:-once}"
                _rdays="${REBOOT_DAYS:-}" ;;
            3)
                _rtime="$REBOOT_TIME" ;;
            0) return ;;
            *) printf '\n%bInvalid choice.%b\n' "$R" "$NC"; pause; return ;;
        esac
    fi

    if [ "${_sub:-}" != "2" ]; then
        printf "\n  Schedule type:\n"
        printf "  1) Once   — reboot one time, then remove schedule\n"
        printf "  2) Daily  — reboot every 24h at this time\n"
        printf "  3) Weekly — reboot on selected day(s) every week\n"
        printf "  0) Cancel\n\n"
        local _tchoice=""
        read_tty _tchoice "  Choose: " || return
        case "$_tchoice" in
            1) _rsched="once" ;;
            2) _rsched="daily" ;;
            3) _rsched="weekly" ;;
            0) return ;;
            *) printf '\n%bInvalid choice.%b\n' "$R" "$NC"; pause; return ;;
        esac
    fi

    if [ "$_rsched" = "weekly" ] && [ "${_sub:-}" != "2" ]; then
        printf "\n  Select day(s), comma-separated (e.g. 7 or 1,4):\n"
        printf "    1) Monday   2) Tuesday  3) Wednesday  4) Thursday\n"
        printf "    5) Friday   6) Saturday 7) Sunday\n\n"
        local _dinput=""
        read_tty _dinput "  Days: " || return
        if ! _rdays=$(_parse_weekdays "$_dinput"); then
            printf '\n%bInvalid day selection (use numbers 1-7, comma-separated).%b\n' "$R" "$NC"
            pause; return
        fi
    elif [ "$_rsched" != "weekly" ]; then
        _rdays=""
    fi

    if [ -z "$_rtime" ]; then
        printf "\n  Current system time: %s\n" "$(date '+%H:%M %Z')"
        read_tty _rtime "  Reboot time (HH:MM, $_tz): " || return
        case "$_rtime" in [0-9]:*) _rtime="0$_rtime" ;; esac
        if ! validate_reboot_time "$_rtime"; then
            printf '\n%bInvalid time format (use HH:MM, e.g. 04:00).%b\n' "$R" "$NC"
            pause; return
        fi
    fi

    local _h _m
    _h=$(printf '%s' "$_rtime" | cut -d: -f1)
    _m=$(printf '%s' "$_rtime" | cut -d: -f2)

    config_del_prefix "REBOOT_"
    config_set_kv "REBOOT_TIME" "$_rtime"
    config_set_kv "REBOOT_SCHEDULE" "$_rsched"
    [ "$_rsched" = "weekly" ] && config_set_kv "REBOOT_DAYS" "$_rdays"

    if [ "$_rsched" = "once" ]; then
        local _now_hm _req_hm _d _mo _lbl
        _now_hm=$(date +%H%M)
        _req_hm=$(printf '%s' "$_rtime" | tr -d :)
        if [ "$((10#$_req_hm))" -gt "$((10#$_now_hm))" ]; then
            _d=$(date +%d); _mo=$(date +%m); _lbl="today"
        else
            _d=$(date -d "+1 day" +%d); _mo=$(date -d "+1 day" +%m); _lbl="tomorrow"
        fi
        printf 'SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n%s %s %s %s * root %s/reboot-modem.sh >> %s 2>&1\n' \
            "$_m" "$_h" "$_d" "$_mo" "$DATA_DIR" "$LOG_FILE" | write_cron_atomic "$REBOOT_CRON_FILE"
        printf '\n%b✓ Reboot scheduled: %s %s (%s) — once%b\n' "$G" "$_lbl" "$_rtime" "$_tz" "$NC"
    elif [ "$_rsched" = "weekly" ]; then
        printf 'SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n%s %s * * %s root %s/reboot-modem.sh >> %s 2>&1\n' \
            "$_m" "$_h" "$_rdays" "$DATA_DIR" "$LOG_FILE" | write_cron_atomic "$REBOOT_CRON_FILE"
        printf '\n%b✓ Reboot scheduled: weekly %s %s (%s)%b\n' "$G" "$(_weekday_label "$_rdays")" "$_rtime" "$_tz" "$NC"
    else
        printf 'SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n%s %s * * * root %s/reboot-modem.sh >> %s 2>&1\n' \
            "$_m" "$_h" "$DATA_DIR" "$LOG_FILE" | write_cron_atomic "$REBOOT_CRON_FILE"
        printf '\n%b✓ Reboot scheduled: daily %s (%s)%b\n' "$G" "$_rtime" "$_tz" "$NC"
    fi
    pause
}

action_diagnostics() {
    printf '\n%b=== System Diagnostics ===%b\n\n' "$Y" "$NC"
    _DETECTED_DB=""
    local _db _ip _model _user _en _cfg_perm
    _db=$(db_backend_label)
    printf "  Repository:     %s\n" "$REPO_RAW_BASE"
    printf "  Active profile: %s\n" "${PROFILE_NAME:-Telekom DE}"
    printf "  DB backend:     %s\n" "$_db"
    _model=$(db_get_u5g_model 2>/dev/null) || _model="(not found)"
    _ip=$(db_get_u5g_ip 2>/dev/null) || _ip="(not found)"
    _user=$(db_get_ssh_user 2>/dev/null) || _user="(not found)"
    _en=$(db_get_ssh_enabled 2>/dev/null) || _en="(unknown)"
    printf "  Modem model:    %s\n" "${_model:-?}"
    printf "  Modem IP (DB):  %s\n" "${_ip:-?}"
    printf "  Device SSH:     enabled=%s, user=%s\n" "${_en:-?}" "${_user:-?}"
    if [ -f "$CONFIG" ]; then
        _cfg_perm=$(stat -c '%a' "$CONFIG" 2>/dev/null || echo "?")
        printf "  Config mode:    %s (expected: 600)\n" "$_cfg_perm"
    fi
    if validate_ip "$_ip" && [ -f "$SSH_KEY" ] && [ -f "$KNOWN_HOSTS" ] && [ -n "${SSH_USER:-}" ]; then
        if ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes \
               -o "UserKnownHostsFile=$KNOWN_HOSTS" "${SSH_USER}@${_ip}" "exit 0" < /dev/null 2>/dev/null; then
            printf '  SSH test:       %b✓ OK%b\n' "$G" "$NC"
        else
            printf '  SSH test:       %b✗ failed%b\n' "$R" "$NC"
        fi
    fi
    pause
}

action_update() {
    printf '\n%bUpdating scripts from %s ...%b\n\n' "$Y" "$REPO_RAW_BASE" "$NC"
    if ! command -v curl >/dev/null 2>&1; then
        printf '%bcurl not available.%b\n' "$R" "$NC"; pause; return
    fi

    ensure_tmp_dir
    local _stage
    _stage=$(mktemp -d "$TMP_DIR/.upd-XXXXXX")
    lib_register_tmp "$_stage"

    local _ok=0 _fail=0 _f
    local -a _files=(lib.sh band-fix.sh on-boot.sh reboot-modem.sh uninstall.sh u5gmax-telekom-bandfixer.sh)
    for _f in "${_files[@]}"; do
        if download_verified_script "${REPO_RAW_BASE}/${_f}" "${_stage}/${_f}" 755; then
            printf '  %b✓%b %s (verified)\n' "$G" "$NC" "$_f"
            _ok=$((_ok + 1))
        else
            printf '  %b✗%b %s (download or syntax check failed)\n' "$R" "$NC" "$_f"
            _fail=$((_fail + 1))
        fi
    done

    if [ "$_fail" -eq 0 ]; then
        for _f in "${_files[@]}"; do
            mv "${_stage}/${_f}" "${DATA_DIR}/${_f}"
            chmod 755 "${DATA_DIR}/${_f}"
        done
        mkdir -p "$(dirname "$CLI_DEST")"
        local _cli_tmp
        _cli_tmp=$(mktemp "$TMP_DIR/.cli-XXXXXX")
        lib_register_tmp "$_cli_tmp"
        cp "${DATA_DIR}/u5gmax-telekom-bandfixer.sh" "$_cli_tmp"
        chmod 755 "$_cli_tmp"
        mv "$_cli_tmp" "$CLI_DEST"
        chmod 755 "$CLI_DEST"
        lib_unregister_tmp "$_cli_tmp"
        rm -rf -- "${_stage:?}"
        lib_unregister_tmp "$_stage"

        printf '  %b✓%b %s\n' "$G" "$NC" "$CLI_DEST"
        if [ -f "$CRON_FILE" ] && grep -qE "^5 \* \* \* \* root ${DATA_DIR}/band-fix\.sh" "$CRON_FILE" 2>/dev/null; then
            write_main_cron
            printf '  %b✓%b %s (migrated to every 5 min)\n' "$G" "$NC" "$CRON_FILE"
        fi
        printf '\n%b✓ All %d scripts updated successfully.%b\n' "$G" "$_ok" "$NC"
        exit 0
    else
        rm -rf -- "${_stage:?}"
        lib_unregister_tmp "$_stage"
        printf '\n%b⚠ %d downloaded, %d failed — existing files were kept intact.%b\n' "$Y" "$_ok" "$_fail" "$NC"
        pause
    fi
}

action_uninstall() {
    printf '\n%b%bWARNING: This will completely remove %s.%b\n' "$R" "$BOLD" "$APP_NAME" "$NC"
    printf "The U5G-Max will revert to default bands on its next reboot.\n\n"
    local _confirm=""
    read_tty _confirm "Type 'yes' to confirm: " || { printf "Cancelled.\n"; pause; return; }
    [ "$_confirm" = "yes" ] || { printf "Cancelled.\n"; pause; return; }

    local _uninst="$DATA_DIR/uninstall.sh"
    if [ -f "$_uninst" ]; then
        bash "$_uninst"
        exit 0
    else
        printf '%buninstall.sh not found at %s%b\n' "$R" "$_uninst" "$NC"
        pause
    fi
}

# --- Non-interactive subcommands ---
if [ $# -gt 0 ]; then
    case "$1" in
        check)           action_force_check ;;
        status)          action_band_status ;;
        profile)         action_switch_profile ;;
        logs)            action_show_logs ;;
        reinstall-key)   action_reinstall_key ;;
        reboot-schedule) action_schedule_reboot ;;
        diag)            action_diagnostics ;;
        update)          action_update ;;
        uninstall)       action_uninstall ;;
        *)
            printf "Usage: %s [check|status|profile|logs|reinstall-key|reboot-schedule|diag|update|uninstall]\n" "$APP_NAME"
            printf "       %s  (interactive menu)\n" "$APP_NAME"
            exit 1
            ;;
    esac
    exit 0
fi

# --- Interactive main loop ---
CHOICE=""
refresh_signal_summary
while true; do
    maybe_refresh_signal
    print_header
    print_menu
    if ! read_tty CHOICE $'\n  Choose: '; then
        printf '\n'
        exit 0
    fi

    case "$CHOICE" in
        1) action_force_check; refresh_signal_summary ;;
        2) action_band_status ;;
        3) action_switch_profile; refresh_signal_summary ;;
        4) action_show_logs ;;
        5) action_reinstall_key; refresh_signal_summary ;;
        6) action_schedule_reboot; refresh_signal_summary ;;
        7) action_diagnostics ;;
        8) action_update ;;
        9) action_uninstall ;;
        0) clear; exit 0 ;;
        *) printf '\n%bInvalid choice.%b\n' "$R" "$NC"; sleep 1 ;;
    esac
done
