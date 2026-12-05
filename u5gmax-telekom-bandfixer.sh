#!/bin/bash
# u5gmax-telekom-bandfixer — Interactive CLI for managing Telekom DE bands on UniFi U5G-Max
# Installed to /usr/local/sbin/u5gmax-telekom-bandfixer

set -euo pipefail

DATA_DIR="/data/u5gmax-telekom-bandfixer"
if [ ! -f "$DATA_DIR/lib.sh" ]; then
    printf '\033[0;31m✗ ERROR: %s/lib.sh not found. Run install.sh first.\033[0m\n' "$DATA_DIR" >&2
    exit 1
fi
# shellcheck source=lib.sh
source "$DATA_DIR/lib.sh"

BAND_FIX="$DATA_DIR/band-fix.sh"

R='\033[0;31m'; G='\033[0;32m'; Y='\033[1;33m'
C='\033[0;36m'; W='\033[1;37m'; NC='\033[0m'; BOLD='\033[1m'

die()   { printf "${R}✗ ERROR: %s${NC}\n" "$*" >&2; exit 1; }
pause() { local _p; read_tty _p $'\nPress Enter to continue...'; }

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
        printf "${G}✓ Compliant${NC}"
    elif printf '%s' "$line" | grep -q "VERIFIED:"; then
        printf "${G}✓ Fixed & verified${NC}"
    elif printf '%s' "$line" | grep -q "WARNING: SSH"; then
        printf "${Y}⚠ Modem offline / SSH error${NC}"
    elif printf '%s' "$line" | grep -q "WCDMA"; then
        printf "${Y}⚠ WCDMA recovery${NC}"
    elif printf '%s' "$line" | grep -q "ERROR:"; then
        printf "${R}✗ Error — see logs${NC}"
    else
        printf "${Y}⚠ Warning — see logs${NC}"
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
    [ -f "$CONFIG" ] && source "$CONFIG" 2>/dev/null || true
    local _rtime="${REBOOT_TIME:-}" _rsched="${REBOOT_SCHEDULE:-}"
    if [ -z "$_rtime" ] || [ ! -f "$REBOOT_CRON_FILE" ]; then
        printf "not scheduled"
    elif [ "$_rsched" = "weekly" ]; then
        printf "${Y}⚠ weekly %s %s (%s)${NC}" "$(_weekday_label "${REBOOT_DAYS:-}")" "$_rtime" "$(date +%Z)"
    else
        printf "${Y}⚠ %s %s (%s)${NC}" "$_rsched" "$_rtime" "$(date +%Z)"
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
        _u=$(. "$CONFIG" 2>/dev/null; printf '%s' "${SSH_USER:-}")
        validate_ssh_user "$_u" && SSH_USER="$_u"
    fi
    ip=$(get_ip)
    if [ -z "$ip" ]; then
        SIGNAL_SUMMARY="${R}modem offline${NC}"
        return 0
    fi
    raw=$(printf '{"method":"get-radio-status"}\n' | timeout 8 ssh \
        -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 \
        -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS" \
        "${SSH_USER}@${ip}" uiwwand-ctl 2>/dev/null) || raw=""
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
    printf "${C}"
    printf '╔════════════════════════════════════════════════════╗\n'
    printf '║       u5gmax-telekom-bandfixer  v%-10s        ║\n' "$VERSION"
    printf '║         Telekom DE Band Fixer — UniFi U5G-Max      ║\n'
    printf '╠════════════════════════════════════════════════════╣\n'
    printf "${NC}"
    printf "  ${W}Profile:${NC}      %s\n" "${PROFILE_NAME:-Telekom DE}"
    printf "  ${W}Database:${NC}     %s\n" "$db_lbl"
    printf "  ${W}U5G-Max IP:${NC}   %b\n" "$u5g_ip"
    printf "  ${W}Cron:${NC}         %s\n" "$cron"
    printf "  ${W}Last run:${NC}     %s\n" "$last_run"
    printf "  ${W}Result:${NC}       %b\n" "$result"
    printf "  ${W}Signal/Band:${NC}  %b\n" "$SIGNAL_SUMMARY"
    printf "  ${W}Reboot:${NC}       %b\n" "$reboot_status"
    printf "${C}"
    printf '╠════════════════════════════════════════════════════╣\n'
    printf "${NC}"
}

