#!/usr/bin/env bats
# Kills backup.sh before every external command it runs, one per point, and checks
# that one run of reconcile.sh has every service up again that the back-up stopped,
# and no other. What a point checks is in kill-sweep/point; the stubs and the
# wrapper that kills are those of the reconciler's tests.
# KILL_SWEEP_JOBS points run at the same time (default: half of the cores).

setup() {
  SRC="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export BACKUP="$SRC/backup/backup.sh"
  export RECONCILER="$SRC/reconciler/reconcile.sh"
  export STUBS="$SRC/reconciler/test/stubs"
  export WRAPPER="$SRC/reconciler/test/kill-sweep/wrapper"
  POINT="$SRC/backup/test/kill-sweep/point"
  T="$BATS_TEST_TMPDIR/t"
  export STUB_DIR="$T/stub" OKAT_ROOT="$T/opt"
  export OKAT_REPO_URL="$BATS_TEST_TMPDIR/origin.git"
  export OKAT_STATUS_FILE="$T/www/status.json"
  export OKAT_INSTALLED_RECONCILER="$RECONCILER"
  # The oldest of three goes, so that pruning is swept too.
  export OKAT_KEEP_NIGHTLY=2
  unset OKAT_BRANCH OKAT_BASE_URL OKAT_HEALTH_TIMEOUT OKAT_KEEP_SNAPSHOTS
  unset OKAT_VERIFY_TRIES OKAT_LOCK_WAIT OKAT_DUMP_TIMEOUT OKAT_ARCHIVE_TIMEOUT
  mkdir -p "$STUB_DIR" "$OKAT_ROOT"
  echo 'POSTGRES_PASSWORD=fake-for-test' >"$OKAT_ROOT/.env"
  WORK="$BATS_TEST_TMPDIR/work"
  git init -q --bare "$OKAT_REPO_URL"
  git init -q "$WORK"
  mkdir -p "$WORK/deployment/openkat"
  cp "$SRC/compose.yml" "$SRC/Caddyfile" "$WORK/deployment/openkat/"
  git -C "$WORK" add -A
  git -C "$WORK" -c user.name=t -c user.email=t@example.invalid commit -q -m first
  git -C "$WORK" push -q "$OKAT_REPO_URL" HEAD:refs/heads/main
  PATH="$STUBS:$PATH" sh "$RECONCILER"
  [ "$(jq -r .state "$OKAT_ROOT/state.json")" = running ]
  # Two earlier nights.
  PATH="$STUBS:$PATH" sh "$BACKUP"
  mv "$OKAT_ROOT/backups/nightly/$(date -u +%Y-%m-%d)" "$OKAT_ROOT/backups/nightly/2020-01-02"
  cp -a "$OKAT_ROOT/backups/nightly/2020-01-02" "$OKAT_ROOT/backups/nightly/2020-01-01"
}

# sweep [stopped]: every point of a back-up; see kill-sweep/point.
sweep() {
  local calls jobs=${KILL_SWEEP_JOBS:-$((($(nproc) + 1) / 2))}
  calls=$("$POINT" "$T" 0 "${1:-}")
  [ "$calls" -gt 50 ]
  echo "# $calls points, $jobs at a time" >&3
  seq "$calls" | xargs -P "$jobs" -I '{}' "$POINT" "$T" '{}' "${1:-}"
}

@test "a back-up that is killed at any point: one run of the reconciler has everything up" {
  sweep
}

@test "the same under a hold file, with services that a person stopped: these stay stopped" {
  echo "a person is at work" >"$OKAT_ROOT/hold"
  touch "$STUB_DIR/stopped_boefje" "$STUB_DIR/stopped_rocky"
  sweep "boefje rocky"
}

@test "the sweep covers every external command of backup.sh" {
  # With only these on the PATH a back-up works.
  mkdir "$BATS_TEST_TMPDIR/only"
  for c in $(sed -n 's/^for c in \(.*\); do$/\1/p' "$POINT"); do
    ln -s "$(PATH="$STUBS:$PATH" command -v "$c")" "$BATS_TEST_TMPDIR/only/$c"
  done
  sh=$(command -v sh)
  # The docker stub needs more than the script does.
  rm "$BATS_TEST_TMPDIR/only/docker"
  printf '#!%s\nPATH="%s"\nexec "%s/docker" "$@"\n' "$sh" "$PATH" "$STUBS" >"$BATS_TEST_TMPDIR/only/docker"
  chmod +x "$BATS_TEST_TMPDIR/only/docker"
  PATH="$BATS_TEST_TMPDIR/only" run "$sh" "$BACKUP"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" != *"not found"* ]]
}
