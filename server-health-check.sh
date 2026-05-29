#!/usr/bin/env bash
#
# server_health_check.sh - Linux server health snapshot
#
# Checks CPU, memory, disk, and network for common issues using only
# baseline tools available on CentOS 7/8/9, Rocky, Alma, RHEL.
#
# Exit codes:
#   0 = healthy
#   1 = warnings present
#   2 = critical issues present
#
# Dependencies: bash 4+, coreutils, procps-ng, iproute, iputils
#               (all present on minimal CentOS installs)

set -u

# ---------- Thresholds ----------
CPU_WARN=70
CPU_CRIT=85
MEM_WARN=75
MEM_CRIT=90
DISK_WARN=80
DISK_CRIT=90
LOAD_FACTOR_WARN=1.0   # load average / cores
LOAD_FACTOR_CRIT=2.0
TIMEWAIT_WARN=5000
TIMEWAIT_CRIT=10000
SWAP_WARN=25           # % swap used
SWAP_CRIT=50

# ---------- Colors ----------
if [[ -t 1 ]]; then
    C_RED=$'\e[31m'
    C_YEL=$'\e[33m'
    C_GRN=$'\e[32m'
    C_CYA=$'\e[36m'
    C_BLD=$'\e[1m'
    C_RST=$'\e[0m'
else
    C_RED='' C_YEL='' C_GRN='' C_CYA='' C_BLD='' C_RST=''
fi

# ---------- State tracking ----------
EXIT_STATUS=0
declare -a ISSUES=()

flag_warn() { ISSUES+=("WARN: $1"); (( EXIT_STATUS < 1 )) && EXIT_STATUS=1; }
flag_crit() { ISSUES+=("CRIT: $1"); EXIT_STATUS=2; }

section() {
    echo
    echo "${C_BLD}${C_CYA}=== $1 ===${C_RST}"
}

# Render a pipe-delimited table from stdin: align with `column -t`, replace
# status sentinels with colored text, and indent each line.
#
# Why sentinels: `column -t` counts ANSI escape sequences as visible width,
# which misaligns colored cells. We pass plain sentinels through alignment,
# then substitute color codes after - keeping `column -t`'s width math correct.
# Sentinels are used (not raw words like OK/up) so substitutions can't
# false-match real content in other columns.
#
# Args: indent (number of leading spaces, default 2)
render_table() {
    local indent="${1:-2}"
    local pad=""
    printf -v pad '%*s' "$indent" ''
    # Each sed substitution preserves the sentinel's visible width: the
    # visible replacement word plus N trailing spaces equals the sentinel's
    # character length. This keeps `column -t`'s alignment intact.
    #   JO_STATUS_OK_END       (16)  -> "OK"      (2) + 14 spaces
    #   JO_STATUS_WARNING_END  (21)  -> "WARNING" (7) + 14 spaces
    #   JO_STATUS_CRITICAL_END (22)  -> "CRITICAL"(8) + 14 spaces
    #   JO_STATE_UP_END        (15)  -> "up"      (2) + 13 spaces
    #   JO_STATE_DOWN_END      (17)  -> "down"    (4) + 13 spaces
    #   JO_STATE_UNKNOWN_END   (20)  -> "unknown" (7) + 13 spaces
    column -t -s '|' | sed \
        -e "s/JO_STATUS_OK_END/${C_GRN}OK${C_RST}              /g" \
        -e "s/JO_STATUS_WARNING_END/${C_YEL}WARNING${C_RST}              /g" \
        -e "s/JO_STATUS_CRITICAL_END/${C_RED}CRITICAL${C_RST}              /g" \
        -e "s/JO_STATE_UP_END/${C_GRN}up${C_RST}             /g" \
        -e "s/JO_STATE_DOWN_END/${C_YEL}down${C_RST}             /g" \
        -e "s/JO_STATE_UNKNOWN_END/${C_YEL}unknown${C_RST}             /g" \
        -e "s/^/${pad}/"
}

# Return the bare sentinel (no colors) for use inside table rows.
# Args: value warn crit
status_sentinel() {
    local val=$1 warn=$2 crit=$3
    if (( val >= crit )); then
        echo "JO_STATUS_CRITICAL_END"
    elif (( val >= warn )); then
        echo "JO_STATUS_WARNING_END"
    else
        echo "JO_STATUS_OK_END"
    fi
}

