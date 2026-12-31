#!/usr/bin/env bash
if [ "${BASH_VERSINFO:-0}" -lt 4 ] 2>/dev/null; then
  echo "mongodb_collector: needs bash 4 or later (this shell: ${BASH_VERSION:-not bash}). On macOS: brew install bash, then run it with that bash." >&2
  return 1 2>/dev/null || exit 1
fi
set -uo pipefail
umask 077

COLLECTOR_VERSION="1.0.0"
MC_KIND="mongodb"
MONGOSH="${MONGOSH:-mongosh}"

SELF="$0"; case "$SELF" in /*) ;; *) SELF="$(pwd)/$SELF" ;; esac

if [ -z "${NO_COLOR:-}" ] && [ -t 2 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_CYAN=$'\033[36m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""
fi
RULE="────────────────────────────────────────────────────────────"

CONN_URI=""
CONN_URI_FILE=""
CONN_HOST=""
CONN_PORT=""
CONN_USER=""
CONN_PWD=""
CONN_AUTHDB="admin"
CONN_AUTHMECH=""
CONN_REPLSET=""
CONN_TLS=0
CONN_TLS_CA=""
CONN_TLS_ALLOW_INVALID=0
MODE=""
INTERVAL="60s"
DURATION=""
OUTPUT_ROOT=""
IGNORE_USERS=""
SKIP_MISSING_TOOLS=0
COLLECT_HOST_FACTS=0
ALL_MEMBERS=0
ALL_MEMBERS_SET=0
ATTACH_PID=""
REDACT=0
HELP_SHOWN=0
JS_TIMEOUT=1800
SCHEMA_MAX_COLLECTIONS=2000
OS_NDJSON_MAX=268435456
TS_STOP=0
TS_BUNDLES=""

OS_TOOLS_PRESENT=()
OS_REMOTE=0
MEMBER_NAME=""
AUTH_DB=""
SYS_BLOCK=/sys/block
OS_TOOLS_MISSING=()
OS_PIDS=()
SAMPLER_PIDS=()
PAIR_STOP=0
FINALIZED=0

SERVER_VERSION=""
SERVER_MAJOR=0
HOSTNAME_S=""
TOPOLOGY=""
STORAGE_ENGINE=""
AUTH_ENABLED=""
FCV=""
IS_ATLAS="false"

MDB_URI=""
MDB_TMP=""

DEFAULT_IGNORE_USERS="__system,mms-automation,mms-monitoring-agent,mms-backup-agent"

to_seconds() {
  local spec="$1" n unit
  [ -z "$spec" ] && { echo ""; return 0; }
  if [[ "$spec" =~ ^([0-9]+)([smh]?)$ ]]; then
    n="$(( 10#${BASH_REMATCH[1]} ))"; unit="${BASH_REMATCH[2]:-s}"
    case "$unit" in
      s) echo "$n" ;;
      m) echo $(( n * 60 )) ;;
      h) echo $(( n * 3600 )) ;;
    esac
  else
    echo "__invalid__"
  fi
}

fmt_seconds() {
  local s="${1:-}"; [ -z "$s" ] && { echo ""; return; }
  local h=$(( s / 3600 )) m=$(( (s % 3600) / 60 )) sec=$(( s % 60 )) out=""
  [ "$h" -gt 0 ] && out="${out}${h}h"
  [ "$m" -gt 0 ] && out="${out}${m}m"
  { [ "$sec" -gt 0 ] || [ -z "$out" ]; } && out="${out}${sec}s"
  echo "$out"
}

urlencode() {
  local LC_ALL=C s="$1" out="" c i
  for (( i = 0; i < ${#s}; i++ )); do
    c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9.~_-]) out+="$c" ;;
      *) printf -v c '%%%02X' "'$c"; out+="$c" ;;
    esac
  done
  printf '%s' "$out"
}

sanitize_tag() {
  local s="$1"
  s="${s//[^a-zA-Z0-9._-]/_}"
  echo "${s:-mongodb}"
}

print_help() {
  local B="$C_BOLD" D="$C_DIM" C="$C_CYAN" G="$C_GREEN" N="$C_RESET"
  cat <<EOF
${C}${RULE}${N}
  ${B}MongoDB Health-Check Collector${N}  ${D}(2026 build)${N}
  ${D}A read-only audit collector for MongoDB 6.0 / 7.0 / 8.0 / 9.0 (via mongosh)${N}
${C}${RULE}${N}

${B}WHAT IT DOES${N}
  Connects to a MongoDB server, reads diagnostic data (no writes), and packages
  it into a single ${G}.tar.gz${N} for review by the matching report builder.

  Interactive (menu):   ${B}./mongodb_collector.sh${N}
  One-time snapshot:    ${B}./mongodb_collector.sh --mode=oneshot --uri="mongodb://..."${N}
  Time-series sampling: ${B}./mongodb_collector.sh --mode=timeseries --interval=30s --duration=1h --uri="..."${N}

${B}CONNECTION${N} (precedence: --uri > --uri-file > --host/--user > interactive wizard)
    --uri=URI               Full connection string (mongodb:// or mongodb+srv://)
    --uri-file=PATH         File (chmod 600) containing the URI
    --host=HOST             Host (default 127.0.0.1)
    --port=PORT             Port (default 27017)
    --user=USER             Username (password via ${G}MDB_PWD${N} env or prompt)
    --auth-db=DB            Authentication database (default admin)
    --auth-mech=MECH        SCRAM-SHA-256 | SCRAM-SHA-1 | ... (for MONGODB-X509 use
                            --uri with tlsCertificateKeyFile=PATH)
    --replica-set=NAME      Replica set name
    --tls                   Enable TLS
    --tls-ca-file=PATH      CA file for TLS
    --tls-allow-invalid     Allow invalid certificates/hostnames

${B}MODE / SAMPLING${N}
    --mode=oneshot|pair|timeseries|security|schema   Skip the menu
    --interval=SPEC         Sample interval (default 60s; range 20s..10m)
    --duration=SPEC         timeseries: total run time (default unbounded).
                            pair: wait between the two snapshots (default 24h; 1m to 7d)
    --attach=PID            Finalize an in-flight pair now (take snapshot 2),
                            or recover one whose finalizer died; or stop a
                            running time-series and write its bundle.
    ${D}timeseries${N} samples in a ${D}detached${N} runner: closing the terminal or
    losing SSH does not stop it. Ctrl-C stops and finalizes; otherwise it ends
    after ${D}--duration${N} or when you run ${G}--attach=PID${N}.
    ${D}pair${N} takes snapshot 1, then a ${D}detached${N} process takes snapshot 2 after
    ${D}--duration${N} and writes the bundle — so the report shows accurate per-second
    rates (vs a single oneshot's uptime-averaged counters). You may quit after
    it starts; finalize early / on return with ${G}--attach=PID${N}.
    --all-members           Discover the replica set from --uri and collect
                            DATABASE metrics from every member reachable from
                            this host (oneshot/pair/timeseries). OS metrics/host-facts
                            are NOT collected in this mode — run the collector on
                            each host for those. This is the default when the
                            URI points at a replica set with more than one member.
    --this-server-only      Collect only the server the URI connects to (with
                            its OS metrics and host-facts when that server runs
                            on this machine). Use it to keep the single-server
                            run on a replica-set node.

${B}OUTPUT${N}
    --output-dir=PATH       Bundle output directory (default \$PWD)
    --ignore-users=CSV      Extra users excluded from the security audit
    --redact                Replace host names (this server, replica-set members,
                            URI seeds, bind addresses) with host-<hash> and
                            replica-set names with rs-<hash> in every bundle
                            file and in the bundle file name. The hash is
                            salted per output folder (salt kept in .collector_state,
                            never bundled). Not replaced: user and role names,
                            database and collection names, file paths, and other
                            text that is not a host name of the deployment.
    --js-timeout=TIME       Stop any one collection step that runs longer than
                            TIME (default 30m; e.g. 1800, 45m, 2h)
    --schema-max-collections=N
                            Schema audit: look at no more than N collections per
                            pass (default 2000); the rest are counted as skipped
    --skip-missing-tools    Proceed non-interactively even if optional OS-metric
                            tools (iostat/vmstat/free) are missing
    --collect-host-facts    Force on-host facts (ulimits/df/os-release/NUMA) in
                            oneshot even when the server is not on this machine
                            (Linux only; auto-enabled when it is)
    -h, --help              Show this help

${B}OPTIONAL OS-METRIC TOOLS${N} (sampled during time-series when present)
    ${G}iostat${N}  disk I/O charts        (package: sysstat)
    ${G}vmstat${N}  CPU / swap charts      (package: procps / procps-ng)
    ${G}free${N}    memory charts          (package: procps / procps-ng)
    Missing tools are reported at startup; their charts are simply omitted.

${B}ENVIRONMENT${N}
    ${G}MDB_PWD${N}                 Password for --user (avoid on shared shells)
    A password inside ${G}--uri${N} is visible in the process list (ps); prefer
    ${G}--uri-file${N} (chmod 600) or ${G}--user${N} + ${G}MDB_PWD${N}/prompt.
    ${G}MONGOSH${N}                 mongosh binary (default: mongosh in PATH)
    ${G}NO_COLOR${N}                Disable ANSI colors
EOF
}

expand_tilde() {
  # shellcheck disable=SC2088
  case "$1" in
    "~")   printf '%s' "$HOME" ;;
    "~/"*) printf '%s/%s' "$HOME" "${1#\~/}" ;;
    *)     printf '%s' "$1" ;;
  esac
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --uri=*)             CONN_URI="${1#--uri=}" ;;
      --uri-file=*)        CONN_URI_FILE="$(expand_tilde "${1#--uri-file=}")" ;;
      --host=*)            CONN_HOST="${1#--host=}" ;;
      --port=*)            CONN_PORT="${1#--port=}" ;;
      --user=*)            CONN_USER="${1#--user=}" ;;
      --auth-db=*)         CONN_AUTHDB="${1#--auth-db=}" ;;
      --auth-mech=*)       CONN_AUTHMECH="${1#--auth-mech=}" ;;
      --replica-set=*)     CONN_REPLSET="${1#--replica-set=}" ;;
      --tls)               CONN_TLS=1 ;;
      --tls-ca-file=*)     CONN_TLS_CA="$(expand_tilde "${1#--tls-ca-file=}")"; CONN_TLS=1 ;;
      --tls-allow-invalid) CONN_TLS_ALLOW_INVALID=1; CONN_TLS=1 ;;
      --mode=*)            MODE="${1#--mode=}" ;;
      --interval=*)        INTERVAL="${1#--interval=}" ;;
      --duration=*)        DURATION="${1#--duration=}" ;;
      --output-dir=*)      OUTPUT_ROOT="$(expand_tilde "${1#--output-dir=}")" ;;
      --ignore-users=*)    IGNORE_USERS="${1#--ignore-users=}" ;;
      --skip-missing-tools) SKIP_MISSING_TOOLS=1 ;;
      --collect-host-facts) COLLECT_HOST_FACTS=1 ;;
      --all-members)        ALL_MEMBERS=1; ALL_MEMBERS_SET=1 ;;
      --this-server-only)   ALL_MEMBERS=0; ALL_MEMBERS_SET=1 ;;
      --attach=*)          ATTACH_PID="${1#--attach=}" ;;
      --redact)            REDACT=1 ;;
      --js-timeout=*)      JS_TIMEOUT="$(to_seconds "${1#--js-timeout=}")"
                           case "$JS_TIMEOUT" in ''|0|__invalid__)
                             echo "mongodb_collector: --js-timeout needs a time such as 1800, 30m or 1h" >&2; return 1 ;; esac ;;
      --schema-max-collections=*) SCHEMA_MAX_COLLECTIONS="${1#--schema-max-collections=}"
                           [[ "$SCHEMA_MAX_COLLECTIONS" =~ ^[1-9][0-9]*$ ]] || {
                             echo "mongodb_collector: --schema-max-collections needs a whole number above 0" >&2; return 1; } ;;
      -h|--help)           print_help; HELP_SHOWN=1; return 0 ;;
      *) echo "mongodb_collector: unknown argument: $1" >&2; return 1 ;;
    esac
    shift
  done
}

setup_tmp() {
  MDB_TMP="$(mktemp -d -t mongodb_collector.XXXXXX)" || {
    echo "mongodb_collector: cannot create temp dir" >&2; return 1; }
  chmod 700 "$MDB_TMP"
  set_default_traps
}

on_signal() { cleanup; exit "$1"; }
set_default_traps() {
  trap cleanup EXIT
  trap 'on_signal 130' INT
  trap 'on_signal 143' TERM
  trap 'on_signal 129' HUP
}

cleanup() {
  [ -n "$MDB_TMP" ] && [ -d "$MDB_TMP" ] && rm -rf "$MDB_TMP"
}

build_uri() {
  if [ -n "$CONN_URI" ]; then MDB_URI="$CONN_URI"; return 0; fi
  if [ -n "$CONN_URI_FILE" ]; then
    [ -f "$CONN_URI_FILE" ] || { echo "mongodb_collector: uri-file not found: $CONN_URI_FILE" >&2; return 1; }
    MDB_URI="$(tr -d '\r\n' < "$CONN_URI_FILE")"; return 0
  fi
  parse_uri "${CONN_HOST:-127.0.0.1}"
  [ ${#URI_HOSTS[@]} -gt 0 ] || URI_HOSTS=(127.0.0.1)
  local host hport seed h seeds=()
  host="$(hp_host "${URI_HOSTS[0]}")"
  for seed in "${URI_HOSTS[@]}"; do
    hport="$(hp_port_raw "$seed")"
    case "$hport" in *[!0-9]*)
      echo "mongodb_collector: --host port must be a number: $seed" >&2; return 1 ;; esac
    if [ -n "$hport" ] && [ -n "$CONN_PORT" ] && [ "$CONN_PORT" != "$hport" ]; then
      echo "mongodb_collector: --host has port $hport but --port is $CONN_PORT; give the port once" >&2; return 1
    fi
    h="$(hp_host "$seed")"
    case "$h" in *:*) h="[$h]" ;; esac
    seeds+=("$h:${hport:-${CONN_PORT:-27017}}")
  done
  local cred=""
  if [ -n "$CONN_USER" ]; then
    cred="$(urlencode "$CONN_USER")"
    [ -n "$CONN_PWD" ] && cred="${cred}:$(urlencode "$CONN_PWD")"
    cred="${cred}@"
  fi
  local opts=()
  [ -n "$CONN_AUTHDB" ]   && opts+=("authSource=$(urlencode "$CONN_AUTHDB")")
  [ -n "$CONN_AUTHMECH" ] && opts+=("authMechanism=$(urlencode "$CONN_AUTHMECH")")
  [ -n "$CONN_REPLSET" ]  && opts+=("replicaSet=$(urlencode "$CONN_REPLSET")")
  [ "$CONN_TLS" = "1" ]   && opts+=("tls=true")
  [ -n "$CONN_TLS_CA" ]   && opts+=("tlsCAFile=$(urlencode "$CONN_TLS_CA")")
  [ "$CONN_TLS_ALLOW_INVALID" = "1" ] && opts+=("tlsAllowInvalidCertificates=true" "tlsAllowInvalidHostnames=true")
  opts+=("serverSelectionTimeoutMS=30000")
  local q=""
  if [ ${#opts[@]} -gt 0 ]; then local IFS='&'; q="/?${opts[*]}"; fi
  if is_atlas_host "$host"; then
    MDB_URI="mongodb+srv://${cred}${host}${q}"
  else
    MDB_URI="mongodb://${cred}$(IFS=,; echo "${seeds[*]}")${q}"
  fi
}

mdb_prelude() {
  cat <<'JS'
const __uri = process.env.MDB_URI;
const conn = new Mongo(__uri);
const admin = conn.getDB("admin");
const db = admin;
function OUT(o) { print(EJSON.stringify(o, { relaxed: true })); }
function TRY(fn, fallback) { try { const r = fn(); return r; } catch (e) { DENIED(e); return (fallback !== undefined) ? fallback : { error: String(e.message || e) }; } }
function DENIED(e) {
  const m = String((e && e.message) || e);
  if (!(e && e.code === 13) && !/not authorized|Unauthorized/.test(m)) return;
  const c = m.match(/not authorized on (\S+) to execute command \{ ?([A-Za-z0-9_$]+)/);
  try { if (process.env.MDB_DENIED_FILE)
    require("fs").appendFileSync(process.env.MDB_DENIED_FILE, (c ? c[2] + " on " + c[1] : m.slice(0, 120)) + "\n"); } catch (x) {}
}
function EDITION(bi) {
  bi = bi || {};
  const mods = Array.isArray(bi.modules) ? bi.modules : [];
  const pf = Array.isArray(bi.perconaFeatures) ? bi.perconaFeatures : null;
  const name = bi.psmdbVersion ? "percona" : (mods.indexOf("enterprise") >= 0 ? "enterprise" : (bi.version ? "community" : null));
  return { name: name, modules: mods,
    audit_available: name === "enterprise" || (name === "percona" && (!pf || pf.indexOf("Auditing") >= 0)) };
}
JS
}

mdb_run_js() {
  local body; body="$(cat)"
  local err="$MDB_TMP/mongosh.err" f
  _trim_err "$err"
  f="$(mktemp "$MDB_TMP/prod.XXXXXX")" || return 1
  { printf 'setTimeout(() => { try { require("fs").writeSync(2, "mongodb_collector: step timed out after %ss\\n"); } catch (e) {} process.exit(124); }, %s).unref();\n' \
      "$JS_TIMEOUT" "$(( JS_TIMEOUT * 1000 ))"
    printf '%s\n' 'function PROGRESS(m) { try { require("fs").writeSync(3, m); } catch (e) {} }'
    mdb_prelude; printf '%s\n' "$body"; } > "$f"
  MDB_URI="$MDB_URI" MDB_DENIED_FILE="$MDB_TMP/denied" "$MONGOSH" --nodb --quiet --file "$f" 3>&2 2>>"$err"
  local rc=$?
  rm -f "$f"
  if [ "$rc" -eq 124 ]; then
    printf '{"error": "timed out after %ss (--js-timeout)"}\n' "$JS_TIMEOUT"
    echo "${C_YELLOW}mongodb_collector: a collection step timed out after ${JS_TIMEOUT}s (--js-timeout)${C_RESET}" >&2
  fi
  return $rc
}

_trim_err() {
  local f="$1" sz
  [ -f "$f" ] || return 0
  sz="$(wc -c < "$f" 2>/dev/null | tr -d ' ')"
  [ "${sz:-0}" -gt 1048576 ] || return 0
  tail -c 262144 "$f" > "$f.cut" 2>/dev/null && cat "$f.cut" > "$f"
  rm -f "$f.cut"
}

run_capability_probe() {
  local out
  out="$(mdb_run_js <<'JS'
const ss = TRY(() => admin.serverStatus());
const hello = TRY(() => admin.runCommand({ hello: 1 }), {});
const cl = TRY(() => admin.runCommand({ getCmdLineOpts: 1 }), {});
let topo = "standalone";
if (hello.msg === "isdbgrid") topo = "sharded";
else if (hello.setName) topo = "replicaSet";
const sec = (cl.parsed && cl.parsed.security) || {};
const probeAtlas = /mongodb\.net/i.test(__uri);
const probeVisible = Array.isArray(cl.argv) && cl.argv.length > 0;
const auth = sec.authorization || (probeAtlas ? "enabled (Atlas-managed)" : probeVisible ? "disabled" : "unknown");
let fcv = "";
const f = TRY(() => admin.runCommand({ getParameter: 1, featureCompatibilityVersion: 1 }), {});
if (f && f.featureCompatibilityVersion) fcv = f.featureCompatibilityVersion.version || "";
const isAtlas = probeAtlas;
function probeText(value, fallback) {
  return typeof value === "string" && value && !/[\x00-\x1f\x7f-\x9f"\\]/.test(value) ? value : fallback;
}
print("VERSION=" + probeText(ss.version, "?"));
print("HOST=" + probeText(ss.host, "?"));
print("TOPOLOGY=" + topo);
print("STORAGE=" + probeText(ss.storageEngine && ss.storageEngine.name, "?"));
print("AUTH=" + probeText(auth, "unknown"));
print("FCV=" + probeText(fcv, ""));
print("ATLAS=" + (isAtlas ? "true" : "false"));
print("ME=" + probeText(hello.me, ""));
const authUsers = TRY(() => admin.runCommand({ connectionStatus: 1 }).authInfo.authenticatedUsers, []);
print("AUTHDB=" + probeText(Array.isArray(authUsers) && authUsers[0] ? authUsers[0].db : "", ""));
JS
)"
  [ -z "$out" ] && return 1
  printf '%s\n' "$out" | grep -q '^VERSION=' || return 1
  SERVER_VERSION="$(printf '%s\n' "$out" | sed -n 's/^VERSION=//p')"
  HOSTNAME_S="$(printf '%s\n' "$out" | sed -n 's/^HOST=//p')"
  TOPOLOGY="$(printf '%s\n' "$out" | sed -n 's/^TOPOLOGY=//p')"
  STORAGE_ENGINE="$(printf '%s\n' "$out" | sed -n 's/^STORAGE=//p')"
  AUTH_ENABLED="$(printf '%s\n' "$out" | sed -n 's/^AUTH=//p')"
  FCV="$(printf '%s\n' "$out" | sed -n 's/^FCV=//p')"
  IS_ATLAS="$(printf '%s\n' "$out" | sed -n 's/^ATLAS=//p')"
  MEMBER_NAME="$(printf '%s\n' "$out" | sed -n 's/^ME=//p')"
  AUTH_DB="$(printf '%s\n' "$out" | sed -n 's/^AUTHDB=//p')"
  valid_member_address "$MEMBER_NAME" || MEMBER_NAME=""
  SERVER_MAJOR="${SERVER_VERSION%%.*}"
  case "$HOSTNAME_S" in
    *:*|""|"?") ;;
    *) HOSTNAME_S="${HOSTNAME_S}:27017" ;;
  esac
  [ "$SERVER_VERSION" = "?" ] && return 1
  return 0
}

preflight_check() {
  if ! command -v "$MONGOSH" >/dev/null 2>&1; then
    echo "mongodb_collector: '$MONGOSH' not found in PATH" >&2; return 1
  fi
  case "$SERVER_MAJOR" in
    ''|*[!0-9]*) echo "mongodb_collector: could not determine server version" >&2; return 1 ;;
  esac
  if [ "$SERVER_MAJOR" -lt 6 ]; then
    echo "mongodb_collector: MongoDB ${SERVER_VERSION} is below the 6.0 floor" >&2; return 1
  fi
  return 0
}

check_prerequisites() {
  local missing_req=()
  local t
  for t in "$MONGOSH" tar gzip; do
    command -v "$t" >/dev/null 2>&1 || missing_req+=("$t")
  done
  if [ ${#missing_req[@]} -gt 0 ]; then
    echo "${C_RED}mongodb_collector: missing required tool(s): ${missing_req[*]}${C_RESET}" >&2
    return 1
  fi

  if [ "$ALL_MEMBERS" = "1" ]; then
    echo "${C_DIM}  --all-members: collecting DB metrics from each member; OS metrics disabled (run per host for OS).${C_RESET}" >&2
    return 0
  fi
  if is_atlas_target; then OS_TOOLS_PRESENT=(); OS_TOOLS_MISSING=(); return 0; fi
  if ! target_is_this_host; then
    OS_TOOLS_PRESENT=(); OS_TOOLS_MISSING=(); OS_REMOTE=1
    if [ -d /proc ]; then
      echo "${C_DIM}  OS metrics not collected: ${HOSTNAME_S:-the server} does not run on this machine (run the collector on the database host for them).${C_RESET}" >&2
    else
      echo "${C_DIM}  OS metrics not collected: they need Linux (/proc) on the database host.${C_RESET}" >&2
    fi
    return 0
  fi

  local hint_iostat="disk I/O charts        · install: apt install sysstat  / yum install sysstat"
  local hint_vmstat="CPU & swap charts      · install: apt install procps   / yum install procps-ng"
  local hint_free="memory charts          · install: apt install procps   / yum install procps-ng"
  OS_TOOLS_PRESENT=(); OS_TOOLS_MISSING=()
  for t in iostat vmstat free; do
    if command -v "$t" >/dev/null 2>&1; then OS_TOOLS_PRESENT+=("$t"); else OS_TOOLS_MISSING+=("$t"); fi
  done
  [ -r /proc/net/dev ] && OS_TOOLS_PRESENT+=("network")

  {
    printf '\n%sPrerequisite check%s\n' "$C_BOLD" "$C_RESET"
    printf '  %srequired%s   mongosh, tar, gzip  %s✓%s\n' "$C_DIM" "$C_RESET" "$C_GREEN" "$C_RESET"
    local p
    for p in "${OS_TOOLS_PRESENT[@]}"; do printf '  %soptional%s   %-8s %s✓ present%s\n' "$C_DIM" "$C_RESET" "$p" "$C_GREEN" "$C_RESET"; done
    for p in "${OS_TOOLS_MISSING[@]}"; do
      local h="hint_${p}"
      printf '  %soptional%s   %-8s %s✗ missing%s — %s\n' "$C_DIM" "$C_RESET" "$p" "$C_YELLOW" "$C_RESET" "${!h:-(no install hint)}"
    done
  } >&2

  [ ${#OS_TOOLS_MISSING[@]} -eq 0 ] && return 0

  if [ -t 0 ] && [ "$SKIP_MISSING_TOOLS" -ne 1 ]; then
    printf '\n  %sMissing optional tools mean those charts will be absent from the report.%s\n' "$C_YELLOW" "$C_RESET" >&2
    printf '  Install them (see hints) then re-run, or continue now to skip them.\n' >&2
    local ans; read -e -r -p "  Continue without them? [Y/n]: " ans
    case "${ans:-Y}" in n|N) echo "  Aborting so you can install the tools." >&2; return 1 ;; esac
  elif [ "${MODE:-}" = "timeseries" ] && [ "$SKIP_MISSING_TOOLS" -ne 1 ]; then
    {
      printf '\n%smongodb_collector: optional OS tools missing: %s%s\n' "$C_YELLOW" "${OS_TOOLS_MISSING[*]}" "$C_RESET"
      printf '  Their charts would be absent from a time-series report. Install them, or\n'
      printf '  re-run with --skip-missing-tools to proceed without them.\n'
    } >&2
    return 1
  else
    printf '  %s(continuing; those charts will be absent)%s\n' "$C_DIM" "$C_RESET" >&2
  fi
  return 0
}

os_tool_present() {
  local x; for x in "${OS_TOOLS_PRESENT[@]}"; do [ "$x" = "$1" ] && return 0; done; return 1
}

produce_server_status() {
  mdb_run_js <<'JS'
OUT(TRY(() => admin.serverStatus()));
JS
}

produce_parameters() {
  mdb_run_js <<'JS'
OUT({
  getParameter: TRY(() => admin.runCommand({ getParameter: "*" })),
  getCmdLineOpts: TRY(() => admin.runCommand({ getCmdLineOpts: 1 }))
});
JS
}

produce_checks() {
  mdb_run_js <<'JS'
const ss = TRY(() => admin.serverStatus(), {});
const hello = TRY(() => admin.runCommand({ hello: 1 }), {});
const cl = TRY(() => admin.runCommand({ getCmdLineOpts: 1 }), { parsed: {} });
const parsed = cl.parsed || {};
const storage = parsed.storage || {};
const out = {
  collection_timestamp: new Date().toISOString(),
  host: ss.host || null,
  version: ss.version || null,
  major_version: ss.version ? parseInt(ss.version.split(".")[0], 10) : null,
  uptime: ss.uptime || null,
  storage_engine: (ss.storageEngine && ss.storageEngine.name) || null,
  dbpath: storage.dbPath || "n/a",
  topology: hello.msg === "isdbgrid" ? "sharded" : (hello.setName ? "replicaSet" : "standalone"),
  fcv: TRY(() => admin.runCommand({ getParameter: 1, featureCompatibilityVersion: 1 }).featureCompatibilityVersion.version, null),
  wt_cache_max_bytes: TRY(() => ss.wiredTiger.cache["maximum bytes configured"], null),
  wt_compression: TRY(() => parsed.storage.wiredTiger.collectionConfig.blockCompressor, "snappy"),
  profiling: TRY(() => {
    const st = admin.getProfilingStatus(), on = {};
    let top = st.was || 0;
    const names = TRY(() => admin.runCommand({ listDatabases: 1, nameOnly: true }).databases.map(d => d.name), []);
    names.slice(0, 1000).forEach(n => {
      const r = TRY(() => admin.getSiblingDB(n).runCommand({ profile: -1 }), null);
      if (r && r.was > 0) { on[n] = r.was; top = Math.max(top, r.was); }
    });
    return Object.assign({}, st, { was: top, databases_on: on });
  }, null),
  host_info: TRY(() => admin.runCommand({ hostInfo: 1 }))
};
const bi = TRY(() => admin.runCommand({ buildInfo: 1 }), {});
out.edition = EDITION(bi);
out.audit_log = { enabled: !!(parsed.auditLog && parsed.auditLog.destination),
  destination: (parsed.auditLog && parsed.auditLog.destination) || null };
if (hello.setName) {
  out.replication = TRY(() => {
    const rs = admin.runCommand({ replSetGetStatus: 1 });
    const conf = TRY(() => admin.runCommand({ replSetGetConfig: 1 }).config, null) || {};   // Atlas: not authorized
    let prim = null, self = null;
    (rs.members || []).forEach(m => {
      if (m.state === 1) prim = m.optimeDate;
      if (m.self) self = m;
    });
    let lag = null;
    if (prim && self && self.optimeDate) lag = Math.max(0, (prim - self.optimeDate) / 1000);
    let member = {};
    if (self) {
      (conf.members || []).forEach(cm => {
        if (cm.host === self.name) {
          member = {
            priority: cm.priority, votes: cm.votes, hidden: cm.hidden,
            arbiterOnly: cm.arbiterOnly, buildIndexes: cm.buildIndexes,
            secondaryDelaySecs: cm.secondaryDelaySecs != null ? cm.secondaryDelaySecs : cm.slaveDelay,
            tags: cm.tags
          };
        }
      });
    }
    return {
      set_name: rs.set, my_state: self ? self.stateStr : null,
      is_primary: self ? (self.state === 1) : null,
      lag_seconds: lag, member: member,
      voting_members: conf.members ? conf.members.filter(cm => (cm.votes || 0) > 0).length : null,
      members: (rs.members || []).map(m => ({ name: m.name, state: m.stateStr, health: m.health, uptime: m.uptime, self: !!m.self })),
      oplog: TRY(() => { const i = admin.getSiblingDB("local").getReplicationInfo();
                         return { size_mb: i.logSizeMB, window_hours: i.timeDiffHours }; }, null)
             || TRY(() => { const local = admin.getSiblingDB("local");
                            const first = local.oplog.rs.find({}, { ts: 1 }).sort({ $natural: 1 }).limit(1).next();
                            const last = local.oplog.rs.find({}, { ts: 1 }).sort({ $natural: -1 }).limit(1).next();
                            const info = local.getCollectionInfos({ name: "oplog.rs" })[0];
                            return { size_mb: info.options.size / 1048576,
                                     window_hours: (last.ts.getHighBits() - first.ts.getHighBits()) / 3600 }; }, null)
    };
  });
} else {
  out.replication = null;
}
OUT(out);
JS
}

parse_uri() {
  local rest="${1:-}" auth hostpart h
  local -a hs
  URI_SCHEME="mongodb"; URI_CRED=""; URI_HOSTS=(); URI_PATH=""; URI_QUERY=""
  case "$rest" in
    mongodb+srv://*) URI_SCHEME="mongodb+srv"; rest="${rest#mongodb+srv://}" ;;
    mongodb://*)     rest="${rest#mongodb://}" ;;
  esac
  auth="${rest%%[/?]*}"; rest="${rest:${#auth}}"
  case "$auth" in *@*) URI_CRED="${auth%@*}"; hostpart="${auth##*@}" ;; *) hostpart="$auth" ;; esac
  case "$rest" in \?*) URI_QUERY="${rest#\?}" ;; /*) URI_PATH="${rest%%\?*}"; case "$rest" in *\?*) URI_QUERY="${rest#*\?}" ;; esac ;; esac
  IFS=',' read -r -a hs <<< "$hostpart"
  for h in "${hs[@]}"; do
    [ -n "$h" ] || continue
    case "$h" in \[*) ;; *:*:*) h="[$h]" ;; esac
    URI_HOSTS+=("$h")
  done
}
hp_host() {
  case "$1" in \[*\]*) local h="${1#\[}"; echo "${h%%\]*}" ;; *:*:*) echo "$1" ;; *) echo "${1%%:*}" ;; esac
}
hp_port() {
  local p; p="$(hp_port_raw "$1")"
  case "$p" in *[!0-9]*) p="" ;; esac
  echo "$p"
}
hp_port_raw() {
  case "$1" in \[*\]:*) echo "${1##*\]:}" ;; \[*|*:*:*) echo "" ;; *:*) echo "${1##*:}" ;; *) echo "" ;; esac
}

connected_port() {
  if [ -n "$CONN_PORT" ]; then echo "$CONN_PORT"; return; fi
  parse_uri "$MDB_URI"
  local p; p="$(hp_port "${URI_HOSTS[0]:-}")"
  echo "${p:-27017}"
}

target_is_this_host() {
  [ -d /proc ] || return 1
  local port h me
  port="$(hp_port "$HOSTNAME_S")"; [ -n "$port" ] || port=27017
  find_mongod_pid_by_port "$port" >/dev/null 2>&1 || return 1
  h="$(hp_host "$HOSTNAME_S")"
  for me in "$(hostname 2>/dev/null)" "$(hostname -f 2>/dev/null)" "$(hostname -s 2>/dev/null)"; do
    [ -n "$me" ] && [ "$h" = "$me" ] && return 0
  done
  return 1
}

single_member_uri() {
  case "$MDB_URI" in
    mongodb+srv://*|*replicaSet=*)
      if [ "$TOPOLOGY" = replicaSet ] && [ -n "$MEMBER_NAME" ]; then member_uri "$MDB_URI" "$MEMBER_NAME"; return; fi ;;
  esac
  printf '%s' "$MDB_URI"
}

is_local_target() {
  parse_uri "$MDB_URI"
  local host; host="$(hp_host "${URI_HOSTS[0]:-}")"
  case "$host" in
    localhost|127.0.0.1|::1|"$(hostname 2>/dev/null)"|"$(hostname -f 2>/dev/null)") return 0 ;;
    *) return 1 ;;
  esac
}

_mongod_port_of() {
  local pid="$1" p="" i f=""; local -a args
  mapfile -t args < <(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null)
  [ ${#args[@]} -gt 0 ] || { echo ""; return 0; }
  for (( i = 0; i < ${#args[@]}; i++ )); do
    case "${args[$i]}" in --port) p="${args[$((i+1))]}" ;; --port=*) p="${args[$i]#--port=}" ;; esac
  done
  if [ -z "$p" ]; then
    for (( i = 0; i < ${#args[@]}; i++ )); do
      case "${args[$i]}" in -f|--config) f="${args[$((i+1))]}" ;; --config=*) f="${args[$i]#--config=}" ;; esac
    done
    [ -n "$f" ] && [ -f "$f" ] && p="$(grep -iE '^[[:space:]]*port[[:space:]]*[:=]' "$f" | head -1 | grep -oE '[0-9]+' | head -1)"
  fi
  echo "${p:-27017}"
}

find_mongod_pid_by_port() {
  local want="$1" pidpath pid comm port
  for pidpath in /proc/[0-9]*; do
    pid="${pidpath#/proc/}"
    [ -r "$pidpath/comm" ] || continue
    read -r comm < "$pidpath/comm" 2>/dev/null || continue
    [ "$comm" = "mongod" ] || continue
    port="$(_mongod_port_of "$pid")"
    [ -n "$port" ] && [ "$port" = "$want" ] && { echo "$pid"; return 0; }
  done
  return 1
}

_mongod_opt() {
  local pid="$1" flag="$2" key="$3" v="" i f=""; local -a args
  mapfile -t args < <(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null)
  for (( i = 0; i < ${#args[@]}; i++ )); do
    case "${args[$i]}" in "$flag") v="${args[$((i+1))]}" ;; "$flag"=*) v="${args[$i]#*=}" ;; esac
  done
  if [ -z "$v" ]; then
    for (( i = 0; i < ${#args[@]}; i++ )); do
      case "${args[$i]}" in -f|--config) f="${args[$((i+1))]}" ;; --config=*) f="${args[$i]#--config=}" ;; esac
    done
    [ -n "$f" ] && [ -r "$f" ] && v="$(K="$key" awk '
      { l = $0; sub(/^[[:space:]]+/, "", l); k = ENVIRON["K"]
        if (substr(l, 1, length(k)) != k) next
        r = substr(l, length(k) + 1)
        if (r !~ /^[[:space:]]*:/) next
        sub(/^[[:space:]]*:[[:space:]]*/, "", r); sub(/[[:space:]]+$/, "", r)
        if (r ~ /^".*"$/) r = substr(r, 2, length(r) - 2)
        print r; exit }' "$f")"
  fi
  printf '%s' "$v"
}

