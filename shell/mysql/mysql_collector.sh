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
_panel_row() {
  local color="$1" format="$2"
  shift 2
  printf '%s┃%s' "$color" "$C_RESET"
  printf "$format\n" "$@"
}
_panel_open() { printf '\n%s┏%s┓%s\n' "$1" "$RULE" "$C_RESET"; }
_panel_close() { printf '%s┗%s┛%s\n' "$1" "$RULE" "$C_RESET"; }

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

_time_seconds() {
  local input="$1" kind="$2" num unit
  [[ "$input" =~ ^([0-9]+)([smhd]?)$ ]] || return 1
  num="${BASH_REMATCH[1]}"; unit="${BASH_REMATCH[2]}"
  [ "$unit" != d ] || [ "$kind" = pair ] || return 1
  num="${num#"${num%%[!0]*}"}"; num="${num:-0}"
  if [ "${#num}" -gt 10 ]; then
    [ "$kind" = duration ] || return 1
    num=2592000
  else
    case "$unit" in
      m) num=$((num * 60)) ;;
      h) num=$((num * 3600)) ;;
      d) num=$((num * 86400)) ;;
    esac
  fi
  printf '%s\n' "$num"
}

parse_interval() {
  local input="${1:-}" num
  num=$(_time_seconds "$input" interval) || {
    echo "parse_interval: invalid input: $input" >&2
    return 1
  }
  [ "$num" -gt 0 ] || { echo 'parse_interval: interval must be positive' >&2; return 1; }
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
  local num
  [ -n "${1:-}" ] || { echo 0; return 0; }
  num=$(_time_seconds "$1" duration) || {
    echo "parse_duration: invalid input: $1" >&2
    return 1
  }
  [ "$num" -le 2592000 ] || num=2592000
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
      rmdir "$lock" 2>/dev/null && continue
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

  local kind_prefix="mysql_collector_time_series_"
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
  # shellcheck disable=SC2034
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

_state_is_numeric_key() {
  case "$1" in
    version|one_time_size_bytes|security_size_bytes) return 0 ;;
    schema_audit_size_bytes|schema_audit_timeout_sec) return 0 ;;
    schema_audit_ok_count|schema_audit_timeout_count) return 0 ;;
    one_time_pair_duration_sec|one_time_pair_pid|one_time_pair_restart_warning) return 0 ;;
    *) return 1 ;;
  esac
}

_state_map_init() {
  local lc=abcdefghijklmnopqrstuvwxyz uc=ABCDEFGHIJKLMNOPQRSTUVWXYZ k v c p i
  for k in "${STATE_KEYS[@]}"; do
    v=STATE_
    for ((i=0; i<${#k}; i++)); do
      c="${k:i:1}"; p="${lc%%"$c"*}"
      [ "$p" = "$lc" ] || c="${uc:${#p}:1}"
      v+="$c"
    done
    printf -v "_MC_KEY_$k" '%s' "$v"
  done
}
_state_clear() {
  local k ref
  for k in "${STATE_KEYS[@]}"; do
    ref="_MC_KEY_$k"
    printf -v "${!ref}" '%s' ''
  done
}
_state_map_init
_state_clear

_state_varname() {
  local ref="_MC_KEY_$1"
  [[ "$1" =~ ^[a-z0-9_]+$ ]] || return 1
  case " ${STATE_KEYS[*]} " in *" $1 "*) printf '%s' "${!ref}" ;; *) return 1 ;; esac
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
  if _state_is_numeric_key "$key" && [[ "$val" =~ ^-?(0|[1-9][0-9]*)$ ]]; then
    printf '%s' "$val"
    return
  fi
  val="${val//\\/\\\\}"
  val="${val//\"/\\\"}"
  printf '"%s"' "${val//[[:cntrl:]]/ }"
}

_state_write_json() {
  local k ref var sep=""
  printf '{\n' || return 1
  for k in "${STATE_KEYS[@]}"; do
    ref="_MC_KEY_$k"; var="${!ref}"
    printf '%s  "%s": ' "$sep" "$k" || return 1
    _state_json_value "$k" "${!var}" || return 1
    sep=$',\n'
  done
  printf '\n}\n'
}

_state_flush() {
  local tmp
  [ -n "$STATE_FILE" ] || return 1
  tmp=$(mktemp "$STATE_FILE.tmp.XXXXXX") || return 1
  if _state_write_json > "$tmp" && mv -f "$tmp" "$STATE_FILE"; then return 0; fi
  rm -f "$tmp"
  return 1
}

_state_load() {
  [ -n "$STATE_FILE" ] && [ -f "$STATE_FILE" ] || return 1
  local line k raw ref
  _state_clear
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
        [[ "$k" =~ ^[a-z0-9_]+$ ]] || continue
        case " ${STATE_KEYS[*]} " in
          *" $k "*) ref="_MC_KEY_$k"; printf -v "${!ref}" '%s' "$raw" ;;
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
    _state_clear
    STATE_VERSION="$STATE_SCHEMA_VERSION"
    STATE_SESSION_ID="$(timestamp)"
    STATE_HOST_USED="${HOSTNAME_FILE:-}"
    STATE_ONE_TIME_SIZE_BYTES="0"
    STATE_SECURITY_SIZE_BYTES="0"
    STATE_SCHEMA_AUDIT_SIZE_BYTES="0"
    local rc=0
    _state_lock "$STATE_FILE" || return 1
    if [ -f "$STATE_FILE" ]; then _state_load || rc=$?; else _state_flush || rc=$?; fi
    _state_unlock "$STATE_FILE"
    return "$rc"
  fi
}

state_set() {
  [ -n "$STATE_FILE" ] || return 0
  local rc=0 pair k ref
  _state_lock "$STATE_FILE" || { echo "State lock unavailable: $STATE_FILE" >&2; return 1; }
  if _state_load; then
    for pair in "$@"; do
      k="${pair%%=*}"
      [[ "$k" =~ ^[a-z0-9_]+$ ]] || continue
      case " ${STATE_KEYS[*]} " in
        *" $k "*) ref="_MC_KEY_$k"; printf -v "${!ref}" '%s' "${pair#*=}" ;;
      esac
    done
    _state_flush || rc=$?
  else
    rc=1
  fi
  _state_unlock "$STATE_FILE"
  return "$rc"
}

_state_lock() {
  local d="$1.lock" end=$(( SECONDS + 5 )) n=0
  [ -d "$(dirname "$1")" ] || return 1
  while :; do
    mkdir "$d" 2>/dev/null && return 0
    if [ $(( n++ % 20 )) -eq 0 ] && [ -n "$(find "$d" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
      rmdir "$d" 2>/dev/null && continue
    fi
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 0.05
  done
}
_state_unlock() { rmdir "$1.lock" 2>/dev/null || true; }

state_get() {
  local var
  var="$(_state_varname "$1")" || return 0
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

CONN_OVERRIDES=" "
_MYSQL_ARGS=()
_build_mysql_arg_array() {
  local opt field val configured=0
  _MYSQL_ARGS=()
  if [ -n "$CONN_DEFAULTS_FILE" ]; then
    _MYSQL_ARGS+=("--defaults-file=$CONN_DEFAULTS_FILE"); configured=1
  elif [ -n "$CONN_LOGIN_PATH" ]; then
    _MYSQL_ARGS+=("--login-path=$CONN_LOGIN_PATH"); configured=1
  fi
  for opt in host:HOST port:PORT socket:SOCKET user:USER ssl-mode:SSL_MODE ssl-ca:SSL_CA ssl-cert:SSL_CERT ssl-key:SSL_KEY; do
    field="CONN_${opt#*:}"; opt="${opt%:*}"
    val="${!field}"
    [ -n "$val" ] || continue
    if [ "$configured" = 1 ]; then
      case "$CONN_OVERRIDES" in *" $opt "*) ;; *) continue ;; esac
    fi
    _MYSQL_ARGS+=("--$opt=$val")
  done
  return 0
}

build_mysql_args() {
  _build_mysql_arg_array
  [ "${#_MYSQL_ARGS[@]}" -eq 0 ] || printf '%s\n' "${_MYSQL_ARGS[@]}"
}

_child_overrides() {
  local opt
  _build_mysql_arg_array
  for opt in ${_MYSQL_ARGS[@]+"${_MYSQL_ARGS[@]}"}; do
    case "$opt" in --defaults-file=*) ;; *) child_args+=("$opt") ;; esac
  done
  [ "$REDACT" != 1 ] || child_args+=(--redact)
}

resolve_auth() {
  if [ -n "${CONN_DEFAULTS_FILE:-}" ]; then
    echo "defaults-file"; return 0
  fi
  if [ -n "${CONN_LOGIN_PATH:-}" ]; then
    echo "login-path"; return 0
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
  │              │ ${D}([3] Audits) so they don't run unattended.${N}            ${C}│
  ├──────────────┼───────────────────────────────────────────────────────┤
  │ ${B}timeseries${N}   ${C}│ ${N}Same snapshot ${B}+${N} periodic ${G}SHOW GLOBAL STATUS${N} sampling. ${C}│
  │              │ ${D}CLI runs in the foreground. Menu action [1] starts${N}    ${C}│
  │              │ ${D}a background sampler that you can reattach to.${N}        ${C}│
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

  The bundle is ${B}finalized when you stop the sampler${N} (menu option ${G}[6]${N}
  ${D}Finish and bundle${N}, or ${G}kill -TERM <pid>${N}). Files are renamed,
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
  ${D}CLI flags alone do not prompt for a password. Prefer an option file or login path.${N}

${B}REQUIRED MYSQL PRIVILEGES${N}

  ${Y}┌─ What each part needs ───────────────────────────────────────────────${N}
  ${Y}│${N}  One-time / time-series   ${G}PROCESS${N} (InnoDB engine status)
  ${Y}│${N}  Schema audit [3]         ${G}SELECT${N} on ${G}*.*${N}, ${G}sys.*${N}, ${G}performance_schema.*${N}
  ${Y}│${N}  Security audit [3]       ${G}SELECT${N} on ${G}mysql.user${N}, ${G}mysql.global_grants${N},
  ${Y}│${N}                           ${G}mysql.role_edges${N}, ${G}mysql.component${N}
  ${Y}│${N}  Server role in [4]       ${G}REPLICATION CLIENT${N} (optional)
  ${Y}│${N}  The audits list any missing grant, as a runnable GRANT, before
  ${Y}│${N}  they run a query. Neither audit runs unless picked from the menu.
  ${Y}└──────────────────────────────────────────────────────────────────────${N}

  ${G}-- Create a dedicated read-only user on the target server:${N}
  ${G}CREATE USER 'collector'@'%' IDENTIFIED BY 'choose-a-strong-password';${N}

  ${G}-- Covers everything (SELECT ON *.* includes the mysql, sys and${N}
  ${G}-- performance_schema tables):${N}
  ${G}GRANT PROCESS, SELECT ON *.* TO 'collector'@'%';${N}

  ${G}-- Optional, for primary / replica in [4] Server info:${N}
  ${G}GRANT REPLICATION CLIENT ON *.* TO 'collector'@'%';${N}

  ${D}Tip: tighten '%' to your bastion / app subnet when possible.${N}
  ${D}On DBaaS the master/admin user typically already has all of these.${N}

${B}COMMON OPTIONS${N}

  ${B}Connection${N}
    --host=HOST                 Database host or DBaaS endpoint
                                ${D}(default 127.0.0.1, or \$MYSQL_HOST if set)${N}
    --port=PORT                 Database port        ${D}(default 3306)${N}
    --socket=PATH               Unix socket path     ${D}(mutually exclusive with --host)${N}
    --user=USER                 Username             ${D}(password prompt in the wizard)${N}
    --defaults-file=PATH        my.cnf-style file passed through to the mysql client
                                ${D}(a ~/.my.cnf or ./.my.cnf does not count as a login on its${N}
                                ${D} own — pass it here, e.g. --defaults-file=~/.my.cnf)${N}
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
    --redact                    Mask server and account host names and remove common
                                InnoDB SQL, client and row data. Inspect before sharing.
                                User names, identifiers and other settings can remain.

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
    ${G}MC_QUERY_TIMEOUT_SEC${N}        Time limit per query in seconds (default 300)

${B}AT A GLANCE${N}
    ${G}●${N} Read-only — never modifies the server
    ${G}●${N} Single bash script. Python 3 enables event capture and selective retries.
    ${G}●${N} Background runs started by the menu survive menu exit.
    ${G}●${N} Re-attach from the same output directory to view / stop the run
    ${G}●${N} Output is a single ${G}.tar.gz${N} — ship for review

EOF
}

_validate_port() {
  local value="$1"
  value="${value#"${value%%[!0]*}"}"
  if ! [[ "$value" =~ ^[0-9]{1,5}$ ]] || [ "$value" -gt 65535 ]; then
    echo 'Port must be an integer from 1 to 65535.' >&2
    return 1
  fi
  printf '%s' "$value"
}
parse_args() {
  local flag
  while [ $# -gt 0 ]; do
    flag="${1%%=*}"
    case "$flag" in
      --host|--port|--socket|--user|--ssl-mode|--ssl-ca|--ssl-cert|--ssl-key)
        CONN_OVERRIDES+="${flag#--} " ;;
    esac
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

  if [ -n "$CONN_LOGIN_PATH" ] && [ -n "$CONN_DEFAULTS_FILE" ]; then
    echo 'Choose either --login-path or --defaults-file.' >&2
    return 1
  fi
  if [ -n "$CONN_SOCKET" ] && { [ -n "$CONN_HOST" ] || [ -n "$CONN_PORT" ]; }; then
    echo "parse_args: --socket and --host/--port are mutually exclusive" >&2
    return 1
  fi
  if [ -n "$CONN_PORT" ]; then CONN_PORT=$(_validate_port "$CONN_PORT") || return 1; fi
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
  [ -z "$CONN_SOCKET" ] && [ -z "$CONN_HOST" ]     && CONN_HOST="$(_cnf_get host)"
  [ -z "$CONN_SOCKET" ] && [ -z "$CONN_PORT" ]     && CONN_PORT="$(_cnf_get port)"
  [ -z "${CONN_SOCKET:-}" ] && [ -z "${CONN_HOST:-}" ] && CONN_SOCKET="$(_cnf_get socket)"
  [ -z "${CONN_USER:-}" ]     && CONN_USER="$(_cnf_get user)"
  [ -z "${CONN_SSL_MODE:-}" ] && CONN_SSL_MODE="$(_cnf_get ssl-mode)"
  [ -z "${CONN_SSL_CA:-}" ]   && CONN_SSL_CA="$(_cnf_get ssl-ca)"
  unset -f _cnf_get
  return 0
}

QUERY_TIMEOUT_SEC=300
SESSION_LIMIT_OFF=0

_query_timeout_sec() {
  if [[ "${MC_QUERY_TIMEOUT_SEC:-}" =~ ^[1-9][0-9]{0,5}$ ]]; then
    printf '%s' "$MC_QUERY_TIMEOUT_SEC"
  else
    printf '%s' "$QUERY_TIMEOUT_SEC"
  fi
}

mysql_session() {
  local remaining connect=10
  local -a cmd=(mysql)
  [ "${MC_NO_MORE_QUERIES:-0}" = 0 ] || return 2
  if [ -n "${sample_deadline:-}" ]; then
    [ "${TS_STOP:-0}" = 0 ] || return 2
    [ -z "${TS_OUTPUT_DIR:-}" ] || [ ! -f "$TS_OUTPUT_DIR/.mc_abort" ] || return 2
    remaining=$((sample_deadline - SECONDS))
    [ "$remaining" -gt 0 ] || return 124
    connect=5
    [ "$remaining" -ge "$connect" ] || connect="$remaining"
    if command -v gtimeout >/dev/null 2>&1; then cmd=(gtimeout "$remaining" mysql)
    elif command -v timeout >/dev/null 2>&1; then cmd=(timeout "$remaining" mysql)
    fi
  else
    local qt="${query_timeout:-$(( $(_query_timeout_sec) + 30 ))}"
    if command -v gtimeout >/dev/null 2>&1; then cmd=(gtimeout "$qt" mysql)
    elif command -v timeout >/dev/null 2>&1; then cmd=(timeout "$qt" mysql)
    fi
  fi
  _build_mysql_arg_array
  _MYSQL_ARGS+=("--connect-timeout=$connect" -A -s -N)
  [ "${SESSION_LIMIT_OFF:-0}" = 1 ] \
    || _MYSQL_ARGS+=("--init-command=SET SESSION max_execution_time=$(( $(_query_timeout_sec) * 1000 ))")
  if [ "${escaped_tsv:-0}" = 1 ]; then _MYSQL_ARGS+=(--batch --skip-raw)
  else _MYSQL_ARGS+=(--raw); fi
  "${cmd[@]}" "${_MYSQL_ARGS[@]}" "$@"
}

mysql_query() { mysql_session -e "$1"; }

sql_escape() {
  local s="${1:-}"
  s="${s//\\/\\\\}"
  s="${s//\'/\'\'}"
  printf '%s' "$s"
}

sql_value_from_query() {
  local sql="$1" desc="$2"
  local result rc=0 err="" diag
  diag=$(mktemp) || { printf "JSON_OBJECT('count', NULL, 'error', 'temporary file failed')"; return; }
  result=$(mysql_query "$sql" 2>"$diag") || rc=$?
  IFS= read -r err < "$diag" || true
  rm -f "$diag"
  if [ "$rc" -ne 0 ] || [ -z "$result" ]; then
    case "$err" in
      *3024*) err="maximum statement execution time exceeded (3024)" ;;
      *) [ "$REDACT" != 1 ] || err="query failed (client status $rc)" ;;
    esac
    printf "JSON_OBJECT('count', NULL, 'error', '%s: %s')" "$(sql_escape "$desc")" "$(sql_escape "$err")"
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
  SESSION_LIMIT_OFF=0
  if ! row=$(mysql_query "$probe" 2>/dev/null); then
    if row=$(SESSION_LIMIT_OFF=1 mysql_query "$probe" 2>/dev/null); then
      SESSION_LIMIT_OFF=1
      if command -v gtimeout >/dev/null 2>&1 || command -v timeout >/dev/null 2>&1; then
        echo "mysql_collector: the server refused the session time limit; queries keep only the client deadline" >&2
      else
        echo "mysql_collector: the server refused the session time limit; queries run without a time limit (no timeout or gtimeout found)" >&2
      fi
    else
      echo "mysql_collector: capability probe failed (cannot connect or query)" >&2
      return 1
    fi
  fi
  parse_capability_row "$row" || return 1

  if grep -qi 'mariadb' <<< "${SERVER_VERSION:-}"$'\n'"${VERSION_COMMENT:-}"; then
    {
      _panel_open "$C_RED"
      _panel_row "$C_RED" '  %s✗ This is a MariaDB server — wrong collector%s' "$C_BOLD" "$C_RESET"
      _panel_row "$C_RED" ''
      _panel_row "$C_RED" '  Detected: %s  %s(%s)%s' "${SERVER_VERSION:-?}" "$C_DIM" "${VERSION_COMMENT:-?}" "$C_RESET"
      _panel_row "$C_RED" ''
      _panel_row "$C_RED" '  This collector targets MySQL / Percona Server. MariaDB has'
      _panel_row "$C_RED" '  different system tables, so the security audit and some checks'
      _panel_row "$C_RED" '  would fail or report wrong results.'
      _panel_row "$C_RED" ''
      _panel_row "$C_RED" '  → Use the MariaDB collector instead:'
      _panel_row "$C_RED" '      ./mariadb_collector.sh  (same connection flags)'
      _panel_close "$C_RED"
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

_innodb_redact_py() {
  cat <<'PY'
import re
THREAD_RE = re.compile(r'^((?:MySQL|MariaDB) thread id \d+, OS thread handle \d+, query id \d+)')
FIELD_RE = re.compile(r'^\s*\d+: (len \d+;|SQL NULL)')
SQL_END_RE = re.compile(r'^(\*\*\* (\(\d+\) |WAITING FOR |CONFLICTING WITH|WE ROLL BACK )|Foreign key constraint fails for table )')
ROW_END_RE = re.compile(r'^(\*\*\* |RECORD LOCKS space id \d|Record lock, heap no \d|TABLE LOCK table |TRANSACTION \d'
                        r'|But in parent table |the closest match we can find|Trying to |DATA TUPLE: |PHYSICAL RECORD: '
                        r'|(?:MySQL|MariaDB) thread id \d|\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})')

def redact_body(body):
    out, mode, marked = [], None, False
    for line in body.split('\n'):
        if mode == 'sql':
            if not SQL_END_RE.match(line):
                if not marked and line.strip():
                    out.append('[SQL redacted]')
                    marked = True
                continue
            mode = None
        elif mode == 'row':
            if FIELD_RE.match(line) or not ROW_END_RE.match(line):
                if not marked and line.strip():
                    out.append(' [row data redacted]')
                    marked = True
                continue
            mode = None
        s = line.strip()
        m = THREAD_RE.match(s)
        if m:
            out.append(m.group(1) + ' [client redacted]')
            mode, marked = 'sql', False
            continue
        if FIELD_RE.match(line):
            out.append(' [row data redacted]')
            mode, marked = 'row', True
            continue
        out.append(line)
        if 'PHYSICAL RECORD' in s or s.startswith('DATA TUPLE'):
            mode, marked = 'row', False
    return '\n'.join(out)
PY
}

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

  python3 - "$out_dir/.innodb_events_work.ndjson" "$out_dir/.innodb_events_state" "$raw_tmp" "$REDACT" "$(_innodb_redact_py)" 2>/dev/null <<'PY'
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

exec(sys.argv[5])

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

  python3 - "$work" "$final_file" "$ts" "${REDACT:-0}" "$(_innodb_redact_py)" 2>/dev/null <<'PY'
import sys, os, json
work, final, ts = sys.argv[1], sys.argv[2], sys.argv[3]
redact = sys.argv[4] == '1'
if redact:
    exec(sys.argv[5])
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
                    deadlocks.append({'ts': t, 'body': redact_body(body or '') if redact else (body or '')})
                elif kind == 'fk_error':
                    if t in seen_f:
                        continue
                    seen_f.add(t)
                    fks.append({'ts': t, 'body': redact_body(body or '') if redact else (body or '')})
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
    if [ "${MC_RECOVERY:-0}" = 1 ]; then
      [ -n "$INTERVAL_RAW" ] || interval_field=null
      [ -n "$DURATION_RAW" ] || duration_field=null
      [ -n "$HOSTNAME_S" ] || fingerprint=unknown
    fi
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
    return 2
  fi

  local sql="SELECT /*+ MAX_EXECUTION_TIME(60000) */ IFNULL((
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
  payload=$(query_timeout=90 mysql_query "$sql" 2>/dev/null); rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$payload" ]; then
    printf '{"collected_at":"%s","perf_schema_enabled":true,"top_queries":null,"note":"digest query failed"}\n' \
      "$ts" > "$file"
    return 2
  fi
  printf '{"collected_at":"%s","perf_schema_enabled":true,"top_queries":%s}\n' \
    "$ts" "$payload" > "$file"
}

