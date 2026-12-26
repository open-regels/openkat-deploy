#!/usr/bin/env bash
# cutover-dns.sh: makes the DNS record openkat.open-regels.nl, an A record with the
# address of the VM and a TTL of 300. The owner runs it, signed in with `az`, once
# OpenKAT runs; after it, and a restart, Caddy can get its certificate:
#   SUBSCRIPTION=<name or id> bash cutover-dns.sh [--yes]
# It shows the record and asks; with --yes it does not ask.
# Design: docs/superpowers/specs/2026-11-29-openkat-vm-design.md, 6.8 and 6.11.
#
# The zone is shared with other IOU sites, so it only creates, in one step that
# Azure refuses when the record appeared in the meantime. It changes and deletes
# nothing. It refuses when
#   - there is a record openkat with another address, or an alias;
#   - there is a CNAME, an AAAA (there is no IPv6) or an NS record openkat;
#   - the CAA records that count for the name keep Let's Encrypt out.
# A wildcard (*) in the zone is no reason to refuse: it stops counting for a name
# that has a record of its own. It is named, because its old answer can linger.
#
# There is one real address, so the names are fixed. The VM of a restore test gets
# no DNS name: with RESOURCE_GROUP set to another group this refuses.
#
# Needs bash 4, az and jq.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=deployment/openkat/provision/common.sh
. "$here/common.sh"

DNS_GROUP=RG_PlatformRegelbeheer2025
ZONE=open-regels.nl
RECORD=openkat
TTL=300
PUBLIC_IP=pip-openkat
CA=letsencrypt.org

if [ "${1:-}" = --yes ]; then yes=yes && shift; fi
if [ $# -ne 0 ]; then
  warn "usage: SUBSCRIPTION=<name or id> cutover-dns.sh [--yes]"
  exit 2
fi
check_subscription
if ! is_real_group "${RESOURCE_GROUP:-$RELEASE_GROUP}" || [ "${PUBLIC_IP_NAME:-$PUBLIC_IP}" != "$PUBLIC_IP" ]; then
  die "RESOURCE_GROUP or PUBLIC_IP_NAME is set to that of a test. A test VM gets no DNS name. Unset them for the real one. Nothing changed."
fi
need az
need jq
make_tmp

read_az "the public IP $PUBLIC_IP" network public-ip show --resource-group "$RELEASE_GROUP" --name "$PUBLIC_IP"
one_address "$(q '.ipAddress // ""')" || die "the public IP $PUBLIC_IP has no usable address. Nothing changed."
new=$address
[ -n "$(q '.ipConfiguration.id // ""')" ] || die "no VM uses the public IP $PUBLIC_IP. Run provision.sh first. Nothing changed."

read_zone() {
  read_az "the zone $ZONE" network dns record-set list --resource-group "$DNS_GROUP" --zone-name "$ZONE"
}
# set_of NAME TYPE: the record set of that name and type, or nothing.
set_of() {
  jq -c --arg n "$1" --arg t "$2" \
    'first(.[] | select((.name | ascii_downcase) == $n and (.type | split("/") | last | ascii_upcase) == $t)) // empty' <<<"$json"
}

read_zone
old=none
a=$(set_of "$RECORD" A)
if [ -n "$a" ]; then
  old=$(jq -r '[.ARecords[]?.ipv4Address] | sort | join(" ")' <<<"$a")
  alias=$(jq -r '.targetResource.id // .trafficManagementProfile.id // ""' <<<"$a")
  if [ -n "$alias" ]; then
    old="${old:+$old, }an alias of an Azure resource"
  fi
  old="${old:-empty} (TTL $(jq -r .TTL <<<"$a"))"
fi
say "$RECORD.$ZONE"
say "  old: $old"
say "  new: $new (TTL $TTL)"

if [ -n "$a" ]; then
  [ "$old" != "$new (TTL $TTL)" ] || {
    say "The record is there already. Nothing changed."
    exit 0
  }
  die "there is a record $RECORD already, and it is not this one. This script only creates: look at it in the Azure portal. Nothing changed."
fi
for type in CNAME AAAA NS; do
  # Not inside the test: a failure there would look like no record.
  found=$(set_of "$RECORD" "$type")
  [ -z "$found" ] ||
    die "there is a $type record $RECORD in $ZONE. It is in the way: look at it in the Azure portal. Nothing changed."
done

# CAA: the set of the name itself counts, else that of the zone (RFC 8659). Without
# a tag `issue` anybody may issue. Caddy uses the HTTP challenge only, and an
# account that is not known here.
caa=$(set_of "$RECORD" CAA)
[ -n "$caa" ] || caa=$(set_of @ CAA)
if [ -n "$caa" ]; then
  allowed=$(jq -r --arg ca "$CA" '
    [.caaRecords[]? | {flags: (.flags // 0), tag: (.tag | ascii_downcase), value: (.value // "")}] as $all
    | [$all[] | select(.tag == "issue")] as $issue
    | (any($all[]; .flags >= 128 and (.tag | IN("issue", "issuewild", "iodef") | not)) | not)
      and ($issue == [] or any($issue[]; .value | ascii_downcase | gsub("\\s"; "") | split(";")
        | .[0] == $ca
          and all(.[1:][]; startswith("accounturi=") | not)
          and all(.[1:][]; (startswith("validationmethods=") | not) or (ltrimstr("validationmethods=") | split(",") | index("http-01") != null))))' <<<"$caa")
  [ "$allowed" = true ] ||
    die "the CAA record $(jq -r .name <<<"$caa") in $ZONE does not let $CA issue a certificate for this name over HTTP. Caddy would get none. Nothing changed."
fi

for type in A AAAA CNAME; do
  wildcard=$(set_of '*' "$type")
  [ -z "$wildcard" ] ||
    say "NOTE: until now the wildcard record * ($type) in $ZONE answered for this name. Some computers may use that answer for another $(jq -r .TTL <<<"$wildcard") seconds."
done

confirm "Make this record?"
az_run network dns record-set a add-record --resource-group "$DNS_GROUP" --zone-name "$ZONE" \
  --record-set-name "$RECORD" --ipv4-address "$new" --ttl "$TTL" --if-none-match --output none || {
  az_message
  die "could not make the record. Run this again: it shows whether it is there."
}

read_zone
now=$(set_of "$RECORD" A)
[ "$(jq -r '"\([.ARecords[]?.ipv4Address] | join(" ")) \(.TTL)"' <<<"${now:-null}")" = "$new $TTL" ] ||
  die "the record was made, but Azure does not show it as it should be. Look at it in the Azure portal."
# It has asked since OpenKAT started, in vain, and waits longer after each time, up to a
# day. A restart makes it ask at once.
say "Done: the record exists. Now let Caddy ask for the certificate again. On the VM:"
say "  sudo docker compose -p openkat restart caddy"
say "Wait five minutes. Then: deployment/openkat/owner.sh check"
