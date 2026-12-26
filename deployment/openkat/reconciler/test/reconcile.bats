#!/usr/bin/env bats
# Tests for deployment/openkat/reconciler/reconcile.sh.
# No network: the "GitHub repository" is a local bare repo, and `docker` and
# `curl` are the stubs in test/stubs/, put first on PATH. The stubs log every
# call to $STUB_DIR/calls.log and are driven by files in $STUB_DIR:
#   daemon_down              `docker info` fails (daemon not reachable)
#   up_fails_<release>       `docker compose ... up` for <release> fails
#   up_fails_late_<release>  the same, but its containers do run afterwards
#   up_heals, recreate_heals a plain `up`, or one with --force-recreate, removes
#                            ps_health, ps_health_* and ps_state_*
#   up_prints_secret         `docker compose ... up` fails, printing the file's
#                            content as Compose prints a broken .env line
#   stop_fails               `docker compose ... stop` fails; otherwise the
#                            services it names have exited until the next `up`
#   stop_fails_<release>     the same, with the file of <release> only
#   stop_fails_postgres      the same, for PostgreSQL alone
#   stop_misses              `docker compose ... stop` succeeds, but everything
#                            still runs
#   pull_fails_<release>     `docker compose ... pull` for <release> fails
#   ps_health                the health `docker compose ps` reports for every
#                            service with a health check (default: healthy once
#                            something was brought up, else nothing)
#   ps_health_<service>      the same, for one service
#   ps_state_<service>       the state it reports for a service (default running)
#   ps_state_<service>_<release>  the same, while <release> is the one brought up
#   ps_missing_<service>     the service has no container
#   pg_dumpall_fails, pg_dumpall_empty, pg_dumpall_cut
#                            `docker compose ... exec ... pg_dumpall` fails
#                            halfway, writes nothing, or succeeds without its last
#                            lines; it also fails when the service has no
#                            container or does not run
#   pg_up_fails              PostgreSQL alone does not come up for the snapshot
#   start_fails, start_misses_<service>, start_unhealthy
#                            an `up --no-recreate` of the services a nightly
#                            back-up stopped (backup/test) starts nothing, starts
#                            all but that one, or starts all but fails
#   tar_fails_<volume>, tar_empty_<volume>
#                            the archive container of that volume fails halfway,
#                            or writes nothing
#   pg_dumpall_hangs, tar_hangs_<volume>
#                            the dump, or that archive container, does not end
#   volume_missing_<volume>  the volume openkat_<volume> does not exist
#   config_fails             `docker compose ... config --services` fails
#   image_digest_<service>   the repo digest the image of the service's
#                            container reports (default: the image pinned in
#                            the compose.yml last brought up)
#   rocky_version            the version Rocky reports (default: the one in the
#                            tag of its image)
#   seed_fails               `manage.py loaddata` fails
#   image_missing_<service>  the image of the service's container is gone
#   inspect_misses_<service> `docker inspect` leaves out the service's container
#   login_status             the HTTP status of /en/login/ (default 200)
#   login_status_<release>   the same, while <release> is the one brought up
#   login_form               the form in that page (default: with the field
#                            auth-username); empty: no form
#   crisis_status            the HTTP status of /en/crisis-room/ without a
#                            session (default 302, to the login page; 200: open)
#   crisis_status_<release>  the same, while <release> is the one brought up
#   crisis_redirect          where that 302 goes (default /en/login/)
#   api_status, debug_page   the HTTP status and the body of a missing path under
#                            /api/ (default 404 and a plain page)
#   rocky_refused            how many more requests to Rocky are refused first
#   refused_login, refused_crisis, refused_api
#                            the same, for one of the three pages
#   cut_login, cut_crisis, cut_api
#                            that page is cut off: its status is reported, the
#                            body is what the file holds, and curl fails
#   disk_full                curl can write no page, and fails with its status
#                            printed; /dev/null still works
# Nothing up, or Rocky stopped: every request is refused.
# Assumes git, jq, flock (util-linux) and coreutils are on PATH: this file
# installs nothing. `sleep` is a stub too, so retries take no time.
# Runs the script with `sh` (dash on Debian and Ubuntu).

D1=1111111111111111111111111111111111111111111111111111111111111111
OK_REF=docker.underdark.nl/librekat/openkat-rocky:v1.23.0@sha256:$D1
PG_REF=postgres:15@sha256:2222222222222222222222222222222222222222222222222222222222222222
XT_REF=docker.underdark.nl/librekat/xtdb-http-multinode:v1.1.2@sha256:3333333333333333333333333333333333333333333333333333333333333333
RABBIT_REF=rabbitmq:3.12-management@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
CADDY_REF=caddy:2.11.9-alpine@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
# The fourteen services, in the order of the fixture and of the real file; and
# those with a health check.
SERVICES="rabbitmq postgres crux octopoes_api octopoes_api_worker octopoes_api_scanprofiles boefje normalizer rocky rocky_worker bytes katalogus scheduler caddy"
CHECKED="rabbitmq postgres octopoes_api rocky bytes katalogus scheduler"

# ok <image> [rocky ref]: the ref of OpenKAT image <image> (rocky, octopoes,
# boefjes, bytes, mula), with the tag and digest of [rocky ref].
ok() { local r=${2:-$OK_REF}; echo "${r/openkat-rocky/openkat-$1}"; }

setup() {
  SRC="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  SCRIPT="$SRC/reconcile.sh"
  export STUB_DIR="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$STUB_DIR"
  export PATH="$SRC/test/stubs:$PATH"
  export OKAT_ROOT="$BATS_TEST_TMPDIR/opt"
  export OKAT_REPO_URL="$BATS_TEST_TMPDIR/origin.git"
  export OKAT_STATUS_FILE="$BATS_TEST_TMPDIR/www/deploy-status.json"
  export OKAT_INSTALLED_RECONCILER="$SCRIPT"
  export OKAT_INSTALLED_BACKUP="$SRC/../backup/backup.sh"
  export OKAT_INSTALLED_UNITS="$BATS_TEST_TMPDIR/units"
  unset OKAT_BRANCH OKAT_BASE_URL OKAT_HEALTH_TIMEOUT OKAT_KEEP_SNAPSHOTS
  unset OKAT_VERIFY_TRIES OKAT_LOCK_WAIT OKAT_DUMP_TIMEOUT OKAT_ARCHIVE_TIMEOUT
  STATUS="$OKAT_STATUS_FILE"
  mkdir -p "$OKAT_ROOT"
  printf 'POSTGRES_PASSWORD=SECRET-MARKER-1\nBYTES_PASSWORD=SECRET-MARKER-2\n' >"$OKAT_ROOT/.env"

  git init -q --bare "$OKAT_REPO_URL"
  WORK="$BATS_TEST_TMPDIR/work"
  git init -q "$WORK"
  mkdir -p "$WORK/deployment/openkat/reconciler" "$WORK/deployment/openkat/static/.well-known"
  cp "$SCRIPT" "$WORK/deployment/openkat/reconciler/reconcile.sh"
  mkdir "$WORK/deployment/openkat/backup" "$OKAT_INSTALLED_UNITS"
  cp "$OKAT_INSTALLED_BACKUP" "$WORK/deployment/openkat/backup/"
  cp "$SRC"/openkat-reconcile.* "$WORK/deployment/openkat/reconciler/"
  cp "$SRC"/../backup/openkat-backup.* "$WORK/deployment/openkat/backup/"
  cp "$SRC"/openkat-reconcile.* "$SRC"/../backup/openkat-backup.* "$OKAT_INSTALLED_UNITS/"
  echo "Contact: mailto:security@example.invalid" >"$WORK/deployment/openkat/static/.well-known/security.txt"
  write_compose
  write_caddy
}

# write_compose [rocky ref] [postgres ref] [label] [xtdb ref]: compose.yml in
# the shape of the real one, with all fourteen services. The other four OpenKAT
# images get the tag and digest of [rocky ref].
write_compose() {
  local o=${1:-$OK_REF}
  cat >"$WORK/deployment/openkat/compose.yml" <<EOF
# ${3:-first}
name: openkat

x-common: &common
  restart: unless-stopped

services:
  rabbitmq:
    <<: *common
    image: $RABBIT_REF
    healthcheck:
      test: ["CMD", "rabbitmqctl", "status"]
  postgres:
    image: ${2:-$PG_REF}
    healthcheck:
      test: ["CMD", "pg_isready", "-h", "127.0.0.1", "-U", "postgres"]
  crux:
    image: ${4:-$XT_REF}
  octopoes_api:
    image: $(ok octopoes "$o")
    healthcheck:
      test: ["CMD", "curl", "-fsS", "http://localhost:80/health"]
  octopoes_api_worker:
    image: $(ok octopoes "$o")
  octopoes_api_scanprofiles:
    image: $(ok octopoes "$o")
  boefje:
    image: $(ok boefjes "$o")
  normalizer:
    image: $(ok boefjes "$o")
  rocky:
    image: $o
    ports:
      - "127.0.0.1:8000:8000"
    healthcheck:
      test: ["CMD", "curl", "-fsS", "http://localhost:8000/en/login/"]
  rocky_worker:
    image: $o
  bytes:
    image: $(ok bytes "$o")
    healthcheck:
      test: ["CMD", "curl", "-fsS", "http://localhost:8000/health"]
  katalogus:
    image: $(ok boefjes "$o")
    healthcheck:
      test: ["CMD", "curl", "-fsS", "http://localhost:8000/health"]
  scheduler:
    image: $(ok mula "$o")
    healthcheck:
      test: ["CMD", "curl", "-fsS", "http://localhost:8000/health"]
  caddy:
    image: $CADDY_REF

networks:
  boefjes:
    name: openkat_boefjes

volumes:
  postgres-data:
  xtdb-data:
  bytes-data:
EOF
}

# write_caddy [label]: the Caddyfile.
write_caddy() {
  printf '# %s\nopenkat.example.invalid {\n\treverse_proxy rocky:8000\n}\n' "${1:-first}" \
    >"$WORK/deployment/openkat/Caddyfile"
}

# set_image <service> <ref>: pin another image for one service.
set_image() {
  local f="$WORK/deployment/openkat/compose.yml"
  awk -v svc="$1" -v ref="$2" '
    /^  [a-z0-9_-]+:[ ]*$/ { s = $1; sub(":", "", s) }
    s == svc && /^    image:/ { print "    image: " ref; next }
    { print }' "$f" >"$f.new"
  mv "$f.new" "$f"
}

# push <message>: commit the work tree as the new head of main; sets $SHA and $REL.
push() {
  git -C "$WORK" add -A
  git -C "$WORK" -c user.name=t -c user.email=t@example.invalid commit -q -m "$1"
  git -C "$WORK" push -q "$OKAT_REPO_URL" HEAD:refs/heads/main
  SHA="$(git -C "$WORK" rev-parse HEAD)"
  REL="$(release_of "$SHA")"
}

# release_of <commit>: the release id, by the formula in the plan; without the
# static line when the commit has no static/.
release_of() {
  {
    printf 'compose %s\ncaddy %s\n' \
      "$(git -C "$WORK" rev-parse "$1:deployment/openkat/compose.yml")" \
      "$(git -C "$WORK" rev-parse "$1:deployment/openkat/Caddyfile")"
    if z=$(git -C "$WORK" rev-parse -q --verify "$1:deployment/openkat/static"); then
      printf 'static %s\n' "$z"
    fi
  } | sha256sum | cut -c1-12
}

reconcile() { sh "$SCRIPT" "$@"; }
st() { jq -r "$@" "$STATUS"; }
state() { jq -r "$@" "$OKAT_ROOT/state.json"; }
calls() { cat "$STUB_DIR/calls.log" 2>/dev/null || true; }
# ups: of a release; the snapshot's `up` of PostgreSQL alone is not one.
ups() { calls | grep '^docker compose .* up ' | grep -v -- ' --no-recreate ' || true; }
dumps() { calls | grep '^docker compose .* exec .*pg_dumpall' || true; }
archives() { calls | grep '^docker run ' || true; }
# snapshots: the names in backups/, one per line, whatever they are.
snapshots() { ls -A "$OKAT_ROOT/backups"; }
stops() { calls | grep '^docker compose .* stop' || true; }
seeds() { calls | grep '^docker compose .* loaddata ' || true; }
asks() { calls | grep -c '^curl ' || true; }
clear_calls() { rm -f "$STUB_DIR/calls.log"; }
# absent <grep args>: no match. Not `! grep`: bats ignores a failing `!` line
# unless it is the last of its test.
absent() { if grep "$@"; then return 1; fi; }

# by_hand <release>: a person brings <release> up.
by_hand() {
  rm -f "$STUB_DIR"/stopped_*
  echo "$1" >"$STUB_DIR/last_up"
  cp "$OKAT_ROOT/releases/$1/compose.yml" "$STUB_DIR/up_compose"
  echo "$STUB_DIR/up_compose" >"$STUB_DIR/last_compose"
}

# deploy <message>: push and reconcile successfully.
deploy() {
  push "$1"
  run reconcile
  [ "$status" -eq 0 ]
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
}

# Another digest of the same versions, for an image change.
D2=4444444444444444444444444444444444444444444444444444444444444444
OK_REF2=docker.underdark.nl/librekat/openkat-rocky:v1.23.0@sha256:$D2
XT_REF2=docker.underdark.nl/librekat/xtdb-http-multinode:v1.1.2@sha256:$D2
PG_MINOR=postgres:15@sha256:5555555555555555555555555555555555555555555555555555555555555555
PG_MAJOR=postgres:16@sha256:6666666666666666666666666666666666666666666666666666666666666666
OK_NEWER=docker.underdark.nl/librekat/openkat-rocky:v1.24.0@sha256:7777777777777777777777777777777777777777777777777777777777777777
# okv <tag> [image]: an OpenKAT ref with this tag; xtv <tag>: an XTDB one.
okv() { echo "docker.underdark.nl/librekat/openkat-${2:-rocky}:$1@sha256:8888888888888888888888888888888888888888888888888888888888888888"; }
xtv() { echo "docker.underdark.nl/librekat/xtdb-http-multinode:$1@sha256:9999999999999999999999999999999999999999999999999999999999999999"; }
# digest <n>: a digest of one repeated digit.
digest() { printf "$1%.0s" $(seq 64); }

@test "first run deploys the release and reports running" {
  push first
  run reconcile
  [ "$status" -eq 0 ]
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  [ "$(st .running.commit)" = "$SHA" ]
  [ "$(st .target.release)" = "$REL" ]
  [ "$(ups | wc -l)" -eq 1 ]
  [ "$(readlink "$OKAT_ROOT/current")" = "releases/$REL" ]
  [ "$(st .running.images.rocky.ref)" = "$OK_REF" ]
  [ "$(st .running.images.rocky.digest)" = "docker.underdark.nl/librekat/openkat-rocky@sha256:$D1" ]
  [ "$(st .running.images.octopoes.ref)" = "$(ok octopoes)" ]
  [ "$(st .running.images.boefjes.ref)" = "$(ok boefjes)" ]
  [ "$(st .running.images.bytes.ref)" = "$(ok bytes)" ]
  [ "$(st .running.images.mula.ref)" = "$(ok mula)" ]
  [ "$(st .running.images.mula.digest)" = "docker.underdark.nl/librekat/openkat-mula@sha256:$D1" ]
  [ "$(st .running.images.postgres.ref)" = "$PG_REF" ]
  [ "$(st .running.images.xtdb.ref)" = "$XT_REF" ]
  [ "$(st '.running.images | keys | join(" ")')" = "boefjes bytes mula octopoes postgres rocky xtdb" ]
  [ "$(st .reconciler.matches_repo)" = true ]
}

@test "the status names each installed file that is not the one of the repository" {
  lib="$BATS_TEST_TMPDIR/lib"
  mkdir "$lib"
  cp "$SCRIPT" "$OKAT_INSTALLED_BACKUP" "$lib/"
  export OKAT_INSTALLED_RECONCILER="$lib/reconcile.sh" OKAT_INSTALLED_BACKUP="$lib/backup.sh"
  deploy first
  [ "$(st .reconciler.matches_repo)" = true ]
  [ "$(st '.reconciler.differs | join(" ")')" = "" ]
  n=0
  for f in "$lib/reconcile.sh" "$lib/backup.sh" "$OKAT_INSTALLED_UNITS"/*; do
    cp "$f" "$BATS_TEST_TMPDIR/keep"
    echo "# older" >>"$f"
    reconcile
    [ "$(st .reconciler.matches_repo)" = false ]
    [ "$(st '.reconciler.differs | join(" ")')" = "${f##*/}" ]
    # A file that is not there, or is empty, is not up to date either.
    rm "$f"
    reconcile
    [ "$(st '.reconciler.differs | join(" ")')" = "${f##*/}" ]
    : >"$f"
    reconcile
    [ "$(st '.reconciler.differs | join(" ")')" = "${f##*/}" ]
    cp "$BATS_TEST_TMPDIR/keep" "$f"
    n=$((n + 1))
  done
  [ "$n" -eq 6 ]
  reconcile
  [ "$(st .reconciler.matches_repo)" = true ]
  # What counts is the commit that was fetched: also a file that it no longer has.
  echo "# newer" >>"$WORK/deployment/openkat/backup/backup.sh"
  rm "$WORK/deployment/openkat/reconciler/openkat-reconcile.timer"
  push newer
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .reconciler.matches_repo)" = false ]
  [ "$(st '.reconciler.differs | join(" ")')" = "backup.sh openkat-reconcile.timer" ]
}