list_mongod_processes() {
  local pidpath pid comm port db rs role cfg of_s of_h pr_s pr_h limits a
  for pidpath in /proc/[0-9]*; do
    pid="${pidpath#/proc/}"
    [ -r "$pidpath/comm" ] || continue
    read -r comm < "$pidpath/comm" 2>/dev/null || continue
    case "$comm" in mongod|mongos) ;; *) continue ;; esac
    port="$(_mongod_port_of "$pid")"
    [ -n "$port" ] || continue
    db="$(_mongod_opt "$pid" --dbpath dbPath)"
    rs="$(_mongod_opt "$pid" --replSet replSetName)"
    role=""
    tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | grep -qx -- '--shardsvr' && role="shardsvr"
    tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | grep -qx -- '--configsvr' && role="configsvr"
    [ -z "$role" ] && role="$(_mongod_opt "$pid" --clusterRole clusterRole)"
    cfg=""
    a="$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | grep -A1 -x -E -- '-f|--config' | sed -n 2p)"
    [ -n "$a" ] && cfg="$a"
    limits="$(grep -E '^Max (open files|processes)' "/proc/$pid/limits" 2>/dev/null)"
    of_s="$(printf '%s\n' "$limits" | awk '/^Max open files/{print $4}')"; of_h="$(printf '%s\n' "$limits" | awk '/^Max open files/{print $5}')"
    pr_s="$(printf '%s\n' "$limits" | awk '/^Max processes/{print $3}')"; pr_h="$(printf '%s\n' "$limits" | awk '/^Max processes/{print $4}')"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$pid" "$comm" "$port" "$db" "$rs" "$role" "$cfg" \
      "$of_s" "$of_h" "$pr_s" "$pr_h"
  done
}

want_host_facts() {
  if is_atlas_target; then hf_note "--collect-host-facts skipped: Atlas manages the hosts"; return 1; fi
  if [ ! -d /proc ]; then hf_note "--collect-host-facts skipped: needs Linux (/proc)"; return 1; fi
  target_is_this_host && return 0
  [ "$COLLECT_HOST_FACTS" = "1" ] || return 1
  hf_note "host facts are from this machine ($(hostname 2>/dev/null)), not from $(uri_host); run the collector on the database host for its facts"
  return 0
}
HF_NOTED=""
hf_note() {
  [ "$COLLECT_HOST_FACTS" = "1" ] || return 0
  local key; key="$(uri_host)|$1"
  [ "$HF_NOTED" = "$key" ] && return 0
  HF_NOTED="$key"; echo "${C_YELLOW}  $1${C_RESET}" >&2
}
uri_host() {
  parse_uri "$MDB_URI"
  hp_host "${URI_HOSTS[0]:-}"
}

valid_member_address() {
  local LC_ALL=C
  [[ "${1:-}" =~ ^([a-zA-Z0-9._-]+|\[[0-9a-fA-F:.]+\])(:[0-9]{1,5})?$ ]]
}

discover_members() {
  local out x hp st valid=""
  out="$(mdb_run_js <<'JS'
const rs = TRY(() => admin.runCommand({ replSetGetStatus: 1 }), null);
if (rs && Array.isArray(rs.members)) rs.members.forEach(m => {
  if (!m || typeof m.name !== "string" || /[\x00-\x20\x7f-\x9f]/.test(m.name)) return;
  const state = typeof m.stateStr === "string" ? m.stateStr.replace(/[\x00-\x1f\x7f-\x9f]/g, "") : "";
  print(m.name + "\t" + state);
});
JS
)"
  [ -n "$out" ] || return 0
  while IFS=$'\t' read -r hp st; do
    valid_member_address "$hp" || continue
    valid="${valid:+$valid$'\n'}$hp"$'\t'"$st"
  done <<< "$out"
  [ -n "$valid" ] && printf '%s\n' "$valid"
  local -a extras=()
  read -r -a extras <<< "$(state_get extra_members)"
  for x in "${extras[@]}"; do
    valid_member_address "$x" || continue
    printf '%s\n' "$out" | cut -f1 | grep -qxF "$x" && continue
    printf '%s\tadded\n' "$x"
  done
}

member_uri() {
  local seed="$1" hp="$2" cred="" path newq="" kv
  local -a kvs=()
  parse_uri "$seed"
  [ -n "$URI_CRED" ] && cred="$URI_CRED@"
  path="${URI_PATH:-/}"
  [ -n "$URI_QUERY" ] && IFS='&' read -r -a kvs <<< "$URI_QUERY"
  for kv in "${kvs[@]}"; do
    [ -z "$kv" ] && continue
    case "$kv" in replicaSet=*|directConnection=*) continue ;; esac
    newq="${newq:+$newq&}$kv"
  done
  case "$seed" in mongodb+srv://*) case "&$newq&" in *tls=*|*ssl=*) : ;; *) newq="${newq:+$newq&}tls=true" ;; esac ;; esac
  local asrc="${AUTH_DB:-admin}"; asrc="${asrc//\$/%24}"
  case "$seed" in mongodb+srv://*) case "&$newq&" in *"&authSource="*) : ;; *) newq="${newq:+$newq&}authSource=$asrc" ;; esac ;; esac
  newq="${newq:+$newq&}directConnection=true"
  printf 'mongodb://%s%s%s?%s' "$cred" "$hp" "$path" "$newq"
}

_os_release_fields() {
  local f="${1:-/etc/os-release}" k v; local -a vals=()
  for k in PRETTY_NAME ID VERSION_ID; do
    v="$(sed -n "s/^${k}=//p" "$f" 2>/dev/null | tail -1)"
    if [[ ${#v} -ge 2 && "$v" == \"*\" ]]; then v="${v:1:${#v}-2}"; v="$(printf '%s' "$v" | sed 's/\\\([\\"$`]\)/\1/g')"
    elif [[ ${#v} -ge 2 && "$v" == \'*\' ]]; then v="${v:1:${#v}-2}"; fi
    vals+=("$v")
  done
  printf '%s|%s|%s' "${vals[0]}" "${vals[1]}" "${vals[2]}"
}

produce_host_facts() {
  local osrel="" kernel="" cpumodel="" nproc_="" memkb="" swapkb="" swappiness="" hugepages="" numa="" dftext="" schedtext="" port="" pid="" limits=""
  local thpdir="" thp_en="" thp_df="" thp_ptes="" overcommit="" zonerec="" keepalive="" ntpsync="" daemons="" numapol=""
  [ -r /etc/os-release ] && osrel="$(_os_release_fields /etc/os-release)"
  kernel="$(uname -r 2>/dev/null)"
  cpumodel="$(awk -F: '/model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null | sed 's/^[[:space:]]*//')"
  [ -z "$cpumodel" ] && cpumodel="$(lscpu 2>/dev/null | awk -F: '/Model name/{print $2; exit}' | sed 's/^[[:space:]]*//')"
  nproc_="$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null)"
  memkb="$(awk '/^MemTotal/{print $2; exit}' /proc/meminfo 2>/dev/null)"
  swapkb="$(awk '/^SwapTotal/{print $2; exit}' /proc/meminfo 2>/dev/null)"
  swappiness="$(cat /proc/sys/vm/swappiness 2>/dev/null)"
  hugepages="$(awk '/^HugePages_Total/{print $2; exit}' /proc/meminfo 2>/dev/null)"
  numa="$(numactl -s 2>/dev/null | head -12)"; [ -z "$numa" ] && numa="$(lscpu 2>/dev/null | grep -i numa)"
  dftext="$(df -PkT 2>/dev/null | awk 'NR==FNR {opt[$2]=$4; next}
    FNR>1 && $2!="tmpfs" && $2!="devtmpfs" && $1 !~ /\/dev\/loop/ {print $1"\t"$2"\t"$3"\t"$4"\t"$5"\t"$6"\t"$7"\t"opt[$7]}' /proc/mounts - 2>/dev/null)"
  for thpdir in /sys/kernel/mm/transparent_hugepage /sys/kernel/mm/redhat_transparent_hugepage ""; do
    [ -n "$thpdir" ] && [ -r "$thpdir/enabled" ] && break
  done
  if [ -n "$thpdir" ]; then
    thp_en="$(sed -n 's/.*\[\(.*\)\].*/\1/p' "$thpdir/enabled" 2>/dev/null)"
    thp_df="$(sed -n 's/.*\[\(.*\)\].*/\1/p' "$thpdir/defrag" 2>/dev/null)"
    thp_ptes="$(cat "$thpdir/khugepaged/max_ptes_none" 2>/dev/null)"
  fi
  overcommit="$(cat /proc/sys/vm/overcommit_memory 2>/dev/null)"
  zonerec="$(cat /proc/sys/vm/zone_reclaim_mode 2>/dev/null)"
  keepalive="$(cat /proc/sys/net/ipv4/tcp_keepalive_time 2>/dev/null)"
  command -v timedatectl >/dev/null 2>&1 && ntpsync="$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"
  local pp cm
  for pp in /proc/[0-9]*; do
    [ -r "$pp/comm" ] || continue
    read -r cm < "$pp/comm" 2>/dev/null || continue
    case "$cm" in chronyd|ntpd|systemd-timesyn|openntpd|numad) case " $daemons " in *" $cm "*) ;; *) daemons="${daemons:+$daemons }$cm" ;; esac ;; esac
  done
  local q dev dmname dmdisk sl
  for q in "$SYS_BLOCK"/*/queue/scheduler; do
    [ -r "$q" ] || continue
    dev="${q%/queue/scheduler}"; dev="${dev##*/}"
    case "$dev" in loop*) continue ;; esac
    dmname="" dmdisk=""
    if [ -r "$SYS_BLOCK/$dev/dm/name" ]; then
      dmname="$(cat "$SYS_BLOCK/$dev/dm/name" 2>/dev/null)"
      for sl in "$SYS_BLOCK/$dev"/slaves/*; do
        [ -e "$sl" ] || continue
        sl="${sl##*/}"
        if [ -d "$SYS_BLOCK/$sl" ]; then dmdisk="$sl"
        else dmdisk="$(for d in "$SYS_BLOCK"/*/"$sl"; do [ -d "$d" ] && { d="${d%/*}"; printf '%s' "${d##*/}"; break; }; done)"; fi
        [ -n "$dmdisk" ] && break
      done
    fi
    schedtext="${schedtext}${dev}	$(cat "$q" 2>/dev/null)	$(cat "$SYS_BLOCK/$dev/queue/read_ahead_kb" 2>/dev/null)	${dmname}	${dmdisk}
"
  done
  port="$(hp_port "$HOSTNAME_S")"; [ -n "$port" ] || port="$(connected_port)"
  pid="$(find_mongod_pid_by_port "$port" 2>/dev/null)"
  [ -n "$pid" ] && limits="$(grep -E 'Max cpu time|Max file size|Max address space|Max locked memory|Max open files|Max resident set|Max processes' "/proc/$pid/limits" 2>/dev/null)"
  if [ -n "$pid" ] && [ -r "/proc/$pid/numa_maps" ]; then
    if grep -q ' interleave' "/proc/$pid/numa_maps" 2>/dev/null; then numapol="interleave"
    else numapol="$(awk 'NR==1 {print $2}' "/proc/$pid/numa_maps" 2>/dev/null | cut -d: -f1)"; fi
  fi
  local mdlist="" kmsg="" kmsg_all="" kmsg_ok="0" mdstat="" mdstat_ok="0" lsblk_out=""
  mdlist="$(list_mongod_processes 2>/dev/null)"
  if command -v dmesg >/dev/null 2>&1 && kmsg_all="$(dmesg -T 2>/dev/null)" && [ -n "$kmsg_all" ]; then
    kmsg_ok="1"
    kmsg="$(printf '%s\n' "$kmsg_all" | grep -iE 'killed process|oom-kill|out of memory|i/o error|hardware error|mce:|blk_update_request' | tail -n 200)"
  else
    echo "${C_DIM}  kernel log not read: needs root or kernel.dmesg_restrict=0 (OOM kills and I/O errors are left out of the report)${C_RESET}" >&2
  fi
  if [ -r /proc/mdstat ]; then mdstat_ok="1"; mdstat="$(head -n 40 /proc/mdstat 2>/dev/null)"; fi
  command -v lsblk >/dev/null 2>&1 && lsblk_out="$(lsblk -P -o NAME,TYPE,SIZE,FSTYPE,MOUNTPOINT,SCHED,RA 2>/dev/null)"

  local hfd out rc
  hfd="$(mktemp -d "${MDB_TMP:-${TMPDIR:-/tmp}}/hostfacts.XXXXXX")" || {
    printf '{"error": "host facts not collected: no temp folder"}\n'; return 1; }
  printf '%s' "$numa" > "$hfd/NUMA"; printf '%s' "$dftext" > "$hfd/DF"; printf '%s' "$schedtext" > "$hfd/SCHED"
  printf '%s' "$limits" > "$hfd/LIMITS"; printf '%s' "$mdlist" > "$hfd/MDLIST"; printf '%s' "$kmsg" > "$hfd/KMSG"
  printf '%s' "$mdstat" > "$hfd/MDSTAT"; printf '%s' "$lsblk_out" > "$hfd/LSBLK"
  out="$(MDB_HF_DIR="$hfd" \
  MDB_HF_OSREL="$osrel" MDB_HF_KERNEL="$kernel" MDB_HF_CPU="$cpumodel" MDB_HF_NPROC="$nproc_" \
  MDB_HF_MEMKB="$memkb" MDB_HF_SWAPKB="$swapkb" MDB_HF_SWAPPINESS="$swappiness" MDB_HF_HUGE="$hugepages" \
  MDB_HF_PID="$pid" MDB_HF_PORT="$port" \
  MDB_HF_THP_EN="$thp_en" MDB_HF_THP_DF="$thp_df" MDB_HF_THP_PTES="$thp_ptes" MDB_HF_OVERCOMMIT="$overcommit" \
  MDB_HF_KMSG_OK="$kmsg_ok" MDB_HF_MDSTAT_OK="$mdstat_ok" \
  MDB_HF_ZONEREC="$zonerec" MDB_HF_KEEPALIVE="$keepalive" MDB_HF_NTPSYNC="$ntpsync" MDB_HF_DAEMONS="$daemons" MDB_HF_NUMAPOL="$numapol" \
  "$MONGOSH" --nodb --quiet --eval '
    const E = process.env, fs = require("fs"), F = {};
    ["NUMA", "DF", "SCHED", "LIMITS", "MDLIST", "KMSG", "MDSTAT", "LSBLK"].forEach(k => {
      try { F[k] = fs.readFileSync(E.MDB_HF_DIR + "/" + k, "utf8"); } catch (e) { F[k] = ""; } });
    const n = x => { const v = parseInt(x, 10); return isNaN(v) ? null : v; };
    const lines = s => (s || "").split("\n").filter(l => l.trim().length);
    const osp = (E.MDB_HF_OSREL || "").split("|");
    const df = lines(F.DF).map(l => { const c = l.split("\t");
      return { filesystem: c[0], type: c[1], size_kb: n(c[2]), used_kb: n(c[3]), avail_kb: n(c[4]), use_pct: c[5], mount: c[6],
        options: (c[7] || "").split(",").filter(o => /^(rw|ro|noatime|relatime|strictatime|nodiratime|lazytime|atime)$/.test(o)).join(",") || null }; });
    const sched = lines(F.SCHED).map(l => { const c = l.split("\t"); const o = { device: c[0], scheduler: c[1], read_ahead_kb: n(c[2]) };
      if (c[3]) o.dm_name = c[3]; if (c[4]) o.dm_disk = c[4]; return o; });
    const limits = {};
    lines(F.LIMITS).forEach(l => { const m = l.match(/^Max (.+?)\s{2,}(\S+)\s+(\S+)(?:\s+(\S+))?\s*$/);
      if (m) limits[m[1].trim().toLowerCase().replace(/ /g, "_")] = { soft: m[2], hard: m[3], units: m[4] || "" }; });
    const procs = lines(F.MDLIST).map(l => { const c = l.split("\t");
      return { pid: n(c[0]), process: c[1] || null, port: n(c[2]), dbpath: c[3] || null,
               replica_set: c[4] || null, role: c[5] || null, config_file: c[6] || null,
               open_files: { soft: c[7] || null, hard: c[8] || null },
               processes: { soft: c[9] || null, hard: c[10] || null } }; });
    const kl = lines(F.KMSG);
    const blk = lines(F.LSBLK).map(l => { const o = {};
      l.replace(/(\w+)="([^"]*)"/g, (m, k, v) => { o[k] = v; return m; });
      return { name: o.NAME || null, type: o.TYPE || null, size: o.SIZE || null, fstype: o.FSTYPE || null,
               mountpoint: o.MOUNTPOINT || null, scheduler: o.SCHED || null, read_ahead_kb: n(o.RA) }; });
    const out = {
      collected_at: new Date().toISOString(),
      os_release: { pretty_name: osp[0] || null, id: osp[1] || null, version_id: osp[2] || null },
      kernel: E.MDB_HF_KERNEL || null,
      cpu: { model: (E.MDB_HF_CPU || "").trim() || null, cpus: n(E.MDB_HF_NPROC) },
      memory: { total_mb: E.MDB_HF_MEMKB ? Math.round(n(E.MDB_HF_MEMKB) / 1024) : null,
                swap_mb: E.MDB_HF_SWAPKB ? Math.round(n(E.MDB_HF_SWAPKB) / 1024) : null,
                swappiness: n(E.MDB_HF_SWAPPINESS), hugepages_total: n(E.MDB_HF_HUGE),
                thp_enabled: E.MDB_HF_THP_EN || null, thp_defrag: E.MDB_HF_THP_DF || null,
                thp_max_ptes_none: n(E.MDB_HF_THP_PTES), overcommit_memory: n(E.MDB_HF_OVERCOMMIT),
                zone_reclaim_mode: n(E.MDB_HF_ZONEREC) },
      network: { tcp_keepalive_time: n(E.MDB_HF_KEEPALIVE) },
      time_sync: { ntp_synchronized: E.MDB_HF_NTPSYNC || null,
                   daemons: (E.MDB_HF_DAEMONS || "").split(" ").filter(d => d && d !== "numad") },
      numad_running: (E.MDB_HF_DAEMONS || "").split(" ").includes("numad"),
      numa: (F.NUMA || "").trim() || null,
      disk_scheduler: sched,
      filesystems: df,
      mongod: { pid: n(E.MDB_HF_PID), port: n(E.MDB_HF_PORT), limits: limits, numa_policy: E.MDB_HF_NUMAPOL || null },
      mongod_processes: { count: procs.length,
                          mode: procs.length === 0 ? "none" : procs.length === 1 ? "single" : "multiple",
                          instances: procs },
      kernel_log: E.MDB_HF_KMSG_OK === "1"
        ? { readable: true, oom_kills: kl.filter(x => /killed process/i.test(x)).length /* one line per kill */, recent: kl.slice(-50) }
        : null,
      software_raid: { present: E.MDB_HF_MDSTAT_OK === "1", mdstat: lines(F.MDSTAT) },
      block_devices: blk
    };
    print(JSON.stringify(out, null, 2));
  ' 2>"$hfd/err")"; rc=$?
  if [ "$rc" -eq 0 ] && [ -n "$out" ]; then printf '%s\n' "$out"; rm -rf "$hfd"; return 0; fi
  echo "mongodb_collector: host facts not collected (mongosh exit $rc): $(tail -1 "$hfd/err" 2>/dev/null)" >&2
  printf '{"error": "host facts not collected (mongosh exit %s)"}\n' "$rc"
  rm -rf "$hfd"; return 1
}

