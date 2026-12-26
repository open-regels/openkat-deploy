# shellcheck shell=bash
# Shared by provision.sh, allow-my-ip.sh and cutover-dns.sh, which source it:
# how az is called, how its messages are shown, and which address is accepted.
# Not a script of its own.
{ set +x; } 2>/dev/null
unset CDPATH
export LC_ALL=C.UTF-8

me=${0##*/}
RELEASE_GROUP=rg-openkat # the resource group of the real OpenKAT
tmp=                     # the private temporary directory
json=                    # what the last look or read gave
yes=no                   # --yes: do not ask
# Whether addresses are printed whole. Decided here, once: inside $( ) stdout is
# never a terminal. Both have to be one, as warnings go to stderr.
whole=no
if [ -t 1 ] && [ -t 2 ]; then whole=yes; fi
MASK='s/([0-9]+\.[0-9]+)\.[0-9]+\.[0-9]+/\1.x.x/g' # for sed -E

say() { printf '%s\n' "$*"; }
warn() { printf '%s: %s\n' "$me" "$*" >&2; }
die() {
  warn "$*"
  exit 1
}
need() { command -v "$1" >/dev/null || die "$1 is not installed on this computer. Nothing changed."; }
lower() { printf '%s' "${1,,}"; } # no command that can fail: two empty texts are equal

make_tmp() {
  tmp=$(mktemp -d) || die "cannot make a temporary directory. Nothing changed."
  trap 'rm -rf -- "$tmp"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# is_real_group NAME: whether it is the group of the real OpenKAT. Azure does not
# look at capitals in it.
is_real_group() { [ "$(lower "$1")" = "$RELEASE_GROUP" ]; }

# check_name VARIABLE: a plain Azure name, so never an option, a path or @file.
check_name() {
  case ${!1} in
    [!A-Za-z0-9]* | *[!A-Za-z0-9._-]*) die "$1 is not a plain name: '${!1}'. Nothing changed." ;;
  esac
}

check_subscription() {
  case ${SUBSCRIPTION:-} in
    *[![:space:]]*) ;;
    *) die "SUBSCRIPTION is required: the name or id of the Azure subscription (\`az account list --output table\` shows the names). Nothing changed." ;;
  esac
  case $SUBSCRIPTION in
    [-@]* | *[[:cntrl:]]*) die "SUBSCRIPTION is not the name or id of a subscription. Nothing changed." ;;
  esac
}

# one_address TEXT: sets $address when TEXT is one public IPv4 address, bare or
# with /32. Returns 1 for anything else: a range, *, a name such as Internet, a
# private or otherwise not routed address, several addresses.
one_address() {
  local text=${1%/32} a b c d
  address=
  [[ $text =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] || return 1
  a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]} c=${BASH_REMATCH[3]} d=${BASH_REMATCH[4]}
  if [ "$a" -gt 255 ] || [ "$b" -gt 255 ] || [ "$c" -gt 255 ] || [ "$d" -gt 255 ]; then return 1; fi
  case $a in
    0 | 10 | 127) return 1 ;;                                      # this network, private, loopback
    100) if [ "$b" -ge 64 ] && [ "$b" -le 127 ]; then return 1; fi ;; # a provider's NAT
    169) if [ "$b" -eq 254 ]; then return 1; fi ;;                   # link-local
    172) if [ "$b" -ge 16 ] && [ "$b" -le 31 ]; then return 1; fi ;; # private
    192)
      if [ "$b" -eq 168 ]; then return 1; fi                       # private
      if [ "$b" -eq 0 ] && [ "$c" -eq 0 ]; then return 1; fi       # protocol assignments
      ;;
    198) if [ "$b" -eq 18 ] || [ "$b" -eq 19 ]; then return 1; fi ;; # benchmarks
  esac
  [ "$a" -lt 224 ] || return 1 # multicast, reserved, broadcast
  address=$text
}
# shellcheck disable=SC2034 # used by the scripts that source this
ADDRESS_HELP="exactly one public IPv4 address, such as the one your provider gives your connection: no range, no name, no private address (10., 172.16-31., 192.168., 100.64-127.)"

