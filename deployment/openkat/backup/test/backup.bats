#!/usr/bin/env bats
# Tests for deployment/openkat/backup/backup.sh, and for what reconcile.sh does
# after a back-up that was cut off (after_nightly) and publishes about it.
# No network, no Docker: `docker`, `curl` and `sleep` are the stubs of the
# reconciler's tests; the files that drive them are listed at the top of
# reconciler/test/reconcile.bats. The release is the real compose.yml, brought up
# by reconcile.sh itself. kill-sweep.bats kills a back-up at every point.
# Needs git, jq, flock (util-linux) and coreutils.

setup() {
  SRC="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$SRC/backup/backup.sh"
  RECONCILER="$SRC/reconciler/reconcile.sh"
  export STUB_DIR="$BATS_TEST_TMPDIR/stub"
  export PATH="$SRC/reconciler/test/stubs:$PATH"
  export OKAT_ROOT="$BATS_TEST_TMPDIR/opt"
  export OKAT_REPO_URL="$BATS_TEST_TMPDIR/origin.git"
  export OKAT_STATUS_FILE="$BATS_TEST_TMPDIR/www/deploy-status.json"
  export OKAT_INSTALLED_RECONCILER="$RECONCILER"
  unset OKAT_BRANCH OKAT_BASE_URL OKAT_HEALTH_TIMEOUT OKAT_KEEP_SNAPSHOTS OKAT_KEEP_NIGHTLY
  unset OKAT_VERIFY_TRIES OKAT_LOCK_WAIT OKAT_DUMP_TIMEOUT OKAT_ARCHIVE_TIMEOUT
  mkdir -p "$STUB_DIR" "$OKAT_ROOT"
  printf 'POSTGRES_PASSWORD=SECRET-MARKER-1\nBYTES_PASSWORD="SECRET-MARKER-2"\n' >"$OKAT_ROOT/.env"
  chmod 0600 "$OKAT_ROOT/.env"
  NIGHTLY="$OKAT_ROOT/backups/nightly"
  STATE="$OKAT_ROOT/state.json"
  HOLD="$OKAT_ROOT/hold"
  WORK="$BATS_TEST_TMPDIR/work"
  git init -q --bare "$OKAT_REPO_URL"
  git init -q "$WORK"
  mkdir -p "$WORK/deployment/openkat/reconciler"
  cp "$SRC/compose.yml" "$SRC/Caddyfile" "$WORK/deployment/openkat/"
  cp "$RECONCILER" "$WORK/deployment/openkat/reconciler/"
  push first
  reconcile
  [ "$(state .state)" = running ]
  SERVICES=$(sed -n '/^services:/,/^networks:/s/^  \([a-z_]*\):$/\1/p' "$SRC/compose.yml")
  [ "$(echo "$SERVICES" | wc -l)" -eq 14 ]
  clear_calls
}

push() {
  git -C "$WORK" add -A
  git -C "$WORK" -c user.name=t -c user.email=t@example.invalid commit -q -m "$1"
  git -C "$WORK" push -q "$OKAT_REPO_URL" HEAD:refs/heads/main
  REL=$(cd "$WORK" && sh "$RECONCILER" release-id HEAD)
}

backup() { sh "$SCRIPT"; }
reconcile() { sh "$RECONCILER"; }
state() { jq -r "$@" "$STATE"; }
st() { jq -r "$@" "$OKAT_STATUS_FILE"; }
calls() { cat "$STUB_DIR/calls.log" 2>/dev/null || true; }
clear_calls() { rm -f "$STUB_DIR/calls.log"; }
# changing: the docker calls that start, stop, make or remove something.
changing() { calls | grep -E '^docker (run|rm|compose .* (stop|start|up|down|pull|exec|rm|restart|kill)) ' || true; }
# down: the services that are stopped, on one line.
down() { (cd "$STUB_DIR" && ls -d stopped_* 2>/dev/null) | sed 's/^stopped_//' | sort | tr '\n' ' '; }
nights() { LC_ALL=C ls -A "$NIGHTLY" 2>/dev/null | tr '\n' ' '; }
absent() { if grep "$@"; then return 1; fi; }
today() { date -u +%Y-%m-%d; }

# whole <directory>: it holds the six files, each complete.
whole() {
  [ "$(LC_ALL=C ls -A "$1" | tr '\n' ' ')" = ".env bytes-data.tgz compose.yml postgres.sql release xtdb-data.tgz " ]
  [ "$(cat "$1/release")" = "$REL" ]
  cmp "$1/compose.yml" "$SRC/compose.yml"
  grep -q 'PostgreSQL database cluster dump complete' "$1/postgres.sql"
  [ "$(cat "$1/xtdb-data.tgz")" = "archive of xtdb-data" ]
  [ "$(cat "$1/bytes-data.tgz")" = "archive of bytes-data" ]
  cmp "$1/.env" "$OKAT_ROOT/.env"
}

# night <date> [age]: a whole back-up of an earlier night.
night() {
  mkdir -p "$NIGHTLY/$1"
  for f in postgres.sql xtdb-data.tgz bytes-data.tgz .env compose.yml release; do echo "$1" >"$NIGHTLY/$1/$f"; done
}

# stub_first <name> <sh commands>: a command of that name before the stub, which
# runs the commands and then the stub or the real one.
stub_first() {
  mkdir -p "$BATS_TEST_TMPDIR/first"
  printf '#!/bin/sh\n%s\nexec "%s" "$@"\n' "$2" "$(command -v "$1")" >"$BATS_TEST_TMPDIR/first/$1"
  chmod +x "$BATS_TEST_TMPDIR/first/$1"
}