print_menu() {
    printf "  ${W}1)${NC} Force band check & fix now\n"
    printf "  ${W}2)${NC} Show current band status\n"
    printf "  ${W}3)${NC} Switch band profile / Custom band builder\n"
    printf "  ${W}4)${NC} Show logs\n"
    printf "  ${W}5)${NC} Reinstall SSH key on U5G-Max\n"
    printf "  ${W}6)${NC} Schedule modem reboot (once / daily / weekly)\n"
    printf "  ${W}7)${NC} System diagnostics (DB, SSH, permissions)\n"
    printf "  ${W}8)${NC} Update scripts from GitHub\n"
    printf "  ${W}9)${NC} Uninstall\n"
    printf "  ${W}0)${NC} Exit\n"
    printf "${C}"
    printf '╚════════════════════════════════════════════════════╝\n'
    printf "${NC}"
}

# --- Actions ---
action_force_check() {
    printf "\n${Y}Running band check...${NC}\n\n"
    [ -f "$BAND_FIX" ] || die "band-fix.sh not found at $BAND_FIX"
    local _rc=0
    bash "$BAND_FIX" || _rc=$?
    if [ "$_rc" -eq 0 ]; then
        printf "\n${G}✓ Done.${NC}\n"
    elif [ "$_rc" -eq 2 ]; then
        printf "\n${Y}⚠ Modem offline or still initializing — retry shortly (see logs).${NC}\n"
    else
        printf "\n${R}✗ Check failed — see logs.${NC}\n"
    fi
    pause
}

action_band_status() {
    load_config
    local u5g_ip iccid current
    u5g_ip=$(get_ip)
    [ -n "$u5g_ip" ] || { printf "\n${R}U5G-Max not found in UniFi database.${NC}\n"; pause; return; }

    local -a ssh_opts=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS")

    printf "\n${Y}Querying U5G-Max (%s)...${NC}\n" "$u5g_ip"
    if ! ssh "${ssh_opts[@]}" "${SSH_USER}@${u5g_ip}" "exit 0" < /dev/null 2>/dev/null; then
        local _heal
        read_tty _heal "SSH connection failed — run self-heal via band-fix.sh? [Y/n]: "
        case "${_heal:-Y}" in
            [Yy]|"") bash "$BAND_FIX" || true ;;
            *) pause; return ;;
        esac
        load_config
        u5g_ip=$(get_ip)
        if ! ssh "${ssh_opts[@]}" "${SSH_USER}@${u5g_ip}" "exit 0" < /dev/null 2>/dev/null; then
            printf "${R}SSH still unreachable.${NC}\n"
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
    validate_iccid "$iccid" || { printf "${R}Could not read ICCID.${NC}\n"; pause; return; }

    current=$(printf '{"method":"get-radio-pref","params":{"iccid":"%s"}}\n' "$iccid" \
        | ssh "${ssh_opts[@]}" "${SSH_USER}@${u5g_ip}" "uiwwand-ctl" 2>/dev/null) || \
        { printf "${R}Could not read band config from modem.${NC}\n"; pause; return; }

    printf "\n${W}Profile:${NC} %s\n" "$PROFILE_NAME"
    printf "${W}ICCID:${NC}   %s\n\n" "$iccid"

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
        local _confirm
        read_tty _confirm "  Non-compliant bands detected. Apply '${PROFILE_NAME}' fix now? [Y/n]: "
        case "${_confirm:-Y}" in
            [Yy]|"") bash "$BAND_FIX" && printf "\n${G}✓ Fix applied.${NC}\n" || printf "\n${R}✗ Fix failed — see logs.${NC}\n" ;;
            *) printf "Skipped.\n" ;;
        esac
    fi
    pause
}

