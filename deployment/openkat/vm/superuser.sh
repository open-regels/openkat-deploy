#!/bin/sh
# superuser.sh: creates the product owner's OpenKAT account, with Django's
# `createsuperuser --noinput` in the rocky container. `owner.sh send superuser`
# sends it, once OpenKAT runs. Design:
# docs/superpowers/specs/2026-11-29-openkat-vm-design.md, 6.4.
#
# Runs as root through `az vm run-command`.
# Env: SUPERUSER_EMAIL, SUPERUSER_NAME, SUPERUSER_PASSWORD (at least 24
# characters, one line). OKAT_LOCK_WAIT (60 seconds) is how long it waits for the
# reconciler. OKAT_PREFIX (default empty) puts every path under it, OKAT_USER
# (only with a prefix) is the user that stands in for openkat, for the tests.
#
# Refuses unless state.json says that the release is running. It holds the
# reconciler's lock, so no deploy or back-up stops rocky under the command; a run
# of the reconciler that starts meanwhile leaves, and the next one follows within
# two minutes.
#
# The password goes to the container through the environment only: `-e` with the
# name, never the value, and docker runs as openkat with PATH, HOME and that one
# variable. Azure keeps the output, and Rocky logs the address of the account it
# makes: on success only a line of this script's own is printed; on failure the
# last lines of the command, with the password, the e-mail address and the name
# replaced, the last two in any case (Rocky lower-cases the address). After a
# time-out nothing of the command: it may end halfway a value, which would not be
# recognised. Ends with the line DONE on success only.
#
# With --noinput Django does not apply Rocky's password rules (12 characters at
# least), hence the check here. An account that exists is not changed.
set -eu
LC_ALL=C
export LC_ALL

email=${SUPERUSER_EMAIL:-}
name=${SUPERUSER_NAME:-}
# Not exported from here on, also when the caller exports these names: only
# docker gets the password, which the output of the command may hold.
unset password out
password=${SUPERUSER_PASSWORD:-}
unset SUPERUSER_PASSWORD

p=${OKAT_PREFIX:-}
[ -n "$p" ] || PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
user=openkat
[ -z "$p" ] || user=${OKAT_USER:-openkat}
lock_wait=${OKAT_LOCK_WAIT:-60}
root=$p/opt/openkat
state_file=$root/state.json
lock=$root/reconcile.lock

die() {
  echo "superuser: $1" >&2
  exit 1
}

[ -n "$p" ] || [ "$(id -u)" -eq 0 ] || die "run as root"

# plain <variable name> <value>: an argument of createsuperuser.
plain() {
  case $2 in
  '') die "$1 is missing or empty" ;;
  -*) die "$1 starts with -" ;;
  *[[:cntrl:]]*) die "$1 holds a control character" ;;
  esac
}
plain SUPERUSER_EMAIL "$email"
plain SUPERUSER_NAME "$name"
[ -n "$password" ] || die "SUPERUSER_PASSWORD is missing or empty"
[ "${#password}" -ge 24 ] || die "SUPERUSER_PASSWORD is shorter than 24 characters"
# In the C locale: space to ~, so that 24 bytes are 24 characters.
case $password in
*[![:print:]]*) die "SUPERUSER_PASSWORD must be printable ASCII (letters, digits, punctuation and spaces)" ;;
esac

[ -d "$root" ] || die "$root is missing: run reconciler/install.sh first"
[ "$(stat -c %U "$root")" = "$user" ] || die "$root does not belong to $user: run reconciler/install.sh first"

# Opened for reading: it is never created here, because one that root made would
# be closed to the reconciler.
[ -f "$lock" ] || die "OpenKAT is not running: the reconciler has not run yet"
exec 9<"$lock"
flock -w "$lock_wait" 9 || die "the reconciler or the back-up is busy (waited ${lock_wait}s): try again"

[ -f "$state_file" ] || die "OpenKAT is not running: there is no state.json"
state=$(jq -r 'if .state == "running" and .nightly_busy then "broken" else .state // "unknown" end' \
  "$state_file") || die "state.json cannot be read"
[ "$state" = running ] ||
  die "OpenKAT is not running (state: $state). Try again when deploy-status.json says running"

home=$(getent passwd "$user" | cut -d: -f6)

# create: docker compose exec as openkat, with PATH, HOME and the password only.
# It runs in a subshell, which loses every other variable first; a value of the
# caller's environment would also win over --env-file. The command is made before
# that, as positional parameters, which are no variables: a caller that exports
# one of this script's names would have it removed too.
create() (
  # openkat may not be able to read the directory run-command starts in. Before
  # the variables go: cd sets OLDPWD.
  cd /
  set -- docker compose -p openkat -f "$root/current/compose.yml" --env-file "$root/.env" \
    exec -T -e DJANGO_SUPERUSER_PASSWORD rocky python3 manage.py createsuperuser --noinput \
    --email "$email" --full_name "$name"
  # setpriv keeps the environment, and with --init-groups adds the docker group.
  if [ "$(id -un)" != "$user" ]; then
    set -- setpriv --reuid="$user" --regid="$(id -g "$user")" --init-groups -- "$@"
  fi
  set -- "$home" "$password" "$@"
  # The names are single words.
  # shellcheck disable=SC2013
  for v in $(awk 'BEGIN { for (k in ENVIRON) if (k ~ /^[A-Za-z_][A-Za-z0-9_]*$/) print k }'); do
    [ "$v" = PATH ] || unset "$v"
  done
  # Docker reads its client settings from HOME; the caller's may be closed to it.
  export HOME="$1"
  export DJANGO_SUPERUSER_PASSWORD="$2"
  shift 2
  exec timeout -k 10 120 "$@" </dev/null 2>&1
)

rc=0
out=$(create) || rc=$?

if [ "$rc" -eq 0 ]; then
  echo "superuser: the account was created"
  echo DONE
  exit 0
fi

case $rc in
124 | 137) die "createsuperuser did not finish in time (exit $rc): the account may exist. Try to sign in before you run this again" ;;
esac

# Replaced before anything is cut off, which could leave half of a value. awk
# reads the values from the environment: an argument would show in `ps`. Built up
# from left to right, so a value that is part of "[redacted]" does not loop. The
# longer of address and name goes first: it may hold the other.
# run-command returns the last 4 KB only.
printf '%s\n' "$out" | secret="$password" address="$email" full_name="$name" awk '
  function hide(line, s, any_case,    before, at) {
    if (any_case) s = tolower(s)
    before = ""
    while ((at = index(any_case ? tolower(line) : line, s)) > 0) {
      before = before substr(line, 1, at - 1) "[redacted]"
      line = substr(line, at + length(s))
    }
    return before line
  }
  BEGIN {
    first = ENVIRON["address"]
    second = ENVIRON["full_name"]
    if (length(second) > length(first)) { first = second; second = ENVIRON["address"] }
  }
  { print hide(hide(hide($0, ENVIRON["secret"], 0), first, 1), second, 1) }' | tail -n 15 | tail -c 2000

case $out in
*"That email is already taken"*) die "a user with this e-mail address already exists: nothing changed" ;;
esac
die "createsuperuser failed (exit $rc)"