# Compare two integers and return colored status label.
# Args: value warn crit
status_label() {
    local val=$1 warn=$2 crit=$3
    if (( val >= crit )); then
        echo "${C_RED}CRITICAL${C_RST}"
    elif (( val >= warn )); then
        echo "${C_YEL}WARNING${C_RST}"
    else
        echo "${C_GRN}OK${C_RST}"
    fi
}

# ---------- Header ----------
echo "${C_BLD}Server Health Check${C_RST}  -  $(hostname)  -  $(date '+%Y-%m-%d %H:%M:%S %Z')"
echo "Uptime:$(uptime -p | sed 's/^up //;s/^/ /')"
echo "Kernel: $(uname -r)"

# ---------- CPU ----------
section "CPU"

CORES=$(nproc)

# Sample /proc/stat twice with 1s gap for accurate CPU usage.
read -r _ u1 n1 s1 i1 io1 irq1 sirq1 st1 _ < /proc/stat
sleep 1
read -r _ u2 n2 s2 i2 io2 irq2 sirq2 st2 _ < /proc/stat

# Default missing fields to 0 (older kernels may omit steal).
io1=${io1:-0}; irq1=${irq1:-0}; sirq1=${sirq1:-0}; st1=${st1:-0}
io2=${io2:-0}; irq2=${irq2:-0}; sirq2=${sirq2:-0}; st2=${st2:-0}

total1=$((u1 + n1 + s1 + i1 + io1 + irq1 + sirq1 + st1))
total2=$((u2 + n2 + s2 + i2 + io2 + irq2 + sirq2 + st2))
idle_d=$(( (i2 + io2) - (i1 + io1) ))
total_d=$(( total2 - total1 ))

if (( total_d > 0 )); then
    CPU_USED=$(( (100 * (total_d - idle_d)) / total_d ))
else
    CPU_USED=0
fi

# Load average. Use awk for float comparison against load factor thresholds.
read -r LOAD1 LOAD5 LOAD15 _ < /proc/loadavg

printf "  Cores:        %d\n" "$CORES"
printf "  CPU usage:    %d%%  [%s]\n" "$CPU_USED" "$(status_label "$CPU_USED" "$CPU_WARN" "$CPU_CRIT")"
printf "  Load avg:     %s  %s  %s  (1m / 5m / 15m)\n" "$LOAD1" "$LOAD5" "$LOAD15"

(( CPU_USED >= CPU_CRIT )) && flag_crit "CPU usage ${CPU_USED}% >= ${CPU_CRIT}%"
(( CPU_USED >= CPU_WARN && CPU_USED < CPU_CRIT )) && flag_warn "CPU usage ${CPU_USED}% >= ${CPU_WARN}%"

# Load factor check (load / cores) using awk.
LOAD_STATE=$(awk -v l="$LOAD1" -v c="$CORES" -v w="$LOAD_FACTOR_WARN" -v cr="$LOAD_FACTOR_CRIT" '
    BEGIN {
        f = l / c
        if (f >= cr) print "crit " f
        else if (f >= w) print "warn " f
        else print "ok " f
    }')
LOAD_RESULT=${LOAD_STATE%% *}
LOAD_VALUE=${LOAD_STATE#* }
case "$LOAD_RESULT" in
    crit) flag_crit "Load factor ${LOAD_VALUE} (load/cores) >= ${LOAD_FACTOR_CRIT}" ;;
    warn) flag_warn "Load factor ${LOAD_VALUE} (load/cores) >= ${LOAD_FACTOR_WARN}" ;;
esac

# Top 3 CPU consumers.
echo "  Top processes by CPU:"
# Use top -bn2 and parse the SECOND iteration: ps and top's first iteration
# report lifetime-average CPU%, which inflates short-lived processes (like the
# measurement command itself) to 100%. The second iteration shows real
# instantaneous CPU% measured over the delay between iterations.
{
    echo "PID|USER|CPU%|MEM%|COMMAND"
    top -bn2 -w 200 -o %CPU 2>/dev/null | awk '
        /^[[:space:]]*PID[[:space:]]+USER/ { header_count++; next }
        header_count == 2 && NF >= 12 && $1 ~ /^[0-9]+$/ {
            printf "%s|%s|%s|%s|%s\n", $1, $2, $9, $10, $12
            count++
            if (count >= 3) exit
        }
    '
} | render_table 4

