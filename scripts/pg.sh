#!/usr/bin/env bash
# PostgreSQL helper for the postgres-workflow skill.
# Connections come from environment variables, usually the project's .envrc loaded by direnv.
# Everything runs read-only (enforced by the server) unless the command is "write".
set -euo pipefail

# Shells that don't run the direnv hook (scripts, agents, CI) still get the project's .envrc:
# re-run this script once through "direnv exec" when the current folder has an allowed .envrc.
if [[ -z "${WORKFLOW_DIRENV_LOADED:-}" ]] && command -v direnv >/dev/null 2>&1 \
  && [[ "$(direnv status 2>/dev/null)" == *$'\nFound RC allowed 0'* ]]; then
  export WORKFLOW_DIRENV_LOADED=1
  exec direnv exec "$PWD" bash "$0" "$@"
fi

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
die() { echo "error: $*" >&2; exit 1; }

# ---------- connection settings ----------
# Connection "default" reads PG_HOST, PG_PORT, ...; connection "staging" reads PG_STAGING_HOST, ...
conn_prefix() {
  if [[ "$1" == default ]]; then echo "PG_"; else echo "PG_$(tr 'a-z-' 'A-Z_' <<<"$1")_"; fi
}
cv() { local v="$PREFIX$1"; printf '%s' "${!v:-}"; }

urldecode() { local s="${1//+/ }"; printf '%b' "${s//%/\\x}"; }

# scheme://user:pass@host:port/db?k=v  ->  U W H P D Q   (percent-encode special characters in the password)
parse_url() {
  local u="${1#*://}" auth="" hp
  Q=""; if [[ "$u" == *\?* ]]; then Q="${u#*\?}"; u="${u%%\?*}"; fi
  if [[ "$u" == *@* ]]; then auth="${u%@*}"; u="${u##*@}"; fi
  hp="${u%%/*}"; D=""; [[ "$u" == */* ]] && D="$(urldecode "${u#*/}")"
  H="${hp%%:*}"; P=""; [[ "$hp" == *:* ]] && P="${hp#*:}"
  U=""; W=""
  if [[ -n "$auth" ]]; then
    U="$(urldecode "${auth%%:*}")"
    [[ "$auth" == *:* ]] && W="$(urldecode "${auth#*:}")"
  fi
  return 0
}
url_param() { tr '&' '\n' <<<"$Q" | sed -n "s/^$1=//p" | head -1; }

# Connection names that have settings in the environment.
list_conns() {
  env | sed -n -E 's/^PG_(([A-Z0-9_]+)_)?(HOST|URL|DOCKER)=.*/\2/p' | sort -u | while read -r n; do
    if [[ -z "$n" ]]; then echo default; else tr 'A-Z_' 'a-z-' <<<"$n"; fi
  done
}

# ---------- SSH tunnel (PG_SSH=user@bastion) ----------
TUN_SOCK=""; TUN_TARGET=""
close_tunnel() {
  if [[ -n "$TUN_SOCK" ]]; then ssh -S "$TUN_SOCK" -O exit "$TUN_TARGET" >/dev/null 2>&1 || true; rm -f "$TUN_SOCK"; fi
}
# open_tunnel user@bastion remote_host remote_port  -> H=127.0.0.1 P=<local port>
open_tunnel() {
  TUN_TARGET="$1"
  TUN_SOCK="$(mktemp -u "${TMPDIR:-/tmp}/dbwf-ssh.XXXXXX")"
  local lport=$(( 20000 + RANDOM % 30000 ))
  trap close_tunnel EXIT
  ssh -f -N -M -S "$TUN_SOCK" -o ExitOnForwardFailure=yes -o BatchMode=yes -o ConnectTimeout=15 \
    -L "127.0.0.1:$lport:$2:$3" "$TUN_TARGET" </dev/null \
    || die "could not open an SSH tunnel through $TUN_TARGET. Check ${PREFIX}SSH, and that this works: ssh $TUN_TARGET true"
  H=127.0.0.1; P="$lport"
}

# ---------- .envrc hygiene ----------
envrc_check() {
  local dir="$PWD" f=""
  while :; do
    if [[ -f "$dir/.envrc" ]]; then f="$dir/.envrc"; break; fi
    [[ "$dir" == / ]] && break
    dir="$(dirname "$dir")"
  done
  if [[ -z "$f" ]]; then echo ".envrc: none in $PWD or a parent folder"; return 0; fi
  echo ".envrc: $f"
  if git -C "$(dirname "$f")" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if git -C "$(dirname "$f")" check-ignore -q "$f"; then echo "  ignored by git: yes"
    else echo "  WARNING: $f is in a git repo and NOT ignored. Add .envrc to .gitignore."; fi
  fi
}

# ---------- arguments ----------
CONN="${PG_CONNECTION:-default}"
FMT=""; SQLFILE=""; ARGS=()
while (($#)); do
  case "$1" in
    -c|--conn) CONN="${2:?-c needs a connection name}"; shift 2 ;;
    --conn=*) CONN="${1#*=}"; shift ;;
    -f|--file) SQLFILE="${2:?-f needs a file}"; shift 2 ;;
    --csv|--tsv|--json) FMT="${1#--}"; shift ;;
    --) shift; ARGS+=("$@"); break ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