# last_write <sh commands>: run by the jq that writes the outcome, in the exit
# trap: the last change of state.json.
last_write() {
  stub_first jq "case \"\$*\" in *'del(.[\$gone])'*) : >'$BATS_TEST_TMPDIR/reached'; $1 ;; esac"
}

@test "a signal during the last write of a back-up that succeeded leaves state.json whole" {
  # To the script and to jq, as systemd signals every process of the unit.
  last_write 'kill -TERM $PPID; kill -TERM $$'
  PATH="$BATS_TEST_TMPDIR/first:$PATH" run backup
  echo "$output"
  [ -e "$BATS_TEST_TMPDIR/reached" ]
  [ -s "$STATE" ]
  [ "$(state .ever_ran)" = true ]
  [ "$(state .last_nightly.result)" = complete ]
  # The last write itself got through, not only the guard against an empty file.
  [ "$status" -eq 0 ]
  [ "$(state .nightly_busy)" = null ]
}

@test "an empty new state.json never takes the place of the old one" {
  last_write 'exit 0'
  PATH="$BATS_TEST_TMPDIR/first:$PATH" run backup
  echo "$output"
  [ -e "$BATS_TEST_TMPDIR/reached" ]
  [ "$status" -eq 1 ]
  [[ "$output" == *"writing state.json failed"* ]]
  [ -s "$STATE" ]
  [ "$(state .ever_ran)" = true ]
  whole "$NIGHTLY/$(today)"
}

# cut_off: a back-up that is killed at the archive of xtdb-data.
cut_off() {
  # Its parent is `timeout`, and the parent of that the script.
  stub_first docker 'case " $* " in *" openkat_xtdb-data:"*) kill -9 "$(ps -o ppid= -p "$PPID" | tr -d " ")"; exit 1 ;; esac'
  PATH="$BATS_TEST_TMPDIR/first:$PATH" run backup
  [ "$status" -eq 137 ]
  flock "$OKAT_ROOT/reconcile.lock" true
  rm "$BATS_TEST_TMPDIR/first/docker"
  clear_calls
}

# refused <error>: the back-up fails with this error, touches no container and
# makes no directory.
refused() {
  clear_calls
  cp "$STATE" "$BATS_TEST_TMPDIR/before.json"
  run backup
  [ "$status" -eq 1 ]
  echo "$output"
  [[ "$output" == *"$1"* ]]
  [ -z "$(changing)" ]
  [ -z "$(nights)" ]
  [ "$(state .last_nightly.result)" = failed ]
  [[ "$(state .last_nightly.error)" == *"$1"* ]]
  # Nothing else in the state changed.
  [ "$(state -S 'del(.last_nightly)')" = "$(jq -r -S 'del(.last_nightly)' "$BATS_TEST_TMPDIR/before.json")" ]
}

# --- the back-up ---

@test "it stops all but postgres, dumps, archives, and brings the current release back up" {
  run backup
  [ "$status" -eq 0 ]
  whole "$NIGHTLY/$(today)"
  [ "$(nights)" = "$(today) " ]
  [ -z "$(down)" ]
  # In this order: the thirteen, the dump, PostgreSQL, two archives, everything.
  changing | grep -v '^docker rm ' | sed 's/ --env-file [^ ]*//; s|-f [^ ]*/releases/|-f |' >"$BATS_TEST_TMPDIR/seen"
  cat "$BATS_TEST_TMPDIR/seen"
  [ "$(wc -l <"$BATS_TEST_TMPDIR/seen")" -eq 7 ]
  line() { sed -n "$1p" "$BATS_TEST_TMPDIR/seen"; }
  [ "$(line 1 | sed 's/.* stop //' | tr ' ' '\n' | sort)" = "$(echo "$SERVICES" | grep -vx postgres | sort)" ]
  [[ "$(line 2)" == *" up -d "*" --no-recreate "*" postgres" ]]
  [[ "$(line 3)" == *" exec -T postgres sh -c pg_dumpall "* ]]
  [[ "$(line 4)" == *" stop postgres" ]]
  [[ "$(line 5)" == "docker run --rm --pull never --name openkat-nightly --network none -v openkat_xtdb-data:/v:ro "* ]]
  [[ "$(line 6)" == "docker run --rm --pull never --name openkat-nightly --network none -v openkat_bytes-data:/v:ro "* ]]
  [[ "$(line 7)" == "docker compose -p openkat -f $REL/compose.yml up -d "* ]]
  [ "$(line 7 | sed 's/.* --wait-timeout [0-9]* //' | tr ' ' '\n' | sort)" = "$(echo "$SERVICES" | sort)" ]
  [ "$(state '.last_nightly | [.result, .error] | @json')" = '["complete",null]' ]
  [[ "$(state .last_nightly.at)" == "$(today)T"*Z ]]
  [ "$(state .nightly_busy)" = null ]
  [ -z "$(find "$OKAT_ROOT" -maxdepth 1 -name '.nightly.*')" ]
}

@test "it never pulls, recreates or deploys, writes no hold file, and leaves the reconciler nothing to do" {
  backup
  calls | absent ' pull '
  # No image is fetched by another way either.
  calls | grep -E ' up | run ' | absent -v -- ' --pull never '
  calls | grep ' up ' | absent -v -- ' --no-deps --no-recreate '
  calls | absent -E ' down| rm .*-v|volume rm|force-recreate'
  [ ! -e "$HOLD" ]
  clear_calls
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .warning)" = null ]
  [ -z "$(changing | grep -v ' exec ')" ]
}

