#!/bin/sh
# The nightly back-up of OpenKAT on vm-openkat: stops OpenKAT for a few minutes,
# copies its data, and starts it again. Run at 03:00 UTC by openkat-backup.timer,
# as the openkat user; by hand: sudo -u openkat /usr/local/lib/openkat/backup.sh
# Design: docs/superpowers/specs/2026-11-29-openkat-vm-design.md, 6.7. The steps
# are those of the snapshot in ../reconciler/reconcile.sh, copied, not shared.
#
# Env (defaults):
#   OKAT_ROOT             /opt/openkat
#   OKAT_LOCK_WAIT        1800 seconds to wait for a run of the reconciler
#   OKAT_HEALTH_TIMEOUT   600  seconds PostgreSQL, and at the end everything, may
#                              take to come up
#   OKAT_DUMP_TIMEOUT     1200 seconds pg_dumpall may take
#   OKAT_ARCHIVE_TIMEOUT  1800 seconds each of the two archives may take
#   OKAT_KEEP_NIGHTLY     7
# openkat-backup.service adds these up: raising one means raising its limit too.
#
# A back-up is backups/nightly/<UTC date>/ with postgres.sql, xtdb-data.tgz,
# bytes-data.tgz, .env, and the release that wrote the data, which a restore needs:
# its compose.yml, and its id in the file release. It is made in
# backups/nightly/.unfinished and gets its name only when all six are complete and
# on disk, so a directory with a date is a whole back-up. One that exists is never
# replaced: a second run on the same day does nothing. The newest
# $OKAT_KEEP_NIGHTLY are kept; older ones go only after a run in which everything
# went well.
#
# It works with the release that ran last, by state.json. Not by the link
# `current`: the reconciler moves that after it has recorded a release, so it can
# be behind. It never pulls an image, recreates a container, deploys, or writes or
# removes the hold file. It starts exactly the services that it stopped, also under
# a hold file: one that was stopped already stays stopped. A service that a person
# stops while the back-up runs is started again: it ran when the back-up began.
# PostgreSQL has to run for the dump; when it did not, it is stopped again.
#
# It holds the reconciler's lock, so the two never run at once. When a run is busy
# for longer than $OKAT_LOCK_WAIT it gives up and changes nothing, state.json
# included, which only the holder of the lock may write; the reconciler's status
# warns when no back-up was tried for more than 26 hours.
#
# It changes nothing, and fails, when OpenKAT is not in an ordinary state: a
# snapshot or an earlier back-up was cut off, OpenKAT is down, a failed upgrade may
# have changed the data, or the site was open and could not be stopped
# (snapshot_busy, nightly_busy, down, migration_risk, site_open in state.json).
#
# Before the first stop it writes nightly_busy, the services it is about to stop,
# to state.json. It starts them again on every exit it survives. When it does not
# (kill -9, a reboot), the reconciler's next run does (after_nightly there).
# nightly_busy goes when all of them run again.
#
# last_nightly in state.json is {at, result, error}, published by the reconciler:
#   result  "complete": the back-up of that night is whole; "failed": there is none
#   error   what went wrong, null when nothing did. A complete back-up can have
#           one: OpenKAT did not come back up as it should
# It says "failed", cut off, from before the first stop until the outcome is known.
#
# .env holds every secret. Nothing in it goes to the output or state.json: the
# output of the commands run is shown with every value in .env replaced.
#
# Exit: 0 when the back-up is complete, or was already there, and OpenKAT is up as
#       before; 1 when not; 2 on bad usage.

# The single-quoted programs passed to jq are jq, whose $names are jq
# variables (--arg), not shell expansions. leave and what it calls run from a trap.
# shellcheck disable=SC2016,SC2317,SC2329
set -eu
umask 077