TS_SUBTREE_JS='function pick(ss){return {
  opcounters: ss.opcounters, opcountersRepl: ss.opcountersRepl,
  connections: ss.connections, mem: ss.mem, network: ss.network,
  globalLock: ss.globalLock, extra_info: ss.extra_info, opLatencies: ss.opLatencies,
  metrics: { document: ss.metrics && ss.metrics.document,
             queryExecutor: ss.metrics && ss.metrics.queryExecutor,
             cursor: ss.metrics && ss.metrics.cursor,
             commands: ss.metrics && ss.metrics.commands && { aggregate: ss.metrics.commands.aggregate } },
  queues: ss.queues && ss.queues.execution ? { execution: {
    read: ss.queues.execution.read, write: ss.queues.execution.write } } : undefined,
  wiredTiger: ss.wiredTiger ? {
    cache: ss.wiredTiger.cache,
    concurrentTransactions: ss.wiredTiger.concurrentTransactions
  } : undefined
};}'

produce_security() {
  local ignore="${DEFAULT_IGNORE_USERS}"
  [ -n "$IGNORE_USERS" ] && ignore="${ignore},${IGNORE_USERS}"
  MDB_IGNORE_USERS="$ignore" mdb_run_js <<'JS'
const ignore = (process.env.MDB_IGNORE_USERS || "").split(",").map(s => s.trim()).filter(Boolean);
const cl = TRY(() => admin.runCommand({ getCmdLineOpts: 1 }), { parsed: {} });
const parsed = cl.parsed || {};
const net = parsed.net || {};
const sec = parsed.security || {};
const out = { collected_at: new Date().toISOString(), checks: {} };
const C = out.checks;

const authImplied = !sec.authorization && (!!sec.keyFile || /x509|sendKeyFile/i.test(sec.clusterAuthMode || ""));
const isAtlasUri = /mongodb\.net/i.test(__uri);
const cmdlineVisible = Array.isArray(cl.argv) && cl.argv.length > 0;
if (sec.transitionToAuth) {
  C.authorization = { value: "not enforced (transitionToAuth)", finding: "auth NOT enforced" };
} else if (sec.authorization === "enabled" || authImplied) {
  C.authorization = { value: "enabled", finding: "ok" };
  if (authImplied) C.authorization.implied_by = sec.keyFile ? "keyFile" : "clusterAuthMode";
} else if (sec.authorization) {
  C.authorization = { value: sec.authorization, finding: "auth NOT enabled" };
} else if (isAtlasUri) {
  C.authorization = { value: "enabled", managed: "Atlas", finding: "ok" };
} else if (!cmdlineVisible) {
  C.authorization = { value: "unknown", finding: "configuration not visible to this user" };
} else {
  C.authorization = { value: "disabled", finding: "auth NOT enabled" };
}

const bindList = ((net.bindIp || "") + "").split(",").map(s => s.trim()).filter(Boolean);
const allIfaces = !!net.bindIpAll || bindList.some(b => b === "*" || b === "0.0.0.0" || b === "::");
C.bind_ip = !cmdlineVisible
  ? { value: "unknown", bindIpAll: false, finding: "configuration not visible to this user" }
  : { value: net.bindIp || null, bindIpAll: allIfaces, finding: allIfaces ? "bound to all interfaces" : "ok" };

const tlsMode = (net.tls && net.tls.mode) || (net.ssl && net.ssl.mode);
if (!tlsMode && isAtlasUri) C.tls = { mode: "requireTLS", managed: "Atlas", finding: "ok" };
else if (!tlsMode && !cmdlineVisible) C.tls = { mode: "unknown", finding: "configuration not visible to this user" };
else {
  C.tls = { mode: tlsMode || "disabled" };
  C.tls.finding = /requireTLS/i.test(C.tls.mode) ? "ok" : "TLS not required";
}

C.cluster_auth_mode = { value: (net.tls && net.tls.clusterAuthMode) || sec.clusterAuthMode || (sec.keyFile ? "keyFile" : null) };

if (!cmdlineVisible) C.javascript_enabled = { value: "unknown", finding: "configuration not visible to this user" };
else {
  C.javascript_enabled = { value: (sec.javascriptEnabled != null ? sec.javascriptEnabled : true) };
  C.javascript_enabled.finding = C.javascript_enabled.value ? "server-side JS enabled" : "ok";
}

C.audit_log = { enabled: !!(parsed.auditLog && parsed.auditLog.destination) };
C.edition = EDITION(TRY(() => admin.runCommand({ buildInfo: 1 }), {}));

let usersRes = null, usersScope = "all databases", usersErr = null;
try { usersRes = admin.runCommand({ usersInfo: { forAllDBs: true } }); }
catch (e) {
  DENIED(e);
  usersScope = "admin only";
  try { usersRes = admin.runCommand({ usersInfo: 1 }); } catch (e2) { DENIED(e2); usersErr = String(e2.message || e2); }
}
const listed = TRY(() => admin.runCommand({ listDatabases: 1, nameOnly: true }).databases.map(d => d.name), ["admin"]);
const dbSet = new Set(Array.isArray(listed) ? listed : ["admin"]);
dbSet.add("admin"); dbSet.delete("local"); dbSet.delete("config");   // no custom roles there
((usersRes && usersRes.users) || []).forEach(u => { dbSet.add(u.db); (u.roles || []).forEach(r => dbSet.add(r.db)); });
const customRoles = [], rolesSkipped = [];
[...dbSet].forEach(dn => {
  const r = TRY(() => conn.getDB(dn).runCommand({ rolesInfo: 1, showPrivileges: true, showBuiltinRoles: false }), null);
  if (r && Array.isArray(r.roles)) r.roles.forEach(x => customRoles.push(x));
  else rolesSkipped.push(dn);
});
const inherited = {};
customRoles.forEach(r => { inherited[r.role + "@" + r.db] = (r.inheritedRoles || []).map(x => x.role + "@" + x.db); });
const SUPER = /^(root|__system|userAdminAnyDatabase|restore)@|^(dbOwner|userAdmin)@admin$/;

C.users = TRY(() => {
  if (usersErr) throw new Error(usersErr);
  const res = usersRes || {}, scope = usersScope;
  const broad = [], legacy = [];
  (res.users || []).forEach(u => {
    const uname = u.user;
    if (ignore.includes(uname)) return;
    const roles = (u.roles || []).map(r => r.role + "@" + r.db);
    const all = roles.concat(...roles.map(r => inherited[r] || []));
    const isBroad = all.some(r => SUPER.test(r));
    if (isBroad) broad.push({ user: uname, db: u.db, roles, via: all.filter(r => SUPER.test(r) && !roles.includes(r)) });
    const mechs = u.mechanisms || [];
    if (mechs.includes("SCRAM-SHA-1") && !mechs.includes("SCRAM-SHA-256"))
      legacy.push({ user: uname, db: u.db, mechanisms: mechs });
  });
  return { total: (res.users || []).length, scope, broad_privilege_users: broad, legacy_scram_users: legacy };
});

C.dangerous_roles = TRY(() => {
  if (!customRoles.length && rolesSkipped.includes("admin")) throw new Error("roles in admin could not be read");
  const bad = [];
  customRoles.forEach(r => {
    (r.inheritedPrivileges || r.privileges || []).forEach(p => {
      const anyRes = p.resource && p.resource.anyResource;
      const anyAct = (p.actions || []).includes("anyAction");
      if (anyRes || anyAct) bad.push({ role: r.role, db: r.db, anyResource: !!anyRes, anyAction: !!anyAct });
    });
  });
  return { count: bad.length, roles: bad, databases_not_readable: rolesSkipped };
});

OUT(out);
JS
}

produce_schema() {
  MDB_SCHEMA_MAX="$SCHEMA_MAX_COLLECTIONS" mdb_run_js <<'JS'
const SYS = ["admin", "local", "config"];
const MAXC = Number(process.env.MDB_SCHEMA_MAX) || 2000;
let seenStats = 0, seenIdx = 0, skipStats = 0, skipIdx = 0, failStats = 0, failIdx = 0, checked = 0;
const tick = () => { checked++; if (checked % 100 === 0) PROGRESS("\n  schema: " + checked + " collections checked"); };
const out = { collected_at: new Date().toISOString() };
const dbs = TRY(() => admin.runCommand({ listDatabases: 1 }).databases, []);
let totDb = 0, totData = 0, totStore = 0, totIdx = 0, totIdxSize = 0, totColl = 0;
const userDbs = dbs.filter(d => !SYS.includes(d.name));
const collNames = sdb => TRY(() => sdb.getCollectionInfos({ type: { $ne: "view" } },
  { nameOnly: true, authorizedCollections: true }).map(c => c.name), null);
const userStats = name => {
  const sdb = conn.getDB(name);
  const s = TRY(() => sdb.stats(), {});
  const r = { dataSize: Number(s.dataSize) || 0, storageSize: Number(s.storageSize) || 0,
    indexes: Number(s.indexes) || 0, indexSize: Number(s.indexSize) || 0,
    objects: Number(s.objects) || 0, collections: Number(s.collections) || 0 };
  const names = collNames(sdb);
  if (names) {
    r.collections = names.filter(n => !n.startsWith("system.")).length;
    names.filter(n => n.startsWith("system.") && !n.startsWith("system.buckets.")).forEach(n => {
      const c = TRY(() => sdb.getCollection(n).stats(), null);
      if (!c) return;
      r.dataSize -= Number(c.size) || 0; r.storageSize -= Number(c.storageSize) || 0;
      r.indexes -= Number(c.nindexes) || 0; r.indexSize -= Number(c.totalIndexSize) || 0;
      r.objects -= Number(c.count) || 0;
    });
    Object.keys(r).forEach(k => { if (r[k] < 0) r[k] = 0; });
  }
  return r;
};
const statsOf = {};
userDbs.forEach(d => {
  const s = statsOf[d.name] = userStats(d.name);
  totDb++;
  totData += s.dataSize; totStore += s.storageSize;
  totIdx += s.indexes; totIdxSize += s.indexSize;
  totColl += s.collections;
});
out.totals = { databases: totDb, dataSize: totData, storageSize: totStore,
  indexes: totIdx, indexSize: totIdxSize, collections: totColl };

const onDisk = d => statsOf[d.name].storageSize + statsOf[d.name].indexSize;
const top = userDbs.slice().sort((a, b) => onDisk(b) - onDisk(a)).slice(0, 10);
out.top_databases = top.map(d => Object.assign({ db: d.name }, statsOf[d.name]));

const topColls = [], nearIndexLimit = [], capped = [], unused = [], idxGtData = [];
top.forEach(d => {
  const sdb = conn.getDB(d.name);
  const names = collNames(sdb) || [];
  const cstats = [];
  names.forEach(n => {
    if (n.startsWith("system.")) return;
    if (seenStats >= MAXC) { skipStats++; return; }
    seenStats++; tick();
    const st = TRY(() => sdb.getCollection(n).stats(), null);
    if (!st) { failStats++; return; }
    cstats.push({ ns: st.ns, size: st.size, count: st.count, avgObjSize: st.avgObjSize,
      storageSize: st.storageSize, capped: st.capped, nindexes: st.nindexes, totalIndexSize: st.totalIndexSize });
    if (st.capped) capped.push({ ns: st.ns, maxSize: st.maxSize, max: st.max });
    if (st.nindexes - 1 >= 40) nearIndexLimit.push({ ns: st.ns, nindexes: st.nindexes, secondary: st.nindexes - 1 });
    const ixb = Number(st.totalIndexSize) || 0, stb = Number(st.storageSize) || 0;
    if (ixb >= 1073741824 && ixb > stb)
      idxGtData.push({ ns: st.ns, storageSize: stb, size: Number(st.size) || 0, totalIndexSize: ixb, nindexes: st.nindexes });
    const ix = TRY(() => sdb.getCollection(n).aggregate([{ $indexStats: {} }], { maxTimeMS: 60000 }).toArray(), null);
    if (Array.isArray(ix)) {
      const byName = {};
      ix.forEach(i => {
        if (i.name === "_id_" || !i.accesses) return;
        const e = byName[i.name] || (byName[i.name] = { ops: 0, since: i.accesses.since, spec: i.spec || {} });
        e.ops += Number(i.accesses.ops) || 0;              // ops is a Long in mongosh: add as a number
        if (i.accesses.since < e.since) e.since = i.accesses.since;
      });
      Object.entries(byName).forEach(([name, e]) => {
        if (e.ops === 0)
          unused.push({ ns: st.ns, index: name, since: e.since, unique: !!e.spec.unique,
                        ttl: e.spec.expireAfterSeconds == null ? null : Number(e.spec.expireAfterSeconds) });
      });
    }
  });
  cstats.sort((a, b) => (b.size || 0) - (a.size || 0));
  cstats.slice(0, 5).forEach(c => topColls.push(c));
});
out.top_collections = topColls;
out.collections_near_index_limit = nearIndexLimit;
out.collections_index_gt_data = idxGtData;
out.capped_collections = capped;
out.unused_indexes = unused;

const redundant = [], duplicates = [];
const optsOf = i => ({ collation: JSON.stringify(i.collation || null), unique: !!i.unique, sparse: !!i.sparse,
  partial: JSON.stringify(i.partialFilterExpression || null), ttl: i.expireAfterSeconds == null ? null : i.expireAfterSeconds,
  wildcard: JSON.stringify(i.wildcardProjection || null) });
const sameOpts = (a, b) => JSON.stringify(optsOf(a)) === JSON.stringify(optsOf(b));
const keyList = i => Object.entries(i.key);
userDbs.forEach(d => {
  const sdb = conn.getDB(d.name);
  (collNames(sdb) || []).forEach(n => {
    if (n.startsWith("system.")) return;
    if (seenIdx >= MAXC) { skipIdx++; return; }
    seenIdx++; tick();
    const all = TRY(() => sdb.getCollection(n).getIndexes(), null);
    if (!Array.isArray(all)) { failIdx++; return; }
    const ns = d.name + "." + n;
    const idx = all.filter(i => i.name !== "_id_" && !i.hidden);
    idx.forEach((a, ia) => {
      idx.forEach((b, ib) => {
        if (ib <= ia) return;
        if (JSON.stringify(a.key) === JSON.stringify(b.key) && sameOpts(a, b))
          duplicates.push({ ns, indexes: [a.name, b.name], key: a.key });
      });
    });
    idx.forEach(a => {
      const oa = optsOf(a);
      if (oa.unique || oa.partial !== "null" || oa.sparse || oa.ttl !== null) return;
      const ka = keyList(a);
      idx.forEach(b => {
        if (a === b) return;
        const kb = keyList(b), ob = optsOf(b);
        if (ka.length >= kb.length) return;
        if (ka.concat(kb).some(([k]) => k.includes("$**"))) return;   // wildcard keys are not prefixes
        if (kb.some(([, v]) => ["text", "2dsphere", "2d", "geoHaystack"].includes(v))) return;
        if (ob.partial !== "null" || ob.sparse || oa.collation !== ob.collation) return;
        if (!ka.every(([k, v], p) => kb[p][0] === k && kb[p][1] === v)) return;
        redundant.push({ ns, index: a.name, key: a.key, covered_by: b.name, covered_key: b.key });
      });
    });
  });
});
out.redundant_indexes = redundant;
out.duplicate_indexes = duplicates;
out.schema_limits = { max_collections: MAXC, stats_skipped: skipStats, index_skipped: skipIdx,
  stats_checked: seenStats - failStats, stats_failed: failStats, index_checked: seenIdx - failIdx, index_failed: failIdx,
  top_databases: top.length, databases: userDbs.length };
if (skipStats || skipIdx)
  PROGRESS("\n  schema: over the cap of " + MAXC + " collections; " + skipStats + " + " + skipIdx +
           " skipped (--schema-max-collections)\n");
OUT(out);
JS
}

DENIED_EXTRA=()
denied_commands() {
  local -a f=()
  [ -s "${MDB_TMP:-}/denied" ] && f+=("$MDB_TMP/denied")
  local x; for x in "${DENIED_EXTRA[@]}"; do [ -s "$x" ] && f+=("$x"); done
  [ ${#f[@]} -gt 0 ] || return 0
  sort -u "${f[@]}" | head -n 10 | paste -sd, - | sed 's/,/, /g'
}
say_denied() {
  [ -n "$1" ] && [ "${DENIED_SHOWN:-0}" != 1 ] || return 0
  DENIED_SHOWN=1
  echo "${C_YELLOW}  ! the user may not run: $1. Those parts are missing from the bundle (README → Required privileges).${C_RESET}" >&2
}
tar_owner() {
  TOWNER=()
  [ "$REDACT" = "1" ] || return 0
  case "$(tar --version 2>/dev/null)" in *GNU*) TOWNER=(--owner=0 --group=0 --numeric-owner) ;;
    *) TOWNER=(--uid 0 --gid 0 --uname root --gname root) ;; esac
}

write_manifest() {
  local file="$1" mode="$2" artifacts="$3" warnings="${4:-}" extra="${5:-}" den
  den="$(denied_commands)"
  [ -n "$den" ] && warnings="${warnings:+$warnings;}missing_privileges:not allowed: $den"
  local fpin="$HOSTNAME_S"; [ "$REDACT" = "1" ] && fpin="$(redact_salt)$HOSTNAME_S"
  local fp; fp="$(printf '%s' "$fpin" | shasum -a 256 2>/dev/null | cut -c1-16)"
  [ -z "$fp" ] && fp="$(printf '%s' "$fpin" | sha256sum 2>/dev/null | cut -c1-16)"
  local err=/dev/null; [ -d "${MDB_TMP:-}" ] && err="$MDB_TMP/mongosh.err"
  MDB_MF_FILE="$file" MDB_MF_COLLECTOR_VERSION="$COLLECTOR_VERSION" MDB_MF_KIND="$MC_KIND" MDB_MF_MODE="$mode" \
  MDB_MF_GENERATED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)" MDB_MF_VERSION="$SERVER_VERSION" MDB_MF_TOPOLOGY="$TOPOLOGY" \
  MDB_MF_STORAGE="$STORAGE_ENGINE" MDB_MF_HOST="$HOSTNAME_S" MDB_MF_FCV="$FCV" MDB_MF_FP="$fp" \
  MDB_MF_ARTIFACTS="$artifacts" MDB_MF_WARNINGS="$warnings" MDB_MF_EXTRA="$extra" \
  "$MONGOSH" --nodb --quiet --eval '
    const E = process.env, fs = require("fs");
    const m = {
      collector_version: E.MDB_MF_COLLECTOR_VERSION || "", mc_kind: E.MDB_MF_KIND || "", mode: E.MDB_MF_MODE || "",
      generated_at: E.MDB_MF_GENERATED_AT || "",
      server: { version: E.MDB_MF_VERSION || "", topology: E.MDB_MF_TOPOLOGY || "", storage_engine: E.MDB_MF_STORAGE || "",
                host: E.MDB_MF_HOST || "", fcv: E.MDB_MF_FCV || "", fingerprint: E.MDB_MF_FP || "" },
      artifacts: (E.MDB_MF_ARTIFACTS || "").split(",").filter(a => a).map(a => ({ name: a, schema_version: 1 })),
      warnings: (E.MDB_MF_WARNINGS || "").split(";").filter(w => w)
    };
    (E.MDB_MF_EXTRA || "").split("\n").forEach(l => {
      const i = l.indexOf("="); if (i < 1) return;
      const k = l.slice(0, i), v = l.slice(i + 1);
      m[k] = /^-?[0-9]+$/.test(v) ? Number(v) : v === "true" ? true : v === "false" ? false : v;
    });
    fs.writeFileSync(E.MDB_MF_FILE, JSON.stringify(m, null, 2) + "\n");
  ' 2>>"$err" || { echo "mongodb_collector: could not write $file" >&2; rm -f "$file"; return 1; }
}

timestamp() { date -u +%Y-%m-%d_%H%M%S; }

redact_salt() {
  local s; s="$(state_get redact_salt)"
  if [ -z "$s" ]; then
    s="$(od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -d ' \n')"
    [ -n "$s" ] || s="$(printf '%04x' "$RANDOM" "$RANDOM" "$RANDOM" "$RANDOM" "$RANDOM" "$RANDOM" "$RANDOM" "$RANDOM")"
    [ -n "${REDACT_SALT_MEM:-}" ] && s="$REDACT_SALT_MEM"
    state_set "redact_salt=$s" >/dev/null 2>&1
    local saved; saved="$(state_get redact_salt)"; [ -n "$saved" ] && s="$saved"
  fi
  printf '%s' "$s"
}