@test "only the owner can read the back-up, and no secret is shown" {
  # Compose prints a broken line of .env as it is.
  stub_first docker 'case " $* " in *" stop postgres "*) echo "failed to read .env: unterminated quoted value \"SECRET-MARKER-2" >&2; echo POSTGRES_PASSWORD=SECRET-MARKER-1; exit 1 ;; esac'
  PATH="$BATS_TEST_TMPDIR/first:$PATH" run backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed to read .env"* ]]
  [[ "$output" == *"[redacted]"* ]]
  [[ "$output" != *SECRET-MARKER* ]]
  run backup
  [ "$status" -eq 0 ]
  [[ "$output" != *SECRET-MARKER* ]]
  [ "$(stat -c %a "$NIGHTLY" "$NIGHTLY/$(today)" "$NIGHTLY/$(today)/.env" "$NIGHTLY/$(today)/postgres.sql" | tr '\n' ' ')" = "700 700 600 600 " ]
  reconcile
  absent SECRET-MARKER "$STATE"
  absent SECRET-MARKER "$OKAT_STATUS_FILE"
  calls | absent SECRET-MARKER
}

@test "seven nightly directories are kept" {
  for d in 01 02 03 04 05 06 07 08 09; do night "2020-01-$d"; done
  # Not ours, or not whole: never counted, never removed.
  mkdir "$NIGHTLY/keep-me" "$NIGHTLY/2020-01-31"
  mkdir "$OKAT_ROOT/backups/pre-0123456789ab-20200101T000000Z"
  backup
  [ "$(nights)" = "2020-01-04 2020-01-05 2020-01-06 2020-01-07 2020-01-08 2020-01-09 2020-01-31 $(today) keep-me " ]
  whole "$NIGHTLY/$(today)"
  [ -d "$OKAT_ROOT/backups/pre-0123456789ab-20200101T000000Z" ]
}

@test "a second run on the same day leaves the whole back-up alone, and stops nothing" {
  backup
  echo mark >>"$NIGHTLY/$(today)/xtdb-data.tgz"
  clear_calls
  touch "$STUB_DIR/tar_fails_xtdb-data"
  run backup
  [ "$status" -eq 0 ]
  [[ "$output" == *"already"* ]]
  [ -z "$(changing)" ]
  grep -q mark "$NIGHTLY/$(today)/xtdb-data.tgz"
  [ "$(state .last_nightly.result)" = complete ]
}

@test "it holds the release that wrote the data, also after that one is pruned" {
  first=$REL
  backup
  mv "$NIGHTLY/$(today)" "$NIGHTLY/2020-01-01"
  for n in second third; do
    echo "# $n" >>"$WORK/deployment/openkat/compose.yml"
    push "$n"
    reconcile
  done
  [ ! -e "$OKAT_ROOT/releases/$first" ]
  [ "$(cat "$NIGHTLY/2020-01-01/release")" = "$first" ]
  cmp "$NIGHTLY/2020-01-01/compose.yml" "$SRC/compose.yml"
  backup
  [ "$(cat "$NIGHTLY/$(today)/release")" = "$REL" ]
  cmp "$NIGHTLY/$(today)/compose.yml" "$WORK/deployment/openkat/compose.yml"
}

# link_cut_off: a reconciler run that is killed between recording a release in
# state.json and pointing `current` to it.
link_cut_off() {
  stub_first mv 'case "$*" in *.current.tmp*) kill -9 $PPID; exit 1 ;; esac'
  PATH="$BATS_TEST_TMPDIR/first:$PATH" run reconcile
  [ "$status" -eq 137 ]
  rm "$BATS_TEST_TMPDIR/first/mv"
  [ "$(state .running.release)" = "$REL" ]
  [ "$(readlink "$OKAT_ROOT/current")" != "releases/$REL" ]
}

# upgrade [extra]: push a release with other OpenKAT images, and one more service.
upgrade() {
  local f="$WORK/deployment/openkat/compose.yml"
  sed -i 's/\(openkat-[a-z]*:v[0-9.]*@sha256:\).*/\1'"$(printf '4%.0s' $(seq 64))"'/' "$f"
  [ -z "${1:-}" ] || sed -i "s/^services:\$/services:\n  $1:\n    image: rabbitmq:3@sha256:$(printf '5%.0s' $(seq 64))\n/" "$f"
  push upgrade
}

@test "an upgrade killed before current points to it: the back-up names the release that wrote the data" {
  first=$REL
  upgrade
  link_cut_off
  backup
  [ "$(cat "$NIGHTLY/$(today)/release")" = "$REL" ]
  cmp "$NIGHTLY/$(today)/compose.yml" "$WORK/deployment/openkat/compose.yml"
  # Still, as nothing starts under a hold file; and an ordinary run repairs it.
  [ "$(readlink "$OKAT_ROOT/current")" = "releases/$first" ]
  reconcile
  [ "$(st .state)" = running ]
  [ "$(readlink "$OKAT_ROOT/current")" = "releases/$REL" ]
}

@test "a first deploy killed before current points to it: there is a back-up all the same" {
  export OKAT_ROOT="$BATS_TEST_TMPDIR/opt2"
  STATE="$OKAT_ROOT/state.json" NIGHTLY="$OKAT_ROOT/backups/nightly"
  mkdir "$OKAT_ROOT"
  cp "$BATS_TEST_TMPDIR/opt/.env" "$OKAT_ROOT/"
  link_cut_off
  [ ! -e "$OKAT_ROOT/current" ]
  backup
  whole "$NIGHTLY/$(today)"
  reconcile
  [ "$(readlink "$OKAT_ROOT/current")" = "releases/$REL" ]
}

@test "after such an upgrade a cut-off back-up is recovered with the new release too" {
  upgrade extra
  link_cut_off
  echo "a person is at work" >"$HOLD"
  cut_off
  [ -e "$STUB_DIR/stopped_extra" ]
  reconcile
  [ -z "$(down)" ]
  [ "$(state .nightly_busy)" = null ]
}