@test "the status says when services that share an image pin or run different ones" {
  deploy first
  [ "$(st '[.running.images[] | has("differs")] | any')" = false ]
  write_compose "" "" second
  set_image katalogus "$(ok boefjes "$OK_REF2")"
  # normalizer pins the same as boefje; its image has a second digest, listed first.
  printf 'docker.underdark.nl/librekat/openkat-boefjes@sha256:%s\n' "$(digest e)" "$D1" >"$STUB_DIR/image_digest_normalizer"
  deploy second
  [ "$(st '.running.images | keys | join(" ")')" = "boefjes bytes mula octopoes postgres rocky xtdb" ]
  [ "$(st .running.images.boefjes.ref)" = "$(ok boefjes)" ]
  [ "$(st '.running.images.boefjes.differs | keys | join(" ")')" = "katalogus normalizer" ]
  [ "$(st .running.images.boefjes.differs.katalogus.ref)" = "$(ok boefjes "$OK_REF2")" ]
  [ "$(st .running.images.boefjes.differs.katalogus.digest)" = "docker.underdark.nl/librekat/openkat-boefjes@sha256:$D2" ]
  [ "$(st .running.images.boefjes.differs.normalizer.ref)" = "$(ok boefjes)" ]
  [ "$(st .running.images.boefjes.differs.normalizer.digest)" = "docker.underdark.nl/librekat/openkat-boefjes@sha256:$(digest e)" ]
  [ "$(st '[.running.images[] | has("differs")] | map(select(.)) | length')" -eq 1 ]
}

@test "a release directory holds compose.yml, the Caddyfile and static/, nothing else" {
  push first
  reconcile
  [ "$(cd "$OKAT_ROOT/releases/$REL" && find . | sort | tr '\n' ' ')" = ". ./Caddyfile ./compose.yml ./static ./static/.well-known ./static/.well-known/security.txt " ]
  cmp "$WORK/deployment/openkat/Caddyfile" "$OKAT_ROOT/releases/$REL/Caddyfile"
}

@test "release-id prints the release id of a commit" {
  push first
  run sh -c "cd '$WORK' && sh '$SCRIPT' release-id $SHA"
  [ "$status" -eq 0 ]
  [ "$output" = "$REL" ]
}

@test "a commit without a Caddyfile has no release id, and changes nothing" {
  deploy first
  first=$REL
  git -C "$WORK" rm -q deployment/openkat/Caddyfile
  git -C "$WORK" -c user.name=t -c user.email=t@example.invalid commit -q -m "no caddyfile"
  git -C "$WORK" push -q "$OKAT_REPO_URL" HEAD:refs/heads/main
  sha=$(git -C "$WORK" rev-parse HEAD)
  run sh -c "cd '$WORK' && sh '$SCRIPT' release-id $sha"
  [ "$status" -eq 1 ]
  clear_calls
  run reconcile
  [ "$status" -eq 0 ]
  [ -z "$(ups)" ]
  [ "$(st .running.release)" = "$first" ]
  [[ "$(st .warning)" == *"no deployment/openkat/Caddyfile, nothing changed" ]]
}

@test "a merge outside compose.yml and the Caddyfile changes nothing" {
  deploy first
  first=$REL
  clear_calls
  echo docs >"$WORK/README.md"
  push "readme only"
  [ "$REL" = "$first" ]
  run reconcile
  [ "$status" -eq 0 ]
  [ -z "$(ups)" ]
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$first" ]
  [ "$(st .target.commit)" = "$SHA" ]
  # Nor do the reconciler, the tests or anything else under deployment/openkat.
  echo "# changed" >>"$WORK/deployment/openkat/reconciler/reconcile.sh"
  mkdir -p "$WORK/deployment/openkat/test"
  echo test >"$WORK/deployment/openkat/test/x.bats"
  push "unrelated"
  [ "$REL" = "$first" ]
  run reconcile
  [ -z "$(ups)" ]
  [ "$(st .running.release)" = "$first" ]
}

@test "a change to the Caddyfile alone is a new release" {
  deploy first
  first=$REL
  write_caddy second
  clear_calls
  deploy second
  second=$REL
  [ "$second" != "$first" ]
  [ "$(ups | wc -l)" -eq 1 ]
  [ -z "$(dumps)" ] # no image changed
  grep -q '^# second' "$OKAT_ROOT/releases/$second/Caddyfile"
  # A failed one restores the release before it: no image changed.
  write_caddy third
  push third
  touch "$STUB_DIR/up_fails_$REL"
  clear_calls
  run reconcile
  [ "$status" -eq 0 ]
  [ -z "$(dumps)" ]
  [ "$(ups | wc -l)" -eq 2 ]
  ups | tail -n 1 | grep -q "releases/$second/compose.yml"
  [ "$(st .state)" = failed ]
  [ "$(st .last_attempt.result)" = restored ]
  [ "$(st .running.release)" = "$second" ]
  [ ! -e "$OKAT_ROOT/hold" ]
}

@test "a change to static/ alone is a new release" {
  deploy first
  first=$REL
  echo "Expires: 2030-01-01T00:00:00.000Z" >>"$WORK/deployment/openkat/static/.well-known/security.txt"
  clear_calls
  deploy "security.txt renewed"
  [ "$REL" != "$first" ]
  [ "$(ups | wc -l)" -eq 1 ]
  [ -z "$(dumps)" ] # no image changed
  grep -q '^Expires: 2030' "$OKAT_ROOT/releases/$REL/static/.well-known/security.txt"
  # A new file there is one too.
  second=$REL
  echo "hello" >"$WORK/deployment/openkat/static/robots.txt"
  deploy robots
  [ "$REL" != "$second" ]
}

@test "a commit without static/ still has a release id, without the static line, and deploys an empty static/" {
  rm -r "$WORK/deployment/openkat/static"
  push "no static"
  [ "$REL" = "$(printf 'compose %s\ncaddy %s\n' "$(git -C "$WORK" rev-parse "$SHA:deployment/openkat/compose.yml")" \
    "$(git -C "$WORK" rev-parse "$SHA:deployment/openkat/Caddyfile")" | sha256sum | cut -c1-12)" ]
  run sh -c "cd '$WORK' && sh '$SCRIPT' release-id $SHA"
  [ "$status" -eq 0 ]
  [ "$output" = "$REL" ]
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  [ -d "$OKAT_ROOT/releases/$REL/static" ]
  [ -z "$(ls -A "$OKAT_ROOT/releases/$REL/static")" ]
}

@test "a held run deploys nothing" {
  deploy first
  printf 'manual restore\nmore detail\n' >"$OKAT_ROOT/hold"
  clear_calls
  write_compose "$OK_REF2" "" second
  push second
  run reconcile
  [ "$status" -eq 0 ]
  [ -z "$(ups)" ]
  [ -z "$(dumps)" ]
  [ "$(st .state)" = held ]
  [ "$(st .hold_reason)" = "manual restore" ]
  [ "$(st .target.commit)" = "$SHA" ]
}

@test "removing the hold file hands control back" {
  deploy first
  echo "manual work" >"$OKAT_ROOT/hold"
  write_compose "" "" second
  push second
  run reconcile
  [ "$(st .state)" = held ]
  rm "$OKAT_ROOT/hold"
  run reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  [ "$(st .hold_reason)" = null ]
}

@test "the status holds no .env value" {
  deploy first
  absent -q SECRET-MARKER "$STATUS"
  absent -q SECRET-MARKER "$OKAT_ROOT/state.json"
}

@test "a run that finds the lock held leaves" {
  deploy first
  before=$(cat "$STATUS")
  write_compose "" "" second
  push second
  clear_calls
  run sh -c "flock -n 9 && sh '$SCRIPT'" 9>"$OKAT_ROOT/reconcile.lock"
  [ "$status" -eq 0 ]
  [ -z "$(calls)" ]
  [ "$(cat "$STATUS")" = "$before" ]
}

@test "a failed fetch changes nothing and says so" {
  deploy first
  clear_calls
  export OKAT_REPO_URL="$BATS_TEST_TMPDIR/missing.git"
  run reconcile
  [ "$status" -eq 0 ]
  [ -z "$(ups)" ]
  [ "$(st .state)" = running ]
  case "$(st .warning)" in "fetch of main"*) ;; *) false ;; esac
}

@test "the daemon down changes nothing" {
  deploy first
  write_compose "" "" second
  push second
  touch "$STUB_DIR/daemon_down"
  clear_calls
  run reconcile
  [ "$status" -eq 0 ]
  [ -z "$(ups)" ]
  [ "$(st .warning)" = "docker daemon not reachable, nothing changed" ]
}

@test "bad usage exits 2" {
  run reconcile nonsense
  [ "$status" -eq 2 ]
  OKAT_BASE_URL=127.0.0.1:8000 run reconcile
  [ "$status" -eq 2 ]
  OKAT_KEEP_SNAPSHOTS=five run reconcile
  [ "$status" -eq 2 ]
  OKAT_DUMP_TIMEOUT=long run reconcile
  [ "$status" -eq 2 ]
  OKAT_ARCHIVE_TIMEOUT= run reconcile
  [ "$status" -ne 2 ] # empty: the default
}

# --- The snapshot before other images ---

# complete <snapshot> [release]: a directory with the three files and the release
# that wrote the data, none empty, for its owner; with [release], it is that one.
complete() {
  local d="$OKAT_ROOT/backups/$1"
  [[ "$1" =~ ^pre-[0-9a-f]{12}-[0-9]{8}T[0-9]{6}Z$ ]]
  [ "$(LC_ALL=C ls -A "$d" | tr '\n' ' ')" = "bytes-data.tgz compose.yml postgres.sql release xtdb-data.tgz " ]
  [[ "$(cat "$d/release")" =~ ^[0-9a-f]{12}$ ]]
  grep -q '^services:' "$d/compose.yml"
  [ -z "${2:-}" ] || [ "$(cat "$d/release")" = "$2" ]
  [ -s "$d/postgres.sql" ]; [ -s "$d/xtdb-data.tgz" ]; [ -s "$d/bytes-data.tgz" ]
  [ "$(stat -c %a "$d")" = 700 ]
  [ "$(stat -c %a "$d/postgres.sql")" = 600 ]
  [ "$(stat -c %a "$OKAT_ROOT/backups")" = 700 ]
}

# steps: the calls that change something, in order, in short.
steps() {
  calls | sed -n '
    s/^docker compose .* pull .*/pull/p
    s/^docker compose .* stop postgres$/stop-postgres/p; t
    s/^docker compose .* stop .*/stop-others/p
    s/^docker compose .* up .* --no-recreate .* postgres$/up-postgres/p; t
    s/^docker compose .* up .*/up/p
    s/^docker compose .* pg_dumpall .*/dump/p
    s/^docker run .* openkat_\([a-z-]*\):.*/\1/p' | tr '\n' ' '
}

# next_images: push a change with other OpenKAT images on top of a release that
# runs; sets $FIRST to the latter.
next_images() {
  deploy first
  FIRST=$REL
  write_compose "$OK_REF2" "" second
  push second
  clear_calls
}

@test "a release with an image change stops every service but postgres, dumps, stops postgres, archives xtdb-data and bytes-data, then deploys" {
  next_images
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  [ "$(steps)" = "pull stop-others up-postgres dump stop-postgres xtdb-data bytes-data up " ]
  # With the file of what runs, not that of the new release.
  c="docker compose -p openkat -f $OKAT_ROOT/releases/$FIRST/compose.yml --env-file $OKAT_ROOT/.env"
  [ "$(stops | head -n 1)" = "$c stop $(echo "$SERVICES" | sed 's/ postgres / /')" ]
  [ "$(stops | tail -n 1)" = "$c stop postgres" ]
  [ "$(dumps)" = "$c exec -T postgres sh -c pg_dumpall -U \"\$POSTGRES_USER\"" ]
  [ "$(state .last_backup.snapshot)" = "$(snapshots)" ]
  [[ "$(snapshots)" == "pre-$REL-"* ]]
  complete "$(snapshots)" "$FIRST"
  [ ! -e "$OKAT_ROOT/hold" ]
}

@test "a snapshot holds the release that wrote its data, also after that one is pruned" {
  next_images
  cp "$OKAT_ROOT/releases/$FIRST/compose.yml" "$BATS_TEST_TMPDIR/first.yml"
  reconcile
  s=$(snapshots)
  write_compose "$OK_REF2" "" third
  deploy third
  [ ! -e "$OKAT_ROOT/releases/$FIRST" ]
  complete "$s" "$FIRST"
  cmp "$OKAT_ROOT/backups/$s/compose.yml" "$BATS_TEST_TMPDIR/first.yml"
}

@test "without the release that wrote the data there is no snapshot, and nothing is stopped" {
  next_images
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexit 1\n' >"$BATS_TEST_TMPDIR/bin/cp"
  chmod +x "$BATS_TEST_TMPDIR/bin/cp"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" reconcile
  snapshot_failed "release $FIRST could not be written"
  [ "$(steps)" = "pull " ]
  [ -z "$(snapshots)" ]
  [ "$(state .snapshot_busy)" = null ]
}

@test "a snapshot without its compose.yml or its release is not whole" {
  next_images
  killed_after_up
  s=$(state .migration_risk.snapshot)
  complete "$s" "$FIRST"
  touch "$STUB_DIR/up_fails_$REL"
  echo unhealthy >"$STUB_DIR/ps_health"
  cp "$OKAT_ROOT/state.json" "$BATS_TEST_TMPDIR/state.json"
  for f in compose.yml release; do
    mv "$OKAT_ROOT/backups/$s/$f" "$BATS_TEST_TMPDIR/$f"
    reconcile
    grep -qx "snapshot: $s, which is gone or not complete" "$OKAT_ROOT/hold"
    mv "$BATS_TEST_TMPDIR/$f" "$OKAT_ROOT/backups/$s/$f"
    rm "$OKAT_ROOT/hold"
    cp "$BATS_TEST_TMPDIR/state.json" "$OKAT_ROOT/state.json"
  done
}

@test "a snapshot after an upgrade that was cut off names that upgrade, which may have migrated the data" {
  next_images
  killed_after_up
  echo unhealthy >"$STUB_DIR/ps_health" # or it would be finished as it is
  touch "$STUB_DIR/up_heals"
  age_snapshot
  reconcile
  [ "$(st .state)" = running ]
  complete "$aged" "$FIRST"
  complete "$(state .last_backup.snapshot)" "$REL"
}

@test "a release without an image change takes no snapshot" {
  deploy first
  clear_calls
  write_compose "" "" second
  set_image caddy "caddy:2.11.9-alpine@sha256:$(digest c)"
  set_image rabbitmq "rabbitmq:3.12-management@sha256:$(digest d)"
  deploy second
  [ "$(steps)" = "pull up " ]
  [ -z "$(snapshots)" ]
  [ "$(st .last_backup)" = null ]
}

@test "no snapshot before the first release has run" {
  push first
  touch "$STUB_DIR/up_fails_$REL"
  reconcile
  [ "$(st .state)" = failed ]
  write_compose "$OK_REF2" "" second
  deploy second
  [ "$(steps)" = "pull up pull up " ]
  [ -z "$(snapshots)" ]
}

@test "the archive container uses the pinned postgres image and mounts the volume read-only" {
  next_images
  reconcile
  [ "$(archives | wc -l)" -eq 2 ]
  while read -r v line; do
    [ "$line" = "docker run --rm --name openkat-snapshot --network none -v openkat_$v:/v:ro -v $OKAT_ROOT/backups/.incomplete:/out $PG_REF tar -C /v -czf /out/$v.tgz ." ]
  done < <(archives | sed 's/.*openkat_\([a-z-]*\):.*/\1 &/')
}

@test "a new PostgreSQL image does not touch the data before the snapshot is taken" {
  deploy first
  write_compose "" "$PG_MAJOR" second
  clear_calls
  deploy second
  [ "$(archives | grep -c " $PG_REF tar ")" -eq 2 ]
  calls | grep -- ' --no-recreate ' | grep -q "releases/$(st .previous.release)/compose.yml"
}

# snapshot_failed <text>: this run's snapshot failed for that reason; the running
# release is back, nothing is deployed and nothing half remains.
snapshot_failed() {
  [ "$(st .state)" = failed ]
  [ "$(st .running.release)" = "$FIRST" ]
  [ "$(st .last_attempt.release)" = "$REL" ]
  [ "$(st .last_attempt.result)" = snapshot-failed ]
  [[ "$(st .last_attempt.error)" == *"$1"* ]]
  [[ "$(st .warning)" == *"$1"*"release $FIRST runs"* ]]
  [ "$(state '.failed | length')" -eq 0 ]
  [ "$(state .migration_risk)" = null ]
  [ "$(st .last_backup)" = null ]
  [ -z "$(snapshots)" ]
  [[ "$(head -n 1 "$OKAT_ROOT/hold")" == "the snapshot before release $REL failed: "*"$1"*"release $FIRST runs"* ]]
  [[ "$(st .last_attempt.error)" == *"release $FIRST runs"* ]]
  [ "$(state .snapshot_busy)" = null ]
  [ "$(state .down)" = null ]
}

# says_down: this run and every later one say that OpenKAT is down, in the state
# and the warning, and start nothing; the hold file and last_attempt say it too.
says_down() {
  for _ in 1 2 3; do
    [ "$(st .state)" = broken ]
    [[ "$(st .warning)" == *"OpenKAT is down"* ]]
    [[ "$(st .hold_reason)" == *"OpenKAT is down"* ]]
    [[ "$(st .last_attempt.error)" == *"OpenKAT is down"* ]]
    clear_calls
    reconcile
    [ -z "$(steps)" ]
  done
  [[ "$(head -n 1 "$OKAT_ROOT/hold")" == *"OpenKAT is down"* ]]
  absent -q "to try again" "$OKAT_ROOT/hold"
}
# back_up: the last thing done was one `up` of the running release.
back_up() {
  [ "$(ups | wc -l)" -eq 1 ]
  ups | grep -q "releases/$FIRST/compose.yml"
  [[ "$(steps)" == *" up " ]]
}

