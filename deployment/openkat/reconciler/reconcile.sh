#!/bin/sh
# Reconciles OpenKAT on vm-openkat with the head of main of openkat-deploy on
# GitHub. Run every 2 minutes by openkat-reconcile.timer, as the openkat user.
# A copy of Operaton ACC's reconciler (ronl-business-api,
# deployment/operaton-acc/reconciler/reconcile.sh), for a stack of fourteen
# services whose release also covers its Caddyfile. Design:
# docs/superpowers/specs/2026-11-29-openkat-vm-design.md, 6.5 and 6.6.
#
# Usage:
#   reconcile.sh                     one run
#   reconcile.sh release-id <commit> the release id of <commit> in the git
#                                    repository of the current directory
#   reconcile.sh retry <release>     take <release> off the failed list, so the
#                                    next run tries it again
#   reconcile.sh adopt <release>     record that <release>, brought up by hand,
#                                    runs: verifies it first (below)
# Env (defaults):
#   OKAT_ROOT                  /opt/openkat
#   OKAT_REPO_URL              https://github.com/open-regels/openkat-deploy.git
#   OKAT_BRANCH                main
#   OKAT_STATUS_FILE           /opt/openkat/www/deploy-status.json
#   OKAT_BASE_URL              http://127.0.0.1:8000  Rocky on the host, for checks
#                                    of its pages
#   OKAT_HEALTH_TIMEOUT        600  seconds `compose up --wait` may take
#   OKAT_VERIFY_TRIES          20   times to look at Rocky, 3 seconds apart, while
#                                    one of its pages gives no answer
#   OKAT_KEEP_SNAPSHOTS        5
#   OKAT_INSTALLED_RECONCILER  /usr/local/lib/openkat/reconcile.sh
#   OKAT_LOCK_WAIT             300  seconds retry and adopt wait for a busy run
#
# A release is the content of deployment/openkat/compose.yml,
# deployment/openkat/Caddyfile and deployment/openkat/static/, not a commit: its
# id is the first 12 hex characters of
# sha256("compose <blob id>\ncaddy <blob id>\nstatic <tree id>\n"), without the
# static line when the commit has no static/. A merge that changes none of them
# changes nothing here. The id hashes what git stores and the files come from
# `git archive`, so no .gitattributes may set export-ignore or export-subst on
# anything in deployment/openkat: the files would differ from what the id says.
#
# Layout under $OKAT_ROOT: .env (the secrets, never read by this script but to
# redact them, and passed to compose), repo/ (bare clone), releases/<id>/
# (compose.yml, Caddyfile, static/), current -> releases/<id>, backups/, hold,
# state.json, reconcile.lock.
#
# While $OKAT_ROOT/hold exists a run only fetches, checks that the site is not
# open (below) and writes the status: state "held", the file's first line as the
# reason.
#
# The status is served behind the IP restriction of the site. It carries only
# text this script writes; the output of the commands it runs goes to stderr
# (the journal), and any .env value that reaches a published string is replaced
# by [redacted].
#
# A release is verified when every service of its compose.yml has a container,
# every service with a health check is healthy, every other one is running, every
# one runs the image it pins, Rocky answers as a closed site does (below), and
# Rocky reports the version of its pinned tag.
#
# Rocky is asked three things, without a session and with the site's host name:
#   /en/login/                200, with the field of the login form
#   /en/crisis-room/          a redirect to the login page
#   /api/v1/__okat_probe__/   404, a path that does not exist, and not with
#                             Django's debug page
# The site is open, and must not stay reachable, when the login page has no form,
# the crisis room answers 200, or the debug page is shown (DEBUG is on). Only that
# counts as open: no answer, or another status, is an ordinary failure. A login
# page that is cut off or cannot be written to disk is no answer; for the crisis
# room the 200 alone is enough. /en/ says nothing, it is a public page; and
# outside /api/ Rocky sends a missing path to the login page, also with DEBUG on.
#
# On a full disk a run can still see a crisis room that answers 200, and stop the
# site. It cannot see a login page without its form or the debug page, which it
# has to write down first. A run that cannot even make its work directory checks
# nothing.
#
# So every run that did not end with a site it verified, also a held one, asks
# once more, and stops an open one: every service but PostgreSQL, Caddy included.
# It writes the hold file, unless there is one, or the next run would start the
# site again; the state is "held", or stays "broken". If the stop fails the state
# is "broken" ("held" stays "held") and the next run tries the stop again. retry
# and adopt never stop anything. A failed deploy whose restore is verified leaves
# nothing open, so nothing is stopped then.
#
# After a stop that failed, the warning of every run says that the site may still
# be open (site_open in state.json, the release), until it is seen closed, a stop
# works, or Rocky's container has exited. Only the warning says so: last_attempt
# and the hold file, which outlive the danger, say what happened.
#
# A deploy of other OpenKAT images than what ran last, and every deploy until a
# release has run, loads OpenKAT's seed (the descriptions of object types) after
# `up` and before verifying. Loading it again overwrites the same rows. When it
# fails the deploy fails.
#
# This script reads compose.yml itself: two-space indentation, one key per line.
# A release whose services it does not find exactly as `compose config
# --services` does, with a service whose image is missing or not a literal
# reference (an alias, a variable), or without one of the seven images that own
# data (the five OpenKAT images, PostgreSQL, XTDB) is refused before anything is
# pulled, dumped or started, and is never adopted.
#
# Every service whose image is one of those seven counts as owning data, whatever
# the registry: katalogus runs the boefjes image and migrates its own database.
# A service added or removed with such an image is an image change. A service that
# holds data must keep one of the seven image names: another name is not tracked.
#
# running.images in the status has one entry per image, for its main service:
# {ref: what compose.yml pins, digest: what the container ran when the release
# was recorded}. When other services with that image pin or run something else,
# the entry also has differs: {<service>: {ref, digest}}.
#
# A deploy that changes an image that owns data, of any service, dumps the
# databases first, and stops when that fails, except
# until a release has run successfully once (ever_ran in state.json): before
# that there is nothing worth keeping, and a dump might not be possible after a
# first start that failed halfway. No volume is ever removed.
#
# A failed deploy restores the release that ran before it, but only when that
# cannot cross a migration: every service with an image that owns data pins the
# identical reference, tag and digest, in both. Otherwise nothing
# is restored, and the run writes the hold file itself, naming the dump, so
# nothing starts against data that may be migrated until a person has looked. A
# failed restore is "broken". A first start that fails has nothing to restore:
# "failed", no hold file, and any later release may follow.
#
# migration_risk in state.json names the images that may have changed the
# data. It is written before a release with other images is started, so it
# survives a run that is killed, and goes when a release is recorded as running or
# adopted. Until then a release with other images is refused, and the release that
# ran before is not started either: the hold file is written instead.
#
# A release with a lower OpenKAT version, XTDB version or PostgreSQL major than
# the one that ran last, or one whose versions cannot be read, is refused too:
# going back means restoring a dump and adopting. A refused release is not on
# the failed list.
#
# A running release whose site is open is stopped without trying to repair it.
# A running release that turns unhealthy is re-applied, and when that does not
# help the services that are not healthy are recreated; it is never rolled back.
# If that fails the state is "failed" with last_attempt.result "reapply-failed",
# and the next run tries again. That also happens while another release waits,
# failed or is refused. A pull that fails leaves everything else as it is
# ("waiting"), and so does a dump that fails for an upgrade that was cut off,
# while the dump from before it exists.
#
# Exit: 0, also when a deploy fails or the fetch fails (the status says so);
#       non-zero only on its own errors; 2 on bad usage.