@test "a back-up without any one of its files is not whole" {
  backup
  for f in .env bytes-data.tgz compose.yml postgres.sql release xtdb-data.tgz; do
    mv "$NIGHTLY/$(today)/$f" "$BATS_TEST_TMPDIR/away"
    run backup
    [ "$status" -eq 1 ]
    [[ "$output" == *"not complete"* ]]
    mv "$BATS_TEST_TMPDIR/away" "$NIGHTLY/$(today)/$f"
  done
}

@test "when compose.yml cannot be copied nothing is stopped" {
  stub_first cat 'case "$*" in */compose.yml) echo half; exit 1 ;; esac'
  PATH="$BATS_TEST_TMPDIR/first:$PATH" run backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be copied"* ]]
  [ -z "$(changing)" ]
  [ -z "$(nights)" ]
}

@test "a second run while OpenKAT is not in an ordinary state does not say that all is well" {
  backup
  cp "$STATE" "$BATS_TEST_TMPDIR/ordinary.json"
  while read -r change; do
    for last in '.' '.last_nightly.result = "failed" | .last_nightly.error = "it was cut off"'; do
      jq "$last | $change" "$BATS_TEST_TMPDIR/ordinary.json" >"$STATE"
      cp "$STATE" "$BATS_TEST_TMPDIR/before.json"
      clear_calls
      run backup
      echo "$output"
      [ "$status" -eq 1 ]
      [[ "$output" == *"no new back-up"* ]]
      [[ "$output" != *"nothing done"* ]]
      [ -z "$(changing)" ]
      cmp "$STATE" "$BATS_TEST_TMPDIR/before.json"
      whole "$NIGHTLY/$(today)"
    done
  done < <(printf '%s\n' '.down = "why"' '.site_open = "0123456789ab"' \
    '.snapshot_busy = {release: "0123456789ab", at: "x"}' \
    '.nightly_busy = {release: "0123456789ab", at: "x", services: ["rocky"]}' \
    '.migration_risk = {release: "0123456789ab", images: {}, snapshot: null}')
}

@test "a directory of today that is not whole is never replaced" {
  mkdir -p "$NIGHTLY/$(today)"
  echo half >"$NIGHTLY/$(today)/postgres.sql"
  run backup
  [ "$status" -eq 1 ]
  [ -z "$(changing)" ]
  [ "$(cat "$NIGHTLY/$(today)/postgres.sql")" = half ]
  [[ "$(state .last_nightly.error)" == *"not complete"* ]]
}

# on_terminal <script>: run it by hand from a terminal, with a docker whose `exec`
# reads from its stdin, as Compose does, also with -T.
on_terminal() {
  stub_first docker 'case " $* " in *" exec "*) head -c 1 >/dev/null ;; esac'
  PATH="$BATS_TEST_TMPDIR/first:$PATH" run timeout --foreground -k 1 40 script -qec "sh '$1'" /dev/null </dev/null
}

@test "by hand from a terminal the dump does not wait for the keyboard" {
  # In the background process group of `timeout` a read would stop it.
  export OKAT_DUMP_TIMEOUT=3
  on_terminal "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  whole "$NIGHTLY/$(today)"
  # The reconciler too: its snapshot before an upgrade.
  upgrade
  on_terminal "$RECONCILER"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
}

# --- the lock ---

@test "it waits for a run that holds the lock" {
  (exec 8>"$OKAT_ROOT/reconcile.lock" && flock 8 && touch "$BATS_TEST_TMPDIR/locked" && /bin/sleep 2 && touch "$BATS_TEST_TMPDIR/freed") 3>&- &
  until [ -e "$BATS_TEST_TMPDIR/locked" ]; do /bin/sleep 0.1; done
  stub_first docker "[ -e '$BATS_TEST_TMPDIR/freed' ] || echo early >>'$BATS_TEST_TMPDIR/early'"
  PATH="$BATS_TEST_TMPDIR/first:$PATH" OKAT_LOCK_WAIT=20 run backup
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/early" ]
  whole "$NIGHTLY/$(today)"
}

@test "it gives up after OKAT_LOCK_WAIT and changes nothing" {
  cp "$STATE" "$BATS_TEST_TMPDIR/before.json"
  exec 8>"$OKAT_ROOT/reconcile.lock"
  flock 8
  OKAT_LOCK_WAIT=1 run backup
  exec 8>&-
  [ "$status" -eq 1 ]
  [[ "$output" == *"held the lock for 1s"* ]]
  [ -z "$(calls)" ]
  [ -z "$(nights)" ]
  cmp "$STATE" "$BATS_TEST_TMPDIR/before.json"
}

@test "a reconciler that runs during the back-up leaves it alone" {
  stub_first docker "case \" \$* \" in *\" pg_dumpall \"*) PATH='$PATH' sh '$RECONCILER' 9>&-; echo \"exit \$?\" >'$BATS_TEST_TMPDIR/other' ;; esac"
  PATH="$BATS_TEST_TMPDIR/first:$PATH" run backup
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/other")" = "exit 0" ]
  [ "$(changing | grep -c ' up ')" -eq 2 ] # PostgreSQL, and the end
}

# --- only what it stopped ---

@test "under the hold file it backs up but starts nothing it did not stop" {
  echo "a person is at work" >"$HOLD"
  touch "$STUB_DIR/stopped_rocky" "$STUB_DIR/stopped_boefje"
  run backup
  [ "$status" -eq 0 ]
  whole "$NIGHTLY/$(today)"
  [ "$(down)" = "boefje rocky " ]
  [ "$(cat "$HOLD")" = "a person is at work" ]
  calls | grep -E ' (stop|up) ' | absent -wE 'rocky|boefje'
}