_write_profile_to_config() {
    ensure_tmp_dir
    local _tmp
    _tmp=$(mktemp "$TMP_DIR/.prof-XXXXXX")
    chmod 600 "$_tmp"
    grep -vE '^(PROFILE|PROFILE_NAME|REQUIRED_MODE|LTE_REQUIRED|NR5G_SA_REQUIRED|NR5G_NSA_REQUIRED|CUSTOM_LTE|CUSTOM_NR5G_SA|CUSTOM_NR5G_NSA)=' "$CONFIG" > "$_tmp" || true
    printf 'PROFILE=%s\n' "$(shell_quote "$PROFILE")" >> "$_tmp"
    if [ "$PROFILE" = "custom" ]; then
        printf 'CUSTOM_LTE=%s\n' "$(shell_quote "$CUSTOM_LTE")" >> "$_tmp"
        printf 'CUSTOM_NR5G_SA=%s\n' "$(shell_quote "$CUSTOM_NR5G_SA")" >> "$_tmp"
        printf 'CUSTOM_NR5G_NSA=%s\n' "$(shell_quote "$CUSTOM_NR5G_NSA")" >> "$_tmp"
    fi
    chmod 600 "$_tmp"
    mv "$_tmp" "$CONFIG"
    chmod 600 "$CONFIG"
}

action_switch_profile() {
    load_config
    printf "\n${Y}Switch band profile${NC}\n\n"
    printf "  ${W}1)${NC} Telekom DE (Recommended — Block n28)     — LTE B1/3/7/8/20/32, 5G n1/78\n"
    printf "  ${W}2)${NC} Telekom DE (Mid/High-Only)               — LTE B1/3/7/32,      5G n1/78\n"
    printf "  ${W}3)${NC} Telekom DE (4CA LTE-Only)                — LTE B1/3/7/8/20/32, 5G off (mode=lte)\n"
    printf "  ${W}4)${NC} Telekom DE (All Bands + 3G Lock)         — LTE B1/3/7/8/20/32, 5G n1/28/78\n"
    printf "  ${W}5)${NC} Custom (Interactive Band Builder)        — Pick your own LTE & 5G bands\n"
    printf "  ${W}0)${NC} Cancel\n"
    printf "\n  Current: ${W}%s${NC}\n\n" "$PROFILE_NAME"
    local _PCHOICE
    read_tty _PCHOICE "  Choose: "

    case "$_PCHOICE" in
        1) PROFILE="telekom";         resolve_band_profile ;;
        2) PROFILE="telekom_high";    resolve_band_profile ;;
        3) PROFILE="telekom_lte_4ca"; resolve_band_profile ;;
        4) PROFILE="telekom_all";     resolve_band_profile ;;
        5) prompt_custom_bands ;;
        0) return ;;
        *) printf "${R}Invalid choice.${NC}\n"; pause; return ;;
    esac

    _write_profile_to_config

    printf "\n${G}✓ Profile switched to: %s${NC}\n" "$PROFILE_NAME"
    printf "  Radio mode:     ${W}%s${NC}\n" "$REQUIRED_MODE"
    printf "  LTE bands:      ${W}%s${NC}\n" "$LTE_REQUIRED"
    printf "  NR5G SA bands:  ${W}%s${NC}\n" "${NR5G_SA_REQUIRED:-(none)}"
    printf "  NR5G NSA bands: ${W}%s${NC}\n" "${NR5G_NSA_REQUIRED:-(none)}"
    local _run
    read_tty _run "  Apply band fix now? [Y/n]: "
    case "${_run:-Y}" in
        [Yy]|"") action_force_check ;;
    esac
}

action_show_logs() {
    printf "\n${Y}Last 50 lines of %s:${NC}\n\n" "$LOG_FILE"
    if [ -f "$LOG_FILE" ]; then
        tail -n 50 "$LOG_FILE"
    else
        printf "(no log file yet)\n"
    fi
    printf "\n"
    local _follow
    read_tty _follow "Follow log live? [y/N]: "
    if [[ "$_follow" =~ ^[Yy]$ ]]; then
        printf "${Y}Press Ctrl+C to stop.${NC}\n\n"
        tail -f "$LOG_FILE"
    fi
}