@test "a failed or empty dump brings the running release back up and deploys nothing" {
  next_images
  for how in fails empty cut; do
    touch "$STUB_DIR/pg_dumpall_$how"
    clear_calls
    reconcile
    case $how in
    fails) snapshot_failed "database dump failed" ;;
    empty) snapshot_failed "database dump is empty" ;;
    cut) snapshot_failed "database dump is not complete" ;;
    esac
    back_up
    [ -z "$(archives)" ]
    rm "$STUB_DIR/pg_dumpall_$how" "$OKAT_ROOT/hold"
  done
}

@test "a failed archive of xtdb-data does the same" {
  next_images
  touch "$STUB_DIR/tar_fails_xtdb-data"
  reconcile
  snapshot_failed "archive of xtdb-data failed"
  back_up
}

@test "a failed or empty archive of bytes-data does the same" {
  next_images
  for how in fails empty; do
    touch "$STUB_DIR/tar_${how}_bytes-data"
    clear_calls
    reconcile
    snapshot_failed "bytes-data"
    back_up
    rm "$STUB_DIR/tar_${how}_bytes-data" "$OKAT_ROOT/hold"
  done
}

@test "a missing volume fails the snapshot before anything is stopped or started" {
  next_images
  for v in xtdb-data bytes-data postgres-data; do
    touch "$STUB_DIR/volume_missing_$v"
    clear_calls
    reconcile
    snapshot_failed "volume openkat_$v"
    [ "$(steps)" = "pull " ]
    rm "$STUB_DIR/volume_missing_$v" "$OKAT_ROOT/hold"
  done
}

@test "a service that does not stop, or a PostgreSQL that does not come up or stop, fails the snapshot" {
  next_images
  touch "$STUB_DIR/stop_misses"
  reconcile
  snapshot_failed "still running"
  back_up
  [ -z "$(dumps)" ]
  rm "$STUB_DIR/stop_misses" "$OKAT_ROOT/hold"
  touch "$STUB_DIR/stop_fails"
  clear_calls
  reconcile
  snapshot_failed "stopping the services"
  [ -z "$(dumps)" ]
  rm "$STUB_DIR/stop_fails" "$OKAT_ROOT/hold"
  touch "$STUB_DIR/pg_up_fails"
  clear_calls
  reconcile
  snapshot_failed "PostgreSQL did not come up"
  back_up
  rm "$STUB_DIR/pg_up_fails" "$OKAT_ROOT/hold"
  touch "$STUB_DIR/stop_fails_postgres"
  clear_calls
  reconcile
  snapshot_failed "stopping PostgreSQL failed"
  back_up
  [ -z "$(archives)" ]
}

@test "a dump or an archive that does not end is cut off, and fails the snapshot" {
  next_images
  export OKAT_DUMP_TIMEOUT=1 OKAT_ARCHIVE_TIMEOUT=1
  touch "$STUB_DIR/pg_dumpall_hangs"
  reconcile
  snapshot_failed "database dump failed or took longer than 1 seconds"
  back_up
  rm "$STUB_DIR/pg_dumpall_hangs" "$OKAT_ROOT/hold"
  touch "$STUB_DIR/tar_hangs_bytes-data"
  clear_calls
  reconcile
  snapshot_failed "archive of bytes-data failed or took longer than 1 seconds"
  back_up
  # The end of the client does not end the container.
  calls | sed '1,/^docker run .*bytes-data/d' | grep -qx 'docker rm -f openkat-snapshot'
}

@test "an archive container that was left behind is removed before each archive" {
  next_images
  reconcile
  [ "$(calls | grep -B1 '^docker run ' | grep -cx 'docker rm -f openkat-snapshot')" -eq 2 ]
}

@test "a disk with less room than the last snapshot took fails before anything is stopped" {
  next_images
  reconcile
  [ "$(st .state)" = running ]
  FIRST=$REL
  kept=$(state .last_backup.snapshot)
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho "Filesystem 1024-blocks Used Available Capacity Mounted on"\necho "/dev/x 9 9 1 99%%%% /"\n' >"$BATS_TEST_TMPDIR/bin/df"
  chmod +x "$BATS_TEST_TMPDIR/bin/df"
  write_compose "$OK_REF2" "$PG_MINOR" third
  push third
  clear_calls
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" reconcile
  [ "$(steps)" = "pull " ]
  [ "$(st .state)" = failed ]
  [ "$(st .last_attempt.result)" = snapshot-failed ]
  [[ "$(st .last_attempt.error)" == *"not enough room"*"release $FIRST runs"* ]]
  [ "$(snapshots)" = "$kept" ]
  rm "$OKAT_ROOT/hold"
  reconcile
  [ "$(st .state)" = running ]
}

@test "the reason of a failed snapshot is kept when the disk is full" {
  next_images
  touch "$STUB_DIR/pg_dumpall_fails"
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\ncase "$*" in *pg_dumpall*) for d in "%s"/.run.*; do ln -sf /dev/full "$d/msg"; done ;; esac\nexec "%s" "$@"\n' \
    "$OKAT_ROOT" "$SRC/test/stubs/docker" >"$BATS_TEST_TMPDIR/bin/docker"
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" reconcile
  snapshot_failed "database dump failed"
  back_up
}

@test "after a failed snapshot OpenKAT is not stopped again until a person removes the hold file" {
  next_images
  touch "$STUB_DIR/pg_dumpall_fails"
  reconcile
  clear_calls
  for _ in 1 2; do
    reconcile
    [ "$(st .state)" = held ]
    [[ "$(st .hold_reason)" == "the snapshot before release $REL failed: "* ]]
    [ "$(st .last_attempt.result)" = snapshot-failed ]
  done
  [ -z "$(steps)" ]
  rm "$OKAT_ROOT/hold" "$STUB_DIR/pg_dumpall_fails"
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  complete "$(snapshots)"
}

@test "a failed snapshot whose running release does not come back is broken, and says that OpenKAT is down" {
  next_images
  touch "$STUB_DIR/tar_fails_xtdb-data" "$STUB_DIR/up_fails_$FIRST"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"OpenKAT is down"*"compose up of $FIRST failed"* ]]
  [[ "$(st .warning)" == *"archive of xtdb-data failed"* ]]
  [ "$(st .running)" = null ]
  [ "$(st .previous.release)" = "$FIRST" ]
  [ "$(st .last_attempt.result)" = snapshot-failed ]
  [ -e "$OKAT_ROOT/hold" ]
  # Also when it comes up but is not healthy.
  rm "$OKAT_ROOT/hold" "$STUB_DIR/up_fails_$FIRST"
  echo unhealthy >"$STUB_DIR/ps_health"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"OpenKAT is down"* ]]
  # The next attempt still snapshots, and what runs again is recorded again.
  rm "$OKAT_ROOT/hold" "$STUB_DIR/ps_health"
  reconcile
  [ "$(st .state)" = failed ]
  [ "$(st .running.release)" = "$FIRST" ]
  rm "$OKAT_ROOT/hold" "$STUB_DIR/tar_fails_xtdb-data"
  clear_calls
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  [ "$(archives | wc -l)" -eq 2 ]
}

@test "a running release that comes back open after a failed snapshot is stopped" {
  next_images
  touch "$STUB_DIR/pg_dumpall_fails"
  echo 200 >"$STUB_DIR/crisis_status"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"the site was open and has been stopped"* ]]
  [ -e "$STUB_DIR/stopped_rocky" ] && [ -e "$STUB_DIR/stopped_caddy" ]
  stops | tail -n 1 | grep -q "releases/$FIRST/compose.yml"
  [[ "$(cat "$OKAT_ROOT/hold")" == "the snapshot before release $REL failed: "*"answered 200 without a session"* ]]
  rm "$STUB_DIR/crisis_status"
  says_down
}

@test "while OpenKAT is down after a failed snapshot every run says so, until it runs again" {
  next_images
  touch "$STUB_DIR/tar_fails_xtdb-data" "$STUB_DIR/up_fails_$FIRST"
  reconcile
  says_down
  # A failed fetch changes nothing about that.
  mv "$OKAT_REPO_URL" "$OKAT_REPO_URL.away"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"fetch of main"* ]]
  [[ "$(st .warning)" == *"OpenKAT is down"* ]]
  mv "$OKAT_REPO_URL.away" "$OKAT_REPO_URL"
  # A person brings it up: only the hold is left.
  by_hand "$FIRST"
  reconcile
  [ "$(st .state)" = held ]
  [ "$(st .warning)" = null ]
  [ "$(state .down)" = null ]
}

@test "without the hold file the run after broken tries again, and recovers" {
  next_images
  touch "$STUB_DIR/tar_fails_xtdb-data" "$STUB_DIR/up_fails_$FIRST"
  reconcile
  rm "$OKAT_ROOT/hold" "$STUB_DIR/tar_fails_xtdb-data"
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  [ "$(st .warning)" = null ]
  [ "$(state .down)" = null ]
}

@test "a snapshot starts from a stopped PostgreSQL, and from a stack that is stopped as a whole" {
  next_images
  touch "$STUB_DIR/stopped_postgres"
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  complete "$(state .last_backup.snapshot)"
  write_compose "" "$PG_MINOR" third
  push third
  for s in $SERVICES; do touch "$STUB_DIR/stopped_$s"; done
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  complete "$(state .last_backup.snapshot)"
}

# killed_at <text>: a run that is killed (-9) when a docker call holds that text,
# before the call does anything but leave a half file.
killed_at() {
  mkdir -p "$BATS_TEST_TMPDIR/kill"
  # The parent is the script, or `timeout` in between.
  printf '#!/bin/sh\ncase " $* " in *"%s"*) [ ! -d "%s" ] || echo half >"$OKAT_ROOT/backups/.incomplete/xtdb-data.tgz"
p=$PPID; [ "$(ps -o comm= -p $p)" != timeout ] || p=$(ps -o ppid= -p $p); kill -9 $p; exit 1 ;; esac\nexec "%s" "$@"\n' \
    "$1" "$OKAT_ROOT/backups/.incomplete" "$SRC/test/stubs/docker" >"$BATS_TEST_TMPDIR/kill/docker"
  chmod +x "$BATS_TEST_TMPDIR/kill/docker"
  PATH="$BATS_TEST_TMPDIR/kill:$PATH" run reconcile
  [ "$status" -eq 137 ]
}

# stopped_twice: a run that is told to stop when it asks for the daemon, and once
# more when its exit trap stops the services.
stopped_twice() {
  mkdir -p "$BATS_TEST_TMPDIR/kill"
  # The parent is the script, or `timeout` in between.
  printf '#!/bin/sh\ncase " $* " in " info "|*" stop "*)\np=$PPID; [ "$(ps -o comm= -p $p)" != timeout ] || p=$(ps -o ppid= -p $p); kill -TERM $p ;; esac\nexec "%s" "$@"\n' \
    "$SRC/test/stubs/docker" >"$BATS_TEST_TMPDIR/kill/docker"
  chmod +x "$BATS_TEST_TMPDIR/kill/docker"
  PATH="$BATS_TEST_TMPDIR/kill:$PATH" run reconcile
}

@test "a second signal does not break off the exit trap that stops an open site" {
  deploy first
  echo 200 >"$STUB_DIR/crisis_status"
  clear_calls
  stopped_twice
  [ "$status" -eq 1 ]
  [ "$(calls | grep -c '^docker compose .* stop ')" -eq 1 ]
  [[ "$output" == *"the site was open and has been stopped"* ]]
  grep -q 'the site was open and has been stopped' "$OKAT_ROOT/hold"
  [ -z "$(find "$OKAT_ROOT" -maxdepth 1 -name '.run.*')" ]
}

@test "an empty new state.json never takes the place of the old one" {
  deploy first
  mkdir -p "$BATS_TEST_TMPDIR/empty"
  # A jq that says it succeeded, and wrote nothing, when the target is recorded.
  printf '#!/bin/sh\ncase "$*" in *".target = {release"*) exit 0 ;; esac\nexec "%s" "$@"\n' \
    "$(command -v jq)" >"$BATS_TEST_TMPDIR/empty/jq"
  chmod +x "$BATS_TEST_TMPDIR/empty/jq"
  PATH="$BATS_TEST_TMPDIR/empty:$PATH" run reconcile
  [ "$status" -ne 0 ]
  [ -s "$OKAT_ROOT/state.json" ]
  [ "$(state .ever_ran)" = true ]
  [ "$(state .running.release)" = "$REL" ]
}

# all_up: nothing of the stack is stopped.
all_up() { [ -z "$(find "$STUB_DIR" -name 'stopped_*')" ]; }

# old_release_back: this run did nothing but bring the release that ran back.
old_release_back() {
  all_up
  [ "$(st .state)" = waiting ]
  [ "$(st .running.release)" = "$FIRST" ]
  [[ "$(st .warning)" == *"the snapshot before release $REL was cut off; release $FIRST runs"* ]]
  [ ! -e "$OKAT_ROOT/hold" ]
  [ "$(state .snapshot_busy)" = null ]
}

@test "a run killed during the snapshot leaves nothing that looks like one, the next brings the old release back, and the one after it finishes" {
  next_images
  killed_at openkat_xtdb-data:
  [ "$(snapshots)" = .incomplete ]
  [ "$(state .last_backup)" = null ]
  [ -e "$STUB_DIR/stopped_postgres" ] && [ -e "$STUB_DIR/stopped_rocky" ]
  [ "$(state .snapshot_busy.release)" = "$REL" ]
  clear_calls
  reconcile
  # The archive container of the killed run may still write.
  [ "$(calls | grep -c '^docker rm -f openkat-snapshot$')" -eq 1 ]
  [ "$(steps)" = "up " ]
  old_release_back
  [ -z "$(snapshots)" ]
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  [ "$(snapshots)" = "$(state .last_backup.snapshot)" ]
  complete "$(snapshots)"
  [ "$(state '.snapshot_busy, .snapshot_cut')" = "$(printf 'null\nnull')" ]
}

@test "a snapshot that is cut off twice: the old release is brought back, then held" {
  next_images
  killed_at openkat_xtdb-data:
  reconcile
  old_release_back
  killed_at openkat_xtdb-data:
  clear_calls
  reconcile
  all_up
  [ "$(steps)" = "up " ]
  [ "$(st .state)" = failed ]
  [ "$(st .running.release)" = "$FIRST" ]
  [ "$(st .last_attempt.result)" = snapshot-failed ]
  [ "$(st .last_attempt.release)" = "$REL" ]
  [[ "$(head -n 1 "$OKAT_ROOT/hold")" == "the snapshot before release $REL was cut off twice; release $FIRST runs"* ]]
  [ "$(state '.failed | length')" -eq 0 ]
  reconcile
  [ "$(st .state)" = held ]
  # Without the hold it starts counting anew.
  rm "$OKAT_ROOT/hold"
  killed_at openkat_xtdb-data:
  reconcile
  old_release_back
}

@test "cut off, and the old release does not come back: broken, and the next run tries again" {
  next_images
  killed_at openkat_xtdb-data:
  touch "$STUB_DIR/up_fails_$FIRST"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"was cut off; OpenKAT is down, release $FIRST did not come back: compose up of $FIRST failed"* ]]
  [ ! -e "$OKAT_ROOT/hold" ]
  # The state stays while the fetch fails.
  mv "$OKAT_REPO_URL" "$OKAT_REPO_URL.away"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"OpenKAT is down"* ]]
  mv "$OKAT_REPO_URL.away" "$OKAT_REPO_URL"
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  [ "$(st .warning)" = null ]
}

# cut_off_and_down: the old release did not come back after a cut-off.
cut_off_and_down() {
  next_images
  killed_at openkat_xtdb-data:
  touch "$STUB_DIR/up_fails_$FIRST"
  reconcile
  [ "$(st .state)" = broken ]
  [ ! -e "$OKAT_ROOT/hold" ]
}

@test "the old release did not come back after a cut-off: every run tries again, before the fetch and the pull" {
  cut_off_and_down
  # It keeps failing, while the new release cannot be pulled.
  touch "$STUB_DIR/pull_fails_$REL"
  clear_calls
  reconcile
  [ "$(ups | wc -l)" -eq 1 ]
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"OpenKAT is down, release $FIRST did not come back"* ]]
  # Then it succeeds, while the fetch fails.
  rm "$STUB_DIR/up_fails_$FIRST"
  mv "$OKAT_REPO_URL" "$OKAT_REPO_URL.away"
  reconcile
  all_up
  [ "$(st .state)" = waiting ]
  [ "$(st .running.release)" = "$FIRST" ]
  [[ "$(st .warning)" == *"release $FIRST runs again"* ]]
  [ "$(state .down)" = null ]
  mv "$OKAT_REPO_URL.away" "$OKAT_REPO_URL"
  # From here on it is kept healthy as any running release.
  clear_calls
  reconcile
  [ "$(st .state)" = waiting ]
  [ "$(st .running.release)" = "$FIRST" ]
  [[ "$(st .warning)" == "pull of"* ]]
  all_up
  rm "$STUB_DIR/pull_fails_$REL"
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
}

@test "a person brought the old release back without a hold file: nothing says that OpenKAT is down" {
  cut_off_and_down
  touch "$STUB_DIR/pull_fails_$REL"
  by_hand "$FIRST"
  clear_calls
  reconcile
  [ -z "$(ups)" ]
  [ "$(st .state)" = waiting ]
  [ "$(st .running.release)" = "$FIRST" ]
  [[ "$(st .warning)" == "pull of"* ]]
  [[ "$(st .warning)" != *"is down"* ]]
  [ "$(state .down)" = null ]
}

@test "the old release is not brought back while a volume is missing" {
  cut_off_and_down
  rm "$STUB_DIR/up_fails_$FIRST"
  touch "$STUB_DIR/volume_missing_xtdb-data" "$STUB_DIR/pull_fails_$REL"
  clear_calls
  reconcile
  [ -z "$(ups)" ]
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"OpenKAT is down"*"volume openkat_xtdb-data"* ]]
}

@test "the old release comes back open on a later run: stopped and held at once" {
  cut_off_and_down
  rm "$STUB_DIR/up_fails_$FIRST"
  opened
  clear_calls
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"$STOPPED"* ]]
  [ -e "$OKAT_ROOT/hold" ]
  [ "$(steps)" = "up stop-others " ]
}