@test "a service that was stopped without a hold file stays stopped too" {
  touch "$STUB_DIR/stopped_normalizer"
  backup
  [ "$(down)" = "normalizer " ]
}

@test "with everything stopped it starts PostgreSQL for the dump alone, and stops it again" {
  echo "a person is at work" >"$HOLD"
  for s in $SERVICES; do touch "$STUB_DIR/stopped_$s"; done
  run backup
  [ "$status" -eq 0 ]
  whole "$NIGHTLY/$(today)"
  [ "$(down | wc -w)" -eq 14 ]
  # `stop` without a name would be all of them; `up` too.
  calls | grep -E ' (stop|up) ' | absent -v ' postgres$'
}

# --- not in an ordinary state ---

@test "it changes nothing while OpenKAT is not in an ordinary state" {
  cp "$STATE" "$BATS_TEST_TMPDIR/ordinary.json"
  while IFS='|' read -r change error; do
    jq "$change" "$BATS_TEST_TMPDIR/ordinary.json" >"$STATE"
    refused "$error"
  done < <(printf '%s\n' \
    '.snapshot_busy = {release: "0123456789ab", at: "x"}|a snapshot before a deploy was cut off' \
    '.down = "why"|OpenKAT is down' \
    '.migration_risk = {release: "0123456789ab", images: {}, snapshot: null}|may have changed the data' \
    '.site_open = "0123456789ab"|site may be open' \
    '.nightly_busy = {release: "0123456789ab", at: "x", services: ["rocky"]}|an earlier back-up was cut off')
}

@test "it changes nothing when a back-up is not possible" {
  touch "$STUB_DIR/daemon_down"
  refused "docker daemon not reachable"
  rm "$STUB_DIR/daemon_down"
  touch "$STUB_DIR/volume_missing_xtdb-data"
  refused "volume openkat_xtdb-data is not there"
  rm "$STUB_DIR/volume_missing_xtdb-data"
  mv "$OKAT_ROOT/.env" "$BATS_TEST_TMPDIR/env"
  refused ".env"
  mv "$BATS_TEST_TMPDIR/env" "$OKAT_ROOT/.env"
  # A container of a service that the release does not define.
  cp "$STUB_DIR/up_compose" "$BATS_TEST_TMPDIR/up_compose"
  sed -i 's/^services:$/services:\n  stray:\n    image: x/' "$STUB_DIR/up_compose"
  refused "stray"
  cp "$BATS_TEST_TMPDIR/up_compose" "$STUB_DIR/up_compose"
  mv "$OKAT_ROOT/releases" "$BATS_TEST_TMPDIR/releases"
  refused "release $REL is not in"
  mv "$BATS_TEST_TMPDIR/releases" "$OKAT_ROOT/releases"
  jq '.running = null' "$STATE" >"$BATS_TEST_TMPDIR/s" && cp "$BATS_TEST_TMPDIR/s" "$STATE"
  refused "no release has run"
}

@test "it stops nothing when there is less room than the last back-up took" {
  night 2020-01-01
  stub_first df 'echo "Filesystem 1024-blocks Used Available Capacity Mounted on"; echo "x 100 99 1 99% /"; exit 0'
  PATH="$BATS_TEST_TMPDIR/first:$PATH" run backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"not enough room"* ]]
  [ -z "$(changing)" ]
  [ "$(nights)" = "2020-01-01 " ]
}

@test "before the first reconciler run there is nothing to back up, and no state is made" {
  rm "$STATE"
  run backup
  [ "$status" -eq 1 ]
  [ ! -e "$STATE" ]
  [ -z "$(changing)" ]
}

@test "it notes which services it stops before the first stop, and stops nothing when it cannot" {
  touch "$STUB_DIR/stopped_boefje"
  stub_first docker "case \" \$* \" in *\" stop \"*) jq -c '[.nightly_busy, .last_nightly]' '$STATE' >>'$BATS_TEST_TMPDIR/noted' ;; esac"
  PATH="$BATS_TEST_TMPDIR/first:$PATH" backup
  noted=$(head -n 1 "$BATS_TEST_TMPDIR/noted")
  [ "$(echo "$noted" | jq -r '.[0].services[]')" = "$(echo "$SERVICES" | grep -vx boefje | sort)" ]
  [ "$(echo "$noted" | jq -r '.[0].release')" = "$REL" ]
  # Killed now, this is what the status says.
  [ "$(echo "$noted" | jq -r '.[1].result')" = failed ]
  [[ "$(echo "$noted" | jq -r '.[1].error')" == *"cut off"* ]]

  rm -r "$NIGHTLY"
  rm "$BATS_TEST_TMPDIR/first/docker"
  clear_calls
  stub_first jq 'case "$*" in *".nightly_busy = {"*) exit 2 ;; esac'
  PATH="$BATS_TEST_TMPDIR/first:$PATH" run backup
  [ "$status" -eq 1 ]
  [ -z "$(changing)" ]
  [ -z "$(nights)" ]
}

# --- failures ---

# fails_with <error>: the back-up fails, everything is up again, nothing is left
# and the back-ups of earlier nights are all there.
fails_with() {
  clear_calls
  run backup
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$1"* ]]
  [ -z "$(down)" ]
  [ "$(nights | wc -w)" -eq 8 ]
  [ ! -e "$NIGHTLY/$(today)" ]
  [ "$(state .last_nightly.result)" = failed ]
  [[ "$(state .last_nightly.error)" == *"$1"* ]]
  [ "$(state .nightly_busy)" = null ]
}

