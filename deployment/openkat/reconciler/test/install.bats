#!/usr/bin/env bats
# Tests for deployment/openkat/reconciler/install.sh. OKAT_PREFIX puts every path
# under a temporary directory. install.sh runs with a PATH of its own: the few
# system tools it uses, the stubs in test/install-stubs/ (useradd, usermod,
# getent, chown and systemctl, which log to $STUB_DIR/calls.log) and empty
# commands for those it only looks for. getent finds the user once useradd ran.

setup() {
  SRC="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  BACKUP="$(cd "$SRC/../backup" && pwd)"
  export STUB_DIR="$BATS_TEST_TMPDIR/stub"
  export OKAT_PREFIX="$BATS_TEST_TMPDIR/root"
  P=$OKAT_PREFIX
  R=$P/opt/openkat
  mkdir -p "$STUB_DIR" "$R"
  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$BIN"
  for t in cat chmod dirname id install mkdir mktemp mv rm touch; do
    ln -s "$(command -v "$t")" "$BIN/$t"
  done
  cp "$SRC"/test/install-stubs/* "$BIN/"
  for t in docker jq git curl flock; do
    printf '#!/bin/sh\nexit 1\n' >"$BIN/$t"
    chmod 0755 "$BIN/$t"
  done
}

env_file() {
  printf 'SECRET_KEY=not-a-real-key\n' >"$R/.env"
  chmod 0644 "$R/.env"
}
install_it() { PATH="$BIN" /bin/sh "${1:-$SRC}/install.sh"; }
calls() { cat "$STUB_DIR/calls.log" 2>/dev/null || true; }
# absent <grep args>: no match. Not `! grep`: bats ignores a failing `!` line
# unless it is the last of its test.
absent() { if grep "$@"; then return 1; fi; }
mode() { stat -c %a "$1"; }
# state: every path under /opt/openkat, with its mode and content.
state() {
  (cd "$R" && find . -printf '%p %y %m\n' | sort && find . -type f -exec sha256sum {} + | sort)
}

@test "without .env it installs and writes the hold file" {
  run install_it
  [ "$status" -eq 0 ]
  [ "$(cat "$R/hold")" = "waiting for secrets" ]
  [ "$(mode "$R/hold")" = 644 ]
  calls | grep -qx "chown openkat:openkat $R/hold"
  [ -x "$P/usr/local/lib/openkat/reconcile.sh" ]
}

@test "with .env it writes no hold file" {
  env_file
  run install_it
  [ "$status" -eq 0 ]
  [ ! -e "$R/hold" ]
}

@test "an empty .env holds as a missing one does" {
  : >"$R/.env"
  run install_it
  [ "$status" -eq 0 ]
  [ "$(cat "$R/hold")" = "waiting for secrets" ]
}

@test "an existing hold file is neither overwritten nor removed, without and with .env" {
  printf 'engine upgrade\nby hand\n' >"$R/hold"
  run install_it
  [ "$status" -eq 0 ]
  [ "$(cat "$R/hold")" = "$(printf 'engine upgrade\nby hand')" ]
  # cloud-init writes it as root; the reconciler has to write it.
  calls | grep -qx "chown openkat:openkat $R/hold"
  env_file
  run install_it
  [ "$status" -eq 0 ]
  [ "$(cat "$R/hold")" = "$(printf 'engine upgrade\nby hand')" ]
}

@test "the message about the secrets names the owner and mode of .env" {
  run install_it
  [ "$status" -eq 0 ]
  [[ $output == *"$R/.env is missing"*"openkat"*"0600"*"run this script again"* ]]
}

@test "a .env or hold file that is a symlink is refused before any change" {
  printf 'SECRET_KEY=not-a-real-key\n' >"$BATS_TEST_TMPDIR/elsewhere"
  chmod 0644 "$BATS_TEST_TMPDIR/elsewhere"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$R/.env"
  run install_it
  [ "$status" -ne 0 ]
  [[ $output == *"$R/.env is a symlink"* ]]
  [ -z "$(calls)" ]
  [ ! -e "$P/usr" ]
  [ "$(mode "$BATS_TEST_TMPDIR/elsewhere")" = 644 ]
  rm "$R/.env"
  # Also one that leads nowhere: writing would make its target.
  ln -s "$BATS_TEST_TMPDIR/nowhere" "$R/hold"
  run install_it
  [ "$status" -ne 0 ]
  [[ $output == *"$R/hold is a symlink"* ]]
  [ -z "$(calls)" ]
  [ ! -e "$P/usr" ]
  [ ! -e "$BATS_TEST_TMPDIR/nowhere" ]
}

@test "the hold file is there before a timer is enabled" {
  run install_it
  [ "$status" -eq 0 ]
  calls | grep -qx 'systemctl enable --now openkat-reconcile.timer openkat-backup.timer (hold)'
  absent 'enable.*timer$' "$STUB_DIR/calls.log"
  # Nothing after it: the timers come last.
  [ "$(calls | tail -n 1)" = 'systemctl enable --now openkat-reconcile.timer openkat-backup.timer (hold)' ]
}

@test "it creates the user once and adds it to docker" {
  run install_it
  [ "$status" -eq 0 ]
  calls | grep -q '^useradd --system .*--shell /usr/sbin/nologin openkat$'
  calls | grep -qx 'usermod -aG docker openkat'
  rm "$STUB_DIR/calls.log"
  run install_it
  [ "$status" -eq 0 ]
  absent '^useradd' "$STUB_DIR/calls.log"
  calls | grep -qx 'usermod -aG docker openkat'
}

@test "backups/ is 0700 and .env stays 0600" {
  env_file
  # As a mount that is there already.
  mkdir -m 0755 "$R/backups"
  run install_it
  [ "$status" -eq 0 ]
  [ "$(mode "$R/backups")" = 700 ]
  [ "$(mode "$R/.env")" = 600 ]
  calls | grep -qx "chown openkat:openkat $R/.env"
}

@test "Caddy can read www/, whatever the umask of the caller" {
  umask 077
  run install_it
  [ "$status" -eq 0 ]
  [ "$(mode "$R")" = 755 ]
  [ "$(mode "$R/www")" = 755 ]
  [ "$(mode "$R/hold")" = 644 ]
  [ "$(mode "$P/usr/local/lib/openkat")" = 755 ]
  [ "$(mode "$P/etc/systemd/system/openkat-backup.timer")" = 644 ]
}

@test "it changes the owner of named paths only, never recursively" {
  mkdir -p "$R/backups/nightly/2026-01-01" "$R/repo"
  : >"$R/backups/nightly/2026-01-01/.env"
  env_file
  run install_it
  [ "$status" -eq 0 ]
  [ "$(calls | grep '^chown')" = "chown openkat:openkat $R $R/releases $R/www $R/backups
chown openkat:openkat $R/.env" ]
}

@test "it installs both scripts and the four units" {
  run install_it
  [ "$status" -eq 0 ]
  cmp "$SRC/reconcile.sh" "$P/usr/local/lib/openkat/reconcile.sh"
  cmp "$BACKUP/backup.sh" "$P/usr/local/lib/openkat/backup.sh"
  [ "$(mode "$P/usr/local/lib/openkat/reconcile.sh")" = 755 ]
  [ "$(mode "$P/usr/local/lib/openkat/backup.sh")" = 755 ]
  for u in openkat-reconcile.service openkat-reconcile.timer; do
    cmp "$SRC/$u" "$P/etc/systemd/system/$u"
    [ "$(mode "$P/etc/systemd/system/$u")" = 644 ]
  done
  for u in openkat-backup.service openkat-backup.timer; do
    cmp "$BACKUP/$u" "$P/etc/systemd/system/$u"
    [ "$(mode "$P/etc/systemd/system/$u")" = 644 ]
  done
}

@test "it installs and enables both timers" {
  run install_it
  [ "$status" -eq 0 ]
  calls | grep -qx 'systemctl daemon-reload (hold)'
  calls | grep -qx 'systemctl enable --now openkat-reconcile.timer openkat-backup.timer (hold)'
}

@test "a timer that a person disabled is enabled again, and the output says so" {
  env_file
  install_it
  rm "$STUB_DIR/enabled_openkat-backup.timer"
  run install_it
  [ "$status" -eq 0 ]
  [[ $output == *"openkat-backup.timer was disabled"*"sudo systemctl disable --now openkat-backup.timer"* ]]
  [[ $output != *"openkat-reconcile.timer"* ]]
  [ -e "$STUB_DIR/enabled_openkat-backup.timer" ]
}

@test "nothing is said of disabled timers on a first install, or when both are enabled" {
  env_file
  run install_it
  [ "$status" -eq 0 ]
  [[ $output != *disabled* ]]
  run install_it
  [ "$status" -eq 0 ]
  [[ $output != *disabled* ]]
}

@test "a second run changes nothing but the installed copies" {
  env_file
  install_it
  printf 'by a person\n' >"$R/hold"
  printf '{"state":"held"}\n' >"$R/state.json"
  mkdir -p "$R/backups/nightly/2026-01-01" "$R/repo" "$R/releases/0123456789ab"
  chmod 0700 "$R/backups/nightly"
  printf 'dump\n' >"$R/backups/nightly/2026-01-01/postgres.sql"
  printf '{}\n' >"$R/www/deploy-status.json"
  before=$(state)
  printf 'old\n' >"$P/usr/local/lib/openkat/reconcile.sh"
  run install_it
  [ "$status" -eq 0 ]
  [ "$(state)" = "$before" ]
  cmp "$SRC/reconcile.sh" "$P/usr/local/lib/openkat/reconcile.sh"
  # No temporary file is left next to an installed one.
  [ "$(find "$P/usr/local/lib/openkat" -mindepth 1 | wc -l)" -eq 2 ]
  [ "$(find "$P/etc/systemd/system" -mindepth 1 | wc -l)" -eq 4 ]
}

@test "a run that is busy keeps the script it reads, and no unit is stopped or restarted" {
  copy=$BATS_TEST_TMPDIR/repo
  mkdir -p "$copy"
  cp -R "$SRC" "$BACKUP" "$copy/"
  install_it "$copy/reconciler"
  old=$(cat "$copy/reconciler/reconcile.sh")
  exec 7<"$P/usr/local/lib/openkat/reconcile.sh" 8<"$P/usr/local/lib/openkat/backup.sh"
  printf '# newer\n' >>"$copy/reconciler/reconcile.sh"
  printf '# newer\n' >>"$copy/backup/backup.sh"
  install_it "$copy/reconciler"
  [ "$(cat <&7)" = "$old" ]
  [ "$(cat <&8)" = "$(cat "$BACKUP/backup.sh")" ]
  exec 7<&- 8<&-
  cmp "$copy/backup/backup.sh" "$P/usr/local/lib/openkat/backup.sh"
  absent -E '^systemctl .*(stop|restart|kill|start openkat-[a-z]+\.service)' "$STUB_DIR/calls.log"
}

@test "it stops with a message when a command it needs is missing, and changes nothing" {
  for t in docker jq git curl flock; do
    mv "$BIN/$t" "$BATS_TEST_TMPDIR/gone"
    run install_it
    mv "$BATS_TEST_TMPDIR/gone" "$BIN/$t"
    [ "$status" -ne 0 ]
    [[ $output == *"missing: $t"* ]]
    [ -z "$(calls)" ]
    [ ! -e "$R/hold" ]
    [ ! -e "$P/usr" ]
  done
}

@test "the reconciler looks for the installed files where they are put" {
  run install_it
  [ "$status" -eq 0 ]
  local lib units
  lib=$(sed -n 's/^installed=.*:-\(.*\)}$/\1/p' "$SRC/reconcile.sh")
  units=$(sed -n 's/^installed_units=.*:-\(.*\)}$/\1/p' "$SRC/reconcile.sh")
  cmp "$SRC/reconcile.sh" "$P$lib"
  cmp "$BACKUP/backup.sh" "$P$(sed -n 's/^installed_backup=.*:-\(.*\)}$/\1/p' "$SRC/reconcile.sh")"
  cmp "$SRC/openkat-reconcile.service" "$P$units/openkat-reconcile.service"
  cmp "$BACKUP/openkat-backup.timer" "$P$units/openkat-backup.timer"
  # Every file that is put there, and no other, is one that it compares.
  [ "$(cd "$P" && find usr etc -type f | sed 's|.*/||' | sort)" = \
    "$(sed -n '/^outdated() {/,/^}/p' "$SRC/reconcile.sh" | grep -oE '(reconciler|backup)/[a-z-]+[.](sh|service|timer)' | sed 's|.*/||' | sort -u)" ]
}