# The single-quoted programs passed to jq are jq, whose $names are jq
# variables (--arg), not shell expansions.
# shellcheck disable=SC2016
set -eu

usage() {
  echo "usage: $0 [release-id <commit> | retry <release> | adopt <release>]" >&2
  exit 2
}

cmd=run
arg=""
case $# in
0) ;;
2)
  cmd=$1
  arg=$2
  ;;
*) usage ;;
esac
case $cmd in
run | release-id) ;;
retry | adopt)
  case $arg in *[!0-9a-f]*) usage ;; esac
  [ "${#arg}" -eq 12 ] || usage
  ;;
*) usage ;;
esac

# release_id <git dir> <commit>: the release id of <commit>; fails when the
# commit has no compose.yml or no Caddyfile. A commit without static/ has no
# static line.
release_id() {
  c=$(git -C "$1" rev-parse --verify -q "$2:deployment/openkat/compose.yml") || return 1
  y=$(git -C "$1" rev-parse --verify -q "$2:deployment/openkat/Caddyfile") || return 1
  z=$(git -C "$1" rev-parse --verify -q "$2:deployment/openkat/static") || z=""
  {
    printf 'compose %s\ncaddy %s\n' "$c" "$y"
    [ -z "$z" ] || printf 'static %s\n' "$z"
  } | sha256sum | cut -c1-12
}

if [ "$cmd" = release-id ]; then
  release_id . "$arg" || {
    echo "$arg has no deployment/openkat/compose.yml or no deployment/openkat/Caddyfile" >&2
    exit 1
  }
  exit 0
fi

root=${OKAT_ROOT:-/opt/openkat}
repo_url=${OKAT_REPO_URL:-https://github.com/open-regels/openkat-deploy.git}
branch=${OKAT_BRANCH:-main}
status_file=${OKAT_STATUS_FILE:-/opt/openkat/www/deploy-status.json}
base_url=${OKAT_BASE_URL:-http://127.0.0.1:8000}
health_timeout=${OKAT_HEALTH_TIMEOUT:-600}
verify_tries=${OKAT_VERIFY_TRIES:-20}
keep_snapshots=${OKAT_KEEP_SNAPSHOTS:-5}
lock_wait=${OKAT_LOCK_WAIT:-300}
installed=${OKAT_INSTALLED_RECONCILER:-/usr/local/lib/openkat/reconcile.sh}
case $base_url in http://* | https://*) ;; *) usage ;; esac
case $health_timeout in '' | *[!0-9]*) usage ;; esac
case $verify_tries in '' | *[!0-9]*) usage ;; esac
case $keep_snapshots in '' | *[!0-9]*) usage ;; esac
case $lock_wait in '' | *[!0-9]*) usage ;; esac

dir=$root
repo=$dir/repo
state_file=$dir/state.json
backups=$dir/backups
hold=$dir/hold
project=openkat
# The images that own data, as "<key in the status>:<main service>:<image name>".
data_images="rocky:rocky:openkat-rocky octopoes:octopoes_api:openkat-octopoes
boefjes:boefje:openkat-boefjes bytes:bytes:openkat-bytes mula:scheduler:openkat-mula
postgres:postgres:postgres xtdb:crux:xtdb-http-multinode"
# jq: the image name in a reference, without registry, tag and digest; "" of "".
def_name='def name: sub("@.*$"; "") | sub("^.*/"; "") | sub(":.*$"; "");'
site_host=openkat.open-regels.nl # the only host name Rocky answers to
warning=""
stopped_text="the site was open and has been stopped"
not_stopped_text="the site was open and stopping it failed"
open_text="the site is open and stopping it failed: the site may still be open"
tried=""       # the release brought up last in this run
bad=""         # what the last verify found wrong, one service per line
dump_failed=no # whether the dump before a deploy failed
verified=no    # whether that release, or the running one, passed verify
open_rel=""    # the release whose site was open, until it is seen closed
open_why=""    # what showed that
now_up=""      # the release whose `up` succeeded last in this run
stale=no       # whether anything was brought up since $open_rel was seen open
asked=no       # whether ask_site ran
closed=""      # what stop_site did: $stopped_text or $not_stopped_text
recorded=no    # whether last_attempt is about this run

mkdir -p "$dir/releases" "$backups" "${status_file%/*}"
chmod 0700 "$backups"

# Runs never overlap; a run that finds the lock held leaves quietly. retry and
# adopt, run by a person, wait for it instead, and say so when they give up.
exec 9>"$dir/reconcile.lock"
if [ "$cmd" = run ]; then
  flock -n 9 || exit 0
elif ! flock -w "$lock_wait" 9; then
  echo "a run is busy and held the lock for ${lock_wait}s; $cmd did nothing, try again" >&2
  exit 1
fi

rm -rf "$dir"/.run.* # left by a run that was killed; the lock is ours now
work=$(mktemp -d "$dir/.run.XXXXXX")
# $work/out collects the raw output of the commands run, for the journal only;
# $work/msg the script's own messages, which may be published.
: >"$work/out"
: >"$work/msg"
# leave: on every exit. A run that breaks off (a full disk, the unit's time limit)
# also checks whether the site is open, and stops one that is. On a full disk only
# an open crisis room can be seen (top of this file).
# shellcheck disable=SC2317,SC2329 # called by the trap
leave() {
  if [ "$cmd" = run ] && [ "$verified" = no ] && [ -z "$closed" ]; then
    if [ "$stale" = yes ] || { [ -z "$open_rel" ] && [ "$asked" = no ]; }; then ask_site || true; fi
    if [ -n "$open_rel" ]; then
      stop_site || true
      echo "$closed" >&2
    fi
  fi
  [ -s "$work/out" ] && cat "$work/out" >&2
  rm -rf "$work"
}
trap leave EXIT
trap 'exit 1' HUP INT TERM

