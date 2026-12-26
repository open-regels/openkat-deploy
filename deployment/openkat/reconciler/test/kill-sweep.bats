#!/usr/bin/env bats
# Kills reconcile.sh before every call of docker, jq, mv and rm it makes in three
# flows, one call per point, and checks that the next runs bring OpenKAT back
# without a person. What a point checks is in kill-sweep/point; the stubs are those
# of reconcile.bats, the release is the real compose.yml.
# KILL_SWEEP_JOBS points run at the same time (default: half of the cores).
# This takes minutes; reconcile.bats tests the cases one by one.

setup() {
  SRC="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export SCRIPT="$SRC/reconcile.sh"
  export STUBS="$SRC/test/stubs"
  POINT="$SRC/test/kill-sweep/point"
  T="$BATS_TEST_TMPDIR/t"
  export STUB_DIR="$T/stub" OKAT_ROOT="$T/opt"
  export OKAT_REPO_URL="$BATS_TEST_TMPDIR/origin.git"
  export OKAT_STATUS_FILE="$T/www/status.json"
  export OKAT_INSTALLED_RECONCILER="$SCRIPT"
  unset OKAT_BRANCH OKAT_BASE_URL OKAT_HEALTH_TIMEOUT OKAT_KEEP_SNAPSHOTS
  unset OKAT_VERIFY_TRIES OKAT_LOCK_WAIT OKAT_DUMP_TIMEOUT OKAT_ARCHIVE_TIMEOUT
  mkdir -p "$STUB_DIR" "$OKAT_ROOT"
  echo 'POSTGRES_PASSWORD=fake-for-test' >"$OKAT_ROOT/.env"
  WORK="$BATS_TEST_TMPDIR/work"
  git init -q --bare "$OKAT_REPO_URL"
  git init -q "$WORK"
  mkdir -p "$WORK/deployment/openkat"
  cp "$SRC/../compose.yml" "$SRC/../Caddyfile" "$WORK/deployment/openkat/"
  push first
  FIRST=$REL
  reconcile
  [ "$(jq -r .running.release "$OKAT_ROOT/state.json")" = "$FIRST" ]
  # The same version of OpenKAT's images with another digest.
  sed -i 's/\(openkat-[a-z]*:v[0-9.]*@sha256:\).*/\1'"$(printf '4%.0s' $(seq 64))"'/' "$WORK/deployment/openkat/compose.yml"
  push second
  [ "$REL" != "$FIRST" ]
}

push() {
  git -C "$WORK" add -A
  git -C "$WORK" -c user.name=t -c user.email=t@example.invalid commit -q -m "$1"
  git -C "$WORK" push -q "$OKAT_REPO_URL" HEAD:refs/heads/main
  REL=$(cd "$WORK" && sh "$SCRIPT" release-id HEAD)
}

reconcile() { PATH="$STUBS:$PATH" sh "$SCRIPT"; }

# cut_off: a run that is killed at the archive of xtdb-data.
cut_off() {
  mkdir -p "$BATS_TEST_TMPDIR/cut"
  # Its parent is `timeout`, and the parent of that the script.
  printf '#!/bin/sh\ncase " $* " in *" openkat_xtdb-data:"*) kill -9 "$(ps -o ppid= -p "$PPID" | tr -d " ")"; exit 1 ;; esac\nexec "%s/docker" "$@"\n' \
    "$STUBS" >"$BATS_TEST_TMPDIR/cut/docker"
  chmod +x "$BATS_TEST_TMPDIR/cut/docker"
  PATH="$BATS_TEST_TMPDIR/cut:$STUBS:$PATH" run sh "$SCRIPT"
  [ "$status" -eq 137 ]
  flock "$OKAT_ROOT/reconcile.lock" true
}

# sweep [release]: every point of the next run; see kill-sweep/point.
sweep() {
  local calls jobs=${KILL_SWEEP_JOBS:-$((($(nproc) + 1) / 2))}
  calls=$("$POINT" "$T" 0)
  [ "$calls" -gt 10 ]
  echo "# $calls points, $jobs at a time" >&3
  seq "$calls" | xargs -P "$jobs" -I '{}' "$POINT" "$T" '{}' "$@"
}

@test "an upgrade that succeeds, killed at every point: it is finished" {
  sweep "$REL"
}

@test "a snapshot that fails, killed at every point: the old release is back" {
  touch "$STUB_DIR/tar_fails_bytes-data"
  sweep "$FIRST"
}

@test "a second cut-off, killed at every point while the old release comes back: it is back" {
  cut_off
  reconcile
  cut_off
  sweep
}