set -- "${ARGS[@]+"${ARGS[@]}"}"
CMD="${1:-help}"; (($#)) && shift
PREFIX="$(conn_prefix "$CONN")"

# SQL from the arguments, -f FILE, or stdin.
read_sql() {
  if [[ -n "$SQLFILE" ]]; then [[ -f "$SQLFILE" ]] || die "no such file: $SQLFILE"; cat "$SQLFILE"
  elif (($#)); then printf '%s\n' "$*"
  elif [[ ! -t 0 ]]; then cat
  else die "give the SQL as an argument, with -f FILE, or on stdin"; fi
}

# The connection fields: H P U W D, plus SSH_T DOCKER RO.
resolve_common() {
  local url; url="$(cv URL)"
  H=""; P=""; U=""; W=""; D=""; Q=""
  [[ -n "$url" ]] && parse_url "$url"
  local k v
  for k in HOST:H PORT:P USER:U PASSWORD:W DATABASE:D; do
    v="$(cv "${k%%:*}")"; [[ -n "$v" ]] && printf -v "${k#*:}" '%s' "$v"
  done
  SSH_T="$(cv SSH)"; DOCKER="$(cv DOCKER)"; RO="$(cv READONLY)"
  if [[ -z "$H$url$DOCKER" && "$CONN" != default && "$CMD" != setup ]]; then
    die "connection '$CONN' is not configured: set ${PREFIX}HOST, ${PREFIX}URL or ${PREFIX}DOCKER in .envrc, then run: direnv allow"
  fi
  return 0
}

docker_check() {
  command -v docker >/dev/null || die "docker is not installed"
  docker inspect -f '{{.State.Running}}' "$DOCKER" 2>/dev/null | grep -q true || die "container $DOCKER is not running"
}

resolve() {
  resolve_common
  SSLMODE="$(cv SSLMODE)"; [[ -n "$SSLMODE" ]] || SSLMODE="$(url_param sslmode)"
  if [[ "$CONN" == default ]]; then   # fall back to libpq's own variables
    H="${H:-${PGHOST:-}}"; P="${P:-${PGPORT:-}}"; U="${U:-${PGUSER:-}}"
    W="${W:-${PGPASSWORD:-}}"; D="${D:-${PGDATABASE:-}}"; SSLMODE="${SSLMODE:-${PGSSLMODE:-}}"
  fi
  return 0
}

WRITE=0
# Everything travels in the environment, never on the command line, so passwords don't show in ps.
setup_env() {
  unset PGHOST PGHOSTADDR PGPORT PGUSER PGPASSWORD PGDATABASE PGSSLMODE PGSERVICE PGOPTIONS
  if [[ -n "$SSH_T" && -z "$DOCKER" ]]; then open_tunnel "$SSH_T" "${H:-127.0.0.1}" "${P:-5432}"; fi
  local opts="-c statement_timeout=${PG_STATEMENT_TIMEOUT:-60s}"
  ((WRITE)) || opts+=" -c default_transaction_read_only=on"
  export PGOPTIONS="$opts" PGAPPNAME=postgres-workflow PGCONNECT_TIMEOUT=10
  [[ -n "$H" ]] && export PGHOST="$H"
  [[ -n "$P" ]] && export PGPORT="$P"
  [[ -n "$U" ]] && export PGUSER="$U"
  [[ -n "$W" ]] && export PGPASSWORD="$W"
  [[ -n "$D" ]] && export PGDATABASE="$D"
  [[ -n "$SSLMODE" ]] && export PGSSLMODE="$SSLMODE"
  return 0
}

# run psql|pg_dump args...   on this machine, or inside the container when PG_*DOCKER is set
run() {
  local prog="$1"; shift
  if [[ -n "$DOCKER" ]]; then
    docker_check
    local e=() v
    for v in PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE PGSSLMODE PGOPTIONS PGAPPNAME PGCONNECT_TIMEOUT; do
      [[ -n "${!v:-}" ]] && e+=(-e "$v")
    done
    docker exec -i "${e[@]+"${e[@]}"}" "$DOCKER" "$prog" "$@"
  else
    command -v "$prog" >/dev/null || die "$prog is not installed. Install it with: brew install libpq && brew link --force libpq"
    "$prog" "$@"
  fi
}

psql_run() {
  local o=(-X -q -v ON_ERROR_STOP=1 -P pager=off)
  case "$FMT" in
    csv) o+=(--csv) ;;
    tsv) o+=(-A -F $'\t') ;;
    json) o+=(-A -t) ;;
  esac
  run psql "${o[@]}" "$@"
}

# ---------- setup: ask for each field, then save the connection to ./.envrc ----------
TOOL=postgres-workflow
SETUP_FIELDS=("HOST|Host (when using SSH: the DB host as the bastion sees it)"
  "PORT|Port (empty = 5432)"
  "USER|User"
  "PASSWORD|Password"
  "DATABASE|Database"
  "SSLMODE|SSL mode (disable, require, verify-full; empty = default)"
  "SSH|SSH bastion, user@host (empty = no tunnel)"
  "DOCKER|Docker container to run the client in (empty = none)"
  "READONLY|Read-only: refuse the write command")
shq() { local s="${1//\'/\'\\\'\'}"; printf "'%s'" "$s"; }

setup_conn() {
  [[ -t 0 ]] || die "setup asks questions, so run it in a terminal (in Claude Code, type: ! $0 setup)"
  local f="$PWD/.envrc" name="$CONN" input spec key label cur old hint d
  read -rp "Connection name (default = used when no -c is given) [$name]: " input
  name="${input:-$name}"
  [[ "$name" =~ ^[A-Za-z0-9_-]+$ ]] || die "use only letters, digits, - and _ in the name"
  CONN="$name"; PREFIX="$(conn_prefix "$name")"; resolve
  echo "Saving to $f as ${PREFIX}* variables."
  echo "Press Enter to keep what's already in this .envrc, type - to remove a value."
  local out=()
  for spec in "${SETUP_FIELDS[@]}"; do
    key="${spec%%|*}"; label="${spec#*|}"
    old=""; [[ -f "$f" ]] && old="$(grep -E "^export ${PREFIX}$key=" "$f" | tail -1 || true)"
    cur="$(cv "$key")"
    case "$key" in
      PASSWORD)
        hint="not set"; [[ -n "$old" ]] && hint="set, Enter keeps it"
        read -rsp "$label ($hint; hidden; or op://vault/item/field to read it from 1Password): " input; echo >&2 ;;
      READONLY)
        d=n; [[ "$cur" == 1 ]] && d=y
        read -rp "$label y/n [$d]: " input; input="${input:-$d}"
        case "$input" in
          y|Y|yes) out+=("export ${PREFIX}READONLY=1") ;;
          n|N|no) ;;
          *) die "answer y or n" ;;
        esac
        continue ;;
      *) read -rp "$label [$cur]: " input ;;
    esac
    if [[ -z "$input" ]]; then
      [[ -n "$old" ]] && out+=("$old")
    elif [[ "$input" == - ]]; then
      :
    elif [[ "$key" == PASSWORD && "$input" == op://* ]]; then
      out+=("export ${PREFIX}$key=\"\$(op read $(shq "$input"))\"")
    else
      out+=("export ${PREFIX}$key=$(shq "$input")")
    fi
  done
  ((${#out[@]})) || die "nothing entered, nothing saved"

  echo; echo "Lines to save (password hidden):"
  printf '  %s\n' "${out[@]}" | sed -E "s/^(  export ${PREFIX}PASSWORD=)'.*'$/\1'********'/"
  read -rp "Save them to $f? [Y/n] " input
  if [[ "$input" =~ ^[nN] ]]; then echo "Not saved."; return 0; fi

  local tmp; tmp="$(mktemp)"
  if [[ -f "$f" ]]; then
    grep -vE "^export ${PREFIX}(HOST|PORT|USER|PASSWORD|DATABASE|SSLMODE|SSL_MODE|SSH|DOCKER|READONLY)=|^# $TOOL: connection \"$name\"$" "$f" > "$tmp" || true
  else
    printf '# direnv: loaded when you cd into this folder. Never commit this file.\nsource_up_if_exists\n' > "$tmp"
  fi
  { printf '\n# %s: connection "%s"\n' "$TOOL" "$name"; printf '%s\n' "${out[@]}"; } >> "$tmp"
  cat -s "$tmp" > "$f"; rm -f "$tmp"; chmod 600 "$f"
  echo "Saved."

  if git -C "$PWD" rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git -C "$PWD" check-ignore -q "$f"; then
    read -rp ".envrc is NOT ignored by git. Add it to .gitignore? [Y/n] " input
    if [[ ! "$input" =~ ^[nN] ]]; then
      echo ".envrc" >> "$(git -C "$PWD" rev-parse --show-toplevel)/.gitignore"; echo "Added .envrc to .gitignore."
    fi
  fi
  if command -v direnv >/dev/null 2>&1; then
    direnv allow "$f"
    echo; echo "Testing the connection..."
    env -u WORKFLOW_DIRENV_LOADED direnv exec "$PWD" bash "$0" -c "$name" doctor || echo "The test failed: run setup again to change a value."
  else
    echo "direnv is not installed (brew install direnv), so the values won't load automatically."
  fi
}

usage() {
  cat <<'EOF'
Usage: pg.sh [-c NAME] [--csv|--tsv|--json] <command> [args]

  setup                    ask for each field of a connection and save it to ./.envrc
  conns                    list configured connections (no secrets shown)
  doctor                   check the client, the settings, .envrc and the connection
  databases                list databases
  schemas                  list schemas
  tables [PATTERN]         tables and views with sizes and row estimates (PATTERN: users, ord*)
  describe TABLE           columns, indexes, constraints, triggers (schema.table works)
  query SQL | -f FILE      run SQL read-only; the server rejects writes
  explain SQL              EXPLAIN a query (no ANALYZE)
  write SQL | -f FILE      change data, in one transaction (refused when the connection is READONLY=1)
  schema-dump [TABLE...]   pg_dump --schema-only
  psql -- ARGS...          raw psql on this connection, read-only

-c NAME picks a connection (default: $PG_CONNECTION, else "default").
Settings: PG_HOST PG_PORT PG_USER PG_PASSWORD PG_DATABASE PG_SSLMODE, or PG_URL;
optional PG_SSH (user@bastion), PG_DOCKER (container), PG_READONLY=1.
Named connections use PG_<NAME>_HOST etc. See templates/envrc.example.
EOF
}

case "$CMD" in
  help|-h|--help) usage; exit 0 ;;
  setup) setup_conn; exit 0 ;;
  conns)
    names="$(list_conns)"
    if [[ -z "$names" && -n "${PGHOST:-}${PGDATABASE:-}" ]]; then names=default; fi
    [[ -n "$names" ]] || { echo "No PostgreSQL connections configured. Add PG_* variables to .envrc (see $SKILL_DIR/templates/envrc.example)."; exit 0; }
    for n in $names; do
      CONN="$n"; PREFIX="$(conn_prefix "$n")"; resolve
      via=""; [[ -n "$SSH_T" ]] && via=" via ssh $SSH_T"; [[ -n "$DOCKER" ]] && via=" in docker:$DOCKER"
      flags=""; [[ -n "$W" ]] && flags+=" [password set]"; [[ "$RO" == 1 ]] && flags+=" [read-only]"
      printf '%-12s %s@%s:%s/%s%s%s\n' "$n" "${U:-?}" "${H:-local}" "${P:-5432}" "${D:-?}" "$via" "$flags"
    done
    exit 0 ;;
esac

resolve

case "$CMD" in
  doctor)
    envrc_check
    echo "connection: $CONN (variables ${PREFIX}*)"
    if [[ -n "$DOCKER" ]]; then docker_check; echo "  runs inside container: $DOCKER"
    elif command -v psql >/dev/null; then echo "  client: $(psql --version)"
    else die "psql is not installed. Install it with: brew install libpq && brew link --force libpq"; fi
    echo "  host=${H:-local socket} port=${P:-5432} user=${U:-$USER} database=${D:-(same as user)} sslmode=${SSLMODE:-default} password=$([[ -n "$W" ]] && echo set || echo 'not set')"
    [[ -n "$SSH_T" ]] && echo "  ssh tunnel through: $SSH_T"
    [[ "$RO" == 1 ]] && echo "  writes: blocked (${PREFIX}READONLY=1)"
    setup_env
    FMT="" psql_run <<'SQL'