redact_host() {
  local h="$1" sum="" salt
  case "$h" in "" | 127.0.0.1 | localhost | ::1) printf '%s' "$h"; return 0 ;; esac
  salt="$(redact_salt)"
  if command -v shasum >/dev/null 2>&1; then sum="$(printf '%s' "$salt$h" | shasum -a 256)"
  elif command -v sha256sum >/dev/null 2>&1; then sum="$(printf '%s' "$salt$h" | sha256sum)"; fi
  if [ -n "$sum" ]; then printf 'host-%s' "${sum:0:12}"; else printf 'host-redacted'; fi
}

uri_hosts() {
  parse_uri "$1"
  local IFS=','; printf '%s' "${URI_HOSTS[*]}"
}

redact_workdir() {
  MDB_RD_DIR="$1" MDB_RD_HOSTS="${HOSTNAME_S:-},$(uri_hosts "$MDB_URI")" MDB_RD_SALT="$(redact_salt)" "$MONGOSH" --nodb --quiet --eval '
    const fs = require("fs"), path = require("path"), zlib = require("zlib"), crypto = require("crypto");
    const dir = process.env.MDB_RD_DIR;
    const SKIP = new Set(["", "?", "localhost", "127.0.0.1", "::1", "*", "0.0.0.0", "::"]);
    const hosts = new Set();
    const add = h => {
      if (h == null || typeof h === "object") return;
      h = String(h).trim();
      const v6 = h.match(/^\[(.+)\](?::\d+)?$/);
      if (v6) h = v6[1]; else if ((h.match(/:/g) || []).length === 1) h = h.replace(/:\d+$/, "");
      if (!SKIP.has(h.toLowerCase())) hosts.add(h);
    };
    (process.env.MDB_RD_HOSTS || "").split(",").forEach(add);
    const HOSTKEYS = new Set(["host", "hostname", "me", "primary", "syncSourceHost", "syncingTo"]);
    const SETKEYS = ["set", "setName", "set_name", "replSet", "replSetName", "replica_set", "configsvrConnectionString", "configDB"];
    const sets = new Set();
    const addSet = v => {
      const i = v.indexOf("/"), name = (i < 0 ? v : v.slice(0, i)).trim();
      if (name) sets.add(name);
      if (i >= 0) v.slice(i + 1).split(",").forEach(add);
    };
    const walk = (o, parent) => {
      if (Array.isArray(o)) { o.forEach(v => walk(v, parent)); return; }
      if (!o || typeof o !== "object") return;
      for (const [k, v] of Object.entries(o)) {
        if (SETKEYS.includes(k) && typeof v === "string") addSet(v);
        else if (HOSTKEYS.has(k) && typeof v === "string") add(v);
        else if (k === "hosts" && Array.isArray(v)) v.forEach(add);
        else if (k === "bindIp" && typeof v === "string") v.split(",").forEach(add);
        else if (k === "name" && parent === "members" && typeof v === "string") add(v);
        walk(v, k);
      }
    };
    const files = [];
    const list = d => fs.readdirSync(d, { withFileTypes: true }).forEach(e => {
      const p = path.join(d, e.name);
      if (e.isDirectory()) list(p); else if (/\.(json|ndjson|ndjson\.gz)$/.test(e.name)) files.push(p);
    });
    list(dir);
    const read = p => p.endsWith(".gz") ? zlib.gunzipSync(fs.readFileSync(p)).toString("utf8") : fs.readFileSync(p, "utf8");
    const write = (p, s) => fs.writeFileSync(p, p.endsWith(".gz") ? zlib.gzipSync(Buffer.from(s, "utf8")) : s);
    for (const p of files) {
      const text = read(p);
      const docs = p.endsWith(".json") ? [text] : text.split("\n").filter(l => l.trim());
      for (const t of docs) { try { walk(JSON.parse(t), ""); } catch (e) { /* non-JSON line */ } }
    }
    const esc = s => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const map = [...hosts].sort((a, b) => b.length - a.length)
      .map(h => [h, "host-" + crypto.createHash("sha256").update((process.env.MDB_RD_SALT || "") + h).digest("hex").slice(0, 12)]);
    const res = map.map(([h, r]) => [new RegExp("(?<![A-Za-z0-9_-])" + esc(h) + "(?![A-Za-z0-9_-])", "g"), r]);
    const keyAlt = SETKEYS.join("|");
    [...sets].sort((a, b) => b.length - a.length).forEach(n => {
      const r = "rs-" + crypto.createHash("sha256").update((process.env.MDB_RD_SALT || "") + "set:" + n).digest("hex").slice(0, 12);
      res.push([new RegExp("(\"(?:" + keyAlt + ")\"\\s*:\\s*\")" + esc(n) + "(?=[\"/])", "g"), "$1" + r]);
      res.push([new RegExp("(\"--(?:replSet|configdb)\"\\s*,\\s*\"|\"--(?:replSet|configdb)=)" + esc(n) + "(?=[\"/])", "g"), "$1" + r]);
    });
    for (const p of files) {
      let s = read(p);
      for (const [re, r] of res) s = s.replace(re, r);
      if (path.basename(p) === "manifest.json") {
        const m = JSON.parse(s); m.redacted = true; s = JSON.stringify(m, null, 2) + "\n";
      }
      write(p, s);
    }
    map.forEach(([h, r]) => print(h + "\t" + r));
  '
}

make_bundle() {
  local name="$1" dir="$2"
  local root="${OUTPUT_ROOT:-$PWD}"
  mkdir -p "$root"
  if [ "$REDACT" = "1" ]; then
    local map orig red
    map="$(redact_workdir "$dir")" || { echo "mongodb_collector: --redact failed; bundle not written" >&2; return 1; }
    while IFS=$'\t' read -r orig red; do
      [ -n "$orig" ] && name="${name//"$(sanitize_tag "$orig")"/$red}"
    done <<< "$map"
  fi
  local path="$root/$name"
  tar_owner
  COPYFILE_DISABLE=1 tar "${TOWNER[@]}" -czf "$path" -C "$dir" . || return 1
  say_denied "$(denied_commands)"
  echo "$path"
}

_oneshot_one() {
  local muri="$1" hf="$2" saved="$MDB_URI"
  MDB_URI="$muri"
  if ! run_capability_probe >/dev/null 2>&1; then
    echo "${C_YELLOW}  ! unreachable member, skipping${C_RESET}" >&2
    MDB_URI="$saved"; return 1
  fi
  local ts; ts="$(timestamp)"
  local work; work="$(mktemp -d "$MDB_TMP/oneshot.XXXXXX")"
  produce_server_status > "$work/server_status.json"
  produce_parameters    > "$work/parameters.json"
  produce_checks        > "$work/checks.json"
  local artifacts="server_status.json,parameters.json,checks.json" warnings=""
  if [ "$hf" = "1" ] && want_host_facts; then
    echo "${C_DIM}  collecting on-host facts (ulimits/df/os-release/NUMA)...${C_RESET}" >&2
    produce_host_facts > "$work/host_facts.json" 2>/dev/null
    [ -s "$work/host_facts.json" ] && artifacts="${artifacts},host_facts.json"
  elif [ "$hf" != "1" ]; then
    warnings="all_members:OS/host metrics not collected — run the collector on each host for those"
  fi
  local tag; tag="$(sanitize_tag "$HOSTNAME_S")"
  local path
  if ! write_manifest "$work/manifest.json" "oneshot" "$artifacts" "$warnings" \
     || ! path="$(make_bundle "mongodb_collector_${tag}_${ts}.tar.gz" "$work")"; then
    echo "${C_YELLOW}  ! bundle not written${C_RESET}" >&2
    MDB_URI="$saved"; return 1
  fi
  MDB_URI="$saved"
  echo "${C_GREEN}  bundle:${C_RESET} $path" >&2
  echo "$path"
  return 0
}

run_oneshot() {
  if [ "$ALL_MEMBERS" = "1" ]; then
    local members; members="$(discover_members)"
    if [ -z "$members" ]; then
      echo "${C_DIM}  not a replica set — collecting the single target${C_RESET}" >&2
      _oneshot_one "$MDB_URI" 1; return
    fi
    echo "${C_DIM}  --all-members: DB metrics from each member (OS metrics need per-host runs)${C_RESET}" >&2
    local hp state ok=0 skipped=""
    while IFS=$'\t' read -r hp state; do
      [ -z "$hp" ] && continue
      echo "${C_DIM}  member ${hp} (${state})${C_RESET}" >&2
      if _oneshot_one "$(member_uri "$MDB_URI" "$hp")" 0; then ok=$((ok + 1)); else skipped="${skipped:+$skipped }$hp"; fi
    done <<< "$members"
    [ -n "$skipped" ] && echo "${C_YELLOW}  ! not collected (down, unreachable or bundle failed): ${skipped}${C_RESET}" >&2
    [ "$ok" -gt 0 ]
  else
    echo "${C_DIM}  collecting server status / parameters / checks...${C_RESET}" >&2
    _oneshot_one "$MDB_URI" 1
  fi
}