[ -s "$state_file" ] ||
  echo '{"state":null,"target":null,"running":null,"previous":null,"failed":[],"last_attempt":null,"last_backup":null,"ever_ran":false}' >"$state_file"

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# say <text>: a message of this script's own, which may be published.
say() { printf '%s\n' "$*" >>"$work/msg"; }

# secrets: the values in .env, as a JSON array, for redaction.
secrets() {
  if [ -r "$dir/.env" ]; then
    sed -n 's/^[A-Za-z_][A-Za-z0-9_]*=//p' "$dir/.env" | sed "s/^[\"']//; s/[\"']\$//" |
      jq -R -s 'split("\n") | map(select(length >= 4))'
  else
    echo '[]'
  fi
}

# jget <filter>: a value from state.json, empty when null.
jget() { jq -r "($1) // empty" "$state_file"; }

# jset [jq options] <filter>: update state.json atomically; left as it is when
# jq cannot write the new one (a full disk), or ever_ran would be lost with it.
jset() {
  jq "$@" "$state_file" >"$state_file.tmp" &&
    mv -f "$state_file.tmp" "$state_file"
}

# bounded <seconds> <command...>: run with a time limit where `timeout` exists.
bounded() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "$@"
  else
    shift
    "$@"
  fi
}

# write_status: the status from state.json, via a temp file and rename.
# Nothing from .env goes in.
write_status() {
  t=$(jget .target.commit)
  match=null
  if [ -n "$t" ]; then
    if git -C "$repo" show "$t:deployment/openkat/reconciler/reconcile.sh" >"$work/reconciler" 2>/dev/null &&
      [ -f "$installed" ] && cmp -s "$work/reconciler" "$installed"; then
      match=true
    else
      match=false
    fi
  fi
  reason=""
  [ -e "$hold" ] && reason=$(head -n 1 "$hold")
  jq --arg at "$(now)" --arg w "$warning" --argjson m "$match" --arg h "$reason" \
    --argjson secrets "$(secrets)" '{
    checked_at: $at,
    state: .state,
    hold_reason: (if .state == "held" then $h else null end),
    target: .target,
    running: .running,
    previous: .previous,
    last_attempt: .last_attempt,
    last_backup: .last_backup,
    reconciler: {commit: .target.commit, matches_repo: $m},
    warning: (if $w == "" then null else $w end)
  } | walk(if type == "string" then reduce $secrets[] as $x (.; split($x) | join("[redacted]")) else . end)
  ' "$state_file" >"$status_file.tmp"
  mv -f "$status_file.tmp" "$status_file"
}

# finish <state>: stop an open site, record the state, write the status, end the
# run.
finish() {
  state=$1
  if [ "$verified" = yes ]; then
    jset 'del(.site_open)'
  elif [ "$cmd" = run ]; then
    close_site
  fi
  if [ -n "$(jget .site_open)" ]; then warning="${warning:+$warning; }$open_text"; fi
  jset --arg s "$state" '.state = $s | if $s == "broken" then . else del(.stop_failed) end'
  write_status
  exit 0
}

# compose <release> <args...>: docker compose for the project, with a release's file.
compose() {
  r=$1
  shift
  docker compose -p "$project" -f "$dir/releases/$r/compose.yml" --env-file "$dir/.env" "$@"
}

# pins <compose file>: "<service> <image>" for every service it defines, one per
# line, in its order; the image is empty when none is found.
pins() {
  sed 's/#.*//' "$1" | tr -d "\"'" | awk '
    function out() { if (s != "") print s " " i; s = i = "" }
    /^[^ ]/ { out(); in_s = ($0 ~ /^services:[ ]*$/) }
    in_s && /^  [a-z0-9_-]+:[ ]*$/ { out(); s = $1; sub(":", "", s) }
    in_s && /^    image:/ { i = $2 }
    END { out() }'
}

# services <compose file>: the services it defines, one per line, in its order.
services() { pins "$1" | cut -d ' ' -f 1; }

# checked <compose file>: the services that define a health check, one per line.
checked() {
  sed 's/#.*//' "$1" | awk '
    /^[^ ]/ { in_s = ($0 ~ /^services:[ ]*$/) }
    in_s && /^  [a-z0-9_-]+:[ ]*$/ { s = $1; sub(":", "", s) }
    in_s && /^    healthcheck:/ { print s }'
}

# image_ref <compose file> <service>: the image a service pins.
image_ref() { pins "$1" | awk -v svc="$2" '$1 == svc { print $2 }'; }

# repository <image ref>: the reference without its tag and digest. A tag comes
# after the last slash: a colon before it is a registry port.
repository() {
  t=${1%%@*}
  case ${t##*/} in *:*) t=${t%:*} ;; esac
  printf '%s' "$t"
}

# tag <image ref>: its tag; empty when it has none.
tag() {
  t=${1%%@*}
  t=${t##*/}
  case $t in *:*) printf '%s' "${t##*:}" ;; esac
}

# container <release> <service>: the id of the service's container, found
# through compose; empty when there is none.
container() {
  compose "$1" ps -a -q "$2" 2>/dev/null | head -n 1 || true
}

# running_digest <release> <service> <ref>: the repo digest of the image the
# service's container runs, for the repository of <ref>.
running_digest() {
  cid=$(container "$1" "$2")
  [ -n "$cid" ] || return 0
  iid=$(docker inspect --format '{{.Image}}' "$cid" 2>/dev/null) || return 0
  rp=$(repository "$3")
  docker image inspect --format '{{join .RepoDigests "\n"}}' "$iid" 2>/dev/null |
    grep "^$rp@sha256:" | head -n 1 || true
}

# unpinned <release>: the services of <release> with a container that runs another
# image than compose.yml pins, or without a container; one per line. Every service
# is checked: several share an image, and each can run another one. An image can
# have several digests in one repository; any of them counts. Fails when docker
# does not tell it for every container: it is asked once for all of them, and
# answers a line for each, in the order asked.
unpinned() {
  compose "$1" ps -a -q >"$work/ids" 2>>"$work/out" && [ -s "$work/ids" ] || return 1
  # Container and image ids, one argument each.
  # shellcheck disable=SC2046
  docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}} {{.Image}}' \
    $(cat "$work/ids") >"$work/ran" 2>>"$work/out" || return 1
  # shellcheck disable=SC2046
  docker image inspect --format '{{join .RepoDigests " "}}' \
    $(cut -d ' ' -f 2 "$work/ran") >"$work/digests" 2>>"$work/out" || return 1
  n=$(wc -l <"$work/ids")
  [ "$(wc -l <"$work/ran")" -eq "$n" ] && [ "$(wc -l <"$work/digests")" -eq "$n" ] || return 1
  # "<service> <image id> <digest>...", a line for each container.
  paste -d ' ' "$work/ran" "$work/digests" >"$work/runs" || return 1
  pins "$dir/releases/$1/compose.yml" | while read -r sv ref; do
    awk -v svc="$sv" -v want="$(repository "$ref")@${ref##*@}" '
      $1 == svc { n++; for (i = 3; i <= NF; i++) if ($i == want) { ok++; break } }
      END { exit !(n > 0 && ok == n) }' "$work/runs" || printf '%s\n' "$sv"
  done
}