TS_STATUS_DENY='Binlog_snapshot_file|Binlog_snapshot_gtid_executed|Caching_sha2_password_rsa_public_key|Rsa_public_key|Innodb_buffer_pool_dump_status|Innodb_buffer_pool_load_status|Innodb_buffer_pool_resize_status|Innodb_redo_log_enabled|Innodb_redo_log_read_only|Innodb_redo_log_resize_status|Max_used_connections_time|Mysqlx_address|Mysqlx_socket|Mysqlx_compression_algorithm|Mysqlx_compression_level|Resource_group_supported|Telemetry_traces_supported'
TS_STATUS_DENY_RE="^($TS_STATUS_DENY)$"
TS_STATUS_DENY_SQL="${TS_STATUS_DENY//|/\',\'}"
COM_NATIVE_SQL="SHOW GLOBAL STATUS WHERE Variable_name IN (
  'Com_select','Com_insert','Com_update','Com_delete','Com_stmt_execute')"

show_status_to_json() {
  awk -F'\t' -v filter="${1:-0}" -v deny="$TS_STATUS_DENY_RE" -v batch="${2:-0}" '
    function quote(s,   i,c,p,r) {
      if (s !~ /["\\\001-\037]/) return s
      r=""
      for (i=1;i<=length(s);i++) {
        c=substr(s,i,1)
        if (c=="\\" && batch && i<length(s)) {
          p=substr(s,++i,1)
          if (p=="0") r=r "\\u0000"
          else if (p=="n" || p=="t" || p=="\\") r=r "\\" p
          else r=r "\\\\" p
        } else if (c=="\"" || c=="\\") r=r "\\" c
        else if (c=="\r") r=r "\\r"
        else if (c ~ /[\001-\037]/) r=r " "
        else r=r c
      }
      return r
    }
    BEGIN { printf "{" }
    NF!=2 || $1=="" { bad=1; exit 1 }
    filter && ($1 ~ deny || tolower($1) ~ /(^|_)(ssl|tls)(_|$)/) {next}
    {printf "%s\"%s\":\"%s\"", sep,quote($1),quote($2); sep=","}
    END {if (!bad) print "}"}'
}

_merge_status_com() {
  local json="${1%%$'\n'*}" com
  [[ "$json" == \{*\} ]] || return 1
  if [ "$json" = "$1" ]; then printf '%s' "$json"; return 0; fi
  com=$(show_status_to_json 0 <<< "${1#*$'\n'}") || return 1
  case "$json:$com" in
    '{}:'*) printf '%s' "$com" ;;
    *':{}') printf '%s' "$json" ;;
    *) printf '%s,%s' "${json%\}}" "${com#\{}" ;;
  esac
}

_status_json() {
  local filter="$1" raw where=""
  case "$PERF_SCHEMA_ON" in
    1|ON)
      if [ "$filter" = 1 ]; then
        where="WHERE VARIABLE_NAME NOT IN ('$TS_STATUS_DENY_SQL')
               AND VARIABLE_NAME NOT REGEXP '(^|_)(ssl|tls)(_|$)'"
      fi
      raw=$(mysql_query "SELECT JSON_OBJECTAGG(VARIABLE_NAME, VARIABLE_VALUE)
        FROM performance_schema.global_status $where; $COM_NATIVE_SQL") || return $?
      _merge_status_com "$raw" ;;
    *)
      raw=$(escaped_tsv=1 mysql_query "SHOW GLOBAL STATUS") || return $?
      show_status_to_json "$filter" 1 <<< "$raw" ;;
  esac
}

write_global_status_json() {
  local json
  json=$(_status_json 0) || return 1
  [[ "$json" == *'"Uptime"'* ]] || return 1
  printf '%s\n' "$json" > "$1"
}

write_global_variables_json() {
  local file="$1"
  local var_value_sql="VARIABLE_VALUE"
  if [ "$REDACT" = "1" ]; then
    var_value_sql="IF(LOWER(VARIABLE_NAME) IN ('hostname','report_host') AND VARIABLE_VALUE <> '', CONCAT('host-', LEFT(SHA2(VARIABLE_VALUE, 256), 12)), REPLACE(VARIABLE_VALUE, @@hostname, CONCAT('host-', LEFT(SHA2(@@hostname, 256), 12))))"
  fi
  local raw where="WHERE VARIABLE_NAME NOT IN (
    'optimizer_switch', 'optimizer_trace_features', 'session_track_system_variables',
    'slow_query_log_use_global_control', 'relay_log_index', 'relay_log_basename',
    'audit_log_include_accounts', 'build_id', 'log_error_services',
    'mysqlx_compression_algorithms', 'mysqlx_socket', 'socket', 'pid_file', 'character_sets_dir')
    AND VARIABLE_NAME NOT REGEXP '(^|_)(ssl|tls)(_|$)'"
  case "$PERF_SCHEMA_ON" in
    1|ON)
      raw=$(mysql_query "SELECT JSON_OBJECTAGG(LOWER(VARIABLE_NAME), $var_value_sql)
        FROM performance_schema.global_variables $where") || return 1
      [[ "$raw" == \{*\} ]] || return 1
      printf '%s\n' "$raw" > "$file" ;;
    *)
      raw=$(escaped_tsv=1 mysql_query "SHOW GLOBAL VARIABLES $where") || return 1
      [ -n "$raw" ] || return 1
      if [ "$REDACT" = 1 ]; then raw=$(redact_variable_hosts <<< "$raw") || return 1; fi
      show_status_to_json 0 1 <<< "$raw" > "$file" ;;
  esac
}

_host_expressions() {
  host_sql="@@hostname"; conn_host_sql="NULL"
  if [ "$REDACT" = 1 ]; then
    host_sql="'$(redact_host "${HOSTNAME_S:-}")'"
    [ -z "$CONN_HOST" ] || conn_host_sql="'$(redact_host "$CONN_HOST")'"
  elif [ -n "$CONN_HOST" ]; then
    conn_host_sql="'$(sql_escape "$CONN_HOST")'"
  fi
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

  local replica_channels_sql="NULL" rc
  rc=$(query_timeout=15 mysql_query "SELECT /*+ MAX_EXECUTION_TIME(10000) */ COUNT(*) FROM performance_schema.replication_connection_configuration" 2>/dev/null) || rc=""
  [[ "$rc" =~ ^[0-9]+$ ]] && replica_channels_sql="$rc"

  local table_encryption_sql="NULL" te
  te=$(query_timeout=30 mysql_query "SELECT /*+ MAX_EXECUTION_TIME(20000) */ COUNT(*), COALESCE(SUM(ENCRYPTION = 'Y'), 0)
    FROM information_schema.INNODB_TABLESPACES
    WHERE SPACE_TYPE IN ('Single', 'General') AND NAME <> 'mysql'
      AND NAME NOT LIKE 'mysql/%' AND NAME NOT LIKE 'sys/%'" 2>/dev/null) || te=""
  if [[ "$te" =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
    table_encryption_sql="JSON_OBJECT('tables', ${BASH_REMATCH[1]}, 'encrypted', ${BASH_REMATCH[2]})"
  fi

  local conn_host_sql host_sql
  _host_expressions

  mysql_session <<SQL > "$file"
SELECT JSON_OBJECT(
  'collection_timestamp', DATE_FORMAT(UTC_TIMESTAMP(6), '%Y-%m-%dT%H:%i:%s.%fZ'),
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
  'latest_deadlock_ts',       $latest_deadlock_sql,
  'replica_channels',         $replica_channels_sql,
  'table_encryption',         $table_encryption_sql
);
SQL
}

_sql_json_literal() {
  python3 - "$1" "$2" 2>/dev/null <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as f:
        v = json.load(f)["checks"][sys.argv[2]]
    if v is None:
        raise ValueError("missing check")
    s = json.dumps(v, ensure_ascii=False).replace("\\", "\\\\").replace("'", "''")
    print("CAST('" + s + "' AS JSON)")
except (OSError, KeyError, TypeError, ValueError):
    sys.exit(1)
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

  local user_schemas="NOT IN ('information_schema','mysql','performance_schema','sys','mysql_innodb_cluster_metadata')"
  local sys_filter="TABLE_SCHEMA $user_schemas" sys_obj_filter="object_schema $user_schemas"
  local timeout_ms=$((timeout_sec * 1000))
  local HINT="/*+ MAX_EXECUTION_TIME(${timeout_ms}) */"

  local q_tables_combined="
WITH t AS (
  SELECT TABLE_SCHEMA, TABLE_NAME, ENGINE, TABLE_ROWS,
         DATA_LENGTH, INDEX_LENGTH, DATA_FREE, CREATE_OPTIONS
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
    'partitioned', (SELECT COUNT(*) FROM t WHERE DATA_LENGTH + INDEX_LENGTH > 536870912000
                      AND CREATE_OPTIONS LIKE '%partitioned%'),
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

  local no_pk_list="
  SELECT /*+ NO_MERGE(b) */ a.TABLE_SCHEMA AS database_name, a.TABLE_NAME AS table_name
  FROM information_schema.TABLES a
  LEFT JOIN information_schema.TABLE_CONSTRAINTS b
    ON a.TABLE_SCHEMA = b.TABLE_SCHEMA
   AND a.TABLE_NAME = b.TABLE_NAME
   AND b.CONSTRAINT_TYPE IN ('PRIMARY KEY', 'UNIQUE')
  WHERE a.$sys_filter
    AND a.TABLE_TYPE = 'BASE TABLE'
    AND b.CONSTRAINT_NAME IS NULL"
  local q_no_pk="
SELECT $HINT JSON_OBJECT(
  'count', (SELECT COUNT(*) FROM ($no_pk_list) c),
  'rows', (SELECT IFNULL(JSON_ARRAYAGG(JSON_OBJECT(
             'table_schema', l.database_name, 'table_name', l.table_name)), JSON_ARRAY())
           FROM ($no_pk_list
                 ORDER BY a.TABLE_SCHEMA, a.TABLE_NAME
                 LIMIT 200) l));"

  local q_auto_inc="
SELECT $HINT IFNULL((SELECT JSON_ARRAYAGG(JSON_OBJECT(
  'table_schema',      table_schema,
  'table_name',        table_name,
  'column_name',       column_name,
  'data_type',         data_type,
  'auto_increment',    auto_increment,
  'fill_rate_percent', ROUND(auto_increment_ratio * 100, 1)))
FROM (
  SELECT table_schema, table_name, column_name, data_type, auto_increment, auto_increment_ratio
  FROM sys.schema_auto_increment_columns
  WHERE $sys_filter
    AND auto_increment_ratio > 0.70
  ORDER BY auto_increment_ratio DESC
  LIMIT 1000) t), JSON_ARRAY());"

  local full_scans_list="
  SELECT object_schema AS database_name, object_name AS table_name,
         rows_full_scanned, latency
  FROM sys.x\$schema_tables_with_full_table_scans
  WHERE $sys_obj_filter"
  local q_full_scans="
SELECT $HINT JSON_OBJECT(
  'count', (SELECT COUNT(*) FROM ($full_scans_list) c),
  'rows', (SELECT IFNULL(JSON_ARRAYAGG(JSON_OBJECT(
             'table_schema', l.database_name, 'table_name', l.table_name,
             'rows_full_scanned', l.rows_full_scanned, 'latency', l.latency)), JSON_ARRAY())
           FROM ($full_scans_list
                 ORDER BY rows_full_scanned DESC
                 LIMIT 200) l));"

  local q_unused="
SELECT $HINT JSON_OBJECT('count', a.c, 'rows', IFNULL(a.r, JSON_ARRAY()))
FROM (SELECT COUNT(*) AS c, JSON_ARRAYAGG(JSON_OBJECT(
            'table_schema', object_schema, 'table_name', object_name,
            'index_name', index_name)) AS r
      FROM sys.schema_unused_indexes
      WHERE LEFT(index_name, 3) <> 'fk_' AND $sys_obj_filter) a;"

  local q_duplicate="
SELECT $HINT JSON_OBJECT('count', a.c, 'rows', IFNULL(a.r, JSON_ARRAY()))
FROM (SELECT COUNT(*) AS c, JSON_ARRAYAGG(JSON_OBJECT(
            'table_schema', table_schema, 'table_name', table_name,
            'redundant_index_name', redundant_index_name,
            'redundant_index_columns', redundant_index_columns,
            'dominant_index_name', dominant_index_name,
            'dominant_index_columns', dominant_index_columns)) AS r
      FROM sys.schema_redundant_indexes
      WHERE $sys_filter) a;"

  local near_idx_list="
  SELECT s.TABLE_SCHEMA AS database_name, s.TABLE_NAME AS table_name,
         COUNT(DISTINCT s.INDEX_NAME) AS secondary_indexes
  FROM information_schema.statistics s
  JOIN information_schema.tables t USING (TABLE_SCHEMA, TABLE_NAME)
  WHERE t.ENGINE = 'InnoDB'
    AND t.TABLE_TYPE = 'BASE TABLE'
    AND s.$sys_filter
    AND s.INDEX_NAME != 'PRIMARY'
  GROUP BY s.TABLE_SCHEMA, s.TABLE_NAME
  HAVING COUNT(DISTINCT s.INDEX_NAME) >= 40"
  local q_near_idx_limit="
SELECT $HINT JSON_OBJECT('count', a.c, 'rows', IFNULL(a.r, JSON_ARRAY()))
FROM (SELECT COUNT(*) AS c, JSON_ARRAYAGG(JSON_OBJECT(
            'table_schema', x.database_name, 'table_name', x.table_name,
            'secondary_indexes', x.secondary_indexes)) AS r
      FROM ($near_idx_list) x) a;"

  local near_col_list="
  SELECT TABLE_SCHEMA AS database_name, TABLE_NAME AS table_name,
         COUNT(*) AS columns_count
  FROM information_schema.columns
  WHERE $sys_filter
  GROUP BY TABLE_SCHEMA, TABLE_NAME
  HAVING COUNT(*) >= 800"
  local q_near_col_limit="
SELECT $HINT JSON_OBJECT('count', a.c, 'rows', IFNULL(a.r, JSON_ARRAY()))
FROM (SELECT COUNT(*) AS c, JSON_ARRAYAGG(JSON_OBJECT(
            'table_schema', x.database_name, 'table_name', x.table_name,
            'columns', x.columns_count)) AS r
      FROM ($near_col_list) x) a;"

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
  local val
  local r_tables_combined="" r_tables_without_primary_keys="" r_auto_increment_usage=""
  local r_full_table_scans="" r_unused_indexes="" r_redundant_indexes="" r_tables_near_index_limit=""
  local r_tables_near_column_limit="" r_triggers="" r_foreign_keys=""
  local engine_expr schemas_expr top_tables_expr frag_expr idx_gt_data_expr large_tables_expr

  SCHEMA_AUDIT_STOP=0
  _schema_audit_on_int() {
    if [ "$SCHEMA_AUDIT_STOP" -eq 0 ]; then
      SCHEMA_AUDIT_STOP=1
      printf '\n  %s⚠ stopping after current query — remaining steps will be skipped.%s\n' \
        "$C_YELLOW" "$C_RESET" >&2
    else
      printf '\n  %s(still waiting for current query — will exit when it returns or hits its timeout)%s\n' \
        "$C_DIM" "$C_RESET" >&2
    fi
  }
  local prior_int
  prior_int=$(trap -p INT)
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
       command -v python3 >/dev/null 2>&1 && \
       [ -n "${SCHEMA_AUDIT_PRIOR_FILE:-}" ] && \
       [ -f "${SCHEMA_AUDIT_PRIOR_FILE}" ]; then
      case ",${SCHEMA_AUDIT_REUSE_LIST}," in
        *",${name},"*)
        local can_reuse=1
        if [ "$name" = tables_combined ]; then
          local pair expr key
          for pair in engine_expr:data_size_per_engine schemas_expr:schemas_by_size \
                      top_tables_expr:top_tables_by_size frag_expr:table_fragmentation \
                      idx_gt_data_expr:indexes_larger_than_data large_tables_expr:large_tables; do
            key="${pair#*:}"
            expr=$(_sql_json_literal "$SCHEMA_AUDIT_PRIOR_FILE" "$key") || { can_reuse=0; break; }
            printf -v "${pair%%:*}" '%s' "$expr"
          done
          [ "$can_reuse" != 1 ] || r_tables_combined="__REUSED__"
        else
          val=$(_sql_json_literal "$SCHEMA_AUDIT_PRIOR_FILE" "$name") || can_reuse=0
          [ "$can_reuse" != 1 ] || printf -v "r_$name" '%s' "$val"
        fi
        if [ "$can_reuse" = 1 ]; then
          SCHEMA_AUDIT_QUERY_STATUS+=("reused")
          printf '  [%d/%d] %-58s reused from prior\n' "$idx" "$progress_total" "$label" >&2
          continue
        fi
          ;;
      esac
    fi

    if [ "$SCHEMA_AUDIT_STOP" -eq 1 ]; then
      SCHEMA_AUDIT_QUERY_STATUS+=("skipped")
      printf '  %s[%d/%d]%s %s%-58s%s %s● skipped%s\n' \
        "$C_DIM" "$idx" "$progress_total" "$C_RESET" "$C_DIM" "$label" "$C_RESET" \
        "$C_DIM" "$C_RESET" >&2
      local _stub="JSON_OBJECT('count', NULL, 'error', 'skipped — operator stopped via Ctrl-C')"
      printf -v "r_$name" '%s' "$_stub"
      continue
    fi

    case "$name" in
      full_table_scans|unused_indexes)
        case "${PERF_SCHEMA_ON:-}" in
          1|ON) ;;
          *)
            SCHEMA_AUDIT_QUERY_STATUS+=("psoff")
            printf '  %s[%d/%d]%s %s%-58s%s %s– skipped (performance_schema OFF)%s\n' \
              "$C_DIM" "$idx" "$progress_total" "$C_RESET" "$C_BOLD" "$label" "$C_RESET" \
              "$C_DIM" "$C_RESET" >&2
            local _psoff="JSON_OBJECT('count', NULL, 'error', 'performance_schema is OFF')"
            printf -v "r_$name" '%s' "$_psoff"
            continue
            ;;
        esac
        ;;
    esac

    sql="${!varname}"
    printf '  %s[%d/%d]%s %s%-58s%s ▸ running…' \
      "$C_DIM" "$idx" "$progress_total" "$C_RESET" "$C_BOLD" "$label" "$C_RESET" >&2
    start_ts=$SECONDS
    val=$(query_timeout=$((timeout_sec + 30)) sql_value_from_query "$sql" "$name")
    end_ts=$SECONDS
    elapsed=$((end_ts - start_ts))

    if grep -q "JSON_OBJECT('count', NULL, 'error'" <<< "$val"; then
      if grep -qi "maximum statement execution time\|execution.*interrupted" <<< "$val"; then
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

    printf -v "r_$name" '%s' "$val"
  done
  eval "${prior_int:-trap - INT}"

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
      psoff) SCHEMA_AUDIT_PSOFF_COUNT=$((SCHEMA_AUDIT_PSOFF_COUNT + 1)) ;;
      timeout|error|skipped)
        case "${SCHEMA_AUDIT_QUERY_STATUS[$i]}" in
          timeout) SCHEMA_AUDIT_TIMEOUT_COUNT=$((SCHEMA_AUDIT_TIMEOUT_COUNT + 1)) ;;
          error) SCHEMA_AUDIT_ERROR_COUNT=$((SCHEMA_AUDIT_ERROR_COUNT + 1)) ;;
          skipped) SCHEMA_AUDIT_SKIPPED_COUNT=$((SCHEMA_AUDIT_SKIPPED_COUNT + 1)) ;;
        esac
        SCHEMA_AUDIT_FAILED_LIST+="${SCHEMA_AUDIT_FAILED_LIST:+,}${SCHEMA_AUDIT_QUERY_NAMES[$i]}" ;;
    esac
  done

  local catalog_sql=""
  if [ "$r_tables_combined" = "__REUSED__" ]; then
    :
  elif [ -z "$r_tables_combined" ] || \
       grep -q "'count', NULL" <<< "$r_tables_combined"; then
    local stub_err
    stub_err="${r_tables_combined:-JSON_OBJECT('count', NULL, 'error', 'tables_combined: no result')}"
    engine_expr="$stub_err"
    schemas_expr="$stub_err"
    top_tables_expr="$stub_err"
    frag_expr="$stub_err"
    idx_gt_data_expr="$stub_err"
    large_tables_expr="$stub_err"
  else
    catalog_sql="SET @mc_catalog = $r_tables_combined;"
    engine_expr="JSON_EXTRACT(@mc_catalog, '\$.data_size_per_engine')"
    schemas_expr="JSON_EXTRACT(@mc_catalog, '\$.schemas_by_size')"
    top_tables_expr="JSON_EXTRACT(@mc_catalog, '\$.top_tables_by_size')"
    frag_expr="JSON_EXTRACT(@mc_catalog, '\$.table_fragmentation')"
    idx_gt_data_expr="JSON_EXTRACT(@mc_catalog, '\$.indexes_larger_than_data')"
    large_tables_expr="JSON_EXTRACT(@mc_catalog, '\$.large_tables')"
  fi

  mysql_session <<SQL > "$file"