_state_file() { echo "${OUTPUT_ROOT:-$PWD}/.collector_state"; }
write_private_file() {
  rm -f "$1" 2>/dev/null
  if ( umask 077; set -C; printf '%s' "$2" > "$1" ) 2>/dev/null && chmod 600 "$1" 2>/dev/null; then return 0; fi
  echo "mongodb_collector: could not write $1" >&2
  return 1
}
state_set() {
  local sf tmp kv key keys=""
  for kv in "$@"; do
    key="${kv%%=*}"
    if [[ "$kv" != *=* || ! "$key" =~ ^[a-z][a-z0-9_]*$ || "$kv" == *[$'\r\n']* ]]; then
      echo "mongodb_collector: refusing an invalid session state record" >&2
      return 1
    fi
    keys="${keys:+$keys|}$key"
  done
  [ -n "$keys" ] || return 0
  sf="$(_state_file)"
  tmp="$(mktemp "${sf}.XXXXXX" 2>/dev/null)" || return 0
  if ! _state_lock "$sf"; then
    rm -f "$tmp"; echo "mongodb_collector: session state is locked ($sf.lock); not saved" >&2; return 1
  fi
  if chmod 600 "$tmp" && { [ ! -f "$sf" ] || awk -v keys="^($keys)=" '$0 !~ keys' "$sf"; } > "$tmp" &&
     printf '%s\n' "$@" >> "$tmp" && mv -f "$tmp" "$sf"; then
    rmdir "$sf.lock" 2>/dev/null; return 0
  fi
  rm -f "$tmp"; rmdir "$sf.lock" 2>/dev/null
  return 1
}
_state_lock() {
  local d="$1.lock" end=$(( SECONDS + 5 )) n=0
  while :; do
    mkdir "$d" 2>/dev/null && return 0
    if (( n++ % 20 == 0 )) && [ -n "$(find "$d" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
      rmdir "$d" 2>/dev/null; continue
    fi
    (( SECONDS < end )) || return 1
    sleep 0.05
  done
}
state_get() {
  local sf; sf="$(_state_file)"
  [[ "${1:-}" =~ ^[a-z][a-z0-9_]*$ ]] || return 1
  [ -f "$sf" ] && sed -n "s/^$1=//p" "$sf" | tail -1
}

_json_top() {
  [ -r "$1" ] || return 0
  MDB_JT_FILE="$1" MDB_JT_KEY="$2" MDB_JT_AS="$3" "$MONGOSH" --nodb --quiet --eval '
    try {
      const E = process.env, j = JSON.parse(require("fs").readFileSync(E.MDB_JT_FILE, "utf8"));
      let v = (j && typeof j === "object") ? j[E.MDB_JT_KEY] : undefined;
      if (v && typeof v === "object") v = v.$numberLong ?? v.$numberInt ?? v.$numberDouble;
      if (E.MDB_JT_AS === "int") {
        const n = Math.floor(Number(v));
        if (v != null && v !== "" && isFinite(n)) print(String(n));
      } else if (typeof v === "string") print(v);
    } catch (e) { }' 2>/dev/null
}
_uptime_of() { _json_top "$1" uptime int; }
_host_of()   { _json_top "$1" host str; }

_pair_snap1() {
  local d="$1" saved="$MDB_URI"
  MDB_URI="$2"
  if ! run_capability_probe >/dev/null 2>&1; then MDB_URI="$saved"; return 1; fi
  mkdir -p "$d/snap1" "$d/snap2"
  produce_server_status > "$d/snap1/server_status.json"
  produce_checks        > "$d/snap1/checks.json"
  produce_parameters    > "$d/parameters.json"
  if [ "$3" = "1" ] && want_host_facts; then
    echo "${C_DIM}  collecting on-host facts...${C_RESET}" >&2
    produce_host_facts > "$d/host_facts.json" 2>/dev/null
  fi
  printf '%s\n' "$HOSTNAME_S" "$SERVER_VERSION" "$TOPOLOGY" "$STORAGE_ENGINE" "$FCV" > "$d/meta"
  MDB_URI="$saved"
  [ -s "$d/snap1/server_status.json" ]
}

run_pair() {
  local du
  du="$(to_seconds "$DURATION")"
  [ -n "$DURATION" ] && [ "$du" = "__invalid__" ] && { echo "invalid --duration: $DURATION" >&2; return 1; }
  [ -z "$du" ] && du=86400
  local min="${MDB_PAIR_MIN_SEC:-60}"
  if [ "$du" -lt "$min" ] || [ "$du" -gt 604800 ]; then
    echo "invalid --duration: ${DURATION:-24h} (pair wait must be between ${min}s and 7d)" >&2; return 1
  fi

  local root="${OUTPUT_ROOT:-$PWD}"; mkdir -p "$root"
  local epid; epid="$(pair_running)"
  if [ -n "$epid" ]; then
    echo "${C_YELLOW}  a pair collection is already running (pid $epid).${C_RESET}" >&2
    echo "  Finalize now: ${SELF} --attach=$epid --output-dir=$root" >&2
    return 1
  fi

  local wd="$root/.pair"; rm -rf "$wd"; mkdir -p "$wd"
  local ts snap1_at tag seed="$MDB_URI" members="" hp st i=0 n=0 exp="" skipped="" scope
  ts="$(timestamp)"; snap1_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; tag="$(sanitize_tag "$HOSTNAME_S")"
  local s_host="$HOSTNAME_S" s_ver="$SERVER_VERSION" s_topo="$TOPOLOGY" s_store="$STORAGE_ENGINE" \
        s_fcv="$FCV" s_auth="$AUTH_ENABLED" s_atlas="$IS_ATLAS" s_major="$SERVER_MAJOR"
  [ "$ALL_MEMBERS" = "1" ] && members="$(discover_members)"
  if [ -n "$members" ]; then
    echo "${C_DIM}  snapshot 1 of each member (DB metrics only; OS metrics need per-host runs)...${C_RESET}" >&2
    echo all > "$wd/scope"
    while IFS=$'\t' read -r hp st; do
      [ -z "$hp" ] && continue
      i=$((i + 1))
      echo "${C_DIM}  member ${hp} (${st})${C_RESET}" >&2
      if _pair_snap1 "$wd/m$i" "$(member_uri "$seed" "$hp")" 0; then
        printf '%s\n' "$hp" > "$wd/m$i/target"
        n=$((n + 1)); exp="${exp:+$exp;}$root/mongodb_collector_pair_$(bundle_tag "$HOSTNAME_S")_${ts}.tar.gz"
      else
        rm -rf "$wd/m$i"; skipped="${skipped:+$skipped }$hp"
        echo "${C_YELLOW}  ! unreachable member, skipping${C_RESET}" >&2
      fi
    done <<< "$members"
    scope="all $n members"; [ "$n" = 1 ] && scope="1 member"
  else
    echo "${C_DIM}  snapshot 1...${C_RESET}" >&2
    echo one > "$wd/scope"
    if _pair_snap1 "$wd/m1" "$seed" 1; then
      n=1; exp="$root/mongodb_collector_pair_$(bundle_tag "$HOSTNAME_S")_${ts}.tar.gz"
      case "$seed" in
        mongodb+srv://*|*replicaSet=*) [ "$TOPOLOGY" = replicaSet ] && [ -n "$MEMBER_NAME" ] && printf '%s\n' "$MEMBER_NAME" > "$wd/m1/target" ;;
      esac
    fi
    scope="this server only"
  fi
  MDB_URI="$seed"; HOSTNAME_S="$s_host"; SERVER_VERSION="$s_ver"; TOPOLOGY="$s_topo"; STORAGE_ENGINE="$s_store"
  FCV="$s_fcv"; AUTH_ENABLED="$s_auth"; IS_ATLAS="$s_atlas"; SERVER_MAJOR="$s_major"
  [ -n "$skipped" ] && echo "${C_YELLOW}  ! not collected (down/unreachable): ${skipped}${C_RESET}" >&2
  if [ "$n" = 0 ]; then
    rm -rf "$wd"; echo "${C_RED}  snapshot 1 failed: no server could be reached${C_RESET}" >&2; return 1
  fi
  local urifile="$wd/.uri"
  write_private_file "$urifile" "$seed" || { rm -rf "$wd"; return 1; }

  local -a fargs=(--mode=pair-finalizer --uri-file="$urifile" --output-dir="$root")
  [ "$REDACT" = "1" ] && fargs+=(--redact)
  fargs+=(--js-timeout="$JS_TIMEOUT" --schema-max-collections="$SCHEMA_MAX_COLLECTIONS")
  PAIR_WORKDIR="$wd" PAIR_DURATION_SEC="$du" PAIR_SNAP1_AT="$snap1_at" PAIR_TS="$ts" PAIR_TAG="$tag" \
    detach_run "$root/.pair_finalizer.log" bash "$SELF" "${fargs[@]}"
  local pid=$DETACHED_PID
  disown 2>/dev/null || true
  state_set "one_time_mode=pair" "one_time_pair_pid=$pid" "one_time_first_snap_at=$snap1_at" \
            "one_time_pair_duration_sec=$du" "one_time_pair_workdir=$wd" \
            "one_time_pair_tag=$tag" "one_time_pair_ts=$ts" "one_time_completed_at=" \
            "one_time_pair_redact=$REDACT" "one_time_pair_scope=$scope" "one_time_pair_bundles="

  local pends; pends="$(epoch_short $(( $(date +%s) + du )))"
  state_set "one_time_pair_expected=$exp" "one_time_pair_ends_at=$pends"
  echo "${C_GREEN}  pair started${C_RESET} — snapshot 1 taken ($scope); snapshot 2 in $(fmt_seconds "$du") (pid $pid)." >&2
  echo "  ${C_DIM}Safe to quit. Finalize early / on return:${C_RESET} ${SELF} --attach=$pid --output-dir=$root" >&2
  local what="the bundle"; [ "$n" -gt 1 ] && what="one bundle per member"
  print_ship_list "Snapshot 2 at about $pends writes $what to ship:" "$root" "$exp"
}

iso_epoch() {
  [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
  date -u -d "$1" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null; }

_pair_finish() {
  local d="$1" seed="$2" elapsed="$3" snap1_at="$4" ts="$5" scope="$6"
  local host="" target="" tries=0 max=10 warnings="" h1 h2
  [ -f "$d/meta" ] && host="$(head -1 "$d/meta")"
  [ -f "$d/target" ] && target="$(head -1 "$d/target")"
  MDB_URI="$seed"
  if [ -n "$target" ]; then
    valid_member_address "$target" || { echo "pair finalizer: invalid member address" >&2; return 1; }
    MDB_URI="$(member_uri "$seed" "$target")"; max=1
  fi
  while ! run_capability_probe >/dev/null 2>&1; do
    tries=$((tries + 1)); [ "$tries" -ge "$max" ] && break; sleep 3
  done
  if [ "$tries" -ge "$max" ]; then
    echo "${C_YELLOW}! ${host:-${target:-server}}: not reachable for snapshot 2 — no bundle for it${C_RESET}" >&2
    return 1
  fi

  local snap2_at; snap2_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  produce_server_status > "$d/snap2/server_status.json"
  produce_checks        > "$d/snap2/checks.json"
  local up2 restart=false; up2="$(_uptime_of "$d/snap2/server_status.json")"
  [ -n "$up2" ] && [ "$up2" -lt "$elapsed" ] 2>/dev/null && restart=true
  h1="$(_host_of "$d/snap1/server_status.json")"; h2="$(_host_of "$d/snap2/server_status.json")"
  if [ -n "$h1" ] && [ -n "$h2" ] && [ "$h1" != "$h2" ]; then
    warnings="pair_host_changed:snapshot 1 on $h1, snapshot 2 on $h2"
    echo "${C_YELLOW}! snapshot 2 came from $h2, not $h1: the report shows no rates for it${C_RESET}" >&2
  fi
  [ "$scope" = "all" ] && warnings="all_members:OS/host metrics not collected — run the collector on each host for those${warnings:+;$warnings}"

  local artifacts="snap1/server_status.json,snap1/checks.json,snap2/server_status.json,snap2/checks.json,parameters.json"
  [ -s "$d/host_facts.json" ] && artifacts="${artifacts},host_facts.json"
  local extra
  extra="$(printf 'snap1_at=%s\nsnap2_at=%s\nduration_sec=%s\nrestart_between_snaps=%s' \
           "$snap1_at" "$snap2_at" "$elapsed" "$restart")"
  write_manifest "$d/manifest.json" "pair" "$artifacts" "$warnings" "$extra" || return 2
  local pack="$d.pack" path; rm -rf "$pack"
  cp -Rp "$d" "$pack" || { rm -rf "$pack"; return 2; }
  rm -f "$pack/meta" "$pack/target" "$pack/.uri"
  if ! path="$(make_bundle "mongodb_collector_pair_$(sanitize_tag "${host:-$HOSTNAME_S}")_${ts}.tar.gz" "$pack")"; then
    rm -rf "$pack"; return 2
  fi
  rm -rf "$pack"
  echo "${C_GREEN}pair bundle:${C_RESET} $path" >&2
  echo "$path"
}

pair_finalizer_main() {
  local wd="${PAIR_WORKDIR:-}" du="${PAIR_DURATION_SEC:-0}" snap1_at="${PAIR_SNAP1_AT:-}"
  local ts="${PAIR_TS:-$(timestamp)}"
  [ -d "$wd" ] || { echo "pair finalizer: workdir missing" >&2; return 1; }
  local start elapsed=0 chunk=60 sp
  start=$SECONDS; [ "$du" -lt "$chunk" ] && chunk="$du"
  trap 'PAIR_STOP=1' INT TERM
  while [ "$elapsed" -lt "$du" ] && [ "$PAIR_STOP" -eq 0 ]; do
    chunk=$(( du - elapsed )); [ "$chunk" -gt 60 ] && chunk=60
    sleep "$chunk" & sp=$!
    wait "$sp" 2>/dev/null; kill "$sp" 2>/dev/null
    elapsed=$(( SECONDS - start ))
  done
  trap - INT TERM
  if [ "$du" -eq 0 ] && [ -n "$snap1_at" ]; then
    local t1; t1="$(iso_epoch "$snap1_at")"
    [ -n "$t1" ] && [ "$(( $(date +%s) - t1 ))" -gt 0 ] && elapsed=$(( $(date +%s) - t1 ))
  fi

  local seed="$MDB_URI" scope d path paths=""
  scope="$(cat "$wd/scope" 2>/dev/null)"
  local -a dirs=()
  if [ -d "$wd/snap1" ]; then dirs=("$wd")
  else for d in "$wd"/m*; do [ -d "$d/snap1" ] && dirs+=("$d"); done; fi
  local rc kept=0
  for d in "${dirs[@]}"; do
    path="$(_pair_finish "$d" "$seed" "$elapsed" "$snap1_at" "$ts" "$scope")"; rc=$?
    if [ "$rc" -eq 0 ]; then paths="${paths:+$paths;}$path"; fi
    if [ "$rc" -eq 2 ]; then kept=$((kept + 1))
    elif [ "$d" != "$wd" ]; then rm -rf "$d"; fi
  done
  MDB_URI="$seed"
  [ -n "$paths" ] && auto_pack_session "${paths##*;}"
  if [ "$kept" -gt 0 ]; then
    state_set "one_time_pair_pid=" "one_time_pair_bundles=$paths" ${paths:+"last_bundle=${paths##*;}"}
    echo "pair finalizer: $kept bundle(s) not written; their snapshots are kept — open the menu to finalize again" >&2
    [ -n "$paths" ] && printf '%s\n' "$paths" | tr ';' '\n'
    return 1
  fi
  rm -rf "$wd"
  state_set "one_time_second_snap_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            "one_time_completed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" "one_time_pair_pid=" \
            "one_time_pair_bundles=$paths" ${paths:+"last_bundle=${paths##*;}"}
  [ -n "$paths" ] || { echo "pair finalizer: no server reachable for snapshot 2 — no bundle" >&2; return 1; }
  printf '%s\n' "$paths" | tr ';' '\n'
}

pair_incomplete() {
  [ "$(state_get one_time_mode)" = "pair" ] || return 1
  [ -n "$(state_get one_time_completed_at)" ] && return 1
  [ -n "$(pair_running)" ] && return 1
  local wd d; wd="$(state_get one_time_pair_workdir)"
  [ -n "$wd" ] || return 1
  [ -d "$wd/snap1" ] && return 0
  for d in "$wd"/m*; do [ -d "$d/snap1" ] && return 0; done
  return 1
}

pair_recovery_prompt() {
  [ -t 0 ] || return 0
  pair_incomplete || return 0
  local wd; wd="$(state_get one_time_pair_workdir)"
  local ans
  echo "${C_YELLOW}  A previous pair collection is incomplete (finalizer not running).${C_RESET}" >&2
  read -e -r -p "  Take snapshot 2 now and finalize it? [Y/n]: " ans
  case "${ans:-Y}" in
    n|N) : ;;
    *) [ -f "$wd/.uri" ] && MDB_URI="$(cat "$wd/.uri")"
       [ "$(state_get one_time_pair_redact)" = "1" ] && REDACT=1
       run_capability_probe >/dev/null 2>&1 && \
         PAIR_WORKDIR="$wd" PAIR_DURATION_SEC=0 PAIR_SNAP1_AT="$(state_get one_time_first_snap_at)" \
           PAIR_TS="$(state_get one_time_pair_ts)" PAIR_TAG="$(state_get one_time_pair_tag)" pair_finalizer_main ;;
  esac
}

run_security() {
  local ts; ts="$(timestamp)"
  local work="$MDB_TMP/security"; mkdir -p "$work"
  echo "${C_DIM}  running security audit...${C_RESET}" >&2
  produce_security > "$work/security.json"; local prc=$?
  local tag; tag="$(sanitize_tag "$HOSTNAME_S")"
  local path warn=""
  [ "$prc" -eq 124 ] && warn="audit_timed_out:the security audit hit --js-timeout — security.json records the timeout, not results"
  if ! write_manifest "$work/manifest.json" "security" "security.json" "$warn" \
     || ! path="$(make_bundle "mongodb_collector_security_${tag}_${ts}.tar.gz" "$work")"; then
    echo "${C_YELLOW}  ! bundle not written${C_RESET}" >&2; return 1
  fi
  echo "${C_GREEN}  bundle:${C_RESET} $path" >&2
  echo "$path"
  [ "$prc" -eq 124 ] && { echo "${C_YELLOW}  ! the security audit timed out after ${JS_TIMEOUT}s; the bundle records the timeout, not results.${C_RESET}" >&2
    echo "    Run it again with a longer limit, e.g. --mode=security --js-timeout=$(( JS_TIMEOUT * 3 ))" >&2; return 1; }
  return 0
}

run_schema() {
  local ts; ts="$(timestamp)"
  local work="$MDB_TMP/schema"; mkdir -p "$work"
  echo "${C_DIM}  running schema audit (may take a while on large deployments)...${C_RESET}" >&2
  produce_schema > "$work/schema.json"; local prc=$?
  local tag; tag="$(sanitize_tag "$HOSTNAME_S")"
  local path warn=""
  [ "$prc" -eq 124 ] && warn="audit_timed_out:the schema audit hit --js-timeout — schema.json records the timeout, not results"
  if ! write_manifest "$work/manifest.json" "schema" "schema.json" "$warn" \
     || ! path="$(make_bundle "mongodb_collector_schema_${tag}_${ts}.tar.gz" "$work")"; then
    echo "${C_YELLOW}  ! bundle not written${C_RESET}" >&2; return 1
  fi
  echo "${C_GREEN}  bundle:${C_RESET} $path" >&2
  echo "$path"
  [ "$prc" -eq 124 ] && { echo "${C_YELLOW}  ! the schema audit timed out after ${JS_TIMEOUT}s; the bundle records the timeout, not results.${C_RESET}" >&2
    echo "    Run it again with a longer limit, e.g. --mode=schema --js-timeout=$(( JS_TIMEOUT * 3 ))" >&2; return 1; }
  return 0
}

_os_bytes_init() { OS_BYTES=0; [ -f "$1" ] && OS_BYTES="$(wc -c < "$1" | tr -d ' ')"; }
_os_append() {
  kill -0 "$$" 2>/dev/null || return 1
  if (( OS_BYTES + ${#2} > OS_NDJSON_MAX )); then : > "$1.capped"; return 1; fi
  printf '%s' "$2" >> "$1"; OS_BYTES=$(( OS_BYTES + ${#2} ))
}

os_collect_vmstat() {
  local iv="$1" out="$2" sb="" vp="" line
  trap '[ -n "$vp" ] && kill "$vp" 2>/dev/null; exit 0' TERM
  _os_bytes_init "$out"
  command -v stdbuf >/dev/null 2>&1 && sb="stdbuf -oL"
  exec 3< <(echo "$BASHPID"; exec env LC_ALL=C $sb vmstat -n "$iv" 2>/dev/null)
  read -r vp <&3; read -r _ <&3; read -r _ <&3
  local -a f
  while read -r -a f <&3; do
    [ ${#f[@]} -ge 17 ] || continue
    [[ "${f[*]:0:17}" =~ ^[0-9]+( [0-9]+){16}$ ]] || continue
    printf -v line '{"ts":"%s","r":%s,"b":%s,"swpd":%s,"free":%s,"buff":%s,"cache":%s,"si":%s,"so":%s,"bi":%s,"bo":%s,"in":%s,"cs":%s,"us":%s,"sy":%s,"id":%s,"wa":%s,"st":%s}\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${f[@]:0:17}"
    _os_append "$out" "$line" || break
  done
  kill "$vp" 2>/dev/null; exec 3<&-
}

os_collect_free() {
  local sp="" chunk
  trap '[ -n "$sp" ] && kill "$sp" 2>/dev/null; exit 0' TERM
  _os_bytes_init "$2"
  while :; do
    chunk="$(LC_ALL=C free -m 2>/dev/null | awk -v ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '/^Mem:/{printf "{\"ts\":\"%s\",\"total\":%s,\"used\":%s,\"free\":%s,\"shared\":%s,\"buffcache\":%s,\"available\":%s}\n", ts,$2,$3,$4,$5,$6,$7}')"
    if [ -n "$chunk" ]; then _os_append "$2" "$chunk"$'\n' || break; fi
    sleep "$1" & sp=$!; wait "$sp"; sp=""
  done
}

os_collect_network() {
  local sp="" chunk
  trap '[ -n "$sp" ] && kill "$sp" 2>/dev/null; exit 0' TERM
  _os_bytes_init "$2"
  while :; do
    chunk="$(awk -v ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      'NR>2{gsub(/:/," "); if ($1!="lo") printf "{\"ts\":\"%s\",\"iface\":\"%s\",\"rx_bytes\":%s,\"tx_bytes\":%s}\n", ts,$1,$2,$10}' \
      /proc/net/dev)"
    if [ -n "$chunk" ]; then _os_append "$2" "$chunk"$'\n' || break; fi
    sleep "$1" & sp=$!; wait "$sp"; sp=""
  done
}

os_collect_iostat() {
  local -a cols; local ts="" ip="" line
  local sb=""; command -v stdbuf >/dev/null 2>&1 && sb="stdbuf -oL"
  trap '[ -n "$ip" ] && kill "$ip" 2>/dev/null; exit 0' TERM
  _os_bytes_init "$2"
  exec 3< <(echo "$BASHPID"; exec env LC_ALL=C $sb iostat -dxk "$1" 2>/dev/null)
  read -r ip <&3
  while IFS= read -r line <&3; do
    case "$line" in
      Device*) read -ra cols <<< "$line"; ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; continue ;;
      Linux*|"") continue ;;
    esac
    [ "${#cols[@]}" -gt 1 ] || continue
    local -a vals; read -ra vals <<< "$line"
    local dev="${vals[0]}"; case "$dev" in loop*) continue ;; esac
    local obj="{\"ts\":\"$ts\",\"device\":\"$dev\"" i key val
    for (( i = 1; i < ${#cols[@]} && i < ${#vals[@]}; i++ )); do
      key="${cols[$i]//[^a-zA-Z0-9]/_}"; key="${key#_}"; key="${key%_}"
      val="${vals[$i]}"
      case "$val" in ''|*[!0-9.]*) val="\"$val\"" ;; esac
      obj="$obj,\"$key\":$val"
    done
    _os_append "$2" "$obj}"$'\n' || break
  done
  kill "$ip" 2>/dev/null; exec 3<&-
}

_write_sampler_js() {
  local file="$1" iv="$2" du="$3" dur_ms=0
  [ -n "$du" ] && dur_ms=$(( du * 1000 ))
  { mdb_prelude
    printf 'const INTERVAL_MS=%s;\n' "$(( iv * 1000 ))"
    printf 'const DURATION_MS=%s;\n' "$dur_ms"
    printf 'const OWNER_PID=%s;\n' "$$"
    cat <<JS
$TS_SUBTREE_JS
const start = Date.now();
let prevUptime = null, prevOk = null;
function lag() {
  return TRY(() => {
    const rs = admin.runCommand({ replSetGetStatus: 1 });
    let prim = null, self = null;
    (rs.members || []).forEach(m => { if (m.state === 1) prim = m.optimeDate; if (m.self) self = m; });
    if (prim && self && self.optimeDate) return Math.max(0, (prim - self.optimeDate) / 1000);
    return null;
  }, null);
}
function myRole() {
  return TRY(() => {
    const h = admin.runCommand({ hello: 1 });
    if (!h.setName) return null;
    return h.isWritablePrimary ? "PRIMARY" : (h.arbiterOnly ? "ARBITER" : (h.secondary ? "SECONDARY" : null));
  }, null);
}
function selfCounters() {
  return TRY(() => {
    const s = admin.runCommand({ serverStatus: 1, wiredTiger: 0, tcmalloc: 0, locks: 0, repl: 0, transactions: 0,
                                 storageEngine: 0, network: 0, opLatencies: 0, asserts: 0, connections: 0 });
    const q = s.metrics.queryExecutor, cs = q.collectionScans;
    return { cs: Number(cs.nonTailable != null ? cs.nonTailable : cs.total), so: Number(q.scannedObjects),
             q: Number(s.opcounters.query), ret: Number(s.metrics.document.returned) };
  }, null);
}
let oplogInfoAllowed = true;   // becomes false after Atlas refuses getReplicationInfo (AtlasError)
function oplogWindowH() {
  let w = null;
  if (oplogInfoAllowed) {
    try { w = admin.getSiblingDB("local").getReplicationInfo().timeDiffHours; }
    catch (e) { if (e.codeName === "AtlasError") oplogInfoAllowed = false; }
  }
  if (w !== null) return { oplogWindowH: w };
  const a = TRY(() => {
    const local = admin.getSiblingDB("local");
    const first = local.oplog.rs.find({}, { ts: 1 }).sort({ \$natural: 1 }).limit(1).next();
    const last = local.oplog.rs.find({}, { ts: 1 }).sort({ \$natural: -1 }).limit(1).next();
    const info = local.getCollectionInfos({ name: "oplog.rs" })[0];
    return { window_h: (last.ts.getHighBits() - first.ts.getHighBits()) / 3600,
             size_mb: info.options.size / 1048576 };
  }, null);
  return a ? { oplogWindowH: a.window_h, oplogSizeMB: a.size_mb } : { oplogWindowH: null };
}
const ownerAlive = () => { try { process.kill(OWNER_PID, 0); return true; } catch (e) { return e.code === "EPERM"; } };
while (true) {
  if (!ownerAlive()) break;
  const loopStart = Date.now();   // samples start every INTERVAL_MS: the sample's own time is not added
  const ss = TRY(() => admin.serverStatus(), null);
  const now = new Date();
  if (ss) {
    const restart = (prevUptime !== null && ss.uptime < prevUptime);
    prevUptime = ss.uptime;
    const repl = { lagSeconds: lag(), role: myRole() };
    const c0 = selfCounters();
    Object.assign(repl, oplogWindowH());
    const c1 = selfCounters();
    const rec = { ts: now.toISOString(), uptime: ss.uptime, restart_detected: restart,
                  status: pick(ss), repl };
    if (c0 && c1) rec.self = { coll_scans: c1.cs - c0.cs, scanned_objects: c1.so - c0.so,
                               op_query: c1.q - c0.q, doc_returned: c1.ret - c0.ret };
    const late = prevOk === null ? 0 : (now - prevOk) - INTERVAL_MS;
    if (late > INTERVAL_MS) rec.gap_seconds = Math.round(late / 1000);
    prevOk = now;
    OUT(rec);
  } else {
    OUT({ ts: now.toISOString(), error: "serverStatus failed" });
  }
  if (typeof DURATION_MS === "number" && !isNaN(DURATION_MS) && DURATION_MS > 0 &&
      (Date.now() - start) + INTERVAL_MS > DURATION_MS) break;
  const wait = INTERVAL_MS - (Date.now() - loopStart);   // sample slower than the interval: next one at once
  if (wait > 0) sleep(wait);
}
JS
  } > "$file"
}

TS_RUNNER_PID=""
_ts_front_stop() {
  [ -n "$TS_RUNNER_PID" ] && kill -TERM "$TS_RUNNER_PID" 2>/dev/null
  echo "${C_DIM}  stopping sampler and finalizing...${C_RESET}" >&2
}
run_timeseries() {
  local iv du
  iv="$(to_seconds "$INTERVAL")"; du="$(to_seconds "$DURATION")"
  [ "$iv" = "__invalid__" ] && { echo "invalid --interval: $INTERVAL" >&2; return 1; }
  [ -n "$DURATION" ] && [ "$du" = "__invalid__" ] && { echo "invalid --duration: $DURATION" >&2; return 1; }
  if [ "$iv" -lt 20 ] || [ "$iv" -gt 600 ]; then
    echo "invalid --interval: $INTERVAL (must be between 20s and 10m)" >&2; return 1
  fi

  local root="${OUTPUT_ROOT:-$PWD}"; mkdir -p "$root"
  local epid; epid="$(ts_running)"
  if [ -n "$epid" ]; then
    echo "${C_YELLOW}  a time-series collection is already running (pid $epid).${C_RESET}" >&2
    echo "  Stop and finalize it: ${SELF} --attach=$epid --output-dir=$root" >&2
    return 1
  fi

  local ppid; ppid="$(pair_running)"
  if [ -n "$ppid" ]; then
    echo "${C_YELLOW}  a one-time pair is waiting for snapshot 2 (pid $ppid); a time-series cannot run while it waits.${C_RESET}" >&2
    echo "  Finish the pair first: ${SELF} --attach=$ppid --output-dir=$root, then [2] (snapshot 2 now)." >&2
    return 1
  fi

  local urifile="$root/.timeseries.uri"
  write_private_file "$urifile" "$MDB_URI" || return 1
  local -a rargs=(--mode=timeseries-runner --uri-file="$urifile" --output-dir="$root"
                  --interval="$INTERVAL" --skip-missing-tools)
  [ -n "$DURATION" ]          && rargs+=(--duration="$DURATION")
  if [ "$ALL_MEMBERS" = "1" ]; then rargs+=(--all-members); else rargs+=(--this-server-only); fi
  [ "$REDACT" = "1" ]         && rargs+=(--redact)
  rargs+=(--js-timeout="$JS_TIMEOUT" --schema-max-collections="$SCHEMA_MAX_COLLECTIONS")
  local scope="this server only"; [ "$ALL_MEMBERS" = "1" ] && scope="all members"
  state_set "ts_pid=" "ts_completed_at=" "ts_bundles=" "ts_interval=$(fmt_seconds "$iv")" "ts_started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" "ts_scope=$scope"
  local stamp expected ends=""; stamp="$(timestamp)"
  expected="$(ts_bundle_paths "$root" "$stamp" | paste -sd ';' -)"
  [ -n "$du" ] && ends="$(epoch_short $(( $(date +%s) + du )))"
  state_set "ts_expected=$expected" "ts_ends_at=$ends"
  TS_STAMP="$stamp" detach_run "$root/.timeseries_runner.log" bash "$SELF" "${rargs[@]}"
  TS_RUNNER_PID=$DETACHED_PID
  disown 2>/dev/null || true
  state_set "ts_pid=$TS_RUNNER_PID"

  local du_disp="until stopped"; [ -n "$du" ] && du_disp="for $(fmt_seconds "$du")"
  echo "${C_GREEN}  time-series started${C_RESET} (pid $TS_RUNNER_PID): sampling every $(fmt_seconds "$iv") ${du_disp}." >&2
  echo "  ${C_DIM}Ctrl-C stops and finalizes now. Closing the terminal keeps it running;${C_RESET}" >&2
  echo "  ${C_DIM}finish it later with:${C_RESET} ${SELF} --attach=$TS_RUNNER_PID --output-dir=$root" >&2
  if [ -n "$ends" ]; then print_ship_list "It stops by itself at about $ends and writes the bundle(s) to ship:" "$root" "$expected"
  elif [ "${MENU_MODE:-}" = "1" ]; then print_ship_list "When stopped with [8] it writes the bundle(s) to ship:" "$root" "$expected"
  else print_ship_list "When stopped (Ctrl-C here, or --attach then [8]) it writes the bundle(s) to ship:" "$root" "$expected"; fi
  if [ "${MENU_MODE:-}" = "1" ]; then
    echo "  ${C_DIM}It runs in the background and the menu is free. Stop it and write the bundle with the command above.${C_RESET}" >&2
    return 0
  fi

  trap '_ts_front_stop' INT TERM
  trap 'exit 129' HUP
  wait_gone "$TS_RUNNER_PID"
  set_default_traps
  rm -f "$urifile"

  local bundles b; bundles="$(state_get ts_bundles)"
  if [ -z "$(state_get ts_completed_at)" ] || [ -z "$bundles" ]; then
    echo "${C_RED}  time-series runner ended without a bundle; see $root/.timeseries_runner.log${C_RESET}" >&2
    tail -5 "$root/.timeseries_runner.log" >&2 2>/dev/null
    return 1
  fi
  local -a blist=()
  IFS=';' read -r -a blist <<< "$bundles"
  for b in "${blist[@]}"; do [ -n "$b" ] || continue; echo "${C_GREEN}  bundle:${C_RESET} $b" >&2; echo "$b"; done
}

SAMPLER_PID=""
_timeseries_main() {
  local iv du
  iv="$(to_seconds "$INTERVAL")"; du="$(to_seconds "$DURATION")"
  [ "$iv" = "__invalid__" ] && { echo "invalid --interval: $INTERVAL" >&2; return 1; }
  [ -n "$DURATION" ] && [ "$du" = "__invalid__" ] && { echo "invalid --duration: $DURATION" >&2; return 1; }
  if [ "$iv" -lt 20 ] || [ "$iv" -gt 600 ]; then
    echo "invalid --interval: $INTERVAL (must be between 20s and 10m)" >&2; return 1
  fi
  local du_disp="until Ctrl-C"; [ -n "$du" ] && du_disp="for $(fmt_seconds "$du")"

  local sfile="$MDB_TMP/sampler.js"
  _write_sampler_js "$sfile" "$iv" "$du"

  if [ "$ALL_MEMBERS" = "1" ]; then run_ts_all_members "$iv" "$du" "$sfile"; return $?; fi

  echo "${C_DIM}  sampling every $(fmt_seconds "$iv") ${du_disp}...${C_RESET}" >&2
  local ts; ts="${TS_STAMP:-$(timestamp)}"
  local work="${OUTPUT_ROOT:-$PWD}/.timeseries_work"; rm -rf "$work"; mkdir -p "$work"
  produce_parameters > "$work/parameters.json"
  produce_checks     > "$work/checks.json"
  local ndjson="$work/server_status.ndjson"

  SAMPLER_PID=""; OS_PIDS=()
  local os_artifacts=""
  if [ "$TS_STOP" != "1" ]; then
  ( MDB_URI="$(single_member_uri)" MDB_DENIED_FILE="$MDB_TMP/denied" "$MONGOSH" --nodb --quiet --file "$sfile" >>"$ndjson" 2>>"$MDB_TMP/mongosh.err" ) &
  SAMPLER_PID=$!

  if os_tool_present vmstat;  then os_collect_vmstat  "$iv" "$work/os_vmstat.ndjson" & OS_PIDS+=("$!"); fi
  if os_tool_present iostat;  then os_collect_iostat  "$iv" "$work/os_iostat.ndjson" & OS_PIDS+=("$!"); fi
  if os_tool_present free;    then os_collect_free    "$iv" "$work/os_free.ndjson"   & OS_PIDS+=("$!"); fi
  if os_tool_present network; then os_collect_network "$iv" "$work/os_net.ndjson"    & OS_PIDS+=("$!"); fi
  [ ${#OS_TOOLS_PRESENT[@]} -gt 0 ] && echo "${C_DIM}  OS collectors: ${OS_TOOLS_PRESENT[*]}${C_RESET}" >&2
  fi

  trap 'TS_STOP=1; ts_stop' INT TERM
  [ "$TS_STOP" = "1" ] && ts_stop
  while kill -0 "$SAMPLER_PID" 2>/dev/null; do
    if [ "$TS_STOP" = "1" ]; then ts_stop; sleep 1 & wait $! 2>/dev/null; else wait "$SAMPLER_PID"; fi
  done
  ts_stop
  set_default_traps

  local n=0; [ -f "$ndjson" ] && n="$(wc -l < "$ndjson" | tr -d ' ')"
  if [ "${n:-0}" -eq 0 ]; then
    echo "${C_YELLOW}  stopped before the first sample: no time-series bundle written${C_RESET}" >&2
    rm -rf "$work"
    return 0
  fi
  echo "${C_DIM}  captured ${n:-0} samples; finalizing...${C_RESET}" >&2
  local gapw; gapw="$(_ts_gap_warning "$ndjson")"
  [ -n "$gapw" ] && echo "${C_YELLOW}  ! ${gapw#sample_gaps:} gap(s) in the series (server unreachable)${C_RESET}" >&2
  gzip -f "$ndjson"
  local capw; capw="$(_ts_os_cap_warning "$work")"
  [ -n "$capw" ] && echo "${C_YELLOW}  ! OS metrics stopped at the ${OS_NDJSON_MAX}-byte file cap: ${capw#os_capped:}${C_RESET}" >&2
  local osf; for osf in os_vmstat os_iostat os_free os_net; do
    if [ -s "$work/$osf.ndjson" ]; then gzip -f "$work/$osf.ndjson"; os_artifacts="${os_artifacts},$osf.ndjson.gz"
    else rm -f "$work/$osf.ndjson"; fi
  done
  local warnings=""
  [ ${#OS_TOOLS_MISSING[@]} -gt 0 ] && warnings="$(IFS=,; echo "os_tools_missing:${OS_TOOLS_MISSING[*]}")"
  [ -n "$gapw" ] && warnings="${warnings:+$warnings;}$gapw"
  [ -n "$capw" ] && warnings="${warnings:+$warnings;}$capw"
  [ "$OS_REMOTE" = "1" ] && warnings="${warnings:+$warnings;}os_remote:OS metrics not collected — run the collector on the database host (Linux) for them"
  local tag; tag="$(sanitize_tag "$HOSTNAME_S")"
  local path
  if ! write_manifest "$work/manifest.json" "timeseries" \
       "server_status.ndjson.gz,parameters.json,checks.json${os_artifacts}" "$warnings" \
     || ! path="$(make_bundle "mongodb_collector_timeseries_${tag}_${ts}.tar.gz" "$work")"; then
    echo "${C_YELLOW}  ! bundle not written${C_RESET}" >&2
    rm -rf "$work"; return 1
  fi
  TS_BUNDLES="${TS_BUNDLES:+$TS_BUNDLES;}$path"
  rm -rf "$work"
  echo "${C_GREEN}  bundle:${C_RESET} $path" >&2
  echo "$path"
  return 0
}

_ts_os_cap_warning() {
  local w="$1" osf names=""
  for osf in os_vmstat os_iostat os_free os_net; do
    if [ -e "$w/$osf.ndjson.capped" ]; then names="${names:+$names,}${osf#os_}"; rm -f "$w/$osf.ndjson.capped"; fi
  done
  [ -n "$names" ] && echo "os_capped:$names"
  return 0
}

_ts_gap_warning() {
  local g; g="$(grep -c '"gap_seconds":' "$1" 2>/dev/null)"
  [ "${g:-0}" -gt 0 ] && echo "sample_gaps:${g}"
  return 0
}

_ts_late_member() {
  local w="$1" iv="$2" du="$3" t0="$4" left=""
  while :; do
    if [ -n "$du" ]; then
      left=$(( du - (SECONDS - t0) ))
      [ "$left" -lt "$iv" ] && return 0
    fi
    run_capability_probe >/dev/null 2>&1 && break
    sleep "$iv"
  done
  produce_parameters > "$w/parameters.json"
  produce_checks     > "$w/checks.json"
  printf '%s\n' "$HOSTNAME_S" "$SERVER_VERSION" "$TOPOLOGY" "$STORAGE_ENGINE" "$FCV" \
    "$(( SECONDS - t0 ))" > "$w/meta"
  _write_sampler_js "$w/sampler.js" "$iv" "$left"
  MDB_URI="$MDB_URI" MDB_DENIED_FILE="$MDB_TMP/denied" exec "$MONGOSH" --nodb --quiet --file "$w/sampler.js" \
    >>"$w/server_status.ndjson" 2>>"$MDB_TMP/mongosh.err"
}

run_ts_all_members() {
  local iv="$1" du="$2" sfile="$3"
  local members; members="$(discover_members)"
  local -a muris=()
  if [ -z "$members" ]; then
    muris+=("$MDB_URI")
  else
    local hp state
    while IFS=$'\t' read -r hp state; do
      [ -z "$hp" ] && continue
      muris+=("$(member_uri "$MDB_URI" "$hp")")
    done <<< "$members"
  fi
  local du_disp="until Ctrl-C"; [ -n "$du" ] && du_disp="for $(fmt_seconds "$du")"
  echo "${C_DIM}  --all-members: sampling ${#muris[@]} member(s) every $(fmt_seconds "$iv") ${du_disp} (DB metrics only)${C_RESET}" >&2

  local ts saved i t0
  ts="${TS_STAMP:-$(timestamp)}"; saved="$MDB_URI"; t0=$SECONDS
  local -a works=() tags=() hosts=() vers=() topos=() stores=() fcvs=() lates=()
  SAMPLER_PIDS=()
  for i in "${!muris[@]}"; do
    [ "$TS_STOP" = "1" ] && break
    MDB_URI="${muris[$i]}"
    if ! run_capability_probe >/dev/null 2>&1; then
      local mhp; mhp="$(printf '%s\n' "$members" | sed -n "$((i + 1))p" | cut -f1)"
      echo "${C_YELLOW}  ! ${mhp:-member} unreachable — will start sampling it when it comes back${C_RESET}" >&2
      local lw; lw="$(mktemp -d "$(ts_work_root)/ts.XXXXXX")"
      ( MDB_URI="${muris[$i]}"; _ts_late_member "$lw" "$iv" "$du" "$t0" ) &
      SAMPLER_PIDS+=("$!")
      works+=("$lw"); tags+=(""); hosts+=("${mhp:-?}"); vers+=(""); topos+=(""); stores+=(""); fcvs+=(""); lates+=(1)
      continue
    fi
    lates+=(0)
    local w; w="$(mktemp -d "$(ts_work_root)/ts.XXXXXX")"
    MDB_URI="${muris[$i]}" produce_parameters > "$w/parameters.json"
    MDB_URI="${muris[$i]}" produce_checks     > "$w/checks.json"
    [ -s "$w/parameters.json" ] || echo '{"error": "parameters not collected from this member"}' > "$w/parameters.json"
    [ -s "$w/checks.json" ]     || echo '{"error": "checks not collected from this member"}' > "$w/checks.json"
    ( MDB_URI="${muris[$i]}" MDB_DENIED_FILE="$MDB_TMP/denied" "$MONGOSH" --nodb --quiet --file "$sfile" >>"$w/server_status.ndjson" 2>>"$MDB_TMP/mongosh.err" ) &
    SAMPLER_PIDS+=("$!")
    works+=("$w"); tags+=("$(sanitize_tag "$HOSTNAME_S")")
    hosts+=("$HOSTNAME_S"); vers+=("$SERVER_VERSION"); topos+=("$TOPOLOGY"); stores+=("$STORAGE_ENGINE"); fcvs+=("$FCV")
    echo "${C_DIM}  - sampling ${HOSTNAME_S}${C_RESET}" >&2
  done
  MDB_URI="$saved"

  trap 'TS_STOP=1; ts_stop_all' INT TERM
  [ "$TS_STOP" = "1" ] && ts_stop_all
  local p; for p in "${SAMPLER_PIDS[@]:-}"; do
    while kill -0 "$p" 2>/dev/null; do
      if [ "$TS_STOP" = "1" ]; then ts_stop_all; sleep 1 & wait $! 2>/dev/null; else wait "$p"; fi
    done
  done
  ts_stop_all
  set_default_traps

  echo "${C_DIM}  finalizing ${#works[@]} member bundle(s)...${C_RESET}" >&2
  local ts_failed=0 ts_written=0
  for i in "${!works[@]}"; do
    local w="${works[$i]}" latew=""
    if [ "${lates[$i]}" = "1" ]; then
      if [ ! -s "$w/meta" ] || [ ! -s "$w/server_status.ndjson" ]; then
        echo "${C_YELLOW}  ! ${hosts[$i]}: never came back during the run — no bundle${C_RESET}" >&2; continue
      fi
      local m_host m_ver m_topo m_store m_fcv m_after
      { read -r m_host; read -r m_ver; read -r m_topo; read -r m_store; read -r m_fcv; read -r m_after; } < "$w/meta"
      hosts[$i]="$m_host"; vers[$i]="$m_ver"; topos[$i]="$m_topo"; stores[$i]="$m_store"; fcvs[$i]="$m_fcv"
      tags[$i]="$(sanitize_tag "$m_host")"
      latew="late_start:${m_after}s"
      rm -f "$w/meta" "$w/sampler.js"
      echo "${C_YELLOW}  ! ${m_host}: joined ${m_after}s after the start (was down)${C_RESET}" >&2
    fi
    if [ ! -s "$w/server_status.ndjson" ]; then
      echo "${C_YELLOW}  ! ${hosts[$i]}: stopped before its first sample — no bundle${C_RESET}" >&2; continue
    fi
    local gapw; gapw="$(_ts_gap_warning "$w/server_status.ndjson")"
    [ -n "$gapw" ] && echo "${C_YELLOW}  ! ${hosts[$i]}: ${gapw#sample_gaps:} gap(s) in the series (member down)${C_RESET}" >&2
    gzip -f "$w/server_status.ndjson"
    HOSTNAME_S="${hosts[$i]}"; SERVER_VERSION="${vers[$i]}"; TOPOLOGY="${topos[$i]}"
    STORAGE_ENGINE="${stores[$i]}"; FCV="${fcvs[$i]}"
    local path
    if ! write_manifest "$w/manifest.json" "timeseries" \
         "server_status.ndjson.gz,parameters.json,checks.json" \
         "all_members:OS metrics not collected — run the collector on each host for those${latew:+;$latew}${gapw:+;$gapw}" \
       || ! path="$(make_bundle "mongodb_collector_timeseries_${tags[$i]}_${ts}.tar.gz" "$w")"; then
      echo "${C_YELLOW}  ! ${hosts[$i]}: bundle not written${C_RESET}" >&2
      ts_failed=$((ts_failed + 1)); continue
    fi
    TS_BUNDLES="${TS_BUNDLES:+$TS_BUNDLES;}$path"; ts_written=$((ts_written + 1))
    echo "${C_GREEN}  bundle:${C_RESET} $path" >&2
    echo "$path"
  done
  [ "$ts_failed" -eq 0 ] || [ "$ts_written" -gt 0 ]
}

ts_stop() {
  [ -n "$SAMPLER_PID" ] && kill "$SAMPLER_PID" 2>/dev/null
  local p; for p in "${OS_PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
}

ts_stop_all() {
  local p; for p in "${SAMPLER_PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
}

detach_run() {
  local log="$1"; shift
  local pidf i p=""
  pidf="$(mktemp "${MDB_TMP:-${TMPDIR:-/tmp}}/detach.XXXXXX")" || pidf=""
  local -a wrap=(sh -c 'if [ -n "$1" ]; then echo $$ > "$1"; fi; shift; exec "$@"' sh "$pidf" "$@")
  if command -v setsid >/dev/null 2>&1; then
    setsid "${wrap[@]}" > "$log" 2>&1 < /dev/null &
  elif command -v perl >/dev/null 2>&1; then
    perl -MPOSIX -e 'my $s = POSIX::setsid();
      if (!defined $s || $s < 0) { my $c = fork(); die "fork: $!\n" unless defined $c; exit 0 if $c; POSIX::setsid(); }
      exec { $ARGV[0] } @ARGV or die "exec: $!\n"' "${wrap[@]}" > "$log" 2>&1 < /dev/null &
  else
    nohup "${wrap[@]}" > "$log" 2>&1 < /dev/null &
  fi
  DETACHED_PID=$!
  if [ -n "$pidf" ]; then
    for (( i = 0; i < 50; i++ )); do
      [ -s "$pidf" ] && { read -r p < "$pidf"; break; }
      sleep 0.1
    done
    rm -f "$pidf"
    valid_pid "$p" && DETACHED_PID="$p"
  fi
}

explain_connect_failure() {
  local err="" last=""
  [ -s "$MDB_TMP/mongosh.err" ] && err="$(cat "$MDB_TMP/mongosh.err")" && last="$(printf '%s' "$err" | grep -v '^\s*$' | tail -1 | cut -c1-220)"
  case "$err" in
    *"not authorized"*|*Unauthorized*) echo "mongodb_collector: connected, but the user may not run a command the collector needs." >&2 ;;
    *) echo "mongodb_collector: cannot connect." >&2 ;;
  esac
  local atlas=0; { is_atlas_host "${CONN_HOST:-}" || [[ "$MDB_URI" == *mongodb.net* ]]; } && atlas=1
  if [ "$atlas" = 1 ]; then
    case "$MDB_URI" in *@*) ;; *) echo "  The connection string has no user name. Type the user and password at the prompts, or paste mongodb+srv://USER:PASSWORD@<cluster>.mongodb.net/admin." >&2 ;; esac
  fi
  case "$err" in
    *ENOTFOUND*|*EAI_AGAIN*|*getaddrinfo*)
      if [ "$atlas" = 1 ]; then
        echo "  The host name was not found. Copy the cluster host from Atlas → Connect (it ends in mongodb.net), without the mongodb+srv:// part, or paste the full string." >&2
      else
        echo "  The host name was not found. Check the spelling, and that this machine resolves it (DNS or /etc/hosts)." >&2
      fi ;;
    *"Authentication failed"*|*"bad auth"*|*"auth failed"*)
      if [ "$atlas" = 1 ]; then
        echo "  Login failed. Check the database user name and password in Atlas → Database Access. Special characters are fine when typed at the prompt." >&2
      else
        echo "  Login failed. Check the user name, the password and the auth database (--auth-db, or authSource in the connection string; usually admin). Special characters are fine when typed at the prompt." >&2
      fi ;;
    *"not authorized"*|*Unauthorized*)
      echo "  The user connected but may not run a command the collector needs. Give it the clusterMonitor role plus the README 'Required privileges' role (see README → Required privileges)." >&2 ;;
    *"Server selection"*|*ServerSelection*|*"timed out"*|*"ECONNREFUSED"*)
      echo "  The cluster did not answer. For Atlas, add this machine's public IP under Atlas → Network Access; check VPN, proxy and firewall." >&2 ;;
    *SSL*|*TLS*|*tls*|*certificate*)
      echo "  TLS failed. Keep TLS on for Atlas (a mongodb+srv:// string turns it on), and check the system clock and proxy." >&2 ;;
    *)
      echo "  Check the host, port, user and password, then try again. Run with --help for the connection options." >&2 ;;
  esac
  [ -n "$last" ] && echo "  mongosh said: $last" >&2
  return 0
}

print_welcome() {
  [ -t 2 ] && printf '\033[H\033[2J' >&2
  {
    printf '\n%s┏%s┓%s\n' "$C_CYAN" "$RULE" "$C_RESET"
    printf '%s┃%s      %sMongoDB Health-Check Collector%s  %s(2026)%s\n' "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_DIM" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  Read-only audit for %sMongoDB 6.0 / 7.0 / 8.0 / 9.0%s (via mongosh).\n' "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s  Produces a bundle for the report builder:\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s    %s•%s one-time snapshot (serverStatus, parameters, checks)\n' "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET"
    printf '%s┃%s    %s•%s time-series sampling (trends over a window)\n' "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET"
    printf '%s┃%s    %s•%s security + schema audits (opt-in)\n' "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET"
    printf '%s┃%s  No data leaves this machine.\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s\n' "$C_CYAN" "$C_RESET"
    printf '%s┃%s  %sBefore you start%s\n' "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '%s┃%s    %s•%s Local server: type its host (default 127.0.0.1) and port (default 27017).\n' "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET"
    printf '%s┃%s    %s•%s MongoDB Atlas: in Atlas → Connect, copy the host (…mongodb.net) or the mongodb+srv:// string.\n' "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET"
    printf '%s┃%s    %s•%s A database user with the clusterMonitor role (see README → Required privileges).\n' "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET"
    printf '%s┃%s    %s•%s Atlas: this machine\x27s public IP under Atlas → Network Access.\n' "$C_CYAN" "$C_RESET" "$C_GREEN" "$C_RESET"
    printf '%s┗%s┛%s\n' "$C_CYAN" "$RULE" "$C_RESET"
  } >&2
}

connection_wizard() {
  printf '\n%sConnection%s\n' "$C_BOLD" "$C_RESET" >&2
  printf '  %sAtlas: type the cluster host (e.g. mycluster.abc12.mongodb.net), or paste a mongodb+srv:// string.%s\n' "$C_DIM" "$C_RESET" >&2
  local host port user pass authdb tls
  read -e -r -p "  Host        [127.0.0.1]: " host
  case "${host:-}" in
    mongodb://*|mongodb+srv://*)
      parse_uri "$host"
      if [ -n "$URI_CRED" ]; then CONN_URI="$host"; return 0; fi
      printf '  %sThe string has no user: the next prompts add it (first host: %s).%s\n' "$C_YELLOW" "${URI_HOSTS[0]:-}" "$C_RESET" >&2
      host="${URI_HOSTS[0]:-}" ;;
  esac
  parse_uri "${host:-127.0.0.1}"
  CONN_HOST="$(hp_host "${URI_HOSTS[0]:-127.0.0.1}")"
  local port_given; port_given="$(hp_port "${URI_HOSTS[0]:-}")"
  if ! is_atlas_host "$CONN_HOST"; then
    if [ -n "$port_given" ]; then CONN_PORT="$port_given"
    else read -e -r -p "  Port        [27017]: " port; CONN_PORT="${port:-27017}"; fi
  fi
  read -e -r -p "  User        (blank if no auth): " user; CONN_USER="$user"
  if [ -n "$CONN_USER" ]; then
    read -r -s -p "  Password:   " pass; echo "" >&2; CONN_PWD="$pass"
    read -e -r -p "  Auth DB     [admin]: " authdb; CONN_AUTHDB="${authdb:-admin}"
  fi
  if is_atlas_host "$CONN_HOST"; then
    CONN_TLS=1
    printf '  %sAtlas: the replica set members are found from the name (mongodb+srv), TLS on.%s\n' "$C_DIM" "$C_RESET" >&2
  else
    read -e -r -p "  Use TLS?    [y/N]: " tls
    case "$tls" in y|Y) CONN_TLS=1 ;; esac
  fi
  return 0
}

is_atlas_host() { case "${1:-}" in *.mongodb.net) return 0 ;; *) return 1 ;; esac; }
is_atlas_target() { is_atlas_host "${CONN_HOST:-}" || [[ "${MDB_URI:-}" == *mongodb.net* ]]; }