@test "it stops before any change when a file to install is missing" {
  copy=$BATS_TEST_TMPDIR/repo
  mkdir -p "$copy"
  cp -R "$SRC" "$BACKUP" "$copy/"
  rm "$copy/backup/openkat-backup.timer"
  run install_it "$copy/reconciler"
  [ "$status" -ne 0 ]
  [[ $output == *openkat-backup.timer* ]]
  [ -z "$(calls)" ]
  [ ! -e "$P/usr" ]
}

@test "the units run the installed reconciler as openkat every 2 minutes" {
  s=$SRC/openkat-reconcile.service
  grep -qx 'User=openkat' "$s"
  grep -qx 'Type=oneshot' "$s"
  grep -qx 'ExecStart=/usr/local/lib/openkat/reconcile.sh' "$s"
  grep -qx 'OnBootSec=1min' "$SRC/openkat-reconcile.timer"
  # Two minutes after a run has ended, not after it began.
  grep -qx 'OnUnitInactiveSec=2min' "$SRC/openkat-reconcile.timer"
  absent '^OnUnitActiveSec' "$SRC/openkat-reconcile.timer"
  grep -qx 'Unit=openkat-reconcile.service' "$SRC/openkat-reconcile.timer"
}

@test "the reconciler does not start without the mount of backups/" {
  sed -n '/^\[Unit\]/,/^\[Service\]/p' "$SRC/openkat-reconcile.service" |
    grep -qx 'RequiresMountsFor=/opt/openkat/backups'
}

@test "the reconciler has 180 minutes, and 300 seconds and every process told to stop" {
  s=$SRC/openkat-reconcile.service
  grep -qx 'TimeoutStartSec=180min' "$s"
  grep -qx 'TimeoutStopSec=300s' "$s"
  grep -qx 'KillMode=control-group' "$s"
}
