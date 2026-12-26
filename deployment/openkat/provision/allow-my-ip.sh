#!/usr/bin/env bash
# allow-my-ip.sh: lets another address reach OpenKAT (443) and SSH (22) on the VM,
# instead of the one that may now. The owner runs it, signed in with `az`, when
# their address changed:
#   SUBSCRIPTION=<name or id> bash allow-my-ip.sh [--yes] <address>
# Look the address up yourself; this script asks no outside service. It has to be
# one public IPv4 address. Design:
# docs/superpowers/specs/2026-11-29-openkat-vm-design.md, 6.8.
#
# It changes the source of the NSG rules allow-https and allow-ssh-admin, and
# nothing else. It prints the old and the new address and asks; with --yes it does
# not ask. At the end it prints what each rule really has. Addresses are whole on a
# terminal only. It warns when the NSG lets in more than provision.sh made.
# Optional environment, for the restore test: RESOURCE_GROUP, and only with that
# NSG_NAME.
#
# Needs bash 4, az and jq.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=deployment/openkat/provision/common.sh
. "$here/common.sh"

RESOURCE_GROUP=${RESOURCE_GROUP:-$RELEASE_GROUP}
NSG_NAME=${NSG_NAME:-nsg-openkat}
MINE=(allow-https allow-ssh-admin)

if [ "${1:-}" = --yes ]; then yes=yes && shift; fi
if [ $# -ne 1 ]; then
  warn "usage: SUBSCRIPTION=<name or id> allow-my-ip.sh [--yes] <address>"
  exit 2
fi
check_subscription
one_address "$1" || die "the address has to be $ADDRESS_HELP. Nothing changed."
check_name RESOURCE_GROUP
check_name NSG_NAME
if is_real_group "$RESOURCE_GROUP" && [ "$NSG_NAME" != nsg-openkat ]; then
  die "NSG_NAME is $NSG_NAME, but RESOURCE_GROUP is that of the real OpenKAT. For a test, also set RESOURCE_GROUP. Nothing changed."
fi
need az
need jq
make_tmp

read_rules() {
  read_az "the rules of $NSG_NAME" network nsg rule list --resource-group "$RESOURCE_GROUP" --nsg-name "$NSG_NAME"
  rules=$json
}
# warn_more: warns when more is let in than provision.sh made, or when that could
# not be checked. Without a warning $only is " only", for the result per rule.
warn_more() {
  local more
  only=
  if ! more=$(rules_drift "$rules"); then
    warn "WARNING: could not check whether $NSG_NAME lets in others too."
  elif [ -n "$more" ]; then
    warn "WARNING: $NSG_NAME is not as provision.sh makes it, so others may get in too:"
    printf '%s\n' "$more" >&2
  else
    only=' only'
  fi
}

read_rules
for rule in "${MINE[@]}"; do
  [ -n "$(rule_shape "$rules" "$rule")" ] ||
    die "there is no rule $rule in $NSG_NAME ($RESOURCE_GROUP). provision.sh makes it. Nothing changed."
done

say "$NSG_NAME in $RESOURCE_GROUP:"
change=no
for rule in "${MINE[@]}"; do
  old=$(rule_source "$rules" "$rule")
  say "  $rule: old $(shown "${old:-nothing}"), new $(shown "$address")"
  if [ "$old" != "$address" ]; then change=yes; fi
done
warn_more
if [ "$change" = yes ]; then confirm "Change this?"; fi

for rule in "${MINE[@]}"; do
  [ "$(rule_source "$rules" "$rule")" != "$address" ] || continue
  # After a failure the other rule is still tried: the result is told per rule.
  az_run network nsg rule update --resource-group "$RESOURCE_GROUP" --nsg-name "$NSG_NAME" \
    --name "$rule" --source-address-prefixes "$address" --output none || {
    warn "changing $rule failed"
    az_message
  }
done

if ! az_run network nsg rule list --resource-group "$RESOURCE_GROUP" --nsg-name "$NSG_NAME" --output json ||
  ! jq -e 'type == "array"' "$tmp/out" >/dev/null 2>&1; then
  az_message
  die "could not read the rules again, so it is NOT known what they have now. Run this again: that does no harm."
fi
rules=$(<"$tmp/out")
wrong=()
warn_more
for rule in "${MINE[@]}"; do
  now=$(rule_source "$rules" "$rule")
  if [ "$now" = "$address" ]; then
    say "ok: $rule lets in $(shown "$address")$only"
  else
    warn "NOT CHANGED: $rule still lets in $(shown "${now:-nothing}")"
    wrong+=("$rule")
  fi
done
[ "${#wrong[@]}" -eq 0 ] || die "not done: ${wrong[*]}. Run this again."
say "Done. It can take a minute before it works."
