#!/bin/sh
# hold.sh: writes or removes /opt/openkat/hold. While it exists the reconciler
# deploys nothing. `owner.sh hold "<reason>"` and `owner.sh release` send it.
# Design: docs/superpowers/specs/2026-11-29-openkat-vm-design.md, 6.4 and 6.5.
#
# Runs as root through `az vm run-command`, which sets no variable for an empty
# parameter: so what is asked is named, and nothing follows from what is missing.
# Env:
#   HOLD_ACTION  hold     writes the hold file, owner openkat, 0644
#                release  removes it
#   HOLD_REASON  with hold: one line of at most 200 characters, not only spaces.
#                Not with release.
#   HOLD_FORCE   with release: yes removes it also when state.json holds
#                migration_risk or site_open, or cannot be read.
# OKAT_PREFIX (default empty) puts every path under it, OKAT_USER (only with a
# prefix) is the user that stands in for openkat, for the tests.
#
# The reconciler writes the hold file itself after a failed upgrade and when the
# site was open, so the reason that is replaced or removed is printed, each line
# behind "| ".
#
# A hold does not stop a run that is busy: it finishes first, and the output says
# so when the lock is taken.
#
# migration_risk says that a release may have changed the data. Releasing the hold
# then:
#   after a deploy that failed   starts nothing by itself: that release is on the
#                                failed list, and one with other images is
#                                refused. A newer one with the same images would
#                                be deployed, on data that may be half migrated.
#   after an upgrade that was    the release is not on the failed list: the next
#   cut off (killed, a reboot)   run deploys it again, on such data.
# So a person restores and adopts first (see the runbook). site_open is there
# only while stopping an open site failed. After a stop that worked only the hold
# file says why: released, the reconciler starts that release again, and stops it
# once more when it is still open.
#
# Ends with the line DONE on success only.
set -eu
LC_ALL=C
export LC_ALL

action=${HOLD_ACTION:-}
reason=${HOLD_REASON:-}
p=${OKAT_PREFIX:-}
[ -n "$p" ] || PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
user=openkat
[ -z "$p" ] || user=${OKAT_USER:-openkat}
root=$p/opt/openkat
hold=$root/hold
state_file=$root/state.json
lock=$root/reconcile.lock

die() {
  echo "hold: $1" >&2
  exit 1
}

[ -n "$p" ] || [ "$(id -u)" -eq 0 ] || die "run as root"
case $action in
hold)
  case $reason in
  *[[:cntrl:]]*) die "HOLD_REASON must be one line without control characters" ;;
  *[![:space:]]*) ;;
  *) die "HOLD_ACTION=hold needs a HOLD_REASON" ;;
  esac
  [ "${#reason}" -le 200 ] || die "HOLD_REASON is longer than 200 characters"
  ;;
release)
  [ -z "$reason" ] || die "HOLD_ACTION=release takes no HOLD_REASON: nothing changed"
  ;;
*) die "HOLD_ACTION must be hold or release" ;;
esac
[ -d "$root" ] || die "$root is missing: run reconciler/install.sh first"
[ "$(stat -c %U "$root")" = "$user" ] || die "$root does not belong to $user: run reconciler/install.sh first"
[ ! -L "$hold" ] || die "$hold is a symlink: nothing changed"
[ ! -e "$hold" ] || [ -f "$hold" ] || die "$hold is not a file: nothing changed"

# show_old: the reason that is there, without control characters and not long.
# Marked, so that no line of it is taken for one of this script's, such as DONE.
show_old() {
  echo "$1:"
  head -c 600 "$hold" | tr -d '\000-\011\013-\037\177' | awk '{ print "| " $0 }'
}

if [ "$action" = release ]; then
  if [ ! -e "$hold" ]; then
    echo "there is no hold file: nothing to remove"
    echo DONE
    exit 0
  fi
  risk=""
  if [ -e "$state_file" ]; then
    # -s: an empty file is no object either, and counts as a risk.
    risk=$(jq -r -s 'if length == 1 and (.[0] | type) == "object" then .[0] else error("no object") end
      | [if .migration_risk then "migration_risk of release \(.migration_risk.release // "unknown")" else empty end,
         if .site_open then "site_open of release \(.site_open)" else empty end]
      | join(" and ")' "$state_file") || risk="state.json that cannot be read (release unknown)"
    risk=$(printf '%s' "$risk" | tr -cd 'A-Za-z0-9_.() -' | head -c 200)
  fi
  if [ -n "$risk" ]; then
    if [ "${HOLD_FORCE:-}" != yes ]; then
      show_old "the hold reason is"
      die "there is $risk: a failed upgrade may have changed the data (restore and adopt first, see the runbook), or the site may still be open. The hold file stays; HOLD_FORCE=yes removes it"
    fi
    echo "HOLD_FORCE=yes overrides: $risk"
  fi
  show_old "removing the hold file, its reason was"
  rm -f "$hold"
  echo DONE
  exit 0
fi

tmp=""
trap '[ -z "$tmp" ] || rm -f "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
[ ! -e "$hold" ] || show_old "replacing the hold reason"
tmp=$(mktemp "$root/hold.tmp.XXXXXX")
printf '%s\n' "$reason" >"$tmp"
chmod 0644 "$tmp"
# The reconciler writes over it when it has to.
chown "$(stat -c %u:%g "$root")" "$tmp"
mv -f "$tmp" "$hold"
tmp=""
echo "written: $hold"
# Only looked at, and never created: a lock file that root made would be closed
# to the reconciler.
if [ -f "$lock" ]; then
  exec 9<"$lock"
  flock -n 9 || echo "a run is busy and will finish first: the hold counts from the next one"
  exec 9<&-
fi
echo DONE
