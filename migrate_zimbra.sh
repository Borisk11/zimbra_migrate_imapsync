#!/usr/bin/env bash
# Zimbra -> Zimbra IMAP migration driver (imapsync wrapper)
# Миграция почты Zimbra -> Zimbra через imapsync
#
# EN: Migrates accounts listed in USERS_FILE from source Zimbra to destination Zimbra.
#     Workflow per account: snapshot password hashes -> set a temporary master password
#     -> run imapsync -> restore original password hashes.
#     Supports --check, --snapshot, --setmaster, --restore, --run, parallel jobs, dry-run.
#
# RU: Переносит аккаунты из списка USERS_FILE с исходной Zimbra на целевую Zimbra.
#     На каждый аккаунт: сохранить хеши паролей -> поставить временный общий пароль
#     -> выполнить imapsync -> восстановить исходные хеши паролей.
#     Поддерживает --check, --snapshot, --setmaster, --restore, --run, параллельные задачи и dry-run.
#
# Usage / Использование:
#   ./migrate_zimbra.sh --check
#   ./migrate_zimbra.sh --snapshot
#   ./migrate_zimbra.sh --run --dry --jobs=1
#   ./migrate_zimbra.sh --run --jobs=4
#   ./migrate_zimbra.sh --run --onlyuser=ivan --force
#   ./migrate_zimbra.sh --restore
#
# Paths / Пути (override with env where noted / можно переопределить через env):
#   IMAPSYNC=/root/imapsync/imapsync
#   CONF=/root/imapsync_zimbra.conf
#   USERS_FILE=/root/users.txt   (override: USERS_FILE=/path/to/users.txt ./migrate_zimbra.sh ...)
#
# SECURITY / БЕЗОПАСНОСТЬ:
# - Run as root on the destination Zimbra server.
# - ssh key auth to the source server must work for root (passwordless).
# - Never commit imapsync_zimbra.conf or users.txt to git; keep them 0600.
# - MASTER_PASSWORD is temporary and is restored at the end; make sure users know to change it if needed.

set -uo pipefail

[ "$(id -u)" = "0" ] || { echo "ERROR: run as root / запустите от root"; exit 1; }

IMAPSYNC="${IMAPSYNC:-/root/imapsync/imapsync}"
CONF="${CONF:-/root/imapsync_zimbra.conf}"
USERS_FILE="${USERS_FILE:-/root/users.txt}"

[ -f "$CONF" ] || { echo "ERROR: config not found: $CONF" >&2; exit 1; }
[ -r "$CONF" ] || { echo "ERROR: config is not readable: $CONF" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CONF"

for v in MASTER_PASSWORD SRC_HOST DST_HOST SRC_PORT DST_PORT SRC_DOMAIN DST_DOMAIN; do
  [ -n "${!v:-}" ] || { echo "ERROR: $v is not set in $CONF" >&2; exit 1; }
done

SRC_SSH="${SRC_SSH:-root@$SRC_HOST}"
LOGDIR="${LOGDIR:-/root/migrate_logs}"
HASHES_ROOT="${HASHES_ROOT:-/root/creds/hashes}"
HASHES_SRC="$HASHES_ROOT/src"
HASHES_DST="$HASHES_ROOT/dst"
mkdir -p "$LOGDIR" "$HASHES_SRC" "$HASHES_DST"
chmod -R 700 "$HASHES_ROOT"

DO=""; DRY=0; FORCE=0; ONLYUSER=""; JOBS=1
for a in "$@"; do
  case "$a" in
    --run|--snapshot|--setmaster|--restore|--check) DO="$a";;
    --dry) DRY=1;;
    --force) FORCE=1;;
    --onlyuser=*) ONLYUSER="${a#*=}";;
    --jobs=*) JOBS="${a#*=}";;
    -h|--help) sed -n '3,32p' "$0"; exit 0;;
    *) echo "ERROR: unknown argument: $a" >&2; sed -n '3,32p' "$0"; exit 1;;
  esac
done
[ -n "$DO" ] || { echo "Usage: --check | --run [--dry] [--jobs=N] | --snapshot | --setmaster | --restore" >&2; exit 1; }
case "$JOBS" in ''|*[!0-9]*|0) echo "ERROR: --jobs must be a positive integer" >&2; exit 1;; esac