$catalog_sql
SELECT JSON_OBJECT(
  'collected_at', '$ts',
  'audit_timeout_sec', $timeout_sec,
  'checks', JSON_OBJECT(
    'data_size_per_engine',         $engine_expr,
    'schemas_by_size',              $schemas_expr,
    'top_tables_by_size',           $top_tables_expr,
    'tables_without_primary_keys',  $r_tables_without_primary_keys,
    'auto_increment_usage',         $r_auto_increment_usage,
    'table_fragmentation',          $frag_expr,
    'full_table_scans',             $r_full_table_scans,
    'unused_indexes',               $r_unused_indexes,
    'redundant_indexes',            $r_redundant_indexes,
    'indexes_larger_than_data',     $idx_gt_data_expr,
    'large_tables',                 $large_tables_expr,
    'tables_near_index_limit',      $r_tables_near_index_limit,
    'tables_near_column_limit',     $r_tables_near_column_limit,
    'triggers',                     $r_triggers,
    'foreign_keys',                 $r_foreign_keys
  )
);
SQL
}

# shellcheck disable=SC2034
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
  local display_host="host" display_mu_host="mu.host"
  if [ "$REDACT" = 1 ]; then
    display_host="CASE WHEN host IN ('','%','localhost','127.0.0.1','::1') THEN host ELSE CONCAT('host-',LEFT(SHA2(host,256),12)) END"
    display_mu_host="CASE WHEN mu.host IN ('','%','localhost','127.0.0.1','::1') THEN mu.host ELSE CONCAT('host-',LEFT(SHA2(mu.host,256),12)) END"
  fi
  _priv_sel() {
    printf '%s' "(SELECT JSON_OBJECT('count', a.c, 'users', a.u) FROM (SELECT COUNT(*) AS c,
      JSON_ARRAYAGG(JSON_OBJECT('user', mu.user, 'host', $display_mu_host,
      'via', IF(mu.$1 = 'Y', NULL, ($role_closure
        SELECT GROUP_CONCAT(DISTINCT rc.ru ORDER BY rc.ru SEPARATOR ', ')
        FROM rc JOIN mysql.user r ON r.user = rc.ru AND r.host = rc.rh
        WHERE rc.u = mu.user AND rc.h = mu.host AND r.$1 = 'Y')))) AS u
      FROM mysql.user mu WHERE $2) a)"
  }
  local rds_master_filter="(user, host) NOT IN ($role_closure SELECT rc.u, rc.h FROM rc WHERE rc.ru = 'rds_superuser_role')"
  case "${CONN_HOST:-}|${VERSION_COMMENT:-}" in
    *.rds.amazonaws.com\|*|*aws.amazon.com/rds*)
      rds_master_filter="$rds_master_filter AND (user, host) NOT IN (SELECT m.user, m.host FROM mysql.user m WHERE m.Grant_priv = 'Y' AND m.Create_user_priv = 'Y' AND m.user <> 'rdsadmin')"
      ;;
  esac

  local q_users_template="
SELECT JSON_OBJECT('count', cnt,
  'users', IFNULL((SELECT JSON_ARRAYAGG(JSON_OBJECT('user', user, 'host', $display_host))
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
  local dyn_privs="'BINLOG_ADMIN','REPLICATION_SLAVE_ADMIN','GROUP_REPLICATION_ADMIN',
                   'CONNECTION_ADMIN','SET_USER_ID','SYSTEM_VARIABLES_ADMIN','BACKUP_ADMIN',
                   'SET_ANY_DEFINER','ALLOW_NONEXISTENT_DEFINER','ROLE_ADMIN','SYSTEM_USER',
                   'ENCRYPTION_KEY_ADMIN','PERSIST_RO_VARIABLES_ADMIN','AUDIT_ADMIN',
                   'AUTHENTICATION_POLICY_ADMIN','SESSION_VARIABLES_ADMIN','VERSION_TOKEN_ADMIN',
                   'CLONE_ADMIN','INNODB_REDO_LOG_ENABLE','BINLOG_ENCRYPTION_ADMIN',
                   'AUDIT_ABORT_EXEMPT','FIREWALL_EXEMPT'"
  local dyn_holders="$role_closure
             SELECT USER, HOST FROM mysql.global_grants WHERE PRIV IN ($dyn_privs)
             UNION
             SELECT rc.u, rc.h FROM rc JOIN mysql.global_grants g ON g.USER = rc.ru AND g.HOST = rc.rh
             WHERE g.PRIV IN ($dyn_privs)"
  local s_dynamic="SELECT user, host FROM mysql.user
    WHERE (user, host) IN ($dyn_holders)
      AND $unlocked AND $user_filter"
  [ -z "${IGNORE_USERS_CSV:-}" ] && s_dynamic="$s_dynamic AND $rds_master_filter"
  local s_anon="SELECT user, host FROM mysql.user WHERE user = '' AND account_locked = 'N'"
  local s_wildcard
  s_wildcard="SELECT user, host FROM mysql.user
    WHERE host = '%' AND ($(_has_priv Super_priv) OR (user, host) IN ($dyn_holders))
      AND $cred_filter"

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

  local log_error_sql="(SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='log_error')"
  if [ "$REDACT" = 1 ]; then
    log_error_sql="REPLACE($log_error_sql, @@hostname, CONCAT('host-', LEFT(SHA2(@@hostname, 256), 12)))"
  fi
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
  'log_error',               $log_error_sql,
  'log_error_verbosity',     (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='log_error_verbosity'),
  'port',                    (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='port'),
  'skip_show_database',      (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='skip_show_database'),
  'sql_mode',                (SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME='sql_mode'));"

  local non_admin_filter="user NOT IN ('root','rdsadmin','rdsrepladmin','cloudsqladmin','mysql.sys','mysql.session','mysql.infoschema','mysql.pxc.sst.user') AND user <> '' AND account_locked = 'N' AND $rds_master_filter"
  [ -n "${IGNORE_USERS_CSV:-}" ] && non_admin_filter="$user_filter AND user <> '' AND account_locked = 'N'"
  local full_admin repl_other
  full_admin="($(_has_priv File_priv) AND $(_has_priv Process_priv) AND $(_has_priv Shutdown_priv)
    AND $(_has_priv Create_user_priv) AND $(_has_priv Grant_priv) AND $(_has_priv Repl_slave_priv)
    AND $(_has_priv Super_priv))"
  local na="$non_admin_filter AND NOT $full_admin"
  local other_cols="Select_priv Insert_priv Update_priv Delete_priv Create_priv Drop_priv Reload_priv
    Shutdown_priv Process_priv File_priv Grant_priv References_priv Index_priv Alter_priv Show_db_priv
    Super_priv Create_tmp_table_priv Lock_tables_priv Execute_priv Create_view_priv Show_view_priv
    Create_routine_priv Alter_routine_priv Create_user_priv Event_priv Trigger_priv
    Create_tablespace_priv Create_role_priv Drop_role_priv"
  _any_priv() {
    local c out=""
    for c in $other_cols; do out+="${out:+ OR }$1$c = 'Y'"; done
    printf '(%s)' "$out"
  }
  local any_dyn="$role_closure
      SELECT USER, HOST FROM mysql.global_grants
      UNION
      SELECT rc.u, rc.h FROM rc JOIN mysql.global_grants g ON g.USER = rc.ru AND g.HOST = rc.rh"
  repl_other="($(_any_priv '') OR (user, host) IN ($role_closure
      SELECT rc.u, rc.h FROM rc JOIN mysql.user r ON r.user = rc.ru AND r.host = rc.rh
      WHERE $(_any_priv r.)) OR (user, host) IN ($any_dyn))"
  local q_priv_audit
  q_priv_audit="
