#!/usr/bin/env bash
# system_health.sh - collect host health metrics, log them, and exit with a
# monitoring-friendly status code (0 healthy, 1 warning, 2 critical).
set -euo pipefail

CPU_WARN=90
MEM_WARN=85
DISK_WARN=80
CRIT_MARGIN=10          # critical when a metric exceeds its threshold by this many points
LOG_FILE="./health_log.txt"
MAX_SIZE_KB=1024
KEEP=5
JSON=0

usage() {
  cat <<USAGE
Usage: ${0##*/} [options]

Collects CPU, memory, disk (all real filesystems), load average and the top 5
processes by memory. Appends a timestamped entry to the log file.

Options:
  --cpu N          CPU usage warning threshold, percent   (default: ${CPU_WARN})
  --mem N          Memory usage warning threshold, percent (default: ${MEM_WARN})
  --disk N         Disk usage warning threshold, percent   (default: ${DISK_WARN})
  --crit-margin N  Critical when a value exceeds its threshold by N points (default: ${CRIT_MARGIN})
  --log-file PATH  Log file location                       (default: ${LOG_FILE})
  --max-size KB    Rotate when the log exceeds this size   (default: ${MAX_SIZE_KB})
  --keep N         Number of rotated logs to keep          (default: ${KEEP})
  --json           Write/print JSON instead of plain text
  -h, --help       Show this help

Exit codes: 0 = healthy, 1 = warning, 2 = critical, 64 = bad usage.
USAGE
}

die_usage() { echo "error: $*" >&2; usage >&2; exit 64; }

is_int() { [[ ${1:-} =~ ^[0-9]+$ ]]; }

need_value() {
  [[ $# -ge 2 ]] || die_usage "$1 requires a value"
  is_int "$2" || die_usage "$1 expects a non-negative integer, got '$2'"
}

while [[ $# -gt 0 ]]; do
  case $1 in
    --cpu)         need_value "$@"; CPU_WARN=$2; shift 2 ;;
    --mem)         need_value "$@"; MEM_WARN=$2; shift 2 ;;
    --disk)        need_value "$@"; DISK_WARN=$2; shift 2 ;;
    --crit-margin) need_value "$@"; CRIT_MARGIN=$2; shift 2 ;;
    --max-size)    need_value "$@"; MAX_SIZE_KB=$2; shift 2 ;;
    --keep)        need_value "$@"; KEEP=$2; shift 2 ;;
    --log-file)    [[ $# -ge 2 ]] || die_usage "--log-file requires a value"; LOG_FILE=$2; shift 2 ;;
    --json)        JSON=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *)             die_usage "unknown option: $1" ;;
  esac
done