read_users(){
  [ -f "$USERS_FILE" ] || { echo "ERROR: users file not found: $USERS_FILE" >&2; exit 1; }
  local u
  while read -r u; do
    u="${u%%@*}"
    [ -z "$u" ] && continue
    if [ -n "$ONLYUSER" ]; then
      [ "$u" = "$ONLYUSER" ] && echo "$u"
    else
      echo "$u"
    fi
  done < <(sed -E 's/^[[:space:]]*#.*//; /^[[:space:]]*$/d; s/[[:space:]]//g' "$USERS_FILE")
}

lzm(){ sudo -u zimbra /opt/zimbra/bin/zmprov "$@"; }
rzm(){ ssh -n -o BatchMode=yes -o ConnectTimeout=15 "$SRC_SSH" "sudo -u zimbra /opt/zimbra/bin/zmprov $*"; }
sshq(){ ssh -n -o BatchMode=yes -o ConnectTimeout=15 "$SRC_SSH" "$@"; }

# Extract userPassword from zmprov output; supports plain and base64 LDIF values.
# Извлекает userPassword из вывода zmprov (обычное значение и base64).
extract_hash() {
  awk '
    /^ / {
      if (buf != "") { sub(/^ /, ""); buf = buf $0 }
      next
    }
    {
      if (buf != "") { print buf; buf = "" }
      if ($0 ~ /^userPassword::? /) { buf = $0 }
    }
    END { if (buf != "") print buf }
  ' | {
    local line val best="" best_is_real=0
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        'userPassword:: '*) val=$(printf '%s' "${line#userPassword:: }" | base64 -d 2>/dev/null || true);;
        'userPassword: '*)  val=${line#userPassword: };;
        *) continue;;
      esac
      [ -z "$val" ] && continue
      if [ -z "$best" ]; then
        best="$val"
        [[ "$val" == \{* ]] && best_is_real=1 || best_is_real=0
        continue
      fi
      if [ "$best_is_real" -eq 0 ] && [[ "$val" == \{* ]]; then
        best="$val"; best_is_real=1
      elif [ "$best_is_real" -eq 0 ] && [[ "$best" == VALUE-* ]] && [[ "$val" != VALUE-* ]]; then
        best="$val"
      fi
    done
    printf '%s' "$best"
  }
}

src_hash(){ rzm -l ga "$1" userPassword 2>/dev/null | extract_hash; }
dst_hash(){ lzm -l ga "$1" userPassword 2>/dev/null | extract_hash; }

setpw_hash_local(){
  local acct="$1" hashfile="$2" hash
  [ -s "$hashfile" ] || { echo "!! $acct : missing hash file ($hashfile)" >&2; return 1; }
  hash=$(cat "$hashfile")
  [ -n "$hash" ] || { echo "!! $acct : empty hash file ($hashfile)" >&2; return 1; }
  lzm ma "$acct" userPassword "$hash" >/dev/null 2>&1 || {
    echo "!! $acct : failed to restore hash locally. Manual: zmprov ma $acct userPassword \"\$(cat $hashfile)\"" >&2
    return 1
  }
  echo "   $acct : password hash restored (local)"
}

setpw_hash_remote(){
  local acct="$1" hashfile="$2" hash b64 rc
  [ -s "$hashfile" ] || { echo "!! $acct : missing hash file ($hashfile)" >&2; return 1; }
  hash=$(cat "$hashfile")
  [ -n "$hash" ] || { echo "!! $acct : empty hash file ($hashfile)" >&2; return 1; }
  b64=$(printf '%s' "$hash" | base64 | tr -d '\n')
  ssh -o BatchMode=yes -o ConnectTimeout=15 "$SRC_SSH" \
    "H=\$(printf '%s' '$b64' | base64 -d 2>/dev/null || printf '%s' '$b64' | base64 --decode 2>/dev/null); sudo -u zimbra /opt/zimbra/bin/zmprov ma '$acct' userPassword \"\$H\"" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] && { echo "   $acct : password hash restored (remote)"; return 0; }
  echo "!! $acct : failed to restore hash remotely. Manual: zmprov ma $acct userPassword \"\$(cat $hashfile)\"" >&2
  return 1
}