ask_output_dir() {
  [ "$OUTPUT_ASK" = "1" ] && [ -t 0 ] || return 0
  local d; read -e -r -p "  Save output to [$OUTPUT_ROOT]: " d || return 0
  if [ -n "$d" ]; then OUTPUT_ROOT="${d/#\~/$HOME}"; fi
  check_output_dir || exit 1
}
check_output_dir() {
  mkdir -p "$OUTPUT_ROOT" 2>/dev/null && [ -w "$OUTPUT_ROOT" ] || {
    echo "mongodb_collector: output directory is not writable: $OUTPUT_ROOT" >&2; return 1; }
}

render_header() {
  local out_disp="${OUTPUT_ROOT:-$PWD}"
  case "$out_disp" in "$HOME"/*) out_disp="~/${out_disp#"$HOME"/}" ;; esac
  {
    printf '\n%s┏%s┓%s\n' "$C_CYAN" "$RULE" "$C_RESET"
    printf '%s┃%s  %sMongoDB Collector%s  %s(2026)%s\n' "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_DIM" "$C_RESET"
    printf '%s┃%s  %sServer%s  %s  (v%s · %s · %s)\n' "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET" "${HOSTNAME_S:-?}" "${SERVER_VERSION:-?}" "${TOPOLOGY:-?}" "${STORAGE_ENGINE:-?}"
    printf '%s┃%s  %sOutput%s  %s\n' "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET" "$out_disp"
    printf '%s┗%s┛%s\n' "$C_CYAN" "$RULE" "$C_RESET"
  } >&2
}

MENU_KEYS=(1 2 3 4 5 6 7 8 h q)
MENU_TAGS=(time_series one_time security schema server_info recent_runs reconnect finalize help quit)
MENU_LABELS=("Time-series sampling" "One-time health check (single / pair)" "Security audit" "Schema audit" "Server info" "View recent runs" "Members and connection" "End collector and finalize" "Help" "Quit")

session_dir() { echo "${OUTPUT_ROOT:-$PWD}/session"; }
session_items() {
  local d; d="$(session_dir)"
  [ -s "$d/security.json" ] && echo security
  [ -s "$d/schema.json" ] && echo schema
  [ -s "$d/oneshot/server_status.json" ] && echo one-time
  return 0
}
packaged_note() {
  local pk items; pk="$(state_get last_packaged)"; items=" $(state_get last_packaged_items) "
  case "$items" in *" $1 "*) [ -n "$pk" ] && printf ' · packaged in %s' "$(basename "$pk")" ;; esac
  return 0
}
valid_pid() { [[ "${1:-}" =~ ^[1-9][0-9]{0,9}$ ]] && [ "$1" -le 2147483647 ]; }
proc_gone() {
  valid_pid "${1:-}" || return 0
  kill -0 "$1" 2>/dev/null || return 0
  case "$(ps -o stat= -p "$1" 2>/dev/null)" in Z*) return 0 ;; esac
  return 1
}
pid_alive() { valid_pid "${1:-}" && ! proc_gone "$1"; }
wait_gone() { while ! proc_gone "${1:-}"; do sleep 1 & wait $! 2>/dev/null; done; }
worker_pid() {
  local pid="$1" mode="$2" uid cmd=""
  pid_alive "$pid" || return 0
  uid="$(ps -o uid= -p "$pid" 2>/dev/null | tr -d ' ')"
  [ -z "$uid" ] || [ "$uid" = "$EUID" ] || return 0
  if [ -r "/proc/$pid/cmdline" ]; then cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)"
  else cmd="$(ps -ww -o command= -p "$pid" 2>/dev/null)"; fi
  if [ -n "$cmd" ]; then case " $cmd " in *" --mode=$mode "*) ;; *) return 0 ;; esac; fi
  printf '%s\n' "$pid"
}
ts_running() { worker_pid "$(state_get ts_pid)" timeseries-runner; return 0; }
pair_running() { worker_pid "$(state_get one_time_pair_pid)" pair-finalizer; return 0; }
now_short() { date -u '+%H:%M %d.%m UTC'; }
epoch_short() { date -u -d "@$1" '+%H:%M %d.%m UTC' 2>/dev/null || date -u -r "$1" '+%H:%M %d.%m UTC'; }
bundle_tag() {
  local hp="$1" tag h; tag="$(sanitize_tag "$hp")"
  if [ "$REDACT" = "1" ]; then
    h="$hp"; case "$h" in *:*:*) ;; *:*) h="${h%:*}" ;; esac
    case "$h" in ""|"?"|localhost|127.0.0.1|::1) ;; *) tag="${tag//"$(sanitize_tag "$h")"/$(redact_host "$h")}" ;; esac
  fi
  echo "$tag"
}
ts_bundle_paths() {
  local root="$1" stamp="$2" hp st members=""
  [ "$ALL_MEMBERS" = "1" ] && members="$(discover_members)"
  if [ -z "$members" ]; then
    echo "$root/mongodb_collector_timeseries_$(bundle_tag "$HOSTNAME_S")_${stamp}.tar.gz"; return 0
  fi
  while IFS=$'\t' read -r hp st; do
    [ -n "$hp" ] && echo "$root/mongodb_collector_timeseries_$(bundle_tag "$hp")_${stamp}.tar.gz"
  done <<< "$members"
}
print_ship_list() {
  local p
  echo "  $1" >&2
  echo "    folder: ${C_BOLD}$2${C_RESET}" >&2
  printf '%s\n' "$3" | tr ';' '\n' | while IFS= read -r p; do [ -n "$p" ] && echo "    file:   ${C_BOLD}$(basename "$p")${C_RESET}" >&2; done
}
menu_tag_for_key() {
  local k="$1" i
  for i in "${!MENU_KEYS[@]}"; do
    [ "${MENU_KEYS[$i]}" = "$k" ] && { echo "${MENU_TAGS[$i]}"; return 0; }
  done
  return 1
}
save_session_state() {
  if [ -n "$CONN_URI_FILE" ]; then
    state_set "conn_kind=uri_file" "conn_uri_file=$CONN_URI_FILE"
  elif [ -n "$CONN_URI" ]; then
    state_set "conn_kind=uri"
  else
    state_set "conn_kind=host" "conn_host=$CONN_HOST" "conn_port=${CONN_PORT:-27017}" "conn_user=$CONN_USER" \
              "conn_authdb=$CONN_AUTHDB" "conn_tls=${CONN_TLS:-}"
  fi
  state_set "srv_host=$HOSTNAME_S" "srv_version=$SERVER_VERSION" "srv_topology=$TOPOLOGY" \
            "srv_storage=$STORAGE_ENGINE" "srv_fcv=$FCV"
}
ensure_connected() {
  [ -n "$MDB_URI" ] && return 0
  local kind; kind="$(state_get conn_kind)"
  case "$kind" in
    uri_file) CONN_URI_FILE="$(state_get conn_uri_file)"
      if [ ! -f "$CONN_URI_FILE" ]; then
        echo "  The saved connection file is missing: $CONN_URI_FILE" >&2
        echo "  Choose [7] to connect again." >&2; return 1
      fi ;;
    host)
      CONN_HOST="$(state_get conn_host)"; CONN_PORT="$(state_get conn_port)"; CONN_USER="$(state_get conn_user)"
      CONN_AUTHDB="$(state_get conn_authdb)"; CONN_TLS="$(state_get conn_tls)"
      resolve_password ;;
    uri)
      if [ -t 0 ]; then read -r -s -p "Connection string (not saved, needed again): " CONN_URI; echo "" >&2; fi ;;
    *)
      if [ -t 0 ]; then connection_wizard; else echo "mongodb_collector: no saved connection in this session" >&2; return 1; fi ;;
  esac
  build_uri || return 1
  if ! run_capability_probe; then explain_connect_failure; return 1; fi
  save_session_state
  return 0
}

menu_meta() {
  local tag="$1" pid v items
  case "$tag" in
    time_series)
      pid="$(ts_running)"
      if [ -n "$pid" ]; then echo "running · pid $pid · every $(state_get ts_interval) · $(state_get ts_scope)"; return; fi
      [ -n "$(pair_running)" ] && { echo "not while the pair waits · [1] offers to abort it"; return; }
      v="$(state_get ts_completed_at)"; [ -n "$v" ] && echo "last: $v" || echo "not run yet" ;;
    one_time)
      pid="$(ts_running)"; [ -n "$pid" ] && { echo "not available while time-series sampling runs"; return; }
      pid="$(pair_running)"
      if [ -n "$pid" ]; then echo "pair: snapshot 2 pending · pid $pid · $(state_get one_time_pair_scope)"; return; fi
      v="$(state_get last_one_time)"
      if [ -s "$(session_dir)/oneshot/server_status.json" ]; then
        local nm; nm="$(ls -d "$(session_dir)/oneshot/members"/m* 2>/dev/null | wc -l | tr -d ' ')"
        echo "saved${v:+ $v}$([ "$nm" -gt 0 ] && echo " · $((nm + 1)) members") · waiting for [8]"
      elif [ -n "$v" ]; then echo "last: $v$(packaged_note one-time)"
      else echo "not run yet"; fi ;;
    security|schema)
      v="$(state_get "last_$tag")"
      if [ -s "$(session_dir)/$tag.json" ]; then echo "saved${v:+ $v} · waiting for [8]"
      elif [ -n "$v" ]; then echo "last: $v$(packaged_note "$tag")"
      else echo "not run yet"; fi ;;
    finalize)
      items="$(session_items | tr '\n' ' ')"; pid="$(ts_running)"
      if [ -n "$pid" ] || [ -n "$items" ]; then echo "packages${items:+: $items}${pid:+ · stops the time-series}"; fi ;;
  esac
}

render_menu() {
  local sel="${1:--1}" msg="${2:-}" i meta dim
  { printf '\n'
    for i in "${!MENU_TAGS[@]}"; do
      meta="$(menu_meta "${MENU_TAGS[$i]}")"
      dim=""
      [ "${MENU_TAGS[$i]}" = one_time ] && [ -n "$(ts_running)" ] && dim=1
      if [ -n "$dim" ]; then meta="$meta"; fi
      meta="${meta:+   $C_DIM$meta$C_RESET}"
      if [ "$i" = "$sel" ]; then
        printf '  %s▶ [%s] %s%s%s\n' "$C_BOLD" "${MENU_KEYS[$i]}" "${MENU_LABELS[$i]}" "$C_RESET" "$meta"
      elif [ -n "$dim" ]; then
        printf '    %s[%s] %s%s%s\n' "$C_DIM" "${MENU_KEYS[$i]}" "${MENU_LABELS[$i]}" "$C_RESET" "$meta"
      else
        printf '    [%s] %s%s\n' "${MENU_KEYS[$i]}" "${MENU_LABELS[$i]}" "$meta"
      fi
    done
    printf '\n'
    if [ "$sel" = "-1" ]; then printf '  %sType a key, then Enter%s\n' "$C_DIM" "$C_RESET"
    else printf '  %s↑/↓ move · Enter select · or press the key%s\n' "$C_DIM" "$C_RESET"; fi
    [ -n "$msg" ] && printf '  %s%s%s\n' "$C_YELLOW" "$msg" "$C_RESET"
  } >&2
}

tui_read_choice() {
  local n="${#MENU_TAGS[@]}" sel=0 key rest msg="" tag
  while true; do
    printf '\033[H\033[2J' >&2; render_header; render_menu "$sel" "$msg"; msg=""
    IFS= read -rsn1 key || { echo quit; return; }
    case "$key" in
      $'\033') IFS= read -rsn2 -t 1 rest 2>/dev/null || rest=""
        case "$rest" in
          '[A'|'OA') sel=$(( (sel - 1 + n) % n )) ;;
          '[B'|'OB') sel=$(( (sel + 1) % n )) ;;
          '') msg="Esc does not quit · press q to quit" ;;
        esac ;;
      '') echo "${MENU_TAGS[$sel]}"; return ;;
      *) tag="$(menu_tag_for_key "$(printf '%s' "$key" | tr 'A-Z' 'a-z')")" && { echo "$tag"; return; }
         msg="Unknown key '$key' · use ↑/↓ and Enter, or 1–8, h, q" ;;
    esac
  done
}

line_read_choice() {
  local raw tag
  read -r -p "$(printf '%s❯%s ' "$C_CYAN" "$C_RESET")" raw || { echo quit; return; }
  raw="$(printf '%s' "${raw:-}" | tr 'A-Z' 'a-z')"
  [ -z "$raw" ] && { echo noop; return; }
  tag="$(menu_tag_for_key "$raw")" && { echo "$tag"; return; }
  echo "unknown:$raw"
}

read_menu_choice() { if [ -t 0 ]; then tui_read_choice; else render_header >&2; render_menu -1; line_read_choice; fi; }

press_enter() {
  if [ -t 0 ]; then printf '\n  %s%s%s ' "$C_DIM" "${1:-[Enter to return to menu]}" "$C_RESET" >&2; read -r _ || true; fi
}

show_server_info() {
  local members hp st n=0 ok=0 ts_scope
  busy_begin "checking the members"
  members="$(discover_members)"
  while IFS=$'\t' read -r hp st; do
    [ -n "$hp" ] || continue
    n=$((n + 1)); member_reachable "$hp" && ok=$((ok + 1))
  done <<< "$members"
  busy_end
  ts_scope="$(state_get ts_scope)"
  { printf '\n%sServer info%s\n' "$C_BOLD" "$C_RESET"
    printf '  Host          %s\n' "${HOSTNAME_S:-?}"
    printf '  Version       %s (FCV %s)\n' "${SERVER_VERSION:-?}" "${FCV:-?}"
    printf '  Topology      %s\n' "${TOPOLOGY:-?}"
    printf '  Storage       %s\n' "${STORAGE_ENGINE:-?}"
    printf '  Auth          %s\n' "${AUTH_ENABLED:-?}"
    printf '  Atlas/DBaaS   %s\n' "${IS_ATLAS:-?}"
    if [ "$n" -gt 0 ]; then
      printf '  Members       %s listed, %s monitored from here%s\n' "$n" "$ok" \
        "$(is_atlas_target && echo ' (Atlas: all found from the cluster name)')"
    else
      printf '  Members       standalone: this server only\n'
    fi
    printf '  Time-series   %s\n' "${ts_scope:-not started yet}"
  } >&2
}

show_recent_runs() {
  local root="${OUTPUT_ROOT:-$PWD}" f pid items pair_pid pk i=0
  RECENT_BUNDLES=()
  { printf '\n%sRecent runs in:%s %s\n\n' "$C_BOLD" "$C_RESET" "$root"
    pid="$(ts_running)"
    if [ -n "$pid" ]; then
      printf '  %srunning%s  time-series, pid %s, every %s, %s, started %s\n' "$C_GREEN" "$C_RESET" "$pid" \
        "$(state_get ts_interval)" "$(state_get ts_scope)" "$(state_get ts_started_at)"
    fi
    pair_pid="$(pair_running)"
    if [ -n "$pair_pid" ]; then
      printf '  %srunning%s  one-time pair, pid %s, %s: snapshot 1 at %s, snapshot 2 after %ss\n' "$C_GREEN" "$C_RESET" \
        "$pair_pid" "$(state_get one_time_pair_scope)" "$(state_get one_time_first_snap_at)" "$(state_get one_time_pair_duration_sec)"
    fi
    items="$(session_items | tr '\n' ' ')"
    if [ -n "$items" ]; then
      printf '  %ssaved%s  %s— not in a bundle yet; [8] packages them\n' "$C_YELLOW" "$C_RESET" "$items"
    fi
    pk="$(state_get last_packaged)"
    if [ -n "$pk" ]; then
      printf '  %slast bundle%s  %s  (%s, %s)\n' "$C_GREEN" "$C_RESET" "$(basename "$pk")" \
        "$(state_get last_packaged_items)" "$(state_get last_packaged_at)"
    fi
    echo ""
    local found=0
    for f in "$root"/mongodb_collector_*.tar.gz; do
      [ -f "$f" ] || continue; found=1; i=$((i + 1))
      RECENT_BUNDLES+=("$f")
      printf '  [%s] %s  (%s)\n' "$i" "$(basename "$f")" "$(du -h "$f" 2>/dev/null | cut -f1)"
    done
    [ "$found" = "0" ] && printf '  %s(no bundles yet)%s\n' "$C_DIM" "$C_RESET"
  } >&2
}

last_record_of() {
  local src="$1" line
  case "$src" in
    *.tar.gz) line="$(tar -xzOf "$src" ./server_status.ndjson.gz 2>/dev/null | gunzip 2>/dev/null | tail -n 1)" ;;
    *)        line="$(tail -n 1 "$src/server_status.ndjson" 2>/dev/null)" ;;
  esac
  if [ -z "$line" ]; then
    echo "  ${C_YELLOW}$(basename "$src") has no time-series samples (only a time-series run writes them).${C_RESET}" >&2
    return 1
  fi
  printf '  %slast record%s  %s\n' "$C_BOLD" "$C_RESET" "$(basename "$src")" >&2
  printf '%s\n' "$line" | fold -w 100 | sed 's/^/    /' >&2
}

sample_last_record() {
  [ -t 0 ] || return 0
  local pick root="${OUTPUT_ROOT:-$PWD}" n="${#RECENT_BUNDLES[@]}" opts=() prompt="" o
  [ "$n" -gt 0 ] && opts+=("a bundle number from the list")
  [ -n "$(ts_running)" ] && opts+=("l to watch the running series live")
  [ "${#opts[@]}" -gt 0 ] || { press_enter; return 0; }
  for o in "${opts[@]}"; do prompt="${prompt:+$prompt, or }$o"; done
  read -e -r -p "  Type $prompt, or Enter to go back: " pick || return 0
  case "$pick" in
    "") return 0 ;;
    l|L) live_tail "$root" ;;
    *) if [[ "$pick" =~ ^[0-9]+$ ]] && [ "$pick" -ge 1 ] && [ "$pick" -le "$n" ]; then
         last_record_of "${RECENT_BUNDLES[$((pick - 1))]}"
         press_enter
       else echo "  ${C_YELLOW}not in the list${C_RESET}" >&2; fi ;;
  esac
  return 0
}

live_records() {
  local root="$1" f line label k=0 t c q i u d cm any=""
  for f in "$root/.timeseries_work/server_status.ndjson" "$root"/.timeseries_work/ts.*/server_status.ndjson; do
    [ -f "$f" ] || continue
    line="$(tail -n 1 "$f" 2>/dev/null)"; [ -n "$line" ] || continue
    k=$((k + 1)); any=1
    label="member $k"; [ "$f" = "$root/.timeseries_work/server_status.ndjson" ] && label="series"
    t="$(printf '%s' "$line" | grep -o '"ts":"[^"]*"' | head -1 | cut -d'"' -f4)"
    c="$(printf '%s' "$line" | grep -o '"current":[0-9]*' | head -1 | cut -d: -f2)"
    q="$(printf '%s' "$line" | grep -o '"query":[0-9]*' | head -1 | cut -d: -f2)"
    i="$(printf '%s' "$line" | grep -o '"insert":[0-9]*' | head -1 | cut -d: -f2)"
    u="$(printf '%s' "$line" | grep -o '"update":[0-9]*' | head -1 | cut -d: -f2)"
    d="$(printf '%s' "$line" | grep -o '"delete":[0-9]*' | head -1 | cut -d: -f2)"
    cm="$(printf '%s' "$line" | grep -o '"command":[0-9]*' | head -1 | cut -d: -f2)"
    printf '  %-9s %s  connections %s  query %s  insert %s  update %s  delete %s  command %s\n' \
      "$label" "$t" "$c" "$q" "$i" "$u" "$d" "$cm" >&2
  done
  [ -n "$any" ] || echo "  no sample yet" >&2
}

live_tail() {
  [ -t 0 ] || return 0
  while true; do
    printf '\033[2J\033[H' >&2
    echo "  ${C_BOLD}Live${C_RESET}: the last sample of each member, refreshed every 5 s. ${C_DIM}Press Enter to go back.${C_RESET}" >&2
    echo "" >&2
    live_records "$1"
    if read -r -t 5 _; then break; fi
  done
  printf '\033[2J\033[H' >&2
}

show_help_screen() {
  print_help >&2
  press_enter "[press enter to return to menu]"
}

menu_time_series() {
  local iv dur s
  if [ -t 0 ]; then
    while true; do
      read -e -r -p "  Sample every [20s] (20s to 10m, e.g. 30s, 2m): " iv || return 1
      iv="${iv:-20s}"; s="$(to_seconds "$iv")"
      if [ "$s" != "__invalid__" ] && [ "$s" -ge 20 ] && [ "$s" -le 600 ]; then break; fi
      echo "  ${C_YELLOW}Enter a number with s or m, from 20s to 10m (e.g. 30s, 2m).${C_RESET}" >&2
    done
    while true; do
      read -e -r -p "  Stop after [Enter = until Ctrl-C] (e.g. 30m, 2h): " dur || return 1
      [ -z "$dur" ] && break
      s="$(to_seconds "$dur")"
      [ "$s" != "__invalid__" ] && [ "$s" -ge 1 ] && break
      echo "  ${C_YELLOW}Enter a number with s, m or h (e.g. 30m, 2h), or press Enter to run until Ctrl-C.${C_RESET}" >&2
    done
    INTERVAL="$iv"; DURATION="$dur"
    ALL_MEMBERS=0
    if [ "$TOPOLOGY" = replicaSet ]; then
      local nmem sc
      nmem="$(discover_members | grep -c .)"
      read -e -r -p "  Members: [a] all ${nmem:-?} (default)   [t] this server only: " sc || return 1
      case "$sc" in t|T) ALL_MEMBERS=0 ;; *) ALL_MEMBERS=1 ;; esac
      ALL_MEMBERS_SET=1
    fi
  fi
  run_timeseries
}

