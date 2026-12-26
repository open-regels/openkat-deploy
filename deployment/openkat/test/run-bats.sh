#!/usr/bin/env bash
# Runs bats files and fails unless every test in them ran and passed:
#   run-bats.sh [-j <parts>] <file.bats>...
# Prints a line per file, with the number of tests that ran and the number of @test
# entries in it: a test that is lost on the way is a failure too. Shows all output of
# a file that failed, and names the tests that were skipped.
#
# With -j the tests of each file are divided over so many bats processes, which run
# at the same time; reconcile.bats takes ten minutes without. A test that fails that
# way is run alone before anything is concluded: bats <file> -f '<name>'.
# Env: BATS, the bats to use (default: the one on the PATH).
set -euo pipefail

bats=${BATS:-bats}
parts=1
usage() {
  echo "usage: run-bats.sh [-j <parts>] <file.bats>..." >&2
  exit 2
}
if [ "${1:-}" = -j ]; then
  parts=${2:-}
  case $parts in '' | 0* | *[!0-9]*) usage ;; esac
  shift 2
fi
[ $# -gt 0 ] || usage

out=$(mktemp -d)
trap 'rm -rf -- "$out"' EXIT
wrong=0

for file in "$@"; do
  [ -f "$file" ] || { echo "there is no $file" >&2 && exit 2; }
  rm -rf -- "${out:?}"/*
  sed -n 's/^@test "\(.*\)" {$/\1/p' "$file" >"$out/names"
  # Every entry, also one written in another way, which is not in names.
  want=$(grep -c '^[[:space:]]*@test[[:space:]]' "$file") || want=0
  start=$SECONDS
  pids=()
  for ((p = 0; p < parts; p++)); do
    filter=()
    if [ "$parts" -gt 1 ]; then
      # Every so manyth name, as one pattern that matches these names only.
      names=$(awk -v n="$parts" -v p="$p" 'NR % n == p' "$out/names" |
        sed 's/[][\\.*^$+?(){}|/]/\\&/g' | paste -sd '|' -)
      [ -n "$names" ] || continue
      filter=(-f "^($names)\$")
    fi
    # A script starts a background command with SIGINT ignored, and so would be every
    # program that the tests try to interrupt.
    env --default-signal=INT "$bats" --formatter tap ${filter[@]+"${filter[@]}"} "$file" >"$out/part$p" 2>&1 &
    pids+=($!)
  done
  bad=0
  for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || bad=$((bad + 1)); done

  ran=$(cat "$out"/part* 2>/dev/null | grep -cE '^(not )?ok [0-9]+ ') || ran=0
  text="${file##*/}: $ran of $want tests ran, $((SECONDS - start)) s"
  if [ "$bad" -eq 0 ] && [ "$ran" -eq "$want" ] && [ "$want" -gt 0 ]; then
    echo "ok      $text"
    sed -n 's/^ok [0-9]* \(.*# skip.*\)/        skipped: \1/p' "$out"/part*
  else
    echo "FAILED  $text"
    cat "$out"/part* 2>/dev/null || true
    wrong=$((wrong + 1))
  fi
done
[ "$wrong" -eq 0 ] || { echo "$wrong file(s) failed" >&2 && exit 1; }