@test "cut off twice, and the old release does not come back: broken and held" {
  next_images
  killed_at openkat_xtdb-data:
  reconcile
  killed_at openkat_xtdb-data:
  touch "$STUB_DIR/up_fails_$FIRST"
  reconcile
  [[ "$(head -n 1 "$OKAT_ROOT/hold")" == "the snapshot before release $REL was cut off twice; OpenKAT is down"* ]]
  says_down
}

@test "killed while the old release is brought back: the next run brings it back" {
  next_images
  touch "$STUB_DIR/pg_dumpall_fails"
  killed_at --remove-orphans
  [ -e "$STUB_DIR/stopped_rocky" ]
  [ ! -e "$OKAT_ROOT/hold" ]
  # Also when that one is killed too.
  killed_at --remove-orphans
  [ ! -e "$OKAT_ROOT/hold" ]
  reconcile
  old_release_back
  # The retry fails in the ordinary way.
  reconcile
  snapshot_failed "database dump failed"
  all_up
}

@test "cut off, then a failed fetch or no daemon: the old release still comes back" {
  next_images
  killed_at openkat_xtdb-data:
  touch "$STUB_DIR/daemon_down"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"docker daemon not reachable"* ]]
  [[ "$(st .warning)" == *"was cut off"*"OpenKAT is down"* ]]
  [ -z "$(ups)" ]
  rm "$STUB_DIR/daemon_down"
  mv "$OKAT_REPO_URL" "$OKAT_REPO_URL.away"
  reconcile
  old_release_back
  reconcile
  [ "$(st .state)" = waiting ]
  [[ "$(st .warning)" == "fetch of main"* ]]
  [[ "$(st .warning)" != *"is down"* ]]
}

@test "cut off, then held by a person: nothing starts, and every run says that OpenKAT is down" {
  next_images
  killed_at openkat_xtdb-data:
  echo "maintenance" >"$OKAT_ROOT/hold"
  clear_calls
  for _ in 1 2; do
    reconcile
    [ "$(st .state)" = held ]
    [ "$(st .hold_reason)" = maintenance ]
    [[ "$(st .warning)" == *"the snapshot before release $REL was cut off: OpenKAT is down"* ]]
  done
  [ -z "$(steps)" ]
  [ "$(cat "$OKAT_ROOT/hold")" = maintenance ]
  rm "$OKAT_ROOT/hold"
  reconcile
  old_release_back
}

@test "cut off and held, then brought up by a person: nothing says that OpenKAT is down" {
  next_images
  killed_at openkat_xtdb-data:
  echo "maintenance" >"$OKAT_ROOT/hold"
  by_hand "$FIRST"
  reconcile
  [ "$(st .state)" = held ]
  [ "$(st .warning)" = null ]
  [ "$(state .snapshot_busy)" = null ]
}

@test "nothing is stopped when the run cannot note that it starts a snapshot" {
  next_images
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\ncase "$*" in *".snapshot_busy = {"*) exit 2 ;; esac\nexec "%s" "$@"\n' "$(command -v jq)" >"$BATS_TEST_TMPDIR/bin/jq"
  chmod +x "$BATS_TEST_TMPDIR/bin/jq"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" reconcile
  [ "$(steps)" = "pull " ]
  snapshot_failed "writing state.json failed"
}

@test "the snapshot notes that it is busy before the first stop" {
  next_images
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\ncase " $* " in *" stop "*) jq -r .snapshot_busy.release "%s" >>"%s/noted" ;; esac\nexec "%s" "$@"\n' \
    "$OKAT_ROOT/state.json" "$STUB_DIR" "$SRC/test/stubs/docker" >"$BATS_TEST_TMPDIR/bin/docker"
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" reconcile
  [ "$(head -n 1 "$STUB_DIR/noted")" = "$REL" ]
  [ "$(state .snapshot_busy)" = null ]
}

@test "a run killed during the snapshot, then main goes back: the running release comes back" {
  next_images
  killed_at openkat_xtdb-data:
  write_compose
  push back
  [ "$REL" = "$FIRST" ]
  reconcile
  all_up
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$FIRST" ]
  [ ! -e "$STUB_DIR/stopped_postgres" ] && [ ! -e "$STUB_DIR/stopped_rocky" ]
  [ -z "$(snapshots)" ]
}

@test "a run that cannot record its snapshot or the risk deploys nothing and brings the running release back" {
  next_images
  mkdir "$BATS_TEST_TMPDIR/bin"
  for what in last_backup migration_risk; do
    cat >"$BATS_TEST_TMPDIR/bin/jq" <<EOF
#!/bin/sh
case "\$*" in *".$what = {"*) exit 2 ;; esac
exec "$(command -v jq)" "\$@"
EOF
    chmod +x "$BATS_TEST_TMPDIR/bin/jq"
    rm -rf "$OKAT_ROOT/hold" "$OKAT_ROOT"/backups/pre-*
    clear_calls
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" reconcile
    [ "$(st .state)" = failed ]
    [ "$(st .last_attempt.result)" = snapshot-failed ]
    [[ "$(st .last_attempt.error)" == *"writing state.json failed"* ]]
    back_up
  done
}

@test "only the newest five snapshots are kept, and never the one migration_risk names" {
  deploy first
  for n in 2 3 4 5 6 7; do
    write_compose "docker.underdark.nl/librekat/openkat-rocky:v1.23.0@sha256:$(digest "$n")" "" "change $n"
    deploy "change $n"
  done
  [ "$(snapshots | wc -l)" -eq 5 ]
  for s in $(snapshots); do complete "$s"; done
  [ -d "$OKAT_ROOT/backups/$(st .last_backup.snapshot)" ]
  # Other things in backups/ neither count nor go.
  rm -r "$OKAT_ROOT"/backups/pre-*
  mkdir "$OKAT_ROOT/backups/nightly"
  write_compose "$OK_NEWER" "" "change 8"
  push "change 8"
  killed_after_up
  echo unhealthy >"$STUB_DIR/ps_health" # or it would be finished as it is
  touch "$STUB_DIR/up_heals"
  age_snapshot
  before=$(state .migration_risk.snapshot)
  # One snapshot is kept, and the older one because it is named.
  export OKAT_KEEP_SNAPSHOTS=1
  reconcile
  [ "$(st .state)" = running ]
  [ "$(snapshots | sort | tr '\n' ' ')" = "$(printf '%s\n' nightly "$before" "$(state .last_backup.snapshot)" | sort | tr '\n' ' ')" ]
}

@test "a failed snapshot prunes nothing" {
  deploy first
  write_compose "$OK_REF2" "" second
  deploy second
  kept=$(snapshots)
  export OKAT_KEEP_SNAPSHOTS=1
  write_compose "$OK_REF2" "$PG_MINOR" third
  push third
  touch "$STUB_DIR/tar_fails_bytes-data"
  reconcile
  [ "$(st .last_attempt.result)" = snapshot-failed ]
  [ "$(snapshots)" = "$kept" ]
  [ "$(st .last_backup.snapshot)" = "$kept" ]
}

# fail_next [rocky ref] [postgres ref] [xtdb ref]: push a change with these
# images whose `up` fails; sets $FIRST to the release that ran before.
fail_next() {
  deploy first
  FIRST=$REL
  write_compose "${1:-}" "${2:-}" second "${3:-}"
  push second
  touch "$STUB_DIR/up_fails_$REL"
  clear_calls
  run reconcile
  [ "$status" -eq 0 ]
}

@test "a failed deploy with unchanged images restores the previous release" {
  fail_next
  [ "$(ups | wc -l)" -eq 2 ]
  ups | tail -n 1 | grep -q "releases/$FIRST/compose.yml"
  [ "$(st .state)" = failed ]
  [ "$(st .running.release)" = "$FIRST" ]
  [ "$(st .last_attempt.release)" = "$REL" ]
  [ "$(st .last_attempt.result)" = restored ]
  [ ! -e "$OKAT_ROOT/hold" ]
  [ "$(readlink "$OKAT_ROOT/current")" = "releases/$FIRST" ]
}

@test "a failed deploy after an OpenKAT digest change restores nothing and holds" {
  fail_next "$OK_REF2"
  [ "$(ups | wc -l)" -eq 1 ]
  [ "$(st .state)" = failed ]
  [ "$(st .running)" = null ]
  [ "$(st .previous.release)" = "$FIRST" ]
  [ -e "$OKAT_ROOT/hold" ]
  grep -q "$(st .last_backup.snapshot)" "$OKAT_ROOT/hold"
  case "$(st .warning)" in *hold*) ;; *) false ;; esac
  [ "$(state .migration_risk.images.rocky)" = "$OK_REF2" ]
}

# one_service_fails <service> <ref>: a failed deploy that changes the image of
# this service alone takes a snapshot, restores nothing and holds.
one_service_fails() {
  deploy first
  first=$REL
  write_compose "" "" second
  set_image "$1" "$2"
  push second
  touch "$STUB_DIR/up_fails_$REL"
  clear_calls
  reconcile
  [ "$(dumps | wc -l)" -eq 1 ]
  [ "$(ups | wc -l)" -eq 1 ]
  [ "$(st .state)" = failed ]
  [ "$(st .last_attempt.result)" = failed ]
  [ "$(st .running)" = null ]
  [ "$(st .previous.release)" = "$first" ]
  grep -q "$(st .last_backup.snapshot)" "$OKAT_ROOT/hold"
  [ "$(state ".migration_risk.images.$1")" = "$2" ]
}

@test "a failed deploy after a digest change of bytes alone restores nothing and holds" {
  one_service_fails bytes "$(ok bytes "$OK_REF2")"
}

@test "a failed deploy after a digest change of katalogus alone restores nothing and holds" {
  one_service_fails katalogus "$(ok boefjes "$OK_REF2")"
}

@test "a failed deploy after a digest change of rocky_worker alone restores nothing and holds" {
  one_service_fails rocky_worker "$OK_REF2"
}

# add_service <service> <ref>: one more service, before caddy.
add_service() {
  local f="$WORK/deployment/openkat/compose.yml"
  awk -v svc="$1" -v ref="$2" '
    /^  caddy:/ { print "  " svc ":"; print "    image: " ref }
    { print }' "$f" >"$f.new"
  mv "$f.new" "$f"
}

@test "a service added or removed with an image that owns data counts as an image change" {
  deploy first
  add_service katalogus_two "$(ok boefjes)"
  clear_calls
  deploy added
  [ "$(dumps | wc -l)" -eq 1 ]
  write_compose
  push removed
  touch "$STUB_DIR/up_fails_$REL"
  clear_calls
  reconcile
  [ "$(dumps | wc -l)" -eq 1 ]
  [ "$(ups | wc -l)" -eq 1 ]
  [ -e "$OKAT_ROOT/hold" ]
}

@test "a failed deploy after an XTDB ref change restores nothing and holds" {
  fail_next "" "" "$XT_REF2"
  [ "$(ups | wc -l)" -eq 1 ]
  [ "$(st .state)" = failed ]
  [ "$(st .running)" = null ]
  [ "$(st .previous.release)" = "$FIRST" ]
  [ -e "$OKAT_ROOT/hold" ]
  grep -q "$(st .last_backup.snapshot)" "$OKAT_ROOT/hold"
  [ "$(state .migration_risk.images.crux)" = "$XT_REF2" ]
}

@test "while held, an unhealthy stack is not re-applied" {
  fail_next "$OK_REF2"
  echo unhealthy >"$STUB_DIR/ps_health"
  clear_calls
  run reconcile
  [ "$status" -eq 0 ]
  [ -z "$(ups)" ]
  [ "$(st .state)" = held ]
}

@test "a PostgreSQL digest change restores nothing and holds" {
  fail_next "" "$PG_MINOR"
  [ "$(ups | wc -l)" -eq 1 ]
  [ "$(st .state)" = failed ]
  [ "$(st .running)" = null ]
  [ "$(st .previous.release)" = "$FIRST" ]
  [ -e "$OKAT_ROOT/hold" ]
  grep -q "$(st .last_backup.snapshot)" "$OKAT_ROOT/hold"
  [ "$(state .migration_risk.images.postgres)" = "$PG_MINOR" ]
  # Nor does main going back to the old digest start the old release.
  rm "$OKAT_ROOT/hold"
  write_compose
  push back
  [ "$REL" = "$FIRST" ]
  clear_calls
  reconcile
  [ -z "$(ups)" ]
  [ "$(st .state)" = failed ]
  case "$(st .warning)" in *adopt*) ;; *) false ;; esac
}

@test "a PostgreSQL major change restores nothing and holds" {
  fail_next "" "$PG_MAJOR"
  [ "$(ups | wc -l)" -eq 1 ]
  [ -e "$OKAT_ROOT/hold" ]
  [ "$(st .state)" = failed ]
  [ "$(state .migration_risk.images.postgres)" = "$PG_MAJOR" ]
}

@test "a failed release is not retried until retry" {
  fail_next
  second=$REL
  clear_calls
  run reconcile
  [ -z "$(ups)" ]
  [ "$(st .state)" = failed ]
  rm "$STUB_DIR/up_fails_$second"
  run reconcile retry "$second"
  [ "$status" -eq 0 ]
  run reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$second" ]
}

@test "retry and adopt refuse an unknown release" {
  deploy first
  run reconcile retry 0123456789ab
  [ "$status" -eq 2 ]
  run reconcile adopt 0123456789ab
  [ "$status" -eq 2 ]
  run reconcile adopt "not-an-id"
  [ "$status" -eq 2 ]
}

@test "adopt records a release brought up by hand" {
  fail_next "$OK_REF2"
  second=$REL
  by_hand "$FIRST"
  run reconcile adopt "$FIRST"
  [ "$status" -eq 0 ]
  [ "$(st .running.release)" = "$FIRST" ]
  [ "$(st .state)" = running ]
  [ "$(readlink "$OKAT_ROOT/current")" = "releases/$FIRST" ]
  rm "$OKAT_ROOT/hold"
  clear_calls
  run reconcile
  # main still defines the failed release: it is not retried, and what runs is kept.
  [ -z "$(ups)" ]
  [ "$(st .state)" = failed ]
  [ "$(st .running.release)" = "$FIRST" ]
  [ "$(st .target.release)" = "$second" ]
}

@test "adopt refuses a release that is not healthy" {
  fail_next "$OK_REF2"
  by_hand "$FIRST"
  echo unhealthy >"$STUB_DIR/ps_health"
  run reconcile adopt "$FIRST"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not healthy or not running"* ]]
  [ "$(st .running)" = null ]
}

@test "a failed restore is broken" {
  deploy first
  touch "$STUB_DIR/up_fails_$REL"
  write_compose "" "" second
  push second
  touch "$STUB_DIR/up_fails_$REL"
  run reconcile
  [ "$status" -eq 0 ]
  [ "$(st .state)" = broken ]
  [ "$(st .running)" = null ]
  case "$(st .warning)" in "restore of"*) ;; *) false ;; esac
}

@test "a failed target keeps an unhealthy running release re-applied" {
  fail_next
  echo unhealthy >"$STUB_DIR/ps_health"
  clear_calls
  run reconcile
  [ "$status" -eq 0 ]
  ups | grep -q "releases/$FIRST/compose.yml"
  [ -z "$(dumps)" ]
  case "$(st .warning)" in *"re-appl"*) ;; *) false ;; esac
}

@test "releases are pruned to running and previous" {
  deploy first
  write_compose "" "" second
  deploy second
  second=$REL
  write_compose "" "" third
  deploy third
  [ "$(find "$OKAT_ROOT/releases" -mindepth 1 -maxdepth 1 | wc -l)" -eq 2 ]
  [ -d "$OKAT_ROOT/releases/$second" ]
  [ -d "$OKAT_ROOT/releases/$REL" ]
}

@test "a failed up that prints a secret does not publish it" {
  deploy first
  echo SECRET-MARKER-2 >"$STUB_DIR/up_prints_secret"
  write_compose "" "" second
  push second
  run reconcile
  [ "$status" -eq 0 ]
  absent -q SECRET-MARKER "$STATUS"
  absent -q SECRET-MARKER "$OKAT_ROOT/state.json"
  case "$(st .last_attempt.error)" in *"compose up"*journal*) ;; *) false ;; esac
  # The output goes to the journal (stderr) instead, without the secret.
  case "$output" in *'unterminated quoted value "[redacted]'*) ;; *) false ;; esac
  case "$output" in *SECRET-MARKER*) false ;; esac
}

@test "the journal gets no .env value, of a longer one no part, and nothing when .env cannot be read" {
  deploy first
  # A value that begins with another one, a quoted one, and a line that is no setting.
  printf 'POSTGRES_PASSWORD=SECRET-MARKER-1\nQUEUE_URI="SECRET-MARKER-1/TAIL-3"\nLOOSE-LINE-4\n' >"$OKAT_ROOT/.env"
  echo 'SECRET-MARKER-1/TAIL-3 LOOSE-LINE-4' >"$STUB_DIR/up_prints_secret"
  write_compose "" "" second
  push second
  run reconcile
  [ "$status" -eq 0 ]
  case "$output" in *'value "[redacted] [redacted]'*) ;; *) false ;; esac
  case "$output" in *SECRET-MARKER* | *TAIL-3* | *LOOSE-LINE*) false ;; esac
  rm "$OKAT_ROOT/.env"
  mkdir "$OKAT_ROOT/.env" # cannot be read, also not by root
  write_compose "" "" third
  push third
  run reconcile
  [ "$status" -eq 0 ]
  case "$output" in *'cannot be shown'*) ;; *) false ;; esac
  case "$output" in *SECRET-MARKER* | *TAIL-3* | *LOOSE-LINE*) false ;; esac
}

