#!/usr/bin/env bats
# Tests for deployment/openkat/owner.sh. `az` and `curl` are the stubs in
# owner-stubs/, which list the files that drive them: nothing here reaches Azure,
# the VM or the site. The az stub runs the wrapper that owner.sh sends, for real,
# with a local bare repository in the place of GitHub.
#
# owner.sh runs with a PATH that holds only the stubs and a logging stand-in for
# each program it may use, so a value in an argument is seen, and so is a program
# that is not in the list below. The values are made up for these tests.
# Needs git and jq.
# shellcheck disable=SC2016,SC2030,SC2031

setup_file() {
  export STUBS="$BATS_TEST_DIRNAME/owner-stubs"
  export WRAP="$BATS_FILE_TMPDIR/wrap"
  export ORIGIN="$BATS_FILE_TMPDIR/origin.git"
  mkdir "$WRAP"
  local name
  for name in cat cut date grep head iconv jq mkdir mktemp od readlink rm sed stat tail tr uname; do
    ln -s "$STUBS/program" "$WRAP/$name"
  done
  # A sleep that takes no time, but for the time limit.
  printf '%s\n' '#!/bin/sh' 'echo "sleep $*" >>"$STUB_DIR/argv.log"' >"$WRAP/sleep"
  chmod 755 "$WRAP/sleep"

  # Branch main has scripts that record what they get. Another branch has others.
  local work="$BATS_FILE_TMPDIR/work" script
  git init -q --bare "$ORIGIN"
  git init -q "$work"
  git -C "$work" checkout -q -b other
  mkdir -p "$work/deployment/openkat/vm"
  for script in secrets superuser hold; do
    printf '%s\n' 'echo "THE WRONG BRANCH"' >"$work/deployment/openkat/vm/$script.sh"
  done
  commit "$work" other
  git -C "$work" checkout -q -b main
  for script in secrets superuser hold; do
    printf '%s\n' \
      "echo $script >>\"\$STUB_DIR/ran\"" \
      'echo "$#" >"$STUB_DIR/ran.args"' \
      'env | grep -E "^(SUPERUSER|HOLD)_" | sort >"$STUB_DIR/ran.env"' \
      'if [ -e "$STUB_DIR/vm.err" ]; then cat "$STUB_DIR/vm.err" >&2; fi' \
      'if [ -e "$STUB_DIR/vm.out" ]; then cat "$STUB_DIR/vm.out"; else echo DONE; fi' \
      'exit "$(cat "$STUB_DIR/vm.rc" 2>/dev/null || echo 0)"' >"$work/deployment/openkat/vm/$script.sh"
  done
  commit "$work" main
}

commit() { # commit WORK BRANCH
  git -C "$1" add -A
  git -C "$1" -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false commit -q -m "$2"
  git -C "$1" push -q "$ORIGIN" "$2"
}

setup() {
  OWNER="$BATS_TEST_DIRNAME/../owner.sh"
  export STUB_DIR="$BATS_TEST_TMPDIR/stub"
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"
  export TEST_SUBSCRIPTION=11111111-2222-3333-4444-555555555555
  export OKAT_SUBSCRIPTION=$TEST_SUBSCRIPTION
  export OKAT_POLL_WAIT=0
  unset OKAT_POLL_LIMIT
  KEEP="$BATS_TEST_TMPDIR/keep safe" # a space, as in many a directory name
  F="$KEEP/openkat account"
  mkdir -p "$STUB_DIR" "$TMPDIR" "$KEEP"
  EMAIL='Owner.Fake@example.invalid'
  NAME="Jóhanna van 't Voorbeeld"
  PW='Fake0not0a0real0password00000001'
}

