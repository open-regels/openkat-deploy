#!/usr/bin/env bash
# owner.sh: the owner's steps for OpenKAT, run on their own laptop. The commands
# are in usage() below. Adapted from Operaton ACC's owner.sh. Design:
# docs/superpowers/specs/2026-11-29-openkat-vm-design.md, 6.4.
#
# Needs Linux (also WSL, with <file> in the Linux file system), bash 4 or later,
# curl, jq and `az`, signed in. Not Git Bash or macOS: <file> has to be closed to
# others, and Windows ignores its mode. It asks nothing.
# Env: OKAT_SUBSCRIPTION, the name or id of the Azure subscription, for every
# command but `generate` and `check`. OKAT_POLL_WAIT (5 seconds) and
# OKAT_POLL_LIMIT (900) say how often and how long it looks for a result.
#
# <file> holds NAME=value lines. It is read as data, never run.
#
# How a step runs on the VM: a managed run command gets a small wrapper script,
# which clones branch main of the public repository and runs
# deployment/openkat/vm/<script>.sh from it. So what runs there is what has been
# merged. The values go along as protected parameters, which are environment
# variables on the VM; the wrapper keeps them from every process but the script.
#
# No value from <file> is printed (messages of az and output of the VM are masked)
# or is an argument of a process: az reads each one from a file in a private
# temporary directory. In az, `NAME=@<file>` becomes the content of the file,
# without line ends at its end. A file that it cannot read is no error: the VM
# would get the text "@<file>". A file that is not UTF-8 is misread. Hence the
# checks here. Azure leaves out a parameter that is empty.
#
# Azure can call a run a success when the script failed, and keeps the last 4 KB
# of its output. So only DONE as the last line of a run that has ended counts.
#
# `release --force` sends HOLD_FORCE=yes, see vm/hold.sh. It is explained to the
# owner only after the VM has refused a release.
{ set +x; } 2>/dev/null
set -euo pipefail
set +a
LC_ALL=C
umask 077
unset CDPATH
# The names used below for something that is not to be shown: a variable that the
# caller exported stays exported, also as a local one, and each program would get it.
unset VALUE masks password value line name names text trimmed old new sorted reason last file parameters

VM=vm-openkat
VM_GROUP=rg-openkat
REPO=https://github.com/open-regels/openkat-deploy.git
SITE_HOST=openkat.open-regels.nl

# Longer than vm/superuser.sh can take: a clone, 60 seconds for the lock and 130
# for the command. The VM stops the script after it.
VM_TIMEOUT=600
poll_wait=${OKAT_POLL_WAIT:-5}
poll_limit=${OKAT_POLL_LIMIT:-900}
PASSWORD_LENGTH=32

me=$(printf %q "$0")
tmp=         # the private temporary directory
partial=     # a password file that is not whole yet
run=         # the managed run command to delete
run_ended=no # yes: its script does not run any more
run_shown=no # yes: its output has been shown
last=        # the last line of that output
left=        # a run command that could not be deleted
state=       # what Azure says of it: the script,
provision=   # and the run command itself
after=:      # says what comes after this step, once its script has succeeded
declare -A VALUE=()
masks=() # what is never shown, the longest first

say() { printf '%s\n' "$*"; }
warn() { printf 'owner: %s\n' "$*" >&2; }
die() {
  warn "$*"
  exit 1
}

usage() {
  printf '%s\n' \
    "owner.sh: your steps for OpenKAT, from your own laptop." \
    "" \
    "  owner.sh generate <file>        make a new file with a random password for your" \
    "                                  OpenKAT account; you add your e-mail address and name" \
    "  owner.sh send secrets           make OpenKAT's internal passwords, on the VM itself" \
    "  owner.sh send superuser <file>  create your OpenKAT account, with that file" \
    "  owner.sh hold \"<reason>\"        pause deployments; OpenKAT itself keeps running" \
    "  owner.sh release                let deployments go on" \
    "  owner.sh check                  look from here whether OpenKAT is well" \
    "" \
    "The first time, in this order: send secrets, release, generate, send superuser, and" \
    "check once the site has its address (DNS)." \
    "" \
    "send, hold and release need two things first:" \
    "  az login" \
    "  export OKAT_SUBSCRIPTION=\"<name or id of the Azure subscription>\""
}
wrong_usage() {
  if [ $# -gt 0 ]; then warn "$*"; fi
  usage >&2
  exit 2
}

cleanup() {
  local status=$?
  trap - EXIT
  trap '' HUP INT TERM # a second Ctrl-C must not stop the clean-up
  set +e
  if ! remove_run && [ "$status" -eq 0 ]; then status=1; fi
  if [ -n "$partial" ]; then rm -f -- "$partial"; fi
  if [ -n "$tmp" ]; then rm -rf -- "$tmp"; fi
  # The very last line, so that it is not missed.
  if [ -n "$left" ]; then
    case $left in
      openkat-superuser-*) set -- "your password stays stored with the run command $left in Azure until you remove that" ;;
      *) set -- "the run command $left is still in Azure" ;;
    esac
    warn "STILL TO DO: $1. Remove it with: az vm run-command delete --yes --subscription \"\$OKAT_SUBSCRIPTION\" --resource-group $VM_GROUP --vm-name $VM --name $left"
  fi
  exit "$status"
}
trap cleanup EXIT
interrupted() {
  warn "interrupted."
  exit "$1"
}
trap 'interrupted 129' HUP
trap 'interrupted 130' INT
trap 'interrupted 143' TERM