@test "a .env value that reaches a published string is redacted" {
  deploy first
  export OKAT_REPO_URL="$BATS_TEST_TMPDIR/SECRET-MARKER-1/missing.git"
  run reconcile
  [ "$status" -eq 0 ]
  absent -q SECRET-MARKER-1 "$STATUS"
  case "$(st .warning)" in *redacted*) ;; *) false ;; esac
}

@test "an unhealthy running release whose re-apply fails is neither rolled back nor held" {
  write_compose "" "" first
  deploy first
  first=$REL
  write_compose "$OK_REF2" "" second
  deploy second
  second=$REL
  echo unhealthy >"$STUB_DIR/ps_health"
  clear_calls
  run reconcile
  [ "$status" -eq 0 ]
  [ -z "$(ups | grep -v "releases/$second/")" ]
  [ ! -e "$OKAT_ROOT/hold" ]
  [ "$(st .running.release)" = "$second" ]
  [ "$(state '.failed | length')" -eq 0 ]
  [ "$(st .state)" = failed ]
  [ "$(st .last_attempt.result)" = reapply-failed ]
  rm "$STUB_DIR/ps_health"
  run reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$second" ]
}

@test "a failed pull waits: no snapshot, no hold, not marked failed" {
  deploy first
  first=$REL
  write_compose "$OK_REF2" "" second
  push second
  touch "$STUB_DIR/pull_fails_$REL"
  clear_calls
  run reconcile
  [ "$status" -eq 0 ]
  [ -z "$(ups)" ]
  [ -z "$(dumps)" ]
  [ ! -e "$OKAT_ROOT/hold" ]
  [ "$(state '.failed | length')" -eq 0 ]
  [ "$(st .state)" = waiting ]
  [ "$(st .running.release)" = "$first" ]
  case "$(st .warning)" in "pull of"*) ;; *) false ;; esac
  rm "$STUB_DIR/pull_fails_$REL"
  run reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
}

@test "after a failure with an image change, a revert is refused until adopt" {
  fail_next "$OK_REF2"
  second=$REL
  rm "$OKAT_ROOT/hold"
  write_compose "" "" "revert"
  push revert
  clear_calls
  run reconcile
  [ "$status" -eq 0 ]
  [ -z "$(ups)" ]
  [ -z "$(dumps)" ]
  [ "$(st .state)" = failed ]
  case "$(st .warning)" in *adopt*) ;; *) false ;; esac
  # Forward, with the new OpenKAT images, is allowed.
  write_compose "$OK_REF2" "" "forward fix"
  push "forward fix"
  run reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
}

@test "adopt waits for a busy run, and says so when it gives up" {
  deploy first
  export OKAT_LOCK_WAIT=1
  run sh -c "flock -n 9 && sh '$SCRIPT' adopt $REL" 9>"$OKAT_ROOT/reconcile.lock"
  [ "$status" -eq 1 ]
  case "$output" in *busy*) ;; *) false ;; esac
}

@test "the first run deploys without a snapshot" {
  push first; reconcile
  [ "$(st .state)" = running ]; [ -z "$(dumps)" ]
}

@test "after a first start that failed, the next release deploys without a snapshot" {
  push first; touch "$STUB_DIR/up_fails_$REL"; reconcile
  [ "$(st .state)" = failed ]; [ ! -e "$OKAT_ROOT/hold" ]
  write_compose "$OK_REF2" "$PG_REF" second; push second; reconcile
  [ "$(st .state)" = running ]; [ -z "$(dumps)" ]
}

@test "after a first start that failed, a release with other images deploys" {
  push first
  touch "$STUB_DIR/up_fails_$REL"
  reconcile
  [ "$(st .state)" = failed ]
  [ "$(st .running)" = null ]
  [ "$(state .migration_risk)" = null ]
  [ "$(state .ever_ran)" = false ]
  write_compose "$OK_REF2" "$PG_MAJOR" second "$XT_REF2"
  push second
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
}

@test "a failed deploy does not clear ever_ran: the next one still needs its snapshot" {
  fail_next "$OK_REF2"
  [ "$(st .running)" = null ]
  [ "$(state .ever_ran)" = true ]
  rm "$OKAT_ROOT/hold"
  rm -r "$OKAT_ROOT"/backups/pre-* # with it, the run would wait (below)
  write_compose "$OK_REF2" "" "forward fix"
  push "forward fix"
  touch "$STUB_DIR/pg_dumpall_fails"
  clear_calls
  reconcile
  [ -z "$(ups)" ]
  [ "$(st .state)" = broken ] # stopped for the snapshot, and nothing may start
  [[ "$(st .warning)" == *"OpenKAT is down"* ]]
  case "$(st .last_attempt.error)" in *dump*) ;; *) false ;; esac
}

@test "the state never names a running release without ever_ran" {
  # A run can be killed between two writes of state.json: look at each of them.
  mkdir "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/mv" <<EOF
#!/bin/sh
$(command -v mv) "\$@" || exit 1
case "\$*" in *state.json) jq -c '[.running != null, .ever_ran]' "$OKAT_ROOT/state.json" >>"$STUB_DIR/writes" ;; esac
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/mv"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  deploy first
  grep -qxF '[true,true]' "$STUB_DIR/writes"
  absent -xF '[true,false]' "$STUB_DIR/writes"
}

@test "after adopt, an image change takes a snapshot first" {
  push first
  touch "$STUB_DIR/up_fails_$REL"
  reconcile
  # A person brings the same release up by hand.
  by_hand "$REL"
  reconcile adopt "$REL"
  [ "$(st .state)" = running ]
  [ "$(state .ever_ran)" = true ]
  write_compose "$OK_REF2" "" second
  deploy second
  [ "$(dumps | wc -l)" -eq 1 ]
}

@test "no run ever removes a volume" {
  deploy first; run calls; [[ "$output" != *" down"* ]]; [[ "$output" != *"volume rm"* ]]
}

@test "every docker call that changes something names project openkat" {
  fail_next # a deploy, a failed deploy and a restore
  reconcile adopt "$FIRST"
  echo unhealthy >"$STUB_DIR/ps_health" # and a re-apply
  reconcile
  [ "$(ups | wc -l)" -ge 3 ]
  # What is left after the read-only calls and the project's own.
  run sh -c "grep '^docker ' '$STUB_DIR/calls.log' | grep -v -e '^docker info' -e '^docker inspect ' -e '^docker image inspect ' \\
    -e '^docker compose -p openkat -f $OKAT_ROOT/releases/'"
  [ -z "$output" ]
  run calls
  [[ "$output" != *" down"* ]]
  [[ "$output" != *" -v"* ]]
}

@test "the real compose.yml deploys, and its images are read" {
  cp "$SRC/../compose.yml" "$WORK/deployment/openkat/compose.yml"
  cp "$SRC/../Caddyfile" "$WORK/deployment/openkat/Caddyfile"
  deploy real
  for k in rocky octopoes boefjes bytes mula; do
    [[ "$(st ".running.images.$k.ref")" == docker.underdark.nl/librekat/openkat-*:v*@sha256:* ]]
    [[ "$(st ".running.images.$k.digest")" == docker.underdark.nl/librekat/openkat-*@sha256:* ]]
  done
  [[ "$(st .running.images.postgres.ref)" == postgres:*@sha256:* ]]
  [[ "$(st .running.images.xtdb.ref)" == docker.underdark.nl/librekat/xtdb-http-multinode:v*@sha256:* ]]
  [ "$(st '.running.images | keys | join(" ")')" = "boefjes bytes mula octopoes postgres rocky xtdb" ]
  [ "$(st '[.running.images[].digest | select(. == null)] | length')" -eq 0 ]
}

@test "the real compose.yml: its fourteen services and its seven health checks are read" {
  cp "$SRC/../compose.yml" "$WORK/deployment/openkat/compose.yml"
  deploy real
  # Every service unhealthy that can be: exactly the seven with a health check are recreated.
  echo unhealthy >"$STUB_DIR/ps_health"
  touch "$STUB_DIR/recreate_heals"
  clear_calls
  reconcile
  [ "$(st .state)" = running ]
  [[ "$(ups | tail -n 1)" == *" --force-recreate --no-deps $CHECKED" ]]
  # And a service without one that has exited is found as well.
  echo exited >"$STUB_DIR/ps_state_octopoes_api_scanprofiles"
  touch "$STUB_DIR/recreate_heals"
  clear_calls
  reconcile
  [[ "$(ups | tail -n 1)" == *" --force-recreate --no-deps octopoes_api_scanprofiles" ]]
  # adopt checks the image of every one of the fourteen.
  run reconcile adopt "$REL"
  [ "$status" -eq 0 ]
  for s in $SERVICES; do calls | grep '^docker inspect .*com.docker.compose.service' | tail -n 1 | grep -qw "id-$s"; done
}

# --- What verification asks of the services ---

@test "a release is verified when every service with a health check is healthy and every other one runs" {
  push first
  reconcile
  [ "$(st .state)" = running ]
  # One `compose ps` answers for all fourteen.
  [ "$(calls | grep -c '^docker compose .* ps -a --format json$')" -eq 1 ]
}

@test "a service without a health check that is not running fails verification" {
  push first
  echo exited >"$STUB_DIR/ps_state_crux"
  reconcile
  [ "$(st .state)" = failed ]
  [[ "$(st .last_attempt.error)" == *"not healthy or not running in release $REL: crux (exited)" ]]
}

@test "a service with a health check that is only running fails verification" {
  push first
  echo starting >"$STUB_DIR/ps_health_scheduler"
  reconcile
  [ "$(st .state)" = failed ]
  [[ "$(st .last_attempt.error)" == *": scheduler (starting, running)" ]]
}

@test "a service without a container fails verification, and every fault is named" {
  push first
  touch "$STUB_DIR/ps_missing_caddy"
  echo unhealthy >"$STUB_DIR/ps_health_rocky"
  reconcile
  [ "$(st .state)" = failed ]
  [[ "$(st .last_attempt.error)" == *": rocky (unhealthy, running), caddy (no container)" ]]
}

@test "a release is verified when every service is healthy, the login page asks for a login, and Rocky reports the pinned version" {
  push first
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .warning)" = null ]
  calls | grep '^curl .* -H Host: openkat.open-regels.nl .*http://127.0.0.1:8000/en/login/$'
  calls | grep '^curl .* -H Host: openkat.open-regels.nl .*http://127.0.0.1:8000/en/crisis-room/$'
  calls | grep '^curl .* -H Host: openkat.open-regels.nl .*http://127.0.0.1:8000/api/v1/__okat_probe__/$'
  [ "$(calls | grep '__version__')" = "docker compose -p openkat -f $OKAT_ROOT/releases/$REL/compose.yml --env-file $OKAT_ROOT/.env exec -T rocky python3 -c from rocky.version import __version__; print(__version__)" ]
  [ -z "$(stops)" ]
}

@test "Rocky reporting another version fails verification" {
  push first
  echo 1.22.1 >"$STUB_DIR/rocky_version"
  reconcile
  [ "$(st .state)" = failed ]
  [[ "$(st .last_attempt.error)" == *"Rocky reports version 1.22.1, release $REL pins 1.23.0" ]]
  [ -z "$(stops)" ]
  # Nor does one that reports nothing pass.
  : >"$STUB_DIR/rocky_version"
  write_compose "" "" second
  push second
  reconcile
  [ "$(st .state)" = failed ]
  [[ "$(st .last_attempt.error)" == *"Rocky reports version none"* ]]
}

@test "a container running another digest than compose.yml pins fails verification" {
  push first
  echo "docker.underdark.nl/librekat/openkat-rocky@sha256:$D2" >"$STUB_DIR/image_digest_rocky"
  reconcile
  [ "$(st .state)" = failed ]
  [[ "$(st .last_attempt.error)" == *"rocky does not run the image release $REL pins"* ]]
}

@test "every service is held to its digest, not one for each image" {
  for s in $SERVICES; do
    write_compose "" "" "digest of $s"
    push "digest of $s"
    ref=$(sed -n "/^  $s:/,/image:/ s/^    image: //p" "$WORK/deployment/openkat/compose.yml")
    echo "$(echo "$ref" | sed 's/:[^:/]*@.*//')@sha256:$(digest e)" >"$STUB_DIR/image_digest_$s"
    reconcile
    [ "$(st .state)" = failed ]
    [ "$(st .last_attempt.release)" = "$REL" ]
    [[ "$(st .last_attempt.error)" == *"$s does not run the image release $REL pins"* ]]
    rm "$STUB_DIR/image_digest_$s"
  done
}

@test "one docker inspect answers for the images of all containers" {
  deploy first
  clear_calls
  reconcile
  [ "$(st .state)" = running ]
  [ "$(calls | grep -c '^docker inspect ')" -eq 1 ]
  [ "$(calls | grep -c '^docker image inspect ')" -eq 1 ]
}

@test "a container or an image that docker leaves out fails verification" {
  push first
  touch "$STUB_DIR/inspect_misses_normalizer"
  reconcile
  [ "$(st .state)" = failed ]
  [[ "$(st .last_attempt.error)" == *"which images the containers of release $REL run cannot be told"* ]]
  rm "$STUB_DIR/inspect_misses_normalizer"
  touch "$STUB_DIR/image_missing_normalizer"
  write_compose "" "" second
  push second
  reconcile
  [ "$(st .state)" = failed ]
  [[ "$(st .last_attempt.error)" == *"which images the containers of release $REL run cannot be told"* ]]
}

@test "digests that cannot be put beside the containers fail verification" {
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\ncase $* in *digests*) exit 1 ;; esac\nexec %s "$@"\n' "$(command -v paste)" >"$BATS_TEST_TMPDIR/bin/paste"
  chmod +x "$BATS_TEST_TMPDIR/bin/paste"
  push first
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" reconcile
  [ "$(st .state)" = failed ]
  [[ "$(st .last_attempt.error)" == *"which images the containers of release $REL run cannot be told"* ]]
  [[ "$(st .last_attempt.error)" != *"does not run the image"* ]]
}

@test "a service of the running release with another digest is recreated, alone" {
  deploy first
  echo "docker.underdark.nl/librekat/openkat-boefjes@sha256:$D2" >"$STUB_DIR/image_digest_katalogus"
  clear_calls
  reconcile
  [ "$(st .state)" = failed ]
  [[ "$(ups | tail -n 1)" == *" --force-recreate --no-deps katalogus" ]]
  [ "$(st .last_attempt.result)" = reapply-failed ]
}

@test "another answer of the login page, the crisis room or the missing path fails verification, and stops nothing" {
  n=0
  while read -r file value text; do
    n=$((n + 1))
    echo "$value" >"$STUB_DIR/$file"
    write_compose "" "" "answer $n"
    push "answer $n"
    clear_calls
    reconcile
    [ "$(st .state)" = failed ]
    [[ "$(st .last_attempt.error)" == *"$text"* ]]
    absent '^sleep' "$STUB_DIR/calls.log"
    [ -z "$(stops)" ]
    [ ! -e "$OKAT_ROOT/hold" ]
    rm "$STUB_DIR/$file"
  done <<EOF
login_status 500 /en/login/ answered 500, expected 200
crisis_status 500 /en/crisis-room/ answered 500, expected a redirect to the login page
crisis_redirect /en/onboarding/ /en/crisis-room/ answered 302, expected a redirect to the login page
api_status 500 /api/v1/__okat_probe__/ answered 500, expected 404
EOF
  [ "$n" -eq 4 ]
}

@test "verification waits for a Rocky that does not answer yet, up to OKAT_VERIFY_TRIES" {
  push first
  echo 27 >"$STUB_DIR/rocky_refused" # nine looks at three pages
  reconcile
  [ "$(st .state)" = running ]
  [ "$(calls | grep -c '^sleep 3$')" -eq 9 ]
  write_compose "" "" second
  push second
  echo 99 >"$STUB_DIR/rocky_refused"
  export OKAT_VERIFY_TRIES=4
  clear_calls
  reconcile
  [ "$(st .state)" = broken ] # the restore gets no answer either
  [[ "$(st .last_attempt.error)" == *"gave no answer in 4 tries" ]]
  [ "$(calls | grep -c '^sleep 3$')" -eq 6 ]
  [ -z "$(stops)" ]
  [ ! -e "$OKAT_ROOT/hold" ]
}

@test "one lost request to any of the three pages is repeated" {
  for p in login crisis api; do
    write_caddy "$p"
    push "$p"
    echo 1 >"$STUB_DIR/refused_$p"
    clear_calls
    reconcile
    [ "$(st .state)" = running ]
    [ "$(st .running.release)" = "$REL" ]
    [ "$(calls | grep -c '^sleep 3$')" -eq 1 ]
  done
}

@test "a page that never answers fails verification after the last try" {
  export OKAT_VERIFY_TRIES=3
  for p in crisis api; do
    write_caddy "$p"
    push "$p"
    echo 99 >"$STUB_DIR/refused_$p"
    clear_calls
    reconcile
    [ "$(st .state)" = failed ]
    [[ "$(st .last_attempt.error)" == *"gave no answer in 3 tries" ]]
    [ "$(calls | grep -c '^sleep 3$')" -eq 2 ]
    rm "$STUB_DIR/refused_$p"
  done
  [ -z "$(stops)" ]
}

@test "the tries are counted over the three pages together" {
  export OKAT_VERIFY_TRIES=4
  push first
  echo 2 >"$STUB_DIR/refused_login"
  echo 99 >"$STUB_DIR/refused_api"
  reconcile
  [ "$(st .state)" = failed ]
  [ "$(calls | grep -c '^sleep 3$')" -eq 3 ]
}

@test "an open page or a wrong answer ends the tries at once, whatever else is lost" {
  push first
  echo 99 >"$STUB_DIR/refused_login"
  echo 500 >"$STUB_DIR/crisis_status"
  reconcile
  [ "$(st .state)" = failed ]
  [[ "$(st .last_attempt.error)" == *"/en/crisis-room/ answered 500"* ]]
  absent '^sleep' "$STUB_DIR/calls.log"
  write_caddy second
  push second
  echo 200 >"$STUB_DIR/crisis_status"
  reconcile
  [ "$(st .state)" = held ]
  absent '^sleep' "$STUB_DIR/calls.log"
  stopped_once "$REL"
}