SELECT JSON_OBJECT(
  'non_admin_file_priv',         $(_priv_sel File_priv "$(_has_priv File_priv) AND $na"),
  'non_admin_process_priv',      $(_priv_sel Process_priv "$(_has_priv Process_priv) AND $na
                                    AND CONCAT(mu.user, '@', mu.host) <> CURRENT_USER()"),
  'non_admin_shutdown_priv',     $(_priv_sel Shutdown_priv "$(_has_priv Shutdown_priv) AND $na"),
  'non_admin_create_user_priv',  $(_priv_sel Create_user_priv "$(_has_priv Create_user_priv) AND $na"),
  'non_admin_grant_priv',        $(_priv_sel Grant_priv "$(_has_priv Grant_priv) AND $na"),
  'non_admin_repl_slave_priv',   $(_priv_sel Repl_slave_priv "$(_has_priv Repl_slave_priv) AND $na
                                    AND $repl_other"),
  'non_admin_super_priv',        $(_priv_sel Super_priv "$(_has_priv Super_priv) AND $na"),
  'non_admin_full_admin',        $(_priv_sel Super_priv "$full_admin AND $non_admin_filter"));"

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

  local -a checks=(
    users_with_password_equal_username:s_pwd_eq
    users_with_empty_password:s_empty_pwd
    users_with_native_password_plugin:s_native
    users_with_dynamic_admin_privs:s_dynamic
    anonymous_users:s_anon
    admins_with_wildcard_host:s_wildcard
    validate_password:q_validate_password
    ssl_enforcement:q_ssl_enforce
    risky_globals:q_risky_globals
    config_audit:q_config_audit
    priv_audit:q_priv_audit
    remote_users_ssl:q_remote_ssl
    password_policy:q_password_policy
    failed_login_protection:q_failed_login
    tls_config:q_tls_config
  )
  local spec key var sql val fields="" error
  SEC_AUDIT_TOTAL=0; SEC_AUDIT_FAILED=()
  for spec in "${checks[@]}"; do
    key="${spec%%:*}"; var="${spec#*:}"; sql="${!var}"
    if [ "$var" = s_pwd_eq ] && ! mysql_query "SELECT SHA1('')" >/dev/null 2>&1; then
      val="JSON_OBJECT('count', NULL, 'not_applicable', 'SHA1() unavailable or probe failed')"
    else
      case "$var" in s_*) sql="${q_users_template//\{SUBQUERY\}/$sql}" ;; esac
      val=$(sql_value_from_query "$sql" "$key") || return 1
      SEC_AUDIT_TOTAL=$((SEC_AUDIT_TOTAL + 1))
      case "$val" in
        "JSON_OBJECT('count', NULL, 'error', '"*)
          error="${val#"JSON_OBJECT('count', NULL, 'error', '"}"
          SEC_AUDIT_FAILED+=("${error%"')"}") ;;
      esac
    fi
    fields+="${fields:+,}'$key', $val"
  done
  local conn_host_sql host_sql
  _host_expressions

  mysql_session <<SQL > "$file"
SELECT JSON_OBJECT(
  'collection_timestamp', DATE_FORMAT(UTC_TIMESTAMP(6), '%Y-%m-%dT%H:%i:%s.%fZ'),
  'host',               $host_sql,
  'connection_host',    $conn_host_sql,
  'mysql_version',      @@version,
  'schema_version',     1,
  'security_checks', JSON_OBJECT($fields)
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
  _audit_identity
  {
    _panel_open "$C_RED"
    _panel_row "$C_RED" '  %s⚠ %s cannot run — missing grant%s' "$C_BOLD" "$what" "$C_RESET"
    _panel_row "$C_RED" ''
    _panel_row "$C_RED" '  Connected as: %s' "$current_user"
    _panel_row "$C_RED" '    • PROCESS — InnoDB metrics and engine status need it'
    _panel_row "$C_RED" ''
    _panel_row "$C_RED" '  Run this as a privileged user, then retry:'
    _panel_row "$C_RED" '    %sGRANT PROCESS ON *.* TO %s;%s' "$C_GREEN" "$grantee" "$C_RESET"
    _panel_close "$C_RED"
  } >&2
  return 1
}

_audit_identity() {
  current_user=$(mysql_query "SELECT CURRENT_USER();" 2>/dev/null | tr -d '\n\r' || true)
  [ -n "$current_user" ] || current_user="<user>@<host>"
  grantee="$current_user"
  case "$current_user" in
    *@*) grantee="'${current_user%@*}'@'${current_user##*@}'" ;;
  esac
}

_missing_grants_box() {
  local m g
  {
    _panel_open "$C_RED"
    _panel_row "$C_RED" '  %s⚠ %s cannot proceed — missing grants%s' "$C_BOLD" "$1" "$C_RESET"
    _panel_row "$C_RED" '  Connected as: %s%s%s' "$C_BOLD" "$current_user" "$C_RESET"
    _panel_row "$C_RED" ''
    for m in "${missing[@]}"; do
      _panel_row "$C_RED" '    • %s' "$m"
    done
    _panel_row "$C_RED" ''
    _panel_row "$C_RED" '  Run these GRANT statements as a privileged user, then retry:'
    _panel_row "$C_RED" ''
    for g in "${grants[@]}" ${2:+"$2"}; do
      _panel_row "$C_RED" '    %s%s%s' "$C_GREEN" "$g" "$C_RESET"
    done
    printf '%s┗%s┛%s\n\n' "$C_RED" "$RULE" "$C_RESET"
  } >&2
}

check_security_grants() {
  local current_user grantee
  _audit_identity

  local missing=()
  local grants=()

  local table
  for table in user global_grants role_edges component; do
    if ! mysql_query "SELECT 1 FROM mysql.$table LIMIT 1" >/dev/null 2>&1; then
      missing+=("mysql.$table could not be read")
      grants+=("GRANT SELECT ON mysql.$table TO $grantee;")
    fi
  done

  if [ ${#missing[@]} -eq 0 ]; then
    return 0
  fi

  _missing_grants_box "Security audit"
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
  out_dir=$(determine_output_dir) || return 1
  ts=$(timestamp)
  host_tag="${HOSTNAME_FILE:-mysql}"

  local f_status="$out_dir/mysql_global_status_${host_tag}_${ts}.json"
  local f_vars="$out_dir/mysql_global_variables_${host_tag}_${ts}.json"
  local f_checks="$out_dir/mysql_checks_${host_tag}_${ts}.json"
  local f_innodb_eng="$out_dir/mysql_innodb_engine_${host_tag}_${ts}.json"

  if [ -e "$f_status" ] || [ -e "$out_dir/mysql_collector_${host_tag}_${ts}.tar.gz" ]; then
    echo "Snapshot timestamp already in use. Retry in a second." >&2
    return 1
  fi

  printf '  %s[1/4]%s collecting global status...\n' "$C_DIM" "$C_RESET" >&2
  write_global_status_json "$f_status" || { rm -f "$f_status"; printf '%sglobal status failed%s\n' "$C_RED" "$C_RESET" >&2; return 1; }
  printf '  %s[2/4]%s collecting global variables...\n' "$C_DIM" "$C_RESET" >&2
  write_global_variables_json "$f_vars" || { rm -f "$f_status" "$f_vars"; printf '%sglobal variables failed%s\n' "$C_RED" "$C_RESET" >&2; return 1; }
  printf '  %s[3/4]%s collecting perf + version checks...\n' "$C_DIM" "$C_RESET" >&2
  write_checks_json "$f_checks" || { rm -f "$f_status" "$f_vars" "$f_checks"; printf '%schecks failed%s\n' "$C_RED" "$C_RESET" >&2; return 1; }
  printf '  %s[4/4]%s capturing InnoDB engine status...\n' "$C_DIM" "$C_RESET" >&2
  finalize_innodb_events "$out_dir" "$f_innodb_eng" || true

  if [ "${DEFER_BUNDLE:-0}" = "1" ]; then
    _drop_prior_audits "$out_dir" mysql_global_status "$f_status"
    _drop_prior_audits "$out_dir" mysql_global_variables "$f_vars"
    _drop_prior_audits "$out_dir" mysql_checks "$f_checks"
    [ ! -s "$f_innodb_eng" ] || _drop_prior_audits "$out_dir" mysql_innodb_engine "$f_innodb_eng"
    state_init "$out_dir" || return 1
    state_set "one_time_mode=single" "one_time_completed_at=$(now_iso)" "session_id=$ts" || return 1
    {
      printf '\n  %s✓ JSON files written to%s %s  (bundle created by [6] Finish)\n' "$C_GREEN" "$C_RESET" "$out_dir"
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
  local -a tar_inputs=("${f_status##*/}" "${f_vars##*/}" "${f_checks##*/}" manifest.json)
  [ ! -s "$f_innodb_eng" ] || tar_inputs+=("${f_innodb_eng##*/}")
  if _tar_atomic "$bundle" "$out_dir" "${tar_inputs[@]}"; then
    rm -f "$f_status" "$f_vars" "$f_checks" "$f_innodb_eng" "$f_manifest"

    local size size_bytes
    size="$(file_size_human "$bundle")"
    size_bytes=$(_file_bytes "$bundle")
    state_init "$out_dir"
    state_set \
      "one_time_mode=single" "one_time_completed_at=$(now_iso)" \
      "one_time_size_bytes=$size_bytes" \
      "last_bundle=$bundle"
    {
      printf '\n  %s✓ Bundle created%s\n' "$C_GREEN" "$C_RESET"
      printf '    %s%s%s   %s(%s)%s\n\n' "$C_BOLD" "$bundle" "$C_RESET" "$C_DIM" "${size:-?}" "$C_RESET"
    } >&2
    echo "$bundle"
    return 0
  fi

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
    print(int(float(d["Uptime"])))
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

  _pair_write_manifest "$out_dir" || return 1

  if [ ! -d "$out_dir/snap1" ] || [ ! -d "$out_dir/snap2" ]; then
    echo "_pair_build_bundle: missing snap1 or snap2 dir under $out_dir" >&2
    return 1
  fi
  local -a audits=()
  local af
  while IFS= read -r af; do
    [ -n "$af" ] && audits+=("$af")
  done < <(_loose_audit_files "$out_dir")
  if _tar_atomic "$bundle" "$out_dir" snap1 snap2 manifest.json ${audits[@]+"${audits[@]}"}; then
    rm -rf "$out_dir/snap1" "$out_dir/snap2"
    rm -f "$out_dir/manifest.json"
    for af in ${audits[@]+"${audits[@]}"}; do
      rm -f "$out_dir/$af"
    done
    echo "$bundle"
    return 0
  fi
  echo "_pair_build_bundle: tar failed" >&2
  return 1
}

_pair_after_snap2() {
  local out_dir="$1" elapsed="$2" snap2_uptime restart_flag=0 bundle size_bytes
  state_set "one_time_second_snap_at=$(now_iso)" || return 1
  snap2_uptime=$(_pair_extract_uptime "$out_dir/snap2")
  if [ -n "$snap2_uptime" ] && [ "$elapsed" -gt 0 ] && [ "$snap2_uptime" -lt "$elapsed" ]; then
    restart_flag=1
  fi
  state_set "one_time_pair_restart_warning=$restart_flag" || return 1
  bundle=$(_pair_build_bundle "$out_dir") || return 1
  size_bytes=$(_file_bytes "$bundle")
  state_set \
    "one_time_completed_at=$(now_iso)" \
    "one_time_size_bytes=$size_bytes" \
    "one_time_pair_pid=" \
    "one_time_pair_pidfile=" \
    "last_bundle=$bundle"
  rm -f "$out_dir/auth.cnf"
}

run_oneshot_pair_start() {
  local duration_sec="${1:-86400}"
  local out_dir ts host_tag
  out_dir=$(determine_output_dir) || return 1
  ts=$(timestamp)
  host_tag="${HOSTNAME_FILE:-mysql}"
  if [ ! -f "$CONN_DEFAULTS_FILE" ]; then
    echo 'Paired snapshots need an option file or a wizard connection.' >&2
    return 1
  fi
  if [ -e "$out_dir/snap2" ] || ! mkdir "$out_dir/snap1"; then
    echo 'A paired snapshot already exists. Finish or recover it before starting another.' >&2
    return 1
  fi
  printf '\n  %s[1/2]%s taking snap 1...\n' "$C_DIM" "$C_RESET" >&2
  if ! _take_pair_snapshot "$out_dir" 1; then
    printf '  %s✗ snap 1 failed%s\n' "$C_RED" "$C_RESET" >&2
    rm -rf "$out_dir/snap1"
    return 1
  fi

  local persistent_cnf="$out_dir/auth.cnf"
  if [ -e "$persistent_cnf" ] || [ -L "$persistent_cnf" ]; then
    echo 'An auth.cnf already exists. Resolve the saved pair before starting another.' >&2
    rm -rf "$out_dir/snap1"
    return 1
  fi
  if [ -n "${CONN_DEFAULTS_FILE:-}" ] && [ -f "$CONN_DEFAULTS_FILE" ]; then
    if ! (umask 077; set -C; cat "$CONN_DEFAULTS_FILE" > "$persistent_cnf"); then
      rm -f "$persistent_cnf"
      rm -rf "$out_dir/snap1"
      echo 'Could not save pair credentials. Snap 1 was removed.' >&2
      return 1
    fi
  else
    rm -rf "$out_dir/snap1"
    return 1
  fi

  if ! state_init "$out_dir" || ! state_set \
    "one_time_mode=pair" \
    "one_time_pair_duration_sec=${duration_sec}" \
    "one_time_first_snap_at=$(now_iso)" \
    "one_time_second_snap_at=" \
    "one_time_completed_at=" \
    "one_time_pair_restart_warning="; then
    rm -f "$persistent_cnf"
    rm -rf "$out_dir/snap1"
    echo 'Could not record the pair. Snap 1 was removed.' >&2
    return 1
  fi

  local pidfile="$out_dir/mysql_collector_pair_${host_tag}_${ts}.pid"
  local -a child_args=(
    --mode=pair-finalizer
    --defaults-file="$persistent_cnf"
    --output-dir="${OUTPUT_ROOT:-$out_dir}"
  )
  _child_overrides

  _detach_prefix
  PAIR_DURATION_SEC="$duration_sec" \
  PAIR_PIDFILE="$pidfile" \
    nohup ${DETACH_PREFIX[@]+"${DETACH_PREFIX[@]}"} bash "$SCRIPT_PATH" "${child_args[@]}" </dev/null \
      > "$out_dir/pair_finalizer.log" 2>&1 &
  local pid=$!
  disown 2>/dev/null || true
  state_set "one_time_pair_pid=$pid" "one_time_pair_pidfile=$pidfile" || true

  local attempt
  for ((attempt=0; attempt<300; attempt++)); do
    if [ -s "$pidfile" ] && [ "$(cat "$pidfile")" = "$pid" ]; then break; fi
    if ! kill -0 "$pid" 2>/dev/null; then
      rm -f "$persistent_cnf"
      state_set "one_time_pair_pid=" "one_time_pair_pidfile=" || true
      echo "Scheduler exited. See $out_dir/pair_finalizer.log" >&2
      return 1
    fi
    sleep .1
  done
  if [ "$attempt" -eq 300 ]; then
    echo "Scheduler startup pending (pid $pid). Check [4] before retrying." >&2
    return 1
  fi
  state_init "$out_dir" || return 1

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

  PAIR_CLEANUP_DIR="$out_dir"
  PAIR_CLEANUP_PIDFILE="$pidfile"
  trap '_pair_finalizer_cleanup' EXIT

  PAIR_TERM_REQUESTED=0
  trap 'PAIR_TERM_REQUESTED=1' TERM INT
  if [ -n "$pidfile" ]; then
    state_init "$out_dir" && state_set "one_time_pair_pid=$$" "one_time_pair_pidfile=$pidfile" || exit 1
    echo "$$" > "$pidfile" || exit 1
  fi
  local sleep_chunk=60
  [ "$duration_sec" -lt "$sleep_chunk" ] && sleep_chunk="$duration_sec"
  local start_epoch elapsed=0 _sleep_pid
  start_epoch=$(date +%s)
  while [ "$elapsed" -lt "$duration_sec" ] && [ "$PAIR_TERM_REQUESTED" -eq 0 ]; do
    [ "$((duration_sec - elapsed))" -ge "$sleep_chunk" ] || sleep_chunk=$((duration_sec - elapsed))
    sleep "$sleep_chunk" &
    _sleep_pid=$!
    if ! wait "$_sleep_pid"; then
      kill "$_sleep_pid" 2>/dev/null || true
      wait "$_sleep_pid" 2>/dev/null || true
    fi
    elapsed=$(( $(date +%s) - start_epoch ))
  done

  trap - TERM INT
  state_init "$out_dir"

  if ! _take_pair_snapshot "$out_dir" 2; then
    rm -f "$pidfile"
    state_set "one_time_pair_pid=" "one_time_pair_pidfile="
    exit 1
  fi
  _pair_after_snap2 "$out_dir" "$(( $(date +%s) - start_epoch ))" || exit 1
  rm -f "$pidfile"
  rm -f "$out_dir/pair_finalizer.log"
  exit 0
}

# shellcheck disable=SC2034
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
    local i=0
    while [ "$i" -lt 90 ] && kill -0 "$pid" 2>/dev/null; do sleep 1; i=$((i + 1)); done
    if kill -0 "$pid" 2>/dev/null; then
      printf '  %s⚠ bg finalizer did not exit within 90s — killing%s\n' \
        "$C_YELLOW" "$C_RESET" >&2
      collector_pid "$pid" && kill -KILL "$pid" 2>/dev/null || true
      [ -n "$pidfile" ] && rm -f "$pidfile"
      _state_lock "$STATE_FILE" || return 1
      if _state_load && [ "$STATE_ONE_TIME_PAIR_PID" = "$pid" ]; then
        rm -f "$out_dir/auth.cnf"
        STATE_ONE_TIME_PAIR_PID=""; STATE_ONE_TIME_PAIR_PIDFILE=""
        _state_flush 2>/dev/null || true
      fi
      _state_unlock "$STATE_FILE"
    fi
  else
    printf '  %s⚠ background scheduler not running — taking snap 2 inline%s\n' \
      "$C_YELLOW" "$C_RESET" >&2
    if ! _take_pair_snapshot "$out_dir" 2; then
      printf '  %s✗ snap 2 failed%s\n' "$C_RED" "$C_RESET" >&2
      return 1
    fi
    _pair_after_snap2 "$out_dir" "$(_iso_elapsed_sec "$(state_get one_time_first_snap_at)")" || return 1
  fi
  state_init "$out_dir" 2>/dev/null || true
  [ -n "$(state_get one_time_completed_at)" ] || return 1
  rm -f "$out_dir/pair_finalizer.log"
  return 0
}

launch_background_sampler() {
  local interval="$1" duration="$2"

  if [ -z "${OUTPUT_DIR:-}" ]; then
    printf '\n  %s✗%s no active source — pick %s[5]%s Targets to set up a target\n' \
      "$C_RED" "$C_RESET" "$C_BOLD" "$C_RESET" >&2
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
  chmod 700 "$child_cred_dir" || { rmdir "$child_cred_dir"; return 1; }
  echo "$$" > "$child_cred_dir/owner.pid" || { rm -rf "$child_cred_dir"; return 1; }
  child_cnf="$child_cred_dir/.my.cnf"
  if ! cp "$CONN_DEFAULTS_FILE" "$child_cnf" || ! chmod 600 "$child_cnf"; then
    rm -rf "$child_cred_dir"; return 1
  fi

  local -a child_args=(
    --mode=timeseries
    --defaults-file="$child_cnf"
    --output-dir="${OUTPUT_ROOT:-$OUTPUT_DIR}"
    --interval="$interval"
    --cleanup-self-cred
  )
  _child_overrides
  [ -n "$duration" ] && child_args+=(--duration="$duration")

  _detach_prefix
  nohup ${DETACH_PREFIX[@]+"${DETACH_PREFIX[@]}"} bash "$SCRIPT_PATH" "${child_args[@]}" </dev/null >/dev/null 2>&1 &
  local pid=$!
  disown 2>/dev/null || true
  echo "$pid" > "$child_cred_dir/owner.pid"

  local waited=0 found=0 pf
  while [ "$waited" -lt 30 ]; do
    for pf in "$OUTPUT_DIR"/mysql_collector_time_series_*.pid; do
      [ -f "$pf" ] || continue
      [ "$(cat "$pf" 2>/dev/null)" = "$pid" ] || continue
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
    printf '  %s[1] shows live samples, [6] ends the collector and builds the bundle%s\n' "$C_DIM" "$C_RESET" >&2
    return 0
  fi
  if kill -0 "$pid" 2>/dev/null; then
    printf '  Startup still pending after 30s. Check [4] before retrying (pid %s).\n' "$pid" >&2
    return 1
  fi
  rm -rf "$child_cred_dir"
  printf '\n  %s✗ background sampler exited during setup%s\n' "$C_RED" "$C_RESET" >&2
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
      [[ $line =~ \"ts\"[[:space:]]*:[[:space:]]*\"([^\"]+)\" ]] && ts="${BASH_REMATCH[1]}"
      [[ $line =~ \"uptime\"[[:space:]]*:[[:space:]]*([0-9]+) ]] && up="${BASH_REMATCH[1]}"
      [[ $line =~ \"Questions\"[[:space:]]*:[[:space:]]*\"([0-9]+)\" ]] && q="${BASH_REMATCH[1]}"
      [[ $line =~ \"Threads_running\"[[:space:]]*:[[:space:]]*\"([0-9]+)\" ]] && tr="${BASH_REMATCH[1]}"
      [[ $line =~ \"Threads_connected\"[[:space:]]*:[[:space:]]*\"([0-9]+)\" ]] && tc="${BASH_REMATCH[1]}"
      [[ $line =~ \"Innodb_buffer_pool_read_requests\"[[:space:]]*:[[:space:]]*\"([0-9]+)\" ]] && rr="${BASH_REMATCH[1]}"
      [[ $line =~ \"Innodb_buffer_pool_reads\"[[:space:]]*:[[:space:]]*\"([0-9]+)\" ]] && rd="${BASH_REMATCH[1]}"
      [[ $line =~ \"deadlocks\"[[:space:]]*:[[:space:]]*([0-9]+) ]] && dl="${BASH_REMATCH[1]}"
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

_session_json_names() {
  local dir="$1" f
  for f in "$dir"/mysql_{global_status,global_variables,checks,security,schema,top_queries,innodb_engine}_*.json; do
    [ -f "$f" ] || continue
    case "${f##*/}" in *time_series*) continue ;; esac
    printf '%s\n' "${f##*/}"
  done
  return 0
}

_has_session_json() { [ -n "$(_session_json_names "$1")" ]; }

_source_has_finalize_work() {
  local dir="$1"
  [ -d "$dir" ] || return 1
  local p pid_val
  for p in "$dir"/mysql_collector_time_series_*.pid "$dir"/mysql_collector_pair_*.pid; do
    [ -f "$p" ] || continue
    pid_val=$(cat "$p" 2>/dev/null || true)
    [ -n "$pid_val" ] && collector_pid "$pid_val" && return 0
  done
  _has_session_json "$dir" && return 0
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
  while IFS= read -r d; do
    [ -f "$d/.collector_state.json" ] || continue
    _source_has_finalize_work "$d" && subs+=("$d")
  done < <(_session_dirs)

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

_recover_ts_manifest() (
  local dir="$1" suffix="$2"
  INTERVAL_RAW=""; DURATION_RAW=""; HOSTNAME_S=""; HOSTNAME_FILE="unknown"
  if load_state_file "$dir/mysql_collector_time_series_$suffix.state"; then
    INTERVAL_RAW="$ST_INTERVAL_SEC"; DURATION_RAW="$ST_DURATION_SEC"
    HOSTNAME_S="$ST_SERVER_HOST"
  fi
  MC_RECOVERY=1 write_manifest_json "$dir/manifest.json" timeseries
)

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
    [ -n "$pid" ] && collector_pid "$pid" && continue
    case "$nd" in
      *.gz) ;;
      *)
        if ! gzip -f "$nd"; then FINALIZE_LAST_PENDING="$dir"; continue; fi
        nd="$nd.gz" ;;
    esac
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
    if _recover_ts_manifest "$dir" "$suffix" 2>/dev/null && [ -s "$dir/manifest.json" ]; then
      files+=("manifest.json")
    else
      rm -f "$dir/manifest.json"
      printf '\n  %s✗ manifest.json could not be written%s — samples kept in %s for the next run\n\n' \
        "$C_RED" "$C_RESET" "$dir" >&2
      FINALIZE_LAST_PENDING="$dir"
      continue
    fi
    bundle="$dir/mysql_collector_time_series_${suffix}.tar.gz"
    if _tar_atomic "$bundle" "$dir" "${files[@]}"; then
      for f in "${files[@]}"; do rm -f "$dir/$f"; done
      rm -f "$pf" "$dir/mysql_collector_time_series_${suffix}.state"
      state_init "$dir" 2>/dev/null || true
      state_set "ts_completed_at=$(now_iso)" "last_bundle=$bundle"
      printf '\n  %s✓ bundled samples left by a stopped sampler%s  %s\n' \
        "$C_GREEN" "$C_RESET" "$(basename "$bundle")" >&2
      rc=0
    else
      printf '\n  %s✗ samples left by a stopped sampler could not be bundled%s — kept in %s\n\n' \
        "$C_RED" "$C_RESET" "$dir" >&2
      FINALIZE_LAST_PENDING="$dir"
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
  local HOSTNAME_S="$HOSTNAME_S" HOSTNAME_FILE="$HOSTNAME_FILE" REDACT="$REDACT"
  if [ "$dir" != "${OUTPUT_DIR:-}" ]; then
    state_init "$dir" || return 1
    HOSTNAME_S=""; HOSTNAME_FILE="${STATE_HOST_USED:-${dir##*/}}"
    REDACT="${STATE_REDACT:-0}"
  fi
  local emit_summary="${EMIT_FINALIZE_SUMMARY:-1}"
  FINALIZE_LAST_PENDING=""
  FINALIZE_LAST_SHIP=()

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
    _stop_sampler "$live_pid"
    had_work=1
  fi

  _package_dead_ts_samples "$dir" && had_work=1
  if [ -n "$FINALIZE_LAST_PENDING" ]; then
    [ "$emit_summary" != 1 ] || _print_not_finished "$dir"
    return 0
  fi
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
  if [ -n "$final_bundle" ]; then
    had_work=1
    if [ -n "$session_bundle" ] && [ -n "$ts_bundle" ]; then
      state_init "$dir" && state_set "last_bundle=$final_bundle" || echo 'Could not save merged bundle path.' >&2
    fi
  fi

  if [ -n "$final_bundle" ] && [ -f "$final_bundle" ]; then
    FINALIZE_LAST_SHIP+=("$final_bundle")
  else
    [ -n "$session_bundle" ] && [ -f "$session_bundle" ] && FINALIZE_LAST_SHIP+=("$session_bundle")
    [ -n "$ts_bundle" ]      && [ -f "$ts_bundle" ]      && FINALIZE_LAST_SHIP+=("$ts_bundle")
  fi

  if [ "$emit_summary" = "1" ]; then
    if [ "$had_work" = "1" ] || [ -n "$final_bundle" ]; then
      [ -n "${FINALIZE_LAST_PENDING:-}" ] || printf '\n  %s✓ Collector ended.%s\n' "$C_GREEN" "$C_RESET" >&2
      _print_ship ${FINALIZE_LAST_SHIP[@]+"${FINALIZE_LAST_SHIP[@]}"}
    elif [ "$quiet" != "quiet" ] && [ -z "${FINALIZE_LAST_PENDING:-}" ]; then
      local _last_bundle=""
      _last_bundle="$(state_get last_bundle 2>/dev/null || true)"
      if [ -z "$_last_bundle" ] || [ ! -f "$_last_bundle" ]; then
        for _last_bundle in "$dir"/mysql_collector_*.tar.gz; do :; done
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
    [ -z "${FINALIZE_LAST_PENDING:-}" ] || { _print_not_finished "$FINALIZE_LAST_PENDING"; echo >&2; }
  fi
  _note_unfinished_pair "$dir"
}

_print_ship() {
  local b
  for b in "$@"; do
    _print_bundle_summary "$b"
    printf 'Upload this bundle for analysis: %s\n' "$b"
  done
  echo >&2
}

_print_not_finished() {
  printf '\n  %s✗ Not finished:%s collected files in %s are not in a bundle yet (the bundle could not be completed).\n    They are kept; pick [6] again once the cause is fixed.\n' \
    "$C_RED" "$C_RESET" "$1" >&2
}

_note_unfinished_pair() {
  local dir="$1" p pid_val
  [ -d "$dir/snap1" ] || return 0
  for p in "$dir"/mysql_collector_pair_*.pid; do
    [ -f "$p" ] || continue
    pid_val=$(cat "$p" 2>/dev/null || true)
    [ -n "$pid_val" ] && collector_pid "$pid_val" && return 0
  done
  printf '\n  %s! Paired check not finished:%s %s has no pair bundle yet.\n    Switch to that target ([5]) and pick [2] to finish it.\n' \
    "$C_YELLOW" "$C_RESET" "$dir" >&2
}

_sample_summary() {
  case "$2" in
    *.gz) tar -xzOf "$1" "$2" | gzip -cd ;;
    *)    tar -xzOf "$1" "$2" ;;
  esac | LC_ALL=C awk '
    match($0, /"uptime":[0-9]+/) {
      u=substr($0,RSTART+9,RLENGTH-9)+0
      if (n==0) first=u
      if (n && u<last) restarted=1
      last=u; n++; next
    }
    {bad++}
    END {printf "%d %d %d %d\n",n,bad,first,(restarted ? first : last)}'
}

_print_bundle_summary() {
  local b="$1" list items="" nd samples first last bad stats span=""
  [ -f "$b" ] || return 0
  list="$(tar -tzf "$b" 2>/dev/null)" || return 0
  if grep -q '^snap2/' <<< "$list"; then
    items="paired snapshot ✓"
  elif grep -Eq '^mysql_global_status_[^/]*\.json$' <<< "$list"; then
    items="one-time snapshot ✓"
  else
    items="one-time snapshot ✗"
  fi
  if grep -q 'mysql_security_' <<< "$list"; then items="$items · security audit ✓"; else items="$items · security audit ✗"; fi
  if grep -q 'mysql_schema_' <<< "$list"; then items="$items · schema audit ✓"; else items="$items · schema audit ✗"; fi
  nd="$(printf '%s\n' "$list" | { grep -E 'time_series.*\.ndjson(\.gz)?$' || true; } | head -1)"
  if [ -n "$nd" ]; then
    if stats=$(_sample_summary "$b" "$nd" 2>/dev/null); then
      read -r samples bad first last <<< "$stats"
      [ "$last" -le "$first" ] || span=" over $(_fmt_seconds_short $((last - first)))"
      items="$items · time series: $samples samples$span"
      [ "$bad" -eq 0 ] || items="$items, errors: $bad"
    else
      items="$items · unreadable time series"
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
    _panel_open "$C_YELLOW"
    _panel_row "$C_YELLOW" '  %sFinish and bundle%s — %d sources detected' "$C_BOLD" "$C_RESET" "$n"
    _panel_row "$C_YELLOW" ''
    local i=1 d name state_sec state_one pid_path samp_state
    for d in "${subs[@]}"; do
      name="$(basename "$d")"
      state_sec="?"; state_one="?"
      [ -f "$d/.collector_state.json" ] && {
        state_sec=$(grep -q "null" < <(grep -E '"security_completed_at"' "$d/.collector_state.json" 2>/dev/null) && echo "○" || echo "●")
        state_one=$(grep -q "null" < <(grep -E '"one_time_completed_at"' "$d/.collector_state.json" 2>/dev/null) && echo "○" || echo "●")
      }
      samp_state="—"
      for pid_path in "$d"/mysql_collector_time_series_*.pid; do
        [ -f "$pid_path" ] || continue
        local pid_val
        pid_val=$(cat "$pid_path" 2>/dev/null || true)
        if [ -n "$pid_val" ] && collector_pid "$pid_val"; then
          samp_state="${C_GREEN}sampler running${C_RESET}"
        fi
      done
      _panel_row "$C_YELLOW" '  [%d] %s%s%s   perf %s · sec %s · %s' "$i" "$C_BOLD" "$name" "$C_RESET" "$state_one" "$state_sec" "$samp_state"
      i=$((i + 1))
    done
    _panel_row "$C_YELLOW" ''
    _panel_row "$C_YELLOW" '  Pick which to stop:'
    _panel_row "$C_YELLOW" '    a single number (e.g. 1) — that source only'
    _panel_row "$C_YELLOW" '    %sa%s — stop all sources at once' "$C_BOLD" "$C_RESET"
    _panel_row "$C_YELLOW" '    %sc%s — cancel' "$C_BOLD" "$C_RESET"
    _panel_close "$C_YELLOW"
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
      if grep -Eq '^[0-9]+$' <<< "$pick" \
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
    all_bundles+=(${FINALIZE_LAST_SHIP[@]+"${FINALIZE_LAST_SHIP[@]}"})
  done

  if [ "${#all_bundles[@]}" -gt 0 ]; then
    [ "${#pending[@]}" -gt 0 ] || printf '\n  %s✓ Collector ended.%s\n' "$C_GREEN" "$C_RESET" >&2
    _print_ship "${all_bundles[@]}"
  elif [ "${#pending[@]}" -eq 0 ]; then
    printf '\n  %s(nothing to finalize)%s\n' "$C_DIM" "$C_RESET" >&2
  fi
  local pd
  for pd in ${pending[@]+"${pending[@]}"}; do _print_not_finished "$pd"; done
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
  if [ ! -s "$tmp_ts/manifest.json" ] || ! mv -f "$tmp_ts/manifest.json" "$tmp/manifest_timeseries.json"; then
    rm -rf "$tmp" "$tmp_ts"; return 0
  fi
  local tf
  for tf in "$tmp_ts"/*; do
    [ -f "$tf" ] || continue
    if ! mv -f "$tf" "$tmp/"; then rm -rf "$tmp" "$tmp_ts"; return 0; fi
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
  if _tar_atomic "$unified" "$tmp" "${all[@]}"; then
    rm -f "$ts_bundle"
    rm -rf "$tmp"
    echo "$unified"
    return 0
  fi

  rm -rf "$tmp"
  return 0
}

bundle_session_artifacts() {
  local dir="$1"
  [ -d "$dir" ] || return 0

  _has_session_json "$dir" || return 0
  local f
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
      case "${_prior_innodb##*/}" in *time_series*) continue ;; esac
      _kept_innodb=1
    done
  fi
  if [ -z "$_kept_innodb" ]; then
    for _prior_innodb in "$dir"/mysql_innodb_engine_*.json; do
      [ -f "$_prior_innodb" ] || continue
      case "${_prior_innodb##*/}" in *time_series*) continue ;; esac
      rm -f "$_prior_innodb"
    done
    local _prev_bundle="$dir/mysql_collector_${_host_tag}_${_session_id}.tar.gz" _prev_innodb=0
    [ -f "$_prev_bundle" ] \
      && _prev_innodb=$(tar -tzf "$_prev_bundle" 2>/dev/null | grep -v time_series | grep -c '^mysql_innodb_engine_' || true)
    if [ -f "$dir/.innodb_events_work.ndjson" ] || [ "${_prev_innodb:-0}" = 0 ]; then
      finalize_innodb_events "$dir" "$dir/mysql_innodb_engine_${_host_tag}_${_session_id}.json" 2>/dev/null || true
    fi
  fi
  if ! write_manifest_json "$dir/manifest.json" "oneshot" 2>/dev/null; then
    rm -f "$dir/manifest.json"
    printf '\n  %s✗ manifest.json could not be written%s — bundle not written, loose files kept in %s\n\n' \
      "$C_RED" "$C_RESET" "$dir" >&2
    return 3
  fi

  local -a files=(manifest.json)
  local base
  while IFS= read -r base; do files+=("$base"); done < <(_session_json_names "$dir")

  local bundle="$dir/mysql_collector_${_host_tag}_${_session_id}.tar.gz"

  local stage
  if ! stage="$(mktemp -d "${dir}/_session.XXXXXX")"; then
    printf '\n  %s✗ the bundle could not be written%s — loose files kept in %s\n\n' \
      "$C_RED" "$C_RESET" "$dir" >&2
    return 3
  fi
  if [ -f "$bundle" ] && ! tar -xzf "$bundle" -C "$stage"; then
    echo 'Cannot read existing bundle. Keeping both the archive and the new files.' >&2
    rm -rf "$stage"; return 3
  fi
  local -a copied=()
  local _kind _old
  for base in "${files[@]}"; do
    if ! { cp -p "$dir/$base" "$stage/.$base.tmp" 2>/dev/null \
           && mv -f "$stage/.$base.tmp" "$stage/$base" 2>/dev/null; }; then
      rm -f "$stage/.$base.tmp"
      continue
    fi
    copied+=("$base")
    for _kind in mysql_global_status_ mysql_global_variables_ mysql_checks_ \
                 mysql_innodb_engine_ mysql_security_ mysql_schema_ mysql_top_queries_; do
      case "$base" in "$_kind"*) ;; *) continue ;; esac
      for _old in "$stage/$_kind"*.json; do
        [ -f "$_old" ] || continue
        case "${_old##*/}" in "$base"|*time_series*) continue ;; esac
        rm -f "$_old"
      done
    done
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

  if _tar_atomic "$bundle" "$stage" "${staged[@]}"; then
    rm -rf "$stage"
    for base in ${copied[@]+"${copied[@]}"}; do rm -f "$dir/$base"; done
    state_set "last_bundle=$bundle" || echo "Cannot save last_bundle: $bundle" >&2
    if [ "${#copied[@]}" -lt "${#files[@]}" ]; then
      printf '\n  %s✗ some files could not be added to the bundle%s — kept loose in %s\n\n' \
        "$C_RED" "$C_RESET" "$dir" >&2
      return 3
    fi
    echo "$bundle"
    return 0
  fi
  rm -rf "$stage"
  printf '\n  %s✗ the bundle could not be written%s — loose files kept in %s\n\n' \
    "$C_RED" "$C_RESET" "$dir" >&2
  return 3
}

TS_OUTPUT_DIR=""
TS_TIMESTAMP=""
TS_NDJSON_PATH=""
TS_PIDFILE=""
TS_STATEFILE=""
TS_FINALIZED=0
TS_STOP=0
TS_FILES_FOR_TAR=()
TS_SETUP_FAILED=0

_loose_audit_files() {
  local dir="$1" f
  for f in "$dir"/mysql_security_*.json "$dir"/mysql_schema_*.json \
           "$dir"/mysql_top_queries_*.json; do
    [ -s "$f" ] || continue
    case "${f##*/}" in *time_series*) continue ;; esac
    [ "$(tail -c 64 "$f" | tr -d '[:space:]' | tail -c 1)" = "}" ] || continue
    basename "$f"
  done
}

ts_finalize() {
  [ "$TS_FINALIZED" -eq 1 ] && return 0
  TS_FINALIZED=1
  TS_STOP=1

  local rc=0
  if [ "${TS_SETUP_FAILED:-0}" = 1 ]; then
    rm -f "$TS_NDJSON_PATH"
    rc=1
  else
    _ts_package || rc=$?
  fi
  if [ "$rc" -ne 0 ] && { [ -f "$TS_NDJSON_PATH" ] || [ -f "$TS_NDJSON_PATH.gz" ]; }; then
    TS_STATEFILE=""
  fi
  _ts_release
  return "$rc"
}

_ts_package() {
  if [ ! -f "$TS_NDJSON_PATH" ] || ! gzip -f "$TS_NDJSON_PATH"; then
    echo 'Cannot compress samples. The loose files are retained.' >&2
    return 1
  fi
  TS_FILES_FOR_TAR+=("${TS_NDJSON_PATH##*/}.gz")

  if [ -n "$TS_OUTPUT_DIR" ] && [ -n "$TS_TIMESTAMP" ]; then
    local _top_path="$TS_OUTPUT_DIR/mysql_top_queries_time_series_${TS_HOST_TAG:-mysql}_${TS_TIMESTAMP}.json"
    if [ ! -f "$TS_OUTPUT_DIR/.mc_abort" ] \
       && { write_top_queries_json "$_top_path" 2>/dev/null; [ $? -ne 1 ]; } && [ -f "$_top_path" ]; then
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

  local bundle="$TS_OUTPUT_DIR/mysql_collector_time_series_${TS_HOST_TAG:-mysql}_${TS_TIMESTAMP}.tar.gz"
  if ! write_manifest_json "$TS_OUTPUT_DIR/manifest.json" timeseries || [ ! -s "$TS_OUTPUT_DIR/manifest.json" ]; then
    echo 'Cannot write manifest.json. The loose files are retained.' >&2
    return 1
  fi
  TS_FILES_FOR_TAR+=("manifest.json")
  if ! _tar_atomic "$bundle" "$TS_OUTPUT_DIR" "${TS_FILES_FOR_TAR[@]}"; then
    echo 'Time-series bundle creation failed. The loose files are retained.' >&2
    return 1
  fi
  local f
  for f in "${TS_FILES_FOR_TAR[@]}"; do rm -f "$TS_OUTPUT_DIR/$f"; done
  state_init "$TS_OUTPUT_DIR" && state_set "ts_completed_at=$(now_iso)" "last_bundle=$bundle" || {
    echo "Bundle saved at $bundle, but its state could not be updated." >&2
    return 1
  }
  printf '\n  %s✓ Bundle created%s\n    %s (%s)\n\n' \
    "$C_GREEN" "$C_RESET" "$bundle" "$(file_size_human "$bundle")" >&2
}

_ts_release() {
  release_pidfile "$TS_PIDFILE"
  [ -z "$TS_STATEFILE" ] || rm -f "$TS_STATEFILE"
  _cleanup_child_cred
}

_cleanup_child_cred() {
  if [ "$CLEANUP_SELF_CRED" = "1" ] && [ -n "${CONN_DEFAULTS_FILE:-}" ]; then
    local cnf_dir
    cnf_dir="$(dirname "$CONN_DEFAULTS_FILE")"
    if [ -d "$cnf_dir" ] && [[ "$cnf_dir" == */mysql_collector_child.* ]]; then
      rm -rf "$cnf_dir"
    fi
  fi
  return 0
}

ts_handle_signal() {
  TS_STOP=1
  echo "" >&2
  echo "mysql_collector: signal received, finalizing..." >&2
}

now_iso() {
  local stamp="${EPOCHREALTIME:-}" s us
  if [[ "$stamp" =~ ^[0-9]+\.[0-9]+$ ]]; then
    s="${stamp%.*}"; us="${stamp#*.}"
    date -u -d "@$s" "+%Y-%m-%dT%H:%M:%S.${us:0:3}Z" 2>/dev/null \
      || date -u -r "$s" "+%Y-%m-%dT%H:%M:%S.${us:0:3}Z" 2>/dev/null \
      || date -u "+%Y-%m-%dT%H:%M:%S.000Z"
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
  epoch=$(date -d "${base}Z" "+%s" 2>/dev/null) || true
  [ -z "$epoch" ] && epoch=$(date -j -u -f "%Y-%m-%dT%H:%M:%S" "$base" "+%s" 2>/dev/null) || true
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
  epoch=$(date -d "${base}Z" "+%s" 2>/dev/null) || true
  [ -z "$epoch" ] && epoch=$(date -j -u -f "%Y-%m-%dT%H:%M:%S" "$base" "+%s" 2>/dev/null) || true
  case "$epoch" in
    ''|*[!0-9]*) echo 0; return 0 ;;
  esac
  echo $(( $(date +%s) - epoch ))
}

_sample_error() {
  printf '{"ts":"%s","error":"%s"}\n' "$2" "$3" >> "$1" || return 2
  return 1
}

_replica_status_rows() {
  local stmt="SHOW REPLICA STATUS" rs
  version_lt "$SERVER_VERSION" "8.0.22" && stmt="SHOW SLAVE STATUS"
  rs=$(query_timeout=10 mysql_session --column-names -e "${stmt}\\G" 2>/dev/null) || return 1
  printf '%s\n' "$rs" | awk '
    function flush() { if (row) printf "%s\t%s\t=%s\n", lag, ((io == "Yes" && sql == "Yes") ? "true" : "false"), name }
    /^\*+ [0-9]+\. row \*+$/ { flush(); row = 1; name = ""; lag = "null"; io = ""; sql = ""; next }
    /^ *(Channel_Name|Connection_name):/ { sub(/^ *[A-Za-z_]+: ?/, ""); name = $0; next }
    /^ *(Replica|Slave)_IO_Running:/ { io = $2; next }
    /^ *(Replica|Slave)_SQL_Running:/ { sql = $2; next }
    /^ *Seconds_Behind_(Source|Master):/ { lag = ($2 ~ /^[0-9]+$/) ? $2 : "null"; next }
    END { flush() }'
}

_json_ctl_escape() {
  local s="$1" out="" c i
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      $'\t') out+='\t' ;;
      $'\r') out+='\r' ;;
      $'\n') out+='\n' ;;
      $'\b') out+='\b' ;;
      $'\f') out+='\f' ;;
      [[:cntrl:]]) printf -v c '\\u%04x' "'$c"; out+="$c" ;;
      *) out+="$c" ;;
    esac
  done
  printf '%s' "$out"
}

_replica_json() {
  local rows row rest name lag run out="" sep=""
  rows=$(_replica_status_rows) || return 1
  [ -n "$rows" ] || return 1
  while IFS= read -r row; do
    lag="${row%%$'\t'*}"; rest="${row#*$'\t'}"
    run="${rest%%$'\t'*}"; name="${rest#*$'\t'}"; name="${name#=}"
    if [ "$REDACT" = "1" ] && [ -n "$name" ]; then
      name=$(redact_host "$name"); name="ch-${name#host-}"
    fi
    name="${name//\\/\\\\}"; name="${name//\"/\\\"}"
    [[ "$name" != *[[:cntrl:]]* ]] || name=$(_json_ctl_escape "$name")
    out+="$sep{\"name\":\"$name\",\"lag\":$lag,\"running\":$run}"; sep=","
  done <<< "$rows"
  printf '[%s]' "$out"
}

TS_REPLICA=0
TS_LAST_UPTIME=0
SAMPLE_QUERY_TIMEOUT_SEC=10
write_ndjson_sample() {
  local file="$1" ts status_json innodb_json uptime restart=false rc=0 msg
  local sample_deadline=$((SECONDS + SAMPLE_QUERY_TIMEOUT_SEC))
  local uptime_re='"Uptime"[[:space:]]*:[[:space:]]*"?([0-9]+)"?[[:space:]]*[,}]'
  ts=$(now_iso)
  status_json=$(_status_json 1 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ]; then
    msg="status collection failed (exit $rc)"
    [ "$rc" != 124 ] || msg="sample timed out after ${SAMPLE_QUERY_TIMEOUT_SEC}s"
    _sample_error "$file" "$ts" "$msg"; return $?
  fi
  if [[ "$status_json" == *$'\n'* || ! "$status_json" =~ $uptime_re ]]; then
    _sample_error "$file" "$ts" "empty status or invalid Uptime"; return $?
  fi
  uptime="${BASH_REMATCH[1]}"
  uptime="${uptime#"${uptime%%[!0]*}"}"; uptime="${uptime:-0}"
  if [ "$TS_LAST_UPTIME" -gt 0 ] && [ "$uptime" -lt "$TS_LAST_UPTIME" ]; then restart=true; fi

  innodb_json=$(mysql_query "SELECT $INNODB_SNAPSHOT_SQL;" 2>/dev/null) || innodb_json=null
  [[ "$innodb_json" == \{*\} && "$innodb_json" != *$'\n'* ]] || innodb_json=null
  local replica_part="" replica_json
  if [ "$TS_REPLICA" = 1 ] && replica_json=$(_replica_json 2>/dev/null); then
    replica_part=",\"replica\":$replica_json"
  fi
  printf '{"ts":"%s","uptime":%s,"restart_detected":%s,"status":%s,"innodb":%s%s}\n' \
    "$ts" "$uptime" "$restart" "$status_json" "$innodb_json" "$replica_part" >> "$file" || return 2
  TS_LAST_UPTIME="$uptime"
  _capture_innodb_events "${TS_OUTPUT_DIR:-}" >/dev/null 2>&1 || true
}

run_timeseries_mode() {
  local interval_sec duration_sec
  interval_sec=$(parse_interval "${INTERVAL_RAW:-$DEFAULT_INTERVAL}") || return 1
  duration_sec=$(parse_duration "${DURATION_RAW:-}") || return 1

  if [ -n "${MC_SAMPLE_QUERY_TIMEOUT_SEC:-}" ]; then
    [[ "$MC_SAMPLE_QUERY_TIMEOUT_SEC" =~ ^[1-9][0-9]{0,5}$ ]] || {
      echo 'Invalid MC_SAMPLE_QUERY_TIMEOUT_SEC' >&2; return 1
    }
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
  if [ -e "$TS_NDJSON_PATH" ] || [ -e "$TS_NDJSON_PATH.gz" ] || [ -e "${TS_PIDFILE%.pid}.tar.gz" ]; then
    echo 'Time-series timestamp already used. Retry in a second.' >&2
    return 1
  fi
  acquire_pidfile "$TS_PIDFILE" || return 1
  TS_SETUP_FAILED=1
  trap 'ts_finalize || true' EXIT
  trap 'ts_handle_signal' INT TERM HUP
  rm -f "$TS_OUTPUT_DIR/.mc_abort" || return 1
  write_state_file "$TS_STATEFILE" || return 1

  printf '  %s[setup 1/2]%s collecting global variables...\n' "$C_DIM" "$C_RESET" >&2
  write_global_variables_json "$f_vars" || { rm -f "$f_vars"; TS_SETUP_FAILED=1; return 1; }
  printf '  %s[setup 2/2]%s collecting perf + version checks...\n' "$C_DIM" "$C_RESET" >&2
  write_checks_json "$f_checks" || { rm -f "$f_vars" "$f_checks"; TS_SETUP_FAILED=1; return 1; }

  TS_FILES_FOR_TAR=("$(basename "$f_vars")" "$(basename "$f_checks")")

  : > "$TS_NDJSON_PATH" || return 1
  TS_SETUP_FAILED=0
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
  local replica_rows
  TS_REPLICA=0
  if replica_rows=$(_replica_status_rows 2>/dev/null); then
    if [ -n "$replica_rows" ]; then
      TS_REPLICA=1
      printf '  %s•%s replica: sampling replication lag (%d channel(s))\n' \
        "$C_DIM" "$C_RESET" "$(printf '%s\n' "$replica_rows" | grep -c .)" >&2
    fi
  else
    printf '  %s•%s replication lag not sampled: SHOW REPLICA STATUS needs REPLICATION CLIENT\n' \
      "$C_DIM" "$C_RESET" >&2
  fi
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
      local sample_rc=$?
      if [ "$sample_rc" -eq 2 ]; then
        echo 'Cannot append a sample. Check available space and permissions.' >&2
        return 1
      fi
      consecutive_failures=$((consecutive_failures + 1))
      printf '  %s!%s sample %d failed (%d/%d consecutive errors)\n' \
        "$C_YELLOW" "$C_RESET" "$((samples_taken + 1))" "$consecutive_failures" "$SAMPLE_FAIL_LIMIT" >&2
      if [ "$consecutive_failures" -ge "$SAMPLE_FAIL_LIMIT" ]; then
        printf '  %s✗ aborting after %d consecutive sample failures%s\n' "$C_RED" "$consecutive_failures" "$C_RESET" >&2
        return 1
      fi
    fi
    local sample_took=$((SECONDS - sample_started_at))

    local now missed wake sleeper
    now=$(date +%s)
    if [ "$now" -ge "$next_at" ]; then
      missed=$(( (now - next_at) / interval_sec + 1 ))
      next_at=$((next_at + missed * interval_sec))
      slots_skipped=$((slots_skipped + missed))
      printf '  Sample took %ds. Skipping %d slot(s).\n' "$sample_took" "$missed" >&2
    fi
    wake=$next_at
    if [ "$end_at" -gt 0 ] && [ "$end_at" -lt "$wake" ]; then wake=$end_at; fi
    while [ "$wake" -gt "$now" ] && [ "$TS_STOP" -eq 0 ]; do
      sleep "$((wake - now))" &
      sleeper=$!
      if ! wait "$sleeper"; then
        kill "$sleeper" 2>/dev/null || true
        wait "$sleeper" 2>/dev/null || true
      fi
      now=$(date +%s)
    done
  done
  if [ "$slots_skipped" -gt 0 ]; then
    printf '  %s!%s Skipped sampling slots: %d (interval %ds)\n' \
      "$C_YELLOW" "$C_RESET" "$slots_skipped" "$interval_sec" >&2
  fi

  printf '\n  Successful samples: %d\n' "$samples_taken" >&2

  local rc=0
  ts_finalize || rc=$?
  trap - EXIT INT TERM HUP
  if [ "$samples_taken" -eq 0 ]; then
    printf '  No successful samples collected.\n' >&2
    return 1
  fi
  return "$rc"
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
  p="$(sed -n 's/^ *"one_time_pair_pid": *\([0-9][0-9]*\).*/\1/p' "$(state_path "$d")" 2>/dev/null | head -1)"
  if [ -n "$p" ] && collector_pid "$p"; then return 0; fi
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

_stop_sampler() {
  local pid="$1" i=0 max=120
  collector_pid "$pid" || return 0
  [ "${MC_SAMPLE_QUERY_TIMEOUT_SEC:-0}" -gt "$max" ] 2>/dev/null && max="$MC_SAMPLE_QUERY_TIMEOUT_SEC"
  max=$((max + 15))
  collector_pid "$pid" && kill -TERM "$pid" 2>/dev/null || true
  while [ "$i" -lt "$max" ] && kill -0 "$pid" 2>/dev/null; do
    [ "$i" -eq 15 ] && printf '  %s… waiting for the in-flight sample to finish (up to %ss)%s\n' \
      "$C_DIM" "$max" "$C_RESET" >&2
    sleep 1; i=$((i + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    printf '  %s! still alive after %ss — force-killing%s\n' "$C_YELLOW" "$max" "$C_RESET" >&2
    kill_sampler_hard "$pid"
  fi
}

_tar_atomic() {
  local bundle="$1" dir="$2" tmp
  shift 2
  tmp=$(mktemp "$bundle.tmp.XXXXXX") || return 1
  if COPYFILE_DISABLE=1 tar -czf "$tmp" -C "$dir" "$@" && [ -s "$tmp" ] && mv -f "$tmp" "$bundle"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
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
    _panel_open "$C_CYAN"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '      %sMySQL Health Check Collector%s' "$C_BOLD" "$C_RESET"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  A self-contained audit tool for %sMySQL 8.0+%s (incl. Percona Server).' "$C_BOLD" "$C_RESET"
    _panel_row "$C_CYAN" '  Connects to a server (local socket, TCP, or DBaaS) and'
    _panel_row "$C_CYAN" '  produces a bundle ready for DBA review, containing:'
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '    %s•%s  one-time health checks (status, variables, InnoDB engine status)' "$C_GREEN" "$C_RESET"
    _panel_row "$C_CYAN" '    %s•%s  time-series sampling (global status over a window — trends, spikes)' "$C_GREEN" "$C_RESET"
    _panel_row "$C_CYAN" '    %s•%s  security audit (users, grants, plugins, SSL, risky globals)' "$C_GREEN" "$C_RESET"
    _panel_row "$C_CYAN" '    %s•%s  schema audit (table sizes, indexes, fragmentation, top query digests)' "$C_GREEN" "$C_RESET"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  %sNext step%s: provide connection details for the server.' "$C_DIM" "$C_RESET"
    _panel_row "$C_CYAN" '  No data is sent anywhere — output stays on this machine.'
    _panel_row "$C_CYAN" ''
    _panel_close "$C_CYAN"
  } >&2
  if [ -t 0 ]; then
    printf '\n  %s[Press Enter to begin...]%s ' "$C_DIM" "$C_RESET" >&2
    read -r _ || true
  fi
}

_make_profile() {
  local host="$1" port="$2" socket="$3" user="$4" password="$5" ssl_mode="$6" ssl_ca="$7"
  local dir file key value
  dir=$(mktemp -d -t mysql_collector_cred.XXXXXX) || return 1
  file="$dir/.my.cnf"
  if ! (umask 077
    printf '%s\n' "$$" > "$dir/owner.pid" || exit 1
    {
      printf '[client]\n' || exit 1
      for key in host port socket user password ssl_mode ssl_ca; do
        value="${!key}"
        [ -n "$value" ] || continue
        case "$value" in *$'\n'*|*$'\r'*) exit 1 ;; esac
        printf '%s=%s\n' "${key//_/-}" "$(cnf_quote "$value")" || exit 1
      done
    } > "$file"
  ); then
    rm -rf "$dir"; return 1
  fi
  _clear_connection
  CRED_DIR="$dir"; CONN_DEFAULTS_FILE="$file"
  CONN_HOST="$host"; CONN_PORT="$port"; CONN_SOCKET="$socket"; CONN_USER="$user"
  CONN_SSL_MODE="$ssl_mode"; CONN_SSL_CA="$ssl_ca"
  trap cleanup_credentials EXIT
  set_cred_signal_traps
}

connection_wizard() {
  print_banner

  printf '%sConnection%s\n' "$C_BOLD" "$C_RESET" >&2

  local host port socket user password ssl_mode ssl_ca=""

  local default_host="${MYSQL_HOST:-127.0.0.1}"

  printf '  %sHost or endpoint%s  ·  local: 127.0.0.1   DBaaS: full endpoint (e.g. *.rds.amazonaws.com)\n' \
    "$C_DIM" "$C_RESET" >&2
  read -r -p "  Host        [${default_host}]: " host || return 1
  host="${host:-$default_host}"

  read -r -p "  Port        [3306]: " port || return 1
  port="${port:-3306}"

  read -r -p "  Socket      (blank for TCP): " socket || return 1
  if [ -z "$socket" ]; then port=$(_validate_port "$port") || return 1; fi
  local default_user="${USER:-root}"
  read -r -p "  User        [$default_user]: " user || return 1
  user="${user:-$default_user}"

  IFS= read -r -s -p "  Password:   " password || return 1
  echo "" >&2

  read -r -p "  SSL mode    [PREFERRED]: " ssl_mode || return 1
  ssl_mode="${ssl_mode:-PREFERRED}"

  case "$ssl_mode" in
    VERIFY_CA | VERIFY_IDENTITY)
      read -r -p "  SSL CA path [/etc/ssl/cert.pem]: " ssl_ca || return 1
      ssl_ca="${ssl_ca:-/etc/ssl/cert.pem}"
      ;;
  esac

  if [ -n "$socket" ]; then host=""; port=""; fi
  _make_profile "$host" "$port" "$socket" "$user" "$password" "$ssl_mode" "$ssl_ca"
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
    printf 'server_host=%s\n' "${HOSTNAME_S:-}"
  } > "$path"
}