need() { command -v "$1" >/dev/null || die "$1 is not installed on this computer. Install it and try again. Nothing changed."; }
make_tmp() { tmp=$(mktemp -d) || die "cannot make a temporary directory. Nothing changed."; }

# --- masking

add_mask() { # add_mask TEXT: keeps masks sorted, so no value hides in part
  local new=$1 old sorted=()
  [ -n "$new" ] || return 0
  for old in ${masks[@]+"${masks[@]}"}; do
    if [ -n "$new" ] && [ "${#new}" -gt "${#old}" ]; then
      sorted+=("$new")
      new=
    fi
    sorted+=("$old")
  done
  if [ -n "$new" ]; then sorted+=("$new"); fi
  masks=("${sorted[@]}")
}

# mask: stdin to stdout, without control characters. The values become ***, in
# capitals or not, and so does whatever looks like an e-mail address or an Azure
# id: az names the account and the subscription in its messages.
mask() {
  local text value
  text=$(tr -d '\000-\010\013-\037\177')
  local LC_ALL=C.UTF-8 # else the capitals of letters such as é are not known
  shopt -s nocasematch
  for value in ${masks[@]+"${masks[@]}"}; do text=${text//"$value"/***}; done
  shopt -u nocasematch
  printf '%s\n' "$text" | sed -E \
    -e 's/[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}/***/g' \
    -e "s/[^][:space:]\"'<>(),;=[]+@[^][:space:]\"'<>(),;=[]+/***/g"
}

# whole_lines FILE: its lines. Azure cuts off the start of a long output, maybe in
# the middle of a value, and half a value is not masked: then not the first line.
whole_lines() {
  if [ "$(stat -c %s -- "$1")" -ge 3500 ]; then
    printf '%s\n' "(the start may be missing: Azure keeps the last part only)"
    sed 1d "$1"
  else
    cat "$1"
  fi
}

# --- the password file

is_utf8() { iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; } # stdin; az misreads other encodings

resolve_file() { # resolve_file PATH: sets $file, absolute and without symlinks in its directory
  local path=$1 dir
  if [ -L "$path" ] && [ -e "$path" ]; then path=$(readlink -f -- "$path"); fi
  case $path in
    '' | */ | . | .. | */. | */..) die "not a file name: '$1'" ;;
    /*) dir=${path%/*}/ ;;
    */*) dir=./${path%/*}/ ;;
    *) dir=./ ;;
  esac
  dir=$(cd -P -- "$dir" 2>/dev/null && pwd -P) || die "there is no directory $dir"
  file=${dir%/}/${path##*/}
}