owner() { # bash keeps its pid through exec: the stubs can signal owner.sh
  PATH="$STUBS:$WRAP" /bin/bash -c 'echo $$ >"$STUB_DIR/script.pid"; exec /bin/bash "$@"' - "$OWNER" "$@"
}
write_account() { # write_account [LINE...]: the file as the owner filled it in
  if [ $# -eq 0 ]; then
    set -- '# a comment' "SUPERUSER_EMAIL=$EMAIL" "SUPERUSER_NAME=$NAME" "SUPERUSER_PASSWORD=$PW"
  fi
  printf '%s\n' "$@" >"$F"
  chmod 600 "$F"
}

# absent <grep args>: no match. Not `! grep`: bats ignores a failing `!` line
# unless it is the last of its test.
absent() { if grep "$@"; then return 1; fi; }
gone() { [ ! -e "$1" ] || { echo "there is $1"; return 1; }; }
says() { [[ $output == *"$1"* ]] || { echo "no \"$1\" in: $output"; return 1; }; }
silent_on() { if [[ $output == *"$1"* ]]; then echo "\"$1\" in: $output"; return 1; fi; }
failed() { [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }; }
passed() { [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }; }
nothing_left() { [ -z "$(ls -A "$TMPDIR")" ]; }
no_run_command_left() { [ -z "$(ls -A "$STUB_DIR/managed" 2>/dev/null)" ]; }
run_command_left() { [ "$(find "$STUB_DIR/managed" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 ]; }
deletes() { grep -cxF 'vm run-command delete' "$STUB_DIR/az.log" || true; }
no_az() { gone "$STUB_DIR/az.log"; }
nothing_created() { if [ -e "$STUB_DIR/az.log" ]; then absent -F 'create' "$STUB_DIR/az.log"; fi; }

# No value in the output, in an argument of any process, in the environment of one
# but the script on the VM, or left in a file.
no_value_shown() {
  local value where
  printf '%s\n' "$output" >"$BATS_TEST_TMPDIR/output"
  for value in "$PW" "$EMAIL" "$NAME"; do
    for where in "$BATS_TEST_TMPDIR/output" "$STUB_DIR"/{argv.log,az.env,program.env,vm.argv,vm.env.log}; do
      [ -e "$where" ] || continue
      absent -iF -- "$value" "$where" || { echo "in $where"; return 1; }
    done
  done
}

# --- the tests' own checks

@test "the check for shown values sees one in the output, an argument and an environment" {
  output="text ${EMAIL,,} text"
  if no_value_shown; then return 1; fi
  output=clean
  no_value_shown
  PATH="$WRAP" /bin/bash -c 'cat -- "$1" 2>/dev/null || :' - "$PW"
  if no_value_shown; then return 1; fi
  rm "$STUB_DIR/argv.log"
  no_value_shown
  LEAK=$PW "$WRAP/uname" >/dev/null
  if no_value_shown; then return 1; fi
}

# --- the command line

@test "without a command, or with a wrong one, it explains itself and does nothing" {
  local args
  for args in '' nonsense generate 'generate a b' send 'send all' 'send secrets F' 'send superuser' \
    'send superuser F extra' 'hold two words' 'release now' 'release --force x' 'check F'; do
    # shellcheck disable=SC2086
    run owner $args
    [ "$status" -eq 2 ] || { echo "$args: $status $output"; return 1; }
    says 'owner.sh generate <file>'
    says 'export OKAT_SUBSCRIPTION='
  done
  run owner release ''
  [ "$status" -eq 2 ]
  run owner --help
  passed
  no_az
}

@test "the usage does not mention --force" {
  run owner --help
  silent_on --force
}

# --- generate

@test "generate makes a private file with a password of 32 characters and says what is next" {
  run owner generate "$F"
  passed
  [ "$(stat -c %a "$F")" = 600 ]
  grep -qx 'SUPERUSER_EMAIL=' "$F"
  grep -qx 'SUPERUSER_NAME=' "$F"
  grep -qxE 'SUPERUSER_PASSWORD=[A-Za-z0-9]{32}' "$F"
  PW=$(sed -n 's/^SUPERUSER_PASSWORD=//p' "$F")
  no_value_shown
  says 'fill in your e-mail address and your name'
  says "send superuser $(printf %q "$F")"
  no_az
}

@test "generate is private under a loose umask too, and gives another password each time" {
  (umask 000 && owner generate "$F" && owner generate "$F.2")
  [ "$(stat -c %a "$F")" = 600 ]
  [ "$(grep PASSWORD "$F")" != "$(grep PASSWORD "$F.2")" ]
}

@test "generate never writes over a file or a symlink" {
  echo mine >"$F"
  run owner generate "$F"
  failed
  says 'exists already'
  [ "$(cat "$F")" = mine ]
  ln -s "$KEEP/nowhere" "$KEEP/link"
  run owner generate "$KEEP/link"
  failed
  gone "$KEEP/nowhere"
}

@test "generate refuses a git repository, a worktree and a symlink into one" {
  git init -q "$KEEP/repo"
  mkdir -p "$KEEP/repo/deep/er" "$KEEP/tree/sub"
  echo 'gitdir: /somewhere' >"$KEEP/tree/.git"
  ln -s "$KEEP/repo/deep" "$KEEP/link"
  local dir
  for dir in repo repo/deep/er repo/.git tree/sub link link/er; do
    run owner generate "$KEEP/$dir/account"
    failed || { echo "$dir"; return 1; }
    says 'git repository'
    gone "$KEEP/$dir/account"
  done
  cd "$KEEP/repo/deep"
  run owner generate account
  failed
  says 'git repository'
}

@test "generate takes a relative name, and says when the directory is not there" {
  cd "$KEEP"
  run env CDPATH=/ bash -c 'cd "$1" && PATH="$STUBS:$WRAP" /bin/bash "$2" generate ./account' - "$KEEP" "$OWNER"
  passed
  [ -s "$KEEP/account" ]
  run owner generate nowhere/account
  failed
  says 'there is no directory'
}

# --- the file, before anything is sent

@test "send superuser refuses a file that is not filled in, and calls no az" {
  run owner generate "$F"
  PW=$(sed -n 's/^SUPERUSER_PASSWORD=//p' "$F")
  run owner send superuser "$F"
  failed
  says 'SUPERUSER_EMAIL is still empty'
  sed -i "s/^SUPERUSER_EMAIL=.*/SUPERUSER_EMAIL=$EMAIL/" "$F"
  run owner send superuser "$F"
  failed
  says 'SUPERUSER_NAME is still empty'
  no_value_shown
  no_az
}

@test "send superuser refuses a file that others can read" {
  write_account
  local mode
  for mode in 640 604 620 660 644 601; do
    chmod "$mode" "$F"
    run owner send superuser "$F"
    failed || { echo "$mode"; return 1; }
    says 'chmod 600'
  done
  no_az
}

@test "send superuser refuses a file in a git repository, also through a symlink" {
  git init -q "$KEEP/repo"
  write_account
  mv "$F" "$KEEP/repo/account"
  ln -s "$KEEP/repo/account" "$KEEP/link"
  local path
  for path in "$KEEP/repo/account" "$KEEP/link"; do
    run owner send superuser "$path"
    failed
    says 'git repository'
  done
  no_az
}

@test "send superuser refuses wrong contents, without showing them" {
  local e="SUPERUSER_EMAIL=$EMAIL" n="SUPERUSER_NAME=$NAME" p="SUPERUSER_PASSWORD=$PW"
  refused() { # refused MESSAGE LINE...
    local message=$1
    shift
    write_account "$@"
    run owner send superuser "$F"
    failed || return 1
    says "$message" || return 1
    no_value_shown || return 1
  }
  refused 'line 4' "$e" "$n" "$p" "$PW"
  refused 'line 1' "PASSWORD=$PW"
  refused 'twice' "$e" "$n" "$p" "$p"
  refused 'SUPERUSER_PASSWORD is still empty' "$e" "$n"
  refused 'shorter than 24' "$e" "$n" 'SUPERUSER_PASSWORD=short'
  refused 'a space' "$e" "$n" "SUPERUSER_PASSWORD=$PW $PW"
  refused 'not an e-mail address' 'SUPERUSER_EMAIL=nobody' "$n" "$p"
  refused 'between quotes' "$e" "SUPERUSER_NAME=\"$NAME\"" "$p"
  refused 'starts with -' "$e" 'SUPERUSER_NAME=-x' "$p"
  refused 'UTF-8' "$e" $'SUPERUSER_NAME=Zo\xeb' "$p"
  run owner send superuser "$KEEP/nothing"
  failed
  says 'there is no file'
  no_az
}

@test "the file is data: nothing in it is run" {
  write_account "SUPERUSER_EMAIL=$EMAIL" "SUPERUSER_NAME=\$(touch $BATS_TEST_TMPDIR/ran)\`touch $BATS_TEST_TMPDIR/ran\`" \
    "SUPERUSER_PASSWORD=$PW"
  run owner send superuser "$F"
  passed
  gone "$BATS_TEST_TMPDIR/ran"
  grep -qF 'SUPERUSER_NAME=$(touch' "$STUB_DIR/ran.env"
}

@test "variables that the caller exports under the names used here give nothing away" {
  write_account
  local name
  for name in password value name line text trimmed file masks VALUE old new sorted reason names last parameters; do
    export "$name=exported"
  done
  run owner send superuser "$F"
  passed
  no_value_shown
  run owner generate "$F.2"
  passed
  PW=$(sed -n 's/^SUPERUSER_PASSWORD=//p' "$F.2")
  no_value_shown
  # With set -a in the caller, every variable would be exported.
  export SHELLOPTS
  set -a
  run owner generate "$F.3"
  set +a
  passed
  PW=$(sed -n 's/^SUPERUSER_PASSWORD=//p' "$F.3")
  no_value_shown
}

# --- before anything is made in Azure

@test "without OKAT_SUBSCRIPTION it says what to set, and calls no az" {
  write_account
  local value args
  for value in '' '  '; do
    export OKAT_SUBSCRIPTION=$value
    for args in 'send secrets' 'hold reason' release; do
      # shellcheck disable=SC2086
      run owner $args
      failed
      says 'export OKAT_SUBSCRIPTION='
      [ "${#lines[@]}" -le 2 ]
    done
  done
  unset OKAT_SUBSCRIPTION
  run owner send superuser "$F"
  failed
  says 'export OKAT_SUBSCRIPTION='
  no_az
}

@test "not signed in, another subscription, no VM: one clear line, and nothing is made" {
  before() { # before EXPECTED AZ-MESSAGE
    printf '%s\n' "$2" >"$STUB_DIR/fail_get-instance-view"
    run owner send secrets
    failed || return 1
    says "$1" || return 1
    says 'Nothing changed' || return 1
    silent_on "$TEST_SUBSCRIPTION" || return 1
    [ "${#lines[@]}" -le 2 ]
  }
  before 'az login' "ERROR: Please run 'az login' to setup account."
  before 'az login' 'ERROR: AADSTS700082: The refresh token has expired.'
  before 'does not know the subscription' "ERROR: Subscription '$TEST_SUBSCRIPTION' not found. Check the spelling and casing and try again."
  before 'there is no VM' "ERROR: (ResourceGroupNotFound) Resource group 'rg-openkat' could not be found."
  before 'there is no VM' "ERROR: (ResourceNotFound) The Resource 'x' under resource group 'rg-openkat' was not found."
  nothing_created
  nothing_left
}

@test "another az failure is shown without the subscription and the account" {
  printf '%s\n' "ERROR: (AuthorizationFailed) The client '$EMAIL' with object id '99999999-aaaa-bbbb-cccc-dddddddddddd' over /subscriptions/$TEST_SUBSCRIPTION/x" \
    >"$STUB_DIR/fail_get-instance-view"
  run owner send secrets
  failed
  says AuthorizationFailed
  silent_on "$TEST_SUBSCRIPTION"
  silent_on 99999999-aaaa
  no_value_shown
  nothing_created
}

@test "a VM that is not running is refused, with how to start it" {
  local power
  for power in PowerState/deallocated PowerState/stopped PowerState/starting unknown; do
    echo "$power" >"$STUB_DIR/power"
    run owner release
    failed
    says 'is not running'
    says 'az vm start --subscription "$OKAT_SUBSCRIPTION"'
    [ "${#lines[@]}" -le 2 ]
  done
  nothing_created
}

@test "a missing az or jq is named" {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir "$bin"
  cp -P "$WRAP"/* "$bin/"
  cp "$STUBS/curl" "$bin/"
  run env PATH="$bin" /bin/bash "$OWNER" release
  failed
  says 'az is not installed'
  rm "$bin/jq"
  run env PATH="$bin" /bin/bash "$OWNER" check
  failed
  says 'jq is not installed'
}

# --- send

@test "send superuser gives the three values to the script, and to nothing else" {
  write_account
  run owner send superuser "$F"
  passed
  [ "$(cat "$STUB_DIR/ran")" = superuser ]
  [ "$(cat "$STUB_DIR/ran.args")" = 0 ]
  [ "$(cat "$STUB_DIR/ran.env")" = "$(printf '%s\n' "SUPERUSER_EMAIL=$EMAIL" "SUPERUSER_NAME=$NAME" "SUPERUSER_PASSWORD=$PW")" ]
  # The logs that the next check reads are there.
  [ -s "$STUB_DIR/vm.env.log" ] && [ -s "$STUB_DIR/vm.argv" ] && [ -s "$STUB_DIR/az.env" ] && [ -s "$STUB_DIR/program.env" ]
  no_value_shown
  says 'your OpenKAT account exists'
  no_run_command_left
  nothing_left
}

@test "a file from another editor works too: CRLF, a BOM, spaces and no last line end" {
  printf '\357\273\277SUPERUSER_EMAIL = %s \r\nSUPERUSER_NAME=  %s\r\n\r\nSUPERUSER_PASSWORD=%s' "$EMAIL" "$NAME" "$PW" >"$F"
  chmod 600 "$F"
  run owner send superuser "$F"
  passed
  [ "$(cat "$STUB_DIR/ran.env")" = "$(printf '%s\n' "SUPERUSER_EMAIL=$EMAIL" "SUPERUSER_NAME=$NAME" "SUPERUSER_PASSWORD=$PW")" ]
}

@test "send secrets sends no parameter" {
  run owner send secrets
  passed
  [ "$(cat "$STUB_DIR/ran")" = secrets ]
  [ ! -s "$STUB_DIR/ran.env" ]
  absent -F -- --protected-parameters "$STUB_DIR/argv.log"
  says 'owner.sh release'
  no_run_command_left
  nothing_left
}

@test "every az call names the subscription and the resource group, and az keeps no log" {
  write_account
  owner send superuser "$F"
  grep '^az ' "$STUB_DIR/argv.log" >"$BATS_TEST_TMPDIR/calls"
  [ "$(wc -l <"$BATS_TEST_TMPDIR/calls")" -ge 5 ]
  absent -vF -- "--subscription $TEST_SUBSCRIPTION --resource-group rg-openkat" "$BATS_TEST_TMPDIR/calls"
  local setting
  for setting in AZURE_LOGGING_ENABLE_LOG_FILE=no AZURE_CORE_COLLECT_TELEMETRY=no; do
    [ "$(grep -cx "$setting" "$STUB_DIR/az.env")" -eq "$(wc -l <"$BATS_TEST_TMPDIR/calls")" ]
  done
}

@test "the files with the values are gone as soon as az has read them" {
  write_account
  run owner send superuser "$F"
  passed
  gone "$STUB_DIR/wrong"
  echo 'ERROR: no' >"$STUB_DIR/fail_create"
  run owner send superuser "$F"
  failed
  gone "$STUB_DIR/wrong"
}

@test "each run has a name of its own, so a run command that was left does not matter" {
  echo 'Running|Succeeded' >"$STUB_DIR/states"
  export OKAT_POLL_LIMIT=0
  run owner send secrets
  failed
  run_command_left
  rm "$STUB_DIR/states"
  run owner send secrets
  passed
  run_command_left
  [ "$(grep -oE -- '--name openkat-secrets-[0-9]{14}-[0-9a-f]{8}' "$STUB_DIR/argv.log" | sort -u | wc -l)" -eq 2 ]
}

# --- the wrapper

@test "the wrapper runs the script of branch main, says which commit, and cleans up" {
  run owner send secrets
  passed
  says "running vm/secrets.sh of commit $(git -C "$ORIGIN" rev-parse main)"
  silent_on 'WRONG BRANCH'
  grep -qF -- '--branch main https://github.com/open-regels/openkat-deploy.git' "$STUB_DIR/vm.argv"
  [ -z "$(ls -A "$STUB_DIR/vmtmp")" ]
  [ "$(cat "$STUB_DIR/wrapper.rc")" -eq 0 ]
}

@test "the wrapper passes on the exit status of the script, and cleans up" {
  echo 7 >"$STUB_DIR/vm.rc"
  echo 'no luck' >"$STUB_DIR/vm.out"
  run owner send secrets
  failed
  [ "$(cat "$STUB_DIR/wrapper.rc")" -eq 7 ]
  [ -z "$(ls -A "$STUB_DIR/vmtmp")" ]
}

@test "the wrapper without GitHub runs nothing and fails" {
  touch "$STUB_DIR/no_github"
  run owner send secrets
  failed
  says 'could not fetch the scripts'
  gone "$STUB_DIR/ran"
  [ -z "$(ls -A "$STUB_DIR/vmtmp")" ]
  no_run_command_left
}

@test "the wrapper is a shell script that shellcheck and dash accept" {
  write_account
  owner send superuser "$F"
  sh -n "$STUB_DIR/sent.sh"
  absent -F "$PW" "$STUB_DIR/sent.sh"
  if command -v shellcheck >/dev/null; then shellcheck "$STUB_DIR/sent.sh"; fi
}

# --- the verdict

@test "only DONE as the last line counts, whatever Azure says" {
  verdict() { # verdict pass|fail STATE STDOUT
    rm -f "$STUB_DIR"/n_*
    echo "$2|Succeeded" >"$STUB_DIR/states"
    printf '%b' "$3" >"$STUB_DIR/vm.stdout"
    run owner send secrets
    if [ "$1" = pass ]; then passed; else failed && says 'did NOT succeed'; fi || { echo "for $*"; return 1; }
    no_run_command_left
  }
  verdict pass Succeeded 'written\nDONE\n'
  verdict pass Succeeded 'written\nDONE\n\n  \n'
  verdict pass Succeeded 'DONE'
  verdict pass Failed 'DONE\n'
  verdict fail Succeeded ''
  verdict fail Succeeded 'DONE\nsomething else\n'
  verdict fail Succeeded 'NOT DONE\n'
  verdict fail Succeeded '| DONE\n'
  verdict fail Failed 'an error\n'
  verdict fail TimedOut 'half of it\n'
  verdict fail Canceled ''
}

@test "DONE in the error output does not count" {
  echo 'half' >"$STUB_DIR/vm.out"
  echo DONE >"$STUB_DIR/vm.err"
  run owner send secrets
  failed
  no_run_command_left
}

@test "the output of a failure is shown with the values masked, in any case" {
  write_account
  printf '%s\n' "out $PW" "out ${EMAIL,,}" "both $NAME <$EMAIL>" >"$STUB_DIR/vm.out"
  printf '%s\n' "err $PW" "err ${NAME^^}" $'\e[31mred' >"$STUB_DIR/vm.err"
  echo 1 >"$STUB_DIR/vm.rc"
  run owner send superuser "$F"
  failed
  says 'out ***'
  says 'err ***'
  says 'both *** <***>'
  no_value_shown
  silent_on $'\e'
  no_run_command_left
  nothing_left
}

@test "a value that Azure cut in the middle is not shown" {
  write_account
  local padding rest=${PW:5}
  padding=$(printf 'x%.0s' {1..99})
  long() { # long LAST-LINE: 4096 bytes that start inside the password
    { printf '%s\n' "$rest"; yes "$padding" | head -n 60; } | head -c $((4096 - ${#1} - 1))
    printf '%s\n' "$1"
  }
  long $'\nDONE' >"$STUB_DIR/vm.stdout"
  long $'\nthe end' >"$STUB_DIR/vm.err"
  run owner send superuser "$F"
  passed
  silent_on "$rest"
  says 'the end'
  says 'the start may be missing'
  # Short output is whole: nothing is dropped.
  printf 'first\nDONE\n' >"$STUB_DIR/vm.stdout"
  run owner send superuser "$F"
  passed
  says first
}

@test "a success without output is read again before the verdict" {
  echo 2 >"$STUB_DIR/late_output"
  run owner send secrets
  passed
  no_run_command_left
  : >"$STUB_DIR/vm.stdout"
  run owner send secrets
  failed
  no_run_command_left
}

@test "DONE with another state than Succeeded gives one warning" {
  echo 'Failed|Succeeded' >"$STUB_DIR/states"
  run owner send secrets
  passed
  [ "$(grep -c 'Azure calls this run Failed' <<<"$output")" -eq 1 ]
  rm "$STUB_DIR/states"
  run owner send secrets
  passed
  silent_on 'Azure calls this run'
}

# --- waiting

@test "it waits while the script is pending or running, and deletes only after" {
  printf '%s\n' 'none|Creating' 'Unknown|Creating' 'Pending|Creating' 'Running|Succeeded' 'Succeeded|Succeeded' >"$STUB_DIR/states"
  run owner send secrets
  passed
  [ "$(cat "$STUB_DIR/n_look")" -eq 5 ]
  [ "$(deletes)" -eq 1 ]
  gone "$STUB_DIR/wrong"
}

@test "after the time limit it says how to look, and leaves the run command" {
  echo 'Running|Succeeded' >"$STUB_DIR/states"
  export OKAT_POLL_LIMIT=0
  run owner send secrets
  failed
  says 'may still be running'
  says 'az vm run-command show'
  says '--query instanceView.executionState --output tsv'
  says 'It has ended when this prints Succeeded, Failed, TimedOut or Canceled'
  silent_on Pending
  says 'az vm run-command delete'
  says '--subscription "$OKAT_SUBSCRIPTION"'
  silent_on "$TEST_SUBSCRIPTION"
  [ "$(deletes)" -eq 0 ]
  run_command_left
  nothing_left
}

@test "a run that ends just after the time limit: its output is shown, masked, and then it is deleted" {
  write_account
  printf '%s\n' 'Running|Succeeded' 'Succeeded|Succeeded' >"$STUB_DIR/states"
  export OKAT_POLL_LIMIT=0
  printf '%s\n' "the account of $EMAIL" DONE >"$STUB_DIR/vm.out"
  run owner send superuser "$F"
  failed
  says 'the account of ***'
  says 'did succeed after all'
  says 'Next: sign in with the e-mail address and password'
  no_value_shown
  no_run_command_left
  rm "$STUB_DIR"/n_*
  echo 'something is wrong' >"$STUB_DIR/vm.out"
  run owner send superuser "$F"
  failed
  says 'something is wrong'
  says 'did NOT succeed'
  silent_on 'after all'
  silent_on 'Next:'
  no_run_command_left
}

@test "each step that ends just after the time limit names the next step" {
  export OKAT_POLL_LIMIT=0
  late() { # late TEXT ARGS...: that step, and what it has to say
    local text=$1
    shift
    rm -f "$STUB_DIR"/n_*
    printf '%s\n' 'Running|Succeeded' 'Succeeded|Succeeded' >"$STUB_DIR/states"
    run owner "$@"
    failed || return 1
    says 'did succeed after all' || return 1
    says "$text" || return 1
  }
  late 'owner.sh release' send secrets
  late 'when they may go on:' hold 'an upgrade'
  late 'owner.sh generate <file>' release
}

@test "a run command that Azure could not start is a failure, and is deleted" {
  echo 'none|Failed' >"$STUB_DIR/states"
  : >"$STUB_DIR/vm.stdout"
  run owner send secrets
  failed
  no_run_command_left
}

@test "a look that fails once does not matter; five in a row do" {
  echo 'ERROR: Connection reset' >"$STUB_DIR/fail_look_1"
  run owner send secrets
  passed
  rm "$STUB_DIR"/n_*
  mv "$STUB_DIR/fail_look_1" "$STUB_DIR/fail_look"
  run owner send secrets
  failed
  says 'the result is not known'
  says 'may still be running'
  run_command_left
}

@test "output that cannot be read is a failure, and the run command is deleted" {
  echo 'ERROR: Connection reset' >"$STUB_DIR/fail_result"
  run owner send secrets
  failed
  says 'could not be read'
  says 'safely repeat'
  no_run_command_left
}

@test "a create that fails: deleted when it is there, nothing to delete when it is not" {
  write_account
  printf '%s\n' "ERROR: it went wrong for $EMAIL in $TEST_SUBSCRIPTION with $PW" >"$STUB_DIR/fail_create"
  run owner send superuser "$F"
  failed
  says 'did not accept'
  no_value_shown
  silent_on "$TEST_SUBSCRIPTION"
  no_run_command_left
  touch "$STUB_DIR/lost_create"
  run owner send superuser "$F"
  failed
  says 'Azure does not know this run'
  silent_on 'may still be running'
  no_run_command_left
  nothing_left
}

@test "one answer that the run is not there is not believed" {
  echo INT >"$STUB_DIR/signal_create"
  echo 'ERROR: (ResourceNotFound) it was not found.' | tee "$STUB_DIR/fail_look_1" >"$STUB_DIR/fail_look_2"
  run owner send secrets
  [ "$status" -eq 130 ]
  silent_on 'does not know this run'
  no_run_command_left
}

@test "a delete that fails is told, does not hide the result, and is the last line" {
  write_account
  echo 'ERROR: Conflict' >"$STUB_DIR/fail_delete"
  run owner send secrets
  passed
  says 'could not remove'
  says 'Done:'
  silent_on "$TEST_SUBSCRIPTION"
  silent_on 'your password'
  [[ ${lines[-1]} == *'az vm run-command delete --yes --subscription "$OKAT_SUBSCRIPTION" --resource-group rg-openkat --vm-name vm-openkat --name openkat-secrets-'* ]]

  run owner send superuser "$F"
  passed
  says 'Done:'
  [[ ${lines[-1]} == *'your password stays stored'*'az vm run-command delete --yes'*'--name openkat-superuser-'* ]]
  echo 'no' >"$STUB_DIR/vm.out"
  run owner send superuser "$F"
  failed
  [[ ${lines[-1]} == *'your password stays stored'* ]]
}

@test "interrupted after the script has ended: the run command is deleted" {
  local signal
  for signal in INT TERM HUP; do
    echo "$signal" >"$STUB_DIR/signal_look"
    run owner send secrets
    [ "$status" -gt 128 ]
    says interrupted
    says DONE
    says 'did succeed after all'
    no_run_command_left
    nothing_left
  done
}

@test "interrupted while the script runs: the run command stays, and it says how to look" {
  echo 'Running|Succeeded' >"$STUB_DIR/states"
  echo INT >"$STUB_DIR/signal_look"
  run owner send secrets
  [ "$status" -eq 130 ]
  says 'may still be running'
  [ "$(deletes)" -eq 0 ]
  run_command_left
  nothing_left
}

@test "interrupted during the create or the delete: nothing is left" {
  echo INT >"$STUB_DIR/signal_create"
  run owner send secrets
  [ "$status" -eq 130 ]
  no_run_command_left
  echo INT >"$STUB_DIR/signal_delete"
  run owner send secrets
  [ "$status" -eq 130 ]
  no_run_command_left
  nothing_left
}

# --- hold and release

@test "hold without a reason is refused before any az call" {
  local reason
  for reason in '' ' ' $'\t' $'two\nlines' "$(printf 'x%.0s' {1..201})"; do
    run owner hold "$reason"
    failed
  done
  run owner hold $'Zo\xeb'
  failed
  says 'UTF-8'
  run owner hold
  failed
  says 'say why'
  no_az
}

@test "hold sends the action and the reason as it is written" {
  local reason='@home: $(date) `x` = "a" & '\''b'\'' *'
  run owner hold "$reason"
  passed
  [ "$(cat "$STUB_DIR/ran.env")" = "$(printf '%s\n' HOLD_ACTION=hold "HOLD_REASON=$reason")" ]
  says 'owner.sh release'
}

@test "release sends only the action, and HOLD_FORCE only with --force" {
  run owner release
  passed
  [ "$(cat "$STUB_DIR/ran.env")" = HOLD_ACTION=release ]
  silent_on --force
  run owner release --force
  passed
  [ "$(cat "$STUB_DIR/ran.env")" = "$(printf '%s\n' HOLD_ACTION=release HOLD_FORCE=yes)" ]
}

@test "with the real hold.sh: hold, a refused release that explains --force, and a forced one" {
  local real="$BATS_TEST_TMPDIR/real" prefix="$BATS_TEST_TMPDIR/prefix"
  cp -R "$ORIGIN" "$BATS_TEST_TMPDIR/origin.git"
  ORIGIN="$BATS_TEST_TMPDIR/origin.git"
  git clone -q --branch main "$ORIGIN" "$real"
  cp "$BATS_TEST_DIRNAME"/../vm/*.sh "$real/deployment/openkat/vm/"
  commit "$real" main
  mkdir -p "$prefix/opt/openkat"
  printf '%s\n' "OKAT_PREFIX=$prefix" "OKAT_USER=$(id -un)" >"$STUB_DIR/vm.env"

  run owner hold 'an upgrade by hand'
  passed
  [ "$(cat "$prefix/opt/openkat/hold")" = 'an upgrade by hand' ]

  echo '{"migration_risk": {"release": "abc"}}' >"$prefix/opt/openkat/state.json"
  run owner release
  failed
  says 'owner.sh release --force'
  says 'an upgrade by hand'
  [ -e "$prefix/opt/openkat/hold" ]
  no_run_command_left

  run owner release --force
  passed
  gone "$prefix/opt/openkat/hold"
}

@test "another failure of release does not mention --force" {
  echo 'hold: /opt/openkat is missing' >"$STUB_DIR/vm.err"
  : >"$STUB_DIR/vm.out"
  run owner release
  failed
  silent_on --force
}

# --- check

ago() { date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ; }
write_status() { # write_status [JQ-FILTER]: a healthy status, changed by the filter
  jq -n --arg at "$(ago '1 minute ago')" --arg night "$(ago '5 hours ago')" '{
    checked_at: $at, state: "running", hold_reason: null,
    target: {commit: "c", release: "r"}, running: {release: "r"}, previous: null,
    last_attempt: null, last_backup: null,
    last_nightly: {at: $night, result: "complete", error: null},
    reconciler: {commit: "c", matches_repo: true}, warning: null}' |
    jq "${1:-.}" >"$STUB_DIR/status.json"
}
one_failure() { # one_failure LABEL TEXT
  run owner check
  failed || return 1
  [ "$(grep -c '^FAILED' <<<"$output")" -eq 1 ] || { echo "$output"; return 1; }
  grep -E '^FAILED' <<<"$output" | grep -qF "$1" || { echo "$output"; return 1; }
  says "$2" || return 1
}

@test "check passes on a healthy site, without a subscription or az" {
  write_status
  unset OKAT_SUBSCRIPTION
  run owner check
  passed
  silent_on FAILED
  [ "$(grep -c '^ok' <<<"$output")" -eq 7 ]
  says 'Done: every part is ok.'
  no_az
  nothing_left
}

@test "check says that it cannot show that others are kept out, also when a part failed" {
  write_status
  run owner check
  says 'cannot show that others are kept out'
  says 'curl -m 10 https://openkat.open-regels.nl/'
  echo 502 >"$STUB_DIR/code_login"
  run owner check
  says 'cannot show that others are kept out'
}

@test "check fails on each part of the status by itself" {
  write_status '.state = "held" | .hold_reason = "waiting for secrets"'
  one_failure state 'on hold: waiting for secrets'
  says 'owner.sh release'
  write_status '.state = "broken"'
  one_failure state broken
  write_status '.reconciler.matches_repo = false'
  one_failure reconciler 'install it again'
  write_status '.reconciler.matches_repo = null'
  one_failure reconciler 'install it again'
  write_status '.reconciler |= (.matches_repo = false | .differs = ["backup.sh", "openkat-backup.timer"])'
  one_failure reconciler '(backup.sh, openkat-backup.timer): install it again'
  write_status '.warning = "the disk is nearly full"'
  one_failure warnings 'the disk is nearly full'
  write_status '.last_nightly |= (.result = "failed" | .error = "it was cut off")'
  one_failure 'nightly back-up' 'it was cut off'
  write_status '.last_nightly.error = "rocky did not come back"'
  one_failure 'nightly back-up' 'rocky did not come back'
}

@test "check gives each state its own hint" {
  local state
  hint() { # hint STATE TEXT
    write_status ".state = \"$1\""
    one_failure state "$2"
  }
  hint waiting 'Normal for a while during a deployment'
  silent_on 'needs attention now'
  for state in broken failed; do
    hint "$state" 'needs attention now'
    says 'warnings line'
    says README
    silent_on 'Normal for a while'
  done
  # The warnings line can be empty: then this is all there is.
  write_status '.state = "failed" | .last_attempt = {release: "r", result: "restored", at: "2026-01-02T03:04:05Z", error: "x"}'
  one_failure state 'needs attention now'
  says 'The last attempt: restored, 2026-01-02T03:04:05Z'
  hint failed 'needs attention now'
  silent_on 'The last attempt:'
  hint broken 'OpenKAT is down, or'
  hint held 'Nothing is deployed'
  says 'may be stopped'
  silent_on 'Normal for a while'
  hint sleeping 'unknown to this script: sleeping'
  silent_on 'Normal for a while'
  write_status 'del(.state)'
  one_failure state 'does not say'
}

@test "the states with a hint are the ones that the reconciler uses" {
  local state
  sed -E 's/(^| )#.*//' "$BATS_TEST_DIRNAME/../reconciler/reconcile.sh" |
    grep -oE '(finish |state=|\.state = ")[a-z]+' | sed -E 's/.*[ ="]//' | sort -u >"$BATS_TEST_TMPDIR/states"
  [ "$(tr '\n' ' ' <"$BATS_TEST_TMPDIR/states")" = 'broken failed held running waiting ' ]
  while read -r state; do
    write_status ".state = \"$state\""
    run owner check
    silent_on 'unknown to this script' || { echo "$state"; return 1; }
  done <"$BATS_TEST_TMPDIR/states"
}

@test "check fails on an old status, and says that an upgrade takes long" {
  write_status ".checked_at = \"$(ago '11 minutes ago')\""
  one_failure 'last look' '11 minutes ago'
  says 'During an upgrade this is normal'
  write_status ".checked_at = \"$(ago '9 minutes ago')\""
  run owner check
  passed
  write_status ".checked_at = \"$(ago '20 minutes')\""
  one_failure 'last look' 'in the future'
  write_status 'del(.checked_at)'
  one_failure 'last look' 'does not say when'
}

@test "check passes before the first nightly back-up" {
  write_status '.last_nightly = null'
  run owner check
  passed
  says 'none yet'
}

@test "check fails on a status that cannot be read" {
  local body
  for body in '' 'not json' '[]' '"text"' '{"last_nightly": "x"}' '{} {}'; do
    printf '%s' "$body" >"$STUB_DIR/status.json"
    one_failure 'status page' 'not with a status that can be read' || { echo "for $body"; return 1; }
  done
}

@test "check fails on another answer for the status, the sign-in page and port 80" {
  write_status
  echo 404 >"$STUB_DIR/code_status"
  one_failure 'status page' 'answered 404'
  rm "$STUB_DIR/code_status"
  echo 502 >"$STUB_DIR/code_login"
  one_failure 'sign-in page' 'starting, or down'
  rm "$STUB_DIR/code_login"
  echo 200 >"$STUB_DIR/code_80"
  one_failure 'port 80' 'expected 404'
}

@test "check explains why there is no connection" {
  write_status
  why() { # why CURL-EXIT TEXT
    echo "$1" | tee "$STUB_DIR/dead_status" >"$STUB_DIR/dead_login"
    run owner check
    failed && says "$2"
  }
  why 28 'allow-my-ip.sh'
  why 6 'DNS record'
  why 60 'certificate'
  echo 7 >"$STUB_DIR/dead_80"
  run owner check
  failed
  says '3 part(s) failed'
}

@test "check shows nothing of the status that a terminal would obey" {
  write_status '.state = "held" | .hold_reason = "a\u001b[31m\nDone: every part is ok."'
  run owner check
  failed
  silent_on $'\e'
  absent -x 'Done: every part is ok.' <<<"$output"
}