@test "a running Rocky that gives no answer is recreated" {
  deploy first
  echo 999 >"$STUB_DIR/rocky_refused"
  export OKAT_VERIFY_TRIES=2
  clear_calls
  reconcile
  [ "$(st .last_attempt.result)" = reapply-failed ]
  [[ "$(ups | tail -n 1)" == *" --force-recreate --no-deps rocky" ]]
  [ -z "$(stops)" ]
}

# --- The seed ---

@test "after a release with other OpenKAT images the seed is loaded before verification" {
  deploy first # a first deploy loads it too
  [ "$(seeds)" = "docker compose -p openkat -f $OKAT_ROOT/releases/$REL/compose.yml --env-file $OKAT_ROOT/.env exec -T rocky python3 manage.py loaddata OOI_database_seed.json" ]
  clear_calls
  write_compose "$OK_REF2" "" second
  deploy second
  order=$(calls | sed -n 's/^docker compose .* up .*/up/p; s/^docker compose .* loaddata .*/seed/p; s/^docker compose .* ps -a --format json$/ps/p; s/^curl .*/curl/p' | uniq | tr '\n' ' ')
  [ "$order" = "up seed ps curl " ]
}

@test "the seed is loaded when the image of one OpenKAT service changes" {
  deploy first
  write_compose "" "" second
  set_image katalogus "$(ok boefjes "$OK_REF2")"
  clear_calls
  deploy second
  [ "$(seeds | wc -l)" -eq 1 ]
}

@test "a Caddyfile-only release loads no seed" {
  deploy first
  clear_calls
  write_caddy second
  deploy second
  [ -z "$(seeds)" ]
  # Nor does one with another PostgreSQL, or a run on the running release.
  write_compose "" "$PG_MINOR" third
  deploy third
  echo unhealthy >"$STUB_DIR/ps_health"
  touch "$STUB_DIR/up_heals"
  reconcile
  [ "$(st .state)" = running ]
  [ -z "$(seeds)" ]
}

@test "a failing seed load fails the deploy" {
  push first
  touch "$STUB_DIR/seed_fails"
  run reconcile
  [ "$status" -eq 0 ]
  [ "$(st .state)" = failed ]
  [ "$(st .running)" = null ]
  [ ! -e "$OKAT_ROOT/hold" ]
  [[ "$(st .last_attempt.error)" == *"loading the seed of release $REL failed"* ]]
  [[ "$output" == *"No fixture named"* ]] # in the journal only
  absent -q "No fixture named" "$STATUS"
  # The next release still loads it: none ran yet.
  rm "$STUB_DIR/seed_fails"
  write_caddy second
  clear_calls
  deploy second
  [ "$(seeds | wc -l)" -eq 1 ]
}

@test "a failing seed load after an image change restores nothing and holds" {
  deploy first
  first=$REL
  write_compose "$OK_REF2" "" second
  push second
  touch "$STUB_DIR/seed_fails"
  clear_calls
  reconcile
  [ "$(ups | wc -l)" -eq 1 ]
  [ "$(st .state)" = failed ]
  [ "$(st .previous.release)" = "$first" ]
  grep -qx "snapshot: $(st .last_backup.snapshot)" "$OKAT_ROOT/hold"
  # Fixed forward with the same images, it is loaded then.
  rm "$OKAT_ROOT/hold" "$STUB_DIR/seed_fails"
  write_compose "$OK_REF2" "" third
  clear_calls
  deploy third
  [ "$(seeds | wc -l)" -eq 1 ]
}

# --- An open site is stopped, unless a restore replaces it ---

STOPPED="the site was open and has been stopped"
OPEN="stopping it failed: the site may still be open"
# What stays in last_attempt and the hold file: a fact that does not go stale.
NOT_STOPPED="the site was open and stopping it failed"
WHY="GET http://127.0.0.1:8000/en/crisis-room/ answered 200 without a session"

# stopped_once <release>: exactly one stop, of every service but PostgreSQL.
stopped_once() {
  [ "$(stops)" = "docker compose -p openkat -f $OKAT_ROOT/releases/$1/compose.yml --env-file $OKAT_ROOT/.env stop $(echo "$SERVICES" | sed 's/ postgres / /')" ]
  [[ "$(stops)" == *" caddy" ]]
}

# opened: the site is open from now on; closed_again: no more.
opened() { echo 200 >"$STUB_DIR/crisis_status"; }
closed_again() { rm "$STUB_DIR/crisis_status"; }

@test "a login page without the login form: the stack is stopped and the hold file written" {
  push first
  : >"$STUB_DIR/login_form"
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
  [ "$(st .running)" = null ]
  [ "$(cat "$OKAT_ROOT/hold")" = "release $REL: $STOPPED (GET http://127.0.0.1:8000/en/login/ answered 200 without the login form)" ]
  [ "$(st .hold_reason)" = "$(cat "$OKAT_ROOT/hold")" ]
}

@test "Django's debug page on a missing path: the stack is stopped and the hold file written" {
  push first
  echo "Using the URLconf" >"$STUB_DIR/debug_page"
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
  [ "$(cat "$OKAT_ROOT/hold")" = "release $REL: $STOPPED (GET http://127.0.0.1:8000/api/v1/__okat_probe__/ answered with Django's debug page: DEBUG is on)" ]
}

@test "the debug page counts while the login page does not work" {
  deploy first
  echo "Using the URLconf" >"$STUB_DIR/debug_page"
  echo 500 >"$STUB_DIR/login_status"
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
}

@test "a login page that is cut off is no answer, and stops nothing" {
  export OKAT_VERIFY_TRIES=2
  deploy first
  for body in "" "<title>OpenKAT</title><form"; do
    printf '%s' "$body" >"$STUB_DIR/cut_login"
    # On an ordinary run.
    reconcile
    [ "$(st .state)" = failed ]
    [ "$(st .last_attempt.result)" = reapply-failed ]
    [[ "$(st .last_attempt.error)" == *"/en/login/ gave no answer in 2 tries" ]]
    [ ! -e "$OKAT_ROOT/hold" ]
    # On a held run.
    echo "manual work" >"$OKAT_ROOT/hold"
    reconcile
    [ "$(st .state)" = held ]
    [ "$(st .warning)" = null ]
    [ -z "$(stops)" ]
    rm "$OKAT_ROOT/hold"
  done
  rm "$STUB_DIR/cut_login"
  reconcile
  [ "$(st .state)" = running ]
}

@test "the debug page counts also when it is cut off" {
  deploy first
  echo "Using the URLconf" >"$STUB_DIR/cut_api"
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
}

@test "a crisis room that answers 200 is open, also when it is cut off" {
  deploy first
  opened
  printf '<title>Open' >"$STUB_DIR/cut_crisis"
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
  [ "$(cat "$OKAT_ROOT/hold")" = "release $REL: $STOPPED ($WHY)" ]
}

@test "a redirect of the crisis room that is cut off is no answer" {
  export OKAT_VERIFY_TRIES=2
  deploy first
  : >"$STUB_DIR/cut_crisis"
  reconcile
  [ "$(st .last_attempt.result)" = reapply-failed ]
  [[ "$(st .last_attempt.error)" == *"/en/crisis-room/ gave no answer in 2 tries" ]]
  [ -z "$(stops)" ]
}

@test "while no page can be written, only an open crisis room is seen" {
  export OKAT_VERIFY_TRIES=2
  deploy first
  touch "$STUB_DIR/disk_full"
  : >"$STUB_DIR/login_form"
  echo "Using the URLconf" >"$STUB_DIR/debug_page"
  reconcile
  [ "$(st .state)" = failed ]
  [ -z "$(stops)" ]
  opened
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
}

# restored_over_an_open_one: a Caddyfile-only release is open; the one before it
# is brought up again, but its normalizer has exited.
restored_over_an_open_one() {
  deploy first
  first=$REL
  write_caddy second
  push second
  echo 200 >"$STUB_DIR/crisis_status_$REL"
  echo exited >"$STUB_DIR/ps_state_normalizer_$first"
}

@test "open, and the restored release is unhealthy but closed: nothing is stopped" {
  restored_over_an_open_one
  reconcile
  [ "$(ups | wc -l)" -eq 3 ]
  [ -z "$(stops)" ]
  [ ! -e "$OKAT_ROOT/hold" ]
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == "restore of $first failed"*"normalizer (exited)" ]]
}

@test "open, and the restored release is unhealthy and open too: stopped, naming that one" {
  restored_over_an_open_one
  echo 200 >"$STUB_DIR/crisis_status_$first"
  reconcile
  stopped_once "$first"
  [ "$(st .state)" = broken ]
  [ "$(cat "$OKAT_ROOT/hold")" = "release $first: $STOPPED ($WHY)" ]
}

@test "open, and the restored release is unhealthy and gives no clear answer: nothing is stopped" {
  restored_over_an_open_one
  echo 500 >"$STUB_DIR/login_status_$first"
  reconcile
  [ -z "$(stops)" ]
  [ ! -e "$OKAT_ROOT/hold" ]
  [ "$(st .state)" = broken ]
}

@test "open, the restore does not come up, and there is no clear answer: the open one is stopped" {
  deploy first
  touch "$STUB_DIR/up_fails_$REL"
  write_caddy second
  push second
  echo 200 >"$STUB_DIR/crisis_status_$REL"
  # verify asks three pages; nothing replaced this release after that.
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\n[ "$(grep -c "^curl" "%s/calls.log")" -lt 6 ] || echo 99 >"%s/rocky_refused"\nexec "%s" "$@"\n' \
    "$STUB_DIR" "$STUB_DIR" "$SRC/test/stubs/curl" >"$BATS_TEST_TMPDIR/bin/curl"
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" reconcile
  stopped_once "$REL"
  [[ "$(cat "$OKAT_ROOT/hold")" == "release $REL: $STOPPED"* ]]
}

@test "an open running site is stopped before anything is repaired" {
  deploy first
  echo unhealthy >"$STUB_DIR/ps_health_scheduler"
  opened
  clear_calls
  reconcile
  stopped_once "$REL"
  [ -z "$(ups)" ]
  [ "$(st .state)" = held ]
  [ "$(st .last_attempt.result)" = reapply-failed ]
  [[ "$(st .last_attempt.error)" == "$WHY"*"$STOPPED" ]]
  [ "$(st .warning)" = "running release $REL is open: $WHY; $STOPPED" ]
}

@test "open after a first deploy: the stack is stopped and held" {
  push first
  opened
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
  [ "$(st .running)" = null ]
  [ "$(cat "$OKAT_ROOT/hold")" = "release $REL: $STOPPED ($WHY)" ]
  [[ "$(st .warning)" == *"$STOPPED"* ]]
  [ "$(st .last_attempt.result)" = failed ]
  [[ "$(st .last_attempt.error)" == *"$WHY"*"$STOPPED"* ]]
}

@test "after that stop, later runs start nothing and still say why; without the hold a new release deploys" {
  push first
  opened
  reconcile
  clear_calls
  reconcile
  write_compose "" "" second
  push second
  reconcile
  [ -z "$(ups)" ]
  [ -z "$(stops)" ]
  [ "$(st .state)" = held ]
  [[ "$(st .hold_reason)" == *"$STOPPED"* ]]
  closed_again
  rm "$OKAT_ROOT/hold"
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  [ -z "$(dumps)" ]
}

@test "open after an image change: the stack is stopped and the hold file written" {
  deploy first
  first=$REL
  write_compose "$OK_REF2" "" second
  push second
  echo 200 >"$STUB_DIR/crisis_status_$REL"
  reconcile
  calls | sed '1,/^docker run .*bytes-data/d' >"$STUB_DIR/after" # past the snapshot
  mv "$STUB_DIR/after" "$STUB_DIR/calls.log"
  stopped_once "$REL"
  [ "$(st .state)" = held ]
  [ "$(st .previous.release)" = "$first" ]
  [ "$(head -n 1 "$OKAT_ROOT/hold")" = "deploy of release $REL failed after an image change; nothing restored" ]
  grep -q "$(st .last_backup.snapshot)" "$OKAT_ROOT/hold"
  [[ "$(st .warning)" == *"hold file written"*"$STOPPED"* ]]
  clear_calls
  reconcile
  [ -z "$(ups)" ]
  [ "$(st .state)" = held ]
  [[ "$(st .last_attempt.error)" == *"$STOPPED"* ]]
}

@test "open after the restore too: the stack is stopped" {
  deploy first
  first=$REL
  write_compose "" "" second
  push second
  opened
  reconcile
  [ "$(ups | wc -l)" -eq 3 ]
  stopped_once "$first"
  [ "$(st .state)" = broken ]
  [ "$(st .running)" = null ]
  [[ "$(st .warning)" == "restore of $first failed"*"$STOPPED"* ]]
  [ -e "$OKAT_ROOT/hold" ]
  clear_calls
  reconcile
  [ -z "$(ups)" ]
}

@test "open, and the restore does not come up: the stack is stopped" {
  deploy first
  touch "$STUB_DIR/up_fails_$REL"
  write_compose "" "" second
  push second
  echo 200 >"$STUB_DIR/crisis_status_$REL"
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = broken ]
  [[ "$(cat "$OKAT_ROOT/hold")" == *"$STOPPED ($WHY)" ]]
}

@test "open, and the restore succeeds: nothing is stopped" {
  deploy first
  first=$REL
  write_compose "" "" second
  push second
  echo 200 >"$STUB_DIR/crisis_status_$REL"
  reconcile
  [ -z "$(stops)" ]
  [ "$(st .running.release)" = "$first" ]
  [ "$(st .last_attempt.result)" = restored ]
  [ "$(st .warning)" = null ]
  [ ! -e "$OKAT_ROOT/hold" ]
}

@test "open on the running release: the stack is stopped and held" {
  deploy first
  opened
  reconcile
  stopped_once "$REL"
  absent -q -e --force-recreate "$STUB_DIR/calls.log"
  [ "$(st .state)" = held ]
  [ "$(st .last_attempt.result)" = reapply-failed ]
  [[ "$(st .last_attempt.error)" == *"$STOPPED"* ]]
  [[ "$(st .warning)" == *"$STOPPED"* ]]
  [ "$(cat "$OKAT_ROOT/hold")" = "release $REL: $STOPPED ($WHY)" ]
  clear_calls
  reconcile
  [ -z "$(ups)" ]
  [ "$(st .state)" = held ]
  [ "$(st .hold_reason)" = "release $REL: $STOPPED ($WHY)" ]
}

@test "open on the running release while the target is a failed one: stopped and held" {
  fail_next
  opened
  reconcile
  stopped_once "$FIRST"
  [ "$(st .state)" = held ]
  [ "$(st .last_attempt.release)" = "$REL" ]
  [[ "$(st .last_attempt.error)" != *"$STOPPED"* ]]
  [ "$(cat "$OKAT_ROOT/hold")" = "release $FIRST: $STOPPED ($WHY)" ]
}

@test "a stop that fails is broken, and every later run says the site may be open and tries again" {
  push first
  opened
  touch "$STUB_DIR/stop_fails"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"$OPEN"* ]]
  [ "$(cat "$OKAT_ROOT/hold")" = "release $REL: $NOT_STOPPED ($WHY)" ]
  for _ in 1 2; do
    clear_calls
    reconcile
    [ -z "$(ups)" ]
    [ "$(stops | wc -l)" -eq 1 ]
    [ "$(st .state)" = held ]
    [[ "$(st .warning)" == *"$OPEN"* ]]
  done
  [[ "$(st .last_attempt.error)" == *"$NOT_STOPPED"* ]]
  absent 'may still be open' "$OKAT_ROOT/state.json"
  # Without the hold file it is broken again.
  rm "$OKAT_ROOT/hold"
  reconcile
  [ "$(st .state)" = broken ]
}

@test "a stop that fails after an image change is broken, and every held run says the site may be open" {
  deploy first
  write_compose "$OK_REF2" "" second
  push second
  echo 200 >"$STUB_DIR/crisis_status_$REL"
  touch "$STUB_DIR/stop_fails_$REL" # not the one of the snapshot
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"$OPEN"* ]]
  [ "$(head -n 1 "$OKAT_ROOT/hold")" = "deploy of release $REL failed after an image change; nothing restored" ]
  reconcile
  [ "$(st .state)" = held ]
  [[ "$(st .warning)" == *"$OPEN"* ]]
}

@test "a stop that fails on the running release is broken, and held" {
  deploy first
  opened
  touch "$STUB_DIR/stop_fails"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"$OPEN"* ]]
  [ "$(cat "$OKAT_ROOT/hold")" = "release $REL: $NOT_STOPPED ($WHY)" ]
}

@test "a stop after which the site is still open counts as failed" {
  push first
  opened
  touch "$STUB_DIR/stop_misses"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"$OPEN"* ]]
}

@test "a stop that failed is repeated on the next run, and the status follows" {
  deploy first
  opened
  touch "$STUB_DIR/stop_fails"
  reconcile
  [ "$(st .state)" = broken ]
  rm "$STUB_DIR/stop_fails"
  clear_calls
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
  [ "$(st .warning)" = "$STOPPED" ]
  [ "$(st .hold_reason)" = "release $REL: $STOPPED ($WHY)" ]
  [[ "$(st .last_attempt.error)" == *"$STOPPED"* ]]
  absent "$NOT_STOPPED" "$STATUS"
  absent 'may still be open' "$STATUS"
}

@test "broken by a failed stop becomes held once a stop works, also when the fetch fails" {
  push first
  opened
  touch "$STUB_DIR/stop_fails"
  reconcile
  [ "$(st .state)" = broken ]
  rm "$STUB_DIR/stop_fails"
  export OKAT_REPO_URL="$BATS_TEST_TMPDIR/missing.git"
  reconcile
  [ "$(st .state)" = held ]
  [[ "$(st .warning)" == "fetch of"*"$STOPPED" ]]
}