refuse_git_tree() {
  local dir=${file%/*}
  while :; do
    # In a worktree .git is a file.
    if [ -e "$dir/.git" ] || [ -L "$dir/.git" ]; then
      die "$file is inside a git repository ($dir). A password does not belong there: use a place outside it, such as your home directory. Nothing changed."
    fi
    [ -n "$dir" ] || break
    dir=${dir%/*}
  done
}

open_to_others() { # open_to_others FILE: true when its group or others have any access
  local mode
  mode=$(stat -c %a -- "$1") || return 0
  [ $((8#$mode & 8#77)) -ne 0 ]
}

random_password() {
  local value
  # tr drops the other bytes, so every character is as likely as the next.
  value=$(head -c 2048 /dev/urandom | tr -dc 'A-Za-z0-9' | cut -c "1-$PASSWORD_LENGTH") || return 1
  [ "${#value}" -eq "$PASSWORD_LENGTH" ] || return 1
  printf '%s' "$value"
}

generate() {
  local password
  [ ! -L "$1" ] || die "$1 exists already: nothing changed. Choose another name."
  resolve_file "$1"
  [ ! -e "$file" ] || die "$file exists already: nothing changed. Choose another name."
  refuse_git_tree
  password=$(random_password) || die "no random characters from /dev/urandom. Nothing changed."
  # noclobber: never over a file that appeared in the meantime.
  (set -C && : >"$file") 2>/dev/null || die "cannot make $file. Nothing changed."
  partial=$file
  ! open_to_others "$file" ||
    die "this disk cannot keep $file closed to others. Choose a place in your home directory. Nothing changed."
  printf '%s\n' \
    "# Your OpenKAT account, for: owner.sh send superuser <this file>" \
    "# Fill in your e-mail address and your name behind the = signs, without quotes." \
    "# Leave the password as it is." \
    "SUPERUSER_EMAIL=" \
    "SUPERUSER_NAME=" \
    "SUPERUSER_PASSWORD=$password" >"$file" || die "cannot write $file. Nothing changed."
  partial=
  say "Made $file, with a new password. Only you can read it."
  say "Next:"
  say "  1. Open it in a text editor, fill in your e-mail address and your name, and save it."
  say "  2. $me send superuser $(printf %q "$file")"
}

trim() { # trim TEXT: sets $trimmed
  trimmed=${1#"${1%%[![:space:]]*}"}
  trimmed=${trimmed%"${trimmed##*[![:space:]]}"}
}

# No message here shows a line of the file: it may be the password.
load_account() {
  local line name value n=0 trimmed
  [ -e "$file" ] || die "there is no file $file. Make one with: $me generate $(printf %q "$file")"
  [ -f "$file" ] || die "$file is not a file"
  refuse_git_tree
  if [ ! -O "$file" ] || open_to_others "$file"; then
    die "others can read or change $file. Close it with: chmod 600 $(printf %q "$file")   and try again. (If it is not yours, make a new one with: $me generate <file>)"
  fi
  [ -r "$file" ] || die "cannot read $file"
  is_utf8 <"$file" ||
    die "$file holds characters in another encoding than UTF-8. Save it as UTF-8 in your text editor"
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line=${line%$'\r'}
    if [ "$n" -eq 1 ]; then line=${line#$'\xef\xbb\xbf'}; fi
    trim "$line"
    case $trimmed in '' | '#'*) continue ;; esac
    trim "${line%%=*}"
    name=$trimmed
    case $line in *=*) ;; *) name= ;; esac
    case $name in
      SUPERUSER_EMAIL | SUPERUSER_NAME | SUPERUSER_PASSWORD) ;;
      *) die "line $n of $file is not one of SUPERUSER_EMAIL=, SUPERUSER_NAME= and SUPERUSER_PASSWORD=" ;;
    esac
    [ -z "${VALUE[$name]+set}" ] || die "$name is in $file twice"
    trim "${line#*=}"
    value=$trimmed
    add_mask "$value"
    VALUE[$name]=$value
  done <"$file"

  for name in SUPERUSER_EMAIL SUPERUSER_NAME SUPERUSER_PASSWORD; do
    value=${VALUE[$name]-}
    [ -n "$value" ] || die "$name is still empty in $file. Fill it in behind the = sign, save the file and try again"
    case $value in
      -*) die "$name starts with - in $file" ;;
      *[[:cntrl:]]*) die "$name holds a tab or another control character in $file" ;;
      \"*\" | \'*\') die "$name is between quotes in $file: leave them out" ;;
    esac
  done
  case ${VALUE[SUPERUSER_EMAIL]} in
    *[[:space:]]* | *@*@* | @* | *@) die "SUPERUSER_EMAIL in $file is not an e-mail address" ;;
    *@*) ;;
    *) die "SUPERUSER_EMAIL in $file is not an e-mail address" ;;
  esac
  case ${VALUE[SUPERUSER_PASSWORD]} in
    *[!!-~]*) die "SUPERUSER_PASSWORD in $file holds a space or an unusual character: use the password that generate made" ;;
  esac
  [ "${#VALUE[SUPERUSER_PASSWORD]}" -ge 24 ] ||
    die "SUPERUSER_PASSWORD in $file is shorter than 24 characters: use the password that generate made"
}

# --- az

# az_run OUT ARGS...: az for this subscription and resource group, its output in
# OUT and its messages in $tmp/az.err. az keeps no log of it.
az_run() {
  local out=$1
  shift
  LC_ALL=C.UTF-8 AZURE_LOGGING_ENABLE_LOG_FILE=no AZURE_CORE_COLLECT_TELEMETRY=no \
    AZURE_CORE_ONLY_SHOW_ERRORS=yes AZURE_CORE_NO_COLOR=yes \
    az "$@" --subscription "$OKAT_SUBSCRIPTION" --resource-group "$VM_GROUP" \
    >"$out" 2>"$tmp/az.err" </dev/null
}
az_said() { grep -qiE -- "$1" "$tmp/az.err"; }
show_az_message() {
  warn "the message of az:"
  mask <"$tmp/az.err" >&2
}

# The VM, before anything is made: sets $location.
find_vm() {
  local power
  case ${OKAT_SUBSCRIPTION:-} in
    *[![:space:]]*) ;;
    *) die "first say which Azure subscription to use (\`az account list --output table\` shows their names):
  export OKAT_SUBSCRIPTION=\"<name or id>\"" ;;
  esac
  case $OKAT_SUBSCRIPTION in
    [-@]* | *[[:cntrl:]]*) die "OKAT_SUBSCRIPTION is not the name or id of a subscription. Nothing changed." ;;
  esac
  add_mask "$OKAT_SUBSCRIPTION"
  need az
  make_tmp
  if ! az_run "$tmp/vm" vm get-instance-view --name "$VM" --output tsv --query \
    "join('|', [location, instanceView.statuses[?starts_with(code, 'PowerState/')].code | [0] || 'unknown'])"; then
    if az_said 'az login|AADSTS'; then
      die "you are not signed in to Azure, or no longer. Run: az login   and try again. Nothing changed."
    elif az_said "^(ERROR: )?Subscription .* not found|doesn't exist in cloud|SubscriptionNotFound|InvalidSubscriptionId|Multiple subscriptions"; then
      die "your Azure account does not know the subscription in OKAT_SUBSCRIPTION. \`az account list --output table\` shows the ones it has. Nothing changed."
    elif az_said 'ResourceGroupNotFound|ResourceNotFound|was not found'; then
      die "there is no VM $VM (resource group $VM_GROUP) in this subscription. Is OKAT_SUBSCRIPTION the right one? Nothing changed."
    fi
    show_az_message
    die "could not look at the VM $VM. Nothing changed."
  fi
  location=$(<"$tmp/vm")
  power=${location#*|}
  location=${location%%|*}
  [ -n "$location" ] || die "az gave no location for the VM $VM. Nothing changed."
  [ "$power" = PowerState/running ] ||
    die "the VM $VM is not running (Azure says: ${power#PowerState/}). Nothing changed. Start it and try again:
  az vm start --subscription \"\$OKAT_SUBSCRIPTION\" --resource-group $VM_GROUP --name $VM"
}

# --- the managed run command

# look: sets $state and $provision. Returns 3 when Azure has no such run command,
# 1 when it could not look.
look() {
  if az_run "$tmp/state" vm run-command show --vm-name "$VM" --name "$run" --instance-view --output tsv \
    --query "join('|', [instanceView.executionState || 'none', provisioningState || 'none'])"; then
    state=$(<"$tmp/state")
    provision=${state#*|}
    state=${state%%|*}
    return 0
  fi
  if az_said 'NotFound|was not found'; then return 3; fi
  return 1
}

ended() {
  case $state in
    Succeeded | Failed | TimedOut | Canceled) return 0 ;;
    Running) return 1 ;;
  esac
  # It never started on the VM, and will not any more.
  case $provision in Failed | Canceled) return 0 ;; esac
  return 1
}

explain_left() {
  warn "the script may still be running on the VM, so its run command $run stays there."
  case $run in
    openkat-superuser-*) warn "Your password stays stored with it in Azure until you remove it." ;;
  esac
  warn "Look at it with:"
  printf '%s\n' \
    "  az vm run-command show --instance-view \\" \
    "    --query instanceView.executionState --output tsv \\" \
    "    --subscription \"\$OKAT_SUBSCRIPTION\" --resource-group $VM_GROUP \\" \
    "    --vm-name $VM --name $run" >&2
  warn "It has ended when this prints Succeeded, Failed, TimedOut or Canceled. Anything else, or"
  warn "nothing, means that it has not: wait and look again. ONLY when it has ended, remove it"
  warn "with the next command. Earlier, that would stop the script halfway."
  printf '%s\n' \
    "  az vm run-command delete --yes \\" \
    "    --subscription \"\$OKAT_SUBSCRIPTION\" --resource-group $VM_GROUP \\" \
    "    --vm-name $VM --name $run" >&2
}

# Deletes the run command, but only when its script has ended: deleting it earlier
# would stop the script halfway. Runs on every way out. $run is cleared at the
# end, so when this is interrupted the exit trap does it again.
remove_run() {
  local rc try
  [ -n "$run" ] || return 0
  if [ "$run_ended" != yes ]; then
    # Azure may not know it yet when it was only just made.
    for try in 1 2 3; do
      rc=0
      look || rc=$?
      if [ "$rc" -ne 3 ] || [ "$try" -eq 3 ]; then break; fi
      sleep "$poll_wait"
    done
    if [ "$rc" -eq 3 ]; then
      warn "Azure does not know this run ($run), so there is nothing to remove. You can safely repeat the command."
      run=
      return 0
    fi
    if [ "$rc" -ne 0 ] || ! ended; then
      explain_left
      run=
      return 1
    fi
    run_ended=yes
  fi
  if [ "$run_shown" != yes ]; then
    warn "the script on the VM has ended in the meantime:"
    if ! show_output; then
      warn "its output could not be read, so the result is not known. You can safely repeat the command."
    elif [ "$last" = DONE ]; then
      warn "it did succeed after all: you need not repeat the command."
      "$after" >&2
    else
      warn "it did NOT succeed on the VM (Azure says: $state). The lines above say why."
    fi
  fi
  if az_run "$tmp/deleted" vm run-command delete --vm-name "$VM" --name "$run" --yes --output none ||
    az_said 'NotFound|was not found'; then
    run=
    return 0
  fi
  show_az_message
  warn "could not remove the run command $run: see the last line."
  left=$run
  run=
  return 1
}

# write_wrapper FILE SCRIPT NAME...: what the VM runs. It takes the values out of
# the environment before it starts anything, and gives them to the script only.
write_wrapper() {
  local out=$1 script=$2 name give=
  shift 2
  {
    printf '%s\n' '#!/bin/bash' \
      "# Sent by deployment/openkat/owner.sh: runs vm/$script.sh from branch main."
    for name in "$@"; do
      printf '%s\n' "unset v_$name" "v_$name=\${$name:-}" "unset $name"
      give+="$name=\$v_$name "
    done
    # shellcheck disable=SC2016 # expanded on the VM
    printf '%s\n' \
      'umask 077' \
      'dir=' \
      'trap '\''[ -z "$dir" ] || rm -rf "$dir"'\'' EXIT' \
      'trap '\''exit 1'\'' HUP INT TERM' \
      'dir=$(mktemp -d) || exit 1' \
      "GIT_TERMINAL_PROMPT=0 git clone --quiet --depth 1 --single-branch --branch main $REPO \"\$dir/repo\" || {" \
      '  echo "could not fetch the scripts from GitHub: nothing changed" >&2' \
      '  exit 1' \
      '}' \
      'commit=$(git -C "$dir/repo" rev-parse HEAD) || exit 1' \
      "echo \"running vm/$script.sh of commit \$commit\"" \
      "${give}sh \"\$dir/repo/deployment/openkat/vm/$script.sh\"" \
      'exit $?'
  } >"$out"
}

# wait_for_run: until the script has ended. Returns 1 after the time limit, 2 when
# Azure does not answer.
wait_for_run() {
  local end=$((SECONDS + poll_limit)) told=$SECONDS misses=0
  while :; do
    if look; then
      misses=0
      if ended; then
        run_ended=yes
        return 0
      fi
    else
      misses=$((misses + 1))
      [ "$misses" -lt 5 ] || return 2
    fi
    [ "$SECONDS" -lt "$end" ] || return 1
    if [ $((SECONDS - told)) -ge 30 ]; then
      told=$SECONDS
      say "  still busy"
    fi
    sleep "$poll_wait"
  done
}

read_result() { # read_result OUT QUERY
  local try
  for try in 1 2 3; do
    if az_run "$1" vm run-command show --vm-name "$VM" --name "$run" --instance-view \
      --output tsv --query "$2"; then return 0; fi
    [ "$try" -eq 3 ] || sleep "$poll_wait"
  done
  return 1
}

# show_output: what the script printed, masked. Sets $last. Leaves the output itself
# in $tmp/stdout and $tmp/stderr. Returns 1 when it cannot be read.
show_output() {
  local try
  # A success prints at least DONE, so without output Azure is not ready yet.
  for try in 1 2 3 4; do
    read_result "$tmp/stdout" "instanceView.output || ''" || return 1
    if [ "$state" != Succeeded ] || grep -qa '[^[:space:]]' "$tmp/stdout"; then break; fi
    [ "$try" -eq 4 ] || sleep "$poll_wait"
  done
  read_result "$tmp/stderr" "instanceView.error || ''" || return 1
  say "--- output of the VM"
  whole_lines "$tmp/stdout" | mask | sed '/^[[:space:]]*$/d'
  whole_lines "$tmp/stderr" | mask | sed '/^[[:space:]]*$/d'
  say "---"
  last=$(grep -a '[^[:space:]]' "$tmp/stdout" | tail -n 1) || true
  if [ "$last" = DONE ] && [ "$state" != Succeeded ]; then
    warn "Azure calls this run $state, but the script itself reported DONE, and that is what counts."
  fi
  run_shown=yes
}

# run_on_vm SCRIPT NAME...: vm/SCRIPT.sh, with these of the VALUEs. Returns 0 when
# it printed DONE, else 1.
run_on_vm() {
  local script=$1 name rc=0 parameters=()
  shift
  find_vm
  write_wrapper "$tmp/wrapper.sh" "$script" "$@" || die "cannot write in $tmp. Nothing changed."
  mkdir "$tmp/parameters"
  for name in "$@"; do
    printf '%s' "${VALUE[$name]}" >"$tmp/parameters/$name" || die "cannot write in $tmp. Nothing changed."
    parameters+=("$name=@$tmp/parameters/$name")
  done
  if [ "${#parameters[@]}" -gt 0 ]; then parameters=(--protected-parameters "${parameters[@]}"); fi

  say "Running vm/$script.sh on the VM $VM. This takes a minute or two."
  # A name of its own, so that two runs, or one that was left, do not clash.
  name=openkat-$script-$(date -u +%Y%m%d%H%M%S)-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
  run_ended=no
  run_shown=no
  run=$name # from here on it is looked after on every way out
  az_run "$tmp/created" vm run-command create --vm-name "$VM" --name "$run" --location "$location" \
    --script "@$tmp/wrapper.sh" ${parameters[@]+"${parameters[@]}"} \
    --async-execution true --no-wait --timeout-in-seconds "$VM_TIMEOUT" --output none || rc=$?
  rm -rf -- "$tmp/parameters"
  if [ "$rc" -ne 0 ]; then
    show_az_message
    die "Azure did not accept the command."
  fi

  wait_for_run || rc=$?
  case $rc in
    0) ;;
    1) die "no result after $poll_limit seconds." ;;
    *)
      show_az_message
      die "Azure does not say how the run goes, so the result is not known."
      ;;
  esac
  if ! show_output; then
    run_shown=yes # not once more on the way out
    show_az_message
    die "vm/$script.sh has ended, but its output could not be read, so the result is not known. You can safely repeat the command."
  fi

  remove_run || warn "(this does not change the result below)"
  if [ "$last" = DONE ]; then return 0; fi
  warn "vm/$script.sh did NOT succeed on the VM (Azure says: $state). The lines above say why."
  return 1
}

# --- the steps

send_secrets() {
  after=after_secrets
  run_on_vm secrets || exit 1
  "$after"
}
after_secrets() {
  say "Done: OpenKAT's internal passwords are on the VM."
  say "Next, the first time: $me release"
}

send_superuser() {
  resolve_file "$1"
  load_account
  after=after_superuser
  run_on_vm superuser SUPERUSER_EMAIL SUPERUSER_NAME SUPERUSER_PASSWORD || exit 1
  "$after"
}
after_superuser() {
  say "Done: your OpenKAT account exists."
  say "Next: sign in with the e-mail address and password from $file, and set up"
  say "two-factor authentication. The README says how to reach the site before it has its"
  say "address (DNS). Then put the password in your password manager and delete the file."
}

hold() {
  local reason=$1
  case $reason in
    *[[:cntrl:]]*) die "write the reason on one line, without tabs. Nothing changed." ;;
    *[![:space:]]*) ;;
    *) die "say why, for whoever looks later: $me hold \"<reason>\". Nothing changed." ;;
  esac
  [ "${#reason}" -le 200 ] || die "the reason is too long: at most 200 characters. Nothing changed."
  printf '%s' "$reason" | is_utf8 ||
    die "the reason holds characters in another encoding than UTF-8. Write it without special letters. Nothing changed."
  VALUE=([HOLD_ACTION]=hold [HOLD_REASON]=$reason)
  after=after_hold
  run_on_vm hold HOLD_ACTION HOLD_REASON || exit 1
  "$after"
}
after_hold() {
  say "Done: deployments are paused. OpenKAT itself keeps running."
  say "Next, when they may go on: $me release"
}

release() { # release [--force]
  local names=(HOLD_ACTION)
  VALUE=([HOLD_ACTION]=release)
  if [ $# -gt 0 ]; then
    VALUE[HOLD_FORCE]=yes
    names+=(HOLD_FORCE)
  fi
  after=after_release
  if ! run_on_vm hold "${names[@]}"; then
    # What vm/hold.sh says when it wants HOLD_FORCE=yes.
    if [ $# -eq 0 ] && grep -qF 'HOLD_FORCE=yes removes it' "$tmp/stderr" "$tmp/stdout"; then
      warn "The VM refused, to protect your data: an upgrade may have failed halfway, or the site"
      warn "may be open to others. First follow the README (restore, then adopt). Only when that is"
      warn "done, or somebody who knows this VM says it is safe: $me release --force"
    fi
    exit 1
  fi
  "$after"
}
after_release() {
  say "Done: deployments go on. The VM looks for work every two minutes; a first start or an"
  say "upgrade takes much longer."
  say "Next, the first time: $me generate <file>. Otherwise, in a while: $me check"
}

# --- check

failures=0
part() { # part ok|FAILED LABEL TEXT
  printf '%-7s %-22s %s\n' "$1" "$2" "$3"
  if [ "$1" != ok ]; then failures=$((failures + 1)); fi
}

fetch() { # fetch URL OUT: sets $code, and $why when it is not 200
  local rc=0
  code=$(curl -q -sS -o "$2" -w '%{http_code}' --connect-timeout 10 -m 30 "$1" 2>"$tmp/curl.err" </dev/null) || rc=$?
  why="answered $code"
  if [ "$rc" -ne 0 ]; then
    code=000
    case $rc in
      6) why="the name $SITE_HOST is not known (yet): is the DNS record there?" ;;
      7 | 28)
        case $1 in
          https:*) why="no connection. The site only lets your address in: has it changed? Then run deployment/openkat/provision/allow-my-ip.sh. Else the VM or OpenKAT is down" ;;
          *) why="no connection: the VM or OpenKAT is down" ;;
        esac
        ;;
      35 | 51 | 58 | 60) why="no valid certificate (yet). After the DNS record is made, Caddy has to be restarted on the VM: see the README" ;;
      *) why="no whole answer (curl error $rc)" ;;
    esac
  elif [ "${code#50}" != "$code" ]; then
    why="answered $code: OpenKAT is starting, or down"
  fi
}

check_status() {
  local f=() state hold matches differs warning nightly nightly_at nightly_error age attempt attempt_at
  fetch "https://$SITE_HOST/deploy-status.json" "$tmp/status"
  if [ "$code" != 200 ]; then
    part FAILED "status page" "$why"
    say "        (so the state, the reconciler and the back-up are not known)"
    return 0
  fi
  # One line each, and nothing in them that a terminal would obey.
  if ! jq -r 'def text: if . == null then "" else tostring | gsub("[[:cntrl:]]"; " ") end;
      if type != "object" then error("no object") else . end
      | .state, .hold_reason, .reconciler.matches_repo, .warning, .last_nightly.result,
        .last_nightly.at, .last_nightly.error,
        (try (now - (.checked_at | fromdateiso8601) | floor) catch null),
        .last_attempt.result, .last_attempt.at,
        (try (.reconciler.differs | join(", ")) catch null)
      | text' "$tmp/status" >"$tmp/fields" 2>/dev/null; then
    part FAILED "status page" "answered, but not with a status that can be read"
    return 0
  fi
  mapfile -t f <"$tmp/fields"
  if [ "${#f[@]}" -ne 11 ]; then
    part FAILED "status page" "answered, but not with a status that can be read"
    return 0
  fi
  state=${f[0]} hold=${f[1]} matches=${f[2]} warning=${f[3]}
  nightly=${f[4]} nightly_at=${f[5]} nightly_error=${f[6]} age=${f[7]}
  attempt=${f[8]} attempt_at=${f[9]} differs=${f[10]}

  if [ -z "$age" ]; then
    part FAILED "last look by the VM" "the status does not say when it was written"
  elif [ "$age" -gt 600 ]; then
    part FAILED "last look by the VM" "$((age / 60)) minutes ago, so what follows may be out of date."
    say "        During an upgrade this is normal: it can take up to two hours. Check again later."
    say "        Without an upgrade the reconciler on the VM may have stopped: see the README."
  elif [ "$age" -lt -600 ]; then
    part FAILED "last look by the VM" "in the future: the clock of the VM or of this computer is wrong"
  else
    part ok "last look by the VM" "less than 10 minutes ago"
  fi

  case $state in
    running) part ok "state" "running" ;;
    held)
      part FAILED "state" "on hold: ${hold:-no reason given}"
      say "        Nothing is deployed while it is on hold, and OpenKAT itself may be stopped: see the"
      say "        warnings line. When the reason is solved: $me release"
      ;;
    '') part FAILED "state" "the status does not say" ;;
    waiting)
      part FAILED "state" "waiting: the VM tries again every two minutes"
      say "        Normal for a while during a deployment. If it stays, see the README."
      ;;
    failed)
      part FAILED "state" "failed${hold:+ (on hold: $hold)}"
      if [ -n "$attempt" ]; then say "        The last attempt: $attempt, $attempt_at."; fi
      say "        This needs attention now: a deployment or a repair did not work. OpenKAT may still run"
      say "        an older version, or be down. See the warnings line and the README."
      ;;
    broken)
      part FAILED "state" "broken${hold:+ (on hold: $hold)}"
      say "        This needs attention now: OpenKAT is down, or it was open to others and could not be"
      say "        stopped. See the warnings line and the README."
      ;;
    *)
      part FAILED "state" "unknown to this script: $state"
      say "        See the README."
      ;;
  esac
  if [ "$matches" = true ]; then
    part ok "reconciler" "the VM has the version of the repository"
  else
    part FAILED "reconciler" "the VM does not have the version of the repository${differs:+ ($differs)}: install it again, see the README"
  fi
  if [ -z "$warning" ]; then part ok "warnings" "none"; else part FAILED "warnings" "$warning"; fi
  if [ -n "$nightly_error" ]; then
    part FAILED "nightly back-up" "$nightly_at: ${nightly:-unknown}, $nightly_error"
  elif [ "$nightly" = complete ]; then
    part ok "nightly back-up" "complete, $nightly_at"
  elif [ -z "$nightly$nightly_at" ]; then
    part ok "nightly back-up" "none yet: the first one comes in the night after the first start"
  else
    part FAILED "nightly back-up" "$nightly_at: ${nightly:-unknown}"
  fi
}

check() {
  need curl
  need jq
  make_tmp
  say "Looking at $SITE_HOST from this computer. This changes nothing."
  check_status
  fetch "https://$SITE_HOST/en/login/" /dev/null
  if [ "$code" = 200 ]; then part ok "sign-in page" "answers"; else part FAILED "sign-in page" "$why"; fi
  fetch "http://$SITE_HOST/" /dev/null
  if [ "$code" = 404 ]; then
    part ok "port 80" "answers 404: only for the certificate, as it should"
  elif [ "$code" = 000 ]; then
    part FAILED "port 80" "$why"
  else
    part FAILED "port 80" "answered $code, expected 404"
  fi
  say ""
  say "This check runs from your own address, so it cannot show that others are kept out."
  say "To see that, open https://$SITE_HOST/ on a phone with Wi-Fi off, or run"
  say "this on a computer in another network. Neither may get an answer:"
  say "  curl -m 10 https://$SITE_HOST/"
  say ""
  if [ "$failures" -gt 0 ]; then die "$failures part(s) failed, see FAILED above."; fi
  say "Done: every part is ok."
}

# --- the command line

if [ "${BASH_VERSINFO[0]}" -lt 4 ] || [ "$(uname -s)" != Linux ]; then
  die "this script needs Linux and bash 4 or later"
fi
case $poll_wait$poll_limit in *[!0-9]*) die "OKAT_POLL_WAIT and OKAT_POLL_LIMIT must be whole seconds" ;; esac

case ${1:-} in
  help | -h | --help) usage ;;
  generate)
    [ $# -eq 2 ] || wrong_usage "generate needs one file name"
    generate "$2"
    ;;
  send)
    case ${2:-} in
      secrets)
        [ $# -eq 2 ] || wrong_usage "send secrets takes nothing more"
        send_secrets
        ;;
      superuser)
        [ $# -eq 3 ] || wrong_usage "send superuser needs the file that generate made"
        send_superuser "$3"
        ;;
      *) wrong_usage "send what? secrets or superuser" ;;
    esac
    ;;
  hold)
    [ $# -le 2 ] || wrong_usage "put the reason between quotes: hold \"<reason>\""
    hold "${2:-}"
    ;;
  release)
    if [ $# -eq 1 ]; then
      release
    elif [ $# -eq 2 ] && [ "$2" = --force ]; then
      release --force
    else
      wrong_usage "release takes no reason"
    fi
    ;;
  check)
    [ $# -eq 1 ] || wrong_usage "check takes nothing more"
    check
    ;;
  '') wrong_usage ;;
  *) wrong_usage "there is no command with that name" ;;
esac