load_state_file() {
  local path="$1"
  ST_HOST=""; ST_PORT=""; ST_USER=""; ST_SSL_MODE=""; ST_SSL_CA=""; ST_SOCKET=""
  ST_OUTPUT_DIR=""; ST_PID=""; ST_STARTED_AT=""; ST_NDJSON=""
  ST_INTERVAL_SEC=""; ST_DURATION_SEC=""; ST_REDACT=""; ST_SERVER_HOST=""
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
      redact) ST_REDACT="$val" ;;
      server_host) ST_SERVER_HOST="$val" ;;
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
    if [ "$ST_PID" = "$want" ] && collector_pid "$ST_PID"; then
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
    if [ "$pid_val" = "$want" ] && collector_pid "$pid_val"; then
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
      _panel_open "$C_YELLOW"
      _panel_row "$C_YELLOW" '  %s⚠ A previous collector is still running here.%s' "$C_BOLD" "$C_RESET"
      _panel_row "$C_YELLOW" ''
      _panel_row "$C_YELLOW" '  %sTarget    %s  %s@%s:%s' "$C_DIM" "$C_RESET" "$ST_USER" "$ST_HOST" "$ST_PORT"
      _panel_row "$C_YELLOW" '  %sStarted   %s  %s' "$C_DIM" "$C_RESET" "$ST_STARTED_AT"
      _panel_row "$C_YELLOW" '  %sPid       %s  %s' "$C_DIM" "$C_RESET" "$ST_PID"
      _panel_row "$C_YELLOW" '  %sOutput dir%s  %s' "$C_DIM" "$C_RESET" "$ST_OUTPUT_DIR"
      _panel_row "$C_YELLOW" '  %sSamples   %s  %s' "$C_DIM" "$C_RESET" "$sample_count"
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
        _stop_sampler "$ST_PID"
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
  IFS= read -r -s -p "  Password for $ST_USER: " password || return 1
  echo "" >&2

  _make_profile "$ST_HOST" "$ST_PORT" "$ST_SOCKET" "$ST_USER" "$password" "$ST_SSL_MODE" "$ST_SSL_CA" || return 1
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
    if [[ "${f##*/}" == *time_series* ]]; then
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
    if [ -n "$pid" ] && collector_pid "$pid"; then
      ACTIVE_PIDFILE="$f"
      ACTIVE_PID="$pid"
      ACTIVE_RUN_STARTED=$(format_filename_ts "$f")
      if [[ "${f##*/}" == *time_series* ]]; then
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
      fi
      break
    fi
  done

  TS_SAMPLER_PID=""; TS_SAMPLER_NDJSON=""; TS_SAMPLER_INTERVAL=""; TS_LOOSE_NDJSON=""
  local tsf tspid tsstub
  for tsf in "$dir"/mysql_collector_time_series_*.pid; do
    [ -f "$tsf" ] || continue
    tspid=$(cat "$tsf" 2>/dev/null || true)
    if [ -n "$tspid" ] && collector_pid "$tspid"; then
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
      "~/"*) OUTPUT_ROOT="$HOME/${raw#"~/"}" ;;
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