do_check(){
  local ok=0
  echo "== Checks / Проверки:"
  [ -x "$IMAPSYNC" ] && echo "  imapsync: ok" || { echo "  imapsync: MISSING"; ok=1; }
  if sshq "sudo -u zimbra /opt/zimbra/bin/zmprov -l gaa >/dev/null 2>&1"; then
    echo "  ssh to $SRC_SSH: ok"
  else
    echo "  ssh to $SRC_SSH: FAILED (configure ssh-copy-id root@$SRC_HOST)"; ok=1
  fi
  LP=$(sudo -u zimbra /opt/zimbra/bin/zmlocalconfig -s zimbra_ldap_password 2>/dev/null)
  [ -n "$LP" ] && echo "  ldap local: ok" || { echo "  ldap local: no zimbra_ldap_password"; ok=1; }
  echo "  users.txt: $(grep -vcE '^[[:space:]]*(#|$)' "$USERS_FILE" 2>/dev/null || echo 0) accounts"
  echo "  jobs: $JOBS"
  return $ok
}

PIDS=(); FAILED=0
_run_limited(){
  local max="$1"; shift
  "$@" </dev/null &
  PIDS+=($!)
  if [ "${#PIDS[@]}" -ge "$max" ]; then
    wait "${PIDS[0]}" || FAILED=1
    [ "${#PIDS[@]}" -gt 1 ] && PIDS=("${PIDS[@]:1}") || PIDS=()
  fi
}
_wait_all(){
  local pid
  [ "${#PIDS[@]}" -eq 0 ] && return 0
  for pid in "${PIDS[@]}"; do
    [ -n "$pid" ] || continue
    wait "$pid" || FAILED=1
  done
  PIDS=()
}

cleanup(){
  local sig="$1" pid b fs fd
  trap - INT TERM
  echo "" >&2
  echo "!! Interrupted by $sig; restoring password hashes..." >&2
  for pid in "${PIDS[@]}"; do [ -n "$pid" ] && kill "$pid" 2>/dev/null || true; done
  while read -r b; do
    [ -n "$b" ] || continue
    fs="$HASHES_SRC/$b.hash"; fd="$HASHES_DST/$b.hash"
    [ -s "$fs" ] && setpw_hash_remote "$b@$SRC_DOMAIN" "$fs" || true
    [ -s "$fd" ] && setpw_hash_local  "$b@$DST_DOMAIN" "$fd" || true
  done < <(read_users)
  exit 130
}
trap 'cleanup INT' INT
trap 'cleanup TERM' TERM

snapshot_one(){
  local b="$1"
  local SRC_ADDR="$b@$SRC_DOMAIN" DST_ADDR="$b@$DST_DOMAIN"
  local fs="$HASHES_SRC/$b.hash" fd="$HASHES_DST/$b.hash" hs hd
  [ -s "$fs" ] && [ -s "$fd" ] && [ "$FORCE" != 1 ] && { echo "  $b : snapshots already exist (use --force to overwrite)"; return 0; }
  hs="$(src_hash "$SRC_ADDR")"
  hd="$(dst_hash "$DST_ADDR")"
  [ -n "$hs" ] && { printf '%s\n' "$hs" > "$fs"; chmod 600 "$fs"; echo "  $SRC_ADDR : hash ok (${#hs} chars)"; } || echo "  $SRC_ADDR : NO HASH"
  [ -n "$hd" ] && { printf '%s\n' "$hd" > "$fd"; chmod 600 "$fd"; echo "  $DST_ADDR : hash ok (${#hd} chars)"; } || echo "  $DST_ADDR : NO HASH"
}
do_snapshot(){
  local b
  FAILED=0; PIDS=()
  while read -r b; do [ -n "$b" ] && _run_limited "$JOBS" snapshot_one "$b"; done < <(read_users)
  _wait_all
  return $FAILED
}

pw_one(){
  local mode="$1" b="$2"
  local SRC_ADDR="$b@$SRC_DOMAIN" DST_ADDR="$b@$DST_DOMAIN"
  local fs="$HASHES_SRC/$b.hash" fd="$HASHES_DST/$b.hash"
  if [ "$mode" = set ]; then
    rzm sp "$SRC_ADDR" "$MASTER_PASSWORD" >/dev/null 2>&1 && echo "  $SRC_ADDR : temporary password set" || echo "  $SRC_ADDR : FAILED"
    lzm sp "$DST_ADDR" "$MASTER_PASSWORD" >/dev/null 2>&1 && echo "  $DST_ADDR : temporary password set" || echo "  $DST_ADDR : FAILED"
  else
    [ -s "$fs" ] && setpw_hash_remote "$SRC_ADDR" "$fs" || echo "  $SRC_ADDR : no hash snapshot"
    [ -s "$fd" ] && setpw_hash_local  "$DST_ADDR" "$fd" || echo "  $DST_ADDR : no hash snapshot"
  fi
}
do_pw(){
  local mode="$1" b
  FAILED=0; PIDS=()
  while read -r b; do [ -n "$b" ] && _run_limited "$JOBS" pw_one "$mode" "$b"; done < <(read_users)
  _wait_all
  return $FAILED
}