@test "a failed archive still brings the stack back up and exits non-zero" {
  for d in 1 2 3 4 5 6 7 8; do night "2020-01-0$d"; done
  for f in tar_fails_xtdb-data tar_fails_bytes-data tar_empty_xtdb-data tar_empty_bytes-data; do
    touch "$STUB_DIR/$f"
    fails_with "archive of ${f##*_}"
    rm "$STUB_DIR/$f"
  done
}

@test "a failed, empty or cut dump brings the stack back up and exits non-zero" {
  for d in 1 2 3 4 5 6 7 8; do night "2020-01-0$d"; done
  for f in pg_dumpall_fails pg_dumpall_empty pg_dumpall_cut; do
    touch "$STUB_DIR/$f"
    fails_with "database dump"
    rm "$STUB_DIR/$f"
  done
}

@test "a stop that fails or stops nothing, or a PostgreSQL that does not come up: the same" {
  for d in 1 2 3 4 5 6 7 8; do night "2020-01-0$d"; done
  touch "$STUB_DIR/stop_fails"
  fails_with "stopping the services failed"
  mv "$STUB_DIR/stop_fails" "$STUB_DIR/stop_misses"
  fails_with "still running after the stop"
  mv "$STUB_DIR/stop_misses" "$STUB_DIR/stop_fails_postgres"
  fails_with "stopping PostgreSQL failed"
  mv "$STUB_DIR/stop_fails_postgres" "$STUB_DIR/pg_up_fails"
  fails_with "PostgreSQL did not come up"
}

@test "files that cannot be flushed or named are no back-up" {
  for d in 1 2 3 4 5 6 7 8; do night "2020-01-0$d"; done
  stub_first sync 'case "$*" in *.unfinished*) exit 1 ;; esac'
  PATH="$BATS_TEST_TMPDIR/first:$PATH" fails_with "not complete on disk"
  rm "$BATS_TEST_TMPDIR/first/sync"
  stub_first mv 'case "$*" in *.unfinished*) exit 1 ;; esac'
  PATH="$BATS_TEST_TMPDIR/first:$PATH" fails_with "its name"
}

@test "a dump or an archive that does not end is cut off, and the stack comes back" {
  for d in 1 2 3 4 5 6 7 8; do night "2020-01-0$d"; done
  touch "$STUB_DIR/pg_dumpall_hangs"
  OKAT_DUMP_TIMEOUT=1 fails_with "longer than 1 seconds"
  rm "$STUB_DIR/pg_dumpall_hangs"
  touch "$STUB_DIR/tar_hangs_bytes-data"
  OKAT_ARCHIVE_TIMEOUT=1 fails_with "longer than 1 seconds"
  # The container outlives its client.
  calls | sed -n '/docker run .*bytes-data/,$p' | grep -q '^docker rm -f openkat-nightly$'
}

@test "a back-up that is told to stop brings the stack back before it ends" {
  touch "$STUB_DIR/tar_hangs_xtdb-data"
  # As systemd: the signal goes to every process.
  setsid sh "$SCRIPT" >"$BATS_TEST_TMPDIR/log" 2>&1 3>&- &
  pid=$!
  for _ in $(seq 100); do
    if calls | grep -q '^docker run '; then break; fi
    /bin/sleep 0.1
  done
  /bin/sleep 0.3
  for p in $(ps -s "$pid" -o pid=); do kill -TERM "$p" 2>/dev/null || true; done
  rc=0
  wait "$pid" || rc=$?
  cat "$BATS_TEST_TMPDIR/log"
  [ "$rc" -eq 1 ]
  [ -z "$(down)" ]
  [ -z "$(nights)" ]
  [ "$(state .nightly_busy)" = null ]
  [[ "$(state .last_nightly.error)" == *"told to stop"* ]]
}

@test "services that do not come back: the back-up is kept, the exit is non-zero, and the reconciler goes on" {
  for d in 1 2 3 4 5 6 7 8; do night "2020-01-0$d"; done
  echo "a person is at work" >"$HOLD"
  touch "$STUB_DIR/start_misses_rocky"
  run backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not come back up: rocky"* ]]
  whole "$NIGHTLY/$(today)"
  [ "$(nights | wc -w)" -eq 9 ] # pruned after a success only
  [ "$(state .last_nightly.result)" = complete ]
  [[ "$(state .last_nightly.error)" == *"did not come back up: rocky"* ]]
  [ "$(state .nightly_busy.release)" = "$REL" ]
  [ "$(down)" = "rocky " ]
  reconcile
  [ "$(st .state)" = held ]
  [[ "$(st .warning)" == *"not all up again"* ]]
  rm "$STUB_DIR/start_misses_rocky"
  reconcile
  [ -z "$(down)" ]
  [ "$(state .nightly_busy)" = null ]
}

@test "services that run but are not healthy: said, and left to the reconciler" {
  touch "$STUB_DIR/start_unhealthy"
  run backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"not all healthy"* ]]
  [ "$(state .last_nightly.result)" = complete ]
  [ "$(state .nightly_busy)" = null ]
}

@test "after a failure the next back-up succeeds, and removes what a killed one left" {
  cut_off
  [ "$(nights)" = ".unfinished " ]
  reconcile
  [ "$(nights)" = ".unfinished " ] # not the reconciler's
  run backup
  [ "$status" -eq 0 ]
  [ "$(nights)" = "$(today) " ]
  whole "$NIGHTLY/$(today)"
  calls | grep -q '^docker rm -f openkat-nightly$'
}

# --- the reconciler after a back-up that was cut off ---

@test "a back-up that was killed: the next reconciler run has everything up, before its fetch" {
  cut_off
  [ "$(down | wc -w)" -eq 14 ]
  mv "$OKAT_REPO_URL" "$OKAT_REPO_URL.gone"
  reconcile
  [ -z "$(down)" ]
  [ "$(state .nightly_busy)" = null ]
  mv "$OKAT_REPO_URL.gone" "$OKAT_REPO_URL"
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .last_nightly.result)" = failed ]
  [[ "$(st .warning)" == *"nightly back-up"*"cut off"* ]]
}

