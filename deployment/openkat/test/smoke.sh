#!/bin/sh
# Smoke test: the real stack of compose.yml, brought up by the real reconcile.sh in
# the throwaway project okt-smoke, and removed again with its volumes. Prints PASS,
# or FAIL and why. Run it on a laptop or in CI, never on the VM:
#   sh deployment/openkat/test/smoke.sh
# Needs docker compose, jq, git, curl, flock, openssl, port 18000 on 127.0.0.1,
# about 3 GB of memory for Docker, and 12 GB of disk when the images are not there
# yet. It takes about a minute, and longer when it has to pull them.
#
# It is a first deployment, so it covers what reconcile.sh checks at the end of each:
# every service up and healthy, each on the image that compose.yml pins, the login
# page, no page without a session, DEBUG off, and Rocky's version. The secrets are
# made by vm/secrets.sh, for this run only.
#
# What differs from the VM is in the override below, and in the Caddyfile: that gets
# `tls internal`, or Caddy would ask Let's Encrypt for the real name. Rocky is
# published on 127.0.0.1:18000, Caddy nowhere. The files as they are on disk are
# tested, also when they were not committed.
#
# reconcile.sh always works on the project openkat. A `docker` of our own stands
# first on its PATH, which puts okt-smoke and the override in every compose command
# and refuses any other command that names openkat.
set -eu

project=okt-smoke
port=18000
here=$(cd "$(dirname "$0")" && pwd)
src=$(cd "$here/.." && pwd)
work=""

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

for c in docker jq git curl flock openssl; do
  command -v "$c" >/dev/null 2>&1 || fail "$c is not installed"
done
# The VM has it, and has no room for a second stack.
[ ! -e /opt/openkat ] || fail "/opt/openkat exists: this looks like the VM of OpenKAT"

# left: what there is of the project, one line per container, volume and network.
left() {
  docker ps -aq --filter "label=com.docker.compose.project=$project" &&
    docker volume ls -q --filter "label=com.docker.compose.project=$project" &&
    docker network ls -q --filter "label=com.docker.compose.project=$project"
}
there=$(left) || fail "docker does not answer"
[ -z "$there" ] || fail "something of $project is there already. Look at it, and remove it with: docker compose -p $project down -v"

# shellcheck disable=SC2317,SC2329 # called by the trap
clean_up() {
  rc=$?
  trap '' HUP INT TERM
  set +e
  # By label, so that it needs no compose file and can touch nothing else.
  docker ps -aq --filter "label=com.docker.compose.project=$project" | xargs -r docker rm -f -v >/dev/null 2>&1
  docker volume ls -q --filter "label=com.docker.compose.project=$project" | xargs -r docker volume rm >/dev/null 2>&1
  docker network ls -q --filter "label=com.docker.compose.project=$project" | xargs -r docker network rm >/dev/null 2>&1
  rest=$(left) || rest="unknown: docker does not answer"
  if [ -n "$rest" ]; then
    echo "FAIL: not everything of $project could be removed: $rest" >&2
    rc=1
  fi
  [ -z "$work" ] || rm -rf "$work"
  [ "$rc" -ne 0 ] || echo "PASS"
  exit "$rc"
}
trap clean_up EXIT
trap 'exit 1' HUP INT TERM

# Beside the test, not in /tmp, which Docker Desktop does not share.
work=$(mktemp -d "$here/smoke.XXXXXX")
root=$work/opt/openkat
mkdir -p "$root" "$work/www" "$work/bin" "$work/repo/deployment/openkat"

OKAT_PREFIX=$work OKAT_USER=$(id -un) sh "$src/vm/secrets.sh" >/dev/null
# A variable of the caller would win over the .env file. The names are single words.
# shellcheck disable=SC2013
for key in $(sed -n 's/^\([A-Z_]*\)=.*/\1/p' "$root/.env"); do unset "$key"; done

cp "$here/smoke.override.yml" "$work/override.yml"

# A repository with the files as they are on disk stands in for GitHub.
cp -R "$src/compose.yml" "$src/static" "$work/repo/deployment/openkat/"
sed 's/^openkat\.open-regels\.nl {$/&\n\ttls internal/' "$src/Caddyfile" >"$work/repo/deployment/openkat/Caddyfile"
[ "$(grep -c '^	tls internal$' "$work/repo/deployment/openkat/Caddyfile")" -eq 1 ] ||
  fail "the Caddyfile could not be changed for the test: nothing was started"
git init -q "$work/repo"
git -C "$work/repo" add -A
git -C "$work/repo" -c user.name=smoke -c user.email=smoke@example.invalid -c commit.gpgsign=false \
  commit -q -m smoke
git -C "$work/repo" branch -q -M main

cp "$here/smoke-docker" "$work/bin/docker"
chmod 755 "$work/bin/docker"
SMOKE_DOCKER=$(command -v docker)
SMOKE_WORK=$work
SMOKE_PORT=$port
SMOKE_PROJECT=$project
export SMOKE_DOCKER SMOKE_WORK SMOKE_PORT SMOKE_PROJECT

echo "bringing up compose.yml as $project"
rc=0
PATH="$work/bin:$PATH" OKAT_ROOT=$root OKAT_REPO_URL=$work/repo OKAT_BRANCH=main \
  OKAT_STATUS_FILE=$work/www/deploy-status.json OKAT_BASE_URL=http://127.0.0.1:$port \
  OKAT_INSTALLED_RECONCILER=$src/reconciler/reconcile.sh \
  sh "$src/reconciler/reconcile.sh" >"$work/log" 2>&1 || rc=$?

state=$(jq -r .state "$work/www/deploy-status.json" 2>/dev/null) || state=none
if [ "$rc" -ne 0 ] || [ "$state" != running ]; then
  tail -n 60 "$work/log" >&2
  docker ps -a --filter "label=com.docker.compose.project=$project" --format '{{.Names}}: {{.Status}}' >&2
  why=$(jq -r '[.last_attempt.error, .warning] | map(select(. != null)) | join("; ")' \
    "$work/www/deploy-status.json" 2>/dev/null) || why="there is no status"
  fail "state $state, exit $rc: $why"
fi

# That it was this project, with every service of the file.
want=$(jq -r '.running.release' "$work/www/deploy-status.json")
up=$(docker ps -q --filter "label=com.docker.compose.project=$project" | wc -l)
all=$(docker compose -p "$project" -f "$root/releases/$want/compose.yml" --env-file "$root/.env" config --services | wc -l)
[ "$up" -eq "$all" ] || fail "$up of the $all services run in $project"
echo "release $want verified: $up services up, closed without a session, Rocky at the pinned version"