menu_oneshot() {
  local d; d="$(session_dir)/oneshot"; mkdir -p "$d"
  busy_begin "collecting server status, parameters and checks"
  rm -f "$d"/*.json; rm -rf "$d/members"
  produce_server_status > "$d/server_status.json"
  produce_parameters    > "$d/parameters.json"
  produce_checks        > "$d/checks.json"
  if want_host_facts; then produce_host_facts > "$d/host_facts.json" 2>/dev/null; fi
  busy_end
  if [ ! -s "$d/server_status.json" ]; then
    rm -f "$d/server_status.json"; echo "${C_YELLOW}  could not collect the server status${C_RESET}" >&2; return 1
  fi
  printf '%s\n' "$HOSTNAME_S" "$SERVER_VERSION" "$TOPOLOGY" "$STORAGE_ENGINE" "$FCV" > "$d/meta"
  local n=1 skipped="" members=""
  [ "$ALL_MEMBERS" = "1" ] && members="$(discover_members)"
  if [ -n "$members" ]; then
    local seed="$MDB_URI" hp st i=0 m
    local s_host="$HOSTNAME_S" s_ver="$SERVER_VERSION" s_topo="$TOPOLOGY" s_store="$STORAGE_ENGINE" \
          s_fcv="$FCV" s_auth="$AUTH_ENABLED" s_atlas="$IS_ATLAS" s_major="$SERVER_MAJOR"
    busy_begin "collecting the other members"
    while IFS=$'\t' read -r hp st; do
      [ -z "$hp" ] && continue
      MDB_URI="$(member_uri "$seed" "$hp")"
      if ! run_capability_probe >/dev/null 2>&1; then skipped="${skipped:+$skipped }$hp"; continue; fi
      [ "$HOSTNAME_S" = "$s_host" ] && continue
      i=$((i + 1)); m="$d/members/m$i"; mkdir -p "$m"
      produce_server_status > "$m/server_status.json"
      produce_parameters    > "$m/parameters.json"
      produce_checks        > "$m/checks.json"
      if [ -s "$m/server_status.json" ]; then
        printf '%s\n' "$HOSTNAME_S" "$SERVER_VERSION" "$TOPOLOGY" "$STORAGE_ENGINE" "$FCV" > "$m/meta"; n=$((n + 1))
      else rm -rf "$m"; skipped="${skipped:+$skipped }$hp"; fi
    done <<< "$members"
    busy_end
    MDB_URI="$seed"; HOSTNAME_S="$s_host"; SERVER_VERSION="$s_ver"; TOPOLOGY="$s_topo"; STORAGE_ENGINE="$s_store"
    FCV="$s_fcv"; AUTH_ENABLED="$s_auth"; IS_ATLAS="$s_atlas"; SERVER_MAJOR="$s_major"
  fi
  state_set "last_one_time=$(now_short)"
  if [ "$n" -gt 1 ]; then
    echo "${C_GREEN}  saved:${C_RESET} $d ($n members; [8] writes one bundle per member)" >&2
  else
    echo "${C_GREEN}  saved:${C_RESET} $d (goes into the bundle at [8])" >&2
  fi
  [ -n "$skipped" ] && echo "${C_YELLOW}  ! not collected (down/unreachable): ${skipped}${C_RESET}" >&2
  return 0
}

bundle_one_time() {
  local meta; meta="$(session_dir)/oneshot/meta"
  local s_host="$HOSTNAME_S" s_ver="$SERVER_VERSION" s_topo="$TOPOLOGY" s_store="$STORAGE_ENGINE" s_fcv="$FCV"
  [ -s "$meta" ] && { read -r HOSTNAME_S; read -r SERVER_VERSION; read -r TOPOLOGY; read -r STORAGE_ENGINE; read -r FCV; } < "$meta"
  local rc=0
  bundle_session "$(session_dir)" one-time || rc=1
  HOSTNAME_S="$s_host"; SERVER_VERSION="$s_ver"; TOPOLOGY="$s_topo"; STORAGE_ENGINE="$s_store"; FCV="$s_fcv"
  bundle_oneshot_members || rc=1
  return "$rc"
}

bundle_oneshot_members() {
  local src; src="$(session_dir)/oneshot/members"
  [ -d "$src" ] || return 0
  local ts m w path failed=0; ts="$(timestamp)"
  local s_host="$HOSTNAME_S" s_ver="$SERVER_VERSION" s_topo="$TOPOLOGY" s_store="$STORAGE_ENGINE" s_fcv="$FCV"
  for m in "$src"/m*; do
    [ -s "$m/server_status.json" ] && [ -s "$m/meta" ] || continue
    { read -r HOSTNAME_S; read -r SERVER_VERSION; read -r TOPOLOGY; read -r STORAGE_ENGINE; read -r FCV; } < "$m/meta"
    w="$(mktemp -d "$MDB_TMP/oneshot.XXXXXX")" || continue
    cp "$m"/*.json "$w/"
    write_manifest "$w/manifest.json" "oneshot" "$(artifacts_csv "$w")" \
      "all_members:OS/host metrics not collected — run the collector on each host for those" || {
      echo "${C_YELLOW}  ! bundle not written for $HOSTNAME_S${C_RESET}" >&2; failed=1; continue; }
    if path="$(make_bundle "mongodb_collector_oneshot_$(sanitize_tag "$HOSTNAME_S")_${ts}.tar.gz" "$w")"; then echo "$path"
    else failed=1; fi
  done
  HOSTNAME_S="$s_host"; SERVER_VERSION="$s_ver"; TOPOLOGY="$s_topo"; STORAGE_ENGINE="$s_store"; FCV="$s_fcv"
  return "$failed"
}

ts_work_root() { local d="${OUTPUT_ROOT:-$PWD}/.timeseries_work"; mkdir -p "$d"; echo "$d"; }
busy_begin() {
  BUSY_T0="$(date +%s)"
  printf '  %s%s%s' "$C_DIM" "$1" "$C_RESET" >&2
  SPIN_PID=""
  if [ -t 2 ]; then ( while :; do sleep 1; printf '.' >&2; done ) & SPIN_PID=$!; fi
}
busy_end() {
  if [ -n "${SPIN_PID:-}" ]; then kill "$SPIN_PID" 2>/dev/null; wait "$SPIN_PID" 2>/dev/null; SPIN_PID=""; fi
  printf ' done (%ss)\n' "$(( $(date +%s) - ${BUSY_T0:-$(date +%s)} ))" >&2
}
drain_input() {
  [ -t 0 ] || return 0
  while read -t 0; do read -r -n 1 _ 2>/dev/null || break; done
  return 0
}

menu_audit() {
  local tag="$1" d f; d="$(session_dir)"; mkdir -p "$d"; f="$d/$tag.json"
  busy_begin "running the $tag audit on the cluster"
  local prc n0=0
  [ -s "$MDB_TMP/denied" ] && n0="$(wc -l < "$MDB_TMP/denied" | tr -d ' ')"
  if [ "$tag" = security ]; then produce_security > "$f.tmp"; else produce_schema > "$f.tmp"; fi
  prc=$?
  busy_end
  if [ "$prc" -eq 124 ]; then
    rm -f "$f.tmp"; echo "${C_YELLOW}  the $tag audit timed out after ${JS_TIMEOUT}s; nothing saved${C_RESET}" >&2
    echo "  Run it again with a longer limit: start the collector with --js-timeout=$(( JS_TIMEOUT * 3 )) and choose the $tag audit." >&2; return 1
  fi
  if [ -s "$f.tmp" ]; then
    mv "$f.tmp" "$f"; state_set "last_$tag=$(now_short)"
    rm -f "$d/.$tag.denied"
    [ -s "$MDB_TMP/denied" ] && tail -n +"$(( n0 + 1 ))" "$MDB_TMP/denied" > "$d/.$tag.denied"
    [ -s "$d/.$tag.denied" ] || rm -f "$d/.$tag.denied"
    echo "${C_GREEN}  saved:${C_RESET} $f (goes into the bundle at [8])" >&2
  else
    rm -f "$f.tmp"; echo "${C_YELLOW}  the $tag audit returned nothing${C_RESET}" >&2; return 1
  fi
}

menu_one_time() {
  local ans dur s
  if [ -t 0 ]; then
    printf '\n  One-time:  [s] single snapshot   ·   [p] pair — delta over a wait (default)\n' >&2
    read -e -r -p "  Choose [p]: " ans || return 1
  fi
  case "${ans:-p}" in
    s|S) if [ -t 0 ] && [ "$TOPOLOGY" = replicaSet ]; then
           local nm sm; nm="$(discover_members | grep -c .)"
           read -e -r -p "  Members: [a] all ${nm:-?} (default)   [t] this server only: " sm || return 1
           case "$sm" in t|T) ALL_MEMBERS=0 ;; *) ALL_MEMBERS=1 ;; esac
           ALL_MEMBERS_SET=1
         fi
         menu_oneshot ;;
    *)   if [ -t 0 ]; then
           while true; do
             read -e -r -p "  Pair wait [24h] (1m to 7d, e.g. 90s, 30m, 2h): " dur || return 1
             dur="${dur:-24h}"; s="$(to_seconds "$dur")"
             if [ "$s" != "__invalid__" ] && [ "$s" -ge "${MDB_PAIR_MIN_SEC:-60}" ] && [ "$s" -le 604800 ]; then break; fi
             echo "  ${C_YELLOW}Enter a number with s, m or h, from 1m to 7d (e.g. 90s, 30m, 2h).${C_RESET}" >&2
           done
           DURATION="$dur"
           ALL_MEMBERS=0
           if [ "$TOPOLOGY" = replicaSet ]; then
             local nmem sc
             nmem="$(discover_members | grep -c .)"
             read -e -r -p "  Members: [a] all ${nmem:-?} (default)   [t] this server only: " sc || return 1
             case "$sc" in t|T) ALL_MEMBERS=0 ;; *) ALL_MEMBERS=1 ;; esac
             ALL_MEMBERS_SET=1
           fi
         fi
         run_pair ;;
  esac
}

menu_ts_over_pair() {
  local pid ans; pid="$(pair_running)"
  echo "  ${C_YELLOW}A one-time pair is waiting for snapshot 2 (pid $pid); a time-series cannot run while it waits.${C_RESET}" >&2
  if [ ! -t 0 ]; then echo "  Finish it first with [2] (snapshot 2 now)." >&2; return 0; fi
  echo "  To keep the pair, answer n and use [2] to take snapshot 2 now." >&2
  read -e -r -p "  Abort the pair, delete its snapshot 1, and start the time-series? [y/N]: " ans || return 0
  case "$ans" in
    y|Y) abort_pair || return 0
         ensure_connected && menu_time_series ;;
    *)   echo "  The pair keeps waiting." >&2 ;;
  esac
}

abort_pair() {
  local pid wd root i; pid="$(pair_running)"; wd="$(state_get one_time_pair_workdir)"; root="${OUTPUT_ROOT:-$PWD}"
  if [ -n "$pid" ]; then
    command -v pkill >/dev/null 2>&1 && pkill -KILL -P "$pid" 2>/dev/null
    kill -KILL "$pid" 2>/dev/null
    for i in $(seq 1 20); do proc_gone "$pid" && break; sleep 0.5; done
    proc_gone "$pid" || { echo "  ${C_RED}could not stop the pair (pid $pid)${C_RESET}" >&2; return 1; }
  fi
  [ "$wd" = "$root/.pair" ] && rm -rf "$wd"
  state_set "one_time_mode=" "one_time_pair_pid=" "one_time_first_snap_at=" "one_time_pair_duration_sec=" \
            "one_time_pair_workdir=" "one_time_pair_tag=" "one_time_pair_ts=" "one_time_pair_redact=" \
            "one_time_pair_expected=" "one_time_pair_ends_at=" "one_time_pair_scope=" "one_time_pair_bundles="
  echo "  ${C_GREEN}pair aborted${C_RESET}${pid:+ (pid $pid)}; its snapshot 1 was deleted." >&2
}

take_pair_now() {
  local pid i b bs; pid="$(pair_running)"
  [ -n "$pid" ] || return 1
  echo "${C_DIM}  taking snapshot 2 now (pid $pid, $(state_get one_time_pair_scope))...${C_RESET}" >&2
  kill -TERM "$pid" 2>/dev/null
  for i in $(seq 1 300); do proc_gone "$pid" && break; sleep 1; done
  bs="$(state_get one_time_pair_bundles)"
  if [ -n "$bs" ]; then
    printf '%s\n' "$bs" | tr ';' '\n' | while IFS= read -r b; do [ -n "$b" ] && echo "${C_GREEN}  bundle:${C_RESET} $b" >&2; done
  else echo "  ${C_YELLOW}snapshot 2 did not finish; see ${OUTPUT_ROOT:-$PWD}/.pair_finalizer.log${C_RESET}" >&2; fi
}

menu_finalize() {
  local root items tpid bundle="" ts_last path pk
  root="${OUTPUT_ROOT:-$PWD}"
  items="$(session_items | tr '\n' ' ')"; items="${items% }"
  tpid="$(ts_running)"
  if [ -n "$tpid" ]; then
    echo "${C_DIM}  stopping the time-series (pid $tpid) and writing its data...${C_RESET}" >&2
    kill -TERM "$tpid" 2>/dev/null
    local i; for i in $(seq 1 180); do proc_gone "$tpid" && break; sleep 1; done
    ts_last="$(state_get ts_bundles)"; ts_last="${ts_last##*;}"
    [ -f "$ts_last" ] && bundle="$ts_last"
    [ -z "$bundle" ] && echo "  ${C_YELLOW}The time-series stopped before its first sample, so it has no bundle.${C_RESET}" >&2
  fi
  if [ -z "$items" ] && [ -z "$bundle" ]; then
    pk="$(state_get last_packaged)"
    if [ -n "$pk" ] && [ -f "$pk" ]; then
      echo "  ${C_DIM}Nothing is waiting.${C_RESET} Last bundle: ${C_GREEN}$pk${C_RESET}" >&2
      echo "  ($(state_get last_packaged_items), written $(state_get last_packaged_at))  Ready to share. Quit with q." >&2
    else
      echo "  nothing to package: run the time-series, a one-time check or an audit first." >&2
    fi
    return 0
  fi
  local more="" audits x ot_failed=0
  local -a item_list=() audit_list=()
  read -r -a item_list <<< "$items"
  for x in "${item_list[@]}"; do [ "$x" = one-time ] || audit_list+=("$x"); done
  audits="${audit_list[*]}"
  if [ -n "$bundle" ]; then
    [ -n "$audits" ] && { repack_bundle "$bundle" "$(session_dir)" "${audit_list[@]}" || return 1; }
    path="$bundle"
    case " $items " in *" one-time "*) more="$(bundle_one_time)" || ot_failed=1 ;; esac
  else
    path="$(bundle_session "$(session_dir)" "${item_list[@]}")" || return 1
    case " $items " in *" one-time "*) more="$(bundle_oneshot_members)" || ot_failed=1 ;; esac
  fi
  more="$(printf '%s' "$more" | tr '\n' ';')"; more="${more%;}"
  state_set "last_packaged=$path" "last_packaged_items=${items:-time-series}" "last_packaged_at=$(now_short)"
  [ -n "$items" ] && rm -f "$(session_dir)/security.json" "$(session_dir)/schema.json" "$(session_dir)/.security.denied" "$(session_dir)/.schema.denied"
  if [ "$ot_failed" -eq 0 ]; then rm -rf "$(session_dir)/oneshot"
  else echo "${C_YELLOW}  ! a one-time bundle was not written; the one-time collection is kept for [8]${C_RESET}" >&2; fi
  local tsb; tsb="$(state_get ts_bundles)"
  if [ -n "$bundle" ] && [ "$(printf '%s' "$tsb" | tr -cd ';' | wc -c | tr -d ' ')" -gt 0 ]; then
    print_ship_list "${C_GREEN}Ready to share${C_RESET} (one bundle per member from this run):" "$root" "$tsb${more:+;$more}"
  elif [ -n "$more" ]; then
    print_ship_list "${C_GREEN}Ready to share${C_RESET} (one bundle per member):" "$root" "$path;$more"
  else
    print_ship_list "${C_GREEN}Ready to share:${C_RESET}" "$root" "$path"
  fi
  [ -n "$items" ] && echo "  (includes: $items$( [ -n "$bundle" ] && echo " + time-series"))" >&2
  [ "$ot_failed" -eq 0 ] || return 1
  FINALIZED=1
}

add_session_to_dir() {
  local w="$1" src="$2"; shift 2
  local item
  for item in "$@"; do
    case "$item" in
      security) cp "$src/security.json" "$w/" ;;
      schema)   cp "$src/schema.json" "$w/" ;;
      one-time) cp "$src/oneshot/"*.json "$w/" ;;
    esac
  done
}
artifacts_csv() {
  ( cd "$1" && find . -type f ! -name manifest.json ! -name '.*' | sed 's|^\./||' | LC_ALL=C sort ) | paste -s -d, -
}
repack_bundle() {
  local bundle="$1" src="$2"; shift 2
  local w csv a item den=""; w="$(mktemp -d "$MDB_TMP/repack.XXXXXX")" || return 1
  tar -xzf "$bundle" -C "$w" || return 1
  if [ "$REDACT" = "1" ]; then
    a="$(mktemp -d "$MDB_TMP/repack_add.XXXXXX")" || return 1
    add_session_to_dir "$a" "$src" "$@"
    redact_workdir "$a" >/dev/null || { echo "mongodb_collector: --redact failed; $bundle not changed" >&2; return 1; }
    cp "$a"/* "$w/" || return 1
  else
    add_session_to_dir "$w" "$src" "$@"
  fi
  local -a dfiles=()
  for item in "$@"; do [ -s "$src/.$item.denied" ] && dfiles+=("$src/.$item.denied"); done
  [ ${#dfiles[@]} -gt 0 ] && den="$(sort -u "${dfiles[@]}" | head -n 10 | paste -sd, - | sed 's/,/, /g')"
  csv="$(artifacts_csv "$w")"
  rewrite_artifacts "$w/manifest.json" "$csv" "$den" || return 1
  tar_owner
  ( cd "$w" && COPYFILE_DISABLE=1 tar "${TOWNER[@]}" -czf "$bundle.tmp" . ) && mv "$bundle.tmp" "$bundle" || return 1
  say_denied "$den"
}
auto_pack_session() {
  local bundle="$1" items audits
  [ -f "$bundle" ] || return 0
  items="$(session_items | tr '\n' ' ')"; items="${items% }"
  [ -n "$items" ] || return 0
  local x; local -a item_list=() audit_list=()
  read -r -a item_list <<< "$items"
  for x in "${item_list[@]}"; do [ "$x" = one-time ] || audit_list+=("$x"); done
  audits="${audit_list[*]}"
  [ ${#audit_list[@]} -gt 0 ] && { repack_bundle "$bundle" "$(session_dir)" "${audit_list[@]}" || return 1; }
  case " $items " in *" one-time "*) bundle_one_time | while IFS= read -r b; do echo "one-time bundle: $b" >&2; done ;; esac
  state_set "last_packaged=$bundle" "last_packaged_items=$items" "last_packaged_at=$(now_short)"
  rm -f "$(session_dir)/security.json" "$(session_dir)/schema.json" "$(session_dir)/.security.denied" "$(session_dir)/.schema.denied"
  rm -rf "$(session_dir)/oneshot"
}
rewrite_artifacts() {
  local err=/dev/null; [ -d "${MDB_TMP:-}" ] && err="$MDB_TMP/mongosh.err"
  MDB_MF_FILE="$1" MDB_MF_ARTIFACTS="$2" MDB_MF_DENIED="${3:-}" "$MONGOSH" --nodb --quiet --eval '
    const E = process.env, fs = require("fs");
    const m = JSON.parse(fs.readFileSync(E.MDB_MF_FILE, "utf8"));
    m.artifacts = (E.MDB_MF_ARTIFACTS || "").split(",").filter(a => a).map(a => ({ name: a, schema_version: 1 }));
    if (E.MDB_MF_DENIED) {    // merged into the one missing_privileges warning
      const P = "missing_privileges:not allowed: ";
      if (!Array.isArray(m.warnings)) m.warnings = [];
      const i = m.warnings.findIndex(w => typeof w === "string" && w.startsWith(P));
      const have = i < 0 ? [] : m.warnings[i].slice(P.length).split(", ");
      const w = P + [...new Set(have.concat(E.MDB_MF_DENIED.split(", ")))].filter(x => x).sort().join(", ");
      if (i < 0) m.warnings.push(w); else m.warnings[i] = w;
    }
    fs.writeFileSync(E.MDB_MF_FILE + ".tmp", JSON.stringify(m, null, 2) + "\n");
  ' 2>>"$err" && mv "$1.tmp" "$1" || { rm -f "$1.tmp"; echo "mongodb_collector: could not update $1" >&2; return 1; }
}
bundle_session() {
  local src="$1"; shift
  local w mode ts tag path; w="$(mktemp -d "$MDB_TMP/session.XXXXXX")" || return 1
  add_session_to_dir "$w" "$src" "$@"
  case " $* " in *" one-time "*) mode=oneshot ;; *" schema "*) mode=schema ;; *) mode=security ;; esac
  local item; DENIED_EXTRA=()
  for item in "$@"; do DENIED_EXTRA+=("$src/.$item.denied"); done
  write_manifest "$w/manifest.json" "$mode" "$(artifacts_csv "$w")" "" || { DENIED_EXTRA=(); return 1; }
  ts="$(timestamp)"; tag="$(sanitize_tag "$HOSTNAME_S")"
  path="$(make_bundle "mongodb_collector_${mode}_${tag}_${ts}.tar.gz" "$w")" || { DENIED_EXTRA=(); return 1; }
  DENIED_EXTRA=()
  echo "$path"
}

host_part() { printf '%s\n' "${1%:*}"; }
this_machine() {
  case "$1" in localhost|127.0.0.1|::1|"$(hostname 2>/dev/null)"|"$(hostname -f 2>/dev/null)") return 0 ;; *) return 1 ;; esac
}
host_runs_mongod() { pgrep -x mongod >/dev/null 2>&1; }

member_reachable() {
  valid_member_address "$1" || return 1
  local uri out
  uri="$(member_uri "$MDB_URI" "$1" | sed -e 's/&\{0,1\}serverSelectionTimeoutMS=[0-9]*//g')&serverSelectionTimeoutMS=5000"
  out="$(MDB_URI="$uri" mdb_run_js <<'JS' 2>/dev/null
const r = TRY(() => admin.runCommand({ hello: 1 }), null);
if (r) print("REACHABLE");
JS
)"
  [[ "$out" == *REACHABLE* ]]
}