json_escape() {
  local s=${1//\\/\\\\}
  s=${s//\"/\\\"}
  printf '%s' "$s"
}

# CPU: two /proc/stat samples one second apart -> percent busy.
cpu_usage() {
  local _ u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2
  read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
  sleep 1
  read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat
  local idle1=$((i1 + w1)) idle2=$((i2 + w2))
  local tot1=$((u1 + n1 + s1 + i1 + w1 + q1 + sq1 + st1))
  local tot2=$((u2 + n2 + s2 + i2 + w2 + q2 + sq2 + st2))
  local dt=$((tot2 - tot1)) di=$((idle2 - idle1))
  if ((dt <= 0)); then echo 0; else echo $(((100 * (dt - di)) / dt)); fi
}

# Memory: used = total - MemAvailable (what the kernel says it can still hand out).
mem_usage() {
  local total avail
  total=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
  avail=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
  echo $(((100 * (total - avail)) / total))
}

TIMESTAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)
HOST=$(hostname)
CPU=$(cpu_usage)
MEM=$(mem_usage)
read -r LOAD1 LOAD5 LOAD15 _ < /proc/loadavg

STATUS=0
WARNINGS=()

# raise LEVEL MESSAGE - keep the worst status seen and remember the message.
raise() {
  local level=$1; shift
  ((level > STATUS)) && STATUS=$level
  WARNINGS+=("$*")
}

check() { # name value threshold
  local name=$1 value=$2 threshold=$3
  if ((value >= threshold + CRIT_MARGIN)); then
    raise 2 "[CRITICAL] ${name} at ${value}% (threshold ${threshold}%)"
  elif ((value > threshold)); then
    raise 1 "[WARNING] ${name} at ${value}% (threshold ${threshold}%)"
  fi
}

check "CPU usage" "$CPU" "$CPU_WARN"
check "Memory usage" "$MEM" "$MEM_WARN"

# Disks: every real filesystem; pseudo/ephemeral types are excluded.
DISK_MOUNTS=()
DISK_PCTS=()
while read -r mount pct; do
  pct=${pct%\%}
  DISK_MOUNTS+=("$mount")
  DISK_PCTS+=("$pct")
  check "Disk ${mount}" "$pct" "$DISK_WARN"
done < <(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null |
  awk 'NR>1 {print $6, $5}')

# Top 5 processes by memory (header skipped; command name only, no arguments).
TOP_PROCS=()
while read -r pid pmem comm; do
  TOP_PROCS+=("${pid}|${pmem}|${comm}")
done < <(ps -eo pid=,pmem=,comm= --sort=-pmem | head -n 5)

rotate_log() {
  [[ -f $LOG_FILE ]] || return 0
  local size_kb
  size_kb=$(($(wc -c <"$LOG_FILE") / 1024))
  ((size_kb >= MAX_SIZE_KB)) || return 0
  local i
  for ((i = KEEP - 1; i >= 1; i--)); do
    [[ -f ${LOG_FILE}.${i} ]] && mv -f "${LOG_FILE}.${i}" "${LOG_FILE}.$((i + 1))"
  done
  if ((KEEP >= 1)); then mv -f "$LOG_FILE" "${LOG_FILE}.1"; else : >"$LOG_FILE"; fi
  [[ -f ${LOG_FILE}.$((KEEP + 1)) ]] && rm -f "${LOG_FILE}.$((KEEP + 1))"
  return 0
}

render_text() {
  echo "=== ${TIMESTAMP} host=${HOST} status=${STATUS} ==="
  echo "cpu=${CPU}% mem=${MEM}% load=${LOAD1} ${LOAD5} ${LOAD15}"
  local i
  for i in "${!DISK_MOUNTS[@]}"; do echo "disk ${DISK_MOUNTS[$i]}=${DISK_PCTS[$i]}%"; done
  echo "top5 memory processes (pid %mem command):"
  local p
  for p in "${TOP_PROCS[@]}"; do echo "  ${p//|/ }"; done
  for p in "${WARNINGS[@]}"; do echo "$p"; done
}

render_json() {
  local i first=1 p
  printf '{"timestamp":"%s","host":"%s","status":%d,' "$TIMESTAMP" "$(json_escape "$HOST")" "$STATUS"
  printf '"cpu_percent":%d,"memory_percent":%d,"load_average":[%s,%s,%s],' "$CPU" "$MEM" "$LOAD1" "$LOAD5" "$LOAD15"
  printf '"disks":['
  for i in "${!DISK_MOUNTS[@]}"; do
    ((first)) || printf ','
    first=0
    printf '{"mount":"%s","used_percent":%d}' "$(json_escape "${DISK_MOUNTS[$i]}")" "${DISK_PCTS[$i]}"
  done
  printf '],"top_memory_processes":['
  first=1
  for p in "${TOP_PROCS[@]}"; do
    ((first)) || printf ','
    first=0
    IFS='|' read -r pid pmem comm <<<"$p"
    printf '{"pid":%d,"memory_percent":%s,"command":"%s"}' "$pid" "$pmem" "$(json_escape "$comm")"
  done
  printf '],"warnings":['
  first=1
  for p in "${WARNINGS[@]}"; do
    ((first)) || printf ','
    first=0
    printf '"%s"' "$(json_escape "$p")"
  done
  printf ']}\n'
}

mkdir -p "$(dirname "$LOG_FILE")"
rotate_log

if ((JSON)); then OUTPUT=$(render_json); else OUTPUT=$(render_text); fi
printf '%s\n' "$OUTPUT" >>"$LOG_FILE"
printf '%s\n' "$OUTPUT"

# Warnings also go to stderr so cron/monitoring can capture them separately.
for w in "${WARNINGS[@]}"; do echo "$w" >&2; done

exit "$STATUS"