@test "broken by a failed restore stays broken when a repeated stop works" {
  deploy first
  write_compose "" "" second
  push second
  opened
  touch "$STUB_DIR/stop_fails"
  reconcile
  [ "$(st .state)" = broken ]
  rm "$STUB_DIR/stop_fails"
  export OKAT_REPO_URL="$BATS_TEST_TMPDIR/missing.git"
  reconcile
  [[ "$(st .warning)" == *"$STOPPED"* ]]
  [ "$(st .state)" = broken ]
}

@test "the stop on a later run uses the release that was open, not any release" {
  push first
  opened
  touch "$STUB_DIR/stop_fails"
  reconcile
  # Another release directory, first in the listing, with other services.
  mkdir "$OKAT_ROOT/releases/000000000000"
  printf 'services:\n  other:\n    image: x\n' >"$OKAT_ROOT/releases/000000000000/compose.yml"
  rm "$STUB_DIR/stop_fails"
  clear_calls
  reconcile
  stopped_once "$REL"
}

@test "once the site asks for a login again, nothing says that it may be open" {
  deploy first
  opened
  touch "$STUB_DIR/stop_fails"
  reconcile
  grep -q 'may still be open' "$STATUS"
  closed_again
  # Also while held: the question at the end of the run gets the answer.
  reconcile
  [ "$(st .state)" = held ]
  absent 'may still be open' "$STATUS"
  rm "$OKAT_ROOT/hold"
  reconcile
  [ "$(st .state)" = running ]
  absent 'may still be open' "$STATUS"
}

@test "once adopt verified the site, nothing says that it may be open" {
  push first
  opened
  touch "$STUB_DIR/stop_fails"
  reconcile
  grep -q 'may still be open' "$STATUS"
  closed_again
  reconcile adopt "$REL"
  [ "$(st .state)" = running ]
  absent 'may still be open' "$STATUS"
}

@test "a site that a person stopped is not reported as open" {
  push first
  opened
  touch "$STUB_DIR/stop_fails"
  reconcile
  grep -q 'may still be open' "$STATUS"
  echo exited >"$STUB_DIR/ps_state_rocky"
  reconcile
  absent 'may still be open' "$STATUS"
}

@test "retry keeps saying that the site may be open, and stops nothing" {
  push first
  opened
  touch "$STUB_DIR/stop_fails"
  reconcile
  clear_calls
  reconcile retry "$REL"
  [ "$(st .warning)" = "the site is open and $OPEN" ]
  [ -z "$(stops)" ]
}

@test "while nobody confirmed that the site is closed, every run says that it may be open" {
  deploy first
  echo "manual work" >"$OKAT_ROOT/hold"
  opened
  touch "$STUB_DIR/stop_fails"
  reconcile
  # No answer, or another status, proves nothing.
  echo 3 >"$STUB_DIR/rocky_refused"
  reconcile
  [[ "$(st .warning)" == *"$OPEN"* ]]
  echo 503 >"$STUB_DIR/crisis_status"
  reconcile
  [[ "$(st .warning)" == *"$OPEN"* ]]
  export OKAT_REPO_URL="$BATS_TEST_TMPDIR/missing.git"
  reconcile
  [[ "$(st .warning)" == "fetch of"*"$OPEN"* ]]
  # And once each.
  [ "$(grep -o 'may still be open' "$STATUS" | wc -l)" -eq 1 ]
}

@test "adopt refuses an open site, and never stops it" {
  fail_next "$OK_REF2"
  by_hand "$FIRST"
  opened
  clear_calls # the snapshot stopped things too
  before=$(cat "$OKAT_ROOT/hold" "$OKAT_ROOT/state.json")
  run reconcile adopt "$FIRST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$WHY"* ]]
  [ -z "$(stops)" ]
  [ "$(cat "$OKAT_ROOT/hold" "$OKAT_ROOT/state.json")" = "$before" ]
}

@test "no answer or a server error on the running release stops nothing" {
  deploy first
  export OKAT_VERIFY_TRIES=2
  for f in login_status crisis_status api_status; do
    echo 503 >"$STUB_DIR/$f"
    reconcile
    [ "$(st .last_attempt.result)" = reapply-failed ]
    rm "$STUB_DIR/$f"
  done
  echo 999 >"$STUB_DIR/rocky_refused"
  reconcile
  [ "$(st .last_attempt.result)" = reapply-failed ]
  [ "$(st .state)" = failed ]
  [ -z "$(stops)" ]
  [ ! -e "$OKAT_ROOT/hold" ]
}

# --- A run that verified nothing asks once more ---

@test "a deploy whose up fails while the site is open: stopped" {
  push first
  opened
  touch "$STUB_DIR/up_fails_late_$REL"
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
  [[ "$(st .last_attempt.error)" == *"compose up"*"$STOPPED"* ]]
}

@test "a failed seed load with an open site: stopped" {
  push first
  opened
  touch "$STUB_DIR/seed_fails"
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
}

@test "a site that comes up after its deploy failed is asked on later runs" {
  push first
  touch "$STUB_DIR/up_fails_$REL"
  reconcile
  [ -z "$(stops)" ]
  by_hand "$REL"
  opened
  clear_calls
  reconcile
  stopped_once "$REL"
  [ -z "$(ups)" ]
  [ "$(st .state)" = held ]
  [[ "$(st .warning)" == *"$STOPPED"* ]]
}

@test "an unhealthy running stack with an open site: stopped and held" {
  deploy first
  echo unhealthy >"$STUB_DIR/ps_health"
  opened
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
  [ "$(cat "$OKAT_ROOT/hold")" = "release $REL: $STOPPED ($WHY)" ]
}

@test "while a person holds, an open site is stopped and the state and hold file stay" {
  deploy first
  echo "manual work" >"$OKAT_ROOT/hold"
  clear_calls
  reconcile
  [ "$(asks)" -eq 3 ]
  [ -z "$(stops)" ]
  [ "$(st .warning)" = null ]
  opened
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
  [ "$(st .hold_reason)" = "manual work" ]
  [[ "$(st .warning)" == *"$STOPPED"* ]]
  [ "$(cat "$OKAT_ROOT/hold")" = "manual work" ]
}

@test "a failed fetch still asks: an open running site is stopped and held" {
  deploy first
  export OKAT_REPO_URL="$BATS_TEST_TMPDIR/missing.git"
  clear_calls
  reconcile
  [ "$(asks)" -eq 3 ]
  [ "$(st .state)" = running ]
  opened
  reconcile
  stopped_once "$REL"
  [ "$(st .state)" = held ]
  [[ "$(st .warning)" == "fetch of"*"$STOPPED"* ]]
  [ "$(cat "$OKAT_ROOT/hold")" = "release $REL: $STOPPED ($WHY)" ]
}

@test "the question at the end is asked once, also without an answer" {
  deploy first
  echo "manual work" >"$OKAT_ROOT/hold"
  echo 99 >"$STUB_DIR/rocky_refused"
  clear_calls
  reconcile
  [ "$(asks)" -eq 3 ]
  absent '^sleep' "$STUB_DIR/calls.log"
  [ "$(st .state)" = held ]
}

# no_writes_after <pattern>: from the first call that matches on, state.json
# cannot be written.
no_writes_after() {
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\ngrep -q "%s" "%s/calls.log" && exit 1\nexec %s "$@"\n' "$1" "$STUB_DIR" "$(command -v mv)" >"$BATS_TEST_TMPDIR/bin/mv"
  chmod +x "$BATS_TEST_TMPDIR/bin/mv"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "a run that breaks off after it saw an open site still stops it" {
  no_writes_after '^curl'
  push first
  opened
  run reconcile
  [ "$status" -ne 0 ]
  stopped_once "$REL"
  # And no later run starts it again.
  [ "$(cat "$OKAT_ROOT/hold")" = "release $REL: $STOPPED ($WHY)" ]
}

@test "a run that breaks off before it verified anything still asks" {
  no_writes_after ' up '
  push first
  touch "$STUB_DIR/up_fails_late_$REL"
  opened
  run reconcile
  [ "$status" -ne 0 ]
  stopped_once "$REL"
  # And no later run starts it again.
  [ "$(cat "$OKAT_ROOT/hold")" = "release $REL: $STOPPED ($WHY)" ]
}

# --- An older image never starts on data a newer one may have changed ---

# killed_after_up: a run that is killed (-9) as soon as `docker compose up` is done.
killed_after_up() {
  mkdir -p "$BATS_TEST_TMPDIR/kill"
  printf '#!/bin/sh\n"%s" "$@"; r=$?\ncase " $* " in *" --no-recreate "*) ;; *" up "*) kill -9 $PPID ;; esac\nexit $r\n' \
    "$SRC/test/stubs/docker" >"$BATS_TEST_TMPDIR/kill/docker"
  chmod +x "$BATS_TEST_TMPDIR/kill/docker"
  PATH="$BATS_TEST_TMPDIR/kill:$PATH" run reconcile
  [ "$status" -eq 137 ]
}

# age_snapshot: make the snapshot from before the upgrade an old one. The next run
# here falls in the same second, and would give its own the same name.
age_snapshot() {
  aged=pre-$REL-20000101T000000Z
  mv "$OKAT_ROOT/backups/$(state .migration_risk.snapshot)" "$OKAT_ROOT/backups/$aged"
  touch -d 2000-01-01 "$OKAT_ROOT/backups/$aged"
  jq --arg b "$aged" '.migration_risk.snapshot = $b' "$OKAT_ROOT/state.json" >"$BATS_TEST_TMPDIR/s"
  cp "$BATS_TEST_TMPDIR/s" "$OKAT_ROOT/state.json"
}

@test "after broken, a failed upgrade holds, and going back is refused" {
  deploy first
  first=$REL
  touch "$STUB_DIR/up_fails_$REL"
  write_compose "" "" b
  push b
  touch "$STUB_DIR/up_fails_$REL"
  reconcile
  [ "$(st .state)" = broken ]
  write_compose "$OK_NEWER" "" c
  push c
  touch "$STUB_DIR/up_fails_$REL"
  reconcile
  [ "$(st .state)" = failed ]
  [ -e "$OKAT_ROOT/hold" ]
  [ "$(state .migration_risk.images.rocky)" = "$OK_NEWER" ]
  [ "$(st .previous.release)" = "$first" ]
  rm "$OKAT_ROOT/hold"
  write_compose "" "" d
  push d
  clear_calls
  reconcile
  [ -z "$(ups)" ]
  [ "$(st .state)" = failed ]
  case "$(st .warning)" in *adopt*) ;; *) false ;; esac
}

@test "after broken, a failed release with the same images stays broken, without a hold" {
  deploy first
  touch "$STUB_DIR/up_fails_$REL"
  write_compose "" "" b
  push b
  touch "$STUB_DIR/up_fails_$REL"
  reconcile
  write_compose "" "" c
  push c
  touch "$STUB_DIR/up_fails_$REL"
  reconcile
  [ "$(st .state)" = broken ]
  [ ! -e "$OKAT_ROOT/hold" ]
  write_compose "" "" d
  deploy d
}

@test "killed during an upgrade, then main goes back: held, the old release is neither reported nor started" {
  deploy first
  first=$REL
  write_compose "$OK_NEWER" "" c
  push c
  newer=$REL
  killed_after_up
  dump=$(state .last_backup.snapshot)
  write_compose
  push back
  [ "$REL" = "$first" ]
  clear_calls
  reconcile
  [ -z "$(ups)" ]
  [ "$(st .state)" = failed ]
  [ "$(st .running)" = null ]
  [ "$(st .previous.release)" = "$first" ]
  grep -q "$newer" "$OKAT_ROOT/hold"
  grep -qx "snapshot: $dump" "$OKAT_ROOT/hold"
  echo unhealthy >"$STUB_DIR/ps_health"
  reconcile
  [ "$(st .state)" = held ]
  rm "$OKAT_ROOT/hold"
  reconcile
  [ "$(st .state)" = failed ]
  [ -z "$(ups)" ]
}

@test "killed during an upgrade, then its snapshot fails: broken while OpenKAT is down, then finishes, without a person" {
  deploy first
  first=$REL
  write_compose "$OK_NEWER" "" c
  push c
  killed_after_up
  age_snapshot
  dump=$(state .migration_risk.snapshot)
  touch "$STUB_DIR/pg_dumpall_fails"
  echo unhealthy >"$STUB_DIR/ps_health"
  clear_calls
  for _ in 1 2; do
    reconcile
    [ "$(st .state)" = broken ]
    [[ "$(st .warning)" == *"dump failed"*"OpenKAT is down"*"$dump"* ]]
    [ "$(st .last_attempt.release)" = "$REL" ]
    [ "$(st .last_attempt.result)" = snapshot-failed ]
    [[ "$(st .last_attempt.error)" == *"OpenKAT is down"* ]]
    [ "$(state '.failed | length')" -eq 0 ]
    [ ! -e "$OKAT_ROOT/hold" ]
    complete "$dump"
    [ -z "$(ups)" ]
  done
  # Also when nothing more is stopped, and when the run gets no further.
  touch "$STUB_DIR/volume_missing_bytes-data"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"volume openkat_bytes-data"*"OpenKAT is down"* ]]
  rm "$STUB_DIR/volume_missing_bytes-data"
  touch "$STUB_DIR/pull_fails_$REL"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"OpenKAT is down"* ]]
  rm "$STUB_DIR/pull_fails_$REL"
  # And when a later snapshot is cut off: the old release does not start.
  rm "$STUB_DIR/pg_dumpall_fails"
  killed_at openkat_xtdb-data:
  mv "$OKAT_REPO_URL" "$OKAT_REPO_URL.away"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"OpenKAT is down"* ]]
  [ -z "$(ups)" ]
  mv "$OKAT_REPO_URL.away" "$OKAT_REPO_URL"
  rm "$STUB_DIR/ps_health"
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
}

@test "killed after the up of an upgrade: the healthy release is recorded, without a second snapshot" {
  deploy first
  write_compose "$OK_NEWER" "" c
  push c
  killed_after_up
  before=$(snapshots)
  # Whatever a snapshot or a pull would do now.
  touch "$STUB_DIR/pg_dumpall_fails" "$STUB_DIR/pull_fails_$REL"
  clear_calls
  reconcile
  [ -z "$(steps)" ]
  [ "$(seeds | wc -l)" -eq 1 ]
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  [ "$(st .warning)" = null ]
  [ "$(state '.migration_risk, .snapshot_busy, .down' | sort -u)" = null ]
  [ "$(snapshots)" = "$before" ]
}

@test "the same when the seed cannot be loaded: held, and the healthy stack is not stopped" {
  deploy first
  first=$REL
  write_compose "$OK_NEWER" "" c
  push c
  killed_after_up
  before=$(snapshots)
  touch "$STUB_DIR/seed_fails"
  clear_calls
  reconcile
  [ -z "$(steps)" ]
  all_up
  [ "$(st .state)" = failed ]
  [ "$(st .last_attempt.result)" = failed ]
  [[ "$(st .last_attempt.error)" == *"loading the seed"* ]]
  [ "$(st .previous.release)" = "$first" ]
  grep -qx "snapshot: $before" "$OKAT_ROOT/hold"
}

@test "killed after the up of an upgrade, and the site is open: stopped before anything else" {
  deploy first
  write_compose "$OK_NEWER" "" c
  push c
  killed_after_up
  opened
  clear_calls
  reconcile
  [ "$(steps)" = "stop-others " ]
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"$STOPPED"* ]]
  [ -e "$OKAT_ROOT/hold" ]
}

# failed_and_retried: an upgrade that failed while its containers run, and that a
# person tries again: no marker of a cut-off run is left, only migration_risk.
failed_and_retried() {
  deploy first
  write_compose "$OK_NEWER" "" c
  push c
  touch "$STUB_DIR/up_fails_late_$REL"
  reconcile
  [ "$(st .state)" = failed ]
  [ "$(state '.migration_risk.release')" = "$REL" ]
  [ "$(state '.snapshot_busy // .down')" = null ]
  rm "$STUB_DIR/up_fails_late_$REL" "$OKAT_ROOT/hold"
  reconcile retry "$REL"
  opened
  clear_calls
}

@test "an upgrade that is tried again and turns out open: stopped before the pull" {
  failed_and_retried
  reconcile
  [ "$(calls | grep -c ' pull ')" -eq 0 ]
  [ -z "$(ups)$(dumps)" ]
  stopped_once "$REL"
  [ "$(st .state)" = held ]
  [[ "$(st .warning)" == *"$STOPPED"* ]]
  [ "$(cat "$OKAT_ROOT/hold")" = "release $REL: $STOPPED ($WHY)" ]
  # Once the cause is gone it goes on as before.
  closed_again
  rm "$OKAT_ROOT/hold"
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
}

@test "the same when the stop fails: broken, and nothing is pulled" {
  failed_and_retried
  touch "$STUB_DIR/stop_fails"
  reconcile
  [ "$(calls | grep -c ' pull ')" -eq 0 ]
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"$OPEN"* ]]
  [ -e "$OKAT_ROOT/hold" ]
}

@test "an upgrade that is tried again and gives no clear answer is not stopped for that" {
  failed_and_retried
  closed_again
  echo 500 >"$STUB_DIR/login_status"
  touch "$STUB_DIR/pull_fails_$REL"
  reconcile
  [ "$(calls | grep -c ' pull ')" -eq 1 ]
  [ -z "$(stops)" ]
  [ "$(st .state)" = waiting ]
  [ ! -e "$OKAT_ROOT/hold" ]
}