_file_stat() {
  local value
  if ! value=$(stat -c "$1" "$3" 2>/dev/null); then
    value=$(stat -f "$2" "$3" 2>/dev/null) || return 1
  fi
  [[ "$value" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$value"
}
_dir_mtime() { _file_stat %Y %m "$1" || true; }
_file_bytes() { _file_stat %s %z "$1" || echo 0; }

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

_load_saved_target() {
  local dir="$1"
  [ -f "$dir/.collector_state.json" ] && state_init "$dir" || return 1
  ST_HOST="$STATE_CONN_HOST"; ST_PORT="$STATE_CONN_PORT"; ST_USER="$STATE_CONN_USER"
  ST_SOCKET="$STATE_CONN_SOCKET"; ST_SSL_MODE="$STATE_CONN_SSL_MODE"
  ST_SSL_CA="$STATE_CONN_SSL_CA"; ST_REDACT="$STATE_REDACT"
  ST_OUTPUT_DIR="$dir"; ST_PID=""; ST_STARTED_AT=""; ST_NDJSON=""
  [ -n "$ST_USER" ] && { [ -n "$ST_HOST" ] || [ -n "$ST_SOCKET" ]; }
}

_apply_source_switch() {
  local target_dir="$1"
  if [ "$target_dir" = "${OUTPUT_DIR:-}" ]; then
    printf '  %s(already on that source)%s\n' "$C_DIM" "$C_RESET" >&2
    return 0
  fi

  if ! _load_saved_target "$target_dir"; then
    STATE_FILE=""
    state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
    printf '  %s(%s has no saved connection — use [n] to connect to it with the wizard)%s\n' \
      "$C_YELLOW" "$(basename "$target_dir")" "$C_RESET" >&2
    return 1
  fi

  _snapshot_target
  local _o_redact="${REDACT:-}"
  CRED_DIR=""
  CONN_SSL_CERT=""; CONN_SSL_KEY=""
  ATTACH_FROM_JSON=1
  if ! attach_using_state || ! run_capability_probe || ! preflight_check; then
    _restore_target
    REDACT="$_o_redact"
    [ -n "${OUTPUT_DIR:-}" ] || state_init "$PWD" 2>/dev/null || true
    printf '\n  %s✗ could not connect to %s — still on %s%s\n' \
      "$C_RED" "$(basename "$target_dir")" "${HOSTNAME_FILE:-the previous source}" "$C_RESET" >&2
    return 1
  fi
  [ -n "${_SNAP_CRED_DIR:-}" ] && [ "$_SNAP_CRED_DIR" != "$CRED_DIR" ] && rm -rf "$_SNAP_CRED_DIR"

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

_session_dirs() {
  local d
  {
    printf '%s\n' "${OUTPUT_DIR:-}" "$MENU_SOURCE_DIRS"
    if [ -d "${OUTPUT_ROOT:-}" ]; then
      for d in "$OUTPUT_ROOT"/*/; do
        [ ! -f "$d.collector_state.json" ] || printf '%s\n' "${d%/}"
      done
    fi
  } | awk 'NF && !seen[$0]++'
}

_any_finalize_work() {
  local d
  while IFS= read -r d; do
    _source_has_finalize_work "$d" && return 0
  done < <(_session_dirs)
  return 1
}

any_source_has_live_sampler() {
  local d pf pid
  while IFS= read -r d; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    for pf in "$d"/mysql_collector_time_series_*.pid "$d"/mysql_collector_pair_*.pid; do
      [ -f "$pf" ] || continue
      pid="$(cat "$pf" 2>/dev/null | tr -d '[:space:]')"
      [ -n "$pid" ] && collector_pid "$pid" && return 0
    done
  done < <(_session_dirs)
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

_check_output_target() (
  [ -f "$1/.collector_state.json" ] || return 0
  STATE_FILE="$1/.collector_state.json"
  _state_load || exit 1
  if [ -n "$STATE_CONN_SOCKET" ] || [ -n "$CONN_SOCKET" ]; then
    if [ -z "$STATE_CONN_SOCKET$STATE_CONN_HOST" ]; then exit 0; fi
    [ "$STATE_CONN_SOCKET" != "$CONN_SOCKET" ] || exit 0
  else
    [ -n "$STATE_CONN_HOST" ] && [ -n "$CONN_HOST" ] || exit 0
    if [ "$STATE_CONN_HOST" = "$CONN_HOST" ] && [ "${STATE_CONN_PORT:-3306}" = "${CONN_PORT:-3306}" ]; then exit 0; fi
  fi
  printf 'Saved endpoint differs in %s. Choose a separate --output-dir for each instance.\n' "$1" >&2
  exit 1
)

apply_source_subdir() {
  local root="${OUTPUT_ROOT:-${OUTPUT_DIR:-$PWD}}"
  local host="${HOSTNAME_FILE:-mysql}"
  local created=0
  [ -d "$root" ] || created=1
  mkdir -p "$root/$host" || return 1
  OUTPUT_ROOT="$(cd "$root" && pwd)" || return 1
  OUTPUT_DIR="$OUTPUT_ROOT/$host"
  [ "$created" = 0 ] || SESSION_CREATED_ROOTS+="$OUTPUT_ROOT"$'\n'
  _check_output_target "$OUTPUT_DIR" || return 1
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
    ts_meta="stopped · $samples_loose samples · pending finalize ([6] to bundle)"
  elif [ -n "$LAST_TIMESERIES_BUNDLE" ]; then
    ts_dot="${C_GREEN}●${C_RESET}"
    ts_meta="last: $LAST_TIMESERIES_TS  ($LAST_TIMESERIES_SIZE)"
  elif [ -n "$ts_done" ]; then
    ts_dot="${C_GREEN}●${C_RESET}"
    ts_meta="last: $(_fmt_local_ts "$ts_done")  (in unified bundle)"
  else
    ts_dot="${C_DIM}○${C_RESET}"
    ts_meta="not run yet"
  fi

  local sec_meta
  local sec_done="${STATE_SECURITY_COMPLETED_AT:-}"
  if [ -n "$sec_done" ]; then
    sec_meta="last: $(_fmt_local_ts "$sec_done")"
    if [ -n "${STATE_SECURITY_OK_COUNT:-}" ]; then
      sec_meta="$sec_meta  ·  ${STATE_SECURITY_OK_COUNT} ok"
      [ "${STATE_SECURITY_FAILED_COUNT:-0}" -gt 0 ] 2>/dev/null && \
        sec_meta="$sec_meta, ${STATE_SECURITY_FAILED_COUNT} failed"
    fi
  else
    sec_meta="not run yet"
  fi

  local sch_meta
  local sch_done="${STATE_SCHEMA_AUDIT_COMPLETED_AT:-}"
  local sch_ok="${STATE_SCHEMA_AUDIT_OK_COUNT:-}"
  local sch_to="${STATE_SCHEMA_AUDIT_TIMEOUT_COUNT:-}"
  if [ -n "$sch_done" ]; then
    local _sch_local; _sch_local=$(_fmt_local_ts "$sch_done")
    if [ -n "$sch_to" ] && [ "${sch_to:-0}" -gt 0 ] 2>/dev/null; then
      sch_meta="last: $_sch_local  ·  ${sch_ok:-0} ok / ${sch_to} timeout"
    else
      sch_meta="last: $_sch_local  ·  ${sch_ok:-?} ok"
    fi
    [ "${STATE_SCHEMA_AUDIT_PSOFF_COUNT:-0}" -gt 0 ] 2>/dev/null && \
      sch_meta="$sch_meta, ${STATE_SCHEMA_AUDIT_PSOFF_COUNT} skipped (performance_schema OFF)"
  else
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

  local _sidx _stot _targets_hint=""
  read -r _sidx _stot <<< "$(count_sources)"
  [ "${_stot:-1}" -ge 2 ] && _targets_hint="$_stot sessions · switch, or connect a new target"

  local aud_dot="${C_DIM}○${C_RESET}"
  if [ -n "${STATE_SECURITY_COMPLETED_AT:-}" ] && [ -n "${STATE_SCHEMA_AUDIT_COMPLETED_AT:-}" ]; then
    aud_dot="${C_GREEN}●${C_RESET}"
  elif [ -n "${STATE_SECURITY_COMPLETED_AT:-}${STATE_SCHEMA_AUDIT_COMPLETED_AT:-}" ]; then
    aud_dot="${C_YELLOW}◐${C_RESET}"
  fi

  _menu_add "time_series" "1" "$ts_dot"  "Time-series sampling"        "$ts_meta"
  if [ -n "$TS_SAMPLER_PID" ]; then
    one_dot="${C_DIM}–${C_RESET}"
    one_meta="${C_DIM}not available while time-series sampling runs${C_RESET}"
  fi
  _menu_add "one_time"    "2" "$one_dot" "One-time health checks"      "$one_meta"
  _menu_add "audits"      "3" "$aud_dot" "Audits (security, schema)"   "security: $sec_meta · schema: $sch_meta"
  _menu_add "status"      "4" " "        "Server info and recent runs" ""
  _menu_add "targets"     "5" " "        "Targets"                     "$_targets_hint"
  _menu_add "finish"      "6" "$end_dot" "Finish and bundle"           "$end_hint"
  _menu_add "help" "h" " " "Help" ""
  _menu_add "quit" "q" " " "Quit" "$quit_hint"
  [ "$MENU_ABORT_IDLE" = "1" ] || _menu_add "abort" "x" "$abort_dot" "Abort collector" "$abort_hint"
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
    sessions_line="this one + $((src_total - 1)) saved — [5] to switch"
  fi

  {
    _panel_open "$C_CYAN"
    _panel_row "$C_CYAN" '  %sMySQL Metrics Collector%s  %s(2026 build)%s' "$C_BOLD" "$C_RESET" "$C_DIM" "$C_RESET"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  %sServer    %s  %s  (MySQL %s%b)%b' "$C_DIM" "$C_RESET" "$conn_disp" "$ver_disp" "$aurora_tag" "$src_info"
    _panel_row "$C_CYAN" '  %sOutput    %s  %s' "$C_DIM" "$C_RESET" "$out_disp"
    if [ -n "$sessions_line" ]; then
      _panel_row "$C_CYAN" '  %sSessions  %s  %s' "$C_DIM" "$C_RESET" "$sessions_line"
    fi
    if [ -n "${MENU_READY_BUNDLE:-}" ] && [ -f "$MENU_READY_BUNDLE" ]; then
      _panel_row "$C_CYAN" '  %sBundle    %s  %s✓ ready%s %s  %s(%s)%s' "$C_DIM" "$C_RESET" \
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
      _panel_row "$C_CYAN" ''
      _panel_row "$C_CYAN" '  %s◐ Paired check waiting for snap 2%s   pid %s · snap 1 %s ago · snap 2 in %s' "$C_GREEN" "$C_RESET" \
        "$ACTIVE_PID" "$(_fmt_seconds_short "$_p_elapsed")" \
        "$(_fmt_seconds_short "$_p_remaining")"
      _panel_row "$C_CYAN" '    %s[q] leaves it running · [2] takes snap 2 early · [6] takes snap 2 and builds the bundle%s' "$C_DIM" "$C_RESET"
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
      _panel_row "$C_CYAN" ''
      _panel_row "$C_CYAN" '  %s● Sampler running%s   pid %s · %s samples%s · started %s' "$C_GREEN" "$C_RESET" \
        "$ACTIVE_PID" "$samples_disp" "$first_disp" "${ACTIVE_RUN_STARTED:-?}"
      _panel_row "$C_CYAN" '    %s%s[q] leaves it running, [6] stops it and builds the bundle%s' "$C_DIM" "${cadence_disp:+$cadence_disp · }" "$C_RESET"
      _render_audit_reminder "before the window ends"
    fi
    _panel_close "$C_CYAN"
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
    what="[3] Audits: security and schema don't run on their own — run them $when."
  elif [ -z "$sec" ]; then
    what="[3] Audits: security doesn't run on its own — run it $when."
  elif [ -z "$sch" ]; then
    what="[3] Audits: schema doesn't run on its own — run it $when."
  fi
  [ -n "$what" ] || return 0
  _panel_row "$C_CYAN" '    %s%s%s' "$C_YELLOW" "$what" "$C_RESET"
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
      *) _menu_tag_for_key "$key" && return ;;
    esac
  done
}

_menu_tag_for_key() {
  local k="$1" i
  case "$k" in H) k=h ;; Q) k=q ;; X) k=x ;; esac
  [ "$k" = x ] && { echo "abort"; return 0; }
  for i in "${!MENU_KEYS[@]}"; do
    [ "${MENU_KEYS[$i]}" = "$k" ] && { echo "${MENU_TAGS[$i]}"; return 0; }
  done
  return 1
}

line_read_choice() {
  local raw
  read -r -p "$(printf '%s❯%s ' "$C_CYAN" "$C_RESET")" raw
  case "${raw:-}" in
    "") echo "quit" ;;
    *)  _menu_tag_for_key "$raw" || echo "unknown:$raw" ;;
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
    case "${f##*/}" in *time_series*) continue ;; esac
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
      printf '       %s→ [6] Finish takes snap 2 and builds the bundle now.%s\n\n' "$C_DIM" "$C_RESET"
    elif [ "$pair_mode" = "pair" ] && [ -d "$dir/snap1" ] && [ -z "$one_done" ]; then
      printf '  %s⚠%s  One-time bundle    %s(pair recovery needed)%s\n' \
        "$C_YELLOW" "$C_RESET" "$C_YELLOW" "$C_RESET"
      printf '       snap 1 captured: %s\n' "$(_fmt_local_ts "${pair_snap1_at:-}")"
      printf '       background scheduler died — take snap 2 via [2] or finalize via [6]\n\n'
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
      printf '       %s→ [6] Finish will tarball these into a bundle.%s\n\n' "$C_DIM" "$C_RESET"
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
      printf '       %s→ [6] Finish will gzip + tarball this into a bundle.%s\n\n' "$C_DIM" "$C_RESET"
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
      _stop_sampler "$ACTIVE_PID"
      [ -f "$ACTIVE_PIDFILE" ] && rm -f "$ACTIVE_PIDFILE"

      local bundle="" out_dir="${OUTPUT_DIR:-$PWD}"
      if [ -n "$ACTIVE_RUN_NDJSON" ]; then
        local stem
        stem=$(basename "$ACTIVE_RUN_NDJSON" | sed 's/^mysql_global_status_//; s/\.ndjson\(\.gz\)\{0,1\}$//')
        bundle="$out_dir/mysql_collector_${stem}.tar.gz"
      fi

      if [ -n "$bundle" ] && [ -f "$bundle" ]; then
        local sz; sz=$(file_size_human "$bundle")
        printf '\n  %s✓ sampler stopped and bundle packaged%s\n' "$C_GREEN" "$C_RESET" >&2
        printf '       samples:  %s\n' "$count" >&2
        printf '       bundle:   %s%s%s   (%s)\n' "$C_GREEN" "$bundle" "$C_RESET" "$sz" >&2
      else
        printf '\n  %s✓ sampler stopped%s — %s✗ no bundle was built%s\n' "$C_GREEN" "$C_RESET" "$C_RED" "$C_RESET" >&2
        printf '       samples:  %s\n' "$count" >&2
        printf '       files kept in %s; [6] tries again\n' "$out_dir" >&2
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
  local count=0 f stem h nl=$'\n'
  for f in "$dir"/mysql_collector_*.tar.gz; do
    [ -f "$f" ] || continue
    if [ -n "${3:-}" ]; then
      case "$nl$3$nl" in *"$nl$f$nl"*) ;; *) continue ;; esac
    fi
    case "${f##*/}" in
      *_pair_*) continue ;;
    esac
    if [ "$kind" = "time_series" ]; then
      case "${f##*/}" in
        *time_series*) ;;
        *) continue ;;
      esac
    else
      case "${f##*/}" in
        *time_series*) continue ;;
      esac
      local _extra
      _extra="$(grep -m1 -E 'time_series|mysql_security_|mysql_schema_|mysql_top_queries_|^snap1/' < <(tar -tzf "$f" 2>/dev/null) || true)"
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
  grep -q '^snap1/' <<< "$list" && out="${out}paired check, "
  grep -q 'time_series' <<< "$list" && out="${out}time series, "
  grep -q 'mysql_security_' <<< "$list" && out="${out}security audit, "
  grep -Eq 'mysql_schema_|mysql_top_queries_' <<< "$list" && out="${out}schema audit, "
  out="${out%, }"
  printf '%s' "$out" | sed 's/\(.*\), /\1 and /'
}

RERUN_NOTE=""
RERUN_PENDING=0
RERUN_PRIOR=""
confirm_rerun() {
  scan_output_dir
  state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
  RERUN_NOTE=""; RERUN_PENDING=0
  RERUN_PRIOR=$(printf '%s\n' "${OUTPUT_DIR:-$PWD}"/mysql_collector_*.tar.gz)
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
      RERUN_NOTE="A time-series bundle from $LAST_TIMESERIES_TS is already here. A new run removes it and creates a new bundle."
      RERUN_PENDING=2
      return 0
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
  removed=$(_delete_prior_bundles_for_kind "${OUTPUT_DIR:-$PWD}" "$kind" "$RERUN_PRIOR")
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
  uptime_s=$(mysql_query "SHOW GLOBAL STATUS LIKE 'Uptime'" 2>/dev/null | awk '{print $2}') || uptime_s=""
  ro=$(mysql_query "SELECT @@global.read_only" 2>/dev/null) || ro=""
  cipher=$(mysql_query "SHOW SESSION STATUS LIKE 'Ssl_cipher'" 2>/dev/null | awk '{print $2}') || cipher=""
  tlsver=$(mysql_query "SHOW SESSION STATUS LIKE 'Ssl_version'" 2>/dev/null | awk '{print $2}') || tlsver=""
  case "$ro" in 1|ON) ro="ON" ;; 0|OFF) ro="OFF" ;; *) ro="?" ;; esac
  local rs_stmt="SHOW REPLICA STATUS"
  version_lt "$SERVER_VERSION" "8.0.22" && rs_stmt="SHOW SLAVE STATUS"
  if rs=$(mysql_session --column-names -e "${rs_stmt}\\G" 2>/dev/null); then
    src=$(printf '%s\n' "$rs" | sed -nE 's/^ *(Source|Master)_Host: *//p' | head -1)
    lag=$(printf '%s\n' "$rs" | sed -nE 's/^ *Seconds_Behind_(Source|Master): *//p' | head -1)
    if [ -n "$src" ]; then
      role="replica of $src · lag ${lag:-?}${lag:+s}"
      [ "$lag" = "NULL" ] && role="replica of $src · replication stopped"
    else
      role="no replica channel reported"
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
  local num
  num=$(_time_seconds "$1" pair) || return 1
  local min_sec="${MC_PAIR_MIN_DURATION_SEC:-3600}"
  if [ "$num" -lt "$min_sec" ] || [ "$num" -gt 604800 ]; then
    return 1
  fi
  echo "$num"
}

