#!/bin/sh
# secrets.sh: writes /opt/openkat/.env (see ../.env.example), the secrets that
# exist on the VM only. `owner.sh send secrets` sends it, after install.sh ran.
# A counterpart of Operaton ACC's vm/secrets.sh, but every secret is made here,
# with `openssl rand -hex 25` as OpenKAT's `make env` does: nobody needs to know
# one, and none leaves the VM. Design:
# docs/superpowers/specs/2026-11-29-openkat-vm-design.md, 6.4.
#
# Runs as root through `az vm run-command`. No input.
# Env: OKAT_PREFIX (default empty) puts every path under it, OKAT_USER (only with
# a prefix) is the user that stands in for openkat, for the tests.
#
# An existing .env is never changed, not even an empty or incomplete one: the
# data volumes keep the passwords of their first start. When keys are missing or
# empty (also: only spaces) it names them and fails, and so it does when the
# owner or the mode is not what install.sh sets. .env is made next to its place,
# 0600 from the start, and gets its name only when it is whole. One run at a
# time: it locks /opt/openkat itself, which makes no file, and only then removes
# what a killed run left.
#
# The hold file stays: hold.sh with HOLD_ACTION=release removes it.
#
# Prints no secret, and hands none to another process as an argument. Its output
# is kept by Azure. Ends with the line DONE on success only.
set -eu
umask 077
LC_ALL=C
export LC_ALL

p=${OKAT_PREFIX:-}
[ -n "$p" ] || PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
user=openkat
[ -z "$p" ] || user=${OKAT_USER:-openkat}
root=$p/opt/openkat
env_file=$root/.env

# The keys of ../.env.example.
KEYS='POSTGRES_PASSWORD RABBITMQ_DEFAULT_USER RABBITMQ_DEFAULT_PASS QUEUE_URI
BYTES_USERNAME BYTES_PASSWORD BYTES_SECRET SECRET_KEY ROCKY_DB_PASSWORD
KATALOGUS_DB_PASSWORD KATALOGUS_DB_URI BYTES_DB_PASSWORD BYTES_DB_URI
SCHEDULER_DB_PASSWORD SCHEDULER_DB_URI'

die() {
  echo "secrets: $1" >&2
  exit 1
}

hold_note() {
  [ ! -e "$root/hold" ] ||
    echo "the hold file stays, so nothing is deployed yet: hold.sh with HOLD_ACTION=release (owner.sh release) removes it"
}

[ -n "$p" ] || [ "$(id -u)" -eq 0 ] || die "run as root"
[ -d "$root" ] || die "$root is missing: run reconciler/install.sh first"
[ "$(stat -c %U "$root")" = "$user" ] || die "$root does not belong to $user: run reconciler/install.sh first"

exec 8<"$root"
flock -n 8 || die "another run of secrets.sh is busy: nothing changed"
# Left by a run that was killed: they hold secrets.
rm -f "$root"/.env.tmp.*

[ ! -L "$env_file" ] || die "$env_file is a symlink: nothing changed"

if [ -e "$env_file" ]; then
  [ -f "$env_file" ] || die "$env_file is not a file: nothing changed"
  missing=""
  for key in $KEYS; do
    # The last line of a key counts, as for compose.
    value=$(sed -n "s/^$key=//p" "$env_file" | tail -n 1)
    case $value in
    \"*\" | \'*\')
      value=${value#?}
      value=${value%?}
      ;;
    esac
    case $value in
    *[![:space:]]*) ;;
    *) missing="$missing $key" ;;
    esac
  done
  [ -z "$missing" ] ||
    die "$env_file exists but has no value for:$missing. Nothing changed. Before the first start, remove the file and run this again; after it, put the values back"
  [ "$(stat -c %U "$env_file")" = "$user" ] ||
    die "$env_file does not belong to $user: run reconciler/install.sh. Nothing changed"
  mode=$(stat -c %a "$env_file")
  [ "$mode" = 600 ] || die "$env_file has mode $mode, not 600: run reconciler/install.sh. Nothing changed"
  echo "$env_file exists and has every key: nothing changed"
  hold_note
  echo DONE
  exit 0
fi

tmp=""
trap '[ -z "$tmp" ] || rm -f "$tmp"' EXIT
trap 'exit 1' HUP INT TERM

# random: 50 hex characters, safe in a URI and in a compose env file as they are.
random() {
  r=$(openssl rand -hex 25) || return 1
  case $r in *[!0-9a-f]*) return 1 ;; esac
  [ "${#r}" -eq 50 ] || return 1
  printf '%s' "$r"
}

new() {
  random || die "openssl gave no random value: nothing written"
}

postgres=$(new)
queue=$(new)
bytes_login=$(new)
bytes_secret=$(new)
secret_key=$(new)
rocky_db=$(new)
katalogus_db=$(new)
bytes_db=$(new)
scheduler_db=$(new)

# The login names are fixed. The reconciler and the back-up replace every value of
# .env in what they publish, so a name must not be a word they use (openkat is).
queue_user=kat_queue_user
bytes_user=kat_bytes_user

tmp=$(mktemp "$root/.env.tmp.XXXXXX")
{
  echo "# Written by vm/secrets.sh. The names are those of .env.example."
  # printf is the shell's own: no value is an argument of a process.
  printf '%s=%s\n' \
    POSTGRES_PASSWORD "$postgres" \
    RABBITMQ_DEFAULT_USER "$queue_user" \
    RABBITMQ_DEFAULT_PASS "$queue" \
    QUEUE_URI "amqp://$queue_user:$queue@rabbitmq:5672/kat" \
    BYTES_USERNAME "$bytes_user" \
    BYTES_PASSWORD "$bytes_login" \
    BYTES_SECRET "$bytes_secret" \
    SECRET_KEY "$secret_key" \
    ROCKY_DB_PASSWORD "$rocky_db" \
    KATALOGUS_DB_PASSWORD "$katalogus_db" \
    KATALOGUS_DB_URI "postgresql://katalogus_app:$katalogus_db@postgres:5432/katalogus" \
    BYTES_DB_PASSWORD "$bytes_db" \
    BYTES_DB_URI "postgresql://bytes_app:$bytes_db@postgres:5432/bytes" \
    SCHEDULER_DB_PASSWORD "$scheduler_db" \
    SCHEDULER_DB_URI "postgresql://scheduler_app:$scheduler_db@postgres:5432/scheduler"
} >"$tmp"
# The reconciler reads .env as openkat.
chown "$(stat -c %u:%g "$root")" "$tmp"
# Not mv: a .env that appeared in the meantime is not replaced.
ln "$tmp" "$env_file" || die "$env_file could not be written"
rm -f "$tmp"
tmp=""
echo "written: $env_file"
hold_note
echo DONE