@test "the same under a hold file: only what the back-up stopped is started" {
  echo "a person is at work" >"$HOLD"
  touch "$STUB_DIR/stopped_rocky"
  cut_off
  reconcile
  [ "$(down)" = "rocky " ]
  [ "$(st .state)" = held ]
  [ "$(state .nightly_busy)" = null ]
  [ "$(cat "$HOLD")" = "a person is at work" ]
  clear_calls
  reconcile
  [ -z "$(changing)" ]
}

@test "killed while PostgreSQL ran for the dump alone: it is stopped again" {
  echo "a person is at work" >"$HOLD"
  for s in $SERVICES; do touch "$STUB_DIR/stopped_$s"; done
  stub_first docker 'case " $* " in *" pg_dumpall "*) kill -9 "$(ps -o ppid= -p "$PPID" | tr -d " ")"; exit 1 ;; esac'
  PATH="$BATS_TEST_TMPDIR/first:$PATH" run backup
  [ "$status" -eq 137 ]
  flock "$OKAT_ROOT/reconcile.lock" true
  [ "$(down | wc -w)" -eq 13 ]
  reconcile
  [ "$(down | wc -w)" -eq 14 ]
  [ "$(state .nightly_busy)" = null ]
}

@test "without a Docker daemon or with a volume missing nothing is started, and every run says so" {
  cut_off
  touch "$STUB_DIR/daemon_down"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"not all up again"* ]]
  rm "$STUB_DIR/daemon_down"
  echo "a person is at work" >"$HOLD"
  touch "$STUB_DIR/volume_missing_bytes-data"
  clear_calls
  reconcile
  [ -z "$(changing)" ]
  [ "$(st .state)" = held ]
  [[ "$(st .warning)" == *"not all up again"* ]]
  rm "$STUB_DIR/volume_missing_bytes-data"
  reconcile
  [ -z "$(down)" ]
  [[ "$(st .warning)" != *"not all up again"* ]]
}

@test "the site is open after such a start: stopped at once, and not started again" {
  for held in no yes; do
    rm -rf "$NIGHTLY" "$HOLD"
    rm -f "$STUB_DIR"/stopped_* "$STUB_DIR/crisis_status"
    [ "$held" = no ] || echo "a person is at work" >"$HOLD"
    cut_off
    echo 200 >"$STUB_DIR/crisis_status"
    mv "$OKAT_REPO_URL" "$OKAT_REPO_URL.gone" # not after a fetch
    reconcile
    [ "$(down | wc -w)" -eq 13 ]
    [ -e "$HOLD" ]
    [ "$(st .state)" = held ]
    [[ "$(st .warning)" == *"the site was open and has been stopped"* ]]
    [ "$(state .nightly_busy)" = null ]
    clear_calls
    mv "$OKAT_REPO_URL.gone" "$OKAT_REPO_URL"
    reconcile
    [ -z "$(changing)" ]
    [ "$(down | wc -w)" -eq 13 ]
  done
}

@test "killed while it stops an open site after such a start: the next run does not start it again" {
  # All but one came back, so that nightly_busy is still there.
  touch "$STUB_DIR/start_misses_caddy"
  cut_off
  echo 200 >"$STUB_DIR/crisis_status"
  mkdir -p "$BATS_TEST_TMPDIR/first"
  printf '#!/bin/sh\n"%s" "$@"; r=$?\ncase " $* " in *" stop "*) kill -9 $PPID ;; esac\nexit $r\n' \
    "$SRC/reconciler/test/stubs/docker" >"$BATS_TEST_TMPDIR/first/docker"
  chmod +x "$BATS_TEST_TMPDIR/first/docker"
  PATH="$BATS_TEST_TMPDIR/first:$PATH" run reconcile
  [ "$status" -eq 137 ]
  [ "$(down | wc -w)" -eq 13 ]
  clear_calls
  reconcile
  [ -z "$(changing)" ]
  [ "$(down | wc -w)" -eq 13 ]
  [ "$(st .state)" = held ]
}

@test "the site turns out to be open only at the end of that run: stopped, and not started again" {
  echo "a person is at work" >"$HOLD"
  cut_off
  echo 200 >"$STUB_DIR/crisis_status"
  echo 1 >"$STUB_DIR/refused_crisis"
  touch "$STUB_DIR/start_misses_caddy"
  reconcile
  [ "$(down | wc -w)" -eq 13 ]
  [ "$(state .nightly_busy)" = null ]
  clear_calls
  reconcile
  [ -z "$(changing)" ]
}

@test "a cut-off snapshot, a migration risk or a stack that is down comes first: the back-up's note is dropped" {
  cut_off
  cp "$STATE" "$BATS_TEST_TMPDIR/cut.json"
  echo "a person is at work" >"$HOLD"
  while read -r change; do
    jq "$change" "$BATS_TEST_TMPDIR/cut.json" >"$STATE"
    clear_calls
    reconcile
    [ -z "$(changing)" ]
    [ "$(down | wc -w)" -eq 14 ]
    [ "$(state .nightly_busy)" = null ]
  done < <(printf '%s\n' \
    '.snapshot_busy = {release: "0123456789ab", at: "x"}' \
    '.down = "why"' \
    '.migration_risk = {release: "0123456789ab", images: {}, snapshot: null}')
}

@test "a cut-off back-up and a new release at once: everything is up, then it deploys" {
  cut_off
  echo "# second" >>"$WORK/deployment/openkat/Caddyfile"
  push second
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  [ -z "$(down)" ]
}

# --- the status ---