# ---------- Memory ----------
section "MEMORY"

# Parse /proc/meminfo for accurate available-memory accounting (kernel >= 3.14).
declare -A MEM
while IFS=: read -r key val; do
    val=${val// /}
    val=${val%kB}
    MEM[$key]=$val
done < /proc/meminfo

MEM_TOTAL=${MEM[MemTotal]}
MEM_AVAIL=${MEM[MemAvailable]:-${MEM[MemFree]}}
MEM_USED=$(( MEM_TOTAL - MEM_AVAIL ))
MEM_PCT=$(( (100 * MEM_USED) / MEM_TOTAL ))

SWAP_TOTAL=${MEM[SwapTotal]:-0}
SWAP_FREE=${MEM[SwapFree]:-0}
if (( SWAP_TOTAL > 0 )); then
    SWAP_USED=$(( SWAP_TOTAL - SWAP_FREE ))
    SWAP_PCT=$(( (100 * SWAP_USED) / SWAP_TOTAL ))
else
    SWAP_USED=0
    SWAP_PCT=0
fi

# Human-readable kB -> MiB/GiB.
human_kb() {
    local kb=$1
    if (( kb >= 1048576 )); then
        awk -v k="$kb" 'BEGIN {printf "%.2f GiB", k/1048576}'
    else
        awk -v k="$kb" 'BEGIN {printf "%.0f MiB", k/1024}'
    fi
}

printf "  RAM total:    %s\n" "$(human_kb "$MEM_TOTAL")"
printf "  RAM used:     %s  (%d%%)  [%s]\n" "$(human_kb "$MEM_USED")" "$MEM_PCT" \
       "$(status_label "$MEM_PCT" "$MEM_WARN" "$MEM_CRIT")"
printf "  RAM avail:    %s\n" "$(human_kb "$MEM_AVAIL")"

(( MEM_PCT >= MEM_CRIT )) && flag_crit "Memory usage ${MEM_PCT}% >= ${MEM_CRIT}%"
(( MEM_PCT >= MEM_WARN && MEM_PCT < MEM_CRIT )) && flag_warn "Memory usage ${MEM_PCT}% >= ${MEM_WARN}%"

if (( SWAP_TOTAL > 0 )); then
    printf "  Swap total:   %s\n" "$(human_kb "$SWAP_TOTAL")"
    printf "  Swap used:    %s  (%d%%)  [%s]\n" "$(human_kb "$SWAP_USED")" "$SWAP_PCT" \
           "$(status_label "$SWAP_PCT" "$SWAP_WARN" "$SWAP_CRIT")"
    (( SWAP_PCT >= SWAP_CRIT )) && flag_crit "Swap usage ${SWAP_PCT}% >= ${SWAP_CRIT}%"
    (( SWAP_PCT >= SWAP_WARN && SWAP_PCT < SWAP_CRIT )) && flag_warn "Swap usage ${SWAP_PCT}% >= ${SWAP_WARN}%"
else
    printf "  Swap:         not configured\n"
fi

echo "  Top processes by RAM:"
# ps --sort=-pmem is safe here: %MEM is a stable ratio (RSS/total), not the
# lifetime-average pitfall that affects %CPU.
{
    echo "PID|USER|CPU%|MEM%|COMMAND"
    ps -eo pid,user,pcpu,pmem,comm --sort=-pmem --no-headers | head -3 | \
        awk '{printf "%s|%s|%s|%s|%s\n", $1, $2, $3, $4, $5}'
} | render_table 4

# ---------- Disk ----------
section "DISK"

# df -P for POSIX output (stable column positions). Local filesystems only.
# Exclude tmpfs/devtmpfs/squashfs/overlay which aren't real disk space.
# Side effect tracking (flag_warn/crit) happens in the loop; the rendered
# table is built after, since render_table consumes the whole stream.
DISK_ROWS=""
while read -r fs size used avail pct mount; do
    [[ "$fs" == "Filesystem" ]] && continue
    pct_num=${pct%\%}
    sentinel=$(status_sentinel "$pct_num" "$DISK_WARN" "$DISK_CRIT")
    DISK_ROWS+="${mount}|${size}|${pct}|${sentinel}"$'\n'

    (( pct_num >= DISK_CRIT )) && flag_crit "Disk ${mount} at ${pct} >= ${DISK_CRIT}%"
    (( pct_num >= DISK_WARN && pct_num < DISK_CRIT )) && flag_warn "Disk ${mount} at ${pct} >= ${DISK_WARN}%"
done < <(df -PH --local --exclude-type=tmpfs --exclude-type=devtmpfs \
                --exclude-type=squashfs --exclude-type=overlay 2>/dev/null)

{
    echo "MOUNT|SIZE|USE%|STATUS"
    printf '%s' "$DISK_ROWS"
} | render_table 2

# Inode exhaustion check - empty disk but no inodes is a real failure mode.
# Only report mounts above the warn threshold to reduce noise.
INODE_ROWS=""
while read -r fs inodes iused ifree pct mount; do
    [[ "$fs" == "Filesystem" ]] && continue
    [[ "$pct" == "-" ]] && continue  # some FS types don't report inodes
    pct_num=${pct%\%}
    if (( pct_num >= DISK_WARN )); then
        sentinel=$(status_sentinel "$pct_num" "$DISK_WARN" "$DISK_CRIT")
        INODE_ROWS+="${mount}|${pct}|${sentinel}"$'\n'
        (( pct_num >= DISK_CRIT )) && flag_crit "Inode usage ${mount} at ${pct}"
        (( pct_num >= DISK_WARN && pct_num < DISK_CRIT )) && flag_warn "Inode usage ${mount} at ${pct}"
    fi
done < <(df -PiH --local --exclude-type=tmpfs --exclude-type=devtmpfs \
                 --exclude-type=squashfs --exclude-type=overlay 2>/dev/null)

if [[ -n "$INODE_ROWS" ]]; then
    echo "  Inode usage (above warn threshold):"
    {
        echo "MOUNT|USE%|STATUS"
        printf '%s' "$INODE_ROWS"
    } | render_table 4
else
    echo "  Inode usage: all mounts below ${DISK_WARN}% threshold"
fi

# ---------- Network ----------
section "NETWORK"

# Interface state + error counters via /sys/class/net (more reliable than parsing ip).
# Two-pass: collect rows (with side-effect flagging), then render through
# render_table which handles alignment + colorization.
echo "  Interfaces:"
IFACE_ROWS=""
for iface_path in /sys/class/net/*; do
    iface=$(basename "$iface_path")
    [[ "$iface" == "lo" ]] && continue

    operstate=$(cat "$iface_path/operstate" 2>/dev/null || echo "unknown")
    rx_err=$(cat "$iface_path/statistics/rx_errors" 2>/dev/null || echo 0)
    tx_err=$(cat "$iface_path/statistics/tx_errors" 2>/dev/null || echo 0)
    rx_drop=$(cat "$iface_path/statistics/rx_dropped" 2>/dev/null || echo 0)
    tx_drop=$(cat "$iface_path/statistics/tx_dropped" 2>/dev/null || echo 0)

    if [[ "$operstate" != "up" ]] && [[ "$operstate" != "unknown" ]]; then
        # "unknown" is normal for some virtual/tunnel interfaces.
        flag_warn "Interface ${iface} state=${operstate}"
    fi
    if (( rx_err > 0 || tx_err > 0 )); then
        flag_warn "Interface ${iface} has errors (rx=${rx_err} tx=${tx_err})"
    fi

    # Map operstate to sentinel for colorization.
    case "$operstate" in
        up)      state_token="JO_STATE_UP_END" ;;
        down)    state_token="JO_STATE_DOWN_END" ;;
        unknown) state_token="JO_STATE_UNKNOWN_END" ;;
        *)       state_token="$operstate" ;;
    esac

    IFACE_ROWS+="${iface}|${state_token}|${rx_err}|${tx_err}|${rx_drop}|${tx_drop}"$'\n'
done

{
    echo "IFACE|STATE|RX_ERR|TX_ERR|RX_DROP|TX_DROP"
    printf '%s' "$IFACE_ROWS"
} | render_table 4

# Throughput sample over 1 second using /proc/net/dev.
echo "  Throughput (1s sample):"
declare -A RX1 TX1
while read -r line; do
    [[ "$line" =~ : ]] || continue
    iface=${line%%:*}
    iface=${iface// /}
    [[ "$iface" == "lo" ]] && continue
    stats=${line#*:}
    read -r rx _ _ _ _ _ _ _ tx _ <<< "$stats"
    RX1[$iface]=$rx
    TX1[$iface]=$tx
done < /proc/net/dev

sleep 1

{
    echo "IFACE|RX (kbit/s)|TX (kbit/s)"
    while read -r line; do
        [[ "$line" =~ : ]] || continue
        iface=${line%%:*}
        iface=${iface// /}
        [[ "$iface" == "lo" ]] && continue
        stats=${line#*:}
        read -r rx _ _ _ _ _ _ _ tx _ <<< "$stats"
        rx_d=$(( rx - ${RX1[$iface]:-0} ))
        tx_d=$(( tx - ${TX1[$iface]:-0} ))
        # Convert to kbit/s (bytes * 8 / 1000).
        rx_kbps=$(( rx_d * 8 / 1000 ))
        tx_kbps=$(( tx_d * 8 / 1000 ))
        echo "${iface}|${rx_kbps}|${tx_kbps}"
    done < /proc/net/dev
} | render_table 4

# Gateway connectivity.
GATEWAY=$(ip route show default 2>/dev/null | awk '/^default/ {print $3; exit}')
if [[ -n "$GATEWAY" ]]; then
    if ping -c 2 -W 2 -q "$GATEWAY" >/dev/null 2>&1; then
        printf "  Gateway %s:  ${C_GRN}reachable${C_RST}\n" "$GATEWAY"
    else
        printf "  Gateway %s:  ${C_RED}UNREACHABLE${C_RST}\n" "$GATEWAY"
        flag_crit "Default gateway ${GATEWAY} not responding to ping"
    fi
else
    printf "  Gateway:      ${C_YEL}no default route${C_RST}\n"
    flag_warn "No default route configured"
fi

# Connection state summary via ss -s.
if command -v ss >/dev/null 2>&1; then
    SS_OUT=$(ss -s 2>/dev/null)
    # "TCP:   N (estab M, closed K, orphaned ..., timewait T)"
    TOTAL_TCP=$(echo "$SS_OUT" | awk '/^TCP:/ {print $2}')
    TIMEWAIT=$(echo "$SS_OUT" | grep -oP 'timewait \K[0-9]+' || echo 0)
    TIMEWAIT=${TIMEWAIT:-0}
    printf "  TCP connections: total=%s  time_wait=%s  [%s]\n" \
           "${TOTAL_TCP:-?}" "$TIMEWAIT" \
           "$(status_label "$TIMEWAIT" "$TIMEWAIT_WARN" "$TIMEWAIT_CRIT")"

    (( TIMEWAIT >= TIMEWAIT_CRIT )) && flag_crit "TIME_WAIT connections ${TIMEWAIT} >= ${TIMEWAIT_CRIT}"
    (( TIMEWAIT >= TIMEWAIT_WARN && TIMEWAIT < TIMEWAIT_CRIT )) && \
        flag_warn "TIME_WAIT connections ${TIMEWAIT} >= ${TIMEWAIT_WARN}"
fi

# ---------- Summary ----------
section "SUMMARY"

if (( ${#ISSUES[@]} == 0 )); then
    echo "  ${C_GRN}All checks passed.${C_RST}"
else
    for issue in "${ISSUES[@]}"; do
        if [[ "$issue" == CRIT:* ]]; then
            echo "  ${C_RED}${issue}${C_RST}"
        else
            echo "  ${C_YEL}${issue}${C_RST}"
        fi
    done
fi
echo

exit $EXIT_STATUS