action_reinstall_key() {
    load_config
    local u5g_ip ssh_user ssh_pass
    u5g_ip=$(db_get_u5g_ip 2>/dev/null) || u5g_ip=""
    validate_ip "$u5g_ip" || { printf "\n${R}U5G-Max not found in UniFi DB.${NC}\n"; pause; return; }

    printf "\n${Y}Reinstalling SSH key on U5G-Max (%s)...${NC}\n" "$u5g_ip"
    ssh_user=$(db_get_ssh_user 2>/dev/null) || ssh_user=""
    ssh_pass=$(db_get_ssh_pass 2>/dev/null) || ssh_pass=""
    [ -n "$ssh_user" ] && validate_ssh_user "$ssh_user" && SSH_USER="$ssh_user" && config_set_kv "SSH_USER" "$SSH_USER"
    [ -n "$ssh_pass" ] && SSH_PASS="$ssh_pass" && config_set_kv "SSH_PASS" "$SSH_PASS"
    [ -n "${SSH_PASS:-}" ] || { printf "${R}Could not read SSH password from UniFi DB.${NC}\n"; pause; return; }

    ensure_tmp_dir
    local _kh _pk_err=""
    _kh=$(mktemp "$TMP_DIR/.cli-kh-XXXXXX")
    if ! _keyscan_bg "$u5g_ip" "$_kh"; then
        rm -f "$_kh"
        printf "${R}Host key scan failed (modem offline?).${NC}\n"
        pause; return
    fi
    chmod 600 "$_kh"
    mv "$_kh" "$KNOWN_HOSTS"
    chmod 600 "$KNOWN_HOSTS"

    if modem_install_pubkey "$SSH_USER" "$u5g_ip" "$SSH_PASS" _pk_err; then
        printf "${G}✓ SSH key reinstalled successfully.${NC}\n"
        printf '%s\n' "$u5g_ip" | config_write_atomic "$LAST_IP_FILE"
    else
        printf "${R}✗ Failed${_pk_err:+ ($_pk_err)} — check connectivity and SSH credentials.${NC}\n"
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
        read_tty _sub "  Choose: "
        case "$_sub" in
            1)
                rm -f "$REBOOT_CRON_FILE"
                config_del_prefix "REBOOT_"
                printf "\n${G}✓ Scheduled reboot cancelled.${NC}\n"
                pause; return ;;
            2)
                _rsched="${REBOOT_SCHEDULE:-once}"
                _rdays="${REBOOT_DAYS:-}" ;;
            3)
                _rtime="$REBOOT_TIME" ;;
            0) return ;;
            *) printf "\n${R}Invalid choice.${NC}\n"; pause; return ;;
        esac
    fi

    if [ "${_sub:-}" != "2" ]; then
        printf "\n  Schedule type:\n"
        printf "  1) Once   — reboot one time, then remove schedule\n"
        printf "  2) Daily  — reboot every 24h at this time\n"
        printf "  3) Weekly — reboot on selected day(s) every week\n"
        printf "  0) Cancel\n\n"
        local _tchoice
        read_tty _tchoice "  Choose: "
        case "$_tchoice" in
            1) _rsched="once" ;;
            2) _rsched="daily" ;;
            3) _rsched="weekly" ;;
            0) return ;;
            *) printf "\n${R}Invalid choice.${NC}\n"; pause; return ;;
        esac
    fi

    if [ "$_rsched" = "weekly" ] && [ "${_sub:-}" != "2" ]; then
        printf "\n  Select day(s), comma-separated (e.g. 7 or 1,4):\n"
        printf "    1) Monday   2) Tuesday  3) Wednesday  4) Thursday\n"
        printf "    5) Friday   6) Saturday 7) Sunday\n\n"
        local _dinput
        read_tty _dinput "  Days: "
        if ! _rdays=$(_parse_weekdays "$_dinput"); then
            printf "\n${R}Invalid day selection (use numbers 1-7, comma-separated).${NC}\n"
            pause; return
        fi
    elif [ "$_rsched" != "weekly" ]; then
        _rdays=""
    fi

    if [ -z "$_rtime" ]; then
        printf "\n  Current system time: %s\n" "$(date '+%H:%M %Z')"
        read_tty _rtime "  Reboot time (HH:MM, $_tz): "
        case "$_rtime" in [0-9]:*) _rtime="0$_rtime" ;; esac
        if ! printf '%s' "$_rtime" | grep -qE '^([01][0-9]|2[0-3]):[0-5][0-9]$'; then
            printf "\n${R}Invalid time format (use HH:MM, e.g. 04:00).${NC}\n"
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
            "$_m" "$_h" "$_d" "$_mo" "$DATA_DIR" "$LOG_FILE" > "$REBOOT_CRON_FILE"
        printf "\n${G}✓ Reboot scheduled: %s %s (%s) — once${NC}\n" "$_lbl" "$_rtime" "$_tz"
    elif [ "$_rsched" = "weekly" ]; then
        printf 'SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n%s %s * * %s root %s/reboot-modem.sh >> %s 2>&1\n' \
            "$_m" "$_h" "$_rdays" "$DATA_DIR" "$LOG_FILE" > "$REBOOT_CRON_FILE"
        printf "\n${G}✓ Reboot scheduled: weekly %s %s (%s)${NC}\n" "$(_weekday_label "$_rdays")" "$_rtime" "$_tz"
    else
        printf 'SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n%s %s * * * root %s/reboot-modem.sh >> %s 2>&1\n' \
            "$_m" "$_h" "$DATA_DIR" "$LOG_FILE" > "$REBOOT_CRON_FILE"
        printf "\n${G}✓ Reboot scheduled: daily %s (%s)${NC}\n" "$_rtime" "$_tz"
    fi
    chmod 644 "$REBOOT_CRON_FILE"
    pause
}