prompt_oneshot_mode_choice() {
  {
    _panel_open "$C_CYAN"
    _panel_row "$C_CYAN" '  %sOne-time health check — pick a mode%s' "$C_BOLD" "$C_RESET"
    _panel_row "$C_CYAN" ''
    if [ -n "${RERUN_NOTE:-}" ]; then
      local _rl
      while IFS= read -r _rl; do
        _panel_row "$C_CYAN" '  %s%s%s' "$C_YELLOW" "$_rl" "$C_RESET"
      done < <(printf '↻ %s\n' "$RERUN_NOTE" | fold -s -w 64 | sed '2,$s/^/  /')
      _panel_row "$C_CYAN" ''
    fi
    _panel_row "$C_CYAN" '    [a]  single snapshot now'
    _panel_row "$C_CYAN" '         %scounters averaged over server uptime — quick, ready immediately%s' "$C_DIM" "$C_RESET"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '    [b]  paired snapshot (capture now + again after ~24h)%s — default%s' "$C_BOLD" "$C_RESET"
    _panel_row "$C_CYAN" '         %scounters scoped to the 24h delta — far more accurate on%s' "$C_DIM" "$C_RESET"
    _panel_row "$C_CYAN" '         %slong-uptime hosts. Quit anytime; re-attach later to finish.%s' "$C_DIM" "$C_RESET"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '    [c]  cancel — back to main menu'
    _panel_close "$C_CYAN"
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
    _panel_open "$C_CYAN"
    _panel_row "$C_CYAN" '  %sPaired one-time check — wait between snaps%s' "$C_BOLD" "$C_RESET"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  Snap 1 is taken NOW. A background process wakes up after'
    _panel_row "$C_CYAN" '  the chosen wait to take snap 2 and finalize the bundle.'
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  Quit anytime — the background process keeps running.'
    _panel_row "$C_CYAN" '  Re-attach to take snap 2 early via [2] or to finalize via [6].'
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  Wait between snaps  (default 24h · range %s – 7d)' "$min_label"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '    [N]      type a number with unit (e.g. 6h, 12h, 2d)'
    _panel_row "$C_CYAN" '    [Enter]  accept default (24h)'
    _panel_row "$C_CYAN" '    [c]      cancel — back to main menu'
    _panel_close "$C_CYAN"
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
    _panel_open "$C_CYAN"
    _panel_row "$C_CYAN" '  %sOne-time pair — snap 2 pending%s' "$C_BOLD" "$C_RESET"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  Snap 1 captured:   %s   (%s ago)' "$(_fmt_local_ts "${snap1_at:-}")" "$(_fmt_seconds_short "$delta_sec")"
    _panel_row "$C_CYAN" '  Planned wait:      %s   (at least %s recommended)' "$(_fmt_seconds_short "${duration_sec:-86400}")" \
      "$(_fmt_seconds_short "${MC_PAIR_MIN_DURATION_SEC:-3600}")"
    if [ "$delta_sec" -lt "${duration_sec:-86400}" ]; then
      _panel_row "$C_CYAN" '  %s⚠ taking snap 2 now will short-cut the planned wait%s' "$C_YELLOW" "$C_RESET"
    fi
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '    [c]  cancel — back to main menu, bg keeps running (default)'
    _panel_row "$C_CYAN" '    [y]  take snap 2 now — SHORT-CUTS the planned wait; bundle ready'
    _panel_row "$C_CYAN" '    [r]  restart — discard snap 1, take a fresh snap 1 (loses planned wait)'
    _panel_close "$C_CYAN"
  } >&2
  local ans
  read -r -p "  Choice [c]: " ans
  case "${ans:-c}" in
    y|Y|yes|Yes|YES) echo "take_now" ;;
    r|R) echo "restart" ;;
    c|C|*) echo "cancel" ;;
  esac
}

prompt_pair_early_finalize_confirm() {
  state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
  local dead=0; [ "${1:-}" = dead ] && dead=1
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
    _panel_open "$C_YELLOW"
    if [ "$dead" = 1 ]; then
      _panel_row "$C_YELLOW" '  %s⚠ Paired one-time check — background scheduler died%s' "$C_BOLD" "$C_RESET"
    else
      _panel_row "$C_YELLOW" '  %s⚠ Paired one-time check is mid-flight%s' "$C_BOLD" "$C_RESET"
    fi
    _panel_row "$C_YELLOW" ''
    _panel_row "$C_YELLOW" '  Snap 1 captured:   %s   (%s ago)' "$(_fmt_local_ts "${snap1_at:-}")" "$(_fmt_seconds_short "$delta_sec")"
    if [ "$dead" = 1 ]; then
      _panel_row "$C_YELLOW" '  Snap 2:            not taken — the scheduler is gone   (planned wait %s)' "$(_fmt_seconds_short "${duration_sec:-86400}")"
    else
      _panel_row "$C_YELLOW" '  Snap 2 scheduled:  in %s   (planned wait %s)' \
        "$(_fmt_seconds_short "$remaining")" \
        "$(_fmt_seconds_short "${duration_sec:-86400}")"
    fi
    _panel_row "$C_YELLOW" ''
    _panel_row "$C_YELLOW" '  Finalizing NOW takes snap 2 immediately and abandons the'
    _panel_row "$C_YELLOW" '  planned wait. The snap1→snap2 delta drives the rate-based'
    _panel_row "$C_YELLOW" '  cards in the report — short windows give noisy / less'
    _panel_row "$C_YELLOW" '  representative results.'
    _panel_row "$C_YELLOW" ''
    if [ "$below_recommended" = "1" ]; then
      _panel_row "$C_YELLOW" '  Recommended minimum delta:  %s≥ %s%s' "$C_BOLD" "$(_fmt_seconds_short "$min_recommended")" "$C_RESET"
      _panel_row "$C_YELLOW" '  Current delta:              %s%s%s   %s⚠ below recommendation%s' "$C_BOLD" "$(_fmt_seconds_short "$delta_sec")" "$C_RESET" \
        "$C_YELLOW" "$C_RESET"
      _panel_row "$C_YELLOW" ''
    fi
    _panel_row "$C_YELLOW" '    [y]  yes, take snap 2 now and finalize'
    _panel_row "$C_YELLOW" '    [c]  cancel — back to main menu (default)'
    _panel_close "$C_YELLOW"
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
    _panel_open "$C_YELLOW"
    _panel_row "$C_YELLOW" '  %s⚠ One-time pair — background scheduler died%s' "$C_BOLD" "$C_RESET"
    _panel_row "$C_YELLOW" ''
    _panel_row "$C_YELLOW" '  Snap 1 is on disk (captured %s) but the scheduled snap 2' "$(_fmt_local_ts "${snap1_at:-}")"
    _panel_row "$C_YELLOW" '  process is gone (OOM-killed, machine restart, etc.).'
    _panel_row "$C_YELLOW" ''
    _panel_row "$C_YELLOW" '    [y]  take snap 2 now — recovers the pair (default)'
    _panel_row "$C_YELLOW" '    [r]  discard snap 1, start a fresh pair'
    _panel_row "$C_YELLOW" '    [c]  cancel — back to main menu'
    _panel_close "$C_YELLOW"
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

  if [ -n "$pair_pid" ] && collector_pid "$pair_pid"; then
    local act; act=$(prompt_pair_inflight_action)
    case "$act" in
      take_now)  pair_finalize_now || { printf '  %s(pair finalize encountered errors — snap 1 is kept; pick [2] to retry)%s\n' "$C_YELLOW" "$C_RESET" >&2; return 1; } ;;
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
      take_now) pair_finalize_now || { printf '  %s(pair finalize encountered errors — snap 1 is kept; pick [2] to retry)%s\n' "$C_YELLOW" "$C_RESET" >&2; return 1; } ;;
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
      run_oneshot_mode || { RERUN_PENDING=0; echo 'One-time run failed.' >&2; return 1; }
      _apply_rerun_removal
      ;;
    pair)
      local dur; dur=$(prompt_pair_duration)
      [ "$dur" = "cancel" ] && { RERUN_PENDING=0; return 2; }
      run_oneshot_pair_start "$dur" || { RERUN_PENDING=0; echo 'Pair start failed.' >&2; return 1; }
      _apply_rerun_removal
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
  [ -n "${RERUN_NOTE:-}" ] && printf '  %s↻ %s%s\n' "$C_YELLOW" "$RERUN_NOTE" "$C_RESET" >&2

  local def=Y hint="[Y/n]"
  [ "${RERUN_PENDING:-0}" = 2 ] && { def=N; hint="[y/N]"; }
  read -r -p "  Confirm and start? $hint: " confirm || { echo >&2; confirm=n; }
  case "${confirm:-$def}" in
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
      "~/"*) _new_root="$HOME/${_new_root_raw#"~/"}" ;;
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

  _snapshot_target

  _clear_connection
  OUTPUT_ROOT="$_new_root"
  OUTPUT_DIR=""
  HOSTNAME_FILE=""
  STATE_FILE=""
  printf '  %s✓%s output root: %s\n' "$C_GREEN" "$C_RESET" "$OUTPUT_ROOT" >&2

  if ! connection_wizard; then
    _restore_target
    printf '%swizard failed — reverted to previous source%s\n' "$C_RED" "$C_RESET" >&2
    return 1
  fi
  hydrate_conn_host_from_defaults
  if ! run_capability_probe; then
    _restore_target
    printf '%scould not connect — reverted to previous source%s\n' "$C_RED" "$C_RESET" >&2
    return 1
  fi
  if ! preflight_check; then
    _restore_target
    printf '%sunsupported server — reverted to previous source%s\n' "$C_RED" "$C_RESET" >&2
    return 1
  fi

  local _existing_dir="$OUTPUT_ROOT/${HOSTNAME_FILE:-}"
  if [ -n "${HOSTNAME_FILE:-}" ] && [ -d "$_existing_dir" ]; then
    local _live_pid="" _pf
    for _pf in "$_existing_dir"/mysql_collector_time_series_*.pid "$_existing_dir"/mysql_collector_pair_*.pid; do
      [ -f "$_pf" ] || continue
      _live_pid="$(cat "$_pf" 2>/dev/null | tr -d '[:space:]')"
      if [ -n "$_live_pid" ] && collector_pid "$_live_pid"; then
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
          _restore_target
          printf '  %s(cancelled — reverted to previous source)%s\n' "$C_DIM" "$C_RESET" >&2
          return 2
          ;;
      esac
    fi
  fi

  if ! apply_source_subdir; then
    _restore_target
    printf '%scould not set up new source subdir — reverted to previous source%s\n' \
      "$C_RED" "$C_RESET" >&2
    return 1
  fi

  if [ -n "${_SNAP_CRED_DIR:-}" ] && [ -d "$_SNAP_CRED_DIR" ] \
     && [ "$_SNAP_CRED_DIR" != "${CRED_DIR:-}" ]; then
    rm -rf "$_SNAP_CRED_DIR"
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
  for stem in global_status global_variables checks innodb_engine; do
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

  local killed_any=0
  _abort_kill_dir() {
    local d="${1%/}" pp cand
    for pp in "$d"/mysql_collector_time_series_*.pid; do
      [ -f "$pp" ] || continue
      cand=$(cat "$pp" 2>/dev/null || true)
      if [ -n "$cand" ] && collector_pid "$cand"; then
        printf '  %s→ SIGTERM ts sampler pid %s%s\n' "$C_DIM" "$cand" "$C_RESET" >&2
        : > "$d/.mc_abort" 2>/dev/null || true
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
  local _abort_dirs _ad
  _abort_dirs=$(_session_dirs)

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
    local d
    while IFS= read -r d; do
      [ -d "$d" ] || continue
      _source_has_finalize_work "$d" || continue
      EMIT_FINALIZE_SUMMARY=0 QUIET_SEC_PROMPT=1 MC_RUN_FINALIZE_PROMPTS=0 \
        _finalize_one_source "$d" quiet || true
      [ -n "${FINALIZE_LAST_PENDING:-}" ] && _ABORT_PENDING+=("$FINALIZE_LAST_PENDING")
      _ABORT_BUNDLES+=(${FINALIZE_LAST_SHIP[@]+"${FINALIZE_LAST_SHIP[@]}"})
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
      printf '\n  %s✗ Collector aborted — collected files not bundled (the bundle could not be completed)%s\n' "$C_RED" "$C_RESET"
    else
      printf '\n  %s✓ Collector aborted — nothing had been collected, so no bundle%s\n' "$C_GREEN" "$C_RESET"
    fi
    local _ap
    for _ap in ${_ABORT_PENDING[@]+"${_ABORT_PENDING[@]}"}; do
      printf '  kept in %s — to bundle them, run:\n      %q --attach=%q\n    and pick [6]\n' "$_ap" "$SCRIPT_PATH" "$(cd "$_ap" 2>/dev/null && pwd || echo "$_ap")"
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

_drop_prior_audits() {
  local prior
  for prior in "$1/$2"_*.json; do
    [ -f "$prior" ] && [ "$prior" != "$3" ] || continue
    case "${prior##*/}" in *time_series*) continue ;; esac
    rm -f "$prior"
  done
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

  local f_sec="$out_dir/mysql_security_${host_tag}_${ts}.json"
  printf '\n  %s[2/2]%s running security audit queries…\n' "$C_DIM" "$C_RESET" >&2
  if ! write_security_json "$f_sec.tmp" || ! mv -f "$f_sec.tmp" "$f_sec"; then
    rm -f "$f_sec.tmp"
    printf '  %s✗ security audit failed%s\n' "$C_RED" "$C_RESET" >&2
    return 1
  fi
  _drop_prior_audits "$out_dir" mysql_security "$f_sec"
  local size size_bytes
  size=$(file_size_human "$f_sec")
  size_bytes=$(_file_bytes "$f_sec")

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
  local current_user grantee
  _audit_identity

  local missing=() grants=() err v sys_denied=0 view_rights=0 exec_denied=0
  for v in schema_redundant_indexes schema_auto_increment_columns \
           schema_unused_indexes x\$schema_tables_with_full_table_scans; do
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
    missing+=("sys functions not executable — a sys view the schema audit reads calls one")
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
    printf '  Trigger counts cover only tables where this account has TRIGGER. Zero may mean limited visibility.\n' >&2
    if [ -n "$visible" ]; then
      {
        printf '\n  %s⚠ No global SELECT: the schema audit covers only the schemas this user can see:%s\n' "$C_YELLOW" "$C_RESET"
        printf '      %s\n' "$visible"
        printf '    To cover every schema: %sGRANT SELECT ON *.* TO %s;%s\n\n' "$C_GREEN" "$grantee" "$C_RESET"
      } >&2
    fi
    return 0
  fi

  _missing_grants_box "Schema audit"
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
    _panel_open "$C_RED"
    _panel_row "$C_RED" '  %s⚠ Abort collector?%s' "$C_BOLD" "$C_RESET"
    _panel_row "$C_RED" ''
    _panel_row "$C_RED" '  This stops ALL database activity immediately:'
    _panel_row "$C_RED" '    • running time-series samplers will be killed (SIGTERM)'
    _panel_row "$C_RED" '    • in-flight catalog queries: their mysql client is stopped (SIGTERM)'
    _panel_row "$C_RED" '    • no further queries will be sent to the database'
    _panel_row "$C_RED" ''
    _panel_row "$C_RED" '  The bundle will still be built from whatever was already collected.'
    _panel_row "$C_RED" ''
    _panel_row "$C_RED" '  Use this if the collector is impacting the database.'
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
    _panel_open "$C_CYAN"
    _panel_row "$C_CYAN" '  %sSchema audit%s' "$C_BOLD" "$C_RESET"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  %s⚠%s  Some queries can be slow on large catalogs or busy hosts.' "$C_YELLOW" "$C_RESET"
    _panel_row "$C_CYAN" '     A short timeout may cause queries to be killed before they return'
    _panel_row "$C_CYAN" '     useful results, leaving gaps in the report. If you have seen queries'
    _panel_row "$C_CYAN" '     time out previously, raise the timeout here.'
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  Per-query timeout, in seconds'
    _panel_row "$C_CYAN" '    default %s · range 30 – 1800' "$default_to"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '    [N]      type a number to override   (e.g. 240, 600, 1200)'
    _panel_row "$C_CYAN" '    [Enter]  accept default (%s s)' "$default_to"
    _panel_row "$C_CYAN" '    [c]      cancel — back to main menu'
    _panel_close "$C_CYAN"
  } >&2

  _prompt_int_in_range "  Timeout [${default_to}]: " "$default_to" 30 1800
}

_schema_audit_prompt_rerun() {
  local default_to="${1:-300}"
  local n="${#SCHEMA_AUDIT_QUERY_NAMES[@]}"
  {
    _panel_open "$C_CYAN"
    _panel_row "$C_CYAN" '  %sSchema audit  ·  re-run timed-out / skipped queries%s' "$C_BOLD" "$C_RESET"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  Already collected (%d/%d):' "$SCHEMA_AUDIT_OK_COUNT" "$n"
    _schema_audit_rows "$C_CYAN" ok reused
    local rerun_n=$((n - SCHEMA_AUDIT_OK_COUNT))
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  Will be re-run (%d):' "$rerun_n"
    _schema_audit_rows "$C_CYAN" timeout error skipped
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  Per-query timeout, in seconds  (default %s · range 30 – 1800)' "$default_to"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '    [N]      type a number to override   (e.g. 600, 900, 1200)'
    _panel_row "$C_CYAN" '    [Enter]  accept default (%s s)' "$default_to"
    _panel_row "$C_CYAN" '    [c]      cancel — back to main menu'
    _panel_close "$C_CYAN"
  } >&2

  _prompt_int_in_range "  Timeout [${default_to}]: " "$default_to" 30 1800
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

  local ts file
  ts=$(timestamp)
  file="$out_dir/mysql_schema_${host_tag}_${ts}.json"

  {
    printf '\n  %sRunning schema audit  ·  per-query timeout: %s s%s\n\n' \
      "$C_DIM" "$timeout_sec" "$C_RESET"
  } >&2

  { write_schema_json "$file.tmp" "$timeout_sec" && mv -f "$file.tmp" "$file"; } || {
    rm -f "$file.tmp"
    printf '\n  %s✗ schema audit failed%s\n' "$C_RED" "$C_RESET" >&2
    return 1
  }
  _drop_prior_audits "$out_dir" mysql_schema "$file"

  local f_top="$out_dir/mysql_top_queries_${host_tag}_${ts}.json"
  case "${PERF_SCHEMA_ON:-}" in
    1|ON) printf '  %scapturing top-30 query digests...%s\n' "$C_DIM" "$C_RESET" >&2 ;;
    *)    printf '  %s%-64s %s– skipped (performance_schema OFF)%s\n' "$C_DIM" "top-30 query digests" "$C_DIM" "$C_RESET" >&2 ;;
  esac
  local _top_rc=0 _p
  write_top_queries_json "$f_top" || _top_rc=$?
  if [ "$_top_rc" -eq 0 ]; then
    _drop_prior_audits "$out_dir" mysql_top_queries "$f_top"
  else
    for _p in "$out_dir"/mysql_top_queries_*.json; do
      [ -f "$_p" ] && [ "$_p" != "$f_top" ] || continue
      case "${_p##*/}" in *time_series*) continue ;; esac
      rm -f "$f_top"; break
    done
    if [ -f "$f_top" ]; then
      state_init "$out_dir" 2>/dev/null || true
      local _sid _sh _sb
      _sid="$(state_get session_id)"
      _sh="$(state_get host_used)"; [ -n "$_sh" ] || _sh="${HOSTNAME_FILE:-mysql}"
      _sb="$out_dir/mysql_collector_${_sh}_${_sid}.tar.gz"
      if [ -n "$_sid" ] && [ -f "$_sb" ] \
         && [ "$(tar -tzf "$_sb" 2>/dev/null | grep -c '^mysql_top_queries_' || true)" -gt 0 ]; then
        rm -f "$f_top"
      fi
    fi
  fi

  _schema_audit_record "$out_dir" "$file" "$timeout_sec"
  return 0
}

_schema_audit_record() {
  local out_dir="$1" file="$2" timeout_sec="$3" size size_bytes
  size=$(file_size_human "$file")
  size_bytes=$(_file_bytes "$file")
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
}

_schema_audit_rows() {
  local color="$1" i n="${#SCHEMA_AUDIT_QUERY_NAMES[@]}"
  shift
  for i in "${!SCHEMA_AUDIT_QUERY_NAMES[@]}"; do
    case " $* " in *" ${SCHEMA_AUDIT_QUERY_STATUS[$i]} "*) ;; *) continue ;; esac
    printf '%s┃%s    [%d/%d]  %s\n' "$color" "$C_RESET" \
      "$((i + 1))" "$n" "${SCHEMA_AUDIT_QUERY_LABELS[$i]:-${SCHEMA_AUDIT_QUERY_NAMES[$i]}}"
  done
}

