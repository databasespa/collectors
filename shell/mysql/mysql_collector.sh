#!/usr/bin/env bash

if [ -z "${__collector_lib_only:-}" ]; then
  set -euo pipefail
  umask 077
fi

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

DEFAULT_INTERVAL="1m"
DEFAULT_IGNORE_USERS="root,rdsadmin,rdsrepladmin,cloudsqladmin,mysql.sys,mysql.session,mysql.infoschema"
DEFAULT_USER_LIMIT=50
SAMPLE_FAIL_LIMIT=5

if [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_RESET=$'\033[0m'
  C_CYAN=$'\033[36m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_RED=$'\033[31m'
  C_MAGENTA=$'\033[35m'
else
  C_BOLD=""; C_DIM=""; C_RESET=""
  C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_MAGENTA=""
fi
RULE=$'━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'

MODE=""
INTERVAL_RAW=""
DURATION_RAW=""
OUTPUT_ROOT=""
SESSION_CREATED_ROOTS=""
OUTPUT_DIR=""
IGNORE_USERS_CSV=""
ATTACH_PID=""
CLEANUP_SELF_CRED=0
REDACT=0

CONN_DEFAULTS_FILE=""
CONN_LOGIN_PATH=""
CONN_HOST=""
CONN_PORT=""
CONN_SOCKET=""
CONN_USER=""
CONN_SSL_MODE=""
CONN_SSL_CA=""
CONN_SSL_CERT=""
CONN_SSL_KEY=""

SERVER_VERSION=""
HOSTNAME_S=""
SYS_SCHEMA_OK=""
PERF_SCHEMA_ON=""
VERSION_COMMENT=""
MAJOR=""
MINOR=""
PATCH=""

MC_VERSION="2026.1.0"
MC_KIND="mysql"

MC_NO_MORE_QUERIES=0

INTERVAL_MIN_SEC="${INTERVAL_MIN_SEC:-20}"
INTERVAL_MAX_SEC="${INTERVAL_MAX_SEC:-600}"
INTERVAL_WARN_ABOVE_SEC="${INTERVAL_WARN_ABOVE_SEC:-600}"
INTERVAL_WARN_BELOW_SEC="${INTERVAL_WARN_BELOW_SEC:-20}"

_mc_validate_interval_bounds() {
  local n v d
  for n in INTERVAL_MIN_SEC:20 INTERVAL_MAX_SEC:600 \
           INTERVAL_WARN_ABOVE_SEC:600 INTERVAL_WARN_BELOW_SEC:20; do
    d="${n##*:}"; n="${n%%:*}"
    v="${!n}"
    case "$v" in
      ''|*[!0-9]*)
        echo "${0##*/}: ignoring non-numeric $n='$v' (using $d)" >&2
        printf -v "$n" '%s' "$d"
        ;;
    esac
  done
}
_mc_validate_interval_bounds

parse_interval() {
  local input="${1:-}"
  if [ -z "$input" ]; then
    echo "parse_interval: empty input" >&2
    return 1
  fi
  local num suffix
  if [[ "$input" =~ ^([0-9]+)([smh]?)$ ]]; then
    num="${BASH_REMATCH[1]}"
    num="${num#"${num%%[!0]*}"}"; num="${num:-0}"
    suffix="${BASH_REMATCH[2]}"
  else
    echo "parse_interval: invalid input: $input" >&2
    return 1
  fi
  case "$suffix" in
    "" | s) ;;
    m)      num=$((num * 60)) ;;
    h)      num=$((num * 3600)) ;;
  esac
  if [ "$num" -lt "$INTERVAL_MIN_SEC" ]; then
    echo "parse_interval: interval must be >= ${INTERVAL_MIN_SEC}s (got '$input')" >&2
    return 1
  fi
  if [ "$num" -gt "$INTERVAL_MAX_SEC" ]; then
    echo "parse_interval: interval must be <= ${INTERVAL_MAX_SEC}s / 10m (got '$input')" >&2
    return 1
  fi
  if [ "$num" -lt "$INTERVAL_WARN_BELOW_SEC" ]; then
    echo "parse_interval: warning — interval=${num}s is below the ${INTERVAL_WARN_BELOW_SEC}s comfort floor. Each sample issues a few mysql round-trips; at tight intervals the collector itself can be a meaningful fraction of the per-sample budget. Use ≥${INTERVAL_WARN_BELOW_SEC}s in production." >&2
  fi
  if [ "$num" -gt "$INTERVAL_WARN_ABOVE_SEC" ]; then
    echo "parse_interval: warning — interval=${num}s is above the ${INTERVAL_WARN_ABOVE_SEC}s comfort ceiling. Coarse intervals miss short-lived spikes (stall events, lock waits) and make rate charts grainy. Use ≤${INTERVAL_WARN_ABOVE_SEC}s for general perf analysis." >&2
  fi
  echo "$num"
}

parse_duration() {
  local input="${1:-}"
  if [ -z "$input" ]; then
    echo "0"
    return 0
  fi
  local num suffix
  if [[ "$input" =~ ^([0-9]+)([smh]?)$ ]]; then
    num="${BASH_REMATCH[1]}"
    num="${num#"${num%%[!0]*}"}"; num="${num:-0}"
    suffix="${BASH_REMATCH[2]}"
  else
    echo "parse_duration: invalid input: $input" >&2
    return 1
  fi
  local max_sec=2592000
  if [ "${#num}" -gt 10 ]; then
    num="$max_sec"
  else
    case "$suffix" in
      "" | s) ;;
      m)      num=$((num * 60)) ;;
      h)      num=$((num * 3600)) ;;
    esac
  fi
  [ "$num" -gt "$max_sec" ] && num="$max_sec"
  echo "$num"
}

parse_version() {
  local input="${1:-}"
  if [ -z "$input" ]; then
    echo "parse_version: empty input" >&2
    return 1
  fi
  if [[ "$input" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
    echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
  else
    echo "parse_version: cannot parse: $input" >&2
    return 1
  fi
}

version_lt() {
  local a="$1" b="$2"
  local aM aMi aP bM bMi bP
  read -r aM aMi aP <<< "$(parse_version "$a")"
  read -r bM bMi bP <<< "$(parse_version "$b")"
  if [ "$aM" -lt "$bM" ]; then return 0; fi
  if [ "$aM" -gt "$bM" ]; then return 1; fi
  if [ "$aMi" -lt "$bMi" ]; then return 0; fi
  if [ "$aMi" -gt "$bMi" ]; then return 1; fi
  [ "$aP" -lt "$bP" ]
}

validate_username() {
  local u="${1:-}"
  if [ -z "$u" ]; then return 1; fi
  [[ "$u" =~ ^[A-Za-z0-9_.@-]+$ ]]
}

validate_conn_type() {
  case "${1:-}" in
    tcp | socket) return 0 ;;
    *)            return 1 ;;
  esac
}

validate_bool() {
  case "${1:-}" in
    true | false) return 0 ;;
    *)            return 1 ;;
  esac
}

parse_ignore_users() {
  local csv="${1:-}"
  if [ -z "$csv" ]; then return 0; fi
  local -a parts
  IFS=',' read -ra parts <<< "$csv"
  local entry
  for entry in "${parts[@]}"; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    [ -z "$entry" ] && continue
    if ! validate_username "$entry"; then
      echo "parse_ignore_users: invalid username: $entry" >&2
      return 1
    fi
    echo "$entry"
  done
}

collector_pid() {
  local pid="${1:-}" uid cmd=""
  [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  uid="$(ps -o uid= -p "$pid" 2>/dev/null | tr -d ' ')" || uid=""
  [ -z "$uid" ] || [ "$uid" = "$EUID" ] || return 1
  if [ -r "/proc/$pid/cmdline" ]; then
    cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)" || cmd=""
  else
    cmd="$(ps -ww -o command= -p "$pid" 2>/dev/null)" || cmd=""
  fi
  [ -z "$cmd" ] || [[ "$cmd" == *"$(basename "$SCRIPT_PATH")"* ]] \
    || [[ "$cmd" == *"${MC_KIND}_collector"* ]] \
    || { [ "${2:-}" = any ] && [[ "$cmd" == *mysql_collector* || "$cmd" == *mariadb_collector* ]]; }
}

acquire_pidfile() {
  local pidfile="$1"
  local dir
  dir="$(dirname "$pidfile")"
  mkdir -p "$dir"
  local lock="$dir/.${MC_KIND}_collector_pidfile.lock" waited=0
  until mkdir "$lock" 2>/dev/null; do
    if [ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
      rmdir "$lock" 2>/dev/null || true
      continue
    fi
    waited=$((waited + 1))
    if [ "$waited" -ge 100 ]; then
      echo "${MC_KIND}_collector: another run is starting in $dir; try again" >&2
      return 1
    fi
    sleep 0.05
  done
  if ! _acquire_pidfile_locked "$pidfile" "$dir"; then
    rmdir "$lock" 2>/dev/null || true
    return 1
  fi
  rmdir "$lock" 2>/dev/null || true
  return 0
}

_acquire_pidfile_locked() {
  local pidfile="$1" dir="$2"

  if [ -f "$pidfile" ]; then
    local existing
    existing="$(cat "$pidfile" 2>/dev/null || true)"
    if [ -n "$existing" ] && collector_pid "$existing"; then
      echo "mysql_collector: another run is already running (pid $existing)" >&2
      return 1
    fi
  fi

  local kind_prefix
  case "$pidfile" in
    *_time_series_*) kind_prefix="mysql_collector_time_series_" ;;
    *_pair_*)        kind_prefix="mysql_collector_pair_" ;;
    *)               kind_prefix="mysql_collector_" ;;
  esac
  local f other_pid
  for f in "$dir"/"$kind_prefix"*.pid; do
    [ -f "$f" ] || continue
    [ "$f" = "$pidfile" ] && continue
    other_pid="$(cat "$f" 2>/dev/null || true)"
    if [ -n "$other_pid" ] && collector_pid "$other_pid"; then
      echo "mysql_collector: another run is already running (pid $other_pid)" >&2
      return 1
    fi
    rm -f "$f"
  done

  echo "$$" > "$pidfile"
}

release_pidfile() {
  local pidfile="${1:-}"
  [ -z "$pidfile" ] && return 0
  [ -f "$pidfile" ] && rm -f "$pidfile"
  return 0
}

parse_capability_row() {
  local line="$1"
  IFS=$'\t' read -r SERVER_VERSION HOSTNAME_S SYS_SCHEMA_OK PERF_SCHEMA_ON VERSION_COMMENT <<< "$line"
  local mmp
  mmp="$(parse_version "$SERVER_VERSION")" || return 1
  read -r MAJOR MINOR PATCH <<< "$mmp"
  HOSTNAME_FILE="$(derive_hostname_file)"
}

sanitize_host() {
  echo "$1" | tr 'A-Z' 'a-z' \
            | sed 's/[^a-z0-9-]/-/g; s/--*/-/g; s/^-//; s/-$//'
}

derive_hostname_file() {
  local raw="${CONN_HOST:-}"
  case "$raw" in
    ""|"127.0.0.1"|"localhost"|"::1") raw="${HOSTNAME_S:-mysql}" ;;
  esac
  if [ "$REDACT" = "1" ]; then
    redact_host "$raw"
    return 0
  fi
  sanitize_host "$raw"
}

redact_host() {
  local h="$1" sum=""
  case "$h" in
    "" | 127.0.0.1 | localhost | ::1) printf '%s' "$h"; return 0 ;;
  esac
  if command -v shasum >/dev/null 2>&1; then
    sum=$(printf '%s' "$h" | shasum -a 256) || sum=""
  elif command -v sha256sum >/dev/null 2>&1; then
    sum=$(printf '%s' "$h" | sha256sum) || sum=""
  fi
  if [ -n "$sum" ]; then
    printf 'host-%s' "${sum:0:12}"
  else
    printf 'host-redacted'
  fi
}

redact_variable_hosts() {
  local name val h="${HOSTNAME_S:-}" h_red=""
  [ -n "$h" ] && h_red=$(redact_host "$h")
  while IFS=$'\t' read -r name val || [ -n "$name" ]; do
    case "$name" in
      hostname | report_host) [ -n "$val" ] && val=$(redact_host "$val") ;;
      *) [ -n "$h" ] && val="${val//"$h"/$h_red}" ;;
    esac
    printf '%s\t%s\n' "$name" "$val"
  done
}

HOSTNAME_FILE=""

STATE_FILE=""
STATE_SCHEMA_VERSION=1

STATE_KEYS=(
  version session_id host_used
  ts_completed_at
  one_time_completed_at one_time_size_bytes
  one_time_mode one_time_pair_duration_sec
  one_time_first_snap_at one_time_second_snap_at
  one_time_pair_pid one_time_pair_pidfile
  one_time_pair_restart_warning
  security_completed_at security_size_bytes
  security_ok_count security_failed_count
  schema_audit_completed_at schema_audit_size_bytes
  schema_audit_timeout_sec schema_audit_ok_count schema_audit_timeout_count
  schema_audit_failed_checks schema_audit_psoff_count
  last_bundle
  conn_host conn_port conn_user conn_ssl_mode conn_ssl_ca conn_socket
  redact
)
STATE_VERSION=""
STATE_SESSION_ID=""
STATE_HOST_USED=""
STATE_TS_COMPLETED_AT=""
STATE_ONE_TIME_COMPLETED_AT=""
STATE_ONE_TIME_SIZE_BYTES=""
STATE_SECURITY_COMPLETED_AT=""
STATE_SECURITY_SIZE_BYTES=""
STATE_SECURITY_OK_COUNT=""
STATE_SECURITY_FAILED_COUNT=""
STATE_SCHEMA_AUDIT_COMPLETED_AT=""
STATE_SCHEMA_AUDIT_SIZE_BYTES=""
STATE_SCHEMA_AUDIT_TIMEOUT_SEC=""
STATE_SCHEMA_AUDIT_OK_COUNT=""
STATE_SCHEMA_AUDIT_TIMEOUT_COUNT=""
STATE_SCHEMA_AUDIT_FAILED_CHECKS=""
STATE_SCHEMA_AUDIT_PSOFF_COUNT=""
STATE_LAST_BUNDLE=""
STATE_ONE_TIME_MODE=""
STATE_ONE_TIME_PAIR_DURATION_SEC=""
STATE_ONE_TIME_FIRST_SNAP_AT=""
STATE_ONE_TIME_SECOND_SNAP_AT=""
STATE_ONE_TIME_PAIR_PID=""
STATE_ONE_TIME_PAIR_PIDFILE=""
STATE_ONE_TIME_PAIR_RESTART_WARNING=""
STATE_CONN_HOST=""
STATE_CONN_PORT=""
STATE_CONN_USER=""
STATE_CONN_SSL_MODE=""
STATE_CONN_SSL_CA=""
STATE_CONN_SOCKET=""
STATE_REDACT=""

_state_is_numeric_key() {
  case "$1" in
    version|one_time_size_bytes|security_size_bytes) return 0 ;;
    schema_audit_size_bytes|schema_audit_timeout_sec) return 0 ;;
    schema_audit_ok_count|schema_audit_timeout_count) return 0 ;;
    one_time_pair_duration_sec|one_time_pair_pid|one_time_pair_restart_warning) return 0 ;;
    *) return 1 ;;
  esac
}

_state_varname() {
  local k="$1"
  k="$(printf 'STATE_%s' "$k" | tr 'a-z' 'A-Z')"
  printf '%s' "$k"
}

state_path() {
  echo "${1%/}/.collector_state.json"
}

_state_json_value() {
  local key="$1" val="$2"
  if [ -z "$val" ]; then
    printf 'null'
    return
  fi
  if _state_is_numeric_key "$key" && printf '%s' "$val" | grep -Eq '^-?[0-9]+$'; then
    printf '%s' "$val"
    return
  fi
  local esc="$val"
  esc="${esc//\\/\\\\}"
  esc="${esc//\"/\\\"}"
  esc="$(printf '%s' "$esc" | tr '\n' ' ' | tr '\t' ' ')"
  printf '"%s"' "$esc"
}

# shellcheck disable=SC1083
_state_flush() {
  [ -n "$STATE_FILE" ] || return 1
  local tmp="${STATE_FILE}.tmp.$$.$RANDOM" k var val first=1
  {
    echo "{"
    for k in "${STATE_KEYS[@]}"; do
      var="$(_state_varname "$k")"
      eval val=\"\${$var}\"
      if [ "$first" = "1" ]; then first=0; else echo ","; fi
      printf '  "%s": ' "$k"
      _state_json_value "$k" "$val"
    done
    echo ""
    echo "}"
  } > "$tmp" && mv "$tmp" "$STATE_FILE"
}

_state_load() {
  [ -n "$STATE_FILE" ] && [ -f "$STATE_FILE" ] || return 1
  local line k raw
  while IFS= read -r line; do
    case "$line" in
      *'"'*'"'*:*)
        k="${line#*\"}"; k="${k%%\"*}"
        raw="${line#*:}"
        raw="${raw#"${raw%%[![:space:]]*}"}"
        raw="${raw%,}"
        raw="${raw%"${raw##*[![:space:]]}"}"
        case "$raw" in
          null) raw="" ;;
          \"*\")
            raw="${raw#\"}"
            raw="${raw%\"}"
            raw="${raw//\\\"/\"}"
            raw="${raw//\\\\/\\}"
            ;;
        esac
        case " ${STATE_KEYS[*]} " in
          *" $k "*)
            local var
            var="$(_state_varname "$k")"
            eval "$var=\$raw"
            ;;
        esac
        ;;
    esac
  done < "$STATE_FILE"
}

# shellcheck disable=SC2034
state_init() {
  local dir="$1"
  [ -z "$dir" ] && return 1
  STATE_FILE="$(state_path "$dir")"
  if [ -f "$STATE_FILE" ]; then
    _state_load
  else
    STATE_VERSION="$STATE_SCHEMA_VERSION"
    STATE_SESSION_ID="$(timestamp)"
    STATE_HOST_USED="${HOSTNAME_FILE:-}"
    STATE_TS_COMPLETED_AT=""
    STATE_ONE_TIME_COMPLETED_AT=""
    STATE_ONE_TIME_SIZE_BYTES="0"
    STATE_ONE_TIME_MODE=""
    STATE_ONE_TIME_PAIR_DURATION_SEC=""
    STATE_ONE_TIME_FIRST_SNAP_AT=""
    STATE_ONE_TIME_SECOND_SNAP_AT=""
    STATE_ONE_TIME_PAIR_PID=""
    STATE_ONE_TIME_PAIR_PIDFILE=""
    STATE_ONE_TIME_PAIR_RESTART_WARNING=""
    STATE_SECURITY_COMPLETED_AT=""
    STATE_SECURITY_SIZE_BYTES="0"
    STATE_SECURITY_OK_COUNT=""
    STATE_SECURITY_FAILED_COUNT=""
    STATE_SCHEMA_AUDIT_COMPLETED_AT=""
    STATE_SCHEMA_AUDIT_SIZE_BYTES="0"
    STATE_SCHEMA_AUDIT_TIMEOUT_SEC=""
    STATE_SCHEMA_AUDIT_OK_COUNT=""
    STATE_SCHEMA_AUDIT_TIMEOUT_COUNT=""
    STATE_SCHEMA_AUDIT_FAILED_CHECKS=""
    STATE_SCHEMA_AUDIT_PSOFF_COUNT=""
    STATE_LAST_BUNDLE=""
    STATE_CONN_HOST=""
    STATE_CONN_PORT=""
    STATE_CONN_USER=""
    STATE_CONN_SSL_MODE=""
    STATE_CONN_SSL_CA=""
    STATE_CONN_SOCKET=""
    STATE_REDACT=""
    local locked=0 rc=0
    _state_lock "$STATE_FILE" && locked=1
    if [ -f "$STATE_FILE" ]; then _state_load || rc=$?; else _state_flush || rc=$?; fi
    [ "$locked" = 1 ] && _state_unlock "$STATE_FILE"
    return "$rc"
  fi
}

state_set() {
  [ -n "$STATE_FILE" ] || return 0
  local locked=0 rc=0
  _state_lock "$STATE_FILE" && locked=1
  _state_load 2>/dev/null || true
  local pair k v var
  for pair in "$@"; do
    k="${pair%%=*}"
    v="${pair#*=}"
    case " ${STATE_KEYS[*]} " in
      *" $k "*)
        var="$(_state_varname "$k")"
        eval "$var=\$v"
        ;;
    esac
  done
  _state_flush || rc=$?
  [ "$locked" = 1 ] && _state_unlock "$STATE_FILE"
  return "$rc"
}

_state_lock() {
  local d="$1.lock" end=$(( SECONDS + 5 )) n=0
  [ -d "$(dirname "$1")" ] || return 1
  while :; do
    mkdir "$d" 2>/dev/null && return 0
    if [ $(( n++ % 20 )) -eq 0 ] && [ -n "$(find "$d" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
      rmdir "$d" 2>/dev/null || true
      continue
    fi
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 0.05
  done
}
_state_unlock() { rmdir "$1.lock" 2>/dev/null || true; }

state_get() {
  local var
  var="$(_state_varname "$1")"
  printf '%s' "${!var:-}"
}

resolve_connection_type() {
  if [ -n "${CONN_SOCKET:-}" ]; then
    echo "socket"
  else
    echo "tcp"
  fi
}

detect_dbaas_endpoint() {
  local host="${1:-}"
  case "$host" in
    *.rds.amazonaws.com)        echo "rds" ;;
    *.cloudsql.googleapis.com)  echo "cloudsql" ;;
    *.aliyuncs.com)             echo "aliyun" ;;
    *)                          echo "" ;;
  esac
}

build_mysql_args() {
  if [ -n "${CONN_DEFAULTS_FILE:-}" ]; then
    echo "--defaults-file=$CONN_DEFAULTS_FILE"
    [ -n "${CONN_USER:-}" ] && echo "--user=$CONN_USER"
    return 0
  fi
  if [ -n "${CONN_LOGIN_PATH:-}" ]; then
    echo "--login-path=$CONN_LOGIN_PATH"
    return 0
  fi
  if [ -n "${CONN_SOCKET:-}" ]; then
    echo "--socket=$CONN_SOCKET"
  else
    [ -n "${CONN_HOST:-}" ] && echo "--host=$CONN_HOST"
    [ -n "${CONN_PORT:-}" ] && echo "--port=$CONN_PORT"
  fi
  [ -n "${CONN_USER:-}" ]      && echo "--user=$CONN_USER"
  [ -n "${CONN_SSL_MODE:-}" ]  && echo "--ssl-mode=$CONN_SSL_MODE"
  [ -n "${CONN_SSL_CA:-}" ]    && echo "--ssl-ca=$CONN_SSL_CA"
  [ -n "${CONN_SSL_CERT:-}" ]  && echo "--ssl-cert=$CONN_SSL_CERT"
  [ -n "${CONN_SSL_KEY:-}" ]   && echo "--ssl-key=$CONN_SSL_KEY"
  return 0
}

resolve_auth() {
  if [ -n "${CONN_DEFAULTS_FILE:-}" ]; then
    echo "defaults-file"; return 0
  fi
  if [ -n "${CONN_LOGIN_PATH:-}" ]; then
    echo "login-path"; return 0
  fi
  if [ -f "./.my.cnf" ]; then
    echo "local-cnf"; return 0
  fi
  if [ -n "${CONN_HOST:-}" ] || [ -n "${CONN_SOCKET:-}" ]; then
    echo "flags"; return 0
  fi
  echo "wizard"
}

print_help() {
  local B="" D="" C="" G="" Y="" N=""
  if [ -z "${NO_COLOR:-}" ] && [ -t 1 ]; then
    B=$'\033[1m'; D=$'\033[2m'; N=$'\033[0m'
    C=$'\033[36m'; G=$'\033[32m'; Y=$'\033[33m'
  fi
  cat <<EOF
${C}╔══════════════════════════════════════════════════════════════════════════╗
║  ${B}MySQL Metrics Collector${N}${C}                                                 ║
║  ${D}A safe, read-only audit collector for MySQL 8.0+ & Percona Server${N}${C}       ║
╚══════════════════════════════════════════════════════════════════════════╝${N}

${B}WHAT IT DOES${N}
  Connects to a MySQL server, reads diagnostic data (no writes, no DDL),
  and packages everything into a single ${G}.tar.gz${N} you can ship for
  review. Works on stock MySQL and on ${B}Percona Server for MySQL${N}
  (a drop-in replacement — same version scheme, wire protocol, and
  system schemas; the report notes the flavor from @@version_comment).

  Two CLI modes — pick interactively from the menu, or skip the menu with
  ${G}--mode=${N}:

  ${C}┌──────────────┬───────────────────────────────────────────────────────┐
  │ ${B}oneshot${N}      ${C}│ ${N}Status, variables, perf checks, InnoDB engine status. ${C}│
  │              │ ${D}Security and schema audits are separate menu actions${N}  ${C}│
  │              │ ${D}([3], [4]) so they don't run unattended.${N}              ${C}│
  ├──────────────┼───────────────────────────────────────────────────────┤
  │ ${B}timeseries${N}   ${C}│ ${N}Same snapshot ${B}+${N} periodic ${G}SHOW GLOBAL STATUS${N} sampling. ${C}│
  │              │ ${D}Runs in the background; quit anytime, sampler keeps${N}   ${C}│
  │              │ ${D}going. Re-launch from the same dir to attach back.${N}    ${C}│
  └──────────────┴───────────────────────────────────────────────────────┘${N}

  Interactive ${B}[2] One-time health check${N} additionally offers two sub-modes:

  ${C}┌──────────────┬───────────────────────────────────────────────────────┐
  │ ${B}[a] single${N}   ${C}│ ${N}Same as ${G}--mode=oneshot${N}: snapshot now, counters        ${C}│
  │              │ ${D}averaged over server uptime.${N}                          ${C}│
  ├──────────────┼───────────────────────────────────────────────────────┤
  │ ${B}[b] pair${N}     ${C}│ ${N}Snap 1 now + snap 2 after a wait (default 24h, ≥1h).  ${C}│
  │ ${D}(default)${N}    ${C}│ ${D}Rate-based cards reflect the snap1→snap2 delta — much${N} ${C}│
  │              │ ${D}more accurate than uptime-averaging on long-uptime${N}    ${C}│
  │              │ ${D}hosts. Quit anytime; the bg process finalizes the${N}     ${C}│
  │              │ ${D}bundle automatically when the wait elapses.${N}           ${C}│
  └──────────────┴───────────────────────────────────────────────────────┘${N}

  The bundle is ${B}finalized when you stop the sampler${N} (menu option ${G}[8]${N}
  ${D}End collector and finalize${N}, or ${G}kill -TERM <pid>${N}). Files are renamed,
  the NDJSON is gzipped, and the bundle appears in the output directory.
  Pair-mode bundles ship ${G}snap1/${N} + ${G}snap2/${N} subdirs inside the tar.gz.

${B}QUICK START${N} — pick the path that matches your setup:

  ${G}# 1. Interactive (recommended for first-time use)${N}
  ${B}./mysql_collector.sh${N}
  ${D}Walks you through connection, target check, and menu.${N}

  ${G}# 2. Local server, defaults file with creds${N}
  ${B}./mysql_collector.sh --defaults-file=~/.my.cnf --mode=oneshot${N}

  ${G}# 3. Remote / DBaaS host (RDS, CloudSQL, Aurora, etc.)${N}
  ${B}./mysql_collector.sh \\
      --host=db.example.com --port=3306 --user=collector \\
      --ssl-mode=REQUIRED --mode=timeseries --interval=30s --duration=1h${N}
  ${D}Password is read from MYSQL_PWD or prompted if neither is set.${N}

${B}REQUIRED MYSQL PRIVILEGES${N}

  ${Y}┌─ What each part needs ───────────────────────────────────────────────${N}
  ${Y}│${N}  One-time / time-series   ${G}PROCESS${N} (InnoDB engine status)
  ${Y}│${N}  Schema audit [4]         ${G}SELECT${N} on ${G}*.*${N}, ${G}sys.*${N}, ${G}performance_schema.*${N}
  ${Y}│${N}  Security audit [3]       ${G}SELECT${N} on ${G}mysql.user${N}, ${G}mysql.global_grants${N},
  ${Y}│${N}                           ${G}mysql.role_edges${N}, ${G}mysql.component${N}
  ${Y}│${N}  Server role in [5]       ${G}REPLICATION CLIENT${N} (optional)
  ${Y}│${N}  The audits list any missing grant, as a runnable GRANT, before
  ${Y}│${N}  they run a query. Neither audit runs unless picked from the menu.
  ${Y}└──────────────────────────────────────────────────────────────────────${N}

  ${G}-- Create a dedicated read-only user on the target server:${N}
  ${G}CREATE USER 'collector'@'%' IDENTIFIED BY 'choose-a-strong-password';${N}

  ${G}-- Covers everything (SELECT ON *.* includes the mysql, sys and${N}
  ${G}-- performance_schema tables):${N}
  ${G}GRANT PROCESS, SELECT ON *.* TO 'collector'@'%';${N}

  ${G}-- Optional, for primary / replica in [5] Server info:${N}
  ${G}GRANT REPLICATION CLIENT ON *.* TO 'collector'@'%';${N}

  ${D}Tip: tighten '%' to your bastion / app subnet when possible.${N}
  ${D}On DBaaS the master/admin user typically already has all of these.${N}

${B}COMMON OPTIONS${N}

  ${B}Connection${N}
    --host=HOST                 Database host or DBaaS endpoint
                                ${D}(default 127.0.0.1, or \$MYSQL_HOST if set)${N}
    --port=PORT                 Database port        ${D}(default 3306)${N}
    --socket=PATH               Unix socket path     ${D}(mutually exclusive with --host)${N}
    --user=USER                 Username             ${D}(password via MYSQL_PWD or prompt)${N}
    --defaults-file=PATH        my.cnf-style file passed through to the mysql client
    --login-path=NAME           Reuse a ${G}mysql_config_editor${N} login path
    --ssl-mode=MODE             ${G}PREFERRED${N} | ${G}REQUIRED${N} | ${G}VERIFY_CA${N} | ${G}VERIFY_IDENTITY${N}
    --ssl-ca / --ssl-cert / --ssl-key=PATH

  ${B}Sampling${N}
    --mode=oneshot|timeseries   Skip the interactive menu
    --interval=SPEC             Sampling interval   ${D}(default 1m; range 20s..10m)${N}
    --duration=SPEC             Total run time      ${D}(default unbounded — Ctrl-C / kill to stop)${N}

  ${B}Output / scope${N}
    --output-dir=PATH           Bundle output directory ${D}(default \$PWD)${N}
    --ignore-users=CSV          Users excluded from the security audit
                                ${D}(default: root, rdsadmin, rdsrepladmin, cloudsqladmin, mysql.sys, mysql.session, mysql.infoschema)${N}
                                ${D}(by default root is still checked for weak/empty passwords,${N}
                                ${D} auth plugin, wildcard host and remote-without-SSL)${N}
    --redact                    Hash hostnames (JSON, file and directory names) and strip
                                SQL text, client host/user and row data from deadlock /
                                FK-error captures ${D}(lock, table and index names stay)${N}

  ${B}Re-attaching to a saved session${N}
    --attach=PID-OR-DIR         Skip the wizard, jump straight to the password
                                prompt and open the menu. Accepts either:
                                  • a running sampler PID — the output dir is
                                    derived from the process's argv (via ${G}ps${N}),
                                    so this works from any cwd; or
                                  • a saved output directory path — loads the
                                    state file from that dir and resumes against
                                    the same target host/user. Useful when you
                                    saved the session at quit time without a
                                    sampler running.
                                Both forms are printed by the quit handler.

  ${B}Misc${N}
    -h, --help                  Show this help and exit

${B}ENVIRONMENT${N}
    ${G}MYSQL_PWD${N}                   Password for the mysql client
                                ${D}(avoid setting on shared shells — visible in ps)${N}
    ${G}MYSQL_HOST${N}                  Default host for the connection wizard
                                ${D}(operator can still override at the prompt)${N}
    ${G}NO_COLOR${N}                    Set to any value to disable ANSI colors

${B}AT A GLANCE${N}
    ${G}●${N} Read-only — never modifies the server
    ${G}●${N} Single bash script — no Python / no install
    ${G}●${N} Survives parent shell exit; samples continue in the background
    ${G}●${N} Re-attach from the same output directory to view / stop the run
    ${G}●${N} Output is a single ${G}.tar.gz${N} — ship for review

EOF
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --mode=*)
        local m="${1#--mode=}"
        case "$m" in
          oneshot | timeseries) MODE="$m" ;;
          pair-finalizer) MODE="$m" ;;
          *) echo "parse_args: invalid --mode: $m" >&2; return 1 ;;
        esac
        ;;
      --interval=*)         INTERVAL_RAW="${1#--interval=}" ;;
      --duration=*)         DURATION_RAW="${1#--duration=}" ;;
      --output-dir=*)       OUTPUT_ROOT="${1#--output-dir=}" ;;
      --defaults-file=*)    CONN_DEFAULTS_FILE="${1#--defaults-file=}" ;;
      --login-path=*)       CONN_LOGIN_PATH="${1#--login-path=}" ;;
      --host=*)             CONN_HOST="${1#--host=}" ;;
      --port=*)             CONN_PORT="${1#--port=}" ;;
      --socket=*)           CONN_SOCKET="${1#--socket=}" ;;
      --user=*)             CONN_USER="${1#--user=}" ;;
      --ssl-mode=*)         CONN_SSL_MODE="${1#--ssl-mode=}" ;;
      --ssl-ca=*)           CONN_SSL_CA="${1#--ssl-ca=}" ;;
      --ssl-cert=*)         CONN_SSL_CERT="${1#--ssl-cert=}" ;;
      --ssl-key=*)          CONN_SSL_KEY="${1#--ssl-key=}" ;;
      --ignore-users=*)     IGNORE_USERS_CSV="${1#--ignore-users=}" ;;
      --attach=*)           ATTACH_PID="${1#--attach=}" ;;
      --cleanup-self-cred)    CLEANUP_SELF_CRED=1 ;;
      --redact)               REDACT=1 ;;
      -h | --help)
        print_help
        exit 0
        ;;
      *)
        echo "parse_args: unknown argument: $1" >&2
        return 1
        ;;
    esac
    shift
  done

  if [ -n "${CONN_SOCKET:-}" ] && [ -n "${CONN_HOST:-}" ]; then
    echo "parse_args: --socket and --host are mutually exclusive" >&2
    return 1
  fi
  if [ -n "${CONN_PORT:-}" ]; then
    case "$CONN_PORT" in
      *[!0-9]*) echo "parse_args: --port must be a number from 1 to 65535 (got '$CONN_PORT')" >&2; return 1 ;;
    esac
    CONN_PORT="${CONN_PORT#"${CONN_PORT%%[!0]*}"}"
    if [ -z "$CONN_PORT" ] || [ "${#CONN_PORT}" -gt 5 ] || [ "$CONN_PORT" -gt 65535 ]; then
      echo "parse_args: --port must be a number from 1 to 65535" >&2
      return 1
    fi
  fi
  # shellcheck disable=SC2088
  case "${CONN_DEFAULTS_FILE:-}" in "~/"*) CONN_DEFAULTS_FILE="$HOME/${CONN_DEFAULTS_FILE#"~/"}" ;; esac
  if [ -n "${CONN_DEFAULTS_FILE:-}" ] && { [ ! -f "$CONN_DEFAULTS_FILE" ] || [ ! -r "$CONN_DEFAULTS_FILE" ]; }; then
    echo "parse_args: --defaults-file not found or not readable: $CONN_DEFAULTS_FILE" >&2
    return 1
  fi
  return 0
}

hydrate_conn_host_from_defaults() {
  [ -z "${CONN_DEFAULTS_FILE:-}" ] && return 0
  [ -f "$CONN_DEFAULTS_FILE" ] || return 0
  local cnf="$CONN_DEFAULTS_FILE"
  _cnf_get() {
    awk -v key="$1" '
      /^[[:space:]]*\[/ { in_client = ($0 ~ /^[[:space:]]*\[client\][[:space:]]*$/); next }
      in_client && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
        sub("^[[:space:]]*" key "[[:space:]]*=[[:space:]]*", "")
        sub(/[[:space:]]*$/, "")
        gsub(/^["'\'']|["'\'']$/, "")
        print
        exit
      }
    ' "$cnf"
  }
  [ -z "${CONN_HOST:-}" ]     && CONN_HOST="$(_cnf_get host)"
  [ -z "${CONN_PORT:-}" ]     && CONN_PORT="$(_cnf_get port)"
  [ -z "${CONN_SOCKET:-}" ] && [ -z "${CONN_HOST:-}" ] && CONN_SOCKET="$(_cnf_get socket)"
  [ -z "${CONN_USER:-}" ]     && CONN_USER="$(_cnf_get user)"
  [ -z "${CONN_SSL_MODE:-}" ] && CONN_SSL_MODE="$(_cnf_get ssl-mode)"
  [ -z "${CONN_SSL_CA:-}" ]   && CONN_SSL_CA="$(_cnf_get ssl-ca)"
  unset -f _cnf_get
  return 0
}

_MYSQL_ARGS=()
_build_mysql_arg_array() {
  _MYSQL_ARGS=()
  local line
  while IFS= read -r line; do
    _MYSQL_ARGS+=("$line")
  done < <(build_mysql_args)
}

mysql_query() {
  if [ "${MC_NO_MORE_QUERIES:-0}" = "1" ]; then
    return 2
  fi
  local sql="$1"
  _build_mysql_arg_array
  _MYSQL_ARGS+=("--connect-timeout=10" "-A" "-s" "-N" "--raw" "-e" "$sql")
  mysql ${_MYSQL_ARGS[@]+"${_MYSQL_ARGS[@]}"}
}

mysql_session() {
  if [ "${MC_NO_MORE_QUERIES:-0}" = "1" ]; then
    return 2
  fi
  _build_mysql_arg_array
  _MYSQL_ARGS+=("--connect-timeout=10" "-A" "-s" "-N" "--raw")
  mysql ${_MYSQL_ARGS[@]+"${_MYSQL_ARGS[@]}"}
}

sql_escape() {
  local s="${1:-}"
  s="${s//\\/\\\\}"
  s="${s//\'/\'\'}"
  printf '%s' "$s"
}

sql_value_from_query() {
  local sql="$1" desc="$2"
  local result rc
  result=$(mysql_query "$sql" 2>&1) && rc=0 || rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$result" ]; then
    local err
    err=$(printf '%s' "$result" | head -1)
    err=$(sql_escape "$err")
    desc=$(sql_escape "$desc")
    printf "JSON_OBJECT('count', NULL, 'error', '%s: %s')" "$desc" "$err"
    return 0
  fi
  printf "CAST('%s' AS JSON)" "$(sql_escape "$result")"
}

IS_AURORA=""
AURORA_VERSION=""

run_capability_probe() {
  local probe="SELECT
  @@version,
  @@hostname,
  IFNULL((SELECT 1 FROM information_schema.schemata WHERE schema_name='sys' LIMIT 1), 0),
  @@performance_schema,
  IFNULL(@@version_comment, '');"
  local row
  if ! row=$(mysql_query "$probe" 2>/dev/null); then
    echo "mysql_collector: capability probe failed (cannot connect or query)" >&2
    return 1
  fi
  parse_capability_row "$row" || return 1

  if printf '%s\n%s' "${SERVER_VERSION:-}" "${VERSION_COMMENT:-}" | grep -qi 'mariadb'; then
    {
      printf '\n%s┏%s┓%s\n' "$C_RED" "$RULE" "$C_RESET"
      printf '%s┃%s  %s✗ This is a MariaDB server — wrong collector%s\n' "$C_RED" "$C_RESET" "$C_BOLD" "$C_RESET"
      printf '%s┃%s\n' "$C_RED" "$C_RESET"
      printf '%s┃%s  Detected: %s  %s(%s)%s\n' "$C_RED" "$C_RESET" "${SERVER_VERSION:-?}" "$C_DIM" "${VERSION_COMMENT:-?}" "$C_RESET"
      printf '%s┃%s\n' "$C_RED" "$C_RESET"
      printf '%s┃%s  This collector targets MySQL / Percona Server. MariaDB has\n' "$C_RED" "$C_RESET"
      printf '%s┃%s  different system tables, so the security audit and some checks\n' "$C_RED" "$C_RESET"
      printf '%s┃%s  would fail or report wrong results.\n' "$C_RED" "$C_RESET"
      printf '%s┃%s\n' "$C_RED" "$C_RESET"
      printf '%s┃%s  → Use the MariaDB collector instead:\n' "$C_RED" "$C_RESET"
      printf '%s┃%s      ./mariadb_collector.sh  (same connection flags)\n' "$C_RED" "$C_RESET"
      printf '%s┗%s┛%s\n' "$C_RED" "$RULE" "$C_RESET"
    } >&2
    return 1
  fi

  local av
  if av=$(mysql_query "SELECT @@aurora_version" 2>/dev/null) && [ -n "$av" ]; then
    IS_AURORA="true"
    AURORA_VERSION="$av"
  else
    IS_AURORA="false"
    AURORA_VERSION=""
  fi
  return 0
}

preflight_check() {
  if [ -z "$MAJOR" ]; then
    echo "preflight: capability probe not run yet" >&2
    return 1
  fi
  if version_lt "$SERVER_VERSION" "8.0.0"; then
    echo "preflight: MySQL $SERVER_VERSION is below the minimum (8.0)" >&2
    return 1
  fi
  case "$PERF_SCHEMA_ON" in
    1 | ON) : ;;
    *) echo "preflight: WARNING — performance_schema is OFF" >&2 ;;
  esac
  if [ "$SYS_SCHEMA_OK" != "1" ]; then
    echo "preflight: WARNING — sys schema not installed or not readable by this user" >&2
  fi

  return 0
}

INNODB_SNAPSHOT_SQL="JSON_OBJECT(
  'hll',           IFNULL((SELECT IF(STATUS='enabled', COUNT, -1) FROM information_schema.innodb_metrics WHERE NAME='trx_rseg_history_len'), -1),
  'active_trx',    IFNULL((SELECT COUNT(*) FROM information_schema.innodb_trx), -1),
  'bp_youngs',     IFNULL((SELECT ROUND(SUM(pages_made_young_rate),3)     FROM information_schema.innodb_buffer_pool_stats), -1),
  'bp_not_youngs', IFNULL((SELECT ROUND(SUM(pages_made_not_young_rate),3) FROM information_schema.innodb_buffer_pool_stats), -1),
  'deadlocks',     IFNULL((SELECT IF(STATUS='enabled', COUNT, -1) FROM information_schema.innodb_metrics WHERE NAME='lock_deadlocks'), -1)
)"

_capture_innodb_events() {
  local out_dir="$1"
  if [ -z "$out_dir" ] || [ ! -d "$out_dir" ]; then return 0; fi
  command -v python3 >/dev/null 2>&1 || return 0

  local raw
  raw=$(mysql_query "SHOW ENGINE INNODB STATUS\G" 2>/dev/null) || return 0
  [ -z "$raw" ] && return 0

  local raw_tmp
  raw_tmp=$(mktemp 2>/dev/null) || return 0
  printf '%s' "$raw" > "$raw_tmp"

  python3 - "$out_dir/.innodb_events_work.ndjson" "$out_dir/.innodb_events_state" "$raw_tmp" "$REDACT" 2>/dev/null <<'PY'
import sys, os, json, re

work_path, state_path, raw_path = sys.argv[1], sys.argv[2], sys.argv[3]
redact = sys.argv[4] == '1'
with open(raw_path) as f:
    raw = f.read()

sections = {}
lines = raw.splitlines()
i = 0
while i < len(lines):
    line = lines[i].rstrip()
    if (i > 0 and i + 1 < len(lines)
            and lines[i-1].startswith('-')
            and lines[i+1].startswith('-')
            and line.strip()
            and not line.startswith('-')):
        name = line.strip()
        j = i + 2
        body = []
        while j < len(lines):
            cur = lines[j].rstrip()
            if (cur.startswith('-')
                    and j + 1 < len(lines)
                    and lines[j+1].strip()
                    and not lines[j+1].startswith('-')
                    and j + 2 < len(lines)
                    and lines[j+2].startswith('-')):
                break
            body.append(cur)
            j += 1
        sections[name] = '\n'.join(body).strip('\n')
        i = j
        continue
    i += 1

state = {}
if os.path.exists(state_path):
    try:
        with open(state_path) as f:
            for ln in f:
                if '=' in ln:
                    k, v = ln.rstrip('\n').split('=', 1)
                    state[k] = v
    except OSError:
        state = {}

TS_RE = re.compile(r'(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2})')

THREAD_RE = re.compile(r'^((?:MySQL|MariaDB) thread id \d+, OS thread handle \d+, query id \d+)')
FIELD_RE = re.compile(r'^\s*\d+: (len \d+;|SQL NULL)')
STRUCTURAL = ('***', 'TRANSACTION', 'RECORD LOCKS', 'Record lock', 'TABLE LOCK',
              'mysql tables in use', 'LOCK WAIT', 'MySQL thread id',
              'MariaDB thread id', 'Foreign key constraint fails',
              'But in parent table', 'Trying to', 'the closest match',
              'DATA TUPLE', 'PHYSICAL RECORD', 'Transaction:')

def redact_body(body):
    out, skipping = [], None
    for line in body.split('\n'):
        s = line.strip()
        structural = ((s.startswith(STRUCTURAL) or TS_RE.match(s))
                      and not FIELD_RE.match(line))
        if skipping and not structural:
            if skipping == 'sql':
                out.append('[SQL redacted]')
            elif skipping == 'row':
                out.append(' [row data redacted]')
            skipping = 'done'
            continue
        skipping = None
        m = THREAD_RE.match(s)
        if m:
            out.append(m.group(1) + ' [client redacted]')
            skipping = 'sql'
            continue
        if FIELD_RE.match(line):
            out.append(' [row data redacted]')
            skipping = 'done'
            continue
        out.append(line)
        if 'PHYSICAL RECORD' in s or s.startswith('DATA TUPLE'):
            skipping = 'row'
    return '\n'.join(out)

def emit(kind, body, key):
    if not body or not body.strip():
        return state.get(key, '')
    m = TS_RE.search(body)
    if not m:
        return state.get(key, '')
    ts = m.group(1)
    if state.get(key) == ts:
        return ts
    state[key] = ts
    rec = {'kind': kind, 'ts': ts, 'body': redact_body(body) if redact else body}
    try:
        with open(work_path, 'a') as f:
            f.write(json.dumps(rec) + '\n')
    except OSError:
        pass
    return ts

deadlock_ts = emit('deadlock', sections.get('LATEST DETECTED DEADLOCK'), 'last_deadlock')
emit('fk_error', sections.get('LATEST FOREIGN KEY ERROR'), 'last_fk_error')

try:
    with open(state_path, 'w') as f:
        for k, v in state.items():
            f.write(f'{k}={v}\n')
except OSError:
    pass

sys.stdout.write(deadlock_ts or '')
PY
  rm -f "$raw_tmp" 2>/dev/null || true
}

finalize_innodb_events() {
  local out_dir="$1"
  local final_file="$2"
  if [ -z "$out_dir" ] || [ -z "$final_file" ]; then return 0; fi
  local work="$out_dir/.innodb_events_work.ndjson"
  local state="$out_dir/.innodb_events_state"
  local ts
  ts="$(now_iso)"

  if ! command -v python3 >/dev/null 2>&1; then
    printf '{"collected_at":"%s","deadlocks":[],"fk_errors":[]}\n' "$ts" > "$final_file"
    rm -f "$work" "$state" 2>/dev/null || true
    return 0
  fi

  python3 - "$work" "$final_file" "$ts" 2>/dev/null <<'PY'
import sys, os, json
work, final, ts = sys.argv[1], sys.argv[2], sys.argv[3]
deadlocks, fks = [], []
seen_d, seen_f = set(), set()
if os.path.exists(work):
    try:
        with open(work) as f:
            for ln in f:
                ln = ln.strip()
                if not ln:
                    continue
                try:
                    r = json.loads(ln)
                except json.JSONDecodeError:
                    continue
                kind, t, body = r.get('kind'), r.get('ts'), r.get('body')
                if not kind or not t:
                    continue
                if kind == 'deadlock':
                    if t in seen_d:
                        continue
                    seen_d.add(t)
                    deadlocks.append({'ts': t, 'body': body or ''})
                elif kind == 'fk_error':
                    if t in seen_f:
                        continue
                    seen_f.add(t)
                    fks.append({'ts': t, 'body': body or ''})
    except OSError:
        pass

deadlocks.sort(key=lambda x: x['ts'])
fks.sort(key=lambda x: x['ts'])

with open(final, 'w') as f:
    json.dump({'collected_at': ts, 'deadlocks': deadlocks, 'fk_errors': fks}, f)
PY
  if [ ! -s "$final_file" ]; then
    printf '{"collected_at":"%s","deadlocks":[],"fk_errors":[]}\n' "$ts" > "$final_file"
  fi
  rm -f "$work" "$state" 2>/dev/null || true
  return 0
}

write_manifest_json() {
  local file="$1"
  local mode="${2:-oneshot}"
  local now
  now="$(now_iso)"
  local raw_host="${HOSTNAME_S:-${HOSTNAME_FILE:-unknown}}"
  local fingerprint
  if command -v shasum >/dev/null 2>&1; then
    fingerprint=$(printf '%s' "$raw_host" | shasum -a 256 | awk '{print substr($1, 1, 16)}')
  elif command -v sha256sum >/dev/null 2>&1; then
    fingerprint=$(printf '%s' "$raw_host" | sha256sum | awk '{print substr($1, 1, 16)}')
  else
    fingerprint="unknown"
  fi

  local interval_field="null"
  local duration_field="null"
  if [ "$mode" = "timeseries" ]; then
    local iv dur
    iv=$(parse_interval "${INTERVAL_RAW:-$DEFAULT_INTERVAL}" 2>/dev/null || echo 0)
    dur=$(parse_duration "${DURATION_RAW:-}" 2>/dev/null || echo 0)
    interval_field="${iv:-0}"
    duration_field="${dur:-0}"
  fi

  cat > "$file" <<JSON
{
  "collector_version": "$MC_VERSION",
  "collector_kind":    "$MC_KIND",
  "mode":              "$mode",
  "interval_sec":      $interval_field,
  "duration_sec":      $duration_field,
  "bundled_at":        "$now",
  "host_fingerprint":  "$fingerprint",
  "schema_versions": {
    "checks":         1,
    "security":       1,
    "top_queries":    1,
    "innodb_engine":  1,
    "manifest":       1
  }
}
JSON
}

write_top_queries_json() {
  local file="$1"
  local ts
  ts="$(now_iso)"

  if [ "${PERF_SCHEMA_ON:-0}" != "1" ] && [ "${PERF_SCHEMA_ON:-OFF}" != "ON" ]; then
    printf '{"collected_at":"%s","perf_schema_enabled":false,"top_queries":null,"note":"performance_schema is OFF on this server — top-queries digest skipped"}\n' \
      "$ts" > "$file"
    return 0
  fi

  local sql="SELECT IFNULL((
SELECT JSON_ARRAYAGG(JSON_OBJECT(
    'schema',             schema_name,
    'digest',             digest,
    'digest_text',        digest_text,
    'calls',              count_star,
    'avg_us',             ROUND(avg_timer_wait/1000000, 0),
    'sum_us',             ROUND(sum_timer_wait/1000000, 0),
    'rows_examined',      IFNULL(SUM_ROWS_EXAMINED, 0),
    'rows_sent',          IFNULL(SUM_ROWS_SENT, 0),
    'no_index_used',      IFNULL(SUM_NO_INDEX_USED, 0),
    'no_good_index_used', IFNULL(SUM_NO_GOOD_INDEX_USED, 0),
    'tmp_disk_tables',    IFNULL(SUM_CREATED_TMP_DISK_TABLES, 0),
    'sort_merge_passes',  IFNULL(SUM_SORT_MERGE_PASSES, 0),
    'full_join',          IFNULL(SUM_SELECT_FULL_JOIN, 0),
    'first_seen',         UNIX_TIMESTAMP(FIRST_SEEN),
    'last_seen',          UNIX_TIMESTAMP(LAST_SEEN)))
  FROM (
    SELECT *
    FROM performance_schema.events_statements_summary_by_digest
    WHERE (schema_name IS NULL
           OR schema_name NOT IN ('mysql','information_schema','performance_schema','sys'))
      AND digest IS NOT NULL
      AND UPPER(IFNULL(digest_text, '')) NOT REGEXP '^(COMMIT|ROLLBACK|BEGIN|START TRANSACTION|SAVEPOINT|RELEASE SAVEPOINT|SET .?(@@)?(SESSION )?.?AUTOCOMMIT)([^A-Z0-9_]|\$)'
    ORDER BY sum_timer_wait DESC
    LIMIT 30
  ) t
), JSON_ARRAY()) AS top_queries;"

  local payload rc
  payload=$(mysql_query "$sql" 2>/dev/null); rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$payload" ]; then
    printf '{"collected_at":"%s","perf_schema_enabled":true,"top_queries":null,"note":"digest query failed"}\n' \
      "$ts" > "$file"
    return 0
  fi
  printf '{"collected_at":"%s","perf_schema_enabled":true,"top_queries":%s}\n' \
    "$ts" "$payload" > "$file"
}

TS_STATUS_DENY_RE='^(Binlog_snapshot_file|Binlog_snapshot_gtid_executed|Caching_sha2_password_rsa_public_key|Rsa_public_key|Innodb_buffer_pool_dump_status|Innodb_buffer_pool_load_status|Innodb_buffer_pool_resize_status|Innodb_redo_log_enabled|Innodb_redo_log_read_only|Innodb_redo_log_resize_status|Max_used_connections_time|Mysqlx_address|Mysqlx_socket|Mysqlx_compression_algorithm|Mysqlx_compression_level|Resource_group_supported|Telemetry_traces_supported)$'

show_status_to_json() {
  local apply_filter="${1:-0}"
  awk -F'\t' -v filter="$apply_filter" -v deny="$TS_STATUS_DENY_RE" '
    BEGIN { printf "{"; first = 1 }
    {
      n = $1; v = $2
      if (filter == "1") {
        if (n ~ deny) next
        if (tolower(n) ~ /(^|_)(ssl|tls)(_|$)/) next
      }
      gsub(/\\/, "\\\\", v)
      gsub(/"/,  "\\\"", v)
      gsub(/\n/, " ", v)
      gsub(/\t/, " ", v)
      gsub(/[\001-\037\177]/, " ", v)
      if (!first) printf ","
      printf "\"%s\":\"%s\"", n, v
      first = 0
    }
    END { print "}" }
  '
}

COM_NATIVE_SQL="SHOW GLOBAL STATUS WHERE Variable_name IN (
  'Com_select','Com_insert','Com_update','Com_delete','Com_stmt_execute')"

_merge_status_com() {
  local json rows com
  json=$(printf '%s\n' "$1" | head -1)
  rows=$(printf '%s\n' "$1" | sed '1d')
  if [ -z "$rows" ]; then printf '%s' "$json"; return 0; fi
  com=$(printf '%s\n' "$rows" | show_status_to_json 0)
  if [ "$json" = "{}" ]; then printf '%s' "$com"; return 0; fi
  printf '%s,%s' "${json%\}}" "${com#\{}"
}

write_global_status_json() {
  local file="$1"
  case "$PERF_SCHEMA_ON" in
    1 | ON)
      local out
      out=$(mysql_query "SELECT JSON_OBJECTAGG(VARIABLE_NAME, VARIABLE_VALUE) FROM performance_schema.global_status; $COM_NATIVE_SQL") || return 1
      _merge_status_com "$out" > "$file"
      ;;
    *)
      local raw
      raw=$(mysql_query "SHOW GLOBAL STATUS") || return 1
      printf '%s\n' "$raw" | show_status_to_json 0 > "$file"
      ;;
  esac
}

write_global_variables_json() {
  local file="$1"
  local var_value_sql="VARIABLE_VALUE"
  if [ "$REDACT" = "1" ]; then
    var_value_sql="IF(LOWER(VARIABLE_NAME) IN ('hostname','report_host') AND VARIABLE_VALUE <> '', CONCAT('host-', LEFT(SHA2(VARIABLE_VALUE, 256), 12)), REPLACE(VARIABLE_VALUE, @@hostname, CONCAT('host-', LEFT(SHA2(@@hostname, 256), 12))))"
  fi
  case "$PERF_SCHEMA_ON" in
    1 | ON)
      local sql="
SELECT JSON_OBJECTAGG(LOWER(VARIABLE_NAME), $var_value_sql)
FROM performance_schema.global_variables
WHERE VARIABLE_NAME NOT IN (
  'optimizer_switch', 'optimizer_trace_features',
  'session_track_system_variables', 'slow_query_log_use_global_control',
  'relay_log_index', 'relay_log_basename',
  'audit_log_include_accounts',
  'build_id', 'log_error_services',
  'mysqlx_compression_algorithms', 'mysqlx_socket',
  'socket', 'pid_file', 'character_sets_dir'
)
AND VARIABLE_NAME NOT REGEXP '(^|_)(ssl|tls)(_|\$)';"
      mysql_query "$sql" > "$file"
      ;;
    *)
      local raw
      raw=$(mysql_query "
SHOW GLOBAL VARIABLES
WHERE Variable_name NOT IN (
  'optimizer_switch', 'optimizer_trace_features',
  'session_track_system_variables', 'slow_query_log_use_global_control',
  'relay_log_index', 'relay_log_basename',
  'audit_log_include_accounts',
  'build_id', 'log_error_services',
  'mysqlx_compression_algorithms', 'mysqlx_socket',
  'socket', 'pid_file', 'character_sets_dir'
)
AND Variable_name NOT REGEXP '(^|_)(ssl|tls)(_|\$)';") || return 1
      if [ "$REDACT" = "1" ]; then
        raw=$(printf '%s\n' "$raw" | redact_variable_hosts)
      fi
      printf '%s\n' "$raw" | show_status_to_json 0 > "$file"
      ;;
  esac
}

write_checks_json() {
  local file="$1"
  local conn_type
  conn_type=$(resolve_connection_type)

  validate_bool "$IS_AURORA" || IS_AURORA="false"
  validate_conn_type "$conn_type" || conn_type="tcp"
  local aurora_sql="NULL"
  [ -n "$AURORA_VERSION" ] && aurora_sql="$(printf "'%s'" "$(sql_escape "$AURORA_VERSION")")"
  local is_aurora_sql
  [ "$IS_AURORA" = "true" ] && is_aurora_sql="CAST('true' AS JSON)" || is_aurora_sql="CAST('false' AS JSON)"

  local latest_deadlock_raw
  latest_deadlock_raw=$(_capture_innodb_events "$(dirname "$file")")
  local latest_deadlock_sql="NULL"
  [ -n "$latest_deadlock_raw" ] && latest_deadlock_sql="$(printf "'%s'" "$(sql_escape "$latest_deadlock_raw")")"

  local conn_host_sql="NULL"
  [ -n "${CONN_HOST:-}" ] && conn_host_sql="$(printf "'%s'" "$(sql_escape "$CONN_HOST")")"
  local host_sql="@@hostname"
  if [ "$REDACT" = "1" ]; then
    host_sql="'$(redact_host "${HOSTNAME_S:-}")'"
    [ -n "${CONN_HOST:-}" ] && conn_host_sql="'$(redact_host "$CONN_HOST")'"
  fi

  mysql_session <<SQL > "$file"
SELECT JSON_OBJECT(
  'collection_timestamp', DATE_FORMAT(SYSDATE(6), '%Y-%m-%dT%H:%i:%s.%fZ'),
  'host',               $host_sql,
  'connection_host',    $conn_host_sql,
  'mysql_version',      @@version,
  'major_version',      CAST(SUBSTRING_INDEX(@@version, '.', 1) AS UNSIGNED),
  'minor_version',      CAST(SUBSTRING_INDEX(SUBSTRING_INDEX(@@version, '.', 2), '.', -1) AS UNSIGNED),
  'patch_version',      CAST(SUBSTRING_INDEX(SUBSTRING_INDEX(SUBSTRING_INDEX(@@version, '-', 1), '.', 3), '.', -1) AS UNSIGNED),
  'is_aurora',          $is_aurora_sql,
  'aurora_version',     $aurora_sql,
  'version_comment',    @@version_comment,
  'connection_type',    '$conn_type',
  'innodb_stats_on_metadata', @@innodb_stats_on_metadata,
  'innodb',                   $INNODB_SNAPSHOT_SQL,
  'latest_deadlock_ts',       $latest_deadlock_sql
);
SQL
}

_sql_json_literal() {
  python3 - "$1" "$2" 2>/dev/null <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    v = (d.get("checks") or {}).get(sys.argv[2])
    if v is None:
        print("CAST(NULL AS JSON)")
    else:
        s = json.dumps(v, ensure_ascii=False)
        s = s.replace("\\", "\\\\").replace("'", "''")
        print("CAST('" + s + "' AS JSON)")
except Exception:
    print("CAST(NULL AS JSON)")
PY
}

# shellcheck disable=SC2034
write_schema_json() {
  local file="$1"
  local timeout_sec="${2:-120}"
  case "$timeout_sec" in
    ''|*[!0-9]*) timeout_sec=120 ;;
  esac
  local ts
  ts="$(now_iso)"

  local sys_filter="TABLE_SCHEMA NOT IN ('information_schema','mysql','performance_schema','sys','mysql_innodb_cluster_metadata')"
  local sys_obj_filter="object_schema NOT IN ('performance_schema','mysql','information_schema','sys','mysql_innodb_cluster_metadata')"
  local sys_redundant_filter="table_schema NOT IN ('performance_schema','mysql','information_schema','sys','mysql_innodb_cluster_metadata')"
  local timeout_ms=$((timeout_sec * 1000))
  local HINT="/*+ MAX_EXECUTION_TIME(${timeout_ms}) */"

  local q_tables_combined="
WITH t AS (
  SELECT TABLE_SCHEMA, TABLE_NAME, ENGINE, TABLE_ROWS,
         DATA_LENGTH, INDEX_LENGTH, DATA_FREE
  FROM information_schema.tables
  WHERE TABLE_TYPE = 'BASE TABLE' AND $sys_filter
)
SELECT $HINT JSON_OBJECT(
  'data_size_per_engine', (
    SELECT IFNULL(JSON_ARRAYAGG(JSON_OBJECT(
      'engine',          ENGINE,
      'data_length_mb',  DATA_MB,
      'index_length_mb', INDEX_MB,
      'total_size_mb',   TOTAL_MB)), JSON_ARRAY())
    FROM (
      SELECT ENGINE,
             ROUND(SUM(DATA_LENGTH)              / POW(1024,2), 2) AS DATA_MB,
             ROUND(SUM(INDEX_LENGTH)             / POW(1024,2), 2) AS INDEX_MB,
             ROUND(SUM(DATA_LENGTH+INDEX_LENGTH) / POW(1024,2), 2) AS TOTAL_MB
      FROM t
      WHERE ENGINE IS NOT NULL
      GROUP BY ENGINE
      ORDER BY SUM(DATA_LENGTH+INDEX_LENGTH) DESC
    ) e
  ),
  'schemas_by_size', (
    SELECT IFNULL(JSON_ARRAYAGG(JSON_OBJECT(
      'table_schema',    TABLE_SCHEMA,
      'table_count',     CNT,
      'data_length_mb',  DATA_MB,
      'index_length_mb', INDEX_MB,
      'total_size_mb',   TOTAL_MB)), JSON_ARRAY())
    FROM (
      SELECT TABLE_SCHEMA,
             COUNT(*)                                                AS CNT,
             ROUND(SUM(DATA_LENGTH)              / POW(1024,2), 2)   AS DATA_MB,
             ROUND(SUM(INDEX_LENGTH)             / POW(1024,2), 2)   AS INDEX_MB,
             ROUND(SUM(DATA_LENGTH+INDEX_LENGTH) / POW(1024,2), 2)   AS TOTAL_MB
      FROM t
      GROUP BY TABLE_SCHEMA
      ORDER BY SUM(DATA_LENGTH+INDEX_LENGTH) DESC
      LIMIT 10
    ) s
  ),
  'top_tables_by_size', (
    SELECT IFNULL(JSON_ARRAYAGG(JSON_OBJECT(
      'table_schema', TABLE_SCHEMA, 'table_name', TABLE_NAME, 'engine', ENGINE,
      'table_rows', TABLE_ROWS,
      'data_length_mb',  ROUND(DATA_LENGTH/POW(1024,2), 2),
      'index_length_mb', ROUND(INDEX_LENGTH/POW(1024,2), 2),
      'total_size_mb',   ROUND((DATA_LENGTH+INDEX_LENGTH)/POW(1024,2), 2))), JSON_ARRAY())
    FROM (
      SELECT * FROM t ORDER BY DATA_LENGTH+INDEX_LENGTH DESC LIMIT 20
    ) tt
  ),
  'table_fragmentation', JSON_OBJECT(
    'count', (
      SELECT COUNT(*) FROM t
      WHERE DATA_FREE > 10485760
        AND ((DATA_FREE / NULLIF(DATA_LENGTH+INDEX_LENGTH,0)) * 100) > 50
    ),
    'top', (
      SELECT IFNULL(JSON_ARRAYAGG(JSON_OBJECT(
        'table_schema', TABLE_SCHEMA, 'table_name', TABLE_NAME,
        'data_length_mb',  ROUND(DATA_LENGTH  / POW(1024,2), 1),
        'index_length_mb', ROUND(INDEX_LENGTH / POW(1024,2), 1),
        'total_size_mb',   ROUND((DATA_LENGTH + INDEX_LENGTH) / POW(1024,2), 1),
        'data_free_mb',    ROUND(DATA_FREE / POW(1024,2), 1),
        'fragmentation_ratio_percent', ROUND((DATA_FREE / NULLIF(DATA_LENGTH+INDEX_LENGTH,0)) * 100, 2))),
        JSON_ARRAY())
      FROM (
        SELECT * FROM t
        WHERE DATA_FREE > 10485760
          AND ((DATA_FREE / NULLIF(DATA_LENGTH+INDEX_LENGTH,0)) * 100) > 50
        ORDER BY DATA_FREE DESC
        LIMIT 20
      ) f
    )
  ),
  'large_tables', JSON_OBJECT(
    'count', (SELECT COUNT(*) FROM t WHERE DATA_LENGTH + INDEX_LENGTH > 536870912000),
    'line_gb', 500
  ),
  'indexes_larger_than_data', (
    SELECT IFNULL(JSON_ARRAYAGG(JSON_OBJECT(
      'table_schema', TABLE_SCHEMA, 'table_name', TABLE_NAME, 'engine', ENGINE,
      'data_length_mb',  ROUND(DATA_LENGTH/POW(1024,2), 2),
      'index_length_mb', ROUND(INDEX_LENGTH/POW(1024,2), 2),
      'total_size_mb',   ROUND((DATA_LENGTH+INDEX_LENGTH)/POW(1024,2), 2),
      'index_to_data_ratio', ROUND(INDEX_LENGTH / NULLIF(DATA_LENGTH,0), 2))),
      JSON_ARRAY())
    FROM (
      SELECT * FROM t
      WHERE INDEX_LENGTH > DATA_LENGTH
        AND INDEX_LENGTH >= 1073741824
      ORDER BY INDEX_LENGTH DESC
    ) i
  )
);"

  local q_no_pk="
SELECT $HINT JSON_OBJECT('count', COUNT(*)) FROM (
  SELECT a.TABLE_SCHEMA, a.TABLE_NAME FROM information_schema.tables a
  LEFT JOIN information_schema.TABLE_CONSTRAINTS b
    ON a.TABLE_SCHEMA = b.TABLE_SCHEMA AND a.TABLE_NAME = b.TABLE_NAME
   AND b.CONSTRAINT_TYPE IN ('PRIMARY KEY', 'UNIQUE')
  WHERE a.$sys_filter AND a.TABLE_TYPE = 'BASE TABLE' AND b.CONSTRAINT_NAME IS NULL
  GROUP BY a.TABLE_SCHEMA, a.TABLE_NAME
) t;"

  local q_auto_inc="
SELECT $HINT IFNULL(JSON_ARRAYAGG(JSON_OBJECT(
  'table_schema',      table_schema,
  'table_name',        table_name,
  'column_name',       column_name,
  'data_type',         data_type,
  'auto_increment',    auto_increment,
  'fill_rate_percent', ROUND(auto_increment_ratio * 100, 1))), JSON_ARRAY())
FROM sys.schema_auto_increment_columns
WHERE table_schema NOT IN ('information_schema','mysql','performance_schema','sys','mysql_innodb_cluster_metadata')
  AND auto_increment_ratio > 0.70
ORDER BY auto_increment_ratio DESC;"

  local q_full_scans="
SELECT $HINT JSON_OBJECT('count', COUNT(*))
FROM sys.schema_tables_with_full_table_scans
WHERE $sys_obj_filter;"

  local q_unused="
SELECT $HINT JSON_OBJECT('count', COUNT(*))
FROM sys.schema_unused_indexes
WHERE index_name NOT LIKE 'fk_%' AND $sys_obj_filter;"

  local q_duplicate="
SELECT $HINT JSON_OBJECT('count', COUNT(*))
FROM sys.schema_redundant_indexes
WHERE $sys_redundant_filter;"

  local q_near_idx_limit="
SELECT $HINT JSON_OBJECT('count', COUNT(*)) FROM (
  SELECT s.TABLE_SCHEMA, s.TABLE_NAME
  FROM information_schema.statistics s
  JOIN information_schema.tables t USING (TABLE_SCHEMA, TABLE_NAME)
  WHERE t.ENGINE = 'InnoDB'
    AND t.TABLE_TYPE = 'BASE TABLE'
    AND s.$sys_filter
    AND s.INDEX_NAME != 'PRIMARY'
  GROUP BY s.TABLE_SCHEMA, s.TABLE_NAME
  HAVING COUNT(DISTINCT s.INDEX_NAME) >= 40
) x;"

  local q_near_col_limit="
SELECT $HINT JSON_OBJECT('count', COUNT(*)) FROM (
  SELECT TABLE_SCHEMA, TABLE_NAME
  FROM information_schema.columns
  WHERE $sys_filter
  GROUP BY TABLE_SCHEMA, TABLE_NAME
  HAVING COUNT(*) >= 800
) x;"

  local user_schemas="NOT IN ('information_schema','mysql','performance_schema','sys','mysql_innodb_cluster_metadata')"
  local q_triggers="
SELECT $HINT JSON_OBJECT(
  'count', (SELECT COUNT(*) FROM information_schema.TRIGGERS
            WHERE TRIGGER_SCHEMA $user_schemas),
  'rows', (SELECT IFNULL(JSON_ARRAYAGG(JSON_OBJECT(
             'table_schema', t.TRIGGER_SCHEMA, 'trigger_name', t.TRIGGER_NAME,
             'table_name', t.EVENT_OBJECT_TABLE, 'timing', t.ACTION_TIMING,
             'event', t.EVENT_MANIPULATION)), JSON_ARRAY())
           FROM (SELECT TRIGGER_SCHEMA, TRIGGER_NAME, EVENT_OBJECT_TABLE,
                        ACTION_TIMING, EVENT_MANIPULATION
                 FROM information_schema.TRIGGERS
                 WHERE TRIGGER_SCHEMA $user_schemas
                 ORDER BY TRIGGER_SCHEMA, EVENT_OBJECT_TABLE, TRIGGER_NAME
                 LIMIT 200) t));"

  local q_foreign_keys="
SELECT $HINT JSON_OBJECT(
  'count', (SELECT COUNT(*) FROM information_schema.REFERENTIAL_CONSTRAINTS
            WHERE CONSTRAINT_SCHEMA $user_schemas),
  'rows', (SELECT IFNULL(JSON_ARRAYAGG(JSON_OBJECT(
             'table_schema', f.sch, 'table_name', f.tbl, 'constraint_name', f.name,
             'columns', f.cols, 'referenced_table', CONCAT(f.ref_sch, '.', f.ref_tbl),
             'referenced_columns', f.ref_cols, 'on_update', f.upd, 'on_delete', f.del)), JSON_ARRAY())
           FROM (SELECT rc.CONSTRAINT_SCHEMA AS sch, rc.TABLE_NAME AS tbl,
                        rc.CONSTRAINT_NAME AS name,
                        GROUP_CONCAT(k.COLUMN_NAME ORDER BY k.ORDINAL_POSITION) AS cols,
                        rc.UNIQUE_CONSTRAINT_SCHEMA AS ref_sch, rc.REFERENCED_TABLE_NAME AS ref_tbl,
                        GROUP_CONCAT(k.REFERENCED_COLUMN_NAME ORDER BY k.ORDINAL_POSITION) AS ref_cols,
                        rc.UPDATE_RULE AS upd, rc.DELETE_RULE AS del
                 FROM information_schema.REFERENTIAL_CONSTRAINTS rc
                 JOIN information_schema.KEY_COLUMN_USAGE k
                   ON k.CONSTRAINT_SCHEMA = rc.CONSTRAINT_SCHEMA
                  AND k.CONSTRAINT_NAME = rc.CONSTRAINT_NAME
                  AND k.TABLE_NAME = rc.TABLE_NAME
                 WHERE rc.CONSTRAINT_SCHEMA $user_schemas
                 GROUP BY rc.CONSTRAINT_SCHEMA, rc.TABLE_NAME, rc.CONSTRAINT_NAME,
                          rc.UNIQUE_CONSTRAINT_SCHEMA, rc.REFERENCED_TABLE_NAME,
                          rc.UPDATE_RULE, rc.DELETE_RULE
                 ORDER BY rc.CONSTRAINT_SCHEMA, rc.TABLE_NAME, rc.CONSTRAINT_NAME
                 LIMIT 200) f));"

  SCHEMA_AUDIT_QUERY_NAMES=()
  SCHEMA_AUDIT_QUERY_LABELS=()
  SCHEMA_AUDIT_QUERY_STATUS=()
  SCHEMA_AUDIT_QUERY_ELAPSED=()
  local -a queries=(
    "tables_combined|table & schema sizes (engine, schemas, tables, indexes)|q_tables_combined"
    "tables_without_primary_keys|primary keys|q_no_pk"
    "auto_increment_usage|auto-increment usage|q_auto_inc"
    "full_table_scans|table scans|q_full_scans"
    "unused_indexes|index usage|q_unused"
    "redundant_indexes|redundant indexes|q_duplicate"
    "tables_near_index_limit|tables near index limit|q_near_idx_limit"
    "tables_near_column_limit|tables near column limit|q_near_col_limit"
    "triggers|triggers|q_triggers"
    "foreign_keys|foreign keys|q_foreign_keys"
  )
  local n="${#queries[@]}"
  local idx=0 entry name label varname sql start_ts end_ts elapsed
  local val rc
  local tables_combined_json="" no_pk="" auto_inc="" full_scans="" unused=""
  local duplicate="" near_idx_limit="" near_col_limit="" triggers="" foreign_keys=""
  local engine_expr schemas_expr top_tables_expr frag_expr idx_gt_data_expr large_tables_expr

  SCHEMA_AUDIT_STOP=0
  SCHEMA_AUDIT_INT_COUNT=0
  _schema_audit_on_int() {
    SCHEMA_AUDIT_INT_COUNT=$((SCHEMA_AUDIT_INT_COUNT + 1))
    if [ "$SCHEMA_AUDIT_STOP" -eq 0 ]; then
      SCHEMA_AUDIT_STOP=1
      printf '\n  %s⚠ stopping after current query — remaining steps will be skipped.%s\n' \
        "$C_YELLOW" "$C_RESET" >&2
    else
      printf '\n  %s(still waiting for current query — will exit when it returns or hits its timeout)%s\n' \
        "$C_DIM" "$C_RESET" >&2
    fi
  }
  trap _schema_audit_on_int INT

  local progress_total="$n"
  {
    printf '\n  %sSchema audit running%s   ·   per-query timeout: %s s   ·   %s[Ctrl-C to stop]%s\n\n' \
      "$C_BOLD" "$C_RESET" "$timeout_sec" "$C_DIM" "$C_RESET"
  } >&2
  for entry in "${queries[@]}"; do
    idx=$((idx + 1))
    name="${entry%%|*}"
    label="${entry#*|}"; label="${label%%|*}"
    varname="${entry##*|}"
    SCHEMA_AUDIT_QUERY_NAMES+=("$name")
    SCHEMA_AUDIT_QUERY_LABELS+=("$label")

    if [ -n "${SCHEMA_AUDIT_REUSE_LIST:-}" ] && \
       [ -n "${SCHEMA_AUDIT_PRIOR_FILE:-}" ] && \
       [ -f "${SCHEMA_AUDIT_PRIOR_FILE}" ]; then
      case ",${SCHEMA_AUDIT_REUSE_LIST}," in
        *",${name},"*)
          SCHEMA_AUDIT_QUERY_STATUS+=("reused")
          SCHEMA_AUDIT_QUERY_ELAPSED+=("0")
          printf '  %s[%d/%d]%s %s%-58s%s %s↻ reused from prior%s\n' \
            "$C_DIM" "$idx" "$progress_total" "$C_RESET" "$C_DIM" "$label" "$C_RESET" \
            "$C_DIM" "$C_RESET" >&2
          if [ "$name" = "tables_combined" ]; then
            engine_expr="$(_sql_json_literal "$SCHEMA_AUDIT_PRIOR_FILE" "data_size_per_engine")"
            schemas_expr="$(_sql_json_literal "$SCHEMA_AUDIT_PRIOR_FILE" "schemas_by_size")"
            top_tables_expr="$(_sql_json_literal "$SCHEMA_AUDIT_PRIOR_FILE" "top_tables_by_size")"
            frag_expr="$(_sql_json_literal "$SCHEMA_AUDIT_PRIOR_FILE" "table_fragmentation")"
            idx_gt_data_expr="$(_sql_json_literal "$SCHEMA_AUDIT_PRIOR_FILE" "indexes_larger_than_data")"
            large_tables_expr="$(_sql_json_literal "$SCHEMA_AUDIT_PRIOR_FILE" "large_tables")"
            tables_combined_json="__REUSED__"
          else
            local _val
            _val="$(_sql_json_literal "$SCHEMA_AUDIT_PRIOR_FILE" "$name")"
            case "$name" in
              tables_without_primary_keys)  no_pk="$_val" ;;
              auto_increment_usage)         auto_inc="$_val" ;;
              full_table_scans)             full_scans="$_val" ;;
              unused_indexes)               unused="$_val" ;;
              redundant_indexes)            duplicate="$_val" ;;
              tables_near_index_limit)      near_idx_limit="$_val" ;;
              tables_near_column_limit)     near_col_limit="$_val" ;;
              triggers)                     triggers="$_val" ;;
              foreign_keys)                 foreign_keys="$_val" ;;
            esac
          fi
          continue
          ;;
      esac
    fi

    if [ "$SCHEMA_AUDIT_STOP" -eq 1 ]; then
      SCHEMA_AUDIT_QUERY_STATUS+=("skipped")
      SCHEMA_AUDIT_QUERY_ELAPSED+=("0")
      printf '  %s[%d/%d]%s %s%-58s%s %s● skipped%s\n' \
        "$C_DIM" "$idx" "$progress_total" "$C_RESET" "$C_DIM" "$label" "$C_RESET" \
        "$C_DIM" "$C_RESET" >&2
      local _stub="JSON_OBJECT('count', NULL, 'error', 'skipped — operator stopped via Ctrl-C')"
      case "$name" in
        tables_combined)              tables_combined_json="$_stub" ;;
        tables_without_primary_keys)  no_pk="$_stub" ;;
        auto_increment_usage)         auto_inc="$_stub" ;;
        full_table_scans)             full_scans="$_stub" ;;
        unused_indexes)               unused="$_stub" ;;
        redundant_indexes)            duplicate="$_stub" ;;
        tables_near_index_limit)      near_idx_limit="$_stub" ;;
        tables_near_column_limit)     near_col_limit="$_stub" ;;
        triggers)                     triggers="$_stub" ;;
        foreign_keys)                 foreign_keys="$_stub" ;;
      esac
      continue
    fi

    case "$name" in
      full_table_scans|unused_indexes)
        case "${PERF_SCHEMA_ON:-}" in
          1|ON) ;;
          *)
            SCHEMA_AUDIT_QUERY_STATUS+=("psoff")
            SCHEMA_AUDIT_QUERY_ELAPSED+=("0")
            printf '  %s[%d/%d]%s %s%-58s%s %s– skipped (performance_schema OFF)%s\n' \
              "$C_DIM" "$idx" "$progress_total" "$C_RESET" "$C_BOLD" "$label" "$C_RESET" \
              "$C_DIM" "$C_RESET" >&2
            local _psoff="JSON_OBJECT('count', NULL, 'error', 'performance_schema is OFF')"
            case "$name" in
              full_table_scans) full_scans="$_psoff" ;;
              unused_indexes)   unused="$_psoff" ;;
            esac
            continue
            ;;
        esac
        ;;
    esac

    sql="${!varname}"
    printf '  %s[%d/%d]%s %s%-58s%s ▸ running…' \
      "$C_DIM" "$idx" "$progress_total" "$C_RESET" "$C_BOLD" "$label" "$C_RESET" >&2
    start_ts=$SECONDS
    val=$(sql_value_from_query "$sql" "$name")
    rc=$?
    end_ts=$SECONDS
    elapsed=$((end_ts - start_ts))
    SCHEMA_AUDIT_QUERY_ELAPSED+=("$elapsed")

    if printf '%s' "$val" | grep -q "JSON_OBJECT('count', NULL, 'error'"; then
      if printf '%s' "$val" | grep -qi "maximum statement execution time\|execution.*interrupted"; then
        SCHEMA_AUDIT_QUERY_STATUS+=("timeout")
        printf '\r  %s[%d/%d]%s %s%-58s%s %s✗ TIMEOUT%s (%ds)\n' \
          "$C_DIM" "$idx" "$progress_total" "$C_RESET" "$C_BOLD" "$label" "$C_RESET" \
          "$C_RED" "$C_RESET" "$elapsed" >&2
      else
        SCHEMA_AUDIT_QUERY_STATUS+=("error")
        printf '\r  %s[%d/%d]%s %s%-58s%s %s! error%s (%ds)\n' \
          "$C_DIM" "$idx" "$progress_total" "$C_RESET" "$C_BOLD" "$label" "$C_RESET" \
          "$C_YELLOW" "$C_RESET" "$elapsed" >&2
      fi
    else
      SCHEMA_AUDIT_QUERY_STATUS+=("ok")
      printf '\r  %s[%d/%d]%s %s%-58s%s %s✓%s %ds      \n' \
        "$C_DIM" "$idx" "$progress_total" "$C_RESET" "$C_BOLD" "$label" "$C_RESET" \
        "$C_GREEN" "$C_RESET" "$elapsed" >&2
    fi

    case "$name" in
      tables_combined)              tables_combined_json="$val" ;;
      tables_without_primary_keys)  no_pk="$val" ;;
      auto_increment_usage)         auto_inc="$val" ;;
      full_table_scans)             full_scans="$val" ;;
      unused_indexes)               unused="$val" ;;
      redundant_indexes)            duplicate="$val" ;;
      tables_near_index_limit)      near_idx_limit="$val" ;;
      tables_near_column_limit)     near_col_limit="$val" ;;
      triggers)                     triggers="$val" ;;
      foreign_keys)                 foreign_keys="$val" ;;
    esac
  done
  trap - INT

  SCHEMA_AUDIT_OK_COUNT=0
  SCHEMA_AUDIT_TIMEOUT_COUNT=0
  SCHEMA_AUDIT_ERROR_COUNT=0
  SCHEMA_AUDIT_SKIPPED_COUNT=0
  SCHEMA_AUDIT_PSOFF_COUNT=0
  SCHEMA_AUDIT_FAILED_LIST=""
  local i
  for i in "${!SCHEMA_AUDIT_QUERY_STATUS[@]}"; do
    case "${SCHEMA_AUDIT_QUERY_STATUS[$i]}" in
      ok|reused) SCHEMA_AUDIT_OK_COUNT=$((SCHEMA_AUDIT_OK_COUNT + 1)) ;;
      timeout) SCHEMA_AUDIT_TIMEOUT_COUNT=$((SCHEMA_AUDIT_TIMEOUT_COUNT + 1))
               [ -n "$SCHEMA_AUDIT_FAILED_LIST" ] && SCHEMA_AUDIT_FAILED_LIST+=","
               SCHEMA_AUDIT_FAILED_LIST+="${SCHEMA_AUDIT_QUERY_NAMES[$i]}" ;;
      error)   SCHEMA_AUDIT_ERROR_COUNT=$((SCHEMA_AUDIT_ERROR_COUNT + 1))
               [ -n "$SCHEMA_AUDIT_FAILED_LIST" ] && SCHEMA_AUDIT_FAILED_LIST+=","
               SCHEMA_AUDIT_FAILED_LIST+="${SCHEMA_AUDIT_QUERY_NAMES[$i]}" ;;
      psoff)   SCHEMA_AUDIT_PSOFF_COUNT=$((SCHEMA_AUDIT_PSOFF_COUNT + 1)) ;;
      skipped) SCHEMA_AUDIT_SKIPPED_COUNT=$((SCHEMA_AUDIT_SKIPPED_COUNT + 1))
               [ -n "$SCHEMA_AUDIT_FAILED_LIST" ] && SCHEMA_AUDIT_FAILED_LIST+=","
               SCHEMA_AUDIT_FAILED_LIST+="${SCHEMA_AUDIT_QUERY_NAMES[$i]}" ;;
    esac
  done

  if [ "$tables_combined_json" = "__REUSED__" ]; then
    :
  elif [ -z "$tables_combined_json" ] || \
       printf '%s' "$tables_combined_json" | grep -q "'count', NULL"; then
    local stub_err
    stub_err="${tables_combined_json:-JSON_OBJECT('count', NULL, 'error', 'tables_combined: no result')}"
    engine_expr="$stub_err"
    schemas_expr="$stub_err"
    top_tables_expr="$stub_err"
    frag_expr="$stub_err"
    idx_gt_data_expr="$stub_err"
    large_tables_expr="$stub_err"
  else
    engine_expr="JSON_EXTRACT($tables_combined_json, '\$.data_size_per_engine')"
    schemas_expr="JSON_EXTRACT($tables_combined_json, '\$.schemas_by_size')"
    top_tables_expr="JSON_EXTRACT($tables_combined_json, '\$.top_tables_by_size')"
    frag_expr="JSON_EXTRACT($tables_combined_json, '\$.table_fragmentation')"
    idx_gt_data_expr="JSON_EXTRACT($tables_combined_json, '\$.indexes_larger_than_data')"
    large_tables_expr="JSON_EXTRACT($tables_combined_json, '\$.large_tables')"
  fi

  mysql_session <<SQL > "$file"
SELECT JSON_OBJECT(
  'collected_at', '$ts',
  'audit_timeout_sec', $timeout_sec,
  'checks', JSON_OBJECT(
    'data_size_per_engine',         $engine_expr,
    'schemas_by_size',              $schemas_expr,
    'top_tables_by_size',           $top_tables_expr,
    'tables_without_primary_keys',  $no_pk,
    'auto_increment_usage',         $auto_inc,
    'table_fragmentation',          $frag_expr,
    'full_table_scans',             $full_scans,
    'unused_indexes',               $unused,
    'redundant_indexes',            $duplicate,
    'indexes_larger_than_data',     $idx_gt_data_expr,
    'large_tables',                 $large_tables_expr,
    'tables_near_index_limit',      $near_idx_limit,
    'tables_near_column_limit',     $near_col_limit,
    'triggers',                     $triggers,
    'foreign_keys',                 $foreign_keys
  )
);
SQL
}

write_security_json() {
  local file="$1"

  local ignore_csv="${IGNORE_USERS_CSV:-$DEFAULT_IGNORE_USERS}"
  local ignore_inline=""
  if [ -n "$ignore_csv" ]; then
    local validated
    validated=$(parse_ignore_users "$ignore_csv") || return 1
    local u quoted=""
    while IFS= read -r u; do
      [ -n "$u" ] || continue
      [ -n "$quoted" ] && quoted+=","
      quoted+="'$u'"
    done <<< "$validated"
    ignore_inline="$quoted"
  fi
  local user_filter
  if [ -n "$ignore_inline" ]; then
    user_filter="user NOT IN ($ignore_inline)"
  else
    user_filter="1=1"
  fi

  local cred_filter="$user_filter"
  if [ -z "${IGNORE_USERS_CSV:-}" ]; then
    local d cred_inline=""
    local -a defaults
    IFS=',' read -ra defaults <<< "$DEFAULT_IGNORE_USERS"
    for d in "${defaults[@]}"; do
      [ "$d" = "root" ] && continue
      cred_inline+="${cred_inline:+,}'$d'"
    done
    if [ -n "$cred_inline" ]; then
      cred_filter="user NOT IN ($cred_inline)"
    else
      cred_filter="1=1"
    fi
  fi
  cred_filter="$cred_filter AND account_locked = 'N'"
  local unlocked="(user, host) IN (SELECT user, host FROM mysql.user WHERE account_locked = 'N')"

  local role_closure="WITH RECURSIVE rc (u, h, ru, rh) AS (
      SELECT TO_USER, TO_HOST, FROM_USER, FROM_HOST FROM mysql.role_edges
      UNION
      SELECT rc.u, rc.h, e.FROM_USER, e.FROM_HOST FROM rc
        JOIN mysql.role_edges e ON e.TO_USER = rc.ru AND e.TO_HOST = rc.rh)"
  _has_priv() {
    printf "(%s = 'Y' OR (user, host) IN (%s
      SELECT rc.u, rc.h FROM rc JOIN mysql.user r ON r.user = rc.ru AND r.host = rc.rh
      WHERE r.%s = 'Y'))" "$1" "$role_closure" "$1"
  }
  _priv_obj() {
    printf '%s' "JSON_OBJECT('count', COUNT(*), 'users', JSON_ARRAYAGG(JSON_OBJECT('user', mu.user, 'host', mu.host,
      'via', IF(mu.$1 = 'Y', NULL, ($role_closure
        SELECT GROUP_CONCAT(DISTINCT rc.ru ORDER BY rc.ru SEPARATOR ', ')
        FROM rc JOIN mysql.user r ON r.user = rc.ru AND r.host = rc.rh
        WHERE rc.u = mu.user AND rc.h = mu.host AND r.$1 = 'Y')))))"
  }
  local rds_master_filter="(user, host) NOT IN ($role_closure SELECT rc.u, rc.h FROM rc WHERE rc.ru = 'rds_superuser_role')"
  case "${CONN_HOST:-}|${VERSION_COMMENT:-}" in
    *.rds.amazonaws.com\|*|*aws.amazon.com/rds*)
      rds_master_filter="$rds_master_filter AND (user, host) NOT IN (SELECT m.user, m.host FROM mysql.user m WHERE m.Grant_priv = 'Y' AND m.Create_user_priv = 'Y' AND m.user <> 'rdsadmin')"
      ;;
  esac

  local q_users_template="
SELECT JSON_OBJECT('count', cnt,
  'users', IFNULL((SELECT JSON_ARRAYAGG(JSON_OBJECT('user', user, 'host', host))
                   FROM ({SUBQUERY} LIMIT $DEFAULT_USER_LIMIT) lim), JSON_ARRAY()))
FROM (SELECT COUNT(*) AS cnt FROM ({SUBQUERY}) c) summary;"

  local s_pwd_eq="SELECT user, host FROM mysql.user
    WHERE authentication_string = CONCAT('*', UPPER(SHA1(UNHEX(SHA1(user)))))
      AND $cred_filter"
  local s_empty_pwd="SELECT user, host FROM mysql.user
    WHERE authentication_string = '' AND user <> ''
      AND plugin NOT IN ('auth_socket','unix_socket') AND $cred_filter"
  local s_native="SELECT user, host FROM mysql.user
    WHERE plugin = 'mysql_native_password' AND $cred_filter"
  local s_empty_plugin="SELECT user, host FROM mysql.user
    WHERE plugin = '' AND $cred_filter"
  local s_super
  s_super="SELECT user, host FROM mysql.user
    WHERE $(_has_priv Super_priv) AND account_locked = 'N' AND $user_filter"
  [ -z "${IGNORE_USERS_CSV:-}" ] && s_super="$s_super AND $rds_master_filter"
  local dyn_privs="'BINLOG_ADMIN','REPLICATION_SLAVE_ADMIN','GROUP_REPLICATION_ADMIN',
                   'CONNECTION_ADMIN','SET_USER_ID','SYSTEM_VARIABLES_ADMIN','BACKUP_ADMIN',
                   'SET_ANY_DEFINER','ALLOW_NONEXISTENT_DEFINER','ROLE_ADMIN','SYSTEM_USER',
                   'ENCRYPTION_KEY_ADMIN','PERSIST_RO_VARIABLES_ADMIN','AUDIT_ADMIN',
                   'AUTHENTICATION_POLICY_ADMIN'"
  local s_dynamic="SELECT user, host FROM mysql.user
    WHERE (user, host) IN ($role_closure
             SELECT USER, HOST FROM mysql.global_grants WHERE PRIV IN ($dyn_privs)
             UNION
             SELECT rc.u, rc.h FROM rc JOIN mysql.global_grants g ON g.USER = rc.ru AND g.HOST = rc.rh
             WHERE g.PRIV IN ($dyn_privs))
      AND $unlocked AND $user_filter"
  [ -z "${IGNORE_USERS_CSV:-}" ] && s_dynamic="$s_dynamic AND $rds_master_filter"
  local s_anon="SELECT user, host FROM mysql.user WHERE user = ''"
  local s_wildcard
  s_wildcard="SELECT user, host FROM mysql.user
    WHERE host = '%' AND $(_has_priv Super_priv) AND $cred_filter"

  local q_validate_password="
SELECT JSON_OBJECT(
  'loaded',
    (EXISTS(SELECT 1 FROM information_schema.PLUGINS
             WHERE PLUGIN_NAME='validate_password' AND PLUGIN_STATUS='ACTIVE')
     OR EXISTS(SELECT 1 FROM mysql.component
             WHERE component_urn LIKE '%validate_password%')),
  'install_form',
    CASE
      WHEN EXISTS(SELECT 1 FROM mysql.component
                   WHERE component_urn LIKE '%validate_password%') THEN 'component'
      WHEN EXISTS(SELECT 1 FROM information_schema.PLUGINS
                   WHERE PLUGIN_NAME='validate_password' AND PLUGIN_STATUS='ACTIVE') THEN 'plugin'
      ELSE NULL END,
  'policy', COALESCE(
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='validate_password.policy'),
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='validate_password_policy')),
  'min_length', COALESCE(
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='validate_password.length'),
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='validate_password_length')),
  'mixed_case_count', COALESCE(
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='validate_password.mixed_case_count'),
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='validate_password_mixed_case_count')),
  'number_count', COALESCE(
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='validate_password.number_count'),
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='validate_password_number_count')),
  'special_char_count', COALESCE(
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='validate_password.special_char_count'),
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='validate_password_special_char_count')),
  'check_user_name', COALESCE(
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='validate_password.check_user_name'),
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='validate_password_check_user_name')));"

  local q_ssl_enforce="
SELECT JSON_OBJECT('require_secure_transport',
  (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='require_secure_transport'));"

  local q_risky_globals="
SELECT JSON_OBJECT(
  'local_infile',       (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='local_infile'),
  'secure_file_priv',   (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='secure_file_priv'),
  'skip_grant_tables', COALESCE(
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='skip_grant_tables'),
    IF(CURRENT_USER()='skip-grants user@skip-grants host','ON','OFF')),
  'general_log',        (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='general_log'));"

  local q_config_audit="
SELECT JSON_OBJECT(
  'test_schema_exists',     CAST(EXISTS(SELECT 1 FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='test') AS UNSIGNED),
  'daemon_memcached_status', (SELECT PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME='daemon_memcached'),
  'automatic_sp_privileges', (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='automatic_sp_privileges'),
  'bind_address',            (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='bind_address'),
  'have_ssl', COALESCE(
    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='have_ssl'),
    (SELECT IF(MAX(IF(VARIABLE_NAME='ssl_cert', VARIABLE_VALUE, NULL)) <> ''
               AND MAX(IF(VARIABLE_NAME='tls_version', VARIABLE_VALUE, NULL)) <> '', 'YES', 'DISABLED')
       FROM performance_schema.global_variables WHERE VARIABLE_NAME IN ('ssl_cert','tls_version'))),
  'log_error',               (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='log_error'),
  'log_error_verbosity',     (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='log_error_verbosity'),
  'port',                    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='port'),
  'skip_show_database',      (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='skip_show_database'),
  'sql_mode',                (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='sql_mode'));"

  local non_admin_filter="user NOT IN ('root','rdsadmin','rdsrepladmin','cloudsqladmin','mysql.sys','mysql.session','mysql.infoschema','mysql.pxc.sst.user') AND user <> '' AND account_locked = 'N' AND $rds_master_filter"
  local q_priv_audit
  q_priv_audit="
SELECT JSON_OBJECT(
  'non_admin_file_priv',         (SELECT $(_priv_obj File_priv) FROM mysql.user mu WHERE $(_has_priv File_priv) AND $non_admin_filter),
  'non_admin_process_priv',      (SELECT $(_priv_obj Process_priv) FROM mysql.user mu WHERE $(_has_priv Process_priv) AND $non_admin_filter
                                    AND CONCAT(mu.user, '@', mu.host) <> CURRENT_USER()),
  'non_admin_shutdown_priv',     (SELECT $(_priv_obj Shutdown_priv) FROM mysql.user mu WHERE $(_has_priv Shutdown_priv) AND $non_admin_filter),
  'non_admin_create_user_priv',  (SELECT $(_priv_obj Create_user_priv) FROM mysql.user mu WHERE $(_has_priv Create_user_priv) AND $non_admin_filter),
  'non_admin_grant_priv',        (SELECT $(_priv_obj Grant_priv) FROM mysql.user mu WHERE $(_has_priv Grant_priv) AND $non_admin_filter),
  'non_admin_repl_slave_priv',   (SELECT $(_priv_obj Repl_slave_priv) FROM mysql.user mu WHERE $(_has_priv Repl_slave_priv) AND $non_admin_filter),
  'non_admin_super_priv',        (SELECT $(_priv_obj Super_priv) FROM mysql.user mu WHERE $(_has_priv Super_priv) AND $non_admin_filter));"

  local q_password_policy="
SELECT JSON_OBJECT(
  'default_password_lifetime', (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='default_password_lifetime'),
  'password_history',          (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='password_history'),
  'password_reuse_interval',   (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='password_reuse_interval'),
  'password_require_current',  (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='password_require_current'));"

  local q_failed_login="
SELECT JSON_OBJECT(
  'connection_control_plugin', (SELECT PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME='CONNECTION_CONTROL'),
  'connection_control_component', EXISTS(SELECT 1 FROM mysql.component WHERE component_urn LIKE '%connection_control%'),
  'accounts_with_lockout', (SELECT COUNT(*) FROM mysql.user
      WHERE CAST(JSON_UNQUOTE(JSON_EXTRACT(User_attributes, '\$.Password_locking.failed_login_attempts')) AS UNSIGNED) > 0
        AND $cred_filter),
  'accounts_total', (SELECT COUNT(*) FROM mysql.user WHERE $cred_filter));"

  local q_tls_config="
SELECT JSON_OBJECT(
  'tls_version',       (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='tls_version'),
  'admin_tls_version', (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='admin_tls_version'));"

  local q_remote_ssl="
SELECT JSON_OBJECT(
  'count', (SELECT COUNT(*) FROM mysql.user
            WHERE host NOT IN ('localhost','127.0.0.1','::1')
              AND user <> ''
              AND user NOT IN ('mysql.sys','mysql.session','mysql.infoschema','mysql.pxc.sst.user')
              AND $cred_filter
              AND (ssl_type IS NULL OR ssl_type NOT IN ('ANY','X509','SPECIFIED'))));"

  local sec_pwd_eq sec_empty_pwd sec_native sec_empty_plugin sec_super sec_dynamic
  local sec_anon sec_wildcard sec_vp sec_ssl sec_globals sec_config sec_priv sec_remote_ssl
  if mysql_query "SELECT SHA1('')" >/dev/null 2>&1; then
    sec_pwd_eq=$(sql_value_from_query      "${q_users_template//\{SUBQUERY\}/$s_pwd_eq}"        "users_with_password_equal_username")
  else
    sec_pwd_eq="JSON_OBJECT('count', NULL, 'not_applicable', 'SHA1() is not available on this server, so no mysql_native_password hash can be tested')"
  fi
  sec_empty_pwd=$(sql_value_from_query     "${q_users_template//\{SUBQUERY\}/$s_empty_pwd}"     "users_with_empty_password")
  sec_native=$(sql_value_from_query        "${q_users_template//\{SUBQUERY\}/$s_native}"        "users_with_native_password_plugin")
  sec_empty_plugin=$(sql_value_from_query  "${q_users_template//\{SUBQUERY\}/$s_empty_plugin}"  "users_with_empty_auth_plugin")
  sec_super=$(sql_value_from_query         "${q_users_template//\{SUBQUERY\}/$s_super}"         "users_with_super_privilege")
  sec_dynamic=$(sql_value_from_query       "${q_users_template//\{SUBQUERY\}/$s_dynamic}"       "users_with_dynamic_admin_privs")
  sec_anon=$(sql_value_from_query          "${q_users_template//\{SUBQUERY\}/$s_anon}"          "anonymous_users")
  sec_wildcard=$(sql_value_from_query      "${q_users_template//\{SUBQUERY\}/$s_wildcard}"      "admins_with_wildcard_host")
  sec_vp=$(sql_value_from_query            "$q_validate_password"                                "validate_password")
  sec_ssl=$(sql_value_from_query           "$q_ssl_enforce"                                      "ssl_enforcement")
  sec_globals=$(sql_value_from_query       "$q_risky_globals"                                    "risky_globals")
  sec_config=$(sql_value_from_query        "$q_config_audit"                                     "config_audit")
  sec_priv=$(sql_value_from_query          "$q_priv_audit"                                       "priv_audit")
  sec_remote_ssl=$(sql_value_from_query    "$q_remote_ssl"                                       "remote_users_ssl")
  local sec_pw_policy sec_failed_login sec_tls
  sec_pw_policy=$(sql_value_from_query     "$q_password_policy"                                  "password_policy")
  sec_failed_login=$(sql_value_from_query  "$q_failed_login"                                     "failed_login_protection")
  sec_tls=$(sql_value_from_query           "$q_tls_config"                                       "tls_config")

  SEC_AUDIT_TOTAL=0; SEC_AUDIT_FAILED=()
  local _sv
  for _sv in "$sec_pwd_eq" "$sec_empty_pwd" "$sec_native" "$sec_empty_plugin" "$sec_super" "$sec_dynamic" "$sec_anon" "$sec_wildcard" "$sec_vp" "$sec_ssl" "$sec_globals" "$sec_config" "$sec_priv" "$sec_remote_ssl" "$sec_pw_policy" "$sec_failed_login" "$sec_tls"; do
    case "$_sv" in "JSON_OBJECT('count', NULL, 'not_applicable', '"*) continue ;; esac
    SEC_AUDIT_TOTAL=$((SEC_AUDIT_TOTAL + 1))
    case "$_sv" in
      "JSON_OBJECT('count', NULL, 'error', '"*)
        _sv="${_sv#"JSON_OBJECT('count', NULL, 'error', '"}"
        SEC_AUDIT_FAILED+=("${_sv%"')"}")
        ;;
    esac
  done

  local conn_host_sql="NULL"
  [ -n "${CONN_HOST:-}" ] && conn_host_sql="$(printf "'%s'" "$(sql_escape "$CONN_HOST")")"
  local host_sql="@@hostname"
  if [ "$REDACT" = "1" ]; then
    host_sql="'$(redact_host "${HOSTNAME_S:-}")'"
    [ -n "${CONN_HOST:-}" ] && conn_host_sql="'$(redact_host "$CONN_HOST")'"
  fi

  mysql_session <<SQL > "$file"
SELECT JSON_OBJECT(
  'collection_timestamp', DATE_FORMAT(SYSDATE(6), '%Y-%m-%dT%H:%i:%s.%fZ'),
  'host',               $host_sql,
  'connection_host',    $conn_host_sql,
  'mysql_version',      @@version,
  'schema_version',     1,
  'security_checks', JSON_OBJECT(
    'users_with_password_equal_username', $sec_pwd_eq,
    'users_with_empty_password',          $sec_empty_pwd,
    'users_with_native_password_plugin',  $sec_native,
    'users_with_empty_auth_plugin',       $sec_empty_plugin,
    'users_with_super_privilege',         $sec_super,
    'users_with_dynamic_admin_privs',     $sec_dynamic,
    'anonymous_users',                    $sec_anon,
    'admins_with_wildcard_host',          $sec_wildcard,
    'validate_password',                  $sec_vp,
    'ssl_enforcement',                    $sec_ssl,
    'risky_globals',                      $sec_globals,
    'config_audit',                       $sec_config,
    'priv_audit',                         $sec_priv,
    'remote_users_ssl',                   $sec_remote_ssl,
    'password_policy',                    $sec_pw_policy,
    'failed_login_protection',            $sec_failed_login,
    'tls_config',                         $sec_tls
  )
);
SQL
}

check_process_grant() {
  local what="${1:-This collection}" err
  err=$(mysql_query "SELECT 1 FROM information_schema.INNODB_METRICS LIMIT 1" 2>&1 >/dev/null) && return 0
  case "$err" in
    *1227*|*PROCESS*) ;;
    *) return 0 ;;
  esac
  local current_user grantee
  current_user=$(mysql_query "SELECT CURRENT_USER();" 2>/dev/null | tr -d '\n\r' || true)
  [ -z "$current_user" ] && current_user="<user>@<host>"
  grantee="$current_user"
  case "$current_user" in
    *@*) grantee="'${current_user%@*}'@'${current_user##*@}'" ;;
  esac
  {
    printf '\n%s┏%s┓%s\n' "$C_RED" "$RULE" "$C_RESET"
    printf '%s┃%s  %s⚠ %s cannot run — missing grant%s\n' "$C_RED" "$C_RESET" "$C_BOLD" "$what" "$C_RESET"
    printf '%s┃%s\n' "$C_RED" "$C_RESET"
    printf '%s┃%s  Connected as: %s\n' "$C_RED" "$C_RESET" "$current_user"
    printf '%s┃%s    • PROCESS — InnoDB metrics and engine status need it\n' "$C_RED" "$C_RESET"
    printf '%s┃%s\n' "$C_RED" "$C_RESET"
    printf '%s┃%s  Run this as a privileged user, then retry:\n' "$C_RED" "$C_RESET"
    printf '%s┃%s    %sGRANT PROCESS ON *.* TO %s;%s\n' "$C_RED" "$C_RESET" "$C_GREEN" "$grantee" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_RED" "$RULE" "$C_RESET"
  } >&2
  return 1
}

check_security_grants() {
  local current_user
  current_user=$(mysql_query "SELECT CURRENT_USER();" 2>/dev/null | tr -d '\n\r' || true)
  [ -z "$current_user" ] && current_user="<user>@<host>"
  local grantee="$current_user"
  case "$current_user" in
    *@*) grantee="'${current_user%@*}'@'${current_user##*@}'" ;;
  esac

  local missing=()
  local grants=()

  _sec_probe() {
    mysql_query "$1" >/dev/null 2>&1
  }

  if ! _sec_probe "SELECT 1 FROM mysql.user LIMIT 1"; then
    missing+=("mysql.user not readable — every user-list / privilege check needs this")
    grants+=("GRANT SELECT ON mysql.user TO $grantee;")
  fi

  if ! _sec_probe "SELECT 1 FROM mysql.global_grants LIMIT 1"; then
    missing+=("mysql.global_grants not readable — dynamic admin priv check needs this")
    grants+=("GRANT SELECT ON mysql.global_grants TO $grantee;")
  fi

  if ! _sec_probe "SELECT 1 FROM mysql.role_edges LIMIT 1"; then
    missing+=("mysql.role_edges not readable — role-presence check needs this")
    grants+=("GRANT SELECT ON mysql.role_edges TO $grantee;")
  fi

  if ! _sec_probe "SELECT 1 FROM mysql.component LIMIT 1"; then
    missing+=("mysql.component not readable — validate_password component check needs this")
    grants+=("GRANT SELECT ON mysql.component TO $grantee;")
  fi

  if [ ${#missing[@]} -eq 0 ]; then
    return 0
  fi

  {
    printf '\n%s┏%s┓%s\n' "$C_RED" "$RULE" "$C_RESET"
    printf '%s┃%s  %s⚠ Security audit cannot proceed — missing grants%s\n' \
      "$C_RED" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s  Connected as: %s%s%s\n' \
      "$C_RED" "$C_RESET" "$C_BOLD" "$current_user" "$C_RESET"
    printf '%s┃%s\n' "$C_RED" "$C_RESET"
    local m
    for m in "${missing[@]}"; do
      printf '%s┃%s    • %s\n' "$C_RED" "$C_RESET" "$m"
    done
    printf '%s┃%s\n' "$C_RED" "$C_RESET"
    printf '%s┃%s  Run these GRANT statements as a privileged user, then retry:\n' \
      "$C_RED" "$C_RESET"
    printf '%s┃%s\n' "$C_RED" "$C_RESET"
    local g
    for g in "${grants[@]}"; do
      printf '%s┃%s    %s%s%s\n' "$C_RED" "$C_RESET" "$C_GREEN" "$g" "$C_RESET"
    done
    printf '%s┃%s    %sFLUSH PRIVILEGES;%s\n' "$C_RED" "$C_RESET" "$C_GREEN" "$C_RESET"
    printf '%s┗%s┛%s\n\n' "$C_RED" "$RULE" "$C_RESET"
  } >&2
  return 1
}

determine_output_dir() {
  local dir="${OUTPUT_DIR:-$PWD}"
  mkdir -p "$dir"
  ( cd "$dir" && pwd )
}

timestamp() {
  date +%F_%H%M%S
}

run_oneshot_mode() {
  local out_dir ts host_tag
  out_dir=$(determine_output_dir)
  ts=$(timestamp)
  host_tag="${HOSTNAME_FILE:-mysql}"

  local f_status="$out_dir/mysql_global_status_${host_tag}_${ts}.json"
  local f_vars="$out_dir/mysql_global_variables_${host_tag}_${ts}.json"
  local f_checks="$out_dir/mysql_checks_${host_tag}_${ts}.json"
  local f_innodb_eng="$out_dir/mysql_innodb_engine_${host_tag}_${ts}.json"

  if [ "${DEFER_BUNDLE:-0}" = "1" ]; then
    local prior
    for prior in "$out_dir"/mysql_global_status_*.json \
                 "$out_dir"/mysql_global_variables_*.json \
                 "$out_dir"/mysql_checks_*.json \
                 "$out_dir"/mysql_innodb_engine_*.json; do
      [ -f "$prior" ] || continue
      case "$prior" in *time_series*) continue ;; esac
      rm -f "$prior"
    done
  fi

  printf '  %s[1/4]%s collecting global status...\n' "$C_DIM" "$C_RESET" >&2
  write_global_status_json "$f_status" || { printf '%sglobal status failed%s\n' "$C_RED" "$C_RESET" >&2; return 1; }
  printf '  %s[2/4]%s collecting global variables...\n' "$C_DIM" "$C_RESET" >&2
  write_global_variables_json "$f_vars" || { printf '%sglobal variables failed%s\n' "$C_RED" "$C_RESET" >&2; return 1; }
  printf '  %s[3/4]%s collecting perf + version checks...\n' "$C_DIM" "$C_RESET" >&2
  write_checks_json "$f_checks" || { rm -f "$f_checks"; printf '%schecks failed%s\n' "$C_RED" "$C_RESET" >&2; return 1; }
  printf '  %s[4/4]%s capturing InnoDB engine status...\n' "$C_DIM" "$C_RESET" >&2
  finalize_innodb_events "$out_dir" "$f_innodb_eng" || true

  if [ "${DEFER_BUNDLE:-0}" = "1" ]; then
    state_init "$out_dir"
    state_set "one_time_completed_at=$(now_iso)"
    {
      printf '\n  %s✓ JSON files written to%s %s  (bundle created at End collector)\n' "$C_GREEN" "$C_RESET" "$out_dir"
      printf '      %s%s%s\n'  "$C_DIM" "${f_status##*/}" "$C_RESET"
      printf '      %s%s%s\n'  "$C_DIM" "${f_vars##*/}"   "$C_RESET"
      printf '      %s%s%s\n'  "$C_DIM" "${f_checks##*/}" "$C_RESET"
      [ -f "$f_innodb_eng" ] && printf '      %s%s%s\n' "$C_DIM" "${f_innodb_eng##*/}" "$C_RESET"
      printf '\n'
    } >&2
    return 0
  fi

  local bundle="$out_dir/mysql_collector_${host_tag}_${ts}.tar.gz"
  local f_manifest="$out_dir/manifest.json"
  if ! write_manifest_json "$f_manifest" "oneshot" 2>/dev/null; then
    rm -f "$f_manifest"
    printf '\n  %s✗ manifest.json could not be written%s — bundle not written, loose JSONs kept in %s\n\n' \
      "$C_RED" "$C_RESET" "$out_dir" >&2
    return 1
  fi
  local -a tar_inputs=(
    "$(basename "$f_status")"
    "$(basename "$f_vars")"
    "$(basename "$f_checks")"
  )
  [ -f "$f_innodb_eng" ] && tar_inputs+=("$(basename "$f_innodb_eng")")
  [ -f "$f_manifest" ] && tar_inputs+=("manifest.json")
  if COPYFILE_DISABLE=1 tar -czf "$bundle.tmp" -C "$out_dir" "${tar_inputs[@]}" \
     && [ -f "$bundle.tmp" ] && mv -f "$bundle.tmp" "$bundle"; then
    rm -f "$f_status" "$f_vars" "$f_checks" "$f_innodb_eng" "$f_manifest"

    local size size_bytes
    size="$(file_size_human "$bundle")"
    size_bytes=$(stat -f%z "$bundle" 2>/dev/null || stat -c%s "$bundle" 2>/dev/null || echo 0)
    state_init "$out_dir"
    state_set \
      "one_time_completed_at=$(now_iso)" \
      "one_time_size_bytes=$size_bytes" \
      "last_bundle=$bundle"
    {
      printf '\n  %s✓ Bundle created%s\n' "$C_GREEN" "$C_RESET"
      printf '    %s%s%s   %s(%s)%s\n\n' "$C_BOLD" "$bundle" "$C_RESET" "$C_DIM" "${size:-?}" "$C_RESET"
    } >&2
    echo "$bundle"
    return 0
  fi

  rm -f "$bundle.tmp" 2>/dev/null || true
  printf '\n  %s✗ bundle creation failed%s — loose JSONs kept in %s\n\n' \
    "$C_RED" "$C_RESET" "$out_dir" >&2
  return 1
}

_take_pair_snapshot() {
  local out_dir="$1" snap_num="$2"
  local snap_dir="$out_dir/snap${snap_num}"
  mkdir -p "$snap_dir"
  write_global_status_json    "$snap_dir/mysql_global_status.json"    || return 1
  write_global_variables_json "$snap_dir/mysql_global_variables.json" || return 1
  write_checks_json           "$snap_dir/mysql_checks.json"           || return 1
  finalize_innodb_events "$snap_dir" "$snap_dir/mysql_innodb_engine.json" >/dev/null 2>&1 || true
  return 0
}

_pair_extract_uptime() {
  local snap_dir="$1"
  local f="$snap_dir/mysql_global_status.json"
  [ -f "$f" ] || { echo ""; return; }
  python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    print(int(float(d.get("Uptime", 0))))
except Exception:
    print("")
' "$f" 2>/dev/null || echo ""
}

_pair_write_manifest() {
  local out_dir="$1"
  state_init "$out_dir"
  local snap1_at snap2_at restart_flag duration_sec
  snap1_at="$(state_get one_time_first_snap_at)"
  snap2_at="$(state_get one_time_second_snap_at)"
  restart_flag="$(state_get one_time_pair_restart_warning)"
  duration_sec="$(state_get one_time_pair_duration_sec)"
  [ -z "$restart_flag" ] && restart_flag=0
  local bundled_at; bundled_at=$(now_iso)
  cat > "$out_dir/manifest.json" <<EOF
{
  "collector_version": "$MC_VERSION",
  "collector_kind":    "$MC_KIND",
  "mode":              "oneshot_pair",
  "snap1_at":          "${snap1_at}",
  "snap2_at":          "${snap2_at}",
  "duration_sec":      ${duration_sec:-0},
  "restart_between_snaps": $([ "$restart_flag" = "1" ] && echo true || echo false),
  "bundled_at":        "${bundled_at}",
  "schema_versions": {
    "manifest": 2
  }
}
EOF
}

_pair_build_bundle() {
  local out_dir="$1"
  local host_tag ts bundle
  host_tag="${HOSTNAME_FILE:-mysql}"
  ts=$(timestamp)
  bundle="$out_dir/mysql_collector_pair_${host_tag}_${ts}.tar.gz"

  _pair_write_manifest "$out_dir"

  if [ ! -d "$out_dir/snap1" ] || [ ! -d "$out_dir/snap2" ]; then
    echo "_pair_build_bundle: missing snap1 or snap2 dir under $out_dir" >&2
    return 1
  fi
  local -a audits=()
  local af
  while IFS= read -r af; do
    [ -n "$af" ] && audits+=("$af")
  done < <(_loose_audit_files "$out_dir")
  if COPYFILE_DISABLE=1 tar -czf "$bundle.tmp" -C "$out_dir" snap1 snap2 manifest.json \
       ${audits[@]+"${audits[@]}"} 2>/dev/null \
     && [ -f "$bundle.tmp" ] && mv -f "$bundle.tmp" "$bundle"; then
    rm -rf "$out_dir/snap1" "$out_dir/snap2"
    rm -f "$out_dir/manifest.json"
    for af in ${audits[@]+"${audits[@]}"}; do
      rm -f "$out_dir/$af"
    done
    echo "$bundle"
    return 0
  fi
  rm -f "$bundle.tmp" 2>/dev/null || true
  echo "_pair_build_bundle: tar failed" >&2
  return 1
}

run_oneshot_pair_start() {
  local duration_sec="${1:-86400}"
  local out_dir ts host_tag
  out_dir=$(determine_output_dir) || return 1
  ts=$(timestamp)
  host_tag="${HOSTNAME_FILE:-mysql}"

  printf '\n  %s[1/2]%s taking snap 1...\n' "$C_DIM" "$C_RESET" >&2
  if ! _take_pair_snapshot "$out_dir" 1; then
    printf '  %s✗ snap 1 failed%s\n' "$C_RED" "$C_RESET" >&2
    rm -rf "$out_dir/snap1"
    return 1
  fi

  local persistent_cnf="$out_dir/auth.cnf"
  if [ -n "${CONN_DEFAULTS_FILE:-}" ] && [ -f "$CONN_DEFAULTS_FILE" ]; then
    cp "$CONN_DEFAULTS_FILE" "$persistent_cnf"
    chmod 600 "$persistent_cnf"
  else
    printf '  %s✗ no credentials available for the background scheduler%s\n' "$C_RED" "$C_RESET" >&2
    rm -rf "$out_dir/snap1"
    return 1
  fi

  state_init "$out_dir"
  state_set \
    "one_time_mode=pair" \
    "one_time_pair_duration_sec=${duration_sec}" \
    "one_time_first_snap_at=$(now_iso)" \
    "one_time_second_snap_at=" \
    "one_time_completed_at=" \
    "one_time_pair_restart_warning="

  local pidfile="$out_dir/mysql_collector_pair_${host_tag}_${ts}.pid"
  local -a child_args=(
    --mode=pair-finalizer
    --defaults-file="$persistent_cnf"
    --output-dir="${OUTPUT_ROOT:-$out_dir}"
  )
  [ -n "${CONN_HOST:-}" ] && child_args+=(--host="$CONN_HOST")
  [ -n "${CONN_USER:-}" ] && child_args+=(--user="$CONN_USER")
  [ "$REDACT" = "1" ] && child_args+=(--redact)

  _detach_prefix
  PAIR_DURATION_SEC="$duration_sec" \
  PAIR_PIDFILE="$pidfile" \
    nohup ${DETACH_PREFIX[@]+"${DETACH_PREFIX[@]}"} "$SCRIPT_PATH" "${child_args[@]}" </dev/null \
      > "$out_dir/pair_finalizer.log" 2>&1 &
  local pid=$!
  disown 2>/dev/null || true

  echo "$pid" > "$pidfile"
  state_set "one_time_pair_pid=$pid" "one_time_pair_pidfile=$pidfile"

  local _due_epoch _due_at
  _due_epoch=$(( $(date +%s) + duration_sec ))
  _due_at=$(date -r "$_due_epoch" '+%a %H:%M' 2>/dev/null || date -d "@$_due_epoch" '+%a %H:%M' 2>/dev/null || true)
  printf '  %s[2/2]%s background scheduler started   %spid %d · snap 2 in %s%s%s\n' \
    "$C_DIM" "$C_RESET" "$C_DIM" "$pid" "$(_fmt_seconds_short "$duration_sec")" \
    "${_due_at:+ (at $_due_at)}" "$C_RESET" >&2
  printf '  %s✓ pair started%s — quit anytime; the bundle finalizes automatically\n' \
    "$C_GREEN" "$C_RESET" >&2
  return 0
}

_pair_finalizer_cleanup() {
  if [ -n "${PAIR_CLEANUP_DIR:-}" ]; then
    rm -f "$PAIR_CLEANUP_DIR/auth.cnf" 2>/dev/null || true
  fi
  if [ -n "${PAIR_CLEANUP_PIDFILE:-}" ]; then
    rm -f "$PAIR_CLEANUP_PIDFILE" 2>/dev/null || true
  fi
  return 0
}

pair_finalizer_main() {
  local out_dir="${OUTPUT_DIR:-${OUTPUT_ROOT:-$PWD}}"
  local duration_sec="${PAIR_DURATION_SEC:-86400}"
  local pidfile="${PAIR_PIDFILE:-}"

  if [ -n "$pidfile" ]; then echo $$ > "$pidfile"; fi

  PAIR_CLEANUP_DIR="$out_dir"
  PAIR_CLEANUP_PIDFILE="$pidfile"
  trap '_pair_finalizer_cleanup' EXIT

  PAIR_TERM_REQUESTED=0
  trap 'PAIR_TERM_REQUESTED=1' TERM INT

  local sleep_chunk=60
  [ "$duration_sec" -lt "$sleep_chunk" ] && sleep_chunk="$duration_sec"
  local start_epoch elapsed=0 _sleep_pid
  start_epoch=$(date +%s)
  while [ "$elapsed" -lt "$duration_sec" ] && [ "$PAIR_TERM_REQUESTED" -eq 0 ]; do
    sleep "$sleep_chunk" &
    _sleep_pid=$!
    wait "$_sleep_pid" || true
    kill "$_sleep_pid" 2>/dev/null || true
    elapsed=$(( $(date +%s) - start_epoch ))
  done

  trap - TERM INT
  state_init "$out_dir"

  if ! _take_pair_snapshot "$out_dir" 2; then
    rm -f "$pidfile"
    state_set "one_time_pair_pid=" "one_time_pair_pidfile="
    exit 1
  fi
  state_set "one_time_second_snap_at=$(now_iso)"

  local snap2_uptime actual_elapsed restart_flag=0
  snap2_uptime=$(_pair_extract_uptime "$out_dir/snap2")
  actual_elapsed=$(( $(date +%s) - start_epoch ))
  if [ -n "$snap2_uptime" ] && [ "$snap2_uptime" -lt "$actual_elapsed" ]; then
    restart_flag=1
  fi
  state_set "one_time_pair_restart_warning=$restart_flag"

  local bundle size_bytes
  bundle=$(_pair_build_bundle "$out_dir") || exit 1
  size_bytes=$(stat -f%z "$bundle" 2>/dev/null || stat -c%s "$bundle" 2>/dev/null || echo 0)
  state_set \
    "one_time_completed_at=$(now_iso)" \
    "one_time_size_bytes=$size_bytes" \
    "one_time_pair_pid=" \
    "one_time_pair_pidfile=" \
    "last_bundle=$bundle"

  rm -f "$out_dir/auth.cnf"
  rm -f "$pidfile"
  rm -f "$out_dir/pair_finalizer.log"
  exit 0
}

pair_finalize_now() {
  local out_dir="${OUTPUT_DIR:-$PWD}"
  state_init "$out_dir"
  local pid pidfile
  pid="$(state_get one_time_pair_pid)"
  pidfile="$(state_get one_time_pair_pidfile)"

  if [ -n "$pid" ] && collector_pid "$pid"; then
    printf '  %s→ signalling bg finalizer (pid %d) to take snap 2 now...%s\n' \
      "$C_DIM" "$pid" "$C_RESET" >&2
    kill -TERM "$pid" 2>/dev/null || true
    local i
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 \
             21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 \
             41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 \
             61 62 63 64 65 66 67 68 69 70 71 72 73 74 75 76 77 78 79 80 \
             81 82 83 84 85 86 87 88 89 90; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
      printf '  %s⚠ bg finalizer did not exit within 90s — killing%s\n' \
        "$C_YELLOW" "$C_RESET" >&2
      kill -KILL "$pid" 2>/dev/null || true
      rm -f "$out_dir/auth.cnf"
    fi
  else
    printf '  %s⚠ background scheduler not running — taking snap 2 inline%s\n' \
      "$C_YELLOW" "$C_RESET" >&2
    if ! _take_pair_snapshot "$out_dir" 2; then
      printf '  %s✗ snap 2 failed%s\n' "$C_RED" "$C_RESET" >&2
      return 1
    fi
    state_set "one_time_second_snap_at=$(now_iso)"
    local snap2_uptime restart_flag=0 elapsed
    snap2_uptime=$(_pair_extract_uptime "$out_dir/snap2")
    elapsed=$(_iso_elapsed_sec "$(state_get one_time_first_snap_at)")
    if [ -n "$snap2_uptime" ] && [ "$elapsed" -gt 0 ] && [ "$snap2_uptime" -lt "$elapsed" ]; then
      restart_flag=1
    fi
    state_set "one_time_pair_restart_warning=$restart_flag"
    local bundle size_bytes
    bundle=$(_pair_build_bundle "$out_dir") || return 1
    size_bytes=$(stat -f%z "$bundle" 2>/dev/null || stat -c%s "$bundle" 2>/dev/null || echo 0)
    state_set \
      "one_time_completed_at=$(now_iso)" \
      "one_time_size_bytes=$size_bytes" \
      "one_time_pair_pid=" \
      "one_time_pair_pidfile=" \
      "last_bundle=$bundle"
    rm -f "$out_dir/auth.cnf"
  fi
  [ -n "$(state_get one_time_completed_at)" ] && rm -f "$out_dir/pair_finalizer.log"
  return 0
}

launch_background_sampler() {
  local interval="$1" duration="$2"

  if [ -z "${OUTPUT_DIR:-}" ]; then
    printf '\n  %s✗%s no active source — pick %s[7]%s Reconnect to set up a target, or %s[9]%s Add another source\n' \
      "$C_RED" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET" >&2
    return 1
  fi

  if [ -z "${CONN_DEFAULTS_FILE:-}" ] || [ ! -f "$CONN_DEFAULTS_FILE" ]; then
    printf '\n  %s⚠ Credentials no longer available — re-enter to continue%s\n\n' \
      "$C_YELLOW" "$C_RESET" >&2
    if ! connection_wizard; then
      printf '  %s✗%s connection wizard did not complete — cancelling background launch\n' \
        "$C_RED" "$C_RESET" >&2
      return 1
    fi
    hydrate_conn_host_from_defaults
    if ! run_capability_probe; then
      printf '  %s✗%s could not connect with the new credentials\n' "$C_RED" "$C_RESET" >&2
      return 1
    fi
  fi

  local child_cred_dir child_cnf
  child_cred_dir=$(mktemp -d -t mysql_collector_child.XXXXXX) || return 1
  chmod 700 "$child_cred_dir"
  echo "$$" > "$child_cred_dir/owner.pid"
  child_cnf="$child_cred_dir/.my.cnf"
  cp "$CONN_DEFAULTS_FILE" "$child_cnf"
  chmod 600 "$child_cnf"

  local -a child_args=(
    --mode=timeseries
    --defaults-file="$child_cnf"
    --output-dir="${OUTPUT_ROOT:-$OUTPUT_DIR}"
    --interval="$interval"
    --cleanup-self-cred
  )
  [ -n "${CONN_HOST:-}" ] && child_args+=(--host="$CONN_HOST")
  [ -n "${CONN_USER:-}" ] && child_args+=(--user="$CONN_USER")
  [ "$REDACT" = "1" ] && child_args+=(--redact)
  [ -n "$duration" ] && child_args+=(--duration="$duration")

  _detach_prefix
  nohup ${DETACH_PREFIX[@]+"${DETACH_PREFIX[@]}"} "$SCRIPT_PATH" "${child_args[@]}" </dev/null >/dev/null 2>&1 &
  local pid=$!
  disown 2>/dev/null || true
  echo "$pid" > "$child_cred_dir/owner.pid"

  local waited=0 found=0
  while [ "$waited" -lt 30 ]; do
    for pf in "$OUTPUT_DIR"/mysql_collector_time_series_*.pid; do
      [ -f "$pf" ] || continue
      found=1
      break
    done
    [ "$found" -eq 1 ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
    waited=$((waited + 1))
  done

  if [ "$found" -eq 1 ] && kill -0 "$pid" 2>/dev/null; then
    printf '\n  %s✓ background sampler started%s  pid %s\n' "$C_GREEN" "$C_RESET" "$pid" >&2
    printf '  %sCollects into %s%s\n' "$C_DIM" "$OUTPUT_DIR" "$C_RESET" >&2
    printf '  %s[1] shows live samples, [8] ends the collector and builds the bundle%s\n' "$C_DIM" "$C_RESET" >&2
    return 0
  fi
  printf '\n  %s✗ background sampler failed to start%s (child exited during setup)\n' \
    "$C_RED" "$C_RESET" >&2
  printf '  %sCheck connectivity / grants and try again.%s\n' "$C_DIM" "$C_RESET" >&2
  return 1
}

_live_samples() {
  local nd="$1" iv="${2:-}"
  if [ -z "$nd" ] || [ ! -s "$nd" ]; then
    printf '\n  No samples yet — the first one lands within %s. ' "$(_fmt_seconds_short "${iv:-60}")" >&2
    read -r -p "Press Enter to return. " _ || true
    return 0
  fi
  printf '\n  %s● Live samples%s — every %s, newest at the bottom.  %sCtrl-C to return.%s\n\n' \
    "$C_GREEN" "$C_RESET" "$(_fmt_seconds_short "${iv:-60}")" "$C_DIM" "$C_RESET" >&2
  printf '  %s%-10s %10s %9s %11s %9s %11s%s\n' "$C_BOLD" "time" "queries/s" "running" "connected" \
    "BP hit" "deadlocks" "$C_RESET" >&2
  local _prev_int; _prev_int=$(trap -p INT)
  trap ':' INT
  tail -n 5 -f "$nd" 2>/dev/null | {
    local line ts up q tr tc rr rd dl t
    local p_up="" p_q="" p_rr="" p_rd="" p_dl="" qps hit ddl
    while IFS= read -r line; do
      ts=""; up=""; q=""; tr=""; tc=""; rr=""; rd=""; dl=""
      [[ $line =~ \"ts\":\"([^\"]+)\" ]] && ts="${BASH_REMATCH[1]}"
      [[ $line =~ \"uptime\":([0-9]+) ]] && up="${BASH_REMATCH[1]}"
      [[ $line =~ \"Questions\":\"([0-9]+)\" ]] && q="${BASH_REMATCH[1]}"
      [[ $line =~ \"Threads_running\":\"([0-9]+)\" ]] && tr="${BASH_REMATCH[1]}"
      [[ $line =~ \"Threads_connected\":\"([0-9]+)\" ]] && tc="${BASH_REMATCH[1]}"
      [[ $line =~ \"Innodb_buffer_pool_read_requests\":\"([0-9]+)\" ]] && rr="${BASH_REMATCH[1]}"
      [[ $line =~ \"Innodb_buffer_pool_reads\":\"([0-9]+)\" ]] && rd="${BASH_REMATCH[1]}"
      [[ $line =~ \"deadlocks\":[[:space:]]*([0-9]+) ]] && dl="${BASH_REMATCH[1]}"
      [ -n "$ts" ] || continue
      t="$(_fmt_local_ts "$ts")"; t="${t#* }"
      qps="-"; hit="-"; ddl="-"
      if [ -n "$p_up" ] && [ -n "$up" ] && [ "$up" -gt "$p_up" ] && [ -n "$q" ] && [ -n "$p_q" ] && [ "$q" -ge "$p_q" ]; then
        local x=$(( (q - p_q) * 10 / (up - p_up) ))
        qps="$((x / 10)).$((x % 10))"
      fi
      if [ -n "$p_rr" ] && [ -n "$rr" ] && [ -n "$rd" ] && [ -n "$p_rd" ] && [ "$rr" -gt "$p_rr" ]; then
        local dr=$(( rr - p_rr )) dd=$(( rd - p_rd ))
        [ "$dd" -lt 0 ] && dd=0
        local h=$(( (dr - dd) * 10000 / dr ))
        hit="$(printf '%d.%02d%%' $((h / 100)) $((h % 100)))"
      fi
      if [ -n "$p_dl" ] && [ -n "$dl" ] && [ "$dl" -ge "$p_dl" ]; then
        ddl=$(( dl - p_dl ))
      fi
      printf '  %-10s %10s %9s %11s %9s %11s\n' "$t" "$qps" "${tr:--}" "${tc:--}" "$hit" "$ddl" >&2
      p_up="$up"; p_q="$q"; p_rr="$rr"; p_rd="$rd"; p_dl="$dl"
    done
  } || true
  eval "${_prev_int:-trap - INT}"
}

_detach_prefix() {
  DETACH_PREFIX=()
  if command -v setsid >/dev/null 2>&1; then
    DETACH_PREFIX=(setsid)
  elif command -v perl >/dev/null 2>&1; then
    DETACH_PREFIX=(perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or die "exec: $!\n"')
  fi
}

_source_has_finalize_work() {
  local dir="$1"
  [ -d "$dir" ] || return 1
  local p pid_val
  for p in "$dir"/mysql_collector_time_series_*.pid "$dir"/mysql_collector_pair_*.pid; do
    [ -f "$p" ] || continue
    pid_val=$(cat "$p" 2>/dev/null || true)
    [ -n "$pid_val" ] && kill -0 "$pid_val" 2>/dev/null && return 0
  done
  for p in "$dir"/mysql_global_status_*.json \
           "$dir"/mysql_global_variables_*.json \
           "$dir"/mysql_checks_*.json \
           "$dir"/mysql_schema_*.json \
           "$dir"/mysql_security_*.json; do
    [ -f "$p" ] || continue
    case "$p" in *time_series*) continue ;; esac
    return 0
  done
  for p in "$dir"/mysql_global_status_time_series_*.ndjson "$dir"/mysql_global_status_time_series_*.ndjson.gz; do
    [ -f "$p" ] && return 0
  done
  [ -d "$dir/snap1" ] && return 0
  for p in "$dir"/mysql_collector_time_series_*.tar.gz; do
    [ -f "$p" ] || continue
    local pb
    for pb in "$dir"/mysql_collector_pair_*.tar.gz; do
      [ -f "$pb" ] && return 0
    done
  done
  return 1
}

print_reattach_hint() {
  local out_dir="$1"
  local pid="${2:-}"
  local root="${OUTPUT_ROOT:-$out_dir}"
  {
    printf '  %sTo return to this session later:%s\n\n' "$C_BOLD" "$C_RESET"
    printf '      %scd %q%s\n' "$C_GREEN" "$root" "$C_RESET"
    printf '      %s%q%s\n\n'  "$C_GREEN" "$SCRIPT_PATH" "$C_RESET"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      printf '  %sShortcut — skip the chooser and jump straight to the%s\n' "$C_DIM" "$C_RESET"
      printf '  %spassword prompt for this sampler:%s\n\n' "$C_DIM" "$C_RESET"
      printf '      %s%q --attach=%s%s\n\n' "$C_GREEN" "$SCRIPT_PATH" "$pid" "$C_RESET"
    else
      printf '  %sShortcut — skip the chooser and resume this saved%s\n' "$C_DIM" "$C_RESET"
      printf '  %ssession against the same target:%s\n\n' "$C_DIM" "$C_RESET"
      printf '      %s%q --attach=%q%s\n\n' "$C_GREEN" "$SCRIPT_PATH" "$out_dir" "$C_RESET"
    fi
  } >&2
}

_source_has_any_artifact() {
  local dir="$1"
  [ -d "$dir" ] || return 1
  _source_has_finalize_work "$dir" && return 0
  local p
  for p in "$dir"/mysql_collector_*.tar.gz; do
    [ -f "$p" ] && return 0
  done
  return 1
}

finalize_session() {
  local quiet="${1:-}"

  local subs=() d
  if [ -d "${OUTPUT_ROOT:-}" ]; then
    for d in "$OUTPUT_ROOT"/*/; do
      [ -d "$d" ] || continue
      [ -f "${d}.collector_state.json" ] || continue
      _source_has_finalize_work "${d%/}" || continue
      subs+=("${d%/}")
    done
  fi

  if [ "${#subs[@]}" -ge 2 ] && [ "$quiet" != "quiet" ]; then
    _finalize_multi_source "$quiet" "${subs[@]}"
    return $?
  fi
  if [ "${#subs[@]}" -eq 1 ]; then
    _finalize_one_source "${subs[0]}" "$quiet"
    return $?
  fi

  local dir="${OUTPUT_DIR:-$PWD}"
  [ -d "$dir" ] || return 0
  _finalize_one_source "$dir" "$quiet"
}

_package_dead_ts_samples() {
  local dir="$1" nd suffix pf pid bundle f rc=1
  for nd in "$dir"/mysql_global_status_time_series_*.ndjson "$dir"/mysql_global_status_time_series_*.ndjson.gz; do
    [ -f "$nd" ] || continue
    suffix="$(basename "$nd")"
    suffix="${suffix#mysql_global_status_time_series_}"
    suffix="${suffix%.gz}"
    suffix="${suffix%.ndjson}"
    pf="$dir/mysql_collector_time_series_${suffix}.pid"
    pid="$(cat "$pf" 2>/dev/null || true)"
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && continue
    case "$nd" in *.gz) ;; *) gzip -f "$nd" 2>/dev/null || continue; nd="$nd.gz" ;; esac
    local files=("$(basename "$nd")")
    for f in "mysql_global_variables_time_series_${suffix}.json" \
             "mysql_checks_time_series_${suffix}.json" \
             "mysql_top_queries_time_series_${suffix}.json"; do
      [ -f "$dir/$f" ] && files+=("$f")
    done
    if [ -f "$dir/.innodb_events_work.ndjson" ] \
       && finalize_innodb_events "$dir" "$dir/mysql_innodb_engine_time_series_${suffix}.json" 2>/dev/null \
       && [ -f "$dir/mysql_innodb_engine_time_series_${suffix}.json" ]; then
      files+=("mysql_innodb_engine_time_series_${suffix}.json")
    elif [ -f "$dir/mysql_innodb_engine_time_series_${suffix}.json" ]; then
      files+=("mysql_innodb_engine_time_series_${suffix}.json")
    fi
    if write_manifest_json "$dir/manifest.json" "timeseries" 2>/dev/null && [ -f "$dir/manifest.json" ]; then
      files+=("manifest.json")
    else
      rm -f "$dir/manifest.json"
      printf '\n  %s✗ manifest.json could not be written%s — samples kept in %s for the next run\n\n' \
        "$C_RED" "$C_RESET" "$dir" >&2
      FINALIZE_LAST_PENDING="$dir"
      continue
    fi
    bundle="$dir/mysql_collector_time_series_${suffix}.tar.gz"
    if COPYFILE_DISABLE=1 tar -czf "$bundle.tmp" -C "$dir" "${files[@]}" 2>/dev/null \
       && mv -f "$bundle.tmp" "$bundle"; then
      for f in "${files[@]}"; do rm -f "$dir/$f"; done
      rm -f "$pf" "$dir/mysql_collector_time_series_${suffix}.state"
      state_init "$dir" 2>/dev/null || true
      state_set "ts_completed_at=$(now_iso)" "last_bundle=$bundle"
      printf '\n  %s✓ bundled samples left by a stopped sampler%s  %s\n' \
        "$C_GREEN" "$C_RESET" "$(basename "$bundle")" >&2
      rc=0
    else
      rm -f "$bundle.tmp" 2>/dev/null || true
    fi
  done
  return "$rc"
}

_prompt_pending_audits() {
  local dir="$1"

  state_init "$dir" 2>/dev/null || true

  local sec_done sch_done
  sec_done="$(state_get security_completed_at)"
  sch_done="$(state_get schema_audit_completed_at)"

  local pa_skip_singles=0

  if [ -z "$sec_done" ] && [ -z "$sch_done" ]; then
    while [ -z "$sec_done" ] && [ -z "$sch_done" ]; do
      {
        printf '\n%s┏%s┓%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
        printf '%s┃%s  %sPending audits before finalize%s\n' \
          "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
        printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
        printf '%s┃%s  %s⚠%s  %s[Security]%s audit not run yet\n' \
          "$C_YELLOW" "$C_RESET" "$C_MAGENTA" "$C_RESET" "$C_MAGENTA" "$C_RESET"
        printf '%s┃%s  %s⚠%s  %s[Schema]%s   audit not run yet\n' \
          "$C_YELLOW" "$C_RESET" "$C_CYAN" "$C_RESET" "$C_CYAN" "$C_RESET"
        printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
        printf '%s┃%s    [1]  run %sSecurity%s audit now\n' \
          "$C_YELLOW" "$C_RESET" "$C_MAGENTA" "$C_RESET"
        printf '%s┃%s    [2]  run %sSchema%s   audit now\n' \
          "$C_YELLOW" "$C_RESET" "$C_CYAN" "$C_RESET"
        printf '%s┃%s    [a]  run both (security first) (default)\n' "$C_YELLOW" "$C_RESET"
        printf '%s┃%s    [n]  skip, finalize as-is\n' "$C_YELLOW" "$C_RESET"
        printf '%s┃%s    [c]  cancel — back to main menu\n' "$C_YELLOW" "$C_RESET"
        printf '%s┗%s┛%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
      } >&2
      local pa_answer
      read -r -p "  Choice [a]: " pa_answer
      case "${pa_answer:-a}" in
        1)
          if run_security_audit; then
            printf '  %s(security audit completed)%s\n' "$C_GREEN" "$C_RESET" >&2
          else
            printf '  %s(security audit not completed)%s\n' "$C_YELLOW" "$C_RESET" >&2
          fi
          sec_done="$(state_get security_completed_at)"
          ;;
        2)
          MC_RUN_SCHEMA_DEFAULTS=1 run_schema_audit \
            && printf '  %s(schema audit completed)%s\n' "$C_GREEN" "$C_RESET" >&2 \
            || printf '  %s(schema audit not completed)%s\n' "$C_YELLOW" "$C_RESET" >&2
          sch_done="$(state_get schema_audit_completed_at)"
          ;;
        a|A)
          if run_security_audit; then
            printf '  %s(security audit completed)%s\n' "$C_GREEN" "$C_RESET" >&2
          else
            printf '  %s(security audit not completed)%s\n' "$C_YELLOW" "$C_RESET" >&2
          fi
          sec_done="$(state_get security_completed_at)"
          MC_RUN_SCHEMA_DEFAULTS=1 run_schema_audit \
            && printf '  %s(schema audit completed)%s\n' "$C_GREEN" "$C_RESET" >&2 \
            || printf '  %s(schema audit not completed)%s\n' "$C_YELLOW" "$C_RESET" >&2
          sch_done="$(state_get schema_audit_completed_at)"
          break
          ;;
        n|N) pa_skip_singles=1; break ;;
        c|C)
          printf '  %s(finalize cancelled — back to main menu)%s\n' "$C_DIM" "$C_RESET" >&2
          return 2
          ;;
      esac
    done
  fi

  if [ -z "$sec_done" ] && [ "$pa_skip_singles" = "0" ]; then
    {
      printf '\n%s┏%s┓%s\n' "$C_MAGENTA" "$RULE" "$C_RESET"
      printf '%s┃%s  %s⚠ Security audit hasn'\''t been run this session%s\n' \
        "$C_MAGENTA" "$C_RESET" "$C_BOLD" "$C_RESET"
      printf '%s┃%s\n' "$C_MAGENTA" "$C_RESET"
      printf '%s┃%s  Run now before finalizing?\n' "$C_MAGENTA" "$C_RESET"
      printf '%s┃%s\n' "$C_MAGENTA" "$C_RESET"
      printf '%s┃%s    [y]  yes, run now, then continue\n' "$C_MAGENTA" "$C_RESET"
      printf '%s┃%s    [n]  no, finalize without it\n' "$C_MAGENTA" "$C_RESET"
      printf '%s┃%s    [c]  cancel — back to main menu\n' "$C_MAGENTA" "$C_RESET"
      printf '%s┗%s┛%s\n' "$C_MAGENTA" "$RULE" "$C_RESET"
    } >&2
    while true; do
      local sec_answer
      read -r -p "  Choice [Y]: " sec_answer || { echo >&2; sec_answer=c; }
      case "${sec_answer:-y}" in
        y|Y|yes|Yes|YES)
          if run_security_audit; then
            printf '  %s(security audit completed — continuing finalize)%s\n' "$C_GREEN" "$C_RESET" >&2
          else
            printf '  %s(security audit not completed — continuing finalize without it)%s\n' \
              "$C_YELLOW" "$C_RESET" >&2
          fi
          break
          ;;
        n|N) break ;;
        c|C)
          printf '  %s(finalize cancelled — back to main menu)%s\n' "$C_DIM" "$C_RESET" >&2
          return 2
          ;;
      esac
    done
  fi

  if [ -z "$sch_done" ] && [ "$pa_skip_singles" = "0" ]; then
    {
      printf '\n%s┏%s┓%s\n' "$C_CYAN" "$RULE" "$C_RESET"
      printf '%s┃%s  %s⚠ Schema audit hasn'\''t been run this session%s\n' \
        "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
      printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
      printf '%s┃%s  Run now before finalizing?\n' "$C_CYAN" "$C_RESET"
      printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
      printf '%s┃%s    [y]  yes, run with default 120 s per-query timeout\n' "$C_CYAN" "$C_RESET"
      printf '%s┃%s    [n]  no, finalize without it\n' "$C_CYAN" "$C_RESET"
      printf '%s┃%s    [c]  cancel — back to main menu\n' "$C_CYAN" "$C_RESET"
      printf '%s┗%s┛%s\n' "$C_CYAN" "$RULE" "$C_RESET"
    } >&2
    while true; do
      local sch_answer
      read -r -p "  Choice [Y]: " sch_answer || { echo >&2; sch_answer=c; }
      case "${sch_answer:-y}" in
        y|Y|yes|Yes|YES)
          MC_RUN_SCHEMA_DEFAULTS=1 run_schema_audit \
            && printf '  %s(schema audit completed — continuing finalize)%s\n' "$C_GREEN" "$C_RESET" >&2 \
            || printf '  %s(schema audit not completed — continuing finalize without it)%s\n' "$C_YELLOW" "$C_RESET" >&2
          break
          ;;
        n|N) break ;;
        c|C)
          printf '  %s(finalize cancelled — back to main menu)%s\n' "$C_DIM" "$C_RESET" >&2
          return 2
          ;;
      esac
    done
  fi
  return 0
}

_finalize_one_source() {
  local dir="$1"
  local quiet="${2:-}"
  [ -d "$dir" ] || return 0

  local had_work=0
  local emit_summary="${EMIT_FINALIZE_SUMMARY:-1}"
  FINALIZE_LAST_PENDING=""

  if [ "$quiet" != "quiet" ] && [ "${QUIET_SEC_PROMPT:-0}" != "1" ] \
     && [ "${MC_RUN_FINALIZE_PROMPTS:-1}" != "0" ] \
     && [ "$dir" = "${OUTPUT_DIR:-}" ] && [ -t 0 ]; then
    local _pa_rc=0
    _prompt_pending_audits "$dir" || _pa_rc=$?
    [ "$_pa_rc" -eq 2 ] && return 2
  fi

  local pid_path live_pid=""
  for pid_path in "$dir"/mysql_collector_time_series_*.pid; do
    [ -f "$pid_path" ] || continue
    local _candidate
    _candidate=$(cat "$pid_path" 2>/dev/null || true)
    if [ -n "$_candidate" ] && collector_pid "$_candidate"; then
      live_pid="$_candidate"
      break
    fi
  done
  if [ -n "$live_pid" ]; then
    printf '\n  %s→ stopping sampler in%s %s  %spid %s%s\n' \
      "$C_YELLOW" "$C_RESET" "$dir" "$C_DIM" "$live_pid" "$C_RESET" >&2
    kill -TERM "$live_pid" 2>/dev/null || true
    local i
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
      kill -0 "$live_pid" 2>/dev/null || break
      sleep 1
    done
    if kill -0 "$live_pid" 2>/dev/null; then
      printf '  %s! still alive after 15s — force-killing%s\n' "$C_YELLOW" "$C_RESET" >&2
      kill_sampler_hard "$live_pid"
    fi
    had_work=1
  fi

  _package_dead_ts_samples "$dir" && had_work=1

  local session_bundle="" sb_rc=0
  session_bundle="$(bundle_session_artifacts "$dir")" || sb_rc=$?
  [ -n "$session_bundle" ] && had_work=1
  [ "$sb_rc" = 3 ] && FINALIZE_LAST_PENDING="$dir"

  if [ -z "$session_bundle" ] && [ "$sb_rc" != 3 ]; then
    local pb
    for pb in "$dir"/mysql_collector_pair_*.tar.gz; do
      [ -f "$pb" ] || continue
      if [ -z "$session_bundle" ] || [ "$pb" -nt "$session_bundle" ]; then
        session_bundle="$pb"
      fi
    done
  fi

  local ts_bundle="" tb
  for tb in "$dir"/mysql_collector_time_series_*.tar.gz; do
    [ "$sb_rc" != 3 ] || break
    [ -f "$tb" ] || continue
    if [ -z "$ts_bundle" ] || [ "$tb" -nt "$ts_bundle" ]; then
      ts_bundle="$tb"
    fi
  done

  local final_bundle
  final_bundle="$(merge_session_and_ts_bundles "$session_bundle" "$ts_bundle" "$dir")"
  [ -n "$final_bundle" ] && had_work=1

  FINALIZE_LAST_BUNDLE="$final_bundle"
  FINALIZE_LAST_SESSION_BUNDLE="$session_bundle"
  FINALIZE_LAST_TS_BUNDLE="$ts_bundle"

  if [ "$emit_summary" = "1" ]; then
    if [ "$had_work" = "1" ] || [ -n "$final_bundle" ]; then
      [ -n "${FINALIZE_LAST_PENDING:-}" ] || printf '\n  %s✓ Collector ended.%s\n' "$C_GREEN" "$C_RESET" >&2
      local -a ship=()
      if [ -n "$final_bundle" ] && [ -f "$final_bundle" ]; then
        ship+=("$final_bundle")
      else
        [ -n "$session_bundle" ] && [ -f "$session_bundle" ] && ship+=("$session_bundle")
        [ -n "$ts_bundle" ]      && [ -f "$ts_bundle" ]      && ship+=("$ts_bundle")
      fi
      local b
      for b in ${ship[@]+"${ship[@]}"}; do
        _print_bundle_summary "$b"
        printf 'Upload this bundle for analysis: %s\n' "$b"
      done
      echo >&2
    elif [ "$quiet" != "quiet" ] && [ -z "${FINALIZE_LAST_PENDING:-}" ]; then
      local _last_bundle=""
      _last_bundle="$(state_get last_bundle 2>/dev/null || true)"
      if [ -z "$_last_bundle" ] || [ ! -f "$_last_bundle" ]; then
        for _last_bundle in "$dir"/mysql_collector_*.tar.gz; do
          [ -f "$_last_bundle" ] || continue
          case "$_last_bundle" in *time_series*) continue ;; esac
        done
        [ -f "$_last_bundle" ] || _last_bundle=""
      fi
      if [ -n "$_last_bundle" ] && [ -f "$_last_bundle" ]; then
        printf '\n  %sNothing new to bundle — last bundle is already on disk:%s\n' \
          "$C_DIM" "$C_RESET" >&2
        printf 'Upload this bundle for analysis: %s\n\n' "$_last_bundle" >&2
      else
        printf '\n  %s(nothing to finalize)%s\n' "$C_DIM" "$C_RESET" >&2
      fi
    fi
    [ -z "${FINALIZE_LAST_PENDING:-}" ] || \
      printf '\n  %s✗ Not finished:%s collected files in %s are not in a bundle yet (manifest.json could not be written).\n    They are kept; pick [8] again once the cause is fixed.\n\n' \
        "$C_RED" "$C_RESET" "$FINALIZE_LAST_PENDING" >&2
  fi
}

_print_bundle_summary() {
  local b="$1" list items="" nd samples first last span=""
  [ -f "$b" ] || return 0
  list="$(tar -tzf "$b" 2>/dev/null)" || return 0
  if printf '%s\n' "$list" | grep -q '^snap2/'; then
    items="paired snapshot ✓"
  elif printf '%s\n' "$list" | grep -Eq '^mysql_global_status_[^/]*\.json$' \
       && ! printf '%s\n' "$list" | grep -Eq '^mysql_global_status_time_series_[^/]*\.json$'; then
    items="one-time snapshot ✓"
  else
    items="one-time snapshot ✗"
  fi
  if printf '%s\n' "$list" | grep -q 'mysql_security_'; then items="$items · security audit ✓"; else items="$items · security audit ✗"; fi
  if printf '%s\n' "$list" | grep -q 'mysql_schema_'; then items="$items · schema audit ✓"; else items="$items · schema audit ✗"; fi
  nd="$(printf '%s\n' "$list" | grep -E 'time_series.*\.ndjson(\.gz)?$' | head -1)"
  if [ -n "$nd" ]; then
    local raw
    case "$nd" in
      *.gz) raw="$(tar -xzOf "$b" "$nd" 2>/dev/null | gzip -cd 2>/dev/null || true)" ;;
      *)    raw="$(tar -xzOf "$b" "$nd" 2>/dev/null || true)" ;;
    esac
    samples="$(printf '%s\n' "$raw" | grep -c '"ts"' || true)"
    first="$(printf '%s\n' "$raw" | head -1 | sed -n 's/.*"uptime":\([0-9]*\).*/\1/p')"
    last="$(printf '%s\n' "$raw" | { grep '"ts"' || true; } | tail -1 | sed -n 's/.*"uptime":\([0-9]*\).*/\1/p')"
    if [ -n "$first" ] && [ -n "$last" ] && [ "$last" -gt "$first" ]; then
      span=" over $(_fmt_seconds_short $((last - first)))"
    fi
    if [ "${samples:-0}" -gt 0 ] 2>/dev/null; then
      items="$items · time series ✓ ${samples} samples${span}"
    else
      items="$items · time series ✓"
    fi
  else
    items="$items · time series ✗"
  fi
  {
    printf '\n  %sBundle%s     %s   %s(%s)%s\n' "$C_BOLD" "$C_RESET" "${b##*/}" "$C_DIM" "$(file_size_human "$b")" "$C_RESET"
    printf '  %sFolder%s     %s\n' "$C_BOLD" "$C_RESET" "$(dirname "$b")"
    printf '  %sContains%s   %s\n\n' "$C_BOLD" "$C_RESET" "$items"
  } >&2
}

_finalize_multi_source() {
  local quiet="$1"
  shift
  local subs=("$@")
  local n="${#subs[@]}"

  {
    printf '\n%s┏%s┓%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
    printf '%s┃%s  %sEnd collector and finalize%s — %d source%s detected\n' \
      "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET" "$n" "$([ "$n" -eq 1 ] && echo "" || echo "s")"
    printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
    local i=1 d name state_sec state_one pid_path samp_state
    for d in "${subs[@]}"; do
      name="$(basename "$d")"
      state_sec="?"; state_one="?"
      [ -f "$d/.collector_state.json" ] && {
        state_sec=$(grep -E '"security_completed_at"' "$d/.collector_state.json" 2>/dev/null \
                    | grep -q "null" && echo "○" || echo "●")
        state_one=$(grep -E '"one_time_completed_at"' "$d/.collector_state.json" 2>/dev/null \
                    | grep -q "null" && echo "○" || echo "●")
      }
      samp_state="—"
      for pid_path in "$d"/mysql_collector_time_series_*.pid; do
        [ -f "$pid_path" ] || continue
        local pid_val
        pid_val=$(cat "$pid_path" 2>/dev/null || true)
        if [ -n "$pid_val" ] && kill -0 "$pid_val" 2>/dev/null; then
          samp_state="${C_GREEN}sampler running${C_RESET}"
        fi
      done
      printf '%s┃%s  [%d] %s%s%s   perf %s · sec %s · %s\n' \
        "$C_YELLOW" "$C_RESET" "$i" "$C_BOLD" "$name" "$C_RESET" "$state_one" "$state_sec" "$samp_state"
      i=$((i + 1))
    done
    printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s  Pick which to stop:\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s    a single number (e.g. 1) — that source only\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s    %sa%s — stop all sources at once\n' "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s    %sc%s — cancel\n' "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
  } >&2

  local pick
  read -r -p "  Pick: " pick

  local -a chosen=()
  case "$pick" in
    c|C|"")
      printf '  %s(cancelled)%s\n' "$C_DIM" "$C_RESET" >&2
      return 2
      ;;
    a|A)
      chosen=("${subs[@]}")
      ;;
    *)
      if printf '%s' "$pick" | grep -Eq '^[0-9]+$' \
         && [ "$pick" -ge 1 ] && [ "$pick" -le "$n" ]; then
        chosen=("${subs[$((10#$pick - 1))]}")
      else
        printf '  %s(unrecognized — try a number from the list, [a], or [c])%s\n' \
          "$C_YELLOW" "$C_RESET" >&2
        return 2
      fi
      ;;
  esac

  local -a all_bundles=() pending=()
  local s
  for s in "${chosen[@]}"; do
    EMIT_FINALIZE_SUMMARY=0 QUIET_SEC_PROMPT=1 \
      _finalize_one_source "$s" "$quiet"
    [ -n "${FINALIZE_LAST_PENDING:-}" ] && pending+=("$FINALIZE_LAST_PENDING")
    if [ -n "$FINALIZE_LAST_BUNDLE" ] && [ -f "$FINALIZE_LAST_BUNDLE" ]; then
      all_bundles+=("$FINALIZE_LAST_BUNDLE")
    else
      [ -n "$FINALIZE_LAST_SESSION_BUNDLE" ] && all_bundles+=("$FINALIZE_LAST_SESSION_BUNDLE")
      [ -n "$FINALIZE_LAST_TS_BUNDLE" ]      && all_bundles+=("$FINALIZE_LAST_TS_BUNDLE")
    fi
  done

  if [ "${#all_bundles[@]}" -gt 0 ]; then
    [ "${#pending[@]}" -gt 0 ] || printf '\n  %s✓ Collector ended.%s\n' "$C_GREEN" "$C_RESET" >&2
    local b
    for b in "${all_bundles[@]}"; do
      _print_bundle_summary "$b"
      printf 'Upload this bundle for analysis: %s\n' "$b"
    done
    echo >&2
  elif [ "${#pending[@]}" -eq 0 ]; then
    printf '\n  %s(nothing to finalize)%s\n' "$C_DIM" "$C_RESET" >&2
  fi
  local pd
  for pd in ${pending[@]+"${pending[@]}"}; do
    printf '\n  %s✗ Not finished:%s collected files in %s are not in a bundle yet (manifest.json could not be written).\n    They are kept; pick [8] again once the cause is fixed.\n' \
      "$C_RED" "$C_RESET" "$pd" >&2
  done
}

merge_session_and_ts_bundles() {
  local session_bundle="$1"
  local ts_bundle="$2"
  local dir="$3"

  if [ -z "$session_bundle" ] && [ -z "$ts_bundle" ]; then
    return 0
  fi
  if [ -z "$session_bundle" ]; then echo "$ts_bundle"; return 0; fi
  if [ -z "$ts_bundle" ]; then       echo "$session_bundle"; return 0; fi

  local tmp tmp_ts
  tmp="$(mktemp -d "${dir}/_merge.XXXXXX")" || return 0
  tmp_ts="$(mktemp -d "${dir}/_merge_ts.XXXXXX")" || { rm -rf "$tmp"; return 0; }
  if ! tar -xzf "$session_bundle" -C "$tmp" 2>/dev/null \
     || ! tar -xzf "$ts_bundle"     -C "$tmp_ts" 2>/dev/null; then
    rm -rf "$tmp" "$tmp_ts"
    return 0
  fi
  if [ -f "$tmp_ts/manifest.json" ]; then
    mv -f "$tmp_ts/manifest.json" "$tmp/manifest_timeseries.json"
  fi
  local tf
  for tf in "$tmp_ts"/*; do
    [ -f "$tf" ] || continue
    mv -f "$tf" "$tmp/"
  done
  rm -rf "$tmp_ts"

  local -a all=()
  local f
  for f in "$tmp"/*; do
    [ -e "$f" ] || continue
    all+=("$(basename "$f")")
  done

  if [ "${#all[@]}" -eq 0 ]; then
    rm -rf "$tmp"
    return 0
  fi

  local unified="$session_bundle"
  if COPYFILE_DISABLE=1 tar -czf "$unified.tmp" -C "$tmp" "${all[@]}" 2>/dev/null \
     && mv -f "$unified.tmp" "$unified"; then
    rm -f "$ts_bundle"
    rm -rf "$tmp"
    echo "$unified"
    return 0
  fi

  rm -rf "$tmp"
  rm -f "$unified.tmp" 2>/dev/null
  return 0
}

bundle_session_artifacts() {
  local dir="$1"
  [ -d "$dir" ] || return 0

  local -a precheck=()
  local f
  for f in "$dir"/mysql_global_status_*.json \
           "$dir"/mysql_global_variables_*.json \
           "$dir"/mysql_checks_*.json \
           "$dir"/mysql_security_*.json \
           "$dir"/mysql_schema_*.json \
           "$dir"/mysql_top_queries_*.json; do
    [ -f "$f" ] || continue
    case "$f" in *time_series*) continue ;; esac
    precheck+=("$f")
  done
  [ "${#precheck[@]}" -gt 0 ] || return 0

  state_init "$dir" 2>/dev/null || true
  local _session_id _host_tag
  _session_id="$(state_get session_id)"
  [ -z "$_session_id" ] && _session_id="$(timestamp)"
  _host_tag="$(state_get host_used)"
  [ -z "$_host_tag" ] && _host_tag="${HOSTNAME_FILE:-mysql}"
  local _prior_innodb _kept_innodb=""
  if [ ! -f "$dir/.innodb_events_work.ndjson" ]; then
    for _prior_innodb in "$dir"/mysql_innodb_engine_*.json; do
      [ -f "$_prior_innodb" ] || continue
      case "$_prior_innodb" in *time_series*) continue ;; esac
      _kept_innodb=1
    done
  fi
  if [ -z "$_kept_innodb" ]; then
    for _prior_innodb in "$dir"/mysql_innodb_engine_*.json; do
      [ -f "$_prior_innodb" ] || continue
      case "$_prior_innodb" in *time_series*) continue ;; esac
      rm -f "$_prior_innodb"
    done
    finalize_innodb_events "$dir" "$dir/mysql_innodb_engine_${_host_tag}_${_session_id}.json" 2>/dev/null || true
  fi
  if ! write_manifest_json "$dir/manifest.json" "oneshot" 2>/dev/null; then
    rm -f "$dir/manifest.json"
    printf '\n  %s✗ manifest.json could not be written%s — bundle not written, loose files kept in %s\n\n' \
      "$C_RED" "$C_RESET" "$dir" >&2
    return 3
  fi

  local -a files=()
  local base
  for f in "$dir"/mysql_global_status_*.json \
           "$dir"/mysql_global_variables_*.json \
           "$dir"/mysql_checks_*.json \
           "$dir"/mysql_schema_*.json \
           "$dir"/mysql_security_*.json \
           "$dir"/mysql_top_queries_*.json \
           "$dir"/mysql_innodb_engine_*.json \
           "$dir"/manifest.json; do
    [ -f "$f" ] || continue
    case "$f" in *time_series*) continue ;; esac
    base="$(basename "$f")"
    files+=("$base")
  done

  [ "${#files[@]}" -gt 0 ] || return 0

  state_init "$dir" 2>/dev/null || true
  local session_id host_tag
  session_id="$(state_get session_id)"
  [ -z "$session_id" ] && session_id="$(timestamp)"
  host_tag="$(state_get host_used)"
  [ -z "$host_tag" ] && host_tag="${HOSTNAME_FILE:-mysql}"

  local bundle="$dir/mysql_collector_${host_tag}_${session_id}.tar.gz"

  local stage
  stage="$(mktemp -d "${dir}/_session.XXXXXX")" || return 0
  if [ -f "$bundle" ]; then
    tar -xzf "$bundle" -C "$stage" 2>/dev/null || true
  fi
  for base in "${files[@]}"; do
    cp -p "$dir/$base" "$stage/$base" 2>/dev/null || true
  done

  local -a staged=()
  local sf
  for sf in "$stage"/*; do
    [ -f "$sf" ] || continue
    staged+=("$(basename "$sf")")
  done
  if [ "${#staged[@]}" -eq 0 ]; then
    rm -rf "$stage"
    return 0
  fi

  if COPYFILE_DISABLE=1 tar -czf "$bundle.tmp" -C "$stage" "${staged[@]}" 2>/dev/null \
     && [ -f "$bundle.tmp" ] && mv -f "$bundle.tmp" "$bundle"; then
    rm -rf "$stage"
    for base in "${files[@]}"; do
      rm -f "$dir/$base"
    done
    state_set "last_bundle=$bundle"
    echo "$bundle"
    return 0
  fi
  rm -rf "$stage"
  rm -f "$bundle.tmp" 2>/dev/null
  return 0
}

TS_OUTPUT_DIR=""
TS_TIMESTAMP=""
TS_NDJSON_PATH=""
TS_PIDFILE=""
TS_STATEFILE=""
TS_CRED_DIR=""
TS_FINALIZED=0
TS_STOP=0
TS_FILES_FOR_TAR=()

_loose_audit_files() {
  local dir="$1" f
  for f in "$dir"/mysql_security_*.json "$dir"/mysql_schema_*.json \
           "$dir"/mysql_top_queries_*.json; do
    [ -s "$f" ] || continue
    case "$f" in *time_series*) continue ;; esac
    [ "$(tail -c 64 "$f" | tr -d '[:space:]' | tail -c 1)" = "}" ] || continue
    basename "$f"
  done
}

ts_finalize() {
  [ "$TS_FINALIZED" -eq 1 ] && return 0
  TS_FINALIZED=1
  TS_STOP=1

  if [ -n "$TS_NDJSON_PATH" ] && [ -f "$TS_NDJSON_PATH" ]; then
    gzip -f "$TS_NDJSON_PATH" 2>/dev/null || true
    TS_FILES_FOR_TAR+=("$(basename "$TS_NDJSON_PATH").gz")
  fi

  if [ -n "$TS_OUTPUT_DIR" ] && [ -n "$TS_TIMESTAMP" ]; then
    local _top_path="$TS_OUTPUT_DIR/mysql_top_queries_time_series_${TS_HOST_TAG:-mysql}_${TS_TIMESTAMP}.json"
    if write_top_queries_json "$_top_path" 2>/dev/null && [ -f "$_top_path" ]; then
      TS_FILES_FOR_TAR+=("$(basename "$_top_path")")
    fi
    local _inn_path="$TS_OUTPUT_DIR/mysql_innodb_engine_time_series_${TS_HOST_TAG:-mysql}_${TS_TIMESTAMP}.json"
    if finalize_innodb_events "$TS_OUTPUT_DIR" "$_inn_path" 2>/dev/null && [ -f "$_inn_path" ]; then
      TS_FILES_FOR_TAR+=("$(basename "$_inn_path")")
    fi
  fi

  if [ -n "$TS_OUTPUT_DIR" ]; then
    local _af
    while IFS= read -r _af; do
      [ -n "$_af" ] && TS_FILES_FOR_TAR+=("$_af")
    done < <(_loose_audit_files "$TS_OUTPUT_DIR")
  fi

  local ts_manifest_failed=0
  if [ -n "$TS_OUTPUT_DIR" ]; then
    if write_manifest_json "$TS_OUTPUT_DIR/manifest.json" "timeseries" 2>/dev/null \
       && [ -f "$TS_OUTPUT_DIR/manifest.json" ]; then
      TS_FILES_FOR_TAR+=("manifest.json")
    else
      rm -f "$TS_OUTPUT_DIR/manifest.json"
      ts_manifest_failed=1
    fi
  fi

  if [ "$ts_manifest_failed" = 1 ]; then
    printf '\n  %s✗ manifest.json could not be written%s — bundle not written, loose files kept for the next run\n\n' \
      "$C_RED" "$C_RESET" >&2
  elif [ -n "$TS_OUTPUT_DIR" ] && [ -n "$TS_TIMESTAMP" ] && [ "${#TS_FILES_FOR_TAR[@]}" -gt 0 ]; then
    local bundle="$TS_OUTPUT_DIR/mysql_collector_time_series_${TS_HOST_TAG:-mysql}_${TS_TIMESTAMP}.tar.gz"
    if COPYFILE_DISABLE=1 tar -czf "$bundle.tmp" -C "$TS_OUTPUT_DIR" "${TS_FILES_FOR_TAR[@]}" 2>/dev/null \
       && [ -f "$bundle.tmp" ] && mv -f "$bundle.tmp" "$bundle"; then
      local f
      for f in "${TS_FILES_FOR_TAR[@]}"; do
        rm -f "$TS_OUTPUT_DIR/$f"
      done
      local size
      size="$(file_size_human "$bundle")"
      state_init "$TS_OUTPUT_DIR"
      state_set \
        "ts_completed_at=$(now_iso)" \
        "last_bundle=$bundle"
      {
        printf '\n  %s✓ Bundle created%s\n' "$C_GREEN" "$C_RESET"
        printf '    %s%s%s   %s(%s)%s\n\n' "$C_BOLD" "$bundle" "$C_RESET" "$C_DIM" "${size:-?}" "$C_RESET"
      } >&2
    else
      rm -f "$bundle.tmp" 2>/dev/null || true
      printf '\n  %s✗ bundle creation failed%s — loose files kept for the next run\n\n' \
        "$C_RED" "$C_RESET" >&2
    fi
  fi

  release_pidfile "$TS_PIDFILE"
  [ -n "$TS_STATEFILE" ] && [ -f "$TS_STATEFILE" ] && rm -f "$TS_STATEFILE"
  if [ -n "$TS_CRED_DIR" ] && [ -d "$TS_CRED_DIR" ]; then
    rm -rf "$TS_CRED_DIR"
  fi
  if [ "$CLEANUP_SELF_CRED" = "1" ] && [ -n "${CONN_DEFAULTS_FILE:-}" ]; then
    local cnf_dir
    cnf_dir="$(dirname "$CONN_DEFAULTS_FILE")"
    if [ -d "$cnf_dir" ] && [[ "$cnf_dir" == */mysql_collector_child.* ]]; then
      rm -rf "$cnf_dir"
    fi
  fi
}

ts_handle_signal() {
  TS_STOP=1
  echo "" >&2
  echo "mysql_collector: signal received, finalizing..." >&2
}

now_iso() {
  if [ -n "${EPOCHREALTIME:-}" ]; then
    local s="${EPOCHREALTIME%.*}"
    local us="${EPOCHREALTIME#*.}"
    us="${us:0:3}"
    date -u -r "$s" "+%Y-%m-%dT%H:%M:%S.${us}Z" 2>/dev/null || \
      date -u "+%Y-%m-%dT%H:%M:%S.000Z"
  else
    date -u "+%Y-%m-%dT%H:%M:%S.000Z"
  fi
}

_fmt_local_ts() {
  local s="${1:-}"
  [ -z "$s" ] && return 0
  local base="${s%.*}"
  base="${base%Z}"
  local epoch=""
  epoch=$(date -d "${base}Z" "+%s" 2>/dev/null)
  [ -z "$epoch" ] && epoch=$(date -j -u -f "%Y-%m-%dT%H:%M:%S" "$base" "+%s" 2>/dev/null)
  if [ -n "$epoch" ]; then
    date -r "$epoch" "+%Y-%m-%d %H:%M:%S" 2>/dev/null \
      || date -d "@$epoch" "+%Y-%m-%d %H:%M:%S" 2>/dev/null \
      || echo "$s"
  else
    echo "$s"
  fi
}

_iso_elapsed_sec() {
  local s="${1:-}" base epoch
  if [ -z "$s" ]; then echo 0; return 0; fi
  base="${s%.*}"
  base="${base%Z}"
  epoch=$(date -d "${base}Z" "+%s" 2>/dev/null)
  [ -z "$epoch" ] && epoch=$(date -j -u -f "%Y-%m-%dT%H:%M:%S" "$base" "+%s" 2>/dev/null)
  case "$epoch" in
    ''|*[!0-9]*) echo 0; return 0 ;;
  esac
  echo $(( $(date +%s) - epoch ))
}

_fetch_innodb_snapshot() {
  local runner="$1"
  local out rc
  _build_mysql_arg_array
  _MYSQL_ARGS+=("--connect-timeout=5" "-A" "-s" "-N" "--raw"
                "-e" "SELECT $INNODB_SNAPSHOT_SQL;")
  if [ -n "$runner" ]; then
    out=$($runner mysql ${_MYSQL_ARGS[@]+"${_MYSQL_ARGS[@]}"} 2>/dev/null); rc=$?
  else
    out=$(mysql ${_MYSQL_ARGS[@]+"${_MYSQL_ARGS[@]}"} 2>/dev/null); rc=$?
  fi
  if [ "$rc" -ne 0 ] || [ -z "$out" ]; then
    printf 'null'
  else
    printf '%s' "$out"
  fi
}

TS_LAST_UPTIME=0
SAMPLE_QUERY_TIMEOUT_SEC=10
write_ndjson_sample() {
  local file="$1"
  local ts
  ts="$(now_iso)"

  local runner=""
  if command -v gtimeout >/dev/null 2>&1; then runner="gtimeout $SAMPLE_QUERY_TIMEOUT_SEC"
  elif command -v timeout >/dev/null 2>&1; then runner="timeout $SAMPLE_QUERY_TIMEOUT_SEC"
  fi

  local status_json rc
  case "$PERF_SCHEMA_ON" in
    1 | ON)
      local inner_status_sql="SELECT JSON_OBJECTAGG(VARIABLE_NAME, VARIABLE_VALUE)
       FROM performance_schema.global_status
       WHERE VARIABLE_NAME NOT IN (
         'Binlog_snapshot_file', 'Binlog_snapshot_gtid_executed',
         'Caching_sha2_password_rsa_public_key', 'Rsa_public_key',
         'Innodb_buffer_pool_dump_status', 'Innodb_buffer_pool_load_status',
         'Innodb_buffer_pool_resize_status',
         'Innodb_redo_log_enabled', 'Innodb_redo_log_read_only', 'Innodb_redo_log_resize_status',
         'Max_used_connections_time',
         'Mysqlx_address', 'Mysqlx_socket',
         'Mysqlx_compression_algorithm', 'Mysqlx_compression_level',
         'Resource_group_supported', 'Telemetry_traces_supported'
       )
       AND VARIABLE_NAME NOT REGEXP '(^|_)(ssl|tls)(_|$)'"
      _build_mysql_arg_array
      _MYSQL_ARGS+=("--connect-timeout=5" "-A" "-s" "-N" "--raw"
                    "-e" "$inner_status_sql; $COM_NATIVE_SQL")
      if [ -n "$runner" ]; then
        status_json=$($runner mysql ${_MYSQL_ARGS[@]+"${_MYSQL_ARGS[@]}"} 2>&1); rc=$?
      else
        status_json=$(mysql ${_MYSQL_ARGS[@]+"${_MYSQL_ARGS[@]}"} 2>&1); rc=$?
      fi
      if [ "$rc" -eq 0 ]; then
        status_json=$(_merge_status_com "$status_json")
      fi
      ;;
    *)
      _build_mysql_arg_array
      _MYSQL_ARGS+=("--connect-timeout=5" "-A" "-s" "-N" "--raw"
                    "-e" "SHOW GLOBAL STATUS")
      local raw
      if [ -n "$runner" ]; then
        raw=$($runner mysql ${_MYSQL_ARGS[@]+"${_MYSQL_ARGS[@]}"} 2>&1); rc=$?
      else
        raw=$(mysql ${_MYSQL_ARGS[@]+"${_MYSQL_ARGS[@]}"} 2>&1); rc=$?
      fi
      if [ "$rc" -eq 0 ]; then
        status_json=$(printf '%s\n' "$raw" | show_status_to_json 1)
      else
        status_json="$raw"
      fi
      ;;
  esac
  if [ "$rc" -ne 0 ]; then
    local err
    err="$(printf '%s' "$status_json" | head -1)"
    if [ "$rc" -eq 124 ]; then err="sample timed out after ${SAMPLE_QUERY_TIMEOUT_SEC}s"; fi
    err="${err//\"/\\\"}"
    printf '{"ts":"%s","error":"%s"}\n' "$ts" "$err" >> "$file"
    return 1
  fi

  if [ -z "$status_json" ]; then
    printf '{"ts":"%s","error":"empty status result"}\n' "$ts" >> "$file"
    return 1
  fi

  local uptime restart_detected
  uptime=$(printf '%s' "$status_json" | sed -n 's/.*"Uptime"[[:space:]]*:[[:space:]]*"\{0,1\}\([0-9][0-9]*\).*/\1/p' | head -1)
  uptime="${uptime:-0}"

  restart_detected="false"
  if [ "$TS_LAST_UPTIME" -gt 0 ] && [ "$uptime" -lt "$TS_LAST_UPTIME" ]; then
    restart_detected="true"
  fi
  TS_LAST_UPTIME="$uptime"

  local innodb_json
  innodb_json=$(_fetch_innodb_snapshot "$runner")

  printf '{"ts":"%s","uptime":%s,"restart_detected":%s,"status":%s,"innodb":%s}\n' \
    "$ts" "$uptime" "$restart_detected" "$status_json" "$innodb_json" >> "$file"

  _capture_innodb_events "${TS_OUTPUT_DIR:-}" >/dev/null 2>&1 || true
}

run_timeseries_mode() {
  local interval_sec duration_sec
  interval_sec=$(parse_interval "${INTERVAL_RAW:-$DEFAULT_INTERVAL}") || return 1
  duration_sec=$(parse_duration "${DURATION_RAW:-}") || return 1

  if [ -n "${MC_SAMPLE_QUERY_TIMEOUT_SEC:-}" ]; then
    SAMPLE_QUERY_TIMEOUT_SEC="$MC_SAMPLE_QUERY_TIMEOUT_SEC"
  else
    SAMPLE_QUERY_TIMEOUT_SEC=$((interval_sec - 2))
    [ "$SAMPLE_QUERY_TIMEOUT_SEC" -gt 120 ] && SAMPLE_QUERY_TIMEOUT_SEC=120
  fi
  [ "$SAMPLE_QUERY_TIMEOUT_SEC" -lt 1 ] && SAMPLE_QUERY_TIMEOUT_SEC=1

  TS_OUTPUT_DIR=$(determine_output_dir)
  TS_TIMESTAMP=$(timestamp)
  TS_HOST_TAG="${HOSTNAME_FILE:-mysql}"

  local f_vars="$TS_OUTPUT_DIR/mysql_global_variables_time_series_${TS_HOST_TAG}_${TS_TIMESTAMP}.json"
  local f_checks="$TS_OUTPUT_DIR/mysql_checks_time_series_${TS_HOST_TAG}_${TS_TIMESTAMP}.json"
  TS_NDJSON_PATH="$TS_OUTPUT_DIR/mysql_global_status_time_series_${TS_HOST_TAG}_${TS_TIMESTAMP}.ndjson"
  TS_PIDFILE="$TS_OUTPUT_DIR/mysql_collector_time_series_${TS_HOST_TAG}_${TS_TIMESTAMP}.pid"
  TS_STATEFILE="$TS_OUTPUT_DIR/mysql_collector_time_series_${TS_HOST_TAG}_${TS_TIMESTAMP}.state"

  acquire_pidfile "$TS_PIDFILE" || return 1
  write_state_file "$TS_STATEFILE"

  trap 'ts_finalize' EXIT
  trap 'ts_handle_signal' INT TERM HUP

  printf '  %s[setup 1/2]%s collecting global variables...\n' "$C_DIM" "$C_RESET" >&2
  write_global_variables_json "$f_vars" || return 1
  printf '  %s[setup 2/2]%s collecting perf + version checks...\n' "$C_DIM" "$C_RESET" >&2
  write_checks_json "$f_checks" || { rm -f "$f_checks"; return 1; }

  TS_FILES_FOR_TAR=("$(basename "$f_vars")" "$(basename "$f_checks")")

  : > "$TS_NDJSON_PATH"
  local started_at end_at next_at consecutive_failures=0
  started_at=$(date +%s)
  if [ "$duration_sec" -gt 0 ]; then
    end_at=$((started_at + duration_sec))
  else
    end_at=0
  fi

  if [ "$duration_sec" -gt 0 ]; then
    printf '  %s▶%s sampling every %ss (query timeout %ss) for %ss (SIGTERM to stop early)\n' \
      "$C_GREEN" "$C_RESET" "$interval_sec" "$SAMPLE_QUERY_TIMEOUT_SEC" "$duration_sec" >&2
  else
    printf '  %s▶%s sampling every %ss (query timeout %ss) until SIGTERM\n' \
      "$C_GREEN" "$C_RESET" "$interval_sec" "$SAMPLE_QUERY_TIMEOUT_SEC" >&2
  fi

  TS_LAST_UPTIME=0
  TS_FINALIZED=0
  next_at="$started_at"
  local samples_taken=0 slots_skipped=0
  while [ "$TS_STOP" -eq 0 ]; do
    if [ "$end_at" -gt 0 ] && [ "$(date +%s)" -ge "$end_at" ]; then
      break
    fi

    next_at=$((next_at + interval_sec))

    local sample_started_at=$SECONDS
    if write_ndjson_sample "$TS_NDJSON_PATH"; then
      samples_taken=$((samples_taken + 1))
      consecutive_failures=0
      if [ "$samples_taken" -le 3 ] || [ $((samples_taken % 5)) -eq 0 ]; then
        printf '  %s•%s sample %d collected  %s(uptime=%s)%s\n' \
          "$C_DIM" "$C_RESET" "$samples_taken" "$C_DIM" "$TS_LAST_UPTIME" "$C_RESET" >&2
      fi
    else
      consecutive_failures=$((consecutive_failures + 1))
      printf '  %s!%s sample %d failed (%d/%d consecutive errors)\n' \
        "$C_YELLOW" "$C_RESET" "$((samples_taken + 1))" "$consecutive_failures" "$SAMPLE_FAIL_LIMIT" >&2
      if [ "$consecutive_failures" -ge "$SAMPLE_FAIL_LIMIT" ]; then
        printf '  %s✗ aborting after %d consecutive sample failures%s\n' "$C_RED" "$consecutive_failures" "$C_RESET" >&2
        return 1
      fi
    fi
    local sample_took=$((SECONDS - sample_started_at))

    local now
    now=$(date +%s)
    if [ "$now" -ge "$next_at" ]; then
      local missed=0
      while [ "$now" -ge "$next_at" ]; do
        next_at=$((next_at + interval_sec))
        missed=$((missed + 1))
      done
      missed=$((missed - 1))
      if [ "$missed" -gt 0 ]; then
        slots_skipped=$((slots_skipped + missed))
        printf '  %s!%s sample took %ds (>%ds interval) — skipping %d slot%s to avoid pile-up\n' \
          "$C_YELLOW" "$C_RESET" "$sample_took" "$interval_sec" \
          "$missed" "$([ $missed -eq 1 ] && echo '' || echo 's')" >&2
      fi
    fi

    local sleep_for
    sleep_for=$((next_at - now))
    while [ "$sleep_for" -gt 0 ] && [ "$TS_STOP" -eq 0 ]; do
      local chunk=1
      [ "$sleep_for" -lt 1 ] && chunk="$sleep_for"
      sleep "$chunk" || true
      now=$(date +%s)
      sleep_for=$((next_at - now))
    done
  done
  if [ "$slots_skipped" -gt 0 ]; then
    printf '  %s!%s %d sampling slot%s were skipped (MySQL slower than the %ds interval)\n' \
      "$C_YELLOW" "$C_RESET" "$slots_skipped" \
      "$([ $slots_skipped -eq 1 ] && echo '' || echo 's')" "$interval_sec" >&2
  fi

  printf '\n  %s✓ %d samples collected%s\n' "$C_GREEN" "$samples_taken" "$C_RESET" >&2

  ts_finalize
  trap - EXIT INT TERM HUP
  return 0
}

CRED_DIR=""

cleanup_credentials() {
  if [ -n "$CRED_DIR" ] && [ -d "$CRED_DIR" ]; then
    rm -rf "$CRED_DIR"
    CRED_DIR=""
  fi
}

set_cred_signal_traps() {
  trap 'cleanup_credentials; exit 130' INT
  trap 'cleanup_credentials; exit 143' TERM
  trap 'cleanup_credentials; exit 129' HUP
}

sweep_stale_cred_dirs() {
  local base="${TMPDIR:-/tmp}" d owner
  base="${base%/}"
  for d in "$base"/mysql_collector_cred.* "$base"/mysql_collector_child.*; do
    [ -d "$d" ] && [ -O "$d" ] && [ -f "$d/owner.pid" ] || continue
    owner=$(cat "$d/owner.pid" 2>/dev/null) || continue
    case "$owner" in '' | *[!0-9]*) continue ;; esac
    collector_pid "$owner" any && continue
    rm -rf "$d"
  done
}

sweep_stale_pair_auth() {
  local d="${1%/}" pp p
  [ -n "$d" ] && [ -f "$d/auth.cnf" ] || return 0
  [ -n "${CONN_DEFAULTS_FILE:-}" ] && [ "$CONN_DEFAULTS_FILE" -ef "$d/auth.cnf" ] && return 0
  for pp in "$d"/mysql_collector_pair_*.pid; do
    [ -f "$pp" ] || continue
    p="$(cat "$pp" 2>/dev/null || true)"
    if [ -n "$p" ] && collector_pid "$p"; then return 0; fi
  done
  [ -n "$(find "$d/auth.cnf" -mmin +2 2>/dev/null)" ] || return 0
  rm -f "$d/auth.cnf" 2>/dev/null || true
  return 0
}

kill_sampler_hard() {
  local pid="$1" cred_dir
  collector_pid "$pid" || return 0
  cred_dir=$(ps -o args= -p "$pid" 2>/dev/null \
    | sed -n 's#.*--defaults-file=\([^ ]*/mysql_collector_child\.[^/ ]*\)/\.my\.cnf.*#\1#p') \
    || cred_dir=""
  kill -KILL "$pid" 2>/dev/null || true
  if [ -n "$cred_dir" ] && [ -d "$cred_dir" ]; then
    rm -rf "$cred_dir"
  fi
}

cnf_quote() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '"%s"' "$s"
}

print_banner() {
  {
    printf '\n%s%s%s\n' "$C_CYAN" "$RULE" "$C_RESET"
    printf '  %sMySQL Metrics Collector%s  %s(2026 build)%s\n' "$C_BOLD" "$C_RESET" "$C_DIM" "$C_RESET"
    printf '%s%s%s\n\n' "$C_CYAN" "$RULE" "$C_RESET"
  } >&2
}

print_welcome() {
  [ -t 2 ] && printf '\033[H\033[2J' >&2
  {
    printf '\n%s┏%s┓%s\n' "$C_CYAN" "$RULE" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s      %sMySQL Health Check Collector%s\n' "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  A self-contained audit tool for %sMySQL 8.0+%s (incl. Percona Server).\n' \
      "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s  Connects to a server (local socket, TCP, or DBaaS) and\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  produces a bundle ready for DBA review, containing:\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    %s•%s  one-time health checks (status, variables, InnoDB engine status)\n' "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET"
    printf '%s┃%s    %s•%s  time-series sampling (global status over a window — trends, spikes)\n' "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET"
    printf '%s┃%s    %s•%s  security audit (users, grants, plugins, SSL, risky globals)\n' "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET"
    printf '%s┃%s    %s•%s  schema audit (table sizes, indexes, fragmentation, top query digests)\n' "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  %sNext step%s: provide connection details for the server.\n' "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET"
    printf '%s┃%s  No data is sent anywhere — output stays on this machine.\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_CYAN" "$RULE" "$C_RESET"
  } >&2
  if [ -t 0 ]; then
    printf '\n  %s[Press Enter to begin...]%s ' "$C_DIM" "$C_RESET" >&2
    read -r _ || true
  fi
}

connection_wizard() {
  print_banner

  printf '%sConnection%s\n' "$C_BOLD" "$C_RESET" >&2

  local host port socket user password ssl_mode ssl_ca=""

  local default_host="${MYSQL_HOST:-127.0.0.1}"

  printf '  %sHost or endpoint%s  ·  local: 127.0.0.1   DBaaS: full endpoint (e.g. *.rds.amazonaws.com)\n' \
    "$C_DIM" "$C_RESET" >&2
  read -r -p "  Host        [${default_host}]: " host
  host="${host:-$default_host}"

  read -r -p "  Port        [3306]: " port
  port="${port:-3306}"

  read -r -p "  Socket      (blank for TCP): " socket

  local default_user="${USER:-root}"
  read -r -p "  User        [$default_user]: " user
  user="${user:-$default_user}"

  read -r -s -p "  Password:   " password
  echo "" >&2

  read -r -p "  SSL mode    [PREFERRED]: " ssl_mode
  ssl_mode="${ssl_mode:-PREFERRED}"

  case "$ssl_mode" in
    VERIFY_CA | VERIFY_IDENTITY)
      read -r -p "  SSL CA path [/etc/ssl/cert.pem]: " ssl_ca
      ssl_ca="${ssl_ca:-/etc/ssl/cert.pem}"
      ;;
  esac

  CRED_DIR=$(mktemp -d -t mysql_collector_cred.XXXXXX) || return 1
  chmod 700 "$CRED_DIR"
  echo "$$" > "$CRED_DIR/owner.pid"
  trap cleanup_credentials EXIT
  set_cred_signal_traps

  local cnf="$CRED_DIR/.my.cnf"
  touch "$cnf"
  chmod 600 "$cnf"

  {
    printf '[client]\n'
    if [ -n "$socket" ]; then
      printf 'socket=%s\n' "$socket"
    else
      printf 'host=%s\n' "$host"
      printf 'port=%s\n' "$port"
    fi
    printf 'user=%s\n' "$user"
    [ -n "$password" ] && printf 'password=%s\n' "$(cnf_quote "$password")"
    [ -n "$ssl_mode" ]  && printf 'ssl-mode=%s\n' "$ssl_mode"
    [ -n "$ssl_ca" ]    && printf 'ssl-ca=%s\n' "$ssl_ca"
  } > "$cnf"

  CONN_DEFAULTS_FILE="$cnf"
  CONN_HOST=""; CONN_PORT=""; CONN_SOCKET=""; CONN_USER=""
  CONN_SSL_MODE=""; CONN_SSL_CA=""; CONN_LOGIN_PATH=""

  return 0
}

write_state_file() {
  local path="$1"
  local host port user socket
  host="${CONN_HOST:-}"
  port="${CONN_PORT:-}"
  user="${CONN_USER:-}"
  socket="${CONN_SOCKET:-}"
  if [ -n "${CONN_DEFAULTS_FILE:-}" ] && [ -f "$CONN_DEFAULTS_FILE" ]; then
    [ -z "$host" ] && host=$(awk -F= '/^host[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2}' "$CONN_DEFAULTS_FILE" | head -1)
    [ -z "$port" ] && port=$(awk -F= '/^port[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2}' "$CONN_DEFAULTS_FILE" | head -1)
    [ -z "$user" ] && user=$(awk -F= '/^user[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2}' "$CONN_DEFAULTS_FILE" | head -1)
    [ -z "$socket" ] && [ -z "$host" ] && socket=$(awk -F= '/^socket[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2}' "$CONN_DEFAULTS_FILE" | head -1)
  fi
  local interval_sec duration_sec
  interval_sec=$(parse_interval "${INTERVAL_RAW:-$DEFAULT_INTERVAL}" 2>/dev/null) || interval_sec=""
  duration_sec=$(parse_duration "${DURATION_RAW:-}" 2>/dev/null) || duration_sec=""
  {
    printf 'schema=1\n'
    printf 'started_at=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf 'pid=%s\n' "$$"
    printf 'host=%s\n' "$host"
    printf 'port=%s\n' "$port"
    printf 'user=%s\n' "$user"
    printf 'socket=%s\n' "$socket"
    printf 'ssl_mode=%s\n' "${CONN_SSL_MODE:-}"
    printf 'ssl_ca=%s\n'   "${CONN_SSL_CA:-}"
    printf 'output_dir=%s\n' "${OUTPUT_DIR:-$PWD}"
    printf 'mode=%s\n'   "${MODE:-time_series}"
    printf 'ndjson=%s\n' "${TS_NDJSON_PATH:-}"
    printf 'interval_sec=%s\n' "${interval_sec:-}"
    printf 'duration_sec=%s\n' "${duration_sec:-}"
    printf 'redact=%s\n' "${REDACT:-0}"
  } > "$path"
}

load_state_file() {
  local path="$1"
  ST_HOST=""; ST_PORT=""; ST_USER=""; ST_SSL_MODE=""; ST_SSL_CA=""; ST_SOCKET=""
  ST_OUTPUT_DIR=""; ST_PID=""; ST_STARTED_AT=""; ST_NDJSON=""
  ST_INTERVAL_SEC=""; ST_DURATION_SEC=""; ST_REDACT=""
  [ -f "$path" ] || return 1
  local key val
  while IFS='=' read -r key val; do
    case "$key" in
      host)         ST_HOST="$val" ;;
      port)         ST_PORT="$val" ;;
      user)         ST_USER="$val" ;;
      socket)       ST_SOCKET="$val" ;;
      ssl_mode)     ST_SSL_MODE="$val" ;;
      ssl_ca)       ST_SSL_CA="$val" ;;
      output_dir)   ST_OUTPUT_DIR="$val" ;;
      pid)          ST_PID="$val" ;;
      started_at)   ST_STARTED_AT="$val" ;;
      ndjson)       ST_NDJSON="$val" ;;
      interval_sec) ST_INTERVAL_SEC="$val" ;;
      duration_sec) ST_DURATION_SEC="$val" ;;
      redact)       ST_REDACT="$val" ;;
    esac
  done < "$path"
}

pid_output_dir() {
  local pid="$1"
  [ -n "$pid" ] || return 1

  if [ -r "/proc/$pid/cmdline" ]; then
    tr '\0' '\n' < "/proc/$pid/cmdline" \
      | awk '/^--output-dir=/ { print substr($0, 14); exit }'
    return 0
  fi

  local argv
  argv=$(ps -p "$pid" -o command= 2>/dev/null) || return 1
  [ -n "$argv" ] || return 1
  printf '%s' "$argv" \
    | sed $'s/ --/\\\n--/g' \
    | awk '/^--output-dir=/ { print substr($0, 14); exit }'
}

find_state_for_pid() {
  local want="$1"
  [ -n "$want" ] || return 1
  local sf
  for sf in ./mysql_collector_*.state ./*/mysql_collector_*.state; do
    [ -f "$sf" ] || continue
    load_state_file "$sf"
    if [ "$ST_PID" = "$want" ] && kill -0 "$ST_PID" 2>/dev/null; then
      echo "$sf"
      return 0
    fi
  done
  return 1
}

find_pair_dir_for_pid() {
  local want="$1"
  [ -n "$want" ] || return 1
  local p pid_val
  for p in ./mysql_collector_pair_*.pid ./*/mysql_collector_pair_*.pid; do
    [ -f "$p" ] || continue
    pid_val=$(cat "$p" 2>/dev/null || true)
    if [ "$pid_val" = "$want" ] && kill -0 "$pid_val" 2>/dev/null; then
      local d
      d=$(cd "$(dirname "$p")" && pwd) || continue
      echo "$d"
      return 0
    fi
  done
  return 1
}

ATTACH_STATE_FILE=""
offer_attach_to_previous() {
  ATTACH_STATE_FILE=""
  local sf live_state="" live_pid=""
  for sf in ./mysql_collector_*.state ./*/mysql_collector_*.state; do
    [ -f "$sf" ] || continue
    load_state_file "$sf"
    if [ -n "$ST_PID" ] && kill -0 "$ST_PID" 2>/dev/null; then
      live_state="$sf"; live_pid="$ST_PID"
      break
    fi
  done
  [ -z "$live_state" ] && return 1
  load_state_file "$live_state"

  while true; do
    local sample_count="0"
    if [ -n "$ST_NDJSON" ] && [ -f "$ST_NDJSON" ]; then
      sample_count=$(wc -l < "$ST_NDJSON" 2>/dev/null | tr -d ' ')
    fi

    {
      printf '\n%s┏%s┓%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
      printf '%s┃%s  %s⚠ A previous collector is still running here.%s\n' "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
      printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
      printf '%s┃%s  %sTarget    %s  %s@%s:%s\n' "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$ST_USER" "$ST_HOST" "$ST_PORT"
      printf '%s┃%s  %sStarted   %s  %s\n' "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$ST_STARTED_AT"
      printf '%s┃%s  %sPid       %s  %s\n' "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$ST_PID"
      printf '%s┃%s  %sOutput dir%s  %s\n' "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$ST_OUTPUT_DIR"
      printf '%s┃%s  %sSamples   %s  %s\n' "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$sample_count"
      printf '%s┗%s┛%s\n\n' "$C_YELLOW" "$RULE" "$C_RESET"

      printf '  %s[s]%s  show status only and exit\n' "$C_CYAN" "$C_RESET"
      printf '  %s[t]%s  live samples, one line each (Ctrl-C to return)\n' "$C_CYAN" "$C_RESET"
      printf '  %s[e]%s  end and finalize (SIGTERM the sampler, build bundles)\n' "$C_CYAN" "$C_RESET"
      printf '  %s[a]%s  attach (reuse target, open menu — sampler keeps running)\n' "$C_CYAN" "$C_RESET"
      printf '  %s[f]%s  start fresh (run the connection wizard)\n' "$C_CYAN" "$C_RESET"
      printf '  %s[q]%s  quit (leave the sampler running)\n' "$C_CYAN" "$C_RESET"
      printf '\n'
    } >&2

    local choice
    read -r -p "  Choose [a]: " choice
    case "${choice:-a}" in
      s | S)
        OUTPUT_DIR="$ST_OUTPUT_DIR"
        show_recent_runs
        exit 0
        ;;
      t | T)
        _live_samples "${ST_NDJSON:-}" "${ST_INTERVAL_SEC:-}"
        load_state_file "$live_state"
        continue
        ;;
      e | E)
        printf '\n  %s→ stopping sampler%s  pid %s\n' "$C_YELLOW" "$C_RESET" "$ST_PID" >&2
        collector_pid "$ST_PID" && kill -TERM "$ST_PID" 2>/dev/null || true
        local i
        for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
          kill -0 "$ST_PID" 2>/dev/null || break
          sleep 1
        done
        if kill -0 "$ST_PID" 2>/dev/null; then
          printf '  %s! still alive after 15s — force-killing%s\n' "$C_YELLOW" "$C_RESET" >&2
          kill_sampler_hard "$ST_PID"
        fi
        OUTPUT_DIR="$ST_OUTPUT_DIR" finalize_session || true
        exit 0
        ;;
      a | A)
        ATTACH_STATE_FILE="$live_state"
        return 0
        ;;
      f | F) return 1 ;;
      q | Q) exit 0 ;;
      *)
        printf '  %sunknown choice: %s%s\n' "$C_YELLOW" "$choice" "$C_RESET" >&2
        ;;
    esac
  done
}

attach_using_state() {
  if [ "${ATTACH_FROM_JSON:-0}" != "1" ]; then
    load_state_file "$ATTACH_STATE_FILE"
  fi
  [ "${ST_REDACT:-}" = "1" ] && REDACT=1

  if { [ -z "$ST_USER" ] || [ -z "$ST_PORT" ]; } && [ -n "$ST_PID" ] && kill -0 "$ST_PID" 2>/dev/null; then
    local _argv _cnf
    if [ -r "/proc/$ST_PID/cmdline" ]; then
      _cnf=$(tr '\0' '\n' < "/proc/$ST_PID/cmdline" \
              | awk '/^--defaults-file=/ { print substr($0, 17); exit }')
    else
      _argv=$(ps -p "$ST_PID" -o command= 2>/dev/null || true)
      _cnf=$(printf '%s' "$_argv" \
              | sed $'s/ --/\\\n--/g' \
              | awk '/^--defaults-file=/ { print substr($0, 17); exit }')
    fi
    if [ -n "$_cnf" ] && [ -f "$_cnf" ]; then
      [ -z "$ST_USER" ] && ST_USER=$(awk -F= '/^user[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2; exit}' "$_cnf")
      [ -z "$ST_PORT" ] && ST_PORT=$(awk -F= '/^port[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2; exit}' "$_cnf")
    fi
  fi

  print_banner
  if [ -n "${ST_SOCKET:-}" ]; then
    printf '%sAttaching to %s@(socket: %s)%s\n\n' "$C_BOLD" "$ST_USER" "$ST_SOCKET" "$C_RESET" >&2
  else
    printf '%sAttaching to %s@%s:%s%s\n\n' "$C_BOLD" "$ST_USER" "$ST_HOST" "$ST_PORT" "$C_RESET" >&2
  fi

  local password
  read -r -s -p "  Password for $ST_USER: " password
  echo "" >&2

  CRED_DIR=$(mktemp -d -t mysql_collector_cred.XXXXXX) || return 1
  chmod 700 "$CRED_DIR"
  echo "$$" > "$CRED_DIR/owner.pid"
  trap cleanup_credentials EXIT
  set_cred_signal_traps

  local cnf="$CRED_DIR/.my.cnf"
  touch "$cnf"
  chmod 600 "$cnf"
  {
    echo "[client]"
    [ -n "${ST_SOCKET:-}" ] && echo "socket=$ST_SOCKET"
    [ -n "$ST_HOST" ] && echo "host=$ST_HOST"
    [ -n "$ST_PORT" ] && echo "port=$ST_PORT"
    [ -n "$ST_USER" ] && echo "user=$ST_USER"
    [ -n "$password" ] && echo "password=$(cnf_quote "$password")"
    [ -n "$ST_SSL_MODE" ] && echo "ssl-mode=$ST_SSL_MODE"
    [ -n "$ST_SSL_CA" ]   && echo "ssl-ca=$ST_SSL_CA"
  } > "$cnf"

  CONN_DEFAULTS_FILE="$cnf"
  CONN_HOST=""; CONN_PORT=""; CONN_SOCKET=""; CONN_USER=""
  CONN_SSL_MODE=""; CONN_SSL_CA=""; CONN_LOGIN_PATH=""
  OUTPUT_DIR="${ST_OUTPUT_DIR:-$PWD}"

  if [ -n "${ST_OUTPUT_DIR:-}" ]; then
    OUTPUT_ROOT="$(cd "$(dirname "$ST_OUTPUT_DIR")" 2>/dev/null && pwd)"
  fi
}

LAST_ONESHOT_BUNDLE=""
LAST_ONESHOT_TS=""
LAST_ONESHOT_SIZE=""
LAST_TIMESERIES_BUNDLE=""
LAST_TIMESERIES_TS=""
LAST_TIMESERIES_SIZE=""
ACTIVE_PIDFILE=""
ACTIVE_PID=""
ACTIVE_RUN_KIND=""
ACTIVE_RUN_NDJSON=""
ACTIVE_RUN_STARTED=""
ACTIVE_RUN_INTERVAL=""
ACTIVE_RUN_DURATION=""

TS_SAMPLER_PID=""
TS_SAMPLER_NDJSON=""
TS_SAMPLER_INTERVAL=""
TS_LOOSE_NDJSON=""

_fmt_seconds_short() {
  local s="${1:-}"
  [ -z "$s" ] && return 0
  case "$s" in *[!0-9]*) printf '%s' "$s"; return 0 ;; esac
  [ "$s" -le 0 ] 2>/dev/null && return 0
  local d=$((s / 86400)); s=$((s % 86400))
  local h=$((s / 3600));  s=$((s % 3600))
  local m=$((s / 60));    s=$((s % 60))
  local out=""
  [ "$d" -gt 0 ] && out+="${d}d "
  [ "$h" -gt 0 ] && out+="${h}h "
  [ "$m" -gt 0 ] && out+="${m}m "
  [ "$s" -gt 0 ] && out+="${s}s"
  out="${out% }"
  printf '%s' "$out"
}

format_filename_ts() {
  local name="$1"
  if [[ "$name" =~ ([0-9]{4}-[0-9]{2}-[0-9]{2})_([0-9]{2})([0-9]{2})([0-9]{2}) ]]; then
    printf '%s %s:%s:%s' \
      "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"
  else
    echo "?"
  fi
}

file_size_human() {
  local p="$1"
  [ -f "$p" ] || { echo "?"; return; }
  ls -lh "$p" 2>/dev/null | awk '{print $5}'
}

scan_output_dir() {
  LAST_ONESHOT_BUNDLE=""; LAST_ONESHOT_TS=""; LAST_ONESHOT_SIZE=""
  LAST_TIMESERIES_BUNDLE=""; LAST_TIMESERIES_TS=""; LAST_TIMESERIES_SIZE=""
  ACTIVE_PIDFILE=""; ACTIVE_PID=""; ACTIVE_RUN_KIND=""; ACTIVE_RUN_NDJSON=""; ACTIVE_RUN_STARTED=""
  ACTIVE_RUN_INTERVAL=""; ACTIVE_RUN_DURATION=""

  local dir="${OUTPUT_DIR:-$PWD}"
  [ -d "$dir" ] || return 0

  local f best_one="" best_ts=""
  for f in "$dir"/mysql_collector_*.tar.gz; do
    [ -f "$f" ] || continue
    if [[ "$f" == *time_series* ]] || [[ "$f" == *timeseries* ]]; then
      if [ -z "$best_ts" ] || [ "$f" -nt "$best_ts" ]; then
        best_ts="$f"
      fi
    else
      if [ -z "$best_one" ] || [ "$f" -nt "$best_one" ]; then
        best_one="$f"
      fi
    fi
  done
  if [ -n "$best_one" ]; then
    LAST_ONESHOT_BUNDLE="$best_one"
    LAST_ONESHOT_TS=$(format_filename_ts "$best_one")
    LAST_ONESHOT_SIZE=$(file_size_human "$best_one")
  fi
  if [ -n "$best_ts" ]; then
    LAST_TIMESERIES_BUNDLE="$best_ts"
    LAST_TIMESERIES_TS=$(format_filename_ts "$best_ts")
    LAST_TIMESERIES_SIZE=$(file_size_human "$best_ts")
  fi

  local pid
  for f in "$dir"/mysql_collector_*.pid; do
    [ -f "$f" ] || continue
    pid=$(cat "$f" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      ACTIVE_PIDFILE="$f"
      ACTIVE_PID="$pid"
      ACTIVE_RUN_STARTED=$(format_filename_ts "$f")
      if [[ "$f" == *time_series* ]]; then
        ACTIVE_RUN_KIND="time_series"
        local stub="${f##*mysql_collector_time_series_}"
        stub="${stub%.pid}"
        local nd_candidate="$dir/mysql_global_status_time_series_${stub}.ndjson"
        [ -f "$nd_candidate" ] && ACTIVE_RUN_NDJSON="$nd_candidate"
        local sf_candidate="$dir/mysql_collector_time_series_${stub}.state"
        if [ -f "$sf_candidate" ]; then
          load_state_file "$sf_candidate"
          ACTIVE_RUN_INTERVAL="${ST_INTERVAL_SEC:-}"
          ACTIVE_RUN_DURATION="${ST_DURATION_SEC:-}"
        fi
      elif [[ "$f" == *_pair_* ]]; then
        ACTIVE_RUN_KIND="pair"
      else
        ACTIVE_RUN_KIND="one_time"
      fi
      break
    else
      :
    fi
  done

  TS_SAMPLER_PID=""; TS_SAMPLER_NDJSON=""; TS_SAMPLER_INTERVAL=""; TS_LOOSE_NDJSON=""
  local tsf tspid tsstub
  for tsf in "$dir"/mysql_collector_time_series_*.pid; do
    [ -f "$tsf" ] || continue
    tspid=$(cat "$tsf" 2>/dev/null || true)
    if [ -n "$tspid" ] && kill -0 "$tspid" 2>/dev/null; then
      TS_SAMPLER_PID="$tspid"
      tsstub="${tsf##*mysql_collector_time_series_}"; tsstub="${tsstub%.pid}"
      local nd="$dir/mysql_global_status_time_series_${tsstub}.ndjson"
      if [ -f "$nd" ]; then TS_SAMPLER_NDJSON="$nd"; fi
      local sf="$dir/mysql_collector_time_series_${tsstub}.state"
      if [ -f "$sf" ]; then
        load_state_file "$sf"
        TS_SAMPLER_INTERVAL="${ST_INTERVAL_SEC:-}"
      fi
      break
    fi
  done
  if [ -z "$TS_SAMPLER_PID" ]; then
    local ndf
    for ndf in "$dir"/mysql_global_status_time_series_*.ndjson \
               "$dir"/mysql_global_status_time_series_*.ndjson.gz; do
      if [ -f "$ndf" ]; then TS_LOOSE_NDJSON="$ndf"; break; fi
    done
  fi
  return 0
}

# shellcheck disable=SC2088
prompt_output_dir() {
  printf '\n%sOutput%s\n' "$C_BOLD" "$C_RESET" >&2
  local raw
  read -r -p "  Save bundles in [./]: " raw
  if [ -z "$raw" ]; then
    OUTPUT_ROOT="$PWD"
  else
    case "$raw" in
      "~")   OUTPUT_ROOT="$HOME" ;;
      "~/"*) OUTPUT_ROOT="$HOME/${raw#~/}" ;;
      *)     OUTPUT_ROOT="$raw" ;;
    esac
  fi
  local _root_new=0
  [ -d "$OUTPUT_ROOT" ] || _root_new=1
  if ! mkdir -p "$OUTPUT_ROOT" 2>/dev/null; then
    printf '  %s✗%s cannot create %s\n' "$C_RED" "$C_RESET" "$OUTPUT_ROOT" >&2
    return 1
  fi
  OUTPUT_ROOT="$(cd "$OUTPUT_ROOT" && pwd)"
  [ "$_root_new" = 1 ] && SESSION_CREATED_ROOTS="${SESSION_CREATED_ROOTS}${OUTPUT_ROOT}"$'\n'
  printf '  %s✓%s output root: %s\n' "$C_GREEN" "$C_RESET" "$OUTPUT_ROOT" >&2
}

_sources_cache_file() {
  local root="${1:-}" key
  key="${root//\//_}"
  key="${key#_}"
  if [ "${#key}" -gt 100 ]; then key="${key: -100}"; fi
  printf '%s/.mc_sources.%s.%s' "${TMPDIR:-/tmp}" "${UID:-0}" "${key:-root}"
}

_invalidate_sources_cache() {
  local root cf
  root="${MC_SESSIONS_ROOT:-$(dirname "$SCRIPT_PATH" 2>/dev/null)}"
  cf="$(_sources_cache_file "$root")"
  rm -f "$cf" 2>/dev/null || true
  return 0
}

_dir_mtime() {
  stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null || printf ''
}

_enumerate_workspace_sources() {
  local script_dir
  script_dir="${MC_SESSIONS_ROOT:-$(dirname "$SCRIPT_PATH" 2>/dev/null)}"
  [ -d "$script_dir" ] || return 0

  local mt cf
  mt="$(_dir_mtime "$script_dir")"
  cf="$(_sources_cache_file "$script_dir")"

  if [ -n "$mt" ] && [ -f "$cf" ]; then
    local cached_mt
    IFS= read -r cached_mt < "$cf" || cached_mt=""
    if [ "$cached_mt" = "$mt" ] \
       && [ -z "$(find "$script_dir" -maxdepth 3 -type d -newer "$cf" -print -quit 2>/dev/null)" ]; then
      local line first=1
      while IFS= read -r line; do
        if [ "$first" = "1" ]; then first=0; continue; fi
        printf '%s\n' "$line"
      done < "$cf"
      return 0
    fi
  fi

  local out
  out="$(find "$script_dir" -mindepth 2 -maxdepth 4 -name .collector_state.json -type f 2>/dev/null \
    | while IFS= read -r f; do dirname "$f"; done \
    | awk '!seen[$0]++')"

  if [ -n "$mt" ]; then
    local tmp
    if tmp="$(mktemp "${cf}.XXXXXX" 2>/dev/null)"; then
      { printf '%s\n' "$mt"; [ -n "$out" ] && printf '%s\n' "$out"; } > "$tmp" 2>/dev/null \
        && chmod 600 "$tmp" 2>/dev/null \
        && mv -f "$tmp" "$cf" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
    fi
  fi

  [ -n "$out" ] && printf '%s\n' "$out"
  return 0
}

enumerate_known_sources() {
  {
    _enumerate_workspace_sources
    if [ -d "${OUTPUT_ROOT:-}" ]; then
      local d
      for d in "$OUTPUT_ROOT"/*/; do
        if [ -f "${d}.collector_state.json" ]; then printf '%s\n' "${d%/}"; fi
      done
    fi
  } | awk '!seen[$0]++'
}

# shellcheck disable=SC2034
_apply_source_switch() {
  local target_dir="$1"
  if [ "$target_dir" = "${OUTPUT_DIR:-}" ]; then
    printf '  %s(already on that source)%s\n' "$C_DIM" "$C_RESET" >&2
    return 0
  fi

  STATE_CONN_HOST=""; STATE_CONN_PORT=""; STATE_CONN_USER=""; STATE_CONN_SOCKET=""
  STATE_CONN_SSL_MODE=""; STATE_CONN_SSL_CA=""; STATE_REDACT=""
  STATE_FILE=""
  state_init "$target_dir" 2>/dev/null || true
  ST_HOST=$(state_get conn_host)
  ST_PORT=$(state_get conn_port)
  ST_USER=$(state_get conn_user)
  ST_SOCKET=$(state_get conn_socket)
  ST_SSL_MODE=$(state_get conn_ssl_mode)
  ST_SSL_CA=$(state_get conn_ssl_ca)
  ST_REDACT=$(state_get redact)
  ST_OUTPUT_DIR="$target_dir"
  ST_PID=""; ST_STARTED_AT=""; ST_NDJSON=""
  if { [ -z "$ST_HOST" ] && [ -z "$ST_SOCKET" ]; } || [ -z "$ST_USER" ]; then
    STATE_FILE=""
    state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
    printf '  %s(%s has no saved connection — use [n] to connect to it with the wizard)%s\n' \
      "$C_YELLOW" "$(basename "$target_dir")" "$C_RESET" >&2
    return 1
  fi

  local _o_cred="${CRED_DIR:-}" _o_defaults="${CONN_DEFAULTS_FILE:-}" _o_login="${CONN_LOGIN_PATH:-}"
  local _o_host="${CONN_HOST:-}" _o_port="${CONN_PORT:-}" _o_socket="${CONN_SOCKET:-}" _o_user="${CONN_USER:-}"
  local _o_ssl_mode="${CONN_SSL_MODE:-}" _o_ssl_ca="${CONN_SSL_CA:-}"
  local _o_ssl_cert="${CONN_SSL_CERT:-}" _o_ssl_key="${CONN_SSL_KEY:-}"
  local _o_out="${OUTPUT_DIR:-}" _o_root="${OUTPUT_ROOT:-}" _o_hostfile="${HOSTNAME_FILE:-}"
  local _o_hostname="${HOSTNAME_S:-}" _o_version="${SERVER_VERSION:-}" _o_comment="${VERSION_COMMENT:-}"
  local _o_major="${MAJOR:-}" _o_minor="${MINOR:-}" _o_patch="${PATCH:-}"
  local _o_ps="${PERF_SCHEMA_ON:-}" _o_sys="${SYS_SCHEMA_OK:-}" _o_aurora="${IS_AURORA:-}" _o_aurora_v="${AURORA_VERSION:-}"
  local _o_redact="${REDACT:-}"
  CRED_DIR=""
  CONN_SSL_CERT=""; CONN_SSL_KEY=""
  ATTACH_FROM_JSON=1
  if ! attach_using_state || ! { run_capability_probe; }; then
    [ -n "$CRED_DIR" ] && rm -rf "$CRED_DIR"
    CRED_DIR="$_o_cred"; CONN_DEFAULTS_FILE="$_o_defaults"; CONN_LOGIN_PATH="$_o_login"
    CONN_HOST="$_o_host"; CONN_PORT="$_o_port"; CONN_SOCKET="$_o_socket"; CONN_USER="$_o_user"
    CONN_SSL_MODE="$_o_ssl_mode"; CONN_SSL_CA="$_o_ssl_ca"
    CONN_SSL_CERT="$_o_ssl_cert"; CONN_SSL_KEY="$_o_ssl_key"
    OUTPUT_DIR="$_o_out"; OUTPUT_ROOT="$_o_root"; HOSTNAME_FILE="$_o_hostfile"
    HOSTNAME_S="$_o_hostname"; SERVER_VERSION="$_o_version"; VERSION_COMMENT="$_o_comment"
    MAJOR="$_o_major"; MINOR="$_o_minor"; PATCH="$_o_patch"
    PERF_SCHEMA_ON="$_o_ps"; SYS_SCHEMA_OK="$_o_sys"; IS_AURORA="$_o_aurora"; AURORA_VERSION="$_o_aurora_v"
    REDACT="$_o_redact"
    STATE_FILE=""
    state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
    printf '\n  %s✗ could not connect to %s — still on %s%s\n' \
      "$C_RED" "$(basename "$target_dir")" "${HOSTNAME_FILE:-the previous source}" "$C_RESET" >&2
    return 1
  fi
  [ -n "$_o_cred" ] && [ "$_o_cred" != "$CRED_DIR" ] && rm -rf "$_o_cred"

  OUTPUT_DIR="$target_dir"
  OUTPUT_ROOT="$(dirname "$target_dir")"
  HOSTNAME_FILE="$(basename "$target_dir")"
  STATE_FILE=""
  state_init "$OUTPUT_DIR" 2>/dev/null || true
  _invalidate_sources_cache
  _remember_source_dir "$OUTPUT_DIR"

  {
    printf '\n  %s✓ switched to source%s %s%s%s\n' \
      "$C_GREEN" "$C_RESET" "$C_BOLD" "$HOSTNAME_FILE" "$C_RESET"
    printf '    %sOutput:%s %s\n' "$C_DIM" "$C_RESET" "$OUTPUT_DIR"
  } >&2
  return 0
}

count_sources() {
  local active="${OUTPUT_DIR:-}"
  local total=0 found_idx=0 d
  while IFS= read -r d; do
    [ -z "$d" ] && continue
    total=$((total + 1))
    [ "$d" = "$active" ] && found_idx=$total
  done < <(enumerate_known_sources)
  [ "$total" -eq 0 ] && { echo "1 1"; return; }
  if [ "$found_idx" -eq 0 ]; then
    [ -n "$active" ] && total=$((total + 1))
    found_idx=$total
  fi
  echo "$found_idx $total"
}

_any_finalize_work() {
  local d dirs=""
  if [ -d "${OUTPUT_ROOT:-}" ]; then
    for d in "$OUTPUT_ROOT"/*/; do [ -d "$d" ] && dirs="${dirs}${d%/}"$'\n'; done
  fi
  dirs="${dirs}${OUTPUT_DIR:-}"$'\n'"${MENU_SOURCE_DIRS:-}"
  while IFS= read -r d; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    _source_has_finalize_work "$d" && return 0
  done <<< "$dirs"
  return 1
}

any_source_has_live_sampler() {
  local d pf pid dirs=""
  if [ -d "${OUTPUT_ROOT:-}" ]; then
    for d in "$OUTPUT_ROOT"/*/; do [ -d "$d" ] && dirs="${dirs}${d%/}"$'\n'; done
  fi
  dirs="${dirs}${MENU_SOURCE_DIRS:-}"
  while IFS= read -r d; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    for pf in "$d"/mysql_collector_time_series_*.pid "$d"/mysql_collector_pair_*.pid; do
      [ -f "$pf" ] || continue
      pid="$(cat "$pf" 2>/dev/null | tr -d '[:space:]')"
      [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && return 0
    done
  done <<< "$dirs"
  return 1
}

MENU_SOURCE_DIRS=""
_remember_source_dir() {
  [ -n "${1:-}" ] || return 0
  case $'\n'"$MENU_SOURCE_DIRS" in
    *$'\n'"$1"$'\n'*) ;;
    *) MENU_SOURCE_DIRS="${MENU_SOURCE_DIRS}$1"$'\n' ;;
  esac
}

apply_source_subdir() {
  local root="${OUTPUT_ROOT:-${OUTPUT_DIR:-$PWD}}"
  local host="${HOSTNAME_FILE:-mysql}"
  OUTPUT_ROOT="$(cd "$root" 2>/dev/null && pwd || echo "$root")"
  OUTPUT_DIR="$OUTPUT_ROOT/$host"
  local _root_new=0
  [ -d "$OUTPUT_ROOT" ] || _root_new=1
  mkdir -p "$OUTPUT_DIR" 2>/dev/null || {
    printf '  %s✗%s cannot create source subdir %s\n' "$C_RED" "$C_RESET" "$OUTPUT_DIR" >&2
    return 1
  }
  [ "$_root_new" = 1 ] && SESSION_CREATED_ROOTS="${SESSION_CREATED_ROOTS}$(cd "$OUTPUT_ROOT" && pwd)"$'\n'
  _invalidate_sources_cache
  _remember_source_dir "$OUTPUT_DIR"
  sweep_stale_pair_auth "$OUTPUT_DIR"
  printf '  %s✓%s source subdir: %s\n' "$C_DIM" "$C_RESET" "$OUTPUT_DIR" >&2
}

MENU_TAGS=()
MENU_KEYS=()
MENU_DOTS=()
MENU_LABELS=()
MENU_HINTS=()

populate_menu_metadata() {
  scan_output_dir
  sweep_stale_pair_auth "${OUTPUT_DIR:-}"

  state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
  local one_done="${STATE_ONE_TIME_COMPLETED_AT:-}"
  local ts_done="${STATE_TS_COMPLETED_AT:-}"

  local pair_mode="${STATE_ONE_TIME_MODE:-}"
  local pair_pid="${STATE_ONE_TIME_PAIR_PID:-}"
  local pair_snap1_at="${STATE_ONE_TIME_FIRST_SNAP_AT:-}"
  local pair_dur="${STATE_ONE_TIME_PAIR_DURATION_SEC:-}"

  if [ -z "$pair_pid" ] && [ "${ACTIVE_RUN_KIND:-}" = "pair" ]; then
    pair_pid="${ACTIVE_PID:-}"
  fi

  local one_dot one_meta ts_dot ts_meta
  if [ "$pair_mode" = "pair" ] && [ -n "$pair_pid" ] && kill -0 "$pair_pid" 2>/dev/null; then
    local elapsed_sec=0 remaining_sec=0
    if [ -n "$pair_snap1_at" ]; then
      elapsed_sec=$(_iso_elapsed_sec "$pair_snap1_at")
    fi
    [ -n "$pair_dur" ] && remaining_sec=$(( pair_dur - elapsed_sec ))
    [ "$remaining_sec" -lt 0 ] && remaining_sec=0
    one_dot="${C_GREEN}◐${C_RESET}"
    one_meta="pair: snap 1 $(_fmt_seconds_short "$elapsed_sec") ago · snap 2 in $(_fmt_seconds_short "$remaining_sec") · pid $pair_pid"
  elif [ "$pair_mode" = "pair" ] && [ -d "${OUTPUT_DIR:-$PWD}/snap1" ] && [ -z "$one_done" ]; then
    one_dot="${C_YELLOW}⚠${C_RESET}"
    one_meta="pair: snap 1 captured $(_fmt_local_ts "${pair_snap1_at:-}") — bg scheduler died, take snap 2 via [2]"
  elif [ -n "$one_done" ]; then
    one_dot="${C_GREEN}●${C_RESET}"
    local _one_local; _one_local=$(_fmt_local_ts "$one_done")
    if [ "$pair_mode" = "pair" ]; then
      one_meta="last: $_one_local  (pair)"
    else
      one_meta="last: $_one_local"
    fi
  else
    one_dot="${C_DIM}○${C_RESET}"
    one_meta="not run yet"
  fi
  if [ -n "$TS_SAMPLER_PID" ]; then
    local samples_now="0"
    if [ -n "$TS_SAMPLER_NDJSON" ] && [ -f "$TS_SAMPLER_NDJSON" ]; then
      samples_now=$(wc -l < "$TS_SAMPLER_NDJSON" 2>/dev/null | tr -d ' ')
    fi
    ts_dot="${C_GREEN}◐${C_RESET}"
    local iv_h
    iv_h=$(_fmt_seconds_short "${TS_SAMPLER_INTERVAL:-}")
    if [ -n "$iv_h" ]; then
      ts_meta="in progress · pid $TS_SAMPLER_PID · every $iv_h · $samples_now samples"
    else
      ts_meta="in progress · pid $TS_SAMPLER_PID · $samples_now samples"
    fi
  elif [ -n "$TS_LOOSE_NDJSON" ]; then
    local samples_loose="?"
    case "$TS_LOOSE_NDJSON" in
      *.gz) samples_loose=$(gzip -cd "$TS_LOOSE_NDJSON" 2>/dev/null | wc -l | tr -d ' ') ;;
      *)    samples_loose=$(wc -l < "$TS_LOOSE_NDJSON" 2>/dev/null | tr -d ' ') ;;
    esac
    ts_dot="${C_YELLOW}●${C_RESET}"
    ts_meta="stopped · $samples_loose samples · pending finalize ([8] to bundle)"
  elif [ -n "$LAST_TIMESERIES_BUNDLE" ]; then
    ts_dot="${C_GREEN}●${C_RESET}"
    ts_meta="last: $LAST_TIMESERIES_TS  ($LAST_TIMESERIES_SIZE)"
  elif [ -n "$ts_done" ]; then
    ts_dot="${C_GREEN}●${C_RESET}"
    ts_meta="last: $ts_done  (in unified bundle)"
  else
    ts_dot="${C_DIM}○${C_RESET}"
    ts_meta="not run yet"
  fi

  local sec_dot sec_meta
  local sec_done="${STATE_SECURITY_COMPLETED_AT:-}"
  if [ -n "$sec_done" ]; then
    sec_dot="${C_GREEN}●${C_RESET}"
    sec_meta="last: $(_fmt_local_ts "$sec_done")"
    if [ -n "${STATE_SECURITY_OK_COUNT:-}" ]; then
      sec_meta="$sec_meta  ·  ${STATE_SECURITY_OK_COUNT} ok"
      [ "${STATE_SECURITY_FAILED_COUNT:-0}" -gt 0 ] 2>/dev/null && \
        sec_meta="$sec_meta, ${STATE_SECURITY_FAILED_COUNT} failed"
    fi
  else
    sec_dot="${C_DIM}○${C_RESET}"
    sec_meta="not run yet"
  fi

  local sch_dot sch_meta
  local sch_done="${STATE_SCHEMA_AUDIT_COMPLETED_AT:-}"
  local sch_ok="${STATE_SCHEMA_AUDIT_OK_COUNT:-}"
  local sch_to="${STATE_SCHEMA_AUDIT_TIMEOUT_COUNT:-}"
  if [ -n "$sch_done" ]; then
    sch_dot="${C_GREEN}●${C_RESET}"
    local _sch_local; _sch_local=$(_fmt_local_ts "$sch_done")
    if [ -n "$sch_to" ] && [ "${sch_to:-0}" -gt 0 ] 2>/dev/null; then
      sch_meta="last: $_sch_local  ·  ${sch_ok:-0} ok / ${sch_to} timeout"
    else
      sch_meta="last: $_sch_local  ·  ${sch_ok:-?} ok"
    fi
    [ "${STATE_SCHEMA_AUDIT_PSOFF_COUNT:-0}" -gt 0 ] 2>/dev/null && \
      sch_meta="$sch_meta, ${STATE_SCHEMA_AUDIT_PSOFF_COUNT} skipped (performance_schema OFF)"
  else
    sch_dot="${C_DIM}○${C_RESET}"
    sch_meta="not run yet"
    case "${PERF_SCHEMA_ON:-}" in
      1|ON) ;;
      *) sch_meta="not run yet  ·  performance_schema OFF: 3 checks will be skipped" ;;
    esac
  fi

  local end_hint="stop samplers, build bundle" end_dot=" "
  local quit_hint="exit menu — reattach from this dir later"
  local abort_hint="kill DB queries now, still bundle" abort_dot=" "
  MENU_END_IDLE=0; MENU_ABORT_IDLE=0; MENU_READY_BUNDLE=""
  if [ -n "$ACTIVE_PID" ]; then
    end_hint="stop sampler now + build bundle"
    quit_hint="leave running in background · attach later"
  elif ! _any_finalize_work; then
    local _rb="${STATE_LAST_BUNDLE:-}"
    if [ -n "$_rb" ] && [ -f "$_rb" ]; then
      MENU_READY_BUNDLE="$_rb"
      end_hint="bundle ready $(date -r "$_rb" '+%H:%M' 2>/dev/null || date -d "@$(stat -c %Y "$_rb" 2>/dev/null)" '+%H:%M' 2>/dev/null) · run again after new collections"
    else
      MENU_END_IDLE=1
      end_dot="${C_DIM}–${C_RESET}"
      end_hint="${C_DIM}nothing to finalize yet${C_RESET}"
    fi
    if ! any_source_has_live_sampler; then
      MENU_ABORT_IDLE=1
      abort_dot="${C_DIM}–${C_RESET}"
      abort_hint="${C_DIM}nothing running${C_RESET}"
    fi
  fi

  MENU_TAGS=();  MENU_KEYS=();  MENU_DOTS=();  MENU_LABELS=();  MENU_HINTS=()

  _menu_add() {
    MENU_TAGS+=("$1");  MENU_KEYS+=("$2");  MENU_DOTS+=("$3")
    MENU_LABELS+=("$4");  MENU_HINTS+=("$5")
  }

  local _sidx _stot _add_hint _reconnect_hint
  read -r _sidx _stot <<< "$(count_sources)"
  if [ "${_stot:-1}" -ge 2 ]; then
    _add_hint="add another target"
    _reconnect_hint="switch to a saved session or a new target"
  else
    _add_hint="start a second target"
    _reconnect_hint=""
  fi

  _menu_add "time_series"   "1" "$ts_dot"  "Time-series sampling"       "$ts_meta"
  if [ -n "$TS_SAMPLER_PID" ]; then
    one_dot="${C_DIM}–${C_RESET}"
    one_meta="${C_DIM}not available while time-series sampling runs${C_RESET}"
  fi
  _menu_add "one_time"      "2" "$one_dot" "One-time health checks"     "$one_meta"
  _menu_add "security"      "3" "$sec_dot" "Security audit"             "$sec_meta"
  _menu_add "schema_audit"  "4" "$sch_dot" "Schema audit"               "$sch_meta"
  _menu_add "server_info"   "5" " "        "Show server info"           ""
  _menu_add "recent_runs"   "6" " "        "View recent runs"           ""
  _menu_add "reconnect"     "7" " "        "Reconnect / change target"  "$_reconnect_hint"
  _menu_add "end_finalize"  "8" "$end_dot" "End collector and finalize" "$end_hint"
  _menu_add "add_source"    "9" " "        "Add another source"         "$_add_hint"

  _menu_add "help"  "h" " " "Help" ""
  _menu_add "quit"  "q" " " "Quit" "$quit_hint"
  _menu_add "abort" "x" "$abort_dot" "Abort collector" "$abort_hint"
}

# shellcheck disable=SC2088
render_menu_header() {
  local conn_disp="${CONN_HOST:-}"
  if [ -z "$conn_disp" ]; then
    if [ -n "${CONN_SOCKET:-}" ]; then conn_disp="localhost (socket)"; else conn_disp="${HOSTNAME_S:-?}"; fi
  fi
  local ver_disp="${SERVER_VERSION:-?}"
  local _plat; _plat="$(_platform_short)"
  local aurora_tag=""
  [ -n "$_plat" ] && aurora_tag=" · $_plat"

  local out_disp="${OUTPUT_DIR:-./}"
  case "$out_disp" in
    "$HOME"/*) out_disp="~/${out_disp#"$HOME"/}" ;;
    "$HOME")   out_disp="~" ;;
  esac

  local src_info="" sessions_line=""
  local src_total
  read -r _ src_total <<< "$(count_sources)"
  if [ "${src_total:-1}" -ge 2 ]; then
    sessions_line="this one + $((src_total - 1)) saved — [7] to switch"
  fi

  {
    printf '\n%s┏%s┓%s\n' "$C_CYAN" "$RULE" "$C_RESET"
    printf '%s┃%s  %sMySQL Metrics Collector%s  %s(2026 build)%s\n' \
      "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_DIM" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  %sServer    %s  %s  (MySQL %s%b)%b\n' \
      "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET" "$conn_disp" "$ver_disp" "$aurora_tag" "$src_info"
    printf '%s┃%s  %sOutput    %s  %s\n' \
      "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET" "$out_disp"
    if [ -n "$sessions_line" ]; then
      printf '%s┃%s  %sSessions  %s  %s\n' "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET" "$sessions_line"
    fi
    if [ -n "${MENU_READY_BUNDLE:-}" ] && [ -f "$MENU_READY_BUNDLE" ]; then
      printf '%s┃%s  %sBundle    %s  %s✓ ready%s %s  %s(%s)%s\n' "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET" \
        "$C_GREEN" "$C_RESET" "${MENU_READY_BUNDLE##*/}" "$C_DIM" "$(file_size_human "$MENU_READY_BUNDLE")" "$C_RESET"
    fi
    if [ -n "$ACTIVE_PID" ] && [ "${ACTIVE_RUN_KIND:-}" = "pair" ]; then
      local _p_snap1="${STATE_ONE_TIME_FIRST_SNAP_AT:-}"
      local _p_dur="${STATE_ONE_TIME_PAIR_DURATION_SEC:-}"
      local _p_elapsed=0 _p_remaining=0
      if [ -n "$_p_snap1" ]; then
        _p_elapsed=$(_iso_elapsed_sec "$_p_snap1")
      fi
      [ -n "$_p_dur" ] && _p_remaining=$(( _p_dur - _p_elapsed ))
      [ "$_p_remaining" -lt 0 ] && _p_remaining=0
      printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
      printf '%s┃%s  %s◐ Paired check waiting for snap 2%s   pid %s · snap 1 %s ago · snap 2 in %s\n' \
        "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET" \
        "$ACTIVE_PID" "$(_fmt_seconds_short "$_p_elapsed")" \
        "$(_fmt_seconds_short "$_p_remaining")"
      printf '%s┃%s    %s[q] leaves it running · [2] takes snap 2 early · [8] takes snap 2 and builds the bundle%s\n' \
        "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET"
      _render_audit_reminder "before snap 2"
    elif [ -n "$ACTIVE_PID" ]; then
      local samples_disp="0"
      if [ -n "$ACTIVE_RUN_NDJSON" ] && [ -f "$ACTIVE_RUN_NDJSON" ]; then
        samples_disp=$(wc -l < "$ACTIVE_RUN_NDJSON" 2>/dev/null | tr -d ' ')
      fi
      local cadence_disp=""
      local iv_h dur_h
      iv_h=$(_fmt_seconds_short "${ACTIVE_RUN_INTERVAL:-}")
      dur_h=$(_fmt_seconds_short "${ACTIVE_RUN_DURATION:-}")
      if [ -n "$iv_h" ]; then
        if [ -n "$dur_h" ]; then
          cadence_disp="every ${iv_h} · for ${dur_h}"
        else
          cadence_disp="every ${iv_h} · until stopped"
        fi
      fi
      local first_disp=""
      [ "$samples_disp" = "0" ] && [ -n "$iv_h" ] && first_disp=" (first within ${iv_h})"
      printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
      printf '%s┃%s  %s● Sampler running%s   pid %s · %s samples%s · started %s\n' \
        "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET" \
        "$ACTIVE_PID" "$samples_disp" "$first_disp" "${ACTIVE_RUN_STARTED:-?}"
      printf '%s┃%s    %s%s[q] leaves it running, [8] stops it and builds the bundle%s\n' \
        "$C_CYAN" "$C_RESET" "$C_DIM" "${cadence_disp:+$cadence_disp · }" "$C_RESET"
      _render_audit_reminder "before the window ends"
    fi
    printf '%s┗%s┛%s\n' "$C_CYAN" "$RULE" "$C_RESET"
  } >&2
}

render_menu_items() {
  local sel="${1:--1}"
  local i n
  n="${#MENU_TAGS[@]}"
  {
    printf '\n'
    if [ -n "${MENU_NOTICE:-}" ]; then
      printf '  %s%s%s\n\n' "$C_YELLOW" "$MENU_NOTICE" "$C_RESET"
    fi
    for (( i = 0; i < n; i++ )); do
      local key="${MENU_KEYS[$i]}"
      local label="${MENU_LABELS[$i]}"
      local dot="${MENU_DOTS[$i]}"
      local hint="${MENU_HINTS[$i]}"
      local prefix="  " marker=" "

      if [ "$i" = "$sel" ]; then
        prefix="${C_BOLD}▶ "
        marker="${C_RESET}"
        printf '%s[%s] %b %s%-30s%s  %s%s%s%s\n' \
          "$prefix" "$key" "$dot" "$C_BOLD" "$label" "$marker" \
          "$C_DIM" "$hint" "$C_RESET" "$C_RESET"
      else
        printf '%s[%s] %b %-30s  %s%s%s\n' \
          "$prefix" "$key" "$dot" "$label" "$C_DIM" "$hint" "$C_RESET"
      fi
    done
    printf '\n'
    if [ "$sel" = "-1" ]; then
      printf '  %sType a key, then Enter%s\n' "$C_DIM" "$C_RESET"
    else
      printf '  %s↑/↓ to move, Enter to select, number/letter as shortcut%s\n' "$C_DIM" "$C_RESET"
    fi
  } >&2
}

_render_audit_reminder() {
  local when="$1" sec="${STATE_SECURITY_COMPLETED_AT:-}" sch="${STATE_SCHEMA_AUDIT_COMPLETED_AT:-}" what=""
  if [ -z "$sec" ] && [ -z "$sch" ]; then
    what="[3] Security and [4] Schema don't run on their own — run them $when."
  elif [ -z "$sec" ]; then
    what="[3] Security doesn't run on its own — run it $when."
  elif [ -z "$sch" ]; then
    what="[4] Schema doesn't run on its own — run it $when."
  fi
  [ -n "$what" ] || return 0
  printf '%s┃%s    %s%s%s\n' "$C_CYAN" "$C_RESET" "$C_YELLOW" "$what" "$C_RESET"
}

print_menu() {
  populate_menu_metadata
  if [ -t 2 ]; then
    printf '\033[H\033[2J' >&2
  fi
  render_menu_header
  render_menu_items -1
}

tui_redraw() {
  printf '\033[H\033[2J' >&2
  render_menu_header
  render_menu_items "$1"
}

tui_read_choice() {
  populate_menu_metadata
  local n sel=0
  n="${#MENU_TAGS[@]}"
  local key rest
  while true; do
    tui_redraw "$sel"
    IFS= read -rsn1 key || { echo "quit"; return; }
    case "$key" in
      $'\033')
        IFS= read -rsn2 -t 1 rest 2>/dev/null || rest=""
        case "$rest" in
          '[A'|'OA') sel=$(( (sel - 1 + n) % n )) ;;
          '[B'|'OB') sel=$(( (sel + 1) % n )) ;;
          '')        echo "quit"; return ;;
        esac
        ;;
      '')
        echo "${MENU_TAGS[$sel]}"
        return
        ;;
      1) echo "time_series";   return ;;
      2) echo "one_time";      return ;;
      3) echo "security";      return ;;
      4) echo "schema_audit";  return ;;
      5) echo "server_info";   return ;;
      6) echo "recent_runs";   return ;;
      7) echo "reconnect";     return ;;
      8) echo "end_finalize";  return ;;
      9) echo "add_source";    return ;;
      h|H) echo "help";  return ;;
      q|Q) echo "quit";  return ;;
      x|X) echo "abort"; return ;;
    esac
  done
}

line_read_choice() {
  local raw
  read -r -p "$(printf '%s❯%s ' "$C_CYAN" "$C_RESET")" raw
  case "${raw:-}" in
    1)   echo "time_series" ;;
    2)   echo "one_time" ;;
    3)   echo "security" ;;
    4)   echo "schema_audit" ;;
    5)   echo "server_info" ;;
    6)   echo "recent_runs" ;;
    7)   echo "reconnect" ;;
    8)   echo "end_finalize" ;;
    9)   echo "add_source" ;;
    h|H) echo "help" ;;
    q|Q|"") echo "quit" ;;
    x|X) echo "abort" ;;
    *)   echo "unknown:$raw" ;;
  esac
}

read_menu_choice() {
  if [ -t 0 ]; then
    tui_read_choice
  else
    line_read_choice
  fi
}

press_enter() {
  if [ -t 0 ]; then
    printf '\n  %s[Press Enter to return to the menu]%s ' "$C_DIM" "$C_RESET" >&2
    read -r _ || true
  fi
}

_list_pending_loose() {
  local pattern="$1" d="$2" f
  for f in "$d"/$pattern; do
    [ -f "$f" ] || continue
    case "$f" in *time_series*) continue ;; esac
    echo "$f"
  done
}

show_recent_runs() {
  scan_output_dir

  local dir="${OUTPUT_DIR:-$PWD}"
  state_init "$dir" 2>/dev/null || true
  local one_done sec_done sch_done
  one_done="$(state_get one_time_completed_at 2>/dev/null || true)"
  sec_done="$(state_get security_completed_at 2>/dev/null || true)"
  sch_done="$(state_get schema_audit_completed_at 2>/dev/null || true)"
  local pair_mode pair_pid pair_snap1_at pair_dur
  pair_mode="$(state_get one_time_mode 2>/dev/null || true)"
  pair_pid="$(state_get one_time_pair_pid 2>/dev/null || true)"
  pair_snap1_at="$(state_get one_time_first_snap_at 2>/dev/null || true)"
  pair_dur="$(state_get one_time_pair_duration_sec 2>/dev/null || true)"
  local pair_alive=0
  [ -n "$pair_pid" ] && kill -0 "$pair_pid" 2>/dev/null && pair_alive=1

  {
    printf '\n%sRecent runs in:%s %s\n\n' "$C_BOLD" "$C_RESET" "$dir"

    if [ "$pair_alive" = "1" ]; then
      local _elapsed=0 _remaining=0
      if [ -n "$pair_snap1_at" ]; then
        _elapsed=$(_iso_elapsed_sec "$pair_snap1_at")
      fi
      [ -n "$pair_dur" ] && _remaining=$(( pair_dur - _elapsed ))
      [ "$_remaining" -lt 0 ] && _remaining=0
      printf '  %s◐%s  One-time bundle    %s(pair in progress)%s\n' \
        "$C_GREEN" "$C_RESET" "$C_GREEN" "$C_RESET"
      printf '       snap 1 captured: %s\n' "$(_fmt_local_ts "${pair_snap1_at:-}")"
      printf '       snap 1 was %s ago · snap 2 in %s · pid %s\n' \
        "$(_fmt_seconds_short "$_elapsed")" \
        "$(_fmt_seconds_short "$_remaining")" \
        "$pair_pid"
      printf '       %s→ [8] End collector triggers snap 2 + bundle now.%s\n\n' "$C_DIM" "$C_RESET"
    elif [ "$pair_mode" = "pair" ] && [ -d "$dir/snap1" ] && [ -z "$one_done" ]; then
      printf '  %s⚠%s  One-time bundle    %s(pair recovery needed)%s\n' \
        "$C_YELLOW" "$C_RESET" "$C_YELLOW" "$C_RESET"
      printf '       snap 1 captured: %s\n' "$(_fmt_local_ts "${pair_snap1_at:-}")"
      printf '       background scheduler died — take snap 2 via [2] or finalize via [8]\n\n'
    elif [ -n "$LAST_ONESHOT_BUNDLE" ]; then
      printf '  %s●%s  Session bundle\n' "$C_GREEN" "$C_RESET"
      printf '       %s\n' "${LAST_ONESHOT_BUNDLE##*/}"
      local _contains=""
      if [ -n "$one_done" ]; then
        if [ "$pair_mode" = "pair" ]; then
          _contains+="one-time (pair), "
        else
          _contains+="one-time, "
        fi
      fi
      [ -n "$sec_done" ] && _contains+="security, "
      [ -n "$sch_done" ] && _contains+="schema, "
      _contains="${_contains%, }"
      if [ -n "$_contains" ]; then
        printf '       %s%s   (%s)  ·  contains: %s%s\n\n' \
          "$C_DIM" "$LAST_ONESHOT_TS" "$LAST_ONESHOT_SIZE" "$_contains" "$C_RESET"
      else
        printf '       %s%s   (%s)%s\n\n' \
          "$C_DIM" "$LAST_ONESHOT_TS" "$LAST_ONESHOT_SIZE" "$C_RESET"
      fi
    elif [ -n "$one_done" ] || [ -n "$(_list_pending_loose 'mysql_global_status_*.json' "$dir" | head -1)" ]; then
      if [ -n "$one_done" ]; then
        printf '  %s●%s  One-time bundle    %s(pending finalize — completed %s)%s\n' \
          "$C_YELLOW" "$C_RESET" "$C_YELLOW" "$(_fmt_local_ts "$one_done")" "$C_RESET"
      else
        printf '  %s●%s  One-time bundle    %s(pending finalize)%s\n' \
          "$C_YELLOW" "$C_RESET" "$C_YELLOW" "$C_RESET"
      fi
      local _f
      while IFS= read -r _f; do
        [ -n "$_f" ] && printf '       %s%s%s\n' "$C_DIM" "${_f##*/}" "$C_RESET"
      done < <(_list_pending_loose 'mysql_global_status_*.json' "$dir"; \
               _list_pending_loose 'mysql_global_variables_*.json' "$dir"; \
               _list_pending_loose 'mysql_checks_*.json' "$dir"; \
               _list_pending_loose 'mysql_innodb_engine_*.json' "$dir")
      printf '       %s→ [8] End collector will tarball these into a bundle.%s\n\n' "$C_DIM" "$C_RESET"
    else
      printf '  %s○%s  One-time bundle    %snot run yet%s\n\n' "$C_DIM" "$C_RESET" "$C_DIM" "$C_RESET"
    fi

    if [ -n "$LAST_TIMESERIES_BUNDLE" ]; then
      printf '  %s●%s  Time-series bundle\n' "$C_GREEN" "$C_RESET"
      printf '       %s\n' "${LAST_TIMESERIES_BUNDLE##*/}"
      printf '       %s%s   (%s)%s\n\n' "$C_DIM" "$LAST_TIMESERIES_TS" "$LAST_TIMESERIES_SIZE" "$C_RESET"
    elif [ -n "$TS_SAMPLER_PID" ]; then
      printf '  %s◐%s  Time-series bundle  %s(in progress — pid %s)%s\n\n' \
        "$C_GREEN" "$C_RESET" "$C_DIM" "$TS_SAMPLER_PID" "$C_RESET"
    elif [ -n "$(ls "$dir"/mysql_global_status_*time_series*.ndjson 2>/dev/null | head -1)" ] \
      || [ -n "$(ls "$dir"/mysql_global_status_*time_series*.ndjson.gz 2>/dev/null | head -1)" ]; then
      printf '  %s●%s  Time-series bundle  %s(pending finalize)%s\n' \
        "$C_YELLOW" "$C_RESET" "$C_YELLOW" "$C_RESET"
      local _f
      for _f in "$dir"/mysql_global_status_*time_series*.ndjson "$dir"/mysql_global_status_*time_series*.ndjson.gz; do
        [ -f "$_f" ] && printf '       %s%s%s\n' "$C_DIM" "${_f##*/}" "$C_RESET"
      done
      printf '       %s→ [8] End collector will gzip + tarball this into a bundle.%s\n\n' "$C_DIM" "$C_RESET"
    else
      printf '  %s○%s  Time-series bundle  %snot run yet%s\n\n' "$C_DIM" "$C_RESET" "$C_DIM" "$C_RESET"
    fi

    if [ -n "$sec_done" ] && [ -n "$(_list_pending_loose 'mysql_security_*.json' "$dir" | head -1)" ]; then
      printf '  %s●%s  Security audit     %s(pending finalize — completed %s)%s\n' \
        "$C_YELLOW" "$C_RESET" "$C_YELLOW" "$(_fmt_local_ts "$sec_done")" "$C_RESET"
      local _f
      while IFS= read -r _f; do
        [ -n "$_f" ] && printf '       %s%s%s\n' "$C_DIM" "${_f##*/}" "$C_RESET"
      done < <(_list_pending_loose 'mysql_security_*.json' "$dir")
      printf '\n'
    fi
    if [ -n "$sch_done" ] && [ -n "$(_list_pending_loose 'mysql_schema_*.json' "$dir" | head -1)" ]; then
      printf '  %s●%s  Schema audit       %s(pending finalize — completed %s)%s\n' \
        "$C_YELLOW" "$C_RESET" "$C_YELLOW" "$(_fmt_local_ts "$sch_done")" "$C_RESET"
      local _f
      while IFS= read -r _f; do
        [ -n "$_f" ] && printf '       %s%s%s\n' "$C_DIM" "${_f##*/}" "$C_RESET"
      done < <(_list_pending_loose 'mysql_schema_*.json' "$dir"; \
               _list_pending_loose 'mysql_top_queries_*.json' "$dir")
      printf '\n'
    fi

    if [ -n "$ACTIVE_PID" ] && [ "$ACTIVE_RUN_KIND" != "pair" ]; then
      printf '  %s⚠ Active run%s\n' "$C_YELLOW" "$C_RESET"
      printf '       kind:     %s\n' "$ACTIVE_RUN_KIND"
      printf '       pid:      %s\n' "$ACTIVE_PID"
      printf '       started:  %s\n' "$ACTIVE_RUN_STARTED"
      local iv_h dur_h
      iv_h=$(_fmt_seconds_short "${ACTIVE_RUN_INTERVAL:-}")
      dur_h=$(_fmt_seconds_short "${ACTIVE_RUN_DURATION:-}")
      if [ -n "$iv_h" ]; then
        printf '       interval: %s\n' "$iv_h"
      fi
      if [ -n "$dur_h" ]; then
        printf '       duration: %s\n' "$dur_h"
      elif [ -n "$iv_h" ]; then
        printf '       duration: until SIGTERM\n'
      fi
      if [ -n "$ACTIVE_RUN_NDJSON" ] && [ -f "$ACTIVE_RUN_NDJSON" ]; then
        local count
        count=$(wc -l < "$ACTIVE_RUN_NDJSON" 2>/dev/null | tr -d ' ')
        printf '       ndjson:   %s (%s samples so far)\n' "${ACTIVE_RUN_NDJSON##*/}" "${count:-?}"
      fi
      printf '\n'
    fi
  } >&2
}

ask_about_active_run() {
  local desired_kind="$1"
  scan_output_dir
  [ -z "$ACTIVE_PID" ] && return 0

  if [ "$desired_kind" = "time_series" ] && [ -n "${TS_SAMPLER_PID:-}" ] \
     && [ "$ACTIVE_RUN_KIND" != "time_series" ]; then
    local _tpf
    for _tpf in "${OUTPUT_DIR:-$PWD}"/mysql_collector_time_series_*.pid; do
      [ "$(cat "$_tpf" 2>/dev/null)" = "$TS_SAMPLER_PID" ] && break
    done
    ACTIVE_PID="$TS_SAMPLER_PID"
    ACTIVE_PIDFILE="$_tpf"
    ACTIVE_RUN_KIND="time_series"
    ACTIVE_RUN_NDJSON="${TS_SAMPLER_NDJSON:-}"
    ACTIVE_RUN_STARTED="$(format_filename_ts "$_tpf")"
  fi

  [ "$ACTIVE_RUN_KIND" = "$desired_kind" ] || return 0

  local count="0"
  if [ -n "$ACTIVE_RUN_NDJSON" ] && [ -f "$ACTIVE_RUN_NDJSON" ]; then
    count=$(wc -l < "$ACTIVE_RUN_NDJSON" 2>/dev/null | tr -d ' ')
  fi

  {
    printf '\n  %s● Active sampler running%s\n' "$C_GREEN" "$C_RESET"
    printf '       kind:    %s\n' "$ACTIVE_RUN_KIND"
    printf '       pid:     %s\n' "$ACTIVE_PID"
    printf '       started: %s\n' "$ACTIVE_RUN_STARTED"
    printf '       samples: %s\n' "${count:-?}"
    if [ -n "$ACTIVE_RUN_NDJSON" ] && [ -f "$ACTIVE_RUN_NDJSON" ]; then
      printf '       ndjson:  %s\n' "$ACTIVE_RUN_NDJSON"
    fi
    printf '\n'
    printf '  %s[v]%s view live samples       %s(one line per sample; Ctrl-C to return)%s\n' "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET"
    printf '  %s[s]%s stop + finalize         %s(stops sampler, packages bundle, returns to main menu)%s\n' "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET"
    printf '  %s[c]%s cancel                  %s(go back, sampler keeps running)%s\n' "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET"
    printf '\n'
  } >&2

  local choice
  read -r -p "  Choose [c]: " choice
  case "${choice:-c}" in
    v | V)
      _live_samples "${ACTIVE_RUN_NDJSON:-}" "${ACTIVE_RUN_INTERVAL:-}"
      return 1
      ;;
    s | S)
      printf '\n  %s→ stopping sampler%s  pid %s\n' "$C_YELLOW" "$C_RESET" "$ACTIVE_PID" >&2
      collector_pid "$ACTIVE_PID" && kill -TERM "$ACTIVE_PID" 2>/dev/null || true
      local i
      for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        kill -0 "$ACTIVE_PID" 2>/dev/null || break
        sleep 1
      done
      if kill -0 "$ACTIVE_PID" 2>/dev/null; then
        printf '  %s! process still alive after 15s; force-killing%s\n' "$C_YELLOW" "$C_RESET" >&2
        kill_sampler_hard "$ACTIVE_PID"
      fi
      [ -f "$ACTIVE_PIDFILE" ] && rm -f "$ACTIVE_PIDFILE"

      local bundle="" out_dir="${OUTPUT_DIR:-$PWD}"
      if [ -n "$ACTIVE_RUN_NDJSON" ]; then
        local stem
        stem=$(basename "$ACTIVE_RUN_NDJSON" | sed 's/^mysql_global_status_//; s/\.ndjson\(\.gz\)\{0,1\}$//')
        bundle="$out_dir/mysql_collector_${stem}.tar.gz"
      fi

      printf '\n  %s✓ sampler stopped and bundle packaged%s\n' "$C_GREEN" "$C_RESET" >&2
      printf '       samples:  %s\n' "$count" >&2
      if [ -n "$bundle" ] && [ -f "$bundle" ]; then
        local sz; sz=$(file_size_human "$bundle")
        printf '       bundle:   %s%s%s   (%s)\n' "$C_GREEN" "$bundle" "$C_RESET" "$sz" >&2
      else
        printf '       location: %s%s%s\n' "$C_GREEN" "$out_dir" "$C_RESET" >&2
      fi
      printf '\n  %sReturning to main menu. You can re-run, view recent runs, or quit.%s\n\n' "$C_DIM" "$C_RESET" >&2
      scan_output_dir
      return 1
      ;;
    *)
      printf '  %s(cancelled — sampler still running)%s\n' "$C_DIM" "$C_RESET" >&2
      return 1
      ;;
  esac
}

_delete_prior_bundles_for_kind() {
  local dir="$1" kind="$2"
  local count=0 f stem h
  for f in "$dir"/mysql_collector_*.tar.gz; do
    [ -f "$f" ] || continue
    case "$f" in
      *_pair_*) continue ;;
    esac
    if [ "$kind" = "time_series" ]; then
      case "$f" in
        *time_series*) ;;
        *) continue ;;
      esac
    else
      case "$f" in
        *time_series*) continue ;;
      esac
      local _extra
      _extra="$(tar -tzf "$f" 2>/dev/null \
                | grep -m1 -E 'time_series|mysql_security_|mysql_schema_|mysql_top_queries_' || true)"
      if [ -n "$_extra" ]; then
        printf '  %s→ keeping %s (session bundle — also holds time-series/audit data)%s\n' \
          "$C_DIM" "$(basename "$f")" "$C_RESET" >&2
        continue
      fi
    fi
    stem="${f%.tar.gz}"
    printf '  %s→ removing %s%s\n' "$C_DIM" "$(basename "$f")" "$C_RESET" >&2
    rm -f "$f"
    count=$((count + 1))
    for h in "$stem.html" "$stem"__*.html; do
      [ -f "$h" ] || continue
      printf '  %s→ removing %s%s\n' "$C_DIM" "$(basename "$h")" "$C_RESET" >&2
      rm -f "$h"
    done
  done
  echo "$count"
}

_bundle_extra_contents() {
  local list out=""
  list="$(tar -tzf "$1" 2>/dev/null)" || return 0
  printf '%s\n' "$list" | grep -q '^snap1/' && out="${out}paired check, "
  printf '%s\n' "$list" | grep -q 'time_series' && out="${out}time series, "
  printf '%s\n' "$list" | grep -q 'mysql_security_' && out="${out}security audit, "
  printf '%s\n' "$list" | grep -Eq 'mysql_schema_|mysql_top_queries_' && out="${out}schema audit, "
  out="${out%, }"
  printf '%s' "$out" | sed 's/\(.*\), /\1 and /'
}

RERUN_NOTE=""
RERUN_PENDING=0
confirm_rerun() {
  scan_output_dir
  state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
  RERUN_NOTE=""; RERUN_PENDING=0
  case "$1" in
    one_time)
      [ -n "${STATE_ONE_TIME_COMPLETED_AT:-}" ] || return 0
      [ -n "$LAST_ONESHOT_BUNDLE" ] && [ -f "$LAST_ONESHOT_BUNDLE" ] || return 0
      local extra; extra="$(_bundle_extra_contents "$LAST_ONESHOT_BUNDLE")"
      if [ -n "$extra" ]; then
        RERUN_NOTE="A bundle from $LAST_ONESHOT_TS is already here. It also holds the $extra, so it is kept; the new run creates a new bundle."
      else
        RERUN_NOTE="A one-time bundle from $LAST_ONESHOT_TS is already here. A new run removes it and creates a new bundle."
        RERUN_PENDING=1
      fi
      return 0
      ;;
    time_series)
      [ -n "$LAST_TIMESERIES_TS" ] || return 0
      printf '\n  %s↻%s A time-series bundle from %s%s%s is already here.\n' \
        "$C_YELLOW" "$C_RESET" "$C_BOLD" "$LAST_TIMESERIES_TS" "$C_RESET" >&2
      printf '    A new run removes it and creates a new bundle.\n' >&2
      local choice
      read -r -p "  Continue? [y/N]: " choice
      case "${choice:-N}" in
        y|Y|yes|Yes|YES)
          RERUN_PENDING=2
          return 0
          ;;
        *) printf '  %s(cancelled)%s\n' "$C_DIM" "$C_RESET" >&2; return 1 ;;
      esac
      ;;
  esac
  return 0
}

_apply_rerun_removal() {
  local kind label removed
  case "${RERUN_PENDING:-0}" in
    1) kind=one_time;    label="one-time" ;;
    2) kind=time_series; label="time-series" ;;
    *) return 0 ;;
  esac
  RERUN_PENDING=0
  removed=$(_delete_prior_bundles_for_kind "${OUTPUT_DIR:-$PWD}" "$kind")
  [ "${removed:-0}" -gt 0 ] 2>/dev/null && \
    printf '  %s✓ removed the previous %s bundle%s\n' "$C_GREEN" "$label" "$C_RESET" >&2
  return 0
}

_platform_short() {
  if [ "${IS_AURORA:-}" = "true" ]; then echo "Aurora"; return 0; fi
  case "$(detect_dbaas_endpoint "${CONN_HOST:-}")" in
    rds)      echo "RDS" ;;
    cloudsql) echo "Cloud SQL" ;;
    aliyun)   echo "Alibaba Cloud" ;;
    *)        echo "" ;;
  esac
}
_platform_long() {
  if [ "${IS_AURORA:-}" = "true" ]; then echo "Amazon Aurora (${AURORA_VERSION:-?})"; return 0; fi
  case "$(detect_dbaas_endpoint "${CONN_HOST:-}")" in
    rds)      echo "Amazon RDS" ;;
    cloudsql) echo "Google Cloud SQL" ;;
    aliyun)   echo "Alibaba Cloud ApsaraDB" ;;
    *)        echo "self-hosted (no managed-service endpoint detected)" ;;
  esac
}

show_server_info() {
  local perf_disp sys_disp
  case "$PERF_SCHEMA_ON" in
    1 | ON) perf_disp="${C_GREEN}ON${C_RESET}" ;;
    *)      perf_disp="${C_YELLOW}OFF${C_RESET}" ;;
  esac
  if [ "$SYS_SCHEMA_OK" = "1" ]; then
    sys_disp="${C_GREEN}present${C_RESET}"
  else
    sys_disp="${C_YELLOW}absent or not readable${C_RESET}"
  fi
  local endpoint_disp
  if [ -n "${CONN_LOGIN_PATH:-}" ]; then
    endpoint_disp="(login-path: ${CONN_LOGIN_PATH})"
  elif [ -n "${CONN_SOCKET:-}" ]; then
    endpoint_disp="${CONN_USER:-?}@(socket: ${CONN_SOCKET})"
  elif [ -n "${CONN_HOST:-}" ] && [ -n "${CONN_USER:-}" ]; then
    endpoint_disp="${CONN_USER}@${CONN_HOST}:${CONN_PORT:-3306}"
  elif [ -n "${CONN_DEFAULTS_FILE:-}" ]; then
    endpoint_disp="(defaults-file: ${CONN_DEFAULTS_FILE})"
  else
    endpoint_disp="(unknown)"
  fi
  local uptime_s="" ro="" cipher="" tlsver="" role="" rs src lag
  uptime_s=$(mysql_query "SHOW GLOBAL STATUS LIKE 'Uptime'" 2>/dev/null | awk '{print $2}')
  ro=$(mysql_query "SELECT @@global.read_only" 2>/dev/null)
  cipher=$(mysql_query "SHOW SESSION STATUS LIKE 'Ssl_cipher'" 2>/dev/null | awk '{print $2}')
  tlsver=$(mysql_query "SHOW SESSION STATUS LIKE 'Ssl_version'" 2>/dev/null | awk '{print $2}')
  case "$ro" in 1|ON) ro="ON" ;; 0|OFF) ro="OFF" ;; *) ro="?" ;; esac
  if rs=$(mysql_query "SHOW REPLICA STATUS\\G" 2>/dev/null); then
    src=$(printf '%s\n' "$rs" | sed -n 's/^ *\(Source\|Master\)_Host: *//p' | head -1)
    lag=$(printf '%s\n' "$rs" | sed -n 's/^ *Seconds_Behind_\(Source\|Master\): *//p' | head -1)
    if [ -n "$src" ]; then
      role="replica of $src · lag ${lag:-?}${lag:+s}"
      [ "$lag" = "NULL" ] && role="replica of $src · replication stopped"
    else
      role="primary"
    fi
  fi
  local tls_disp
  if [ -n "$cipher" ]; then
    tls_disp="${tlsver:-TLS} · $cipher"
  else
    tls_disp="${C_YELLOW}not encrypted${C_RESET}"
  fi
  local ver_label="MySQL ${SERVER_VERSION}"
  [ -n "${VERSION_COMMENT:-}" ] && ver_label="$ver_label (${VERSION_COMMENT})"
  {
    printf '\n%sServer info%s\n' "$C_BOLD" "$C_RESET"
    printf '  Endpoint             %s\n' "$endpoint_disp"
    printf '  Version              %s\n' "$ver_label"
    printf '  Platform             %s\n' "$(_platform_long)"
    printf '  Hostname             %s\n' "$HOSTNAME_S"
    printf '  Uptime               %s\n' "$(_fmt_seconds_short "${uptime_s:-}")"
    if [ -n "$role" ]; then
      printf '  Role                 %s · read_only %s\n' "$role" "$ro"
    else
      printf '  Role                 read_only %s  %s(replica status not readable)%s\n' "$ro" "$C_DIM" "$C_RESET"
    fi
    printf '  TLS                  %b\n' "$tls_disp"
    printf '  performance_schema   %b\n' "$perf_disp"
    printf '  sys schema           %b\n' "$sys_disp"
  } >&2
}

_parse_pair_duration() {
  local input="$1" num suffix
  if [[ "$input" =~ ^([0-9]+)([smhd]?)$ ]]; then
    num="${BASH_REMATCH[1]}"
    num="${num#"${num%%[!0]*}"}"; num="${num:-0}"
    suffix="${BASH_REMATCH[2]}"
  else
    return 1
  fi
  case "$suffix" in
    "" | s) ;;
    m) num=$((num * 60)) ;;
    h) num=$((num * 3600)) ;;
    d) num=$((num * 86400)) ;;
  esac
  local min_sec="${MC_PAIR_MIN_DURATION_SEC:-3600}"
  if [ "$num" -lt "$min_sec" ] || [ "$num" -gt 604800 ]; then
    return 1
  fi
  echo "$num"
}

prompt_oneshot_mode_choice() {
  {
    printf '\n%s┏%s┓%s\n' "$C_CYAN" "$RULE" "$C_RESET"
    printf '%s┃%s  %sOne-time health check — pick a mode%s\n' \
      "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    if [ -n "${RERUN_NOTE:-}" ]; then
      local _rl
      while IFS= read -r _rl; do
        printf '%s┃%s  %s%s%s\n' "$C_CYAN" "$C_RESET" "$C_YELLOW" "$_rl" "$C_RESET"
      done < <(printf '↻ %s\n' "$RERUN_NOTE" | fold -s -w 64 | sed '2,$s/^/  /')
      printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    fi
    printf '%s┃%s    [a]  single snapshot now\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s         %scounters averaged over server uptime — quick, ready immediately%s\n' \
      "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [b]  paired snapshot (capture now + again after ~24h)%s — default%s\n' \
      "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s         %scounters scoped to the 24h delta — far more accurate on%s\n' \
      "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET"
    printf '%s┃%s         %slong-uptime hosts. Quit anytime; re-attach later to finish.%s\n' \
      "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [c]  cancel — back to main menu\n' "$C_CYAN" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_CYAN" "$RULE" "$C_RESET"
  } >&2
  local ans
  read -r -p "  Choice [b]: " ans
  case "${ans:-b}" in
    a|A) echo "single" ;;
    b|B) echo "pair" ;;
    c|C|*) echo "cancel" ;;
  esac
}

prompt_pair_duration() {
  local default_sec=86400
  local min_sec="${MC_PAIR_MIN_DURATION_SEC:-3600}"
  local min_label="1h"
  [ "$min_sec" -lt 3600 ] && min_label="${min_sec}s"
  {
    printf '\n%s┏%s┓%s\n' "$C_CYAN" "$RULE" "$C_RESET"
    printf '%s┃%s  %sPaired one-time check — wait between snaps%s\n' \
      "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  Snap 1 is taken NOW. A background process wakes up after\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  the chosen wait to take snap 2 and finalize the bundle.\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  Quit anytime — the background process keeps running.\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  Re-attach to take snap 2 early via [2] or to finalize via [8].\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  Wait between snaps  (default 24h · range %s – 7d)\n' "$C_CYAN" "$C_RESET" "$min_label"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [N]      type a number with unit (e.g. 6h, 12h, 2d)\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [Enter]  accept default (24h)\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [c]      cancel — back to main menu\n' "$C_CYAN" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_CYAN" "$RULE" "$C_RESET"
  } >&2
  local raw parsed
  while true; do
    read -r -p "  Wait [24h]: " raw
    case "${raw:-}" in
      "") echo "$default_sec"; return 0 ;;
      c|C) echo "cancel"; return 0 ;;
      *)
        parsed=$(_parse_pair_duration "$raw" 2>/dev/null) || {
          printf '  %s(invalid — use e.g. 6h, 12h, 2d; range %s..7d)%s\n' \
            "$C_YELLOW" "$min_label" "$C_RESET" >&2
          continue
        }
        echo "$parsed"
        return 0
        ;;
    esac
  done
}

prompt_pair_inflight_action() {
  state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
  local snap1_at duration_sec
  snap1_at="$(state_get one_time_first_snap_at)"
  duration_sec="$(state_get one_time_pair_duration_sec)"
  local delta_sec=0
  if [ -n "$snap1_at" ]; then
    delta_sec=$(_iso_elapsed_sec "$snap1_at")
  fi
  {
    printf '\n%s┏%s┓%s\n' "$C_CYAN" "$RULE" "$C_RESET"
    printf '%s┃%s  %sOne-time pair — snap 2 pending%s\n' \
      "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  Snap 1 captured:   %s   (%s ago)\n' \
      "$C_CYAN" "$C_RESET" "$(_fmt_local_ts "${snap1_at:-}")" "$(_fmt_seconds_short "$delta_sec")"
    printf '%s┃%s  Planned wait:      %s   (at least %s recommended)\n' \
      "$C_CYAN" "$C_RESET" "$(_fmt_seconds_short "${duration_sec:-86400}")" \
      "$(_fmt_seconds_short "${MC_PAIR_MIN_DURATION_SEC:-3600}")"
    if [ "$delta_sec" -lt "${duration_sec:-86400}" ]; then
      printf '%s┃%s  %s⚠ taking snap 2 now will short-cut the planned wait%s\n' \
        "$C_CYAN" "$C_RESET" "$C_YELLOW" "$C_RESET"
    fi
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [c]  cancel — back to main menu, bg keeps running (default)\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [w]  wait — exit menu, bg keeps running (re-attach later)\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [y]  take snap 2 now — SHORT-CUTS the planned wait; bundle ready\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [r]  restart — discard snap 1, take a fresh snap 1 (loses planned wait)\n' "$C_CYAN" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_CYAN" "$RULE" "$C_RESET"
  } >&2
  local ans
  read -r -p "  Choice [c]: " ans
  case "${ans:-c}" in
    y|Y|yes|Yes|YES) echo "take_now" ;;
    w|W) echo "wait_quit" ;;
    r|R) echo "restart" ;;
    c|C|*) echo "cancel" ;;
  esac
}

prompt_pair_early_finalize_confirm() {
  state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
  local snap1_at duration_sec
  snap1_at="$(state_get one_time_first_snap_at)"
  duration_sec="$(state_get one_time_pair_duration_sec)"
  local delta_sec=0
  if [ -n "$snap1_at" ]; then
    delta_sec=$(_iso_elapsed_sec "$snap1_at")
  fi
  local remaining=0
  [ -n "$duration_sec" ] && remaining=$(( duration_sec - delta_sec ))
  [ "$remaining" -lt 0 ] && remaining=0
  local min_recommended=3600
  local below_recommended=0
  [ "$delta_sec" -lt "$min_recommended" ] && below_recommended=1
  {
    printf '\n%s┏%s┓%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
    printf '%s┃%s  %s⚠ Paired one-time check is mid-flight%s\n' \
      "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s  Snap 1 captured:   %s   (%s ago)\n' \
      "$C_YELLOW" "$C_RESET" "$(_fmt_local_ts "${snap1_at:-}")" "$(_fmt_seconds_short "$delta_sec")"
    printf '%s┃%s  Snap 2 scheduled:  in %s   (planned wait %s)\n' \
      "$C_YELLOW" "$C_RESET" \
      "$(_fmt_seconds_short "$remaining")" \
      "$(_fmt_seconds_short "${duration_sec:-86400}")"
    printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s  Finalizing NOW takes snap 2 immediately and abandons the\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s  planned wait. The snap1→snap2 delta drives the rate-based\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s  cards in the report — short windows give noisy / less\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s  representative results.\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
    if [ "$below_recommended" = "1" ]; then
      printf '%s┃%s  Recommended minimum delta:  %s≥ %s%s\n' \
        "$C_YELLOW" "$C_RESET" "$C_BOLD" "$(_fmt_seconds_short "$min_recommended")" "$C_RESET"
      printf '%s┃%s  Current delta:              %s%s%s   %s⚠ below recommendation%s\n' \
        "$C_YELLOW" "$C_RESET" "$C_BOLD" "$(_fmt_seconds_short "$delta_sec")" "$C_RESET" \
        "$C_YELLOW" "$C_RESET"
      printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
    fi
    printf '%s┃%s    [y]  yes, take snap 2 now and finalize\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s    [c]  cancel — back to main menu (default)\n' "$C_YELLOW" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
  } >&2
  local ans
  read -r -p "  Choice [c]: " ans
  case "${ans:-c}" in
    y|Y|yes|Yes|YES) echo "take_now" ;;
    c|C|*) echo "cancel" ;;
  esac
}

prompt_pair_recovery_action() {
  state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
  local snap1_at; snap1_at="$(state_get one_time_first_snap_at)"
  {
    printf '\n%s┏%s┓%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
    printf '%s┃%s  %s⚠ One-time pair — background scheduler died%s\n' \
      "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s  Snap 1 is on disk (captured %s) but the scheduled snap 2\n' \
      "$C_YELLOW" "$C_RESET" "$(_fmt_local_ts "${snap1_at:-}")"
    printf '%s┃%s  process is gone (OOM-killed, machine restart, etc.).\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s    [y]  take snap 2 now — recovers the pair (default)\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s    [r]  discard snap 1, start a fresh pair\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s    [c]  cancel — back to main menu\n' "$C_YELLOW" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
  } >&2
  local ans
  read -r -p "  Choice [y]: " ans || { echo >&2; ans=c; }
  case "${ans:-y}" in
    y|Y|yes|Yes|YES) echo "take_now" ;;
    r|R) echo "discard" ;;
    c|C|*) echo "cancel" ;;
  esac
}

handle_oneshot_action() {
  state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
  local pair_pid; pair_pid="$(state_get one_time_pair_pid)"
  local out_dir="${OUTPUT_DIR:-$PWD}"

  if [ -n "$pair_pid" ] && kill -0 "$pair_pid" 2>/dev/null; then
    local act; act=$(prompt_pair_inflight_action)
    case "$act" in
      take_now)  pair_finalize_now ;;
      wait_quit) printf '  %s(pair bg still running — exiting menu; bundle finalizes auto)%s\n' \
                   "$C_DIM" "$C_RESET" >&2
                 return 3 ;;
      restart)
        printf '  %skilling bg scheduler + discarding snap 1...%s\n' \
          "$C_DIM" "$C_RESET" >&2
        collector_pid "$pair_pid" && kill -KILL "$pair_pid" 2>/dev/null || true
        local _w
        for _w in 1 2 3 4 5; do kill -0 "$pair_pid" 2>/dev/null || break; sleep 1; done
        rm -rf "$out_dir/snap1" "$out_dir/snap2" "$out_dir/auth.cnf"
        rm -f "$(state_get one_time_pair_pidfile)"
        state_set \
          "one_time_mode=" "one_time_pair_pid=" "one_time_pair_pidfile=" \
          "one_time_first_snap_at=" "one_time_second_snap_at=" \
          "one_time_pair_duration_sec=" "one_time_pair_restart_warning="
        _handle_oneshot_fresh
        ;;
      cancel|*) return 2 ;;
    esac
    return 0
  fi

  if [ -d "$out_dir/snap1" ] && [ -z "$(state_get one_time_completed_at)" ]; then
    local act; act=$(prompt_pair_recovery_action)
    case "$act" in
      take_now) pair_finalize_now ;;
      discard)
        printf '  %sdiscarding snap 1...%s\n' "$C_DIM" "$C_RESET" >&2
        rm -rf "$out_dir/snap1" "$out_dir/snap2" "$out_dir/auth.cnf"
        state_set \
          "one_time_mode=" "one_time_first_snap_at=" "one_time_second_snap_at=" \
          "one_time_pair_pid=" "one_time_pair_pidfile=" \
          "one_time_pair_duration_sec=" "one_time_pair_restart_warning="
        _handle_oneshot_fresh
        ;;
      cancel|*) return 2 ;;
    esac
    return 0
  fi

  _handle_oneshot_fresh
}

_handle_oneshot_fresh() {
  check_process_grant "The one-time check" || return 0
  local mode; mode=$(prompt_oneshot_mode_choice)
  case "$mode" in
    single)
      echo "" >&2
      _apply_rerun_removal
      run_oneshot_mode || printf '%s(one-time run reported errors)%s\n' "$C_RED" "$C_RESET" >&2
      ;;
    pair)
      local dur; dur=$(prompt_pair_duration)
      [ "$dur" = "cancel" ] && return 2
      _apply_rerun_removal
      run_oneshot_pair_start "$dur" || \
        printf '%s(pair start failed)%s\n' "$C_RED" "$C_RESET" >&2
      ;;
    cancel|*) return 2 ;;
  esac
  return 0
}

prompt_timeseries_config() {
  {
    printf '\n%sTime-series sampling%s\n' "$C_BOLD" "$C_RESET"
  } >&2

  local raw_int raw_dur confirm iv
  while :; do
    read -r -p "  Interval (≥20s and ≤10min recommended) [${DEFAULT_INTERVAL}]: " raw_int
    INTERVAL_RAW="${raw_int:-$DEFAULT_INTERVAL}"
    iv=$(parse_interval "$INTERVAL_RAW") || continue
    break
  done

  read -r -p "  Duration         (e.g. 30m, 2h; blank = until SIGTERM): " raw_dur
  DURATION_RAW="$raw_dur"
  parse_duration "$DURATION_RAW" >/dev/null || return 1

  printf '  %sOutput dir:%s      %s\n' "$C_DIM" "$C_RESET" "${OUTPUT_DIR:-./}" >&2

  read -r -p "  Confirm and start? [Y/n]: " confirm || { echo >&2; confirm=n; }
  case "${confirm:-Y}" in
    y|Y|yes|Yes|YES) return 0 ;;
    *)     return 1 ;;
  esac
}

# shellcheck disable=SC2088
add_another_source() {
  if [ -z "$OUTPUT_ROOT" ]; then
    printf '\n  %s(no output root yet — pick a target first)%s\n' "$C_DIM" "$C_RESET" >&2
    return 1
  fi
  _invalidate_sources_cache

  {
    printf '\n%s┏%s┓%s\n' "$C_CYAN" "$RULE" "$C_RESET"
    printf '%s┃%s  %sAdding another source%s\n' "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s  The previous source keeps running in its own subdir;\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  any background sampler there continues unaffected.\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  This menu will switch focus to the new target.\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s\n'                                                      "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [y]  yes, continue to the connection wizard\n'        "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [c]  cancel — back to main menu\n'                    "$C_CYAN" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_CYAN" "$RULE" "$C_RESET"
  } >&2
  local ans
  while true; do
    read -r -p "  Choice [y]: " ans || { echo >&2; ans=c; }
    case "${ans:-y}" in
      y|Y|yes|Yes|YES) break ;;
      c|C) printf '  %s(cancelled — back to main menu)%s\n' "$C_DIM" "$C_RESET" >&2; return 2 ;;
    esac
  done

  printf '\n%sOutput%s\n' "$C_BOLD" "$C_RESET" >&2
  local _default_root
  _default_root="$(dirname "$SCRIPT_PATH" 2>/dev/null)"
  [ -z "$_default_root" ] && _default_root="${PWD:-$OUTPUT_ROOT}"
  local _new_root_raw _new_root
  read -r -p "  Save bundles in [$_default_root]: " _new_root_raw
  if [ -z "$_new_root_raw" ]; then
    _new_root="$_default_root"
  else
    case "$_new_root_raw" in
      "~")   _new_root="$HOME" ;;
      "~/"*) _new_root="$HOME/${_new_root_raw#~/}" ;;
      /*)    _new_root="$_new_root_raw" ;;
      *)     _new_root="$_default_root/$_new_root_raw" ;;
    esac
    local _root_new=0
    [ -d "$_new_root" ] || _root_new=1
    if ! mkdir -p "$_new_root" 2>/dev/null; then
      printf '  %s✗%s cannot create %s\n' "$C_RED" "$C_RESET" "$_new_root" >&2
      return 1
    fi
    _new_root="$(cd "$_new_root" && pwd)"
    [ "$_root_new" = 1 ] && SESSION_CREATED_ROOTS="${SESSION_CREATED_ROOTS}${_new_root}"$'\n'
  fi

  local _save_OUTPUT_ROOT="${OUTPUT_ROOT:-}"
  local _save_OUTPUT_DIR="${OUTPUT_DIR:-}"
  local _save_HOSTNAME_FILE="${HOSTNAME_FILE:-}"
  local _save_HOSTNAME_S="${HOSTNAME_S:-}"
  local _save_SERVER_VERSION="${SERVER_VERSION:-}"
  local _save_STATE_FILE="${STATE_FILE:-}"
  local _save_CRED_DIR="${CRED_DIR:-}"
  local _save_CONN_DEFAULTS_FILE="${CONN_DEFAULTS_FILE:-}"
  local _save_CONN_LOGIN_PATH="${CONN_LOGIN_PATH:-}"
  local _save_CONN_HOST="${CONN_HOST:-}"
  local _save_CONN_PORT="${CONN_PORT:-}"
  local _save_CONN_SOCKET="${CONN_SOCKET:-}"
  local _save_CONN_USER="${CONN_USER:-}"
  local _save_CONN_SSL_MODE="${CONN_SSL_MODE:-}"
  local _save_CONN_SSL_CA="${CONN_SSL_CA:-}"
  local _save_CONN_SSL_CERT="${CONN_SSL_CERT:-}"
  local _save_CONN_SSL_KEY="${CONN_SSL_KEY:-}"

  _rollback_add_source() {
    if [ -n "${CRED_DIR:-}" ] && [ "$CRED_DIR" != "$_save_CRED_DIR" ] \
       && [ -d "$CRED_DIR" ]; then
      rm -rf "$CRED_DIR"
    fi
    OUTPUT_ROOT="$_save_OUTPUT_ROOT"
    OUTPUT_DIR="$_save_OUTPUT_DIR"
    HOSTNAME_FILE="$_save_HOSTNAME_FILE"
    HOSTNAME_S="$_save_HOSTNAME_S"
    SERVER_VERSION="$_save_SERVER_VERSION"
    STATE_FILE="$_save_STATE_FILE"
    CRED_DIR="$_save_CRED_DIR"
    CONN_DEFAULTS_FILE="$_save_CONN_DEFAULTS_FILE"
    CONN_LOGIN_PATH="$_save_CONN_LOGIN_PATH"
    CONN_HOST="$_save_CONN_HOST"
    CONN_PORT="$_save_CONN_PORT"
    CONN_SOCKET="$_save_CONN_SOCKET"
    CONN_USER="$_save_CONN_USER"
    CONN_SSL_MODE="$_save_CONN_SSL_MODE"
    CONN_SSL_CA="$_save_CONN_SSL_CA"
    CONN_SSL_CERT="$_save_CONN_SSL_CERT"
    CONN_SSL_KEY="$_save_CONN_SSL_KEY"
  }

  CONN_DEFAULTS_FILE=""
  CONN_LOGIN_PATH=""
  CONN_HOST=""
  CONN_PORT=""
  CONN_SOCKET=""
  CONN_USER=""
  CONN_SSL_MODE=""
  CONN_SSL_CA=""
  CONN_SSL_CERT=""
  CONN_SSL_KEY=""
  CRED_DIR=""
  OUTPUT_ROOT="$_new_root"
  OUTPUT_DIR=""
  HOSTNAME_FILE=""
  STATE_FILE=""
  printf '  %s✓%s output root: %s\n' "$C_GREEN" "$C_RESET" "$OUTPUT_ROOT" >&2

  if ! connection_wizard; then
    _rollback_add_source
    printf '%swizard failed — reverted to previous source%s\n' "$C_RED" "$C_RESET" >&2
    return 1
  fi
  hydrate_conn_host_from_defaults
  if ! run_capability_probe; then
    _rollback_add_source
    printf '%scould not connect — reverted to previous source%s\n' "$C_RED" "$C_RESET" >&2
    return 1
  fi
  preflight_check || true

  local _existing_dir="$OUTPUT_ROOT/${HOSTNAME_FILE:-}"
  if [ -n "${HOSTNAME_FILE:-}" ] && [ -d "$_existing_dir" ]; then
    local _live_pid="" _pf
    for _pf in "$_existing_dir"/mysql_collector_time_series_*.pid "$_existing_dir"/mysql_collector_pair_*.pid; do
      [ -f "$_pf" ] || continue
      _live_pid="$(cat "$_pf" 2>/dev/null | tr -d '[:space:]')"
      if [ -n "$_live_pid" ] && kill -0 "$_live_pid" 2>/dev/null; then
        break
      fi
      _live_pid=""
    done
    if [ -n "$_live_pid" ]; then
      printf '\n  %s⚠%s This server already has a live sampler in this output root:\n' \
        "$C_YELLOW" "$C_RESET" >&2
      printf '       %s%s%s  (pid %s)\n\n' "$C_DIM" "$_existing_dir" "$C_RESET" "$_live_pid" >&2
      local _dup_ans
      read -r -p "  Continue anyway? [y/N]: " _dup_ans
      case "${_dup_ans:-N}" in
        y|Y|yes|Yes|YES) ;;
        *)
          _rollback_add_source
          printf '  %s(cancelled — reverted to previous source)%s\n' "$C_DIM" "$C_RESET" >&2
          return 2
          ;;
      esac
    fi
  fi

  if ! apply_source_subdir; then
    _rollback_add_source
    printf '%scould not set up new source subdir — reverted to previous source%s\n' \
      "$C_RED" "$C_RESET" >&2
    return 1
  fi

  if [ -n "$_save_CRED_DIR" ] && [ -d "$_save_CRED_DIR" ] \
     && [ "$_save_CRED_DIR" != "${CRED_DIR:-}" ]; then
    rm -rf "$_save_CRED_DIR"
  fi

  _persist_connection_state
  printf '\n  %s✓ now connected to%s %s%s%s · subdir %s\n' \
    "$C_GREEN" "$C_RESET" "$C_BOLD" "$HOSTNAME_S" "$C_RESET" "$OUTPUT_DIR" >&2
}

_pair_snap1_as_oneshot() {
  local d="${1%/}" host ts stem
  [ -d "$d/snap1" ] && [ ! -d "$d/snap2" ] && [ -f "$d/snap1/mysql_global_status.json" ] || return 1
  state_init "$d" 2>/dev/null || true
  host="$(state_get host_used)"; [ -n "$host" ] || host="$(basename "$d")"
  ts="$(timestamp)"
  for stem in global_status global_variables checks; do
    [ -f "$d/snap1/mysql_${stem}.json" ] && mv -f "$d/snap1/mysql_${stem}.json" "$d/mysql_${stem}_${host}_${ts}.json"
  done
  rm -rf "$d/snap1" "$d/auth.cnf"
  rm -f "$d"/mysql_collector_pair_*.pid
  state_set "one_time_mode=" "one_time_pair_pid=" "one_time_pair_pidfile=" \
    "one_time_first_snap_at=" "one_time_pair_duration_sec="
  printf '  %s→ pair snap 1 kept as a one-time snapshot (%s)%s\n' "$C_DIM" "$(basename "$d")" "$C_RESET" >&2
}

abort_collector() {
  MC_NO_MORE_QUERIES=1

  printf '\n  %s→ no more DB queries will be issued%s\n' "$C_DIM" "$C_RESET" >&2

  local pid_path killed_any=0 sub
  _abort_kill_dir() {
    local d="${1%/}" pp cand
    for pp in "$d"/mysql_collector_time_series_*.pid; do
      [ -f "$pp" ] || continue
      cand=$(cat "$pp" 2>/dev/null || true)
      if [ -n "$cand" ] && collector_pid "$cand"; then
        printf '  %s→ SIGTERM ts sampler pid %s%s\n' "$C_DIM" "$cand" "$C_RESET" >&2
        kill -TERM "$cand" 2>/dev/null || true
        killed_any=1
      fi
    done
    for pp in "$d"/mysql_collector_pair_*.pid; do
      [ -f "$pp" ] || continue
      cand=$(cat "$pp" 2>/dev/null || true)
      if [ -n "$cand" ] && collector_pid "$cand"; then
        printf '  %s→ SIGKILL pair finalizer pid %s (no surprise bundle)%s\n' "$C_DIM" "$cand" "$C_RESET" >&2
        kill -KILL "$cand" 2>/dev/null || true
        rm -f "$d/auth.cnf" 2>/dev/null || true
        killed_any=1
      fi
    done
  }
  local _abort_dirs="" _ad
  if [ -d "${OUTPUT_ROOT:-}" ]; then
    for sub in "$OUTPUT_ROOT"/*/; do
      [ -d "$sub" ] && _abort_dirs="${_abort_dirs}${sub%/}"$'\n'
    done
  fi
  [ -n "${OUTPUT_DIR:-}" ] && [ -d "$OUTPUT_DIR" ] && _abort_dirs="${_abort_dirs}${OUTPUT_DIR}"$'\n'
  _abort_dirs="$(printf '%s%s' "$_abort_dirs" "$MENU_SOURCE_DIRS" | awk 'NF && !seen[$0]++')"

  while IFS= read -r _ad; do
    [ -d "$_ad" ] && _abort_kill_dir "$_ad"
  done <<< "$_abort_dirs"

  while IFS= read -r _ad; do
    [ -d "$_ad" ] && { _pair_snap1_as_oneshot "$_ad" || true; }
  done <<< "$_abort_dirs"

  local our_pid="$$"
  local mysql_pids
  mysql_pids=$(ps -o ppid=,pid=,comm= 2>/dev/null \
    | awk -v p="$our_pid" '$1==p && $3 ~ /(^|\/)mysql$/ {print $2}')
  if [ -n "$mysql_pids" ]; then
    local mp
    for mp in $mysql_pids; do
      printf '  %s→ SIGTERM mysql client pid %s%s\n' "$C_DIM" "$mp" "$C_RESET" >&2
      kill -TERM "$mp" 2>/dev/null || true
      killed_any=1
    done
  fi

  if [ "$killed_any" = "0" ]; then
    printf '  %s→ no active samplers or in-flight clients to kill%s\n' "$C_DIM" "$C_RESET" >&2
  fi

  _ABORT_BUNDLES=()
  _ABORT_PENDING=()
  _abort_finalize_all() {
    local d b
    while IFS= read -r d; do
      [ -d "$d" ] || continue
      _source_has_finalize_work "$d" || continue
      FINALIZE_LAST_BUNDLE=""; FINALIZE_LAST_SESSION_BUNDLE=""; FINALIZE_LAST_TS_BUNDLE=""
      EMIT_FINALIZE_SUMMARY=0 QUIET_SEC_PROMPT=1 MC_RUN_FINALIZE_PROMPTS=0 \
        _finalize_one_source "$d" quiet || true
      [ -n "${FINALIZE_LAST_PENDING:-}" ] && _ABORT_PENDING+=("$FINALIZE_LAST_PENDING")
      if [ -n "${FINALIZE_LAST_BUNDLE:-}" ] && [ -f "$FINALIZE_LAST_BUNDLE" ]; then
        _ABORT_BUNDLES+=("$FINALIZE_LAST_BUNDLE")
      else
        for b in "${FINALIZE_LAST_SESSION_BUNDLE:-}" "${FINALIZE_LAST_TS_BUNDLE:-}"; do
          [ -n "$b" ] && [ -f "$b" ] && _ABORT_BUNDLES+=("$b")
        done
      fi
    done <<< "$_abort_dirs"
  }
  local _fin_log
  _fin_log="$(mktemp "${TMPDIR:-/tmp}/mc_abort_finalize.XXXXXX")" || _fin_log=""
  if [ -n "$_fin_log" ]; then
    _abort_finalize_all >"$_fin_log" 2>&1 || true
    sed "s/^/  /" "$_fin_log" >&2 || true
    rm -f "$_fin_log"
  else
    _abort_finalize_all >&2 || true
  fi

  {
    if [ "${#_ABORT_BUNDLES[@]}" -gt 0 ]; then
      printf '\n  %s✓ Collector aborted — partial bundle saved%s\n' "$C_GREEN" "$C_RESET"
    elif [ "${#_ABORT_PENDING[@]}" -gt 0 ]; then
      printf '\n  %s✗ Collector aborted — collected files not bundled (manifest.json could not be written)%s\n' "$C_RED" "$C_RESET"
    else
      printf '\n  %s✓ Collector aborted — nothing had been collected, so no bundle%s\n' "$C_GREEN" "$C_RESET"
    fi
    local _ap
    for _ap in ${_ABORT_PENDING[@]+"${_ABORT_PENDING[@]}"}; do
      printf '  kept in %s — to bundle them, run:\n      %q --attach=%q\n    and pick [8]\n' "$_ap" "$SCRIPT_PATH" "$(cd "$_ap" 2>/dev/null && pwd || echo "$_ap")"
    done
    printf '\n'
  } >&2

  if [ "${#_ABORT_BUNDLES[@]}" -gt 0 ]; then
    local _ab
    for _ab in "${_ABORT_BUNDLES[@]}"; do
      printf 'Upload this bundle for analysis: %s\n' "$_ab"
    done
  else
    local _ad_root
    while IFS= read -r _ad; do
      [ -d "$_ad" ] || continue
      [ "$(ls -A "$_ad" 2>/dev/null)" = ".collector_state.json" ] || continue
      _ad_root="$(cd "$(dirname "$_ad")" 2>/dev/null && pwd)"
      rm -f "$_ad/.collector_state.json" && rmdir "$_ad" 2>/dev/null || continue
      printf '  %sremoved%s %s\n' "$C_GREEN" "$C_RESET" "$_ad" >&2
      case $'\n'"$SESSION_CREATED_ROOTS" in
        *$'\n'"$_ad_root"$'\n'*)
          rmdir "$_ad_root" 2>/dev/null && \
            printf '  %sremoved%s %s\n' "$C_GREEN" "$C_RESET" "$_ad_root" >&2
          ;;
      esac
    done <<< "$(printf '%s\n%s' "${OUTPUT_DIR:-}" "$MENU_SOURCE_DIRS" | awk 'NF && !seen[$0]++')"
  fi

  exit 130
}

run_security_audit() {
  local out_dir ts host_tag
  out_dir=$(determine_output_dir) || return 1
  ts=$(timestamp)
  host_tag="${HOSTNAME_FILE:-mysql}"

  printf '\n  %s[1/2]%s checking grants…\n' "$C_DIM" "$C_RESET" >&2
  if ! check_security_grants; then
    return 1
  fi
  printf '  %s✓ all required grants present%s\n' "$C_GREEN" "$C_RESET" >&2

  local prior
  for prior in "$out_dir"/mysql_security_*.json; do
    [ -f "$prior" ] || continue
    case "$prior" in *time_series*) continue ;; esac
    rm -f "$prior"
  done

  local f_sec="$out_dir/mysql_security_${host_tag}_${ts}.json"
  printf '\n  %s[2/2]%s running security audit queries…\n' "$C_DIM" "$C_RESET" >&2
  if ! write_security_json "$f_sec"; then
    printf '  %s✗ security audit failed%s\n' "$C_RED" "$C_RESET" >&2
    return 1
  fi
  local size size_bytes
  size=$(file_size_human "$f_sec")
  size_bytes=$(stat -f%z "$f_sec" 2>/dev/null || stat -c%s "$f_sec" 2>/dev/null || echo 0)

  local _sec_failed_n="${#SEC_AUDIT_FAILED[@]}"
  state_init "$out_dir"
  state_set \
    "security_completed_at=$(now_iso)" \
    "security_size_bytes=$size_bytes" \
    "security_ok_count=$(( ${SEC_AUDIT_TOTAL:-0} - _sec_failed_n ))" \
    "security_failed_count=$_sec_failed_n"

  {
    if [ "$_sec_failed_n" -eq 0 ]; then
      printf '\n  %s✓ Security audit written%s — all %s audit queries ran\n' \
        "$C_GREEN" "$C_RESET" "${SEC_AUDIT_TOTAL:-?}"
    else
      printf '\n  %s⚠ Security audit written%s — %s of %s audit queries failed:\n' \
        "$C_YELLOW" "$C_RESET" "$_sec_failed_n" "${SEC_AUDIT_TOTAL:-?}"
      local _sf
      for _sf in "${SEC_AUDIT_FAILED[@]}"; do
        printf '      %s%s%s\n' "$C_DIM" "$_sf" "$C_RESET"
      done
    fi
    printf '    %s%s%s   %s(%s, in %s)%s\n\n' "$C_BOLD" "${f_sec##*/}" "$C_RESET" "$C_DIM" "${size:-?}" "$out_dir" "$C_RESET"
  } >&2
  return 0
}

check_schema_grants() {
  local current_user
  current_user=$(mysql_query "SELECT CURRENT_USER();" 2>/dev/null | tr -d '\n\r' || true)
  [ -z "$current_user" ] && current_user="<user>@<host>"
  local grantee="$current_user"
  case "$current_user" in
    *@*) grantee="'${current_user%@*}'@'${current_user##*@}'" ;;
  esac

  local missing=() grants=() err v sys_denied=0 view_rights=0 exec_denied=0
  for v in schema_redundant_indexes schema_auto_increment_columns \
           schema_unused_indexes schema_tables_with_full_table_scans; do
    err=$(mysql_query "SELECT 1 FROM sys.$v LIMIT 0" 2>&1 >/dev/null) && continue
    case "$err" in
      *1142*|*1044*) sys_denied=1 ;;
      *1356*) view_rights=1 ;;
    esac
  done
  if [ "$sys_denied" = "1" ]; then
    missing+=("sys views not readable — redundant indexes, auto-increment fill, unused indexes and full-table scans need this")
    grants+=("GRANT SELECT ON sys.* TO $grantee;")
  fi
  local ps_ok=1
  if ! mysql_query "SELECT 1 FROM performance_schema.table_io_waits_summary_by_index_usage LIMIT 0" >/dev/null 2>&1; then
    ps_ok=0
    missing+=("performance_schema not readable — unused indexes and full-table scans read it through sys")
    grants+=("GRANT SELECT ON performance_schema.* TO $grantee;")
  fi
  if [ "$view_rights" = "1" ] && [ "$sys_denied" = "0" ] && [ "$ps_ok" = "1" ]; then
    exec_denied=1
  fi
  if [ "$exec_denied" = "1" ]; then
    missing+=("sys functions not executable — full-table scans calls sys.format_time()")
    grants+=("GRANT EXECUTE ON sys.* TO $grantee;")
  fi

  local g_sel=0
  g_sel=$(mysql_query "SELECT COUNT(*) FROM information_schema.USER_PRIVILEGES
    WHERE PRIVILEGE_TYPE = 'SELECT'
      AND GRANTEE IN (SELECT CONCAT(CHAR(39), ROLE_NAME, CHAR(39), '@', CHAR(39), ROLE_HOST, CHAR(39))
                        FROM information_schema.ENABLED_ROLES
                      UNION ALL
                      SELECT CONCAT(CHAR(39), LEFT(cu, CHAR_LENGTH(cu) - CHAR_LENGTH(SUBSTRING_INDEX(cu, '@', -1)) - 1),
                                    CHAR(39), '@', CHAR(39), SUBSTRING_INDEX(cu, '@', -1), CHAR(39))
                        FROM (SELECT CURRENT_USER() AS cu) c)" 2>/dev/null | tr -d '\n\r')
  local visible=""
  if [ "${g_sel:-0}" = "0" ]; then
    visible=$(mysql_query "SELECT CONCAT(table_schema, ' (', COUNT(*), IF(COUNT(*) = 1, ' table)', ' tables)'))
      FROM information_schema.TABLES
      WHERE table_type = 'BASE TABLE'
        AND table_schema NOT IN ('information_schema','mysql','performance_schema','sys','mysql_innodb_cluster_metadata')
      GROUP BY table_schema ORDER BY table_schema" 2>/dev/null | paste -sd ',' - | sed 's/,/, /g')
    if [ -z "$visible" ]; then
      missing+=("no user tables visible — information_schema lists only tables this user holds a privilege on")
      grants+=("GRANT SELECT ON *.* TO $grantee;")
    fi
  fi

  if [ ${#missing[@]} -eq 0 ]; then
    if [ -n "$visible" ]; then
      {
        printf '\n  %s⚠ No global SELECT: the schema audit covers only the schemas this user can see:%s\n' "$C_YELLOW" "$C_RESET"
        printf '      %s\n' "$visible"
        printf '    To cover every schema: %sGRANT SELECT ON *.* TO %s;%s\n\n' "$C_GREEN" "$grantee" "$C_RESET"
      } >&2
    fi
    return 0
  fi

  {
    printf '\n%s┏%s┓%s\n' "$C_RED" "$RULE" "$C_RESET"
    printf '%s┃%s  %s⚠ Schema audit cannot proceed — missing grants%s\n' \
      "$C_RED" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s  Connected as: %s%s%s\n' \
      "$C_RED" "$C_RESET" "$C_BOLD" "$current_user" "$C_RESET"
    printf '%s┃%s\n' "$C_RED" "$C_RESET"
    local m
    for m in "${missing[@]}"; do
      printf '%s┃%s    • %s\n' "$C_RED" "$C_RESET" "$m"
    done
    printf '%s┃%s\n' "$C_RED" "$C_RESET"
    printf '%s┃%s  Run these GRANT statements as a privileged user, then retry:\n' \
      "$C_RED" "$C_RESET"
    printf '%s┃%s\n' "$C_RED" "$C_RESET"
    local g
    for g in "${grants[@]}"; do
      printf '%s┃%s    %s%s%s\n' "$C_RED" "$C_RESET" "$C_GREEN" "$g" "$C_RESET"
    done
    printf '%s┗%s┛%s\n\n' "$C_RED" "$RULE" "$C_RESET"
  } >&2
  return 1
}

_prompt_int_in_range() {
  local prompt="$1" default="$2" lo="$3" hi="$4"
  local raw
  while true; do
    read -r -p "$prompt" raw
    case "${raw:-}" in
      "")           echo "$default"; return 0 ;;
      c|C)          echo "c";        return 0 ;;
      x|X)          echo "x";        return 0 ;;
      *)
        if [[ "$raw" =~ ^[0-9]+$ ]]; then
          if [ "$raw" -ge "$lo" ] && [ "$raw" -le "$hi" ]; then
            echo "$((10#$raw))"; return 0
          fi
          printf '  %s(must be between %s and %s seconds; got %s)%s\n' "$C_YELLOW" "$lo" "$hi" "$raw" "$C_RESET" >&2
          continue
        fi
        printf '  %s(not a number; type %s or press Enter)%s\n' "$C_YELLOW" "$default" "$C_RESET" >&2
        ;;
    esac
  done
}

_confirm_and_maybe_abort() {
  {
    printf '\n%s┏%s┓%s\n' "$C_RED" "$RULE" "$C_RESET"
    printf '%s┃%s  %s⚠ Abort collector?%s\n' "$C_RED" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s\n' "$C_RED" "$C_RESET"
    printf '%s┃%s  This stops ALL database activity immediately:\n' "$C_RED" "$C_RESET"
    printf '%s┃%s    • running time-series samplers will be killed (SIGTERM)\n' "$C_RED" "$C_RESET"
    printf '%s┃%s    • in-flight catalog queries: their mysql client is stopped (SIGTERM)\n' "$C_RED" "$C_RESET"
    printf '%s┃%s    • no further queries will be sent to the database\n' "$C_RED" "$C_RESET"
    printf '%s┃%s\n' "$C_RED" "$C_RESET"
    printf '%s┃%s  The bundle will still be built from whatever was already collected.\n' "$C_RED" "$C_RESET"
    printf '%s┃%s\n' "$C_RED" "$C_RESET"
    printf '%s┃%s  Use this if the collector is impacting the database.\n' "$C_RED" "$C_RESET"
    printf '%s┗%s┛%s\n\n' "$C_RED" "$RULE" "$C_RESET"
  } >&2
  local ans
  read -r -p "  [y] yes, abort now and bundle what we have  [n] back: " ans
  case "${ans:-n}" in
    y|Y|yes|Yes|YES) abort_collector ;;
    *)   return 1 ;;
  esac
}

_schema_audit_prompt_timeout() {
  local default_to="${1:-120}"
  {
    printf '\n%s┏%s┓%s\n' "$C_CYAN" "$RULE" "$C_RESET"
    printf '%s┃%s  %sSchema audit%s\n' "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  %s⚠%s  Some queries can be slow on large catalogs or busy hosts.\n' \
      "$C_CYAN" "$C_RESET" "$C_YELLOW" "$C_RESET"
    printf '%s┃%s     A short timeout may cause queries to be killed before they return\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s     useful results, leaving gaps in the report. If you have seen queries\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s     time out previously, raise the timeout here.\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  Per-query timeout, in seconds\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    default %s · range 30 – 1800\n' "$C_CYAN" "$C_RESET" "$default_to"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [N]      type a number to override   (e.g. 240, 600, 1200)\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [Enter]  accept default (%s s)\n' "$C_CYAN" "$C_RESET" "$default_to"
    printf '%s┃%s    [c]      cancel — back to main menu\n' "$C_CYAN" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_CYAN" "$RULE" "$C_RESET"
  } >&2

  local picked
  picked=$(_prompt_int_in_range "  Timeout [${default_to}]: " "$default_to" 30 1800)
  case "$picked" in
    c) echo "c"; return 0 ;;
    *) echo "$picked"; return 0 ;;
  esac
}

_schema_audit_prompt_rerun() {
  local default_to="${1:-300}"
  local n="${#SCHEMA_AUDIT_QUERY_NAMES[@]}"
  local i
  {
    printf '\n%s┏%s┓%s\n' "$C_CYAN" "$RULE" "$C_RESET"
    printf '%s┃%s  %sSchema audit  ·  re-run timed-out / skipped queries%s\n' \
      "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  Already collected (%d/%d):\n' \
      "$C_CYAN" "$C_RESET" "$SCHEMA_AUDIT_OK_COUNT" "$n"
    for i in "${!SCHEMA_AUDIT_QUERY_NAMES[@]}"; do
      case "${SCHEMA_AUDIT_QUERY_STATUS[$i]}" in ok|reused) ;; *) continue ;; esac
      printf '%s┃%s    [%d/%d]  %s\n' "$C_CYAN" "$C_RESET" \
        "$((i + 1))" "$n" "${SCHEMA_AUDIT_QUERY_LABELS[$i]:-${SCHEMA_AUDIT_QUERY_NAMES[$i]}}"
    done
    local rerun_n=$((n - SCHEMA_AUDIT_OK_COUNT))
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  Will be re-run (%d):\n' "$C_CYAN" "$C_RESET" "$rerun_n"
    for i in "${!SCHEMA_AUDIT_QUERY_NAMES[@]}"; do
      case "${SCHEMA_AUDIT_QUERY_STATUS[$i]}" in
        timeout|error|skipped) ;;
        *) continue ;;
      esac
      printf '%s┃%s    [%d/%d]  %s\n' "$C_CYAN" "$C_RESET" \
        "$((i + 1))" "$n" "${SCHEMA_AUDIT_QUERY_LABELS[$i]:-${SCHEMA_AUDIT_QUERY_NAMES[$i]}}"
    done
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  Per-query timeout, in seconds  (default %s · range 30 – 1800)\n' \
      "$C_CYAN" "$C_RESET" "$default_to"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [N]      type a number to override   (e.g. 600, 900, 1200)\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    [Enter]  accept default (%s s)\n' "$C_CYAN" "$C_RESET" "$default_to"
    printf '%s┃%s    [c]      cancel — back to main menu\n' "$C_CYAN" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_CYAN" "$RULE" "$C_RESET"
  } >&2

  local picked
  picked=$(_prompt_int_in_range "  Timeout [${default_to}]: " "$default_to" 30 1800)
  case "$picked" in
    c) echo "c"; return 0 ;;
    *) echo "$picked"; return 0 ;;
  esac
}

run_schema_audit() {
  local out_dir host_tag
  out_dir=$(determine_output_dir) || return 1
  host_tag="${HOSTNAME_FILE:-mysql}"

  if ! check_schema_grants; then
    return 1
  fi

  local timeout_sec=120
  if [ "${MC_RUN_SCHEMA_DEFAULTS:-0}" != "1" ]; then
    local picked
    picked=$(_schema_audit_prompt_timeout 120)
    case "$picked" in
      c) printf '  %s(cancelled)%s\n' "$C_DIM" "$C_RESET" >&2; return 3 ;;
      x) printf '  %s(cancelled)%s\n' "$C_DIM" "$C_RESET" >&2; return 2 ;;
      *) timeout_sec="$picked" ;;
    esac
  fi

  local prior
  for prior in "$out_dir"/mysql_schema_*.json; do
    [ -f "$prior" ] || continue
    case "$prior" in *time_series*) continue ;; esac
    rm -f "$prior"
  done

  local ts file
  ts=$(timestamp)
  file="$out_dir/mysql_schema_${host_tag}_${ts}.json"

  {
    printf '\n  %sRunning schema audit  ·  per-query timeout: %s s%s\n\n' \
      "$C_DIM" "$timeout_sec" "$C_RESET"
  } >&2

  write_schema_json "$file" "$timeout_sec" || {
    printf '\n  %s✗ schema audit failed%s\n' "$C_RED" "$C_RESET" >&2
    return 1
  }

  local f_top="$out_dir/mysql_top_queries_${host_tag}_${ts}.json"
  case "${PERF_SCHEMA_ON:-}" in
    1|ON) printf '  %scapturing top-30 query digests...%s\n' "$C_DIM" "$C_RESET" >&2 ;;
    *)    printf '  %s%-64s %s– skipped (performance_schema OFF)%s\n' "$C_DIM" "top-30 query digests" "$C_DIM" "$C_RESET" >&2 ;;
  esac
  write_top_queries_json "$f_top" || true

  local size size_bytes
  size=$(file_size_human "$file")
  size_bytes=$(stat -f%z "$file" 2>/dev/null || stat -c%s "$file" 2>/dev/null || echo 0)

  state_init "$out_dir"
  state_set \
    "schema_audit_completed_at=$(now_iso)" \
    "schema_audit_size_bytes=$size_bytes" \
    "schema_audit_timeout_sec=$timeout_sec" \
    "schema_audit_ok_count=${SCHEMA_AUDIT_OK_COUNT:-0}" \
    "schema_audit_timeout_count=${SCHEMA_AUDIT_TIMEOUT_COUNT:-0}" \
    "schema_audit_failed_checks=${SCHEMA_AUDIT_FAILED_LIST:-}" \
    "schema_audit_psoff_count=${SCHEMA_AUDIT_PSOFF_COUNT:-0}"

  _schema_audit_show_completion "$file" "$size" "$timeout_sec"
  return 0
}

_schema_audit_show_completion() {
  local file="$1" size="$2" prev_timeout="$3"
  local n="${#SCHEMA_AUDIT_QUERY_NAMES[@]}"
  local failed_n=$((SCHEMA_AUDIT_TIMEOUT_COUNT + SCHEMA_AUDIT_ERROR_COUNT + SCHEMA_AUDIT_SKIPPED_COUNT))

  if [ "$failed_n" -eq 0 ]; then
    {
      printf '\n%s┏%s┓%s\n' "$C_GREEN" "$RULE" "$C_RESET"
      printf '%s┃%s  %s✓ Schema audit complete%s\n' "$C_GREEN" "$C_RESET" "$C_BOLD" "$C_RESET"
      printf '%s┃%s\n' "$C_GREEN" "$C_RESET"
      printf '%s┃%s  Artifact:  %s   %s(%s)%s\n' \
        "$C_GREEN" "$C_RESET" "${file##*/}" "$C_DIM" "${size:-?}" "$C_RESET"
      [ "${SCHEMA_AUDIT_PSOFF_COUNT:-0}" -gt 0 ] && \
        printf '%s┃%s  %s%s checks and the top queries skipped: performance_schema is OFF.%s\n' \
          "$C_GREEN" "$C_RESET" "$C_DIM" "$SCHEMA_AUDIT_PSOFF_COUNT" "$C_RESET"
      printf '%s┃%s  Will be bundled when you end the collector.\n' "$C_GREEN" "$C_RESET"
      printf '%s┗%s┛%s\n' "$C_GREEN" "$RULE" "$C_RESET"
    } >&2
    return 0
  fi

  {
    printf '\n%s┏%s┓%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
    printf '%s┃%s  %s⚠ Schema audit complete  ·  %d / %d queries succeeded%s\n' \
      "$C_YELLOW" "$C_RESET" "$C_BOLD" "$SCHEMA_AUDIT_OK_COUNT" "$((n - ${SCHEMA_AUDIT_PSOFF_COUNT:-0}))" "$C_RESET"
    [ "${SCHEMA_AUDIT_PSOFF_COUNT:-0}" -gt 0 ] && \
      printf '%s┃%s  %s(%s more skipped: performance_schema is OFF)%s\n' \
        "$C_YELLOW" "$C_RESET" "$C_DIM" "$SCHEMA_AUDIT_PSOFF_COUNT" "$C_RESET"
    printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
    if [ "$SCHEMA_AUDIT_TIMEOUT_COUNT" -gt 0 ]; then
      printf '%s┃%s  Timed out at %s s:\n' "$C_YELLOW" "$C_RESET" "$prev_timeout"
      local i
      for i in "${!SCHEMA_AUDIT_QUERY_NAMES[@]}"; do
        [ "${SCHEMA_AUDIT_QUERY_STATUS[$i]}" = "timeout" ] || continue
        printf '%s┃%s    [%d/%d]  %s\n' "$C_YELLOW" "$C_RESET" \
          "$((i + 1))" "$n" "${SCHEMA_AUDIT_QUERY_LABELS[$i]:-${SCHEMA_AUDIT_QUERY_NAMES[$i]}}"
      done
    fi
    if [ "$SCHEMA_AUDIT_ERROR_COUNT" -gt 0 ]; then
      printf '%s┃%s  Errored (non-timeout):\n' "$C_YELLOW" "$C_RESET"
      local i
      for i in "${!SCHEMA_AUDIT_QUERY_NAMES[@]}"; do
        [ "${SCHEMA_AUDIT_QUERY_STATUS[$i]}" = "error" ] || continue
        printf '%s┃%s    [%d/%d]  %s\n' "$C_YELLOW" "$C_RESET" \
          "$((i + 1))" "$n" "${SCHEMA_AUDIT_QUERY_LABELS[$i]:-${SCHEMA_AUDIT_QUERY_NAMES[$i]}}"
      done
    fi
    if [ "${SCHEMA_AUDIT_SKIPPED_COUNT:-0}" -gt 0 ]; then
      printf '%s┃%s  Skipped (Ctrl-C):\n' "$C_YELLOW" "$C_RESET"
      local i
      for i in "${!SCHEMA_AUDIT_QUERY_NAMES[@]}"; do
        [ "${SCHEMA_AUDIT_QUERY_STATUS[$i]}" = "skipped" ] || continue
        printf '%s┃%s    [%d/%d]  %s\n' "$C_YELLOW" "$C_RESET" \
          "$((i + 1))" "$n" "${SCHEMA_AUDIT_QUERY_LABELS[$i]:-${SCHEMA_AUDIT_QUERY_NAMES[$i]}}"
      done
    fi
    printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s  The report will show "not collected — query timeout" for these.\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s  Artifact:  %s   %s(%s)%s\n' \
      "$C_YELLOW" "$C_RESET" "$file" "$C_DIM" "${size:-?}" "$C_RESET"
    printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s    [r]  re-run with a larger timeout (default)\n' "$C_YELLOW" "$C_RESET"
    printf '%s┃%s    [b]  accept the partial result, back to main menu\n' "$C_YELLOW" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
  } >&2

  local ans
  while :; do
    read -r -p "  Choice [r]: " ans || { ans=b; break; }
    case "${ans:-r}" in
      b|B|r|R) break ;;
      *) printf '  %s(type r to re-run or b to keep the partial result)%s\n' "$C_DIM" "$C_RESET" >&2 ;;
    esac
  done
  case "${ans:-r}" in
    b|B) return 0 ;;
    r|R|*)
      local next_default=300
      [ "$prev_timeout" -ge 300 ] && next_default="$prev_timeout"
      local picked
      picked=$(_schema_audit_prompt_rerun "$next_default")
      case "$picked" in
        c|x) return 0 ;;
        *)
          local file2 ts2 host_tag2 out_dir2
          out_dir2=$(determine_output_dir) || return 1
          host_tag2="${HOSTNAME_FILE:-mysql}"

          local reuse_csv="" _i
          for _i in "${!SCHEMA_AUDIT_QUERY_NAMES[@]}"; do
            case "${SCHEMA_AUDIT_QUERY_STATUS[$_i]:-}" in
              ok|reused)
                [ -n "$reuse_csv" ] && reuse_csv+=","
                reuse_csv+="${SCHEMA_AUDIT_QUERY_NAMES[$_i]}"
                ;;
            esac
          done

          local prior_saved=""
          local prior
          for prior in "$out_dir2"/mysql_schema_*.json; do
            [ -f "$prior" ] || continue
            case "$prior" in *time_series*) continue ;; esac
            if [ -z "$prior_saved" ] && [ -n "$reuse_csv" ]; then
              prior_saved="$out_dir2/.schema_prior_$$.json"
              mv -f "$prior" "$prior_saved" 2>/dev/null || prior_saved=""
            else
              rm -f "$prior"
            fi
          done

          ts2=$(timestamp)
          file2="$out_dir2/mysql_schema_${host_tag2}_${ts2}.json"
          {
            printf '\n  %sPreparing re-run…%s\n' "$C_DIM" "$C_RESET"
            if [ -n "$reuse_csv" ] && [ -n "$prior_saved" ]; then
              local _reused_n=0
              local _IFS_OLD="$IFS"; IFS=',' read -ra _arr <<< "$reuse_csv"; IFS="$_IFS_OLD"
              _reused_n="${#_arr[@]}"
              printf '  %s%d query result%s from prior round reused; %d will be re-run with %s s timeout.%s\n\n' \
                "$C_DIM" "$_reused_n" "$([ "$_reused_n" = 1 ] && echo '' || echo 's')" \
                "$((${#SCHEMA_AUDIT_QUERY_NAMES[@]} - _reused_n - ${SCHEMA_AUDIT_PSOFF_COUNT:-0}))" "$picked" "$C_RESET"
            else
              printf '\n  %sRe-running schema audit  ·  per-query timeout: %s s%s\n\n' \
                "$C_DIM" "$picked" "$C_RESET"
            fi
          } >&2

          SCHEMA_AUDIT_REUSE_LIST="$reuse_csv"
          SCHEMA_AUDIT_PRIOR_FILE="$prior_saved"
          local _wsj_rc=0
          write_schema_json "$file2" "$picked" || _wsj_rc=$?
          SCHEMA_AUDIT_REUSE_LIST=""
          SCHEMA_AUDIT_PRIOR_FILE=""
          [ -n "$prior_saved" ] && rm -f "$prior_saved"
          if [ "$_wsj_rc" -ne 0 ]; then
            printf '\n  %s✗ schema audit failed%s\n' "$C_RED" "$C_RESET" >&2
            return 1
          fi
          local size2 size_bytes2
          size2=$(file_size_human "$file2")
          size_bytes2=$(stat -f%z "$file2" 2>/dev/null || stat -c%s "$file2" 2>/dev/null || echo 0)
          state_init "$out_dir2"
          state_set \
            "schema_audit_completed_at=$(now_iso)" \
            "schema_audit_size_bytes=$size_bytes2" \
            "schema_audit_timeout_sec=$picked" \
            "schema_audit_ok_count=${SCHEMA_AUDIT_OK_COUNT:-0}" \
            "schema_audit_timeout_count=${SCHEMA_AUDIT_TIMEOUT_COUNT:-0}" \
            "schema_audit_failed_checks=${SCHEMA_AUDIT_FAILED_LIST:-}" \
            "schema_audit_psoff_count=${SCHEMA_AUDIT_PSOFF_COUNT:-0}"
          _schema_audit_show_completion "$file2" "$size2" "$picked"
          return $?
          ;;
      esac
      ;;
  esac
}

_SNAP_VARS="CRED_DIR CONN_DEFAULTS_FILE CONN_LOGIN_PATH CONN_HOST CONN_PORT CONN_SOCKET CONN_USER CONN_SSL_MODE CONN_SSL_CA CONN_SSL_CERT CONN_SSL_KEY OUTPUT_ROOT OUTPUT_DIR HOSTNAME_FILE HOSTNAME_S SERVER_VERSION VERSION_COMMENT MAJOR MINOR PATCH PERF_SCHEMA_ON SYS_SCHEMA_OK IS_AURORA AURORA_VERSION STATE_FILE"
_snapshot_target() {
  local v
  for v in $_SNAP_VARS; do eval "_SNAP_$v=\"\${$v:-}\""; done
}
_restore_target() {
  local v
  if [ -n "${CRED_DIR:-}" ] && [ "$CRED_DIR" != "${_SNAP_CRED_DIR:-}" ] && [ -d "$CRED_DIR" ]; then
    rm -rf "$CRED_DIR"
  fi
  for v in $_SNAP_VARS; do eval "$v=\"\${_SNAP_$v:-}\""; done
  [ -n "${OUTPUT_DIR:-}" ] && state_init "$OUTPUT_DIR" 2>/dev/null || true
}

interactive_menu() {
  DEFER_BUNDLE=1

  local choice
  while true; do
    if [ -t 0 ]; then
      :
    else
      print_menu
    fi
    choice=$(read_menu_choice)
    MENU_NOTICE=""
    case "$choice" in
      one_time)
        scan_output_dir
        if [ -n "${TS_SAMPLER_PID:-}" ]; then
          printf '\n  %sOne-time health checks are not available while time-series sampling runs (pid %s).%s\n' \
            "$C_YELLOW" "$TS_SAMPLER_PID" "$C_RESET" >&2
          printf '  Wait for the sampler to finish, or end it with [8].\n' >&2
          press_enter
          continue
        fi
        state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
        local _ot_pid
        _ot_pid="$(state_get one_time_pair_pid 2>/dev/null || true)"
        if ! { [ -n "$_ot_pid" ] && kill -0 "$_ot_pid" 2>/dev/null; } \
           && ! { [ -d "${OUTPUT_DIR:-$PWD}/snap1" ] && [ -z "$(state_get one_time_completed_at)" ]; }; then
          confirm_rerun one_time || continue
        fi
        local _oa_rc=0
        handle_oneshot_action || _oa_rc=$?
        case "$_oa_rc" in
          2) ;;
          3) print_reattach_hint "${OUTPUT_DIR:-$PWD}" "$(state_get one_time_pair_pid)"
             return 0 ;;
          *) press_enter ;;
        esac
        ;;
      security)
        echo "" >&2
        run_security_audit || printf '%s(security audit not completed)%s\n' "$C_YELLOW" "$C_RESET" >&2
        press_enter
        ;;
      schema_audit)
        local _rc=0
        run_schema_audit || _rc=$?
        case "$_rc" in
          2|3) : ;;
          0)   press_enter ;;
          *)   printf '%s(schema audit not completed)%s\n' "$C_YELLOW" "$C_RESET" >&2
               press_enter ;;
        esac
        ;;
      abort)
        populate_menu_metadata
        if [ "${MENU_ABORT_IDLE:-0}" = "1" ]; then
          MENU_NOTICE="Nothing is running — use [q] to quit."
          continue
        fi
        _confirm_and_maybe_abort || true
        ;;
      time_series)
        state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
        local _tp_pid _tp_wait=0
        _tp_pid="$(state_get one_time_pair_pid 2>/dev/null || true)"
        if [ -n "$_tp_pid" ] && kill -0 "$_tp_pid" 2>/dev/null; then
          _tp_wait=1
        elif [ -d "${OUTPUT_DIR:-$PWD}/snap1" ] && [ -z "$(state_get one_time_completed_at)" ]; then
          _tp_wait=1
        fi
        if [ "$_tp_wait" = "1" ]; then
          local _tp_snap1 _tp_dur _tp_el=0 _tp_rem=0
          _tp_snap1="$(state_get one_time_first_snap_at)"
          _tp_dur="$(state_get one_time_pair_duration_sec)"
          [ -n "$_tp_snap1" ] && _tp_el=$(_iso_elapsed_sec "$_tp_snap1")
          [ -n "$_tp_dur" ] && _tp_rem=$(( _tp_dur - _tp_el ))
          [ "$_tp_rem" -lt 0 ] && _tp_rem=0
          {
            printf '\n%s┏%s┓%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
            printf '%s┃%s  %s⚠ Paired one-time check is waiting for snap 2%s\n' "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
            printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s  Snap 1 taken %s ago · snap 2 due in %s\n' "$C_YELLOW" "$C_RESET" \
              "$(_fmt_seconds_short "$_tp_el")" "$(_fmt_seconds_short "$_tp_rem")"
            printf '%s┃%s  Time-series sampling can'\''t start while it waits.\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s    [e]  end now — take snap 2 and build the bundle\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s    [c]  cancel — keep waiting (default)\n' "$C_YELLOW" "$C_RESET"
            printf '%s┗%s┛%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
          } >&2
          local _tp_ans=""
          read -r -p "  Choice [c]: " _tp_ans || true
          case "${_tp_ans:-c}" in
            e|E)
              if pair_finalize_now; then
                state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
                printf '\n  %s✓ Paired check ended.%s Bundle: %s\n' "$C_GREEN" "$C_RESET" \
                  "$(state_get last_bundle 2>/dev/null || true)" >&2
                printf '  Time-series sampling can be started with [1].\n' >&2
              else
                printf '  %s(pair finalize encountered errors)%s\n' "$C_YELLOW" "$C_RESET" >&2
              fi
              press_enter
              ;;
            *)
              printf '  %s(still waiting for snap 2 — back to main menu)%s\n' "$C_DIM" "$C_RESET" >&2
              ;;
          esac
          continue
        fi
        ask_about_active_run time_series || continue
        if ! check_process_grant "Time-series sampling"; then
          press_enter
          continue
        fi
        confirm_rerun time_series || continue
        if prompt_timeseries_config; then
          local interval_sec
          interval_sec=$(parse_interval "${INTERVAL_RAW:-$DEFAULT_INTERVAL}") || { echo "(invalid interval)" >&2; continue; }
          parse_duration "${DURATION_RAW:-}" >/dev/null || { echo "(invalid duration)" >&2; continue; }
          if launch_background_sampler "$INTERVAL_RAW" "$DURATION_RAW"; then
            _apply_rerun_removal
            :
          else
            printf '%s(failed to start background sampler)%s\n' "$C_RED" "$C_RESET" >&2
          fi
          press_enter
        else
          echo "(cancelled)" >&2
        fi
        ;;
      server_info)
        show_server_info
        press_enter
        ;;
      recent_runs)
        show_recent_runs
        press_enter
        ;;
      reconnect)
        local _r_sources=() _r_src
        while IFS= read -r _r_src; do
          [ -z "$_r_src" ] && continue
          _r_sources+=("$_r_src")
        done < <(enumerate_known_sources)
        if [ -n "${OUTPUT_DIR:-}" ] && [ "${#_r_sources[@]}" -gt 0 ]; then
          local _r_have=0
          for _r_src in "${_r_sources[@]}"; do [ "$_r_src" = "$OUTPUT_DIR" ] && _r_have=1; done
          [ "$_r_have" -eq 1 ] || _r_sources+=("$OUTPUT_DIR")
        fi

        if [ "${#_r_sources[@]}" -ge 2 ]; then
          local _r_bn_all _r_bn_dups
          _r_bn_all="$(printf '%s\n' "${_r_sources[@]}" | while IFS= read -r p; do basename "$p"; done)"
          _r_bn_dups="$(printf '%s' "$_r_bn_all" | sort | uniq -d)"

          local _r_labels=() _r_statuses=() _r_bn _r_label _r_status _r_pf _r_p _r_pp
          for _r_src in "${_r_sources[@]}"; do
            _r_bn="$(basename "$_r_src")"
            if printf '%s\n' "$_r_bn_dups" | grep -qFx "$_r_bn"; then
              _r_label="$(basename "$(dirname "$_r_src")")/$_r_bn"
            else
              _r_label="$_r_bn"
            fi
            _r_labels+=("$_r_label")

            if [ "$_r_src" = "${OUTPUT_DIR:-}" ]; then
              _r_status="${C_GREEN}● active${C_RESET}"
            else
              _r_p=""
              for _r_pf in "$_r_src"/mysql_collector_time_series_*.pid "$_r_src"/mysql_collector_pair_*.pid; do
                [ -f "$_r_pf" ] || continue
                _r_pp="$(cat "$_r_pf" 2>/dev/null | tr -d '[:space:]')"
                if [ -n "$_r_pp" ] && kill -0 "$_r_pp" 2>/dev/null; then
                  _r_p="$_r_pp"
                  break
                fi
              done
              if [ -n "$_r_p" ]; then
                _r_status="${C_YELLOW}◐ sampler running (pid ${_r_p})${C_RESET}"
              else
                _r_status="${C_DIM}idle${C_RESET}"
              fi
            fi
            _r_statuses+=("$_r_status")
          done

          {
            printf '\n%s┏%s┓%s\n' "$C_CYAN" "$RULE" "$C_RESET"
            printf '%s┃%s  %sReconnect / switch target%s\n' "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
            printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
            printf '%s┃%s  Saved sessions:\n' "$C_CYAN" "$C_RESET"
            local _r_i _r_sf _r_host _r_user _r_age _r_mt _r_work _r_hosts="" _r_w=0
            for _r_i in "${!_r_sources[@]}"; do
              _r_sf="${_r_sources[$_r_i]}/.collector_state.json"
              _r_host="$(sed -n 's/^ *"conn_host": *"\([^"]*\)".*/\1/p' "$_r_sf" 2>/dev/null | head -1)"
              [ -n "$_r_host" ] || _r_host="$(sed -n 's/^ *"conn_socket": *"\([^"]*\)".*/\1/p' "$_r_sf" 2>/dev/null | head -1)"
              [ -n "$_r_host" ] || _r_host="${_r_labels[$_r_i]}"
              _r_hosts="${_r_hosts}${_r_host}"$'\n'
              [ "${#_r_host}" -gt "${_r_w:-0}" ] && _r_w="${#_r_host}"
            done
            for _r_i in "${!_r_sources[@]}"; do
              _r_sf="${_r_sources[$_r_i]}/.collector_state.json"
              _r_host="$(printf '%s' "$_r_hosts" | sed -n "$((_r_i + 1))p")"
              _r_user="$(sed -n 's/^ *"conn_user": *"\([^"]*\)".*/\1/p' "$_r_sf" 2>/dev/null | head -1)"
              if [ "${_r_sources[$_r_i]}" = "${OUTPUT_DIR:-}" ]; then
                _r_age="this session"
              else
                _r_mt="$(stat -f %m "$_r_sf" 2>/dev/null || stat -c %Y "$_r_sf" 2>/dev/null || echo "")"
                if [ -n "$_r_mt" ]; then
                  _r_age="last activity $(_fmt_seconds_short $(( $(date +%s) - _r_mt )) | awk '{print $1}') ago"
                else
                  _r_age=""
                fi
              fi
              _r_work=""
              case "${_r_statuses[$_r_i]}" in
                *sampler\ running*|*active*) ;;
                *) _source_has_finalize_work "${_r_sources[$_r_i]}" && _r_work="${C_YELLOW}pending finalize${C_RESET}" ;;
              esac
              printf '%s┃%s    [%d] %s%-*s%s  %-12s %-22s %s\n' \
                "$C_CYAN" "$C_RESET" "$((_r_i + 1))" "$C_BOLD" "$_r_w" "$_r_host" "$C_RESET" "${_r_user:--}" "$_r_age" \
                "${_r_work:-${_r_statuses[$_r_i]}}"
              if [ "$(printf '%s' "$_r_hosts" | grep -cxF "$_r_host")" -gt 1 ]; then
                printf '%s┃%s        %s%s%s\n' "$C_CYAN" "$C_RESET" "$C_DIM" "${_r_sources[$_r_i]}" "$C_RESET"
              fi
            done
            printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
            printf '%s┃%s  Or:\n' "$C_CYAN" "$C_RESET"
            printf '%s┃%s    [n]  connect to a new target (wizard)\n' "$C_CYAN" "$C_RESET"
            printf '%s┃%s    [c]  cancel\n' "$C_CYAN" "$C_RESET"
            printf '%s┗%s┛%s\n' "$C_CYAN" "$RULE" "$C_RESET"
          } >&2

          local _r_pick
          read -r -p "  Pick: " _r_pick || true
          case "${_r_pick:-c}" in
            c|C|"")
              printf '  %s(cancelled)%s\n' "$C_DIM" "$C_RESET" >&2
              continue
              ;;
            n|N)
              ;;
            *)
              if ! printf '%s' "$_r_pick" | grep -Eq '^[0-9]+$'; then
                printf '  %s(unrecognized — try a number from the list, [n], or [c])%s\n' "$C_YELLOW" "$C_RESET" >&2
                continue
              fi
              if [ "$_r_pick" -lt 1 ] || [ "$_r_pick" -gt "${#_r_sources[@]}" ]; then
                printf '  %s(out of range)%s\n' "$C_YELLOW" "$C_RESET" >&2
                continue
              fi
              _apply_source_switch "${_r_sources[$((10#$_r_pick - 1))]}" || true
              continue
              ;;
          esac
        fi
        scan_output_dir
        state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
        local _sw_pair_pid
        _sw_pair_pid="$(state_get one_time_pair_pid 2>/dev/null || true)"
        if [ -n "$_sw_pair_pid" ] && kill -0 "$_sw_pair_pid" 2>/dev/null; then
          case "$(prompt_pair_early_finalize_confirm)" in
            take_now)
              pair_finalize_now || \
                printf '%s(pair finalize encountered errors — continuing)%s\n' "$C_YELLOW" "$C_RESET" >&2
              scan_output_dir
              ;;
            *)
              printf '  %s(cancelled — staying on the current target; the pair keeps running)%s\n' \
                "$C_DIM" "$C_RESET" >&2
              continue
              ;;
          esac
        fi
        local target_pid="${ACTIVE_PID:-}"
        local target_ndjson="${ACTIVE_RUN_NDJSON:-}"

        local needs_finalize=0
        if [ -n "$target_pid" ]; then
          needs_finalize=1
        else
          local cur_dir="${OUTPUT_DIR:-$PWD}" sf fname ts bundle
          for sf in "$cur_dir"/mysql_global_status_*.json; do
            [ -f "$sf" ] || continue
            case "$sf" in *time_series*) continue ;; esac
            fname=$(basename "$sf" .json)
            ts="${fname#mysql_global_status_}"
            bundle="$cur_dir/mysql_collector_${ts}.tar.gz"
            if [ ! -f "$bundle" ]; then needs_finalize=1; break; fi
          done
        fi

        if [ "$needs_finalize" = "1" ]; then
          {
            printf '\n%s┏%s┓%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
            printf '%s┃%s  %s⚠ Switching target will finalize the current session first.%s\n' "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
            printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
            if [ -n "$target_pid" ]; then
              local sc="0"
              [ -n "$target_ndjson" ] && [ -f "$target_ndjson" ] && \
                sc=$(wc -l < "$target_ndjson" 2>/dev/null | tr -d ' ')
              printf '%s┃%s  Active sampler pid %s will be stopped (SIGTERM)\n' "$C_YELLOW" "$C_RESET" "$target_pid"
              printf '%s┃%s  and the time-series bundle will be saved (%s samples so far).\n' "$C_YELLOW" "$C_RESET" "$sc"
            fi
            printf '%s┃%s  Any pending one-time JSON files will be tarred into bundles.\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s  Then you will go through the connection wizard for the new target.\n' "$C_YELLOW" "$C_RESET"
            printf '%s┗%s┛%s\n\n' "$C_YELLOW" "$RULE" "$C_RESET"
          } >&2

          local confirm
          read -r -p "  Continue? [Y/n]: " confirm || { echo >&2; confirm=n; }
          case "${confirm:-Y}" in
            y|Y|yes|Yes|YES) ;;
            *)
              printf '  %s(cancelled — staying on the current target)%s\n' "$C_DIM" "$C_RESET" >&2
              continue
              ;;
          esac

          if [ -n "$target_pid" ]; then
            if collector_pid "$target_pid"; then
              printf '\n  %s→ stopping sampler%s  pid %s\n' "$C_YELLOW" "$C_RESET" "$target_pid" >&2
              kill -TERM "$target_pid" 2>/dev/null || true
              local i
              for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
                kill -0 "$target_pid" 2>/dev/null || break
                sleep 1
              done
              if kill -0 "$target_pid" 2>/dev/null; then
                printf '  %s! still alive after 15s — force-killing%s\n' "$C_YELLOW" "$C_RESET" >&2
                kill_sampler_hard "$target_pid"
              fi
              printf '  %s✓ sampler stopped; bundle saved%s\n' "$C_GREEN" "$C_RESET" >&2
            else
              printf '\n  %s✓ sampler had already completed; bundle is on disk%s\n' "$C_GREEN" "$C_RESET" >&2
            fi
          fi

          finalize_session quiet
        fi

        _snapshot_target
        CRED_DIR=""
        CONN_DEFAULTS_FILE=""; CONN_LOGIN_PATH=""; CONN_HOST=""; CONN_PORT=""
        CONN_SOCKET=""; CONN_USER=""; CONN_SSL_MODE=""; CONN_SSL_CA=""
        CONN_SSL_CERT=""; CONN_SSL_KEY=""
        OUTPUT_ROOT=""
        OUTPUT_DIR=""
        connection_wizard || { _restore_target; printf '%swizard failed; staying connected to prior target%s\n' "$C_RED" "$C_RESET" >&2; continue; }
        hydrate_conn_host_from_defaults
        if ! run_capability_probe; then
          _restore_target
          printf '%scould not connect — staying connected to prior target%s\n' "$C_RED" "$C_RESET" >&2
          continue
        fi
        preflight_check || true
        prompt_output_dir || { _restore_target; printf '%soutput-dir setup failed — staying connected to prior target%s\n' "$C_RED" "$C_RESET" >&2; continue; }
        apply_source_subdir || { _restore_target; printf '%scould not set up source subdir — staying connected to prior target%s\n' "$C_RED" "$C_RESET" >&2; continue; }
        _persist_connection_state
        if [ -n "${_SNAP_CRED_DIR:-}" ] && [ "$_SNAP_CRED_DIR" != "${CRED_DIR:-}" ] && [ -d "$_SNAP_CRED_DIR" ]; then
          rm -rf "$_SNAP_CRED_DIR"
        fi
        ;;
      end_finalize)
        populate_menu_metadata
        if [ "${MENU_END_IDLE:-0}" = "1" ]; then
          MENU_NOTICE="Nothing to finalize yet — run [1]–[4] first."
          continue
        fi
        state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
        local _pair_pid _pair_snap1
        _pair_pid="$(state_get one_time_pair_pid 2>/dev/null || true)"
        _pair_snap1="${OUTPUT_DIR:-$PWD}/snap1"
        local _pair_asked=0 _pa_rc=0
        if [ -n "$_pair_pid" ] && kill -0 "$_pair_pid" 2>/dev/null; then
          local _conf; _conf=$(prompt_pair_early_finalize_confirm)
          case "$_conf" in
            take_now)
              [ -t 0 ] && { _prompt_pending_audits "${OUTPUT_DIR:-$PWD}" || _pa_rc=$?; }
              [ "$_pa_rc" -eq 2 ] && continue
              _pair_asked=1
              pair_finalize_now || \
                printf '%s(pair finalize encountered errors — continuing)%s\n' \
                  "$C_YELLOW" "$C_RESET" >&2
              ;;
            cancel|*)
              continue
              ;;
          esac
        elif [ -d "$_pair_snap1" ] && [ -z "$(state_get one_time_completed_at)" ]; then
          local _conf; _conf=$(prompt_pair_early_finalize_confirm dead)
          case "$_conf" in
            take_now)
              [ -t 0 ] && { _prompt_pending_audits "${OUTPUT_DIR:-$PWD}" || _pa_rc=$?; }
              [ "$_pa_rc" -eq 2 ] && continue
              _pair_asked=1
              pair_finalize_now || \
                printf '%s(pair recovery encountered errors — continuing)%s\n' \
                  "$C_YELLOW" "$C_RESET" >&2
              ;;
            cancel|*)
              continue
              ;;
          esac
        fi

        local _fin_rc=0
        if [ "$_pair_asked" = 1 ]; then
          MC_RUN_FINALIZE_PROMPTS=0 finalize_session || _fin_rc=$?
        else
          finalize_session || _fin_rc=$?
        fi
        [ "$_fin_rc" -eq 2 ] || press_enter
        ;;
      add_source)
        local _aas_rc=0
        add_another_source || _aas_rc=$?
        [ "$_aas_rc" -eq 2 ] || press_enter
        ;;
      help)
        print_help
        press_enter
        ;;
      quit)
        scan_output_dir
        local out_dir="${OUTPUT_DIR:-$PWD}"

        if [ -z "$ACTIVE_PID" ] && ! _source_has_any_artifact "$out_dir" \
           && ! any_source_has_live_sampler; then
          {
            printf '\n%s┏%s┓%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
            printf '%s┃%s  %sNothing collected this session%s\n' "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
            printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s  Output dir: %s%s%s\n' "$C_YELLOW" "$C_RESET" "$C_DIM" "$out_dir" "$C_RESET"
            printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s  %s[c]%s clean up and quit — remove the empty output dir\n' \
              "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
            printf '%s┃%s  %s[s]%s save and quit — keep the dir so you can re-attach later\n' \
              "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
            printf '%s┃%s  %s[b]%s back to main menu (default)\n' \
              "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
            printf '%s┗%s┛%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
          } >&2
          local q_choice=""
          if ! read -r -p "  [c]lean / [s]ave / [b]ack [b]: " q_choice; then
            q_choice="s"
          fi
          case "${q_choice:-b}" in
            b | B)
              continue
              ;;
            c | C)
              if [ -d "$out_dir" ]; then
                rm -f "$out_dir"/.collector_state.json 2>/dev/null
                local _q_root
                _q_root="$(cd "$(dirname "$out_dir")" 2>/dev/null && pwd)"
                if rmdir "$out_dir" 2>/dev/null; then
                  printf '  %sremoved%s %s\n' "$C_GREEN" "$C_RESET" "$out_dir" >&2
                  case $'\n'"$SESSION_CREATED_ROOTS" in
                    *$'\n'"$_q_root"$'\n'*)
                      rmdir "$_q_root" 2>/dev/null && \
                        printf '  %sremoved%s %s\n' "$C_GREEN" "$C_RESET" "$_q_root" >&2
                      ;;
                  esac
                else
                  printf '  %skept%s %s (not empty after state cleanup)\n' "$C_DIM" "$C_RESET" "$out_dir" >&2
                fi
              fi
              ;;
            *)
              printf '\n  %sSaved.%s\n\n' "$C_GREEN" "$C_RESET" >&2
              print_reattach_hint "$out_dir"
              ;;
          esac
          return 0
        fi

        if [ -n "$ACTIVE_PID" ]; then
          local samples="0"
          if [ -n "$ACTIVE_RUN_NDJSON" ] && [ -f "$ACTIVE_RUN_NDJSON" ]; then
            samples=$(wc -l < "$ACTIVE_RUN_NDJSON" 2>/dev/null | tr -d ' ')
          fi
          {
            printf '\n%s┏%s┓%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
            if [ "$ACTIVE_RUN_KIND" = "pair" ]; then
              printf '%s┃%s  %s⚠ Pair finalizer still running%s\n' "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
            else
              printf '%s┃%s  %s⚠ Background sampler still running%s\n' "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
            fi
            printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s  %spid%s             %s\n'  "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$ACTIVE_PID"
            if [ "$ACTIVE_RUN_KIND" = "pair" ]; then
              printf '%s┃%s  %ssnap 1 taken%s    %s\n'  "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$ACTIVE_RUN_STARTED"
            else
              printf '%s┃%s  %ssamples so far%s  %s\n'  "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$samples"
            fi
            printf '%s┃%s  %soutput dir%s      %s\n'  "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$out_dir"
            printf '%s┗%s┛%s\n\n' "$C_YELLOW" "$RULE" "$C_RESET"

            if [ "$ACTIVE_RUN_KIND" = "pair" ]; then
              printf '  %sRe-attach and use [2] to take snap 2 early, or [8] to finalize now.%s\n' "$C_DIM" "$C_RESET"
              printf '  %sLeaving it alone lets snap 2 fire on schedule.%s\n\n' "$C_DIM" "$C_RESET"
              if [ -n "${TS_SAMPLER_PID:-}" ]; then
                printf '  %sA time-series sampler is also running (pid %s); it keeps sampling too.%s\n' \
                  "$C_DIM" "$TS_SAMPLER_PID" "$C_RESET"
                printf '    kill -TERM %s   # stop the sampler\n\n' "$TS_SAMPLER_PID"
              fi
            else
              printf '  %sOperate directly on the sampler from any shell:%s\n' "$C_DIM" "$C_RESET"
              printf '    tail -f %s\n' "${ACTIVE_RUN_NDJSON:-$out_dir/mysql_global_status_time_series_*.ndjson}"
              printf '    kill -TERM %s   # stop the sampler\n\n' "$ACTIVE_PID"
            fi
          } >&2
          print_reattach_hint "$out_dir" "$ACTIVE_PID"
          return 0
        fi
        if any_source_has_live_sampler; then
          print_reattach_hint "$out_dir" ""
          return 0
        fi
        if _source_has_finalize_work "$out_dir"; then
          if [ ! -t 0 ]; then
            print_reattach_hint "$out_dir"
            return 0
          fi
          state_init "$out_dir" 2>/dev/null || true
          local _ts_done="${STATE_TS_COMPLETED_AT:-}"
          local _one_done="${STATE_ONE_TIME_COMPLETED_AT:-}"
          local _sec_done="${STATE_SECURITY_COMPLETED_AT:-}"
          local _sch_done="${STATE_SCHEMA_AUDIT_COMPLETED_AT:-}"
          local _g_done="${C_GREEN}●${C_RESET}" _g_skip="${C_DIM}○${C_RESET}"
          local _g_ts _g_one _g_sec _g_sch _ts_status _one_status _sec_status _sch_status
          if [ -n "$_ts_done" ]; then
            _g_ts="$_g_done"; _ts_status="completed  ($(_fmt_local_ts "$_ts_done"))"
          elif [ -n "$LAST_TIMESERIES_BUNDLE" ]; then
            _g_ts="$_g_done"; _ts_status="bundled  ($LAST_TIMESERIES_TS)"
          else
            _g_ts="$_g_skip"; _ts_status="not run"
          fi
          if [ -n "$_one_done" ]; then
            _g_one="$_g_done"; _one_status="completed  ($(_fmt_local_ts "$_one_done"))"
          else
            _g_one="$_g_skip"; _one_status="not run"
          fi
          if [ -n "$_sec_done" ]; then
            _g_sec="$_g_done"; _sec_status="completed  ($(_fmt_local_ts "$_sec_done"))"
          else
            _g_sec="$_g_skip"; _sec_status="not run"
          fi
          if [ -n "$_sch_done" ]; then
            _g_sch="$_g_done"; _sch_status="completed  ($(_fmt_local_ts "$_sch_done"))"
          else
            _g_sch="$_g_skip"; _sch_status="not run"
          fi
          {
            printf '\n%s┏%s┓%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
            printf '%s┃%s  %sQuit — unbundled data on disk%s\n' "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
            printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s  Inventory:\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s    %s Time-series       %s\n' "$C_YELLOW" "$C_RESET" "$_g_ts"  "$_ts_status"
            printf '%s┃%s    %s One-time checks   %s\n' "$C_YELLOW" "$C_RESET" "$_g_one" "$_one_status"
            printf '%s┃%s    %s Security audit    %s\n' "$C_YELLOW" "$C_RESET" "$_g_sec" "$_sec_status"
            printf '%s┃%s    %s Schema audit      %s\n' "$C_YELLOW" "$C_RESET" "$_g_sch" "$_sch_status"
            printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s  Output dir: %s%s%s\n' "$C_YELLOW" "$C_RESET" "$C_DIM" "$out_dir" "$C_RESET"
            printf '%s┃%s\n' "$C_YELLOW" "$C_RESET"
            printf '%s┃%s  %s[f]%s finalize now and quit — build bundle, ship for analysis\n' \
              "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
            printf '%s┃%s  %s[s]%s save state and quit — re-attach later to add data or finalize\n' \
              "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
            printf '%s┃%s  %s[b]%s back to main menu (default)\n' \
              "$C_YELLOW" "$C_RESET" "$C_BOLD" "$C_RESET"
            printf '%s┗%s┛%s\n' "$C_YELLOW" "$RULE" "$C_RESET"
          } >&2
          local q_choice=""
          if ! read -r -p "  [f]inalize / [s]ave / [b]ack [b]: " q_choice; then
            q_choice="s"
          fi
          case "${q_choice:-b}" in
            b | B)
              continue
              ;;
            f | F)
              local _fin_rc=0
              finalize_session || _fin_rc=$?
              if [ "$_fin_rc" -eq 2 ]; then
                continue
              fi
              ;;
            *)
              printf '\n  %sSaved.%s\n\n' "$C_GREEN" "$C_RESET" >&2
              print_reattach_hint "$out_dir"
              ;;
          esac
          return 0
        fi
        return 0
        ;;
      unknown:*)
        printf '%sunknown choice:%s %s\n' "$C_YELLOW" "$C_RESET" "${choice#unknown:}" >&2
        ;;
    esac
  done
}

dbaas_ssl_warning() {
  [ -z "${CONN_HOST:-}" ] && return 0
  local kind
  kind=$(detect_dbaas_endpoint "$CONN_HOST")
  [ -z "$kind" ] && return 0
  case "${CONN_SSL_MODE:-PREFERRED}" in
    REQUIRED | VERIFY_CA | VERIFY_IDENTITY) return 0 ;;
  esac
  local _cipher
  _cipher=$(mysql_query "SHOW SESSION STATUS LIKE 'Ssl_cipher'" 2>/dev/null | awk '{print $2}')
  [ -n "$_cipher" ] && return 0
  echo "mysql_collector: $kind endpoint detected — consider --ssl-mode=REQUIRED or VERIFY_IDENTITY" >&2
}

require_mysql_client() {
  command -v mysql >/dev/null 2>&1 && return 0
  {
    printf '%smysql_collector: the mysql client was not found on PATH%s\n' "$C_RED" "$C_RESET"
    printf '  Install a MySQL 8.0+ command-line client (mysql-client, mysql-community-client,\n'
    printf '  or `brew install mysql-client` on macOS) and put `mysql` on PATH.\n'
    if command -v mariadb >/dev/null 2>&1; then
      printf '  Found %s, but the collector calls `mysql`: install the client'"'"'s\n' "$(command -v mariadb)"
      printf '  compat package or add a `mysql` symlink to it.\n'
    fi
  } >&2
  exit 1
}

_persist_connection_state() {
  state_init "$OUTPUT_DIR" 2>/dev/null || true
  state_set \
    "conn_host=${CONN_HOST:-}" \
    "conn_port=${CONN_PORT:-}" \
    "conn_user=${CONN_USER:-}" \
    "conn_socket=${CONN_SOCKET:-}" \
    "conn_ssl_mode=${CONN_SSL_MODE:-}" \
    "conn_ssl_ca=${CONN_SSL_CA:-}" \
    "redact=${REDACT:-0}" 2>/dev/null || true
}

main() {
  parse_args "$@" || exit 1
  require_mysql_client

  sweep_stale_cred_dirs

  hydrate_conn_host_from_defaults

  local auth_source
  auth_source=$(resolve_auth)
  local used_wizard=0

  if [ -n "${ATTACH_PID:-}" ]; then
    if [[ "$ATTACH_PID" =~ ^[0-9]+$ ]]; then
      if ! kill -0 "$ATTACH_PID" 2>/dev/null; then
        printf 'mysql_collector: pid %s is not running\n' "$ATTACH_PID" >&2
        exit 1
      fi
      local sf=""
      sf="$(find_state_for_pid "$ATTACH_PID")" || sf=""
      if [ -z "$sf" ]; then
        local derived
        derived="$(pid_output_dir "$ATTACH_PID" 2>/dev/null)"
        if [ -n "$derived" ] && [ -d "$derived" ]; then
          printf '  %s↻%s derived output dir from pid %s: %s\n' \
            "$C_DIM" "$C_RESET" "$ATTACH_PID" "$derived" >&2
          cd "$derived" 2>/dev/null && sf="$(find_state_for_pid "$ATTACH_PID")" || true
        fi
      fi
      if [ -n "$sf" ]; then
        ATTACH_STATE_FILE="$sf"
        attach_using_state || { echo "attach failed" >&2; exit 1; }
        used_wizard=1
      else
        local pair_dir=""
        pair_dir="$(find_pair_dir_for_pid "$ATTACH_PID" 2>/dev/null)"
        if [ -n "$pair_dir" ] && [ -d "$pair_dir" ]; then
          printf '  %s↻%s pair finalizer (pid %s) — attaching via %s\n' \
            "$C_DIM" "$C_RESET" "$ATTACH_PID" "$pair_dir" >&2
          ATTACH_PID="$pair_dir"
        else
          printf 'mysql_collector: no state file found for live pid %s\n' "$ATTACH_PID" >&2
          printf '  cd into the output dir (or its parent for multi-source layouts) and retry,\n' >&2
          printf '  or run without --attach to see the interactive chooser.\n' >&2
          exit 1
        fi
      fi
    fi
    if [ -n "${ATTACH_PID:-}" ] && ! [[ "$ATTACH_PID" =~ ^[0-9]+$ ]] \
       && [ -z "${ATTACH_STATE_FILE:-}" ]; then
      local dir="$ATTACH_PID"
      if [ ! -d "$dir" ]; then
        printf 'mysql_collector: --attach: not a PID and not a directory: %s\n' "$dir" >&2
        exit 1
      fi
      local sjson="$dir/.collector_state.json"
      if [ ! -f "$sjson" ]; then
        printf 'mysql_collector: --attach: no state file in %s\n' "$dir" >&2
        printf '  Use --attach=<dir> only with a directory that holds a previous session.\n' >&2
        exit 1
      fi
      cd "$dir" 2>/dev/null || { printf 'mysql_collector: cannot cd into %s\n' "$dir" >&2; exit 1; }
      state_init "$dir"
      ST_HOST=$(state_get conn_host)
      ST_PORT=$(state_get conn_port)
      ST_USER=$(state_get conn_user)
      ST_SOCKET=$(state_get conn_socket)
      ST_SSL_MODE=$(state_get conn_ssl_mode)
      ST_SSL_CA=$(state_get conn_ssl_ca)
      ST_REDACT=$(state_get redact)
      ST_OUTPUT_DIR="$dir"
      ST_PID=""
      ST_STARTED_AT=""
      ST_NDJSON=""
      if { [ -z "$ST_HOST" ] && [ -z "$ST_SOCKET" ]; } || [ -z "$ST_USER" ]; then
        printf 'mysql_collector: --attach: state file in %s has no saved connection.\n' "$dir" >&2
        printf '  Session was saved before --attach support existed, or before a connection\n' >&2
        printf '  was established. Re-run with --defaults-file=… or the wizard instead.\n' >&2
        exit 1
      fi
      ATTACH_FROM_JSON=1
      ATTACH_STATE_FILE="$sjson"
      attach_using_state || { echo "attach failed" >&2; exit 1; }
      used_wizard=1
    fi
  elif [ "$auth_source" = "wizard" ]; then
    if [ -n "${MODE:-}" ]; then
      echo "mysql_collector: --mode requires a non-interactive auth source" >&2
      echo "  Use --defaults-file=PATH, --login-path=NAME, --host/--user, or run without --mode for the interactive wizard." >&2
      exit 1
    fi

    if offer_attach_to_previous; then
      attach_using_state || { echo "attach failed" >&2; exit 1; }
    else
      print_welcome
      connection_wizard || { echo "connection setup failed" >&2; exit 1; }
    fi
    used_wizard=1
  fi

  hydrate_conn_host_from_defaults

  if ! run_capability_probe; then
    echo "mysql_collector: cannot connect — check credentials and host" >&2
    exit 1
  fi
  preflight_check || exit 1
  dbaas_ssl_warning

  if [ "$used_wizard" -eq 1 ] && [ -z "${OUTPUT_ROOT:-}" ]; then
    prompt_output_dir || exit 1
  fi
  apply_source_subdir || exit 1

  [ "${MODE:-}" = "pair-finalizer" ] || _persist_connection_state

  case "${MODE:-}" in
    oneshot)
      check_process_grant "The one-time check" || exit 1
      run_oneshot_mode
      ;;
    timeseries)
      [ "$CLEANUP_SELF_CRED" = "1" ] || check_process_grant "Time-series sampling" || exit 1
      run_timeseries_mode
      ;;
    pair-finalizer)
      pair_finalizer_main
      ;;
    "")
      interactive_menu
      ;;
    *)
      echo "mysql_collector: unknown mode: $MODE" >&2
      exit 1
      ;;
  esac
}

if [ -z "${__collector_lib_only:-}" ]; then
  main "$@"
fi