usage() {
  echo "usage: $0   (settings: see the top of the script)" >&2
  exit 2
}
[ $# -eq 0 ] || usage

# Run by hand, `compose exec` would read from the terminal, and be stopped for it:
# `timeout` puts it in the background.
exec </dev/null

dir=${OKAT_ROOT:-/opt/openkat}
lock_wait=${OKAT_LOCK_WAIT:-1800}
health_timeout=${OKAT_HEALTH_TIMEOUT:-600}
dump_timeout=${OKAT_DUMP_TIMEOUT:-1200}
archive_timeout=${OKAT_ARCHIVE_TIMEOUT:-1800}
keep=${OKAT_KEEP_NIGHTLY:-7}
for n in "$lock_wait" "$health_timeout" "$dump_timeout" "$archive_timeout" "$keep"; do
  case $n in '' | *[!0-9]*) usage ;; esac
done
[ "$keep" -ge 1 ] || usage

state_file=$dir/state.json
nightly=$dir/backups/nightly
unfinished=$nightly/.unfinished # a back-up that is being made
removing=$nightly/.removing     # one that is being deleted
project=openkat
query_limit=60 # seconds for a question to docker
stop_limit=300 # seconds for a stop

said=""     # why it failed
ran=""      # the services that ran, which are stopped and started again
busy=no     # whether nightly_busy was written, so that they have to be started
complete=no # whether the back-up has its name
there=no    # whether today's was there already

if ! exec 9>"$dir/reconcile.lock"; then exit 1; fi
if ! flock -w "$lock_wait" 9; then
  echo "a run of the reconciler held the lock for ${lock_wait}s: no back-up made, nothing changed" >&2
  exit 1
fi

rm -rf "$dir"/.nightly.* # left by a back-up that was killed; the lock is ours now
work=$(mktemp -d "$dir/.nightly.XXXXXX")
: >"$work/out" # the raw output of the commands run

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# fail <why>: end the back-up; leave does the rest.
fail() {
  said=$*
  exit 1
}

# jget <filter>: a value from state.json, empty when null.
jget() { jq -r "($1) // empty" "$state_file"; }

# jset [jq options] <filter>: update state.json atomically; left as it is when jq
# cannot write the new one (a full disk), or the new one is empty.
jset() {
  jq "$@" "$state_file" >"$state_file.tmp" 2>>"$work/out" &&
    [ -s "$state_file.tmp" ] && chmod 0644 "$state_file.tmp" && mv -f "$state_file.tmp" "$state_file"
}

# bounded <seconds> <command...>: killed when it does not end within 10 seconds
# after its time limit.
bounded() { timeout -k 10 "$@"; }

# compose <seconds> <args...>: docker compose for the release that runs.
compose() {
  t=$1
  shift
  bounded "$t" docker compose -p "$project" -f "$file" --env-file "$dir/.env" "$@"
}

# no_archiver: remove the archive container, which outlives its docker client.
no_archiver() { bounded "$query_limit" docker rm -f openkat-nightly >/dev/null 2>&1 || true; }

# running: the services with a container that runs, one per line, into
# $work/running; fails when compose cannot be asked.
running() {
  compose "$query_limit" ps --format json >"$work/ps" 2>>"$work/out" &&
    jq -r -s 'flatten | map(.Service) | unique[]' "$work/ps" >"$work/running" 2>>"$work/out"
}

# whole <directory>: whether it holds a whole back-up.
whole() {
  [ -s "$1/postgres.sql" ] && [ -s "$1/xtdb-data.tgz" ] && [ -s "$1/bytes-data.tgz" ] &&
    [ -s "$1/.env" ] && [ -s "$1/compose.yml" ] && [ -s "$1/release" ]
}

# whole_ones: the whole back-ups, newest first, one date per line.
whole_ones() {
  for d in "$nightly"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]; do
    if whole "$d"; then printf '%s\n' "${d##*/}"; fi
  done | sort -r
}

# show: the raw output, with every value in .env replaced, also a line there that
# is no setting. Shows nothing when that cannot be done.
show() {
  [ -s "$work/out" ] || return 0
  if [ -e "$dir/.env" ]; then
    sed 's/^[A-Za-z_][A-Za-z0-9_]*=//' "$dir/.env" | sed "s/^[\"']//; s/[\"']\$//" |
      jq -R -s 'split("\n") | map(select(length >= 4)) | sort_by(-length)' >"$work/secrets" || return 1
  else
    echo '[]' >"$work/secrets"
  fi
  jq -R -s -j --slurpfile s "$work/secrets" \
    'reduce $s[0][] as $x (.; split($x) | join("[redacted]"))' "$work/out" >&2
}