# shown SOURCES: the same addresses as they are printed: whole on a terminal, else
# without their last part, because output that is not on a terminal can end up in a
# log or a chat. "Everyone" stays readable.
shown() {
  local word words=() out=()
  read -ra words <<<"$1"
  for word in ${words[@]+"${words[@]}"}; do
    if [ "$whole" = no ]; then
      case $word in
        0.0.0.0/* | ::/0) ;;
        *:*:*) word=${word%%:*}:x ;;
        *) word=$(sed -E "$MASK" <<<"$word") ;;
      esac
    fi
    out+=("$word")
  done
  printf '%s' "${out[*]-}"
}

# confirm QUESTION: goes on after yes, or with --yes. Before the first write.
confirm() {
  local answer
  [ "$yes" = no ] || return 0
  printf '%s Type yes: ' "$1"
  read -r answer || answer=
  [ "$answer" = yes ] || die "not confirmed. Nothing changed."
}

# --- az

# az_run ARGS...: az for this subscription. Output in $tmp/out, messages in
# $tmp/err. It asks nothing and keeps no log.
az_run() {
  AZURE_LOGGING_ENABLE_LOG_FILE=no AZURE_CORE_COLLECT_TELEMETRY=no AZURE_CORE_ONLY_SHOW_ERRORS=yes \
    AZURE_CORE_NO_COLOR=yes AZURE_EXTENSION_USE_DYNAMIC_INSTALL=no \
    az "$@" --subscription "$SUBSCRIPTION" >"$tmp/out" 2>"$tmp/err" </dev/null
}

# az names the subscription and the account in its messages, and may repeat the
# address of the owner, also the one they had before.
az_message() {
  local text mask=()
  text=$(tr -d '\000-\010\013-\037\177' <"$tmp/err")
  text=${text//"$SUBSCRIPTION"/***}
  if [ -n "${address:-}" ]; then text=${text//"$address"/***}; fi
  if [ "$whole" = no ]; then mask=(-e "$MASK"); fi
  warn "the message of az:"
  printf '%s\n' "$text" | sed -E ${mask[@]+"${mask[@]}"} \
    -e 's/[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}/***/g' \
    -e "s/[^][:space:]\"'<>(),;=[]+@[^][:space:]\"'<>(),;=[]+/***/g" >&2
}

read_failed() { # read_failed WHAT
  az_message
  if grep -qiE 'az login|AADSTS' "$tmp/err"; then
    die "you are not signed in to Azure, or no longer. Run: az login   and try again."
  fi
  die "could not look at $1."
}

# read_az WHAT ARGS...: sets $json, or stops.
read_az() {
  local what=$1
  shift
  az_run "$@" --output json || read_failed "$what"
  json=$(<"$tmp/out")
  jq -e . >/dev/null 2>&1 <<<"$json" || die "az gave no readable answer about $what."
}

# look WHAT ARGS...: the same for something that may not exist: then it returns 1.
# az exits with 3 for that. Any other failure (no network, an expired sign-in, no
# rights) is never taken for "it does not exist": what follows would be a create.
look() {
  local what=$1 rc=0
  shift
  az_run "$@" --output json || rc=$?
  if [ "$rc" -eq 3 ] && grep -qiE 'not ?found|not be found' "$tmp/err" && ! grep -qiE 'subscription[^/]*not ?found' "$tmp/err"; then
    json=
    return 1
  fi
  [ "$rc" -eq 0 ] || read_failed "$what"
  json=$(<"$tmp/out")
  jq -e . >/dev/null 2>&1 <<<"$json" || die "az gave no readable answer about $what."
}

q() { jq -r "$@" <<<"$json"; }

# The rules of the NSG, all inbound TCP.
RULES=(allow-http allow-https allow-ssh-admin)
declare -A RULE_PRIORITY=([allow-http]=100 [allow-https]=110 [allow-ssh-admin]=120)
declare -A RULE_PORT=([allow-http]=80 [allow-https]=443 [allow-ssh-admin]=22)

# rule_source RULES NAME: the source or sources of one rule, on a line, sorted and
# without /32. Empty when there is no such rule.
rule_source() {
  jq -r --arg n "$2" '.[] | select(.name == $n)
    | [.sourceAddressPrefix // empty] + (.sourceAddressPrefixes // [])
    | map(select(. != "") | sub("/32$"; "")) | unique | join(" ")' <<<"$1"
}

# rule_shape RULES NAME: everything else that decides what the rule lets in.
rule_shape() {
  jq -r --arg n "$2" '.[] | select(.name == $n)
    | "\(.direction) \(.access) \(.protocol | ascii_downcase) port "
      + ([.destinationPortRange // empty] + (.destinationPortRanges // []) | map(select(. != "")) | unique | join(","))
      + " to " + ([.destinationAddressPrefix // empty] + (.destinationAddressPrefixes // []) | map(select(. != "")) | unique | join(","))
      + " priority \(.priority)"
      + (if ((.sourceApplicationSecurityGroups // []) + (.destinationApplicationSecurityGroups // [])) == [] then "" else " with application groups" end)' <<<"$1"
}

# rules_drift RULES: a line for everything, other than the sources, that is not as
# provision.sh makes it: another inbound rule that allows, a changed port. A rule
# that is missing is not named. Returns 1 when it could not look: the caller has to
# ask for that, as no lines would mean that nothing differs.
rules_drift() {
  local name found wanted
  jq -r --args '[.[] | select(.direction == "Inbound" and .access == "Allow") | .name] - $ARGS.positional
    | if . == [] then empty else "the NSG lets in more than provision.sh made: rule " + join(", ") end' "${RULES[@]}" <<<"$1" || return 1
  for name in "${RULES[@]}"; do
    found=$(rule_shape "$1" "$name") || return 1
    wanted="Inbound Allow tcp port ${RULE_PORT[$name]} to * priority ${RULE_PRIORITY[$name]}"
    if [ -n "$found" ] && [ "$(lower "$found")" != "$(lower "$wanted")" ]; then
      say "NSG rule $name: it is $found, expected $wanted"
    fi
  done
}