SELECT current_database() AS database, current_user AS "user",
       split_part(version(), ',', 1) AS version,
       current_setting('transaction_read_only') AS read_only_session;
SQL
    echo "OK: connected" ;;
  databases)
    setup_env
    psql_run <<'SQL'
SELECT datname AS database, pg_size_pretty(pg_database_size(datname)) AS size
FROM pg_database WHERE NOT datistemplate AND has_database_privilege(datname, 'CONNECT') ORDER BY 1;
SQL
    ;;
  schemas)
    setup_env
    psql_run <<'SQL'
SELECT n.nspname AS schema, pg_get_userbyid(n.nspowner) AS owner, count(c.oid) AS relations
FROM pg_namespace n LEFT JOIN pg_class c ON c.relnamespace = n.oid AND c.relkind IN ('r','p','v','m')
WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg\_toast%' AND n.nspname NOT LIKE 'pg\_temp%'
GROUP BY 1, 2 ORDER BY 1;
SQL
    ;;
  tables)
    pat="${1:-*}"; pat="${pat//\*/%}"
    setup_env
    psql_run -v "pat=$pat" <<'SQL'
SELECT n.nspname AS schema, c.relname AS name,
       CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'partitioned' WHEN 'v' THEN 'view'
                      WHEN 'm' THEN 'matview' WHEN 'f' THEN 'foreign' END AS type,
       greatest(c.reltuples, 0)::bigint AS est_rows,
       pg_size_pretty(pg_total_relation_size(c.oid)) AS size
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r','p','v','m','f') AND NOT c.relispartition
  AND n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg\_toast%'
  AND c.relname ILIKE :'pat'
