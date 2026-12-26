#!/bin/sh
# Installs or updates the reconciler and the nightly back-up of OpenKAT on
# vm-openkat. cloud-init runs it on the first boot; a person runs it again, with
# sudo from a checkout of this repository, to update the installed copies
# (deploy-status.json says when one of them is not the one in main, and which:
# a file that is added here also has to be added to outdated in reconcile.sh).
# A copy of Operaton ACC's install.sh (ronl-business-api,
# deployment/operaton-acc/reconciler/install.sh). Design:
# docs/superpowers/specs/2026-11-29-openkat-vm-design.md, 6.5, 6.7 and 6.8.
#
# It creates the system user openkat (in the docker group, which is
# root-equivalent), installs reconcile.sh, ../backup/backup.sh and their units,
# and enables both timers.
#
# Of /opt/openkat it changes these paths, owner openkat, and nothing under them,
# so the back-ups and repo/ stay as they are:
#   /opt/openkat             0755
#   releases/                0755
#   www/                     0755  Caddy's container reads the status from it
#   backups/                 0700  may be a mount that is there already, of root
#   .env                     0600  when it is there
#   hold                     the reconciler has to write it, also one of root
#
# Without .env (or with an empty one) it writes the hold file, "waiting for
# secrets", so no run deploys. It never replaces or removes a hold file: that is
# for a person, also once .env is there. The first boot writes one of its own before
# this when the data disk was used before (../provision/cloud-init.yaml).
#
# It refuses a .env or hold file that is a symlink: what it does to them would
# reach what they point at. A timer that a person disabled is enabled again, and
# the output says so.
#
# Safe while a run of the reconciler or the back-up is busy: each file is written
# next to its place and renamed over it, so a shell that runs a script keeps the
# one it opened; only the timers are enabled, no unit is stopped or restarted.
#
# Env: OKAT_PREFIX (default empty) puts every path under it, for the tests.
set -eu
umask 022

p=${OKAT_PREFIX:-}
here=$(cd "$(dirname "$0")" && pwd)
backup=$here/../backup
user=openkat
root=$p/opt/openkat
hold=$root/hold
lib=$p/usr/local/lib/openkat
units=$p/etc/systemd/system

if [ -z "$p" ] && [ "$(id -u)" -ne 0 ]; then
  echo "run as root: sudo sh $0" >&2
  exit 1
fi
missing=""
for c in docker jq git curl flock; do
  command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
done
if [ -n "$missing" ]; then
  echo "missing:$missing; install what is missing, then run this again. Nothing was changed." >&2
  exit 1
fi
for f in "$here/reconcile.sh" "$here/openkat-reconcile.service" "$here/openkat-reconcile.timer" \
  "$backup/backup.sh" "$backup/openkat-backup.service" "$backup/openkat-backup.timer"; do
  if [ ! -f "$f" ]; then
    echo "$f is missing: run this from a whole checkout. Nothing was changed." >&2
    exit 1
  fi
done
for f in "$root/.env" "$hold"; do
  if [ -L "$f" ]; then
    echo "$f is a symlink: put the file itself there. Nothing was changed." >&2
    exit 1
  fi
done

if ! getent passwd "$user" >/dev/null; then
  useradd --system --create-home --home-dir /var/lib/openkat --shell /usr/sbin/nologin "$user"
fi
usermod -aG docker "$user"

install -d -m 0755 "$root" "$root/releases" "$root/www"
install -d -m 0700 "$root/backups"
chown "$user:$user" "$root" "$root/releases" "$root/www" "$root/backups"
if [ -f "$root/.env" ]; then
  chown "$user:$user" "$root/.env"
  chmod 0600 "$root/.env"
fi
# Before anything is enabled: the first run must find it.
# set -C: a hold file that is there, or appears now, is left as it is.
if [ ! -s "$root/.env" ]; then
  if (set -C && printf 'waiting for secrets\n' >"$hold") 2>/dev/null; then
    echo "$root/.env is missing: wrote $hold. Put the secrets there, owner $user and mode 0600" \
      "(or run this script again afterwards, which sets both), then remove the hold file."
  elif [ ! -e "$hold" ]; then
    echo "$hold could not be written" >&2
    exit 1
  fi
fi
if [ -f "$hold" ]; then chown "$user:$user" "$hold"; fi

tmp=""
trap '[ -z "$tmp" ] || rm -f "$tmp"' EXIT

# put <mode> <source> <target>: copied next to the target and renamed over it.
put() {
  tmp=$(mktemp "$3.XXXXXX")
  cat "$2" >"$tmp"
  chmod "$1" "$tmp"
  mv -f "$tmp" "$3"
  tmp=""
}

# Before the units are copied: on a first install there is none to be disabled.
off=""
for t in openkat-reconcile.timer openkat-backup.timer; do
  [ "$(systemctl is-enabled "$t" 2>/dev/null || true)" != disabled ] || off="$off $t"
done

install -d -m 0755 "$lib"
mkdir -p "$units"
put 0755 "$here/reconcile.sh" "$lib/reconcile.sh"
put 0755 "$backup/backup.sh" "$lib/backup.sh"
put 0644 "$here/openkat-reconcile.service" "$units/openkat-reconcile.service"
put 0644 "$here/openkat-reconcile.timer" "$units/openkat-reconcile.timer"
put 0644 "$backup/openkat-backup.service" "$units/openkat-backup.service"
put 0644 "$backup/openkat-backup.timer" "$units/openkat-backup.timer"

systemctl daemon-reload
systemctl enable --now openkat-reconcile.timer openkat-backup.timer
for t in $off; do
  echo "$t was disabled and is enabled again. To keep it off: sudo systemctl disable --now $t"
done
echo "installed; the first run follows within about a minute: sudo journalctl -u openkat-reconcile.service"