_schema_audit_show_completion() {
  local file="$1" size="$2" prev_timeout="$3"
  local n="${#SCHEMA_AUDIT_QUERY_NAMES[@]}"
  local failed_n=$((SCHEMA_AUDIT_TIMEOUT_COUNT + SCHEMA_AUDIT_ERROR_COUNT + SCHEMA_AUDIT_SKIPPED_COUNT))

  if [ "$failed_n" -eq 0 ]; then
    {
      _panel_open "$C_GREEN"
      _panel_row "$C_GREEN" '  %s✓ Schema audit complete%s' "$C_BOLD" "$C_RESET"
      _panel_row "$C_GREEN" ''
      _panel_row "$C_GREEN" '  Artifact:  %s   %s(%s)%s' "${file##*/}" "$C_DIM" "${size:-?}" "$C_RESET"
      [ "${SCHEMA_AUDIT_PSOFF_COUNT:-0}" -gt 0 ] && \
        _panel_row "$C_GREEN" '  %s%s checks and the top queries skipped: performance_schema is OFF.%s' "$C_DIM" "$SCHEMA_AUDIT_PSOFF_COUNT" "$C_RESET"
      _panel_row "$C_GREEN" '  Will be bundled when you end the collector.'
      _panel_close "$C_GREEN"
    } >&2
    return 0
  fi

  {
    _panel_open "$C_YELLOW"
    _panel_row "$C_YELLOW" '  %s⚠ Schema audit complete  ·  %d / %d queries succeeded%s' "$C_BOLD" "$SCHEMA_AUDIT_OK_COUNT" "$((n - ${SCHEMA_AUDIT_PSOFF_COUNT:-0}))" "$C_RESET"
    [ "${SCHEMA_AUDIT_PSOFF_COUNT:-0}" -gt 0 ] && \
      _panel_row "$C_YELLOW" '  %s(%s more skipped: performance_schema is OFF)%s' "$C_DIM" "$SCHEMA_AUDIT_PSOFF_COUNT" "$C_RESET"
    _panel_row "$C_YELLOW" ''
    if [ "$SCHEMA_AUDIT_TIMEOUT_COUNT" -gt 0 ]; then
      _panel_row "$C_YELLOW" '  Timed out at %s s:' "$prev_timeout"
      _schema_audit_rows "$C_YELLOW" timeout
    fi
    if [ "$SCHEMA_AUDIT_ERROR_COUNT" -gt 0 ]; then
      _panel_row "$C_YELLOW" '  Errored (non-timeout):'
      _schema_audit_rows "$C_YELLOW" error
    fi
    if [ "${SCHEMA_AUDIT_SKIPPED_COUNT:-0}" -gt 0 ]; then
      _panel_row "$C_YELLOW" '  Skipped (Ctrl-C):'
      _schema_audit_rows "$C_YELLOW" skipped
    fi
    _panel_row "$C_YELLOW" ''
    _panel_row "$C_YELLOW" '  The report will show "not collected — query timeout" for these.'
    _panel_row "$C_YELLOW" '  Artifact:  %s   %s(%s)%s' "$file" "$C_DIM" "${size:-?}" "$C_RESET"
    _panel_row "$C_YELLOW" ''
    _panel_row "$C_YELLOW" '    [r]  re-run with a larger timeout (default)'
    _panel_row "$C_YELLOW" '    [b]  accept the partial result, back to main menu'
    _panel_close "$C_YELLOW"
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
            case "${prior##*/}" in *time_series*) continue ;; esac
            if [ -z "$prior_saved" ] && [ -n "$reuse_csv" ] \
               && command -v python3 >/dev/null 2>&1; then
              prior_saved="$out_dir2/.schema_prior_$$.json"
              cp -p "$prior" "$prior_saved" 2>/dev/null || prior_saved=""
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
          { write_schema_json "$file2.tmp" "$picked" && mv -f "$file2.tmp" "$file2"; } || _wsj_rc=$?
          [ "$_wsj_rc" -eq 0 ] || rm -f "$file2.tmp"
          SCHEMA_AUDIT_REUSE_LIST=""
          SCHEMA_AUDIT_PRIOR_FILE=""
          [ -n "$prior_saved" ] && rm -f "$prior_saved"
          if [ "$_wsj_rc" -ne 0 ]; then
            printf '\n  %s✗ schema audit failed%s\n' "$C_RED" "$C_RESET" >&2
            return 1
          fi
          _drop_prior_audits "$out_dir2" mysql_schema "$file2"
          _schema_audit_record "$out_dir2" "$file2" "$picked"
          return $?
          ;;
      esac
      ;;
  esac
}

_SNAP_VARS="CRED_DIR CONN_OVERRIDES CONN_DEFAULTS_FILE CONN_LOGIN_PATH CONN_HOST CONN_PORT CONN_SOCKET CONN_USER CONN_SSL_MODE CONN_SSL_CA CONN_SSL_CERT CONN_SSL_KEY OUTPUT_ROOT OUTPUT_DIR HOSTNAME_FILE HOSTNAME_S SERVER_VERSION VERSION_COMMENT MAJOR MINOR PATCH PERF_SCHEMA_ON SYS_SCHEMA_OK IS_AURORA AURORA_VERSION STATE_FILE"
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
# shellcheck disable=SC2034
_clear_connection() {
  CRED_DIR=""; CONN_OVERRIDES=" "; CONN_DEFAULTS_FILE=""; CONN_LOGIN_PATH=""; CONN_HOST=""; CONN_PORT=""
  CONN_SOCKET=""; CONN_USER=""; CONN_SSL_MODE=""; CONN_SSL_CA=""; CONN_SSL_CERT=""; CONN_SSL_KEY=""
}

prompt_audits_choice() {
  local sec="${STATE_SECURITY_COMPLETED_AT:-}" sch="${STATE_SCHEMA_AUDIT_COMPLETED_AT:-}" ans
  local sec_txt="not run yet" sch_txt="not run yet"
  [ -n "$sec" ] && sec_txt="last run $(_fmt_local_ts "$sec")"
  [ -n "$sch" ] && sch_txt="last run $(_fmt_local_ts "$sch")"
  {
    _panel_open "$C_CYAN"
    _panel_row "$C_CYAN" '  %sAudits%s' "$C_BOLD" "$C_RESET"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '  Security  %s' "$sec_txt"
    _panel_row "$C_CYAN" '  Schema    %s' "$sch_txt"
    _panel_row "$C_CYAN" ''
    _panel_row "$C_CYAN" '    [a]  both, security first (default)'
    _panel_row "$C_CYAN" '    [1]  security audit only'
    _panel_row "$C_CYAN" '    [2]  schema audit only'
    _panel_row "$C_CYAN" '    [c]  cancel — back to main menu'
    _panel_close "$C_CYAN"
  } >&2
  read -r -p "  Choice [a]: " ans || { echo >&2; ans=c; }
  case "${ans:-a}" in
    a|A) echo "both" ;;
    1)   echo "security" ;;
    2)   echo "schema" ;;
    *)   printf '  %s(cancelled)%s\n' "$C_DIM" "$C_RESET" >&2; echo "cancel" ;;
  esac
}

interactive_menu() {
  DEFER_BUNDLE=1

  local choice
  while true; do
    RERUN_PENDING=0; RERUN_NOTE=""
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
          printf '  Wait for the sampler to finish, or end it with [6].\n' >&2
          press_enter
          continue
        fi
        state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
        local _ot_pid
        _ot_pid="$(state_get one_time_pair_pid 2>/dev/null || true)"
        if ! { [ -n "$_ot_pid" ] && collector_pid "$_ot_pid"; } \
           && ! { [ -d "${OUTPUT_DIR:-$PWD}/snap1" ] && [ -z "$(state_get one_time_completed_at)" ]; }; then
          confirm_rerun one_time
        fi
        local _oa_rc=0
        handle_oneshot_action || _oa_rc=$?
        [ "$_oa_rc" -eq 2 ] || press_enter
        ;;
      audits)
        local _aud _rc=0
        _aud=$(prompt_audits_choice)
        [ "$_aud" = "cancel" ] && continue
        echo "" >&2
        if [ "$_aud" != "schema" ]; then
          run_security_audit || printf '%s(security audit not completed)%s\n' "$C_YELLOW" "$C_RESET" >&2
        fi
        if [ "$_aud" != "security" ]; then
          run_schema_audit || _rc=$?
          case "$_rc" in
            0|2|3) ;;
            *) printf '%s(schema audit not completed)%s\n' "$C_YELLOW" "$C_RESET" >&2 ;;
          esac
        fi
        [ "$_aud" = "schema" ] && [ "$_rc" -ge 2 ] && continue
        press_enter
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
        if [ -n "$_tp_pid" ] && collector_pid "$_tp_pid"; then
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
            _panel_open "$C_YELLOW"
            _panel_row "$C_YELLOW" '  %s⚠ Paired one-time check is waiting for snap 2%s' "$C_BOLD" "$C_RESET"
            _panel_row "$C_YELLOW" ''
            _panel_row "$C_YELLOW" '  Snap 1 taken %s ago · snap 2 due in %s' \
              "$(_fmt_seconds_short "$_tp_el")" "$(_fmt_seconds_short "$_tp_rem")"
            printf '%s┃%s  Time-series sampling can'\''t start while it waits.\n' "$C_YELLOW" "$C_RESET"
            _panel_row "$C_YELLOW" ''
            _panel_row "$C_YELLOW" '    [e]  end now — take snap 2 and build the bundle'
            _panel_row "$C_YELLOW" '    [c]  cancel — keep waiting (default)'
            _panel_close "$C_YELLOW"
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
        confirm_rerun time_series
        if prompt_timeseries_config; then
          if launch_background_sampler "$INTERVAL_RAW" "$DURATION_RAW"; then
            _apply_rerun_removal
          else
            printf '%s(failed to start background sampler)%s\n' "$C_RED" "$C_RESET" >&2
          fi
          press_enter
        else
          echo "(cancelled)" >&2
        fi
        ;;
      status)
        show_server_info
        show_recent_runs
        press_enter
        ;;
      targets)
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
            if grep -qFx "$_r_bn" <<< "$_r_bn_dups"; then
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
                if [ -n "$_r_pp" ] && collector_pid "$_r_pp"; then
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
            _panel_open "$C_CYAN"
            _panel_row "$C_CYAN" '  %sTargets%s' "$C_BOLD" "$C_RESET"
            _panel_row "$C_CYAN" ''
            _panel_row "$C_CYAN" '  Saved sessions — type a number to switch:'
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
                _r_mt="$(_dir_mtime "$_r_sf")"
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
              _panel_row "$C_CYAN" '    [%d] %s%-*s%s  %-12s %-22s %s' "$((_r_i + 1))" "$C_BOLD" "$_r_w" "$_r_host" "$C_RESET" "${_r_user:--}" "$_r_age" \
                "${_r_work:-${_r_statuses[$_r_i]}}"
              if [ "$(printf '%s' "$_r_hosts" | grep -cxF "$_r_host")" -gt 1 ]; then
                _panel_row "$C_CYAN" '        %s%s%s' "$C_DIM" "${_r_sources[$_r_i]}" "$C_RESET"
              fi
            done
            _panel_row "$C_CYAN" ''
          } >&2
        else
          {
            _panel_open "$C_CYAN"
            _panel_row "$C_CYAN" '  %sTargets%s' "$C_BOLD" "$C_RESET"
            _panel_row "$C_CYAN" ''
          } >&2
        fi
        {
          _panel_row "$C_CYAN" '    [n]  connect to a new target — this one keeps running'
          _panel_row "$C_CYAN" '    [f]  finish this target (build its bundle), then connect to a new one'
          _panel_row "$C_CYAN" '    [c]  cancel'
          _panel_close "$C_CYAN"
        } >&2
        local _r_pick
        read -r -p "  Pick: " _r_pick || true
        case "${_r_pick:-c}" in
          c|C)
            printf '  %s(cancelled)%s\n' "$C_DIM" "$C_RESET" >&2
            continue
            ;;
          n|N)
            local _aas_rc=0
            add_another_source || _aas_rc=$?
            [ "$_aas_rc" -eq 2 ] || press_enter
            continue
            ;;
          f|F) ;;
          *)
            if ! grep -Eq '^[0-9]+$' <<< "$_r_pick"; then
              printf '  %s(unrecognized — type a number from the list, [n], [f] or [c])%s\n' "$C_YELLOW" "$C_RESET" >&2
              continue
            fi
            if [ "$_r_pick" -lt 1 ] || [ "$_r_pick" -gt "${#_r_sources[@]}" ] || [ "${#_r_sources[@]}" -lt 2 ]; then
              printf '  %s(out of range)%s\n' "$C_YELLOW" "$C_RESET" >&2
              continue
            fi
            _apply_source_switch "${_r_sources[$((10#$_r_pick - 1))]}" || true
            continue
            ;;
        esac
        scan_output_dir
        state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
        local _sw_pair_pid _sw_pair_done=0
        _sw_pair_pid="$(state_get one_time_pair_pid 2>/dev/null || true)"
        if [ -n "$_sw_pair_pid" ] && collector_pid "$_sw_pair_pid"; then
          case "$(prompt_pair_early_finalize_confirm)" in
            take_now)
              if pair_finalize_now; then
                _sw_pair_done=1
              else
                printf '%s(pair finalize encountered errors — continuing)%s\n' "$C_YELLOW" "$C_RESET" >&2
              fi
              scan_output_dir
              ;;
            *)
              printf '  %s(cancelled — staying on the current target; the pair keeps running)%s\n' \
                "$C_DIM" "$C_RESET" >&2
              continue
              ;;
          esac
        elif [ -d "${OUTPUT_DIR:-$PWD}/snap1" ] && [ -z "$(state_get one_time_completed_at 2>/dev/null || true)" ]; then
          case "$(prompt_pair_early_finalize_confirm dead)" in
            take_now)
              if pair_finalize_now; then
                _sw_pair_done=1
              else
                printf '%s(pair recovery encountered errors — continuing)%s\n' "$C_YELLOW" "$C_RESET" >&2
              fi
              scan_output_dir
              ;;
            *)
              printf '  %s(cancelled — staying on the current target; snap 1 is kept)%s\n' \
                "$C_DIM" "$C_RESET" >&2
              continue
              ;;
          esac
        fi
        local target_pid="${ACTIVE_PID:-}"
        local target_ndjson="${ACTIVE_RUN_NDJSON:-}"

        local needs_finalize=0 cur_dir="${OUTPUT_DIR:-$PWD}"
        if [ -n "$target_pid" ] || _source_has_finalize_work "$cur_dir"; then
          needs_finalize=1
        fi

        if [ "$needs_finalize" = "1" ]; then
          {
            _panel_open "$C_YELLOW"
            _panel_row "$C_YELLOW" '  %s⚠ Switching target will finalize the current session first.%s' "$C_BOLD" "$C_RESET"
            _panel_row "$C_YELLOW" ''
            if [ -n "$target_pid" ]; then
              local sc="0"
              [ -n "$target_ndjson" ] && [ -f "$target_ndjson" ] && \
                sc=$(wc -l < "$target_ndjson" 2>/dev/null | tr -d ' ')
              _panel_row "$C_YELLOW" '  Active sampler pid %s will be stopped (SIGTERM)' "$target_pid"
              _panel_row "$C_YELLOW" '  and the time-series bundle will be saved (%s samples so far).' "$sc"
            fi
            _panel_row "$C_YELLOW" '  Collected files (one-time checks, audits) will be bundled.'
            _panel_row "$C_YELLOW" ''
            _panel_row "$C_YELLOW" '  Then you will go through the connection wizard for the new target.'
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
              _stop_sampler "$target_pid"
              printf '  %s✓ sampler stopped%s\n' "$C_GREEN" "$C_RESET" >&2
            else
              printf '\n  %s✓ sampler had already completed; bundle is on disk%s\n' "$C_GREEN" "$C_RESET" >&2
            fi
          fi

          _finalize_one_source "$cur_dir" quiet || true
          if [ -n "${FINALIZE_LAST_PENDING:-}" ] || _source_has_finalize_work "$cur_dir"; then
            printf '  %s✗ the current target could not be bundled — staying on it%s\n' "$C_RED" "$C_RESET" >&2
            continue
          fi
        fi

        if [ "$_sw_pair_done" = 1 ]; then
          local _sw_pb
          _sw_pb="$(state_get last_bundle 2>/dev/null || true)"
          if [ -n "$_sw_pb" ] && [ -f "$_sw_pb" ] \
             && { [ "$needs_finalize" != 1 ] || [[ " ${FINALIZE_LAST_SHIP[*]-} " != *" $_sw_pb "* ]]; }; then
            _print_ship "$_sw_pb"
          fi
        fi

        _snapshot_target
        _clear_connection
        OUTPUT_ROOT=""
        OUTPUT_DIR=""
        connection_wizard || { _restore_target; printf '%swizard failed; staying connected to prior target%s\n' "$C_RED" "$C_RESET" >&2; continue; }
        hydrate_conn_host_from_defaults
        if ! run_capability_probe; then
          _restore_target
          printf '%scould not connect — staying connected to prior target%s\n' "$C_RED" "$C_RESET" >&2
          continue
        fi
        preflight_check || { _restore_target; printf '%sunsupported server — staying connected to prior target%s\n' "$C_RED" "$C_RESET" >&2; continue; }
        prompt_output_dir || { _restore_target; printf '%soutput-dir setup failed — staying connected to prior target%s\n' "$C_RED" "$C_RESET" >&2; continue; }
        apply_source_subdir || { _restore_target; printf '%scould not set up source subdir — staying connected to prior target%s\n' "$C_RED" "$C_RESET" >&2; continue; }
        _persist_connection_state
        if [ -n "${_SNAP_CRED_DIR:-}" ] && [ "$_SNAP_CRED_DIR" != "${CRED_DIR:-}" ] && [ -d "$_SNAP_CRED_DIR" ]; then
          rm -rf "$_SNAP_CRED_DIR"
        fi
        ;;
      finish)
        populate_menu_metadata
        if [ "${MENU_END_IDLE:-0}" = "1" ]; then
          MENU_NOTICE="Nothing to finalize yet — run [1]–[3] first."
          continue
        fi
        state_init "${OUTPUT_DIR:-$PWD}" 2>/dev/null || true
        local _pair_pid _pair_snap1
        _pair_pid="$(state_get one_time_pair_pid 2>/dev/null || true)"
        _pair_snap1="${OUTPUT_DIR:-$PWD}/snap1"
        local _pair_asked=0 _pa_rc=0
        if [ -n "$_pair_pid" ] && collector_pid "$_pair_pid"; then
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
        [ "$_fin_rc" -eq 2 ] && continue
        if [ "$_fin_rc" -eq 0 ] && [ -z "${FINALIZE_LAST_PENDING:-}" ] \
           && ! any_source_has_live_sampler && ! _any_finalize_work; then
          return 0
        fi
        press_enter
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
            _panel_open "$C_YELLOW"
            _panel_row "$C_YELLOW" '  %sNothing collected this session%s' "$C_BOLD" "$C_RESET"
            _panel_row "$C_YELLOW" ''
            _panel_row "$C_YELLOW" '  Output dir: %s%s%s' "$C_DIM" "$out_dir" "$C_RESET"
            _panel_row "$C_YELLOW" ''
            _panel_row "$C_YELLOW" '  %s[c]%s clean up and quit — remove the empty output dir' "$C_BOLD" "$C_RESET"
            _panel_row "$C_YELLOW" '  %s[s]%s save and quit — keep the dir so you can re-attach later' "$C_BOLD" "$C_RESET"
            _panel_row "$C_YELLOW" '  %s[b]%s back to main menu (default)' "$C_BOLD" "$C_RESET"
            _panel_close "$C_YELLOW"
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
            _panel_open "$C_YELLOW"
            if [ "$ACTIVE_RUN_KIND" = "pair" ]; then
              _panel_row "$C_YELLOW" '  %s⚠ Pair finalizer still running%s' "$C_BOLD" "$C_RESET"
            else
              _panel_row "$C_YELLOW" '  %s⚠ Background sampler still running%s' "$C_BOLD" "$C_RESET"
            fi
            _panel_row "$C_YELLOW" ''
            printf '%s┃%s  %spid%s             %s\n'  "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$ACTIVE_PID"
            if [ "$ACTIVE_RUN_KIND" = "pair" ]; then
              printf '%s┃%s  %ssnap 1 taken%s    %s\n'  "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$ACTIVE_RUN_STARTED"
            else
              printf '%s┃%s  %ssamples so far%s  %s\n'  "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$samples"
            fi
            printf '%s┃%s  %soutput dir%s      %s\n'  "$C_YELLOW" "$C_RESET" "$C_DIM" "$C_RESET" "$out_dir"
            printf '%s┗%s┛%s\n\n' "$C_YELLOW" "$RULE" "$C_RESET"

            if [ "$ACTIVE_RUN_KIND" = "pair" ]; then
              printf '  %sRe-attach and use [2] to take snap 2 early, or [6] to finalize now.%s\n' "$C_DIM" "$C_RESET"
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
            _panel_open "$C_YELLOW"
            _panel_row "$C_YELLOW" '  %sQuit — unbundled data on disk%s' "$C_BOLD" "$C_RESET"
            _panel_row "$C_YELLOW" ''
            _panel_row "$C_YELLOW" '  Inventory:'
            _panel_row "$C_YELLOW" '    %s Time-series       %s' "$_g_ts"  "$_ts_status"
            _panel_row "$C_YELLOW" '    %s One-time checks   %s' "$_g_one" "$_one_status"
            _panel_row "$C_YELLOW" '    %s Security audit    %s' "$_g_sec" "$_sec_status"
            _panel_row "$C_YELLOW" '    %s Schema audit      %s' "$_g_sch" "$_sch_status"
            _panel_row "$C_YELLOW" ''
            _panel_row "$C_YELLOW" '  Output dir: %s%s%s' "$C_DIM" "$out_dir" "$C_RESET"
            _panel_row "$C_YELLOW" ''
            _panel_row "$C_YELLOW" '  %s[f]%s finalize now and quit — build bundle, ship for analysis' "$C_BOLD" "$C_RESET"
            _panel_row "$C_YELLOW" '  %s[s]%s save state and quit — re-attach later to add data or finalize' "$C_BOLD" "$C_RESET"
            _panel_row "$C_YELLOW" '  %s[b]%s back to main menu (default)' "$C_BOLD" "$C_RESET"
            _panel_close "$C_YELLOW"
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
  _cipher=$(mysql_query "SHOW SESSION STATUS LIKE 'Ssl_cipher'" 2>/dev/null | awk '{print $2}') || _cipher=""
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
  state_init "$OUTPUT_DIR" || return 1
  state_set \
    "conn_host=${CONN_HOST:-}" \
    "conn_port=${CONN_PORT:-}" \
    "conn_user=${CONN_USER:-}" \
    "conn_socket=${CONN_SOCKET:-}" \
    "conn_ssl_mode=${CONN_SSL_MODE:-}" \
    "conn_ssl_ca=${CONN_SSL_CA:-}" \
    "redact=${REDACT:-0}"
}

main() {
  parse_args "$@" || exit 1
  if [ "$MODE" = pair-finalizer ] && [ -n "${PAIR_PIDFILE:-}" ] &&
     [ "$CONN_DEFAULTS_FILE" = "${PAIR_PIDFILE%/*}/auth.cnf" ]; then
    PAIR_CLEANUP_DIR="${PAIR_PIDFILE%/*}"
    PAIR_CLEANUP_PIDFILE="$PAIR_PIDFILE"
    trap '_pair_finalizer_cleanup' EXIT
  elif [ "$CLEANUP_SELF_CRED" = 1 ]; then
    trap '_cleanup_child_cred' EXIT
  fi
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
        pair_dir="$(find_pair_dir_for_pid "$ATTACH_PID" 2>/dev/null)" || pair_dir=""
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
      dir=$(cd "$dir" && pwd) || exit 1
      sjson="$dir/.collector_state.json"
      if ! _load_saved_target "$dir"; then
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

  [ "${MODE:-}" = pair-finalizer ] || _persist_connection_state || {
    echo "Cannot save connection state in $OUTPUT_DIR" >&2
    exit 1
  }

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