ORDER BY 1, 2;
SQL
    ;;
  describe)
    t="${1:?describe needs a table name}"
    [[ "$t" =~ ^[A-Za-z0-9_.$\"-]+$ ]] || die "unexpected characters in table name: $t"
    setup_env
    FMT="" psql_run -v "t=$t" <<'SQL'
\d+ :t
SQL
    ;;
  query|explain|write)
    sql="$(read_sql "$@")"
    [[ -n "${sql//[[:space:]]/}" ]] || die "empty SQL"
    extra=()
    if [[ "$CMD" == write ]]; then
      [[ "$RO" == 1 ]] && die "connection '$CONN' is read-only (${PREFIX}READONLY=1). Writes are blocked."
      WRITE=1; extra=(-1 -v QUIET=off)   # one transaction; prints "INSERT 0 2" etc.
    fi
    [[ "$CMD" == explain ]] && sql="EXPLAIN $sql"
    if [[ "$FMT" == json && "$CMD" == query ]]; then
      sql="SELECT coalesce(json_agg(t), '[]') FROM (
$(sed -e 's/;[[:space:]]*$//' <<<"$sql")
) t;"
    fi
    setup_env
    printf '%s\n' "$sql" | psql_run "${extra[@]+"${extra[@]}"}"
    ;;
  schema-dump)
    setup_env
    targs=(); for t in "$@"; do targs+=(-t "$t"); done
    run pg_dump --schema-only --no-owner --no-privileges "${targs[@]+"${targs[@]}"}" \
      || die "pg_dump failed. On 'server version mismatch', install a matching client (brew install postgresql@<server major>) or set ${PREFIX}DOCKER" ;;
  psql)
    setup_env
    run psql -X "$@" ;;
  *) usage >&2; die "unknown command: $CMD" ;;
esac