@test "an upgrade that was cut off and seemed down is up again: nothing says that OpenKAT is down" {
  deploy first
  write_compose "$OK_NEWER" "" c
  push c
  killed_after_up
  echo unhealthy >"$STUB_DIR/ps_health"
  touch "$STUB_DIR/pull_fails_$REL"
  reconcile
  [ "$(st .state)" = broken ]
  [[ "$(st .warning)" == *"OpenKAT is down"* ]]
  rm "$STUB_DIR/ps_health"
  mv "$OKAT_REPO_URL" "$OKAT_REPO_URL.away"
  clear_calls
  reconcile
  [ -z "$(steps)" ]
  [[ "$(st .warning)" != *"is down"* ]]
  [ "$(state .down)" = null ]
}

@test "the same without the snapshot from before the upgrade: held, the old release does not start" {
  deploy first
  write_compose "$OK_NEWER" "" c
  push c
  killed_after_up
  echo unhealthy >"$STUB_DIR/ps_health" # or it would be finished as it is
  gone=$(state .migration_risk.snapshot)
  rm -r "$OKAT_ROOT/backups/$gone"
  touch "$STUB_DIR/pg_dumpall_fails"
  clear_calls
  reconcile
  [ "$(st .state)" = broken ]
  [ "$(st .last_attempt.result)" = snapshot-failed ]
  [[ "$(st .warning)" == *"dump failed"*"OpenKAT is down"* ]]
  grep -qx "snapshot: $gone, which is gone or not complete" "$OKAT_ROOT/hold"
  says_down
  [ -z "$(ups)" ]
}

@test "killed during an upgrade: the next run finishes it, without a person" {
  deploy first
  write_compose "$OK_NEWER" "" c
  push c
  killed_after_up
  echo unhealthy >"$STUB_DIR/ps_health" # or it would be finished as it is
  touch "$STUB_DIR/up_heals"
  age_snapshot
  # A registry that does not answer in between must not end in a hold.
  touch "$STUB_DIR/pull_fails_$REL"
  clear_calls
  reconcile
  [ "$(st .state)" = broken ]
  [ ! -e "$OKAT_ROOT/hold" ]
  [ -z "$(ups)" ]
  rm "$STUB_DIR/pull_fails_$REL"
  reconcile
  [ "$(st .state)" = running ]
  [ "$(st .running.release)" = "$REL" ]
  [ "$(state .migration_risk)" = null ]
}

@test "killed during an upgrade that then fails: the hold file names the snapshot from before it" {
  deploy first
  write_compose "$OK_NEWER" "" c
  push c
  killed_after_up
  echo unhealthy >"$STUB_DIR/ps_health" # or it would be finished as it is
  age_snapshot
  before=$(state .migration_risk.snapshot)
  export OKAT_KEEP_SNAPSHOTS=1
  touch "$STUB_DIR/up_fails_$REL"
  reconcile
  [ "$(state .last_backup.snapshot)" != "$before" ]
  grep -qx "snapshot: $before" "$OKAT_ROOT/hold"
  complete "$before"
}

@test "an upgrade records its risk before up, and drops it in the write that records it running" {
  deploy first
  mkdir "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/mv" <<EOF
#!/bin/sh
$(command -v mv) "\$@" || exit 1
case "\$*" in *state.json) jq -r '"state \(.running.release) \(.migration_risk.release)"' "$OKAT_ROOT/state.json" >>"$STUB_DIR/calls.log" ;; esac
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/mv"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  first=$REL
  clear_calls
  write_compose "$OK_NEWER" "" c
  deploy c
  [ "$(calls | grep -B1 '^docker compose .* up .* --remove-orphans' | tail -n 2 | head -n 1)" = "state $first $REL" ]
  grep -qx "state $REL null" "$STUB_DIR/calls.log"
  absent -x "state $REL $REL" "$STUB_DIR/calls.log"
}

@test "a change with the same images records no risk" {
  fail_next
  [ "$(state .migration_risk)" = null ]
  [ "$(st .last_attempt.result)" = restored ]
}

# --- A downgrade is refused ---

# refused <rocky ref> <postgres ref> [xtdb ref]: a release with these is refused.
refused() {
  running=$(st .running.release)
  clear_calls
  write_compose "$1" "$2" "refused $1 $2 ${3:-}" "${3:-}"
  push refused
  reconcile
  [ "$(st .state)" = failed ]
  [ "$(st .running.release)" = "$running" ]
  [ "$(state '.failed | length')" -eq 0 ]
  [ -z "$(ups)" ]
  [ -z "$(dumps)" ]
  absent -q ' pull ' "$STUB_DIR/calls.log"
  [ ! -e "$OKAT_ROOT/hold" ]
  [[ "$(st .warning)" == "release $REL would go back"*"adopt"*"Recovering after an image change"* ]]
}

@test "a lower OpenKAT version is refused, compared as numbers" {
  write_compose "$(okv v1.9.0)"
  deploy first
  refused "$(okv v1.8.9)" ""
  write_compose "$(okv v1.10.0)"
  deploy second
  refused "$(okv v1.9.0)" ""
  refused "$(okv v1.9.11)" ""
  refused "$(okv v0.20.30)" ""
}

# one_service_refused <service> <ref>: what runs is kept when this service alone
# would go back.
one_service_refused() {
  running=$(st .running.release)
  write_compose "" "" "older $1"
  set_image "$1" "$2"
  push "older $1"
  clear_calls
  reconcile
  [ "$(st .state)" = failed ]
  [ "$(st .running.release)" = "$running" ]
  [ "$(state '.failed | length')" -eq 0 ]
  [ -z "$(ups)" ]
  [ -z "$(dumps)" ]
  [[ "$(st .warning)" == "release $REL would go back"* ]]
}

@test "a lower version of katalogus alone is refused" {
  deploy first
  one_service_refused katalogus "$(okv v1.22.0 boefjes)"
}

@test "a lower version of any other single service is refused" {
  deploy first
  one_service_refused rocky "$(okv v1.22.0)"
  one_service_refused rocky_worker "$(okv v1.22.0)"
  one_service_refused octopoes_api "$(okv v1.22.0 octopoes)"
  one_service_refused octopoes_api_worker "$(okv v1.22.0 octopoes)"
  one_service_refused octopoes_api_scanprofiles "$(okv v1.22.0 octopoes)"
  one_service_refused boefje "$(okv v1.22.0 boefjes)"
  one_service_refused normalizer "$(okv v1.22.0 boefjes)"
  one_service_refused bytes "$(okv v1.22.0 bytes)"
  one_service_refused scheduler "$(okv v1.22.0 mula)"
}

@test "an added service with a lower version of an image that ran is refused" {
  deploy first
  running=$REL
  add_service katalogus_two "$(okv v1.22.0 boefjes)"
  push "one more"
  clear_calls
  reconcile
  [ -z "$(ups)" ]
  [ "$(st .running.release)" = "$running" ]
  [[ "$(st .warning)" == "release $REL would go back"* ]]
  # At the version that ran, or a higher one, it deploys.
  write_compose "" "" "same version"
  add_service katalogus_two "$(ok boefjes "$OK_REF2")"
  deploy "same version"
}

@test "a service that ran a newer version than the others does not block them" {
  set_image katalogus "$(okv v1.24.0 boefjes)"
  deploy first
  write_compose "$OK_REF2" "" second
  set_image katalogus "$(okv v1.24.0 boefjes)"
  deploy second
}

@test "a registry port is not read as a PostgreSQL major or a version" {
  deploy first
  refused "" "registry.example.invalid:5000/postgres@sha256:$D2"
  refused "registry.example.invalid:5000/openkat-rocky@sha256:$D2" ""
  # With a tag it is read as any other.
  write_compose "" "registry.example.invalid:5000/postgres:15@sha256:$D2" port
  deploy port
  [ "$(st .running.images.postgres.digest)" = "registry.example.invalid:5000/postgres@sha256:$D2" ]
}

# --- A compose.yml this script cannot read is never deployed or adopted ---

# four_spaces: compose.yml with every indentation doubled; valid YAML.
four_spaces() {
  local f="$WORK/deployment/openkat/compose.yml"
  awk '{ match($0, /^ */); printf "%*s%s\n", RLENGTH, "", $0 }' "$f" >"$f.new"
  mv "$f.new" "$f"
}

# unreadable: the pushed release is refused before anything happens.
unreadable() {
  clear_calls
  reconcile
  [ -z "$(ups)" ]
  [ -z "$(dumps)" ]
  absent -q -e ' pull ' -e ' stop ' "$STUB_DIR/calls.log"
  [ "$(st .state)" = failed ]
  [ "$(state '.failed | length')" -eq 0 ]
  [ ! -e "$OKAT_ROOT/hold" ]
  [[ "$(st .warning)" == "compose.yml of release $REL cannot be read by the reconciler: $1"* ]]
}

@test "a compose.yml with four-space indentation is refused, on a first start and later" {
  four_spaces
  push "four spaces"
  unreadable "its services are not the ones compose reads"
  [ "$(st .running)" = null ]
  write_compose
  deploy first
  running=$REL
  write_compose "$OK_REF2" "" second
  four_spaces
  push "four spaces again"
  unreadable "its services are not the ones compose reads"
  [ "$(st .running.release)" = "$running" ]
}

@test "a compose.yml with one service in flow style is refused" {
  deploy first
  awk -v ref="$(ok boefjes "$OK_REF2")" '
    /^  katalogus:/ { print "  katalogus: {image: \"" ref "\"}"; skip = 1; next }
    /^  [a-z]/ { skip = 0 }
    !skip { print }' "$WORK/deployment/openkat/compose.yml" >"$BATS_TEST_TMPDIR/flow"
  cp "$BATS_TEST_TMPDIR/flow" "$WORK/deployment/openkat/compose.yml"
  push flow
  unreadable "its services are not the ones compose reads"
}

@test "a compose.yml with a service without an image, or without one that owns data, is refused" {
  deploy first
  sed -i '/^  katalogus:/,/image:/ { /image:/d }' "$WORK/deployment/openkat/compose.yml"
  push "no image"
  unreadable "no image found for katalogus"
  write_compose "" "" "no xtdb" "example.invalid/another-database:1@sha256:$D2"
  push "no xtdb"
  unreadable "no service with image xtdb-http-multinode"
}

@test "a compose.yml with an alias as the image of one service is refused" {
  deploy first
  running=$REL
  write_compose "" "" alias
  sed -i "s|^x-common:|x-kat: \&kat $(okv v1.22.0 boefjes)\n\nx-common:|" "$WORK/deployment/openkat/compose.yml"
  set_image katalogus "*kat"
  push alias
  unreadable "the image of katalogus is not a literal reference"
  [ "$(st .running.release)" = "$running" ]
}

@test "a compose.yml with a variable or a block scalar as an image is refused" {
  deploy first
  running=$REL
  for v in '${KAT_IMAGE}' '${KAT_IMAGE:-docker.underdark.nl/librekat/openkat-boefjes:v1.22.0}' \
    'docker.underdark.nl/librekat/openkat-boefjes:$TAG' '>-' "&kat $(ok boefjes)"; do
    write_compose "" "" "image $v"
    set_image katalogus "$v"
    push "image $v"
    unreadable "the image of katalogus is not a literal reference"
    [ "$(st .running.release)" = "$running" ]
  done
}

@test "a quoted image reference is read" {
  deploy first
  set_image katalogus "\"$(okv v1.22.0 boefjes)\""
  push quoted
  clear_calls
  reconcile
  [ -z "$(ups)" ]
  [[ "$(st .warning)" == "release $REL would go back"* ]]
}

@test "adopt refuses a release whose services cannot be read" {
  four_spaces
  push "four spaces"
  reconcile
  by_hand "$REL"
  run reconcile adopt "$REL"
  [ "$status" -eq 1 ]
  [[ "$output" == *"its services are not the ones compose reads"* ]]
  [ "$(state .running)" = null ]
}

@test "while compose cannot read the target, the run waits and changes nothing" {
  deploy first
  running=$REL
  write_compose "$OK_REF2" "" second
  push second
  touch "$STUB_DIR/config_fails"
  clear_calls
  reconcile
  [ "$(st .state)" = waiting ]
  [ -z "$(dumps)" ]
  [ "$(st .running.release)" = "$running" ]
  [ "$(state '.failed | length')" -eq 0 ]
  absent -q -e --force-recreate "$STUB_DIR/calls.log"
  rm "$STUB_DIR/config_fails"
  deploy_again=$REL
  reconcile
  [ "$(st .running.release)" = "$deploy_again" ]
}

@test "a running release that cannot be judged is not recreated as a whole" {
  deploy first
  touch "$STUB_DIR/config_fails"
  clear_calls
  reconcile
  [ "$(st .state)" = failed ]
  [ "$(st .last_attempt.result)" = reapply-failed ]
  absent -q -e --force-recreate "$STUB_DIR/calls.log"
}

@test "a lower XTDB version is refused" {
  write_compose "" "" first "$(xtv v1.2.0)"
  deploy first
  refused "" "" "$(xtv v1.1.9)"
  refused "" "" "$(xtv v0.9.0)"
}

@test "an unreadable OpenKAT tag is refused" {
  deploy first
  for v in latest v1.23.0-rc1 v1.x 1.23.0.; do refused "$(okv "$v")" ""; done
  refused "docker.underdark.nl/librekat/openkat-rocky@sha256:$D2" ""
  refused "" "" "$(xtv latest)"
  refused "" "postgres:latest@sha256:$D2"
}

@test "a revert of an upgrade that ran is refused, and what runs is kept" {
  deploy first
  write_compose "$OK_NEWER"
  deploy second
  refused "$OK_REF" ""
  reconcile
  [ "$(st .state)" = failed ]
  [[ "$(st .warning)" == *"would go back"* ]]
  [ -z "$(ups)" ]
}

@test "a lower PostgreSQL major is refused" {
  write_compose "" "$PG_MAJOR"
  deploy first
  refused "" "$PG_REF"
}

@test "the same version with another digest deploys, and so does an upgrade" {
  deploy first
  write_compose "$OK_REF2" "$PG_MINOR" second "$XT_REF2"
  deploy second
  write_compose "$OK_NEWER" "$PG_MINOR" third "$(xtv v1.2.0)"
  deploy third
  write_compose "$(okv v1.24.0)" "$PG_MAJOR" fourth "$(xtv v1.2.0)"
  deploy fourth
}

@test "after broken, what ran last still decides what is a downgrade" {
  write_compose "$OK_NEWER"
  deploy first
  touch "$STUB_DIR/up_fails_$REL"
  write_compose "$OK_NEWER" "" b
  push b
  touch "$STUB_DIR/up_fails_$REL"
  reconcile
  [ "$(st .state)" = broken ]
  write_compose "$OK_REF"
  push c
  clear_calls
  reconcile
  [ -z "$(ups)" ]
  [[ "$(st .warning)" == *"would go back"* ]]
}

# --- adopt checks the images; hung services are replaced; waiting keeps healing ---

@test "adopt refuses a service with another image than the release pins" {
  fail_next "$OK_NEWER"
  second=$REL
  by_hand "$second"
  run reconcile adopt "$FIRST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not run the image release $FIRST pins"* ]]
  [ "$(st .running)" = null ]
  [ "$(state .migration_risk.release)" = "$second" ]
  by_hand "$FIRST"
  echo "postgres@${PG_MINOR#*@}" >"$STUB_DIR/image_digest_postgres"
  run reconcile adopt "$FIRST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"postgres does not run"* ]]
  # An image can have several digests in one repository.
  echo "postgres@${PG_REF#*@}" >>"$STUB_DIR/image_digest_postgres"
  run reconcile adopt "$FIRST"
  [ "$status" -eq 0 ]
  [ "$(st .running.release)" = "$FIRST" ]
}

@test "adopt refuses a service without a container" {
  fail_next "$OK_REF2"
  by_hand "$FIRST"
  touch "$STUB_DIR/ps_missing_normalizer"
  run reconcile adopt "$FIRST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"normalizer (no container)"* ]]
  [ "$(st .running)" = null ]
}

@test "a running service that a plain re-apply does not heal is recreated, alone" {
  deploy first
  echo unhealthy >"$STUB_DIR/ps_health_rocky"
  touch "$STUB_DIR/recreate_heals"
  clear_calls
  reconcile
  [ "$(st .state)" = running ]
  [ "$(ups | wc -l)" -eq 2 ]
  absent -e --force-recreate <<<"$(ups | head -n 1)"
  [[ "$(ups | tail -n 1)" == *"releases/$REL/compose.yml"*" up "*" --force-recreate --no-deps rocky" ]]
  [ -z "$(dumps)" ]
  [[ "$(st .warning)" == *"re-applied it and recreated it" ]]
}

@test "a plain re-apply that heals recreates nothing" {
  deploy first
  echo unhealthy >"$STUB_DIR/ps_health"
  touch "$STUB_DIR/up_heals"
  clear_calls
  reconcile
  [ "$(st .state)" = running ]
  [ "$(ups | wc -l)" -eq 1 ]
  absent -q -e --force-recreate "$STUB_DIR/calls.log"
}

@test "while a pull fails, an unhealthy running release is re-applied" {
  deploy first
  first=$REL
  write_compose "$OK_NEWER" "" second
  push second
  touch "$STUB_DIR/pull_fails_$REL" "$STUB_DIR/up_heals"
  echo unhealthy >"$STUB_DIR/ps_health"
  clear_calls
  reconcile
  [ "$(st .state)" = waiting ]
  [ "$(ups | wc -l)" -eq 1 ]
  ups | grep -q "releases/$first/compose.yml"
  [[ "$(st .warning)" == "pull of"*"re-applied it"* ]]
}

@test "while a downgrade is refused, an unhealthy running release is re-applied" {
  write_compose "$OK_NEWER"
  deploy first
  first=$REL
  write_compose "$OK_REF"
  push second
  touch "$STUB_DIR/up_heals"
  echo unhealthy >"$STUB_DIR/ps_health"
  clear_calls
  reconcile
  [ "$(st .state)" = failed ]
  [ "$(ups | wc -l)" -eq 1 ]
  ups | grep -q "releases/$first/compose.yml"
  [ "$(st .running.release)" = "$first" ]
}