action_diagnostics() {
    printf "\n${Y}=== System Diagnostics ===${NC}\n\n"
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
            printf "  SSH test:       ${G}✓ OK${NC}\n"
        else
            printf "  SSH test:       ${R}✗ failed${NC}\n"
        fi
    fi
    pause
}

action_update() {
    printf "\n${Y}Updating scripts from %s ...${NC}\n\n" "$REPO_RAW_BASE"
    if ! command -v curl >/dev/null 2>&1; then
        printf "${R}curl not available.${NC}\n"; pause; return
    fi

    local _ok=0 _fail=0 _f
    for _f in lib.sh band-fix.sh on-boot.sh reboot-modem.sh uninstall.sh u5gmax-telekom-bandfixer.sh; do
        if download_verified_script "${REPO_RAW_BASE}/${_f}" "${DATA_DIR}/${_f}" 755; then
            printf "  ${G}✓${NC} %s/%s\n" "$DATA_DIR" "$_f"
            _ok=$((_ok + 1))
        else
            printf "  ${R}✗${NC} %s/%s (download or syntax check failed)\n" "$DATA_DIR" "$_f"
            _fail=$((_fail + 1))
        fi
    done

    if [ "$_fail" -eq 0 ]; then
        cp "${DATA_DIR}/u5gmax-telekom-bandfixer.sh" "$CLI_DEST"
        chmod 755 "$CLI_DEST"
        printf "  ${G}✓${NC} %s\n" "$CLI_DEST"
        if [ -f "$CRON_FILE" ] && grep -qE "^5 \* \* \* \* root ${DATA_DIR}/band-fix\.sh" "$CRON_FILE" 2>/dev/null; then
            write_main_cron
            printf "  ${G}✓${NC} %s (migrated to every 5 min)\n" "$CRON_FILE"
        fi
        printf "\n${G}✓ All %d scripts updated successfully.${NC}\n" "$_ok"
        exit 0
    else
        printf "\n${Y}⚠ %d updated, %d failed — existing files were kept intact.${NC}\n" "$_ok" "$_fail"
        pause
    fi
}

action_uninstall() {
    printf "\n${R}${BOLD}WARNING: This will completely remove %s.${NC}\n" "$APP_NAME"
    printf "The U5G-Max will revert to default bands on its next reboot.\n\n"
    local _confirm
    read_tty _confirm "Type 'yes' to confirm: "
    [ "$_confirm" = "yes" ] || { printf "Cancelled.\n"; pause; return; }

    local _uninst="$DATA_DIR/uninstall.sh"
    if [ -f "$_uninst" ]; then
        bash "$_uninst"
        exit 0
    else
        printf "${R}uninstall.sh not found at %s${NC}\n" "$_uninst"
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
refresh_signal_summary
while true; do
    maybe_refresh_signal
    print_header
    print_menu
    read_tty CHOICE $'\n  Choose: '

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
        *) printf "\n${R}Invalid choice.${NC}\n"; sleep 1 ;;
    esac
done