# data_refs <compose file>: {<service>: <image ref>} for every service whose
# image owns data, as one line of JSON with sorted keys.
data_refs() {
  pins "$1" | jq -R -s -c -S --arg names "$data_images" "$def_name"'
    ($names | split("\n") | map(split(" ")[] | split(":")[2])) as $n
    | split("\n") | map(select(. != "") | split(" ") | {key: .[0], value: (.[1] // "")}
        | (.value | name) as $name | select(any($n[]; . == $name)))
    | from_entries'
}

# images <release>: the images of a release that own data, pinned and running,
# as JSON keyed rocky, octopoes, boefjes, bytes, mula, postgres, xtdb (see the
# top of this file).
images() {
  f=$dir/releases/$1/compose.yml
  pins "$f" | while read -r sv ref; do
    printf '%s %s %s\n' "$sv" "$ref" "$(running_digest "$1" "$sv" "$ref" </dev/null)"
  done | jq -R -s -c --arg images "$data_images" "$def_name"'
    def entry: {ref: .ref, digest: .digest};
    def known: if . == null or . == "" then null else . end;
    (split("\n") | map(select(. != "") | split(" ")
      | {service: .[0], ref: (.[1] | known), digest: (.[2] | known)})) as $all
    | [$images | split("\n")[] | split(" ")[] | split(":") as [$key, $main, $image]
        | [$all[] | select((.ref // "" | name) == $image)] as $same
        | ([$all[] | select(.service == $main)][0] // {ref: null, digest: null} | entry) as $m
        | [$same[] | select(entry != $m) | {key: .service, value: entry}] as $other
        | {key: $key, value: ($m + (if $other == [] then {} else {differs: ($other | from_entries)} end))}]
    | from_entries'
}

# readable <release>: whether this script reads the compose.yml of <release> as
# compose does; everything below that compares images relies on it. When it does
# not, $why says why. Fails with 2 when compose cannot be asked.
readable() {
  f=$dir/releases/$1/compose.yml
  if ! compose "$1" config --services >"$work/services" 2>>"$work/out"; then
    why="compose cannot read it (output in the journal)"
    return 2
  fi
  why="its services are not the ones compose reads"
  mine=$(services "$f" | sort)
  [ -n "$mine" ] && [ "$mine" = "$(sort "$work/services")" ] || return 1
  none=$(pins "$f" | awk '$2 == "" { printf "%s%s", sep, $1; sep = ", " }')
  why="no image found for $none"
  [ -z "$none" ] || return 1
  # An alias, a variable or a block scalar: which image it is cannot be told here.
  none=$(pins "$f" | awk '$2 ~ /[^A-Za-z0-9._\/:@-]/ { printf "%s%s", sep, $1; sep = ", " }')
  why="the image of $none is not a literal reference"
  [ -z "$none" ] || return 1
  refs=$(data_refs "$f")
  for p in $data_images; do
    why="no service with image ${p##*:}"
    printf '%s' "$refs" | jq -e --arg n "${p##*:}" \
      "$def_name"'any(.[]; name == $n)' >/dev/null || return 1
  done
  why=""
}

# unhealthy <release>: what is wrong with the services of <release>, one per
# line as "<service> (<what compose reports>)"; empty when every service has a
# container, every service with a health check is healthy and every other one
# is running. Fails when compose cannot be asked.
unhealthy() {
  f=$dir/releases/$1/compose.yml
  [ -f "$f" ] || return 1
  compose "$1" ps -a --format json >"$work/ps" 2>>"$work/out" || return 1
  jq -r -s --arg svcs "$(services "$f")" --arg hc "$(checked "$f")" '
    flatten as $c
    | ($hc | split("\n")) as $checked
    | ($svcs | split("\n") | map(select(. != "")))[] as $s
    | [$c[] | select(.Service == $s)] as $m
    | if ($m | length) == 0 then "\($s) (no container)"
      else $m[]
        | (.Health // "") as $h
        | if $h != "" or any($checked[]; . == $s) then
            (if $h == "healthy" then empty
             else "\($s) (\(if $h == "" then "no health status" else $h end), \(.State))" end)
          elif .State == "running" then empty
          else "\($s) (\(.State))" end
      end' "$work/ps" 2>>"$work/out"
}

# page <path> [file]: ask Rocky for a page without a session. The HTTP status goes
# in $code, where a redirect goes to in $redirect, the page in $work/page or
# [file]. When curl fails that is no answer, 000, whatever status it printed: it
# also prints 200 for a page that was cut off, or that it could not write (a full
# disk). $status is the one it printed, for a page whose status says enough.
page() {
  : >"$work/page"
  failed=no
  status=$(curl -s -o "${2:-$work/page}" -w '%{http_code} %{redirect_url}' --max-time 10 \
    -H "Host: $site_host" "$base_url$1" 2>>"$work/out") || failed=yes
  redirect=${status#* }
  status=${status%% *}
  code=$status
  [ "$failed" = no ] || code=000
}

# look: ask Rocky the three things a closed site answers in one way, once each.
# $site becomes `open` on evidence of that alone, `closed` when all three are as
# they should be, `silent` when all that is wrong is that a page gave no answer,
# else `unknown`; $site_why says what was not.
look() {
  site=closed
  site_why=""
  page /en/login/
  # The field is in the login form of openkat-rocky v1.23.0.
  if [ "$code" != 200 ]; then
    odd /en/login/ "expected 200"
  elif ! grep -qF 'name="auth-username"' "$work/page"; then
    opened "GET $base_url/en/login/ answered 200 without the login form"
  fi
  # A 200 is enough here, also when curl fails after it: the page is not read.
  page /en/crisis-room/ /dev/null
  case "$status $code $redirect" in
  "200 "*) opened "GET $base_url/en/crisis-room/ answered 200 without a session" ;;
  "302 302 "*/en/login/*) ;;
  *) odd /en/crisis-room/ "expected a redirect to the login page" ;;
  esac
  # Under /api/: any other missing path redirects to the login page, DEBUG or not.
  page /api/v1/__okat_probe__/
  if grep -qF 'Using the URLconf' "$work/page"; then
    opened "GET $base_url/api/v1/__okat_probe__/ answered with Django's debug page: DEBUG is on"
  elif [ "$code" != 404 ]; then
    odd /api/v1/__okat_probe__/ "expected 404"
  fi
}

# opened <why>, odd <path> <expected>: what look found. Open counts over a wrong
# answer, and that over no answer; of each kind the first.
opened() {
  [ "$site" = open ] || site_why=$1
  site=open
}
odd() {
  case $site-$code in
  open-* | unknown-* | silent- | silent-000) ;;
  *- | *-000)
    site=silent
    site_why="GET $base_url$1 gave no answer"
    ;;
  *)
    site=unknown
    site_why="GET $base_url$1 answered $code, $2"
    ;;
  esac
}

# verify <release>: see "A release is verified" at the top. What is wrong with
# services goes in $bad. Only while a page gives no answer, and nothing else is
# wrong, does it look again, $verify_tries times in all.
verify() {
  verified=no
  bad=""
  if ! readable "$1"; then
    say "compose.yml of release $1 cannot be read by the reconciler: $why"
    return 1
  fi
  if ! bad=$(unhealthy "$1"); then
    bad=""
    say "compose ps of release $1 failed (output in the journal)"
    return 1
  fi
  if [ -n "$bad" ]; then
    say "not healthy or not running in release $1: $(printf '%s\n' "$bad" | awk 'NR > 1 { printf ", " } { printf "%s", $0 }')"
    return 1
  fi
  f=$dir/releases/$1/compose.yml
  if ! others=$(unpinned "$1"); then
    say "which images the containers of release $1 run cannot be told (output in the journal)"
    return 1
  fi
  if [ -n "$others" ]; then
    for svc in $others; do say "$svc does not run the image release $1 pins"; done
    bad=$(printf '%s\n' "$others" | sed 's/$/ (another image)/')
    return 1
  fi
  try=1
  while :; do
    look
    [ "$site" = silent ] && [ "$try" -lt "$verify_tries" ] || break
    try=$((try + 1))
    sleep 3
  done
  case $site in
  closed) open_rel="" ;;
  open)
    say "$site_why"
    saw_open "$1"
    return 1
    ;;
  silent)
    say "$site_why in $try tries"
    bad="rocky (no answer)"
    return 1
    ;;
  *)
    say "$site_why"
    bad="rocky (unexpected answer)"
    return 1
    ;;
  esac
  v=$(compose "$1" exec -T rocky python3 -c \
    'from rocky.version import __version__; print(__version__)' 2>>"$work/out") || v=""
  want=$(kat_version "$(image_ref "$f" rocky)")
  if [ -z "$want" ] || [ "$v" != "$want" ]; then
    say "Rocky reports version ${v:-none}, release $1 pins ${want:-one that cannot be read}"
    return 1
  fi
  verified=yes
}

# export_release <commit> <release>: compose.yml, the Caddyfile and static/ of
# <commit> into releases/<release>/.
export_release() {
  rel=$dir/releases/$2
  src=$work/x/deployment/openkat
  rm -rf "$rel" "$work/x" && mkdir -p "$rel" "$work/x" || return 1
  if ! git -C "$repo" archive -o "$work/release.tar" "$1" \
    deployment/openkat >>"$work/out" 2>&1 ||
    ! tar -xf "$work/release.tar" -C "$work/x" >>"$work/out" 2>&1; then
    say "export of $1 failed (output in the journal)"
    return 1
  fi
  for x in compose.yml Caddyfile; do
    if [ -L "$src/$x" ] || [ ! -f "$src/$x" ]; then
      say "$x in $1 is a symlink or not a file"
      return 1
    fi
  done
  if [ -d "$src/static" ] && [ -n "$(find "$src/static" -type l)" ]; then
    say "static/ in $1 holds a symlink"
    return 1
  fi
  mv "$src/compose.yml" "$src/Caddyfile" "$rel/"
  if [ -d "$src/static" ]; then mv "$src/static" "$rel/static"; else mkdir "$rel/static"; fi
}

# pg_major <image ref>: the leading digits of the tag (15 in postgres:15@...).
pg_major() {
  expr "X$(tag "$1")" : 'X\([0-9]*\)' || true
}

# tag_version <image ref>: the version in the tag, without a leading v (1.23.0
# in ...openkat-rocky:v1.23.0@...); empty when it is not digits and dots alone.
tag_version() {
  t=$(tag "$1")
  t=${t#v}
  case $t in *[!0-9.]* | .* | *. | *..*) t="" ;; esac
  printf '%s' "$t"
}
kat_version() { tag_version "$1"; }
xtdb_version() { tag_version "$1"; }

# safe_restore <from> <to>: whether both releases pin the identical references,
# tag and digest, for the same services with images that own data: going from one
# to the other cannot cross a migration.
safe_restore() {
  a=$dir/releases/$1/compose.yml
  b=$dir/releases/$2/compose.yml
  [ -f "$a" ] && [ -f "$b" ] || return 1
  da=$(data_refs "$a")
  [ -n "$da" ] && [ "$da" != "{}" ] && [ "$da" = "$(data_refs "$b")" ]
}

# load_seed <release>: OpenKAT's own fixture into Rocky's database, when
# <release> pins other OpenKAT images than what ran last, or nothing ran yet.
load_seed() {
  l=$(last_ran)
  if [ "$(jget .ever_ran)" = true ] && [ -n "$l" ] && [ -f "$dir/releases/$l/compose.yml" ] &&
    [ "$(kat_refs "$1")" = "$(kat_refs "$l")" ]; then return 0; fi
  if ! compose "$1" exec -T rocky python3 manage.py loaddata OOI_database_seed.json >>"$work/out" 2>&1; then
    say "loading the seed of release $1 failed (output in the journal)"
    return 1
  fi
}

# kat_refs <release>: as data_refs, for the services with an OpenKAT image.
kat_refs() {
  data_refs "$dir/releases/$1/compose.yml" |
    jq -c "$def_name"'with_entries(select(.value | name | startswith("openkat-")))'
}

# last_ran: the release that ran last; empty when there is none.
last_ran() { jget '.running.release // .previous.release'; }

# dump <release>: a dump of the databases into backups/, before applying
# <release>; refused when pg_dumpall fails or writes nothing. Only when
# <release> pins other images that own data than what ran last. The newest
# $keep_snapshots are kept, and the one migration_risk names. Skipped until a
# release has run successfully once.
dump() {
  [ "$(jget .ever_ran)" = true ] || return 0
  l=$(last_ran)
  if [ -n "$l" ] && safe_restore "$1" "$l"; then return 0; fi
  f=$backups/$(date -u +%Y%m%dT%H%M%SZ)-before-$1.sql
  # exec reaches the project's postgres container, whichever release file
  # names it.
  if ! (umask 077 && compose "$1" exec -T postgres pg_dumpall -U postgres >"$f" 2>>"$work/out"); then
    rm -f "$f"
    say "database dump failed, nothing deployed (output in the journal)"
    return 1
  fi
  if [ ! -s "$f" ]; then
    rm -f "$f"
    say "database dump is empty, nothing deployed"
    return 1
  fi
  jset --arg f "${f##*/}" --arg at "$(now)" '.last_backup = {file: $f, at: $at}'
  # shellcheck disable=SC2012 # names are ours: digits, letters, dashes
  ls -1t "$backups"/*.sql | tail -n +"$((keep_snapshots + 1))" | while read -r stale; do
    [ "${stale##*/}" = "$(jget .migration_risk.dump)" ] || rm -f "$stale"
  done
}

# lower <a> <b>: whether version <a> is lower than <b>, number by number; also
# when either is empty (unreadable).
lower() {
  [ -n "$1" ] && [ -n "$2" ] || return 0
  awk -v a="$1" -v b="$2" 'BEGIN {
    n = split(a, x, "."); m = split(b, y, ".")
    for (i = 1; i <= n || i <= m; i++) {
      if (x[i] + 0 < y[i] + 0) exit 0
      if (x[i] + 0 > y[i] + 0) exit 1
    }
    exit 1
  }'
}

# downgrade <release>: whether a service of <release> has a lower OpenKAT
# version, XTDB version or PostgreSQL major than what ran last, or one that
# cannot be read. Each is compared with the same service, or, when that one is
# new or had another image, with every service that had this image. An identical
# reference is never a downgrade.
downgrade() {
  l=$(last_ran)
  [ "$(jget .ever_ran)" = true ] && [ -n "$l" ] || return 1
  a=$dir/releases/$1/compose.yml
  b=$dir/releases/$l/compose.yml
  [ -f "$a" ] && [ -f "$b" ] || return 0
  jq -n -r --argjson a "$(data_refs "$a")" --argjson b "$(data_refs "$b")" "$def_name"'
    $a | to_entries[] | .key as $s | .value as $new | ($new | name) as $n
    | (if ($b[$s] // "" | name) == $n then $b[$s] else $b[] | select(name == $n) end)
    | select(. != $new) | "\($n) \($new) \(.)"' >"$work/pairs" || return 0
  while read -r n ra rb; do
    case $n in
    postgres) lower "$(pg_major "$ra")" "$(pg_major "$rb")" && return 0 ;;
    xtdb-*) lower "$(xtdb_version "$ra")" "$(xtdb_version "$rb")" && return 0 ;;
    *) lower "$(kat_version "$ra")" "$(kat_version "$rb")" && return 0 ;;
    esac
  done <"$work/pairs"
  return 1
}

# note_risk <release>: before <release> is started: when going back from it to
# what ran last could cross a migration, write migration_risk. The dump it names
# stays the one from before the first attempt with these images.
note_risk() {
  [ "$(jget .ever_ran)" = true ] || return 0
  safe_restore "$1" "$(last_ran)" && return 0
  f=$dir/releases/$1/compose.yml
  if ! jset --arg r "$1" --argjson im "$(data_refs "$f")" \
    '.migration_risk = {release: $r, images: $im,
                        dump: (.migration_risk.dump // .last_backup.file)}'; then
    say "writing state.json failed, nothing deployed"
    return 1
  fi
}

# prune: drop every release except running and previous.
prune() {
  keep1=$(jget .running.release)
  keep2=$(jget .previous.release)
  for r in "$dir"/releases/*; do
    [ -d "$r" ] || continue
    s=${r##*/}
    if [ "$s" = "$keep1" ] || [ "$s" = "$keep2" ]; then continue; fi
    rm -rf "$r"
  done
}

# link_current <release>: repoint `current` in one rename (GNU mv -T).
link_current() {
  rm -f "$dir/.current.tmp"
  ln -s "releases/$1" "$dir/.current.tmp"
  mv -fT "$dir/.current.tmp" "$dir/current"
}

# attempt <release> <how>: bring it up and verify. <how> is `restart` (dump the
# databases when images change, and note the migration risk first; load the seed
# before verifying when OpenKAT images change), `reapply`
# (bring the same release up again: no dump, as nothing can migrate, and the
# database may be what is down) or `recreate` (as reapply, but replace the
# containers the last verify found wrong, which a plain `up` leaves alone while
# they run, also when they hang). Messages go to $work/msg (emptied first).
attempt() {
  : >"$work/msg" || return 1
  touched=no
  if [ "$2" = restart ]; then
    if ! dump "$1"; then
      dump_failed=yes
      return 1
    fi
    note_risk "$1" || return 1
  fi
  touched=yes
  tried=$1
  how_up=$2
  verified=no
  # --remove-orphans is limited to containers labelled with this project's name.
  if [ "$2" = recreate ]; then
    names=$(printf '%s\n' "$bad" | sed -n 's/^\([a-z0-9_-]*\) (.*/\1/p')
    # Service names are [a-z0-9_-]: split on purpose, one argument each.
    # shellcheck disable=SC2086
    set -- --force-recreate --no-deps $names
  else
    set -- --remove-orphans
  fi
  [ -z "$open_rel" ] || stale=yes
  rc=0
  compose "$tried" up -d --wait --wait-timeout "$health_timeout" "$@" >>"$work/out" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    say "compose up of $tried failed (exit $rc); its output is in the journal (sudo journalctl -u openkat-reconcile)"
    return 1
  fi
  now_up=$tried
  if [ "$how_up" = restart ]; then load_seed "$tried" || return 1; fi
  verify "$tried"
}

# record_running <release> <commit>: what runs now, that something ran, and that
# there is no migration risk any more: in one write, so a run killed here cannot
# leave a release that is never dumped, or half of an upgrade.
record_running() {
  jset --arg r "$1" --arg c "$2" --arg at "$(now)" --argjson im "$(images "$1")" '
    (if .running.release == $r then .running.commit = $c | .running.images = $im
     else .previous = .running
       | .running = {release: $r, commit: $c, since: $at, images: $im} end)
    | .ever_ran = true
    | .last_attempt = {release: $r, result: "deployed", at: $at, error: null}
    | del(.migration_risk)'
  link_current "$1"
  prune
}

# record_failure <release>: on the failed list, with the script's messages.
record_failure() {
  jset --arg r "$1" --arg at "$(now)" --arg e "$(tail -n 20 "$work/msg")" '
    .failed = (((.failed // []) - [$r]) + [$r])[-50:]
    | .last_attempt = {release: $r, result: "failed", at: $at, error: $e}
    | del(.stop_failed)'
  recorded=yes
}

# saw_open <release>: look just found the site open, with this release up.
saw_open() {
  open_rel=$1
  open_why=$site_why
  stale=no
}

# ask_site: look once, without retries. When the site is open, $open_rel names a
# release to stop it with: what this run or an earlier one brought up, else any.
# A closed site, or a Rocky that has exited or is gone, ends site_open. Anything
# else proves nothing.
# When this run saw the site open before, and brought something up since, only
# what is up now counts: a closed site is no longer open, and without a clear
# answer it still is only when no other release came up after it. An `up` that
# failed does not count as one: the open release may still run.
ask_site() {
  asked=yes
  look
  was=$(jget .site_open)
  # shellcheck disable=SC2012 # names are ours: release ids
  for r in "$now_up" "$tried" "$was" "$(jget .running.release)" "$(jget .migration_risk.release)" \
    "$(jget .previous.release)" "$(ls "$dir/releases" | head -n 1)" none; do
    if [ -n "$r" ] && [ -f "$dir/releases/$r/compose.yml" ]; then break; fi
  done
  if [ "$site" = open ]; then
    saw_open "$r"
    return 0
  fi
  if [ "$site" = closed ] || [ "$open_rel" != "$now_up" ]; then open_rel=""; fi
  stale=no
  if [ -n "$was" ] && { [ "$site" = closed ] || rocky_gone "$r"; }; then
    jset 'del(.site_open)'
  fi
}

# rocky_gone <release>: whether Rocky's container has exited, or there is none.
rocky_gone() {
  compose "$1" ps -a --format json rocky >"$work/ps" 2>>"$work/out" &&
    jq -e -s 'flatten | all(.[] | select(.Service == "rocky"); .State == "exited")' "$work/ps" >/dev/null 2>>"$work/out"
}

# stop_site: stop every service of the open release but PostgreSQL, and check that
# the site is no longer open. The hold file comes first, so that nothing starts
# the site again when this run is killed. What happened goes in $closed; the
# warning says it was stopped, or finish says, for as long as site_open is there,
# that it may be open.
stop_site() {
  closed=$not_stopped_text
  if [ ! -e "$hold" ]; then
    printf 'release %s: %s (%s)\n' "$open_rel" "$closed" "$open_why" >"$hold" ||
      echo "the hold file could not be written" >&2
  fi
  names=$(services "$dir/releases/$open_rel/compose.yml" | grep -vx postgres) || names=""
  # Service names are [a-z0-9_-]: split on purpose, one argument each. Without
  # any, a file this script cannot read, compose stops all.
  # shellcheck disable=SC2086
  if compose "$open_rel" stop $names >>"$work/out" 2>&1; then
    look
    [ "$site" = open ] || closed=$stopped_text
  fi
  if [ "$closed" = "$stopped_text" ]; then
    warning="${warning:+$warning; }$closed"
    # Also when it was an earlier run that could not stop it.
    if grep -qF "$not_stopped_text" "$hold"; then
      sed "s/$not_stopped_text/$closed/" "$hold" >"$work/hold" && cat "$work/hold" >"$hold"
    fi
    jset 'del(.site_open)'
  else
    jset --arg r "$open_rel" '.site_open = $r'
  fi
}

# close_site: look when this run did not see the site open, or brought something up
# since; stop one that is open, and leave that in the state and last_attempt. Adjusts $state.
close_site() {
  if [ -z "$open_rel" ] || [ "$stale" = yes ]; then ask_site; fi
  [ -n "$open_rel" ] || return 0
  stop_site
  if [ "$closed" = "$not_stopped_text" ]; then
    # stop_failed: broken only because of the stop, not of a failed restore.
    case $state in
    held | broken) ;;
    *)
      state=broken
      jset '.stop_failed = true'
      ;;
    esac
  elif [ "$state" != broken ] || [ "$(jget .stop_failed)" = true ]; then
    state=held
  fi
  if [ "$recorded" = yes ]; then
    jset --arg c "$closed" '.last_attempt.error += "\n" + $c'
  fi
  # A stop that failed in an earlier run worked now: what that run wrote is over.
  if [ "$closed" = "$stopped_text" ]; then
    jset --arg o "$not_stopped_text" --arg c "$closed" '
      if .last_attempt.error then .last_attempt.error |= (split($o) | join($c)) else . end'
  fi
}

# same_risk <release>: whether <release> uses the images that may have changed
# the data (.migration_risk), or there is no such risk.
same_risk() {
  [ -n "$(jget .migration_risk.release)" ] || return 0
  f=$dir/releases/$1/compose.yml
  [ -f "$f" ] || return 1
  [ "$(data_refs "$f")" = "$(jq -c -S '.migration_risk.images' "$state_file")" ]
}

# hold_for_risk <reason>: write the hold file, with the dump from before the
# images changed; nothing is known to run any more.
hold_for_risk() {
  b=$(jget .migration_risk.dump)
  printf '%s\ndump: %s\n' "$1" "${b:-none}" >"$hold"
  jset 'if .running then .previous = .running | .running = null else . end'
}

# keep_running: re-apply the running release when it is unhealthy, and recreate
# the services that are not healthy when that does not help; never roll back. A
# warning either way; fails when it is still not healthy, and at once, without
# repairs, when the site is open. When a release with
# other images was started after it, it is not started again: hold.
keep_running() {
  kr=$(jget .running.release)
  [ -n "$kr" ] || return 0
  : >"$work/msg"
  if ! same_risk "$kr"; then
    m=$(jget .migration_risk.release)
    say "release $m was started and may have changed the data; release $kr, with other images, is not started"
    hold_for_risk "$(tail -n 1 "$work/msg")"
    warning="${warning:+$warning; }$(tail -n 1 "$work/msg"): hold file written (dump ${b:-none}); see the runbook"
    return 1
  fi
  # An open site first: the repairs below take long, and do not come before the
  # stop, which finish does.
  look
  if [ "$site" = open ]; then
    say "$site_why"
    saw_open "$kr"
    verified=no
    warning="${warning:+$warning; }running release $kr is open: $site_why"
    return 1
  fi
  verify "$kr" && return 0
  how=re-applied
  if ! attempt "$kr" reapply; then
    how="re-applied it and recreated"
    # Without a service known to be wrong, nothing is recreated; and recreating
    # does not close an open site.
    if [ -n "$open_rel" ] || [ -z "$bad" ] || ! attempt "$kr" recreate; then
      warning="${warning:+$warning; }running release $kr was unhealthy; re-applying it failed: $(tail -n 1 "$work/msg")"
      return 1
    fi
  fi
  link_current "$kr"
  warning="${warning:+$warning; }running release $kr was unhealthy; $how it"
}

# deploy <release> <commit>: apply a release other than the running one.
deploy() {
  : >"$work/msg"
  if ! export_release "$2" "$1"; then
    record_failure "$1"
    finish failed
  fi
  old=$(jget .running.release)
  # Whatever is refused or has to wait: what runs is still kept healthy.
  # First whether this script reads the release right: all that follows needs it.
  rc=0
  readable "$1" || rc=$?
  if [ "$rc" -eq 2 ]; then
    warning="release $1: $why; retried next run"
    if [ -n "$old" ] && same_risk "$old"; then keep_running || true; fi
    finish waiting
  elif [ "$rc" -ne 0 ]; then
    warning="compose.yml of release $1 cannot be read by the reconciler: $why; nothing deployed"
    keep_running || true
    finish failed
  fi
  # After a failure that may have migrated the data, only the same images.
  if ! same_risk "$1"; then
    warning="release $1 would start other images than release $(jget .migration_risk.release), whose failed deploy may have migrated the data: restore the dump with the previous release and adopt it first (README, \"Recovering after an image change\")"
    keep_running || true
    finish failed
  fi
  if downgrade "$1"; then
    warning="release $1 would go back to an older OpenKAT, XTDB or PostgreSQL than release $(last_ran), which ran last and may have changed the data, or its version cannot be read: restore a dump with the older release and adopt it instead (README, \"Recovering after an image change\")"
    keep_running || true
    finish failed
  fi
  # Pull first: a registry that does not answer changes nothing.
  if ! compose "$1" pull -q >>"$work/out" 2>&1; then
    warning="pull of the images of release $1 failed, retried next run (output in the journal)"
    # Not after an upgrade that was cut off: the next run finishes it, no hold.
    if [ -n "$old" ] && same_risk "$old"; then keep_running || true; fi
    finish waiting
  fi
  if attempt "$1" restart; then
    record_running "$1" "$2"
    finish running
  fi
  # An upgrade that was cut off, whose dump from before it is still there: only
  # wait (PostgreSQL may not be ready yet), the next run tries again.
  b=$(jget .migration_risk.dump)
  if [ "$dump_failed" = yes ] && [ -n "$b" ] && [ -s "$backups/$b" ]; then
    warning="$(tail -n 1 "$work/msg"); retried next run, the dump from before release $1 is kept ($b)"
    finish waiting
  fi
  record_failure "$1"
  # A failed dump stops the deploy before anything changed: nothing to restore.
  [ "$touched" = no ] && finish failed
  # After a first start there is nothing to restore, and nothing to protect: the
  # next release may follow, with any images.
  if [ "$(jget .ever_ran)" != true ]; then
    jset '.running = null'
    finish failed
  fi
  # note_risk wrote it: going back could cross a migration.
  if [ -n "$(jget .migration_risk.release)" ]; then
    hold_for_risk "deploy of release $1 failed after an image change; nothing restored"
    warning="deploy of $1 failed after an image change: nothing restored, hold file written (dump ${b:-none}); see the runbook"
    finish failed
  fi
  # What to restore: the release that ran before this attempt.
  cand=$old
  if [ -z "$cand" ]; then
    warning="deploy of $1 failed, and no release ran before it to restore"
    finish broken
  fi
  if attempt "$cand" reapply; then
    jset '.last_attempt.result = "restored"'
    link_current "$cand"
    prune
    finish failed
  fi
  warning="restore of $cand failed: $(tail -n 1 "$work/msg")"
  jset '.previous = .running | .running = null'
  finish broken
}

# retry <release>: off the failed list; the next run tries it again.
if [ "$cmd" = retry ]; then
  if ! jq -e --arg r "$arg" 'any(.failed[]?; . == $r)' "$state_file" >/dev/null; then
    echo "release $arg is not on the failed list" >&2
    exit 2
  fi
  jset --arg r "$arg" '.failed -= [$r]'
  st=$(jget .state)
  finish "${st:-waiting}"
fi

# adopt <release>: a person brought <release> up by hand; record it as running.
if [ "$cmd" = adopt ]; then
  if [ ! -f "$dir/releases/$arg/compose.yml" ]; then
    echo "release $arg is not in $dir/releases" >&2
    exit 2
  fi
  if ! verify "$arg"; then
    echo "release $arg is not verified, not adopted:" >&2
    cat "$work/msg" >&2
    exit 1
  fi
  jset --arg r "$arg" --arg at "$(now)" --argjson im "$(images "$arg")" '
    (if .running.release == $r then .running.commit
     elif .previous.release == $r then .previous.commit
     elif .target.release == $r then .target.commit else null end) as $c
    | .previous = (if .running and .running.release != $r then .running
                   elif .previous.release == $r then null else .previous end)
    | .running = {release: $r, commit: $c, since: $at, images: $im}
    | .failed -= [$r] | .ever_ran = true | del(.migration_risk)'
  link_current "$arg"
  prune
  finish running
fi

# 1. Fetch the branch head into repo/, a bare repository this script owns.
export GIT_TERMINAL_PROMPT=0 GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=30
gd=$(git -C "$repo" rev-parse --git-dir 2>/dev/null) || gd=""
case $gd in . | .git) ;; *) git init -q --bare "$repo" ;; esac
if ! bounded 120 git -C "$repo" fetch -q --no-tags "$repo_url" \
  "+refs/heads/$branch:refs/remotes/origin/$branch" >"$work/fetch" 2>&1; then
  warning="fetch of $branch from $repo_url failed, nothing changed: $(tail -n 1 "$work/fetch")"
  st=$(jget .state)
  finish "${st:-waiting}"
fi
commit=$(git -C "$repo" rev-parse --verify -q "refs/remotes/origin/$branch^{commit}")
if ! target=$(release_id "$repo" "$commit"); then
  warning="$commit has no deployment/openkat/compose.yml or no deployment/openkat/Caddyfile, nothing changed"
  st=$(jget .state)
  finish "${st:-waiting}"
fi
jset --arg r "$target" --arg c "$commit" '.target = {release: $r, commit: $c}'

# 2. Hands off while the hold file exists.
[ -e "$hold" ] && finish held

# Without the Docker daemon nothing can be judged: change nothing, say so.
if ! bounded 60 docker info >/dev/null 2>&1; then
  warning="docker daemon not reachable, nothing changed"
  st=$(jget .state)
  [ "$st" = held ] && st=""
  finish "${st:-waiting}"
fi

# 3. Nothing to do when the target runs and is healthy. When it is not,
# re-apply it; never roll back, mark it failed or hold for that: the next run
# tries again.
if [ "$target" = "$(jget .running.release)" ]; then
  jset --arg c "$commit" '.running.commit = $c'
  keep_running && finish running
  jset --arg r "$target" --arg at "$(now)" --arg e "$(tail -n 20 "$work/msg")" '
    .last_attempt = {release: $r, result: "reapply-failed", at: $at, error: $e}'
  recorded=yes
  finish failed
fi

# 4. A failed release is not retried; the fix is a new commit. What runs is
# still kept healthy.
if jq -e --arg r "$target" 'any(.failed[]?; . == $r)' "$state_file" >/dev/null; then
  keep_running || true
  [ "$(jget .state)" = broken ] && finish broken
  finish failed
fi

# 5-9. Export, apply, verify, record, write the status.
deploy "$target" "$commit"