# bring_back: start what this back-up stopped, and nothing else. What did not come
# back goes in $not_back; $unwell says that all run, but not all are healthy.
#   --no-deps       or a dependency that a person stopped would start too; the
#                   order among the services named is kept. `start` has no such
#                   option, and starts dependencies
#   --no-recreate   the containers stay the ones they were
bring_back() {
  not_back=""
  unwell=""
  if [ -n "$ran" ]; then
    # Service names are [a-z0-9_-]: split on purpose, one argument each.
    # shellcheck disable=SC2086
    compose "$((health_timeout + 60))" up -d --no-deps --no-recreate --pull never \
      --wait --wait-timeout "$health_timeout" $ran >>"$work/out" 2>&1 ||
      unwell="OpenKAT was started again, but its services were not all healthy within $health_timeout seconds"
  fi
  case " $ran " in
  *" postgres "*) ;;
  *) compose "$stop_limit" stop postgres >>"$work/out" 2>&1 || true ;;
  esac
  running || : >"$work/running"
  for s in $ran; do
    grep -qxF "$s" "$work/running" || not_back="$not_back${not_back:+, }$s"
  done
  [ -z "$not_back" ]
}

# leave: on every exit once the lock is held.
leave() {
  rc=$?
  set +e
  # A second signal does not break this off. Ignored, not caught with ':': in an
  # EXIT trap, dash gives a command during which a caught signal arrived the exit
  # status of the script, here often 0, so one that was killed would read as done.
  # A command under `timeout` still gets the signal.
  trap '' HUP INT TERM
  if [ "$complete" = no ]; then
    [ "$rc" -eq 0 ] || said=${said:-"a command failed unexpectedly (output in the journal)"}
    # First the room it takes: a full disk also stops PostgreSQL and state.json.
    if [ "$busy" = yes ]; then
      no_archiver
      rm -rf "$unfinished"
    fi
  fi
  if [ "$busy" = yes ]; then
    if bring_back; then
      gone=nightly_busy
      [ -z "$unwell" ] || said="${said:+$said; }$unwell"
    else
      gone=none
      said="${said:+$said; }OpenKAT did not come back up: $not_back; the reconciler tries again"
    fi
  else
    gone=none
  fi
  result=failed
  [ "$complete" = no ] || result=complete
  # What last_nightly says of a back-up that was there already still holds.
  if [ "$there" = no ] && { [ "$rc" -ne 0 ] || [ "$busy" = yes ]; }; then
    if [ -s "$state_file" ]; then
      # When this fails nightly_busy stays: the reconciler starts what runs already.
      jset --arg at "$(now)" --arg r "$result" --arg e "$said" --arg gone "$gone" '
        .last_nightly = {at: $at, result: $r, error: (if $e == "" then null else $e end)}
        | del(.[$gone])' || said="${said:+$said; }writing state.json failed"
    fi
  fi
  if [ "$complete" = yes ] && [ -z "$said" ]; then prune || said="deleting old back-ups failed"; fi
  show || echo "the output of the commands is not shown: .env could not be taken out of it" >&2
  if [ -n "$said" ]; then
    if [ "$there" = yes ]; then
      echo "the back-up of $today is already there, and no new back-up is possible: $said" >&2
    else
      echo "nightly back-up $result: $said" >&2
    fi
    rc=1
  elif [ "$complete" = yes ]; then
    echo "nightly back-up complete: $nightly/$today"
  fi
  rm -rf "$work"
  exit "$rc"
}

# prune: drop all but the newest $keep whole back-ups, never the one just made.
# Renamed first, so that a date never names half a back-up.
prune() {
  whole_ones | tail -n +"$((keep + 1))" | while read -r d; do
    [ "$d" != "$today" ] || continue
    rm -rf "$removing" && mv -T "$nightly/$d" "$removing" && rm -rf "$removing" || exit 1
  done
}

# told: a signal: systemd's time limit, a shutdown, or a person. What was stopped
# is started, within the TimeoutStopSec of the unit.
told() {
  health_timeout=60
  said="it was told to stop (a time limit, a shutdown or a person)"
  exit 1
}
trap leave EXIT
trap told HUP INT TERM