show_members() {
  local members hp st mon os n=0 ok=0 missing="" bastion=0
  members="$(discover_members)"
  if is_atlas_target; then
    printf '\n%sMembers%s  Atlas: every member is found from the cluster name (mongodb+srv).\n' "$C_BOLD" "$C_RESET" >&2
  elif [ -z "$members" ]; then
    printf '\n%sMembers%s  standalone server: %s\n' "$C_BOLD" "$C_RESET" "${HOSTNAME_S:-this connection}" >&2
  else
    printf '\n%sMembers%s  listed by the replica set through %s\n' "$C_BOLD" "$C_RESET" "${HOSTNAME_S:-this connection}" >&2
  fi
  host_runs_mongod || bastion=1
  if [ -n "$members" ]; then
    printf '  %-36s %-10s %-22s %s\n' "member" "state" "monitored" "OS metrics" >&2
    while IFS=$'\t' read -r hp st; do
      [ -n "$hp" ] || continue
      n=$((n + 1))
      case "$st" in "("*) st="down" ;; esac
      if member_reachable "$hp"; then mon="yes"; ok=$((ok + 1)); else mon="NO: not reachable"; missing="${missing:+$missing, }$hp"; fi
      if is_atlas_target; then os="none (Atlas-managed)"
      elif [ "$bastion" = 0 ] && this_machine "$(host_part "$hp")"; then os="this server: collected by a run here"
      else os="not from here: see below"; fi
      printf '  %-36s %-10s %-22s %s\n' "$hp" "${st:-?}" "$mon" "$os" >&2
    done <<< "$members"
    if [ -z "$missing" ]; then
      printf '  %sMonitored: %s of %s. Every member is reachable from here.%s\n' "$C_GREEN" "$ok" "$n" "$C_RESET" >&2
    else
      printf '  %sMonitored: %s of %s. Not reachable from here: %s.%s\n' "$C_YELLOW" "$ok" "$n" "$missing" "$C_RESET" >&2
      printf '  Add a member that is missing with [a] (host, then port).\n' >&2
    fi
  fi
  if [ "$bastion" = 1 ] && ! is_atlas_target; then
    printf '  This host runs no mongod (a bastion or client host), so it collects no OS metrics.\n' >&2
  fi
  if [ -n "$members" ] && ! is_atlas_target; then
    printf '  %sOS metrics per server%s: a member\x27s OS metrics come only from a collector run on its own server.\n' "$C_BOLD" "$C_RESET" >&2
    printf '    Copy mongodb_collector.sh to each server that runs a mongod, and run it there the same way:\n' >&2
    printf '    ./mongodb_collector.sh, then connect to 127.0.0.1 with that mongod\x27s port.\n' >&2
    printf '    Put each bundle in the same report folder; the report builder combines them.\n' >&2
    printf '    --all-members collects database metrics only.\n' >&2
  fi
}

add_member() {
  local host port hp cur listed
  read -e -r -p "  Host (name or IP, or host:port; a pasted URI works): " host || return 0
  [ -n "$host" ] || return 0
  parse_uri "$host"
  host="$(hp_host "${URI_HOSTS[0]:-}")"; port="$(hp_port "${URI_HOSTS[0]:-}")"
  if [ -z "$port" ]; then
    if is_atlas_host "$host"; then port=27017
    else read -e -r -p "  Port        [27017]: " port; port="${port:-27017}"; fi
  fi
  case "$port" in ''|*[!0-9]*) echo "  The port must be a number." >&2; return 1 ;; esac
  case "$host" in *:*) hp="[$host]:$port" ;; *) hp="$host:$port" ;; esac
  valid_member_address "$hp" || { echo "  Not a host name or IP address: $hp" >&2; return 1; }
  listed="$(discover_members | cut -f1)"
  if printf '%s\n' "$listed" | grep -qxF "$hp"; then
    echo "  Already discovered: $hp is listed by the replica set (see the list above)." >&2; return 0
  fi
  if is_atlas_target && is_atlas_host "$host"; then
    echo "  Already discovered: Atlas finds every member of $host from the cluster name; see the list above." >&2; return 0
  fi
  echo "  Checking $hp ..." >&2
  if ! member_reachable "$hp"; then
    echo "  Not reachable from this host: $hp" >&2
    echo "  Check the host name and port, the firewall, and that this host can reach it (nc -vz $host $port)." >&2
    return 1
  fi
  cur="$(state_get extra_members)"
  state_set "extra_members=${cur:+$cur }$hp"
  echo "  Added $hp. Time-series and all-members runs started from now on sample it." >&2
}

members_menu() {
  local next="${1:-Enter: back to menu}" ch
  show_members
  [ -t 0 ] || return 0
  while true; do
    if [ -n "$(ts_running)$(pair_running)" ]; then
      echo "  A collection is running: the connection stays as it is until it is finalized." >&2
      read -e -r -p "  [a] add a member   $next  " ch || return 0
    else
      read -e -r -p "  [a] add a member   [c] change connection   $next  " ch || return 0
    fi
    case "$ch" in
      a|A) add_member && show_members ;;
      c|C)
        if [ -n "$(ts_running)$(pair_running)" ]; then echo "  Not while a collection runs." >&2
        else reconnect_menu && show_members; fi ;;
      "") return 0 ;;
      *) echo "  Choose a, c, or Enter." >&2 ;;
    esac
  done
}

reconnect_menu() {
  if [ -t 0 ]; then
    MDB_URI=""; CONN_URI=""; CONN_URI_FILE=""
    connection_wizard
    build_uri || return 1
    run_capability_probe || { explain_connect_failure; return 1; }
    save_session_state
    state_set "extra_members="
    echo "${C_GREEN}  connected to${C_RESET} ${HOSTNAME_S}" >&2
  fi
}

menu_quit() {
  local tpid ppid items; tpid="$(ts_running)"; ppid="$(pair_running)"; items="$(session_items | tr '\n' ' ')"
  local root ends exp packs="" with=""; root="${OUTPUT_ROOT:-$PWD}"
  items="${items% }"; [ -n "$items" ] && with=", with ${items// /, }"
  if [ -n "$tpid" ]; then
    echo "  Time-series is still running (pid $tpid)." >&2
    echo "  Re-open the menu:  $(self_cmd) --attach=$tpid" >&2
    ends="$(state_get ts_ends_at)"; exp="$(state_get ts_expected)"
    [ -n "$ends" ] && packs=1
    if [ -n "$exp" ]; then
      if [ -n "$ends" ]; then print_ship_list "It stops by itself at about $ends and writes the bundle(s) to ship$with:" "$root" "$exp"
      else print_ship_list "It runs until stopped (re-open, then [8]); it then writes the bundle(s) to ship:" "$root" "$exp"; fi
    fi
  fi
  if [ -n "$ppid" ]; then
    packs=1
    echo "  One-time pair is waiting for snapshot 2 (pid $ppid, $(state_get one_time_pair_scope))." >&2
    echo "  Re-open the menu:  $(self_cmd) --attach=$ppid" >&2
    exp="$(state_get one_time_pair_expected)"
    local what="the bundle"; case "$exp" in *\;*) what="one bundle per member" ;; esac
    [ -n "$exp" ] && print_ship_list "Snapshot 2 at about $(state_get one_time_pair_ends_at) writes $what to ship$with:" "$root" "$exp"
  fi
  if [ -n "$items" ] && [ -z "$packs" ]; then
    if [ -n "$tpid" ]; then echo "  Waiting for [8]: $items — re-open and press [8]; it stops the time-series and adds them to its bundle." >&2
    else echo "  Waiting for [8]: $items" >&2; fi
  fi
  echo "Bye!" >&2
}

folder_check() {
  local sf="$OUTPUT_ROOT/.collector_state" p items
  FOLDER_BUSY=""; BUSY_PID=""
  [ -f "$sf" ] || return 1
  p="$(ts_running)"
  if [ -n "$p" ]; then FOLDER_BUSY="a time-series is running (pid $p)"; BUSY_PID="$p"; return 0; fi
  p="$(pair_running)"
  if [ -n "$p" ]; then FOLDER_BUSY="a one-time pair is waiting for snapshot 2 (pid $p)"; BUSY_PID="$p"; return 0; fi
  if [ -z "${MODE:-}" ] && pair_incomplete; then return 1; fi
  items="$(session_items | tr '\n' ' ')"
  if [ -n "$items" ]; then FOLDER_BUSY="results are waiting for [8]: ${items% }"; return 0; fi
  if [ -z "${MODE:-}" ]; then FOLDER_BUSY="it holds the session of an earlier run"; return 0; fi
  return 1
}
folder_gate() {
  while folder_check; do
    echo "  ${C_YELLOW}$OUTPUT_ROOT is already in use: $FOLDER_BUSY.${C_RESET}" >&2
    [ -n "$BUSY_PID" ] && echo "  Re-open that session with: $(self_cmd) --attach=$BUSY_PID" >&2
    if [ "$FOLDER_BUSY" = "it holds the session of an earlier run" ]; then
      local done_list; done_list="$(ls -t "$OUTPUT_ROOT"/mongodb_collector_*.tar.gz 2>/dev/null | tr '\n' ';')"
      if [ -n "$done_list" ]; then print_ship_list "That run finished. Bundles in this folder, ready to ship:" "$OUTPUT_ROOT" "$done_list"
      else echo "  That run finished; this folder has no bundles." >&2; fi
    fi
    if [ ! -t 0 ]; then echo "  Pass a folder that is not used yet: --output-dir=<new folder>" >&2; exit 1; fi
    local d; read -e -r -p "  Choose another folder (Enter = stop): " d || exit 1
    [ -n "$d" ] || exit 1
    OUTPUT_ROOT="${d/#\~/$HOME}"; check_output_dir || exit 1
  done
}

self_cmd() {
  local d; d="$(dirname "$SELF")"
  if [ "$d" = "$PWD" ]; then echo "./$(basename "$SELF")"; else echo "$SELF"; fi
}
output_dir_of_pid() {
  valid_pid "${1:-}" || return 1
  local pid="$1" me a dir="" key="" self=0 cmd=""; local -a args=()
  me="$(basename "$SELF")"
  if [ -r "/proc/$pid/cmdline" ]; then
    while IFS= read -r -d '' a; do args+=("$a"); done < "/proc/$pid/cmdline"
    for a in "${args[@]}"; do case "$a" in --output-dir=*) dir="${a#--output-dir=}" ;; esac; done
  else
    cmd="$(ps -o command= -p "$pid" 2>/dev/null)" || return 1
    dir="$(printf '%s\n' "$cmd" | sed -n 's/.* --output-dir=//p' | sed 's/ --[a-z].*$//')"
    read -r -a args <<< "$cmd"
  fi
  for a in "${args[@]}"; do
    case "$a" in
      --mode=pair-finalizer)    key=one_time_pair_pid ;;
      --mode=timeseries-runner) key=ts_pid ;;
      "$me"|*/"$me")            self=1 ;;
    esac
  done
  [ "$self" = 1 ] && [ -n "$key" ] && [ -n "$dir" ] || return 1
  [ "$(sed -n "s/^$key=//p" "$dir/.collector_state" 2>/dev/null | tail -1)" = "$pid" ] || return 1
  printf '%s\n' "$dir"
}
attach_menu() {
  local root; root="${OUTPUT_ROOT:-$PWD}"
  if [ ! -f "$root/.collector_state" ]; then
    echo "mongodb_collector: no session in $root (pass --output-dir=<the output folder>)" >&2; return 1
  fi
  HOSTNAME_S="$(state_get srv_host)"; SERVER_VERSION="$(state_get srv_version)"
  TOPOLOGY="$(state_get srv_topology)"; STORAGE_ENGINE="$(state_get srv_storage)"; FCV="$(state_get srv_fcv)"
  if [ -t 0 ]; then ensure_connected || { echo "  Could not connect; attach again with the right password." >&2; return 1; }; fi
  pair_recovery_prompt
  interactive_menu
}

interactive_menu() {
  MENU_MODE=1
  local choice
  while true; do
    drain_input
    choice="$(read_menu_choice)"
    case "$choice" in
      time_series)
        if [ -n "$(ts_running)" ]; then
          if [ -t 0 ]; then
            local pick
            read -e -r -p "  A time-series is running. [l] watch it live   [8] finalize and package   Enter: back  " pick || pick=""
            case "$pick" in
              l|L) live_tail "${OUTPUT_ROOT:-$PWD}" ;;
              8)   FINALIZED=0; menu_finalize; [ "$FINALIZED" = 1 ] && { menu_quit; return 0; }; press_enter ;;
            esac
          else
            echo "  ${C_YELLOW}A time-series is already running (see its row).${C_RESET}" >&2
          fi
        elif [ -n "$(pair_running)" ]; then menu_ts_over_pair; press_enter
        elif ensure_connected; then menu_time_series; press_enter
        else press_enter; fi ;;
      one_time)
        if [ -n "$(ts_running)" ]; then echo "  ${C_YELLOW}Not available while the time-series runs.${C_RESET}" >&2
        elif [ -n "$(pair_running)" ]; then take_pair_now
        elif ensure_connected; then menu_one_time; fi
        press_enter ;;
      security) ensure_connected && menu_audit security; press_enter ;;
      schema)   ensure_connected && menu_audit schema; press_enter ;;
      server_info) ensure_connected && show_server_info; press_enter ;;
      recent_runs) show_recent_runs; sample_last_record ;;
      reconnect) if ensure_connected; then members_menu; else press_enter; fi ;;
      finalize) FINALIZED=0; menu_finalize; [ "$FINALIZED" = 1 ] && { menu_quit; return 0; }; press_enter ;;
      help) show_help_screen ;;
      quit) menu_quit; return 0 ;;
      noop) ;;
      unknown:*) echo "  ${C_YELLOW}Please choose one of the options above${C_RESET}" >&2 ;;
    esac
  done
}

atlas_tls_warning() {
  [ "$IS_ATLAS" = "true" ] || return 0
  [ "$CONN_TLS" = "1" ] && return 0
  case "$MDB_URI" in *tls=true*|mongodb+srv://*) return 0 ;; esac
  echo "${C_YELLOW}mongodb_collector: Atlas/DBaaS endpoint detected — consider --tls${C_RESET}" >&2
}

resolve_password() {
  [ -n "$CONN_URI" ] && return 0
  [ -n "$CONN_URI_FILE" ] && return 0
  [ -z "$CONN_USER" ] && return 0
  [ -n "$CONN_PWD" ] && return 0
  if [ -n "${MDB_PWD:-}" ]; then CONN_PWD="$MDB_PWD"; return 0; fi
  if [ -t 0 ]; then read -r -s -p "Password for ${CONN_USER}: " CONN_PWD; echo "" >&2; fi
}

main() {
  parse_args "$@" || exit 1
  [ "$HELP_SHOWN" = "1" ] && exit 0
  command -v "$MONGOSH" >/dev/null 2>&1 || {
    echo "${C_RED}mongodb_collector: mongosh not found. Install the MongoDB Shell (mongosh), or set MONGOSH=/path/to/mongosh.${C_RESET}" >&2; exit 1; }
  setup_tmp || exit 1
  [ "${MODE:-}" = "pair-finalizer" ] && trap 'PAIR_STOP=1' INT TERM
  [ "${MODE:-}" = "timeseries-runner" ] && trap 'TS_STOP=1' INT TERM
  if [ -n "$ATTACH_PID" ] && [ -z "$OUTPUT_ROOT" ]; then
    OUTPUT_ROOT="$(output_dir_of_pid "$ATTACH_PID")" || OUTPUT_ROOT=""
    [ -n "$OUTPUT_ROOT" ] || { echo "mongodb_collector: no running collector with pid $ATTACH_PID; pass --output-dir=<the output folder>" >&2; exit 1; }
  fi
  OUTPUT_ASK=""
  if [ -z "$OUTPUT_ROOT" ]; then OUTPUT_ASK=1; OUTPUT_ROOT="$PWD"; fi
  check_output_dir || exit 1

  if [ -n "$ATTACH_PID" ]; then attach_menu; exit $?; fi

  if [ -z "$CONN_URI" ] && [ -z "$CONN_URI_FILE" ] && [ -z "$CONN_HOST" ] && [ -z "$CONN_USER" ]; then
    if [ -n "$MODE" ]; then
      echo "mongodb_collector: --mode requires connection flags (--uri/--host/...)" >&2
      exit 1
    fi
    print_welcome
    ask_output_dir
    folder_gate
    connection_wizard
  fi

  case "${MODE:-}" in timeseries-runner|pair-finalizer) ;; *) folder_gate ;; esac
  if [ "$REDACT" = "1" ]; then REDACT_SALT_MEM="$(redact_salt)"; export REDACT_SALT_MEM; fi
  resolve_password
  build_uri || exit 1
  [ "${MODE:-}" = "timeseries-runner" ] && [ -n "$CONN_URI_FILE" ] && rm -f "$CONN_URI_FILE"
  atlas_tls_warning

  if ! run_capability_probe; then
    if [ "${MODE:-}" = "timeseries-runner" ]; then
      state_set "ts_completed_at=" "ts_pid="
      echo "time-series runner: cannot connect" >&2
      exit 1
    elif [ "${MODE:-}" = "pair-finalizer" ]; then
      echo "pair finalizer: primary not reachable yet — will retry at snapshot 2" >&2
    else
      if [[ "$MDB_URI" == *replicaSet=* ]] && grep -q 'ServerSelection' "$MDB_TMP/mongosh.err" 2>/dev/null; then
        echo "mongodb_collector: no primary reachable in the replica set — a majority of members must be up" >&2
        echo "  (to collect from a surviving member alone, connect to it directly: --host=<member> or ?directConnection=true)" >&2
      else
        explain_connect_failure
      fi
      exit 1
    fi
  fi
  case "${MODE:-}" in timeseries-runner|pair-finalizer) ;; *) save_session_state ;; esac
  if [ "$ALL_MEMBERS_SET" = "0" ] && [ "$(discover_members | grep -c .)" -gt 1 ]; then ALL_MEMBERS=1; fi
  preflight_check || exit 1
  check_prerequisites || exit 1

  case "${MODE:-}" in
    oneshot)        run_oneshot ;;
    pair)           run_pair ;;
    pair-finalizer) pair_finalizer_main ;;
    timeseries)     run_timeseries ;;
    timeseries-runner)
                    _timeseries_main
                    rm -rf "${OUTPUT_ROOT:-$PWD}/.timeseries_work"
                    [ "$TS_STOP" != "1" ] && [ -n "$TS_BUNDLES" ] && auto_pack_session "${TS_BUNDLES##*;}"
                    state_set "ts_bundles=$TS_BUNDLES" "ts_pid=" \
                              "ts_completed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
                              ${TS_BUNDLES:+"last_bundle=${TS_BUNDLES##*;}"} ;;
    security)       run_security ;;
    schema)         run_schema ;;
    "")             [ -t 0 ] && members_menu "Enter: continue to the menu"; pair_recovery_prompt; interactive_menu ;;
    *) echo "mongodb_collector: unknown mode: $MODE" >&2; exit 1 ;;
  esac
}

if [ -z "${__collector_lib_only:-}" ]; then
  main "$@"; exit $?
fi