sync_user(){
  local b="$1" rc
  local SRC_ADDR="$b@$SRC_DOMAIN" DST_ADDR="$b@$DST_DOMAIN"
  local PASSF="/root/creds/pass.$b.$$"
  printf '%s' "$MASTER_PASSWORD" > "$PASSF"; chmod 600 "$PASSF"
  local A=( "--host1=$SRC_HOST" "--port1=$SRC_PORT" "--ssl1" "--host2=$DST_HOST" "--port2=$DST_PORT" "--ssl2"
      "--user1=$SRC_ADDR" "--passfile1=$PASSF" "--user2=$DST_ADDR" "--passfile2=$PASSF"
      "--authmech1=LOGIN" "--authmech2=LOGIN" "--automap" "--nofoldersizes"
      "--usecache" "--reconnectretry1" "3" "--reconnectretry2" "3"
      "--timeout1" "120" "--timeout2" "120"
      "--sslargs1=SSL_verify_mode=0" "--sslargs2=SSL_verify_mode=0" )
  [ "$DRY" = "1" ] && A+=(--dry)
  echo ">>> [$b] imapsync $SRC_ADDR => $DST_ADDR"
  "$IMAPSYNC" "${A[@]}" --logfile "$LOGDIR/$b.log"
  rc=$?
  rm -f "$PASSF"
  echo "    [$b] rc=$rc (log: $LOGDIR/$b.log)"
  return $rc
}

run_one(){
  local b="$1"
  local SRC_ADDR="$b@$SRC_DOMAIN" DST_ADDR="$b@$DST_DOMAIN"
  local fs="$HASHES_SRC/$b.hash" fd="$HASHES_DST/$b.hash" hs hd
  echo "=================== $b ==================="

  if [ ! -s "$fs" ] || [ ! -s "$fd" ] || [ "$FORCE" = 1 ]; then
    hs="$(src_hash "$SRC_ADDR")"
    hd="$(dst_hash "$DST_ADDR")"
    if [ -n "$hs" ]; then printf '%s\n' "$hs" > "$fs"; chmod 600 "$fs"; else echo "!! $SRC_ADDR : cannot snapshot source hash"; return 1; fi
    if [ -n "$hd" ]; then printf '%s\n' "$hd" > "$fd"; chmod 600 "$fd"; else echo "!! $DST_ADDR : cannot snapshot destination hash"; return 1; fi
  fi

  echo "-- [$b] setting temporary password"
  rzm sp "$SRC_ADDR" "$MASTER_PASSWORD" >/dev/null 2>&1 || echo "   [$b] failed to set temporary password on src"
  lzm sp "$DST_ADDR" "$MASTER_PASSWORD" >/dev/null 2>&1 || echo "   [$b] failed to set temporary password on dst"

  sync_user "$b" || true

  echo "-- [$b] restoring original password hashes"
  [ -s "$fs" ] && { setpw_hash_remote "$SRC_ADDR" "$fs" || echo "   [$b] manual restore on src: zmprov ma $SRC_ADDR userPassword \"\$(cat $fs)\""; }
  [ -s "$fd" ] && { setpw_hash_local  "$DST_ADDR" "$fd" || echo "   [$b] manual restore on dst: zmprov ma $DST_ADDR userPassword \"\$(cat $fd)\""; }
}

do_run(){
  local b
  FAILED=0; PIDS=()
  if [ -n "$ONLYUSER" ]; then
    MATCHED=0
    while read -r b; do [ "$b" = "$ONLYUSER" ] && MATCHED=1; done < <(read_users)
    [ "$MATCHED" = 1 ] || { echo "ERROR: --onlyuser=$ONLYUSER not found in $USERS_FILE" >&2; exit 1; }
  fi
  while read -r b; do [ -n "$b" ] && _run_limited "$JOBS" run_one "$b"; done < <(read_users)
  _wait_all
  echo "Done. Logs: $LOGDIR/  Hashes: $HASHES_ROOT/"
  [ "$FAILED" = 0 ] || { echo "WARNING: some operations failed; inspect logs." >&2; return 1; }
}

case "$DO" in
  --check)     do_check;;
  --snapshot)  do_snapshot;;
  --setmaster) do_pw set;;
  --restore)   do_pw restore;;
  --run)       do_run;;
esac