# take: stop everything and write the three files into $unfinished.
take() {
  names=$(printf '%s\n' "$ran" | tr ' ' '\n' | grep -vx postgres) || names=""
  # Without a name `stop` would stop all.
  if [ -n "$names" ]; then
    # Split on purpose, see bring_back.
    # shellcheck disable=SC2086
    compose "$stop_limit" stop $names >>"$work/out" 2>&1 || fail "stopping the services failed (output in the journal)"
  fi
  running || fail "compose ps failed after the stop (output in the journal)"
  if grep -qvx postgres "$work/running"; then fail "something besides PostgreSQL is still running after the stop"; fi
  # It runs, unless a person stopped it.
  compose "$((health_timeout + 60))" up -d --no-deps --no-recreate --pull never \
    --wait --wait-timeout "$health_timeout" postgres >>"$work/out" 2>&1 ||
    fail "PostgreSQL did not come up for the dump (output in the journal)"
  sql=$unfinished/postgres.sql
  compose "$dump_timeout" exec -T postgres sh -c 'pg_dumpall -U "$POSTGRES_USER"' >"$sql" 2>>"$work/out" || {
    # Ends a pg_dumpall that outlived its client.
    compose "$stop_limit" stop postgres >>"$work/out" 2>&1 || true
    fail "the database dump failed or took longer than $dump_timeout seconds (output in the journal)"
  }
  [ -s "$sql" ] || fail "the database dump is empty"
  # pg_dumpall ends with this line; without it the end was lost on the way.
  tail -n 5 "$sql" | grep -q '^-- PostgreSQL database cluster dump complete' || fail "the database dump is not complete"
  if ! compose "$stop_limit" stop postgres >>"$work/out" 2>&1 || ! running || [ -s "$work/running" ]; then
    fail "stopping PostgreSQL failed (output in the journal)"
  fi
  for v in xtdb-data bytes-data; do
    # Root in the container, to read every file; the directory is ours, so the
    # archives can be deleted, and 0700, so nobody else reads them.
    no_archiver
    bounded "$archive_timeout" docker run --rm --pull never --name openkat-nightly --network none \
      -v "${project}_$v:/v:ro" -v "$unfinished:/out" "$image" tar -C /v -czf "/out/$v.tgz" . >>"$work/out" 2>&1 ||
      fail "the archive of $v failed or took longer than $archive_timeout seconds (output in the journal)"
    [ -s "$unfinished/$v.tgz" ] || fail "the archive of $v is empty"
  done
  # On disk before it gets its name, or a power cut could leave empty files.
  if ! whole "$unfinished" || ! bounded 600 sync -f "$unfinished" 2>>"$work/out"; then
    fail "the files are not complete on disk"
  fi
}

# 1. What must be so before anything is touched.
today=$(date -u +%Y-%m-%d)
[ -s "$state_file" ] || fail "there is no $state_file: the reconciler has not run yet"
jq -e 'type == "object"' "$state_file" >/dev/null 2>>"$work/out" || fail "$state_file cannot be read"
if [ -e "$nightly/$today" ]; then
  whole "$nightly/$today" || fail "$nightly/$today exists and is not complete; it is not replaced"
  there=yes
fi
[ -z "$(jget .snapshot_busy)" ] || fail "a snapshot before a deploy was cut off: no back-up until the reconciler has dealt with it"
[ -z "$(jget .nightly_busy)" ] || fail "an earlier back-up was cut off: no new one until the reconciler has started its services again"
[ -z "$(jget .down)" ] || fail "OpenKAT is down since a deploy (see the status): no back-up"
[ -z "$(jget .migration_risk)" ] || fail "a failed upgrade may have changed the data (see the runbook): no back-up"
[ -z "$(jget .site_open)" ] || fail "the site may be open, and starting it again would keep it so: no back-up"
if [ "$there" = yes ]; then
  # A back-up killed right after this one got its name still says that it failed.
  [ "$(jget .last_nightly.result)" = complete ] ||
    jset --arg at "$(now)" '.last_nightly = {at: $at, result: "complete", error: null}'
  echo "the back-up of $today is already there, nothing done"
  exit 0
