#!/usr/bin/env bats
# Tests for run-bats.sh, on small files made here. bats itself runs inside bats.

setup() {
  RUN="$BATS_TEST_DIRNAME/run-bats.sh"
  F="$BATS_TEST_TMPDIR/some.bats"
  export BATS="$BATS_ROOT/bin/bats"
  unset BATS_TEST_FILTER
}

# file NAME...: a bats file with these tests; "bad ..." fails and "skipped ..." skips.
file() {
  local name body
  : >"$F"
  for name in "$@"; do
    body=true
    case $name in bad*) body=false ;; skipped*) body='skip here' ;; esac
    printf '@test "%s" {\n  echo x >>"%s/ran"\n  %s\n}\n' "$name" "$BATS_TEST_TMPDIR" "$body" >>"$F"
  done
}

@test "every test runs once, in one part and in several, also with odd characters in the names" {
  local parts
  file one 'one two' 'a (b) [c] 1+1 *' 'x|y.z?' five
  for parts in 1 2 3 9; do
    rm -f "$BATS_TEST_TMPDIR/ran"
    run bash "$RUN" -j "$parts" "$F"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == "ok      some.bats: 5 of 5 tests ran,"* ]] || { echo "$output"; return 1; }
    [ "$(wc -l <"$BATS_TEST_TMPDIR/ran")" -eq 5 ]
  done
}

@test "a test that fails is a failure, with its output, and the next file still runs" {
  file good 'bad one' other
  cp "$F" "$BATS_TEST_TMPDIR/first.bats"
  file good
  run bash "$RUN" -j 2 "$BATS_TEST_TMPDIR/first.bats" "$F"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED  first.bats: 3 of 3"*"not ok "*"bad one"*"ok      some.bats: 1 of 1"* ]] ||
    { echo "$output"; return 1; }
}

@test "an entry that does not run is a failure" {
  file one two
  # Not found by name, so no part gets it.
  printf "@test 'three' {\n  true\n}\n" >>"$F"
  run bash "$RUN" -j 2 "$F"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED  some.bats: 2 of 3"* ]] || { echo "$output"; return 1; }
}

@test "a file without tests, or that is not there, is a failure" {
  : >"$F"
  run bash "$RUN" "$F"
  [ "$status" -eq 1 ]
  run bash "$RUN" "$F.not"
  [ "$status" -eq 2 ]
  run bash "$RUN" -j 0 "$F"
  [ "$status" -eq 2 ]
}

@test "a skipped test is named" {
  file one 'skipped two'
  run bash "$RUN" "$F"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipped: skipped two"* ]] || { echo "$output"; return 1; }
}

@test "the tests can be interrupted: SIGINT is not ignored, in one part and in several" {
  local parts
  printf "@test \"int\" {\n  run sh -c \x27kill -INT \$\$; echo alive\x27\n  [ \"\$status\" -eq 130 ]\n}\n" >"$F"
  for parts in 1 2; do
    run bash "$RUN" -j "$parts" "$F"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  done
}