@test "the status carries the outcome of the last back-up, and warns when it failed" {
  reconcile
  [ "$(st .last_nightly)" = null ]
  [ "$(st .warning)" = null ]
  touch "$STUB_DIR/tar_fails_bytes-data"
  run backup
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .last_nightly.result)" = failed ]
  [[ "$(st .last_nightly.error)" == *"archive of bytes-data"* ]]
  [[ "$(st .warning)" == "the nightly back-up of $(today)T"*"archive of bytes-data"* ]]
  rm "$STUB_DIR/tar_fails_bytes-data"
  backup
  reconcile
  [ "$(st -c '.last_nightly | [.result, .error]')" = '["complete",null]' ]
  [ "$(st .warning)" = null ]
}

@test "the status warns when no back-up was tried for more than 26 hours" {
  set_at() { jq --arg at "$(date -u -d "$2" +%Y-%m-%dT%H:%M:%SZ)" "$1" "$STATE" >"$STATE.x" && mv "$STATE.x" "$STATE"; }
  backup
  set_at '.last_nightly.at = $at' '25 hours ago'
  reconcile
  [ "$(st .warning)" = null ]
  set_at '.last_nightly.at = $at' '27 hours ago'
  reconcile
  [[ "$(st .warning)" == *"no nightly back-up since "* ]]
}

@test "a back-up that never ran is counted from the first run that missed it" {
  set_at() { jq --arg at "$(date -u -d "$2" +%Y-%m-%dT%H:%M:%SZ)" "$1" "$STATE" >"$STATE.x" && mv "$STATE.x" "$STATE"; }
  # Just installed next to a release that has run for days.
  set_at 'del(.nightly_since) | .running.since = $at' '10 days ago'
  reconcile
  [ "$(st .warning)" = null ]
  since=$(state .nightly_since)
  [[ "$since" == 20*Z ]]
  # Stored once.
  /bin/sleep 1
  reconcile
  [ "$(state .nightly_since)" = "$since" ]
  # Reported also right after a deploy, and when nothing runs.
  set_at '.nightly_since = $at' '27 hours ago'
  echo "# second" >>"$WORK/deployment/openkat/Caddyfile"
  push second
  reconcile
  [ "$(st .state)" = running ]
  [[ "$(st .warning)" == *"no nightly back-up since "* ]]
  echo "a person is at work" >"$HOLD"
  cp "$STATE" "$BATS_TEST_TMPDIR/ran.json"
  set_at '.running = null | .previous = null' now
  reconcile
  [[ "$(st .warning)" == *"no nightly back-up since "* ]]
  cp "$BATS_TEST_TMPDIR/ran.json" "$STATE"
  rm "$HOLD"
  reconcile
  # One attempt, and it counts from there.
  backup
  reconcile
  [ "$(st .warning)" = null ]
}

# --- the units ---

@test "the unit's time limit is above the sum of the script's own limits" {
  unit="$SRC/backup/openkat-backup.service"
  limit() { sed -n "s/.*\${$1:-\([0-9]*\)}.*/\1/p" "$SCRIPT"; }
  # As added up in the unit.
  fixed=$(sed -n 's/^# *sum of the fixed limits: \([0-9]*\) s$/\1/p' "$unit")
  sum=$((fixed + $(limit OKAT_LOCK_WAIT) + $(limit OKAT_DUMP_TIMEOUT) + 2 * $(limit OKAT_ARCHIVE_TIMEOUT) + 2 * $(limit OKAT_HEALTH_TIMEOUT)))
  minutes=$(sed -n 's/^TimeoutStartSec=\([0-9]*\)min$/\1/p' "$unit")
  echo "sum $sum s, limit $minutes min"
  [ "$((minutes * 60))" -gt "$sum" ]
  grep -qx 'User=openkat' "$unit"
  grep -qx 'ExecStart=/usr/local/lib/openkat/backup.sh' "$unit"
  grep -qx 'OnCalendar=\*-\*-\* 03:00:00 UTC' "$SRC/backup/openkat-backup.timer"
  grep -qx 'Persistent=false' "$SRC/backup/openkat-backup.timer"
}

@test "the unit needs the mount of backups/, and gives a stopped back-up time to start OpenKAT again" {
  unit="$SRC/backup/openkat-backup.service"
  sed -n '/^\[Unit\]/,/^\[Service\]/p' "$unit" | grep -qx 'RequiresMountsFor=/opt/openkat/backups'
  grep -qx 'KillMode=control-group' "$unit"
  limit() { sed -n "s/^$1=\([0-9]*\).*/\1/p" "$SCRIPT"; }
  query=$(limit query_limit)
  stop=$(limit stop_limit)
  # The command being ended, the archive container, `up` with the 60 s of a run
  # that was told to stop, PostgreSQL stopped again, and a look at what runs.
  sum=$((10 + (query + 10) + (60 + 60 + 10) + (stop + 10) + (query + 10)))
  seconds=$(sed -n 's/^TimeoutStopSec=\([0-9]*\)s$/\1/p' "$unit")
  echo "sum $sum s, limit $seconds s"
  [ "$seconds" -ge "$sum" ]
}

@test "bad usage and bad settings are refused" {
  run sh "$SCRIPT" now
  [ "$status" -eq 2 ]
  for v in OKAT_LOCK_WAIT OKAT_HEALTH_TIMEOUT OKAT_DUMP_TIMEOUT OKAT_ARCHIVE_TIMEOUT OKAT_KEEP_NIGHTLY; do
    run env "$v=x" sh "$SCRIPT"
    [ "$status" -eq 2 ]
  done
  OKAT_KEEP_NIGHTLY=0 run backup
  [ "$status" -eq 2 ]
  [ -z "$(calls)" ]
}