fi
[ -s "$dir/.env" ] && [ -r "$dir/.env" ] || fail "$dir/.env is not there or cannot be read"
rel=$(jget '.running.release // .previous.release') # as last_ran in reconcile.sh
file=$dir/releases/$rel/compose.yml
[ -n "$rel" ] || fail "no release has run yet: there is nothing to back up"
[ -f "$file" ] || fail "release $rel is not in $dir/releases"
image=$(sed 's/#.*//' "$file" | tr -d "\"'" | awk '
  /^[^ ]/ { in_s = ($0 ~ /^services:[ ]*$/) }
  in_s && /^  [a-z0-9_-]+:[ ]*$/ { s = $1 }
  in_s && s == "postgres:" && /^    image:/ { print $2; exit }')
[ -n "$image" ] || fail "no PostgreSQL image found in the compose.yml of release $rel"
bounded "$query_limit" docker info >/dev/null 2>&1 || fail "docker daemon not reachable"
# `docker run -v` and `up` create a volume that is missing, an empty one.
for v in postgres-data xtdb-data bytes-data; do
  bounded "$query_limit" docker volume inspect "${project}_$v" >/dev/null 2>>"$work/out" || fail "volume ${project}_$v is not there"
done
running || fail "compose ps failed (output in the journal)"
compose "$query_limit" config --services >"$work/defined" 2>>"$work/out" || fail "compose cannot read release $rel (output in the journal)"
# One that the release does not define could not be stopped by its name.
stray=$(grep -vxF -f "$work/defined" "$work/running" | paste -sd ' ' -) || stray=""
[ -z "$stray" ] || fail "something runs that release $rel does not define: $stray"
ran=$(paste -sd ' ' - <"$work/running")
# The last back-up is the only estimate at hand; data that has grown may still not
# fit. That fails later, with OpenKAT stopped for it.
last=$(whole_ones | head -n 1)
if [ -n "$last" ]; then
  needs=$(du -sk "$nightly/$last" 2>>"$work/out" | cut -f 1)
  room=$(df -Pk "$nightly" 2>>"$work/out" | awk 'NR == 2 { print $4 }')
  if [ -n "$needs" ] && [ -n "$room" ] && [ "$room" -lt "$needs" ]; then
    fail "not enough room in $nightly: $room kB is free, the last back-up took $needs kB"
  fi
fi

# 2. Its directory, with .env and the release; what a killed back-up left goes first.
mkdir -p "$nightly" 2>>"$work/out" || fail "$nightly could not be made"
[ ! -e "$unfinished" ] || no_archiver
rm -rf "$unfinished" "$removing" 2>>"$work/out" || fail "what an earlier back-up left in $nightly could not be removed"
if ! mkdir "$unfinished" 2>>"$work/out" || ! cat "$dir/.env" >"$unfinished/.env" ||
  ! cmp -s "$dir/.env" "$unfinished/.env" ||
  ! cat "$file" >"$unfinished/compose.yml" || ! cmp -s "$file" "$unfinished/compose.yml" ||
  ! printf '%s\n' "$rel" >"$unfinished/release"; then
  rm -rf "$unfinished"
  fail ".env, compose.yml and the release id could not be copied"
fi

# 3. Note what will be stopped, on disk: from here a killed back-up is recovered.
if ! jset --arg at "$(now)" --arg r "$rel" --arg s "$ran" '
  .nightly_busy = {release: $r, at: $at, services: ($s | split(" "))}
  | .last_nightly = {at: $at, result: "failed", error: "it was cut off"}' ||
  ! bounded 600 sync -f "$state_file" 2>>"$work/out"; then
  jset 'del(.nightly_busy)' || true
  rm -rf "$unfinished"
  fail "writing state.json failed"
fi
busy=yes

# 4. The back-up. leave starts everything again, records the outcome and prunes.
take
mv -T "$unfinished" "$nightly/$today" 2>>"$work/out" || fail "it could not be given its name"
complete=yes
jset --arg at "$(now)" '.last_nightly = {at: $at, result: "complete", error: null}' || true
exit 0
