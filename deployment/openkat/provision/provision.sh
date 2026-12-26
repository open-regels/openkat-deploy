#!/usr/bin/env bash
# provision.sh: makes the Azure resources of OpenKAT, among them the VM. The owner
# runs it, on Linux, signed in with `az`:
#   SUBSCRIPTION=<name or id> ADMIN_SOURCE=<your address> bash provision.sh [--yes]
# It looks first, says what it will make and in which subscription, and asks. With
# --yes it does not ask. Adapted from CPRMV's provision.sh. Design:
# docs/superpowers/specs/2026-11-29-openkat-vm-design.md, 6.8.
#
#   bash provision.sh --render <file>
# writes the cloud-init that the VM would get, and needs no Azure.
#
# It never deletes, replaces or changes something that is there. A second run makes
# what is missing, and names what differs from what is written here. The data disk
# is a resource of its own that stays when the VM is deleted: a new VM gets it back
# with its data.
#
# Required environment, never written to a file:
#   SUBSCRIPTION   the name or id of the Azure subscription
#   ADMIN_SOURCE   the one public IPv4 address that may reach 443 and 22. Look it up
#                  yourself; this script asks no outside service. It changes later
#                  with allow-my-ip.sh.
# Optional:
#   ADMIN_SSH_PUBLIC_KEY  path of the public key for SSH (~/.ssh/id_ed25519.pub)
#   ADMIN_USER     the user for SSH (openkatadmin)
#   LOCATION, VM_SIZE, VM_IMAGE
#   RESOURCE_GROUP, VNET_NAME, SUBNET_NAME, NSG_NAME, PUBLIC_IP_NAME, VM_NAME,
#   DISK_NAME, VAULT_NAME
#                  for the restore test. Everything is made in RESOURCE_GROUP, so
#                  another group is enough to stay away from the real OpenKAT. The
#                  other names are refused without another group.
#   BACKUP         yes or no: Azure Backup. In rg-openkat always yes; in another
#                  group no unless it says yes, because a vault with back-ups in it
#                  stops you from deleting the group for two weeks.
#
# Needs bash 4, az, jq, tar, xz and ssh-keygen.
# shellcheck disable=SC2016 # the programs of jq have variables of their own
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=deployment/openkat/provision/common.sh
. "$here/common.sh"

DEFAULT_NAMES=(
  VNET_NAME=vnet-openkat SUBNET_NAME=snet-openkat NSG_NAME=nsg-openkat PUBLIC_IP_NAME=pip-openkat
  VM_NAME=vm-openkat DISK_NAME=disk-openkat-data VAULT_NAME=rsv-openkat
)
RESOURCE_GROUP=${RESOURCE_GROUP:-$RELEASE_GROUP}
VNET_NAME=${VNET_NAME:-vnet-openkat}
SUBNET_NAME=${SUBNET_NAME:-snet-openkat}
NSG_NAME=${NSG_NAME:-nsg-openkat}
PUBLIC_IP_NAME=${PUBLIC_IP_NAME:-pip-openkat}
VM_NAME=${VM_NAME:-vm-openkat}
DISK_NAME=${DISK_NAME:-disk-openkat-data}
VAULT_NAME=${VAULT_NAME:-rsv-openkat}
LOCATION=${LOCATION:-westeurope}
VM_SIZE=${VM_SIZE:-Standard_D4s_v5}
VM_IMAGE=${VM_IMAGE:-Canonical:ubuntu-24_04-lts:server:latest} # Ubuntu 24.04 LTS, x86-64
ADMIN_USER=${ADMIN_USER:-openkatadmin}
ADMIN_SSH_PUBLIC_KEY=${ADMIN_SSH_PUBLIC_KEY:-$HOME/.ssh/id_ed25519.pub}
VNET_PREFIX=10.30.0.0/24
SUBNET_PREFIX=10.30.0.0/27
DISK_GB=128
POLICY=DefaultPolicy
RETENTION_DAYS=30 # the design's; what DefaultPolicy has
TAG=openkat-deploy # on the resource group: this script made it

# Azure takes 65535 bytes of custom data, measured before its base64
# (learn.microsoft.com, VirtualMachineOSProfile.CustomData).
MAX_CUSTOM_DATA=60000
WARN_CUSTOM_DATA=55000

usage() {
  warn "usage: SUBSCRIPTION=<name or id> ADMIN_SOURCE=<your address> provision.sh [--yes]"
  warn "   or: provision.sh --render <file>"
  exit 2
}

# --- the cloud-init

# bundle OUT: the reconciler, the back-up and their units in one archive. The same
# files give the same bytes: the names are sorted, and the owner, mode and time are
# not those of the checkout.
BUNDLE_FILES=(
  backup/backup.sh backup/openkat-backup.service backup/openkat-backup.timer
  reconciler/install.sh reconciler/openkat-reconcile.service reconciler/openkat-reconcile.timer
  reconciler/reconcile.sh
)
bundle() {
  local f
  for f in "${BUNDLE_FILES[@]}"; do
    [ -f "$here/../$f" ] || die "$f is missing: run this from a whole checkout. Nothing changed."
  done
  (
    unset TAR_OPTIONS XZ_OPT XZ_DEFAULTS
    tar -C "$here/.." --format=ustar --owner=0 --group=0 --numeric-owner --mtime=@0 \
      --mode=a+rX,u+w,go-w -cf - -- "${BUNDLE_FILES[@]}" | xz -9e -T1 >"$1"
  ) || die "could not pack the files for the VM. Nothing changed."
}

# render OUT: sets $size and $hash too. The hash is of the contents, before they are
# packed: another version of xz gives other bytes for the same files.
render() {
  local text
  [ -f "$here/cloud-init.yaml" ] || die "cloud-init.yaml is missing: run this from a whole checkout. Nothing changed."
  bundle "$tmp/files.tar.xz"
  text=$(sed '/^##\( \|$\)/d' "$here/cloud-init.yaml")
  hash=$({
    printf '%s\n' "$text"
    cd "$here/.." && sha256sum -- "${BUNDLE_FILES[@]}"
  } | sha256sum | cut -d' ' -f1)
  text=${text//@@BUNDLE_B64@@/$(base64 -w0 "$tmp/files.tar.xz")}
  text=${text//@@BUNDLE_SHA256@@/$(sha256sum <"$tmp/files.tar.xz" | cut -d' ' -f1)}
  case $text in *@@[A-Z]*) die "a placeholder is left in the rendered cloud-init. Nothing changed." ;; esac
  printf '%s\n' "$text" >"$1" || die "cannot write $1"
  size=$(wc -c <"$1")
  [ "$size" -le "$MAX_CUSTOM_DATA" ] ||
    die "the rendered cloud-init is $size bytes; the limit here is $MAX_CUSTOM_DATA (Azure's is 65535). Nothing changed."
  [ "$size" -lt "$WARN_CUSTOM_DATA" ] ||
    warn "WARNING: the rendered cloud-init is $size bytes, close to the limit here of $MAX_CUSTOM_DATA (Azure's is 65535)."
}

case ${1:-} in
  --render)
    if [ $# -ne 2 ] || [ -z "$2" ]; then usage; fi
    make_tmp
    render "$2"
    say "wrote the cloud-init to $2: $size bytes, the limit here is $MAX_CUSTOM_DATA"
    exit 0
    ;;
  --yes) yes=yes && shift ;;
esac
[ $# -eq 0 ] || usage

# --- what was asked, before Azure is asked anything

check_subscription
[ -n "${ADMIN_SOURCE:-}" ] || die "ADMIN_SOURCE is required: $ADDRESS_HELP. Nothing changed."
one_address "$ADMIN_SOURCE" || die "ADMIN_SOURCE has to be $ADDRESS_HELP. Nothing changed."
source=$address

for name in RESOURCE_GROUP LOCATION VM_SIZE ADMIN_USER "${DEFAULT_NAMES[@]%%=*}"; do check_name "$name"; done
case $VM_IMAGE in -* | @* | *[[:space:]]*) die "VM_IMAGE is not the name of an image. Nothing changed." ;; esac
[ "$ADMIN_USER" != openkat ] || die "ADMIN_USER cannot be openkat: that is the user of the reconciler. Nothing changed."

real=no
if is_real_group "$RESOURCE_GROUP"; then
  real=yes
  # Else a restore test with RESOURCE_GROUP forgotten would land in the real one.
  for name in "${DEFAULT_NAMES[@]}"; do
    var=${name%%=*}
    [ "${!var}" = "${name#*=}" ] ||
      die "$var is ${!var}, but RESOURCE_GROUP is that of the real OpenKAT. For a test, also set RESOURCE_GROUP to a new name. Nothing changed."
  done
fi
backup=${BACKUP:-$real}
case $backup in yes | no) ;; *) die "BACKUP is yes or no. Nothing changed." ;; esac
if [ "$real$backup" = yesno ]; then die "the real OpenKAT is not made without Azure Backup. Unset BACKUP. Nothing changed."; fi

for name in az jq tar xz base64 sha256sum ssh-keygen; do need "$name"; done

# The key itself goes to az, without its comment, which often is an e-mail address.
[ -f "$ADMIN_SSH_PUBLIC_KEY" ] || die "there is no SSH public key at $ADMIN_SSH_PUBLIC_KEY. Set ADMIN_SSH_PUBLIC_KEY to the path of yours. Nothing changed."
if grep -q 'PRIVATE KEY' "$ADMIN_SSH_PUBLIC_KEY"; then
  die "$ADMIN_SSH_PUBLIC_KEY is a PRIVATE key. The public one usually ends in .pub. Nothing changed."
fi
mapfile -t keys < <(tr -d '\r' <"$ADMIN_SSH_PUBLIC_KEY" | grep -v '^[[:space:]]*\(#\|$\)')
[ "${#keys[@]}" -eq 1 ] || die "$ADMIN_SSH_PUBLIC_KEY does not hold exactly one public key. Nothing changed."
read -r key_type key_data _ <<<"${keys[0]}"
case $key_type in
  ssh-ed25519) az_key_type=Ed25519 ;;
  ssh-rsa) az_key_type=RSA ;;
  *) die "$ADMIN_SSH_PUBLIC_KEY is not a public key of the type ssh-ed25519 or ssh-rsa, the two that Azure takes. Nothing changed." ;;
esac
ssh_key="$key_type $key_data"
ssh-keygen -l -f - <<<"$ssh_key" >/dev/null 2>&1 || die "$ADMIN_SSH_PUBLIC_KEY is damaged: ssh-keygen cannot read it. Nothing changed."

make_tmp
render "$tmp/cloud-init.yaml"

# --- what is there

missing=() # what to make, in this order
exists=()
drift=()        # with one of these no VM is made
backup_drift=() # says nothing about who can reach a new VM, or its disk
has() { # has KIND: whether it is to be made
  local m
  for m in ${missing[@]+"${missing[@]}"}; do [ "$m" != "$1" ] || return 0; done
  return 1
}
same() { [ "$(lower "$1")" = "$(lower "$2")" ]; } # Azure is not strict in capitals
expect() { # expect WHAT FOUND WANTED
  same "$2" "$3" || drift+=("$1: it is ${2:-empty}, expected ${3:-empty}")
}
expect_backup() { # the same for Azure Backup
  same "$2" "$3" || backup_drift+=("$1: it is ${2:-empty}, expected ${3:-empty}")
}
# short ID: group and name (of a subnet also the network), without the subscription.
short() {
  local id=$1 group
  [ -n "$id" ] || return 0
  group=${id#*/[rR]esource[gG]roups/}
  case $id in */subnets/*) id=${id%/subnets/*}+${id##*/} ;; esac
  id=${id##*/}
  printf '%s/%s' "${group%%/*}" "${id/+//}"
}
expect_id() { # expect_id WHAT FOUND WANTED: the same resource
  same "$2" "$3" || drift+=("$1: it is $(short "${2:-}" | grep . || echo empty), expected $(short "$3" | grep . || echo empty)")
}

# rule NAME SOURCE
rule() {
  local name=$1 found shape
  # Not inside the `if`: a failure there would look like a rule that is missing.
  if ! found=$(rule_source "$rules" "$name") || ! shape=$(rule_shape "$rules" "$name"); then
    die "could not check the NSG rule $name."
  fi
  if [ -z "$shape" ]; then
    missing+=("$name")
    return 0
  fi
  exists+=("NSG rule $name")
  if [ "$found" != "$2" ]; then
    if [ "$2" = '*' ]; then
      drift+=("NSG rule $name lets in only: $(shown "${found:-nothing}")")
    else
      drift+=("NSG rule $name lets in $(shown "${found:-nothing}"), not your ADMIN_SOURCE $(shown "$2"). To move it: allow-my-ip.sh")
    fi
  fi
}

# inspect_nic: how the network reaches the VM in $json. The NSG counts through the
# subnet; one on the interface is not needed, but another one than ours is not made here.
inspect_nic() {
  local id count
  count=$(q '.networkProfile.networkInterfaces // [] | length')
  if [ "$count" -ne 1 ]; then
    drift+=("$VM_NAME has more than one network interface, or none: $count")
    return 0
  fi
  id=$(q '.networkProfile.networkInterfaces[0].id')
  read_az "the network interface of the VM" network nic show --resource-group "$(short "$id" | cut -d/ -f1)" --name "${id##*/}"
  id=$(q '.networkSecurityGroup.id // ""')
  [ -z "$id" ] || expect_id "network security group on the interface of $VM_NAME" "$id" "$nsg_id"
  [ "$(q '.ipConfigurations | length')" -eq 1 ] || drift+=("the interface of $VM_NAME has more than one address")
  expect_id "subnet of $VM_NAME" "$(q '.ipConfigurations[0].subnet.id // ""')" "$subnet_id"
  expect_id "public IP of $VM_NAME" "$(q '.ipConfigurations[0] | (.publicIPAddress // .publicIpAddress).id // ""')" "$ip_id"
}

inspect() {
  local more doomed vault_id days
  missing=() exists=() drift=() backup_drift=() rules='[]' ip='' ip_id='' nsg_id='' subnet_id='' disk_there=no disk_id='' disk_user='' vm_there=no

  if ! look "the resource group" group show --name "$RESOURCE_GROUP"; then
    missing=(group nsg allow-http allow-https allow-ssh-admin vnet ip disk vm)
    if [ "$backup" = yes ]; then missing+=(vault protection); fi
    return 0
  fi
  exists+=("resource group $RESOURCE_GROUP")
  # A group with other things in it is not for this script, whatever its name.
  [ "$(q --arg t "$TAG" '.tags[$t] // ""')" = provision ] ||
    die "the resource group $RESOURCE_GROUP exists, but provision.sh did not make it (it has no tag $TAG=provision). Choose another name in RESOURCE_GROUP. Nothing changed."

  if look "the network security group" network nsg show --resource-group "$RESOURCE_GROUP" --name "$NSG_NAME"; then
    exists+=("network security group $NSG_NAME")
    nsg_id=$(q '.id')
    read_az "the NSG rules" network nsg rule list --resource-group "$RESOURCE_GROUP" --nsg-name "$NSG_NAME"
    rules=$json
    more=$(rules_drift "$rules") || die "could not check the NSG rules."
    if [ -n "$more" ]; then
      mapfile -t more <<<"$more"
      drift+=("${more[@]}")
    fi
  else
    missing+=(nsg)
  fi
  rule allow-http '*'
  rule allow-https "$source"
  rule allow-ssh-admin "$source"

  if look "the virtual network" network vnet show --resource-group "$RESOURCE_GROUP" --name "$VNET_NAME"; then
    exists+=("virtual network $VNET_NAME")
    expect "address range of $VNET_NAME" "$(q '.addressSpace.addressPrefixes | join(" ")')" "$VNET_PREFIX"
    json=$(q -c --arg n "$SUBNET_NAME" 'first(.subnets[]? | select(.name == $n)) // {}')
    if [ "$json" = '{}' ]; then
      drift+=("subnet $SUBNET_NAME is not in $VNET_NAME")
    else
      expect "address range of $SUBNET_NAME" "$(q '.addressPrefix // (.addressPrefixes // [] | join(" "))')" "$SUBNET_PREFIX"
      expect_id "network security group on $SUBNET_NAME" "$(q '.networkSecurityGroup.id // ""')" "$nsg_id"
      # Without the id, so that a subnet with no NSG never looks right: both empty.
      [ -n "$nsg_id" ] || drift+=("subnet $SUBNET_NAME exists without the network security group $NSG_NAME")
      subnet_id=$(q '.id')
    fi
  else
    missing+=(vnet)
  fi

  if look "the public IP" network public-ip show --resource-group "$RESOURCE_GROUP" --name "$PUBLIC_IP_NAME"; then
    exists+=("public IP $PUBLIC_IP_NAME")
    expect "public IP $PUBLIC_IP_NAME" "$(q '"\(.sku.name) \(.publicIPAllocationMethod // .publicIpAllocationMethod) \(.publicIPAddressVersion // .publicIpAddressVersion)"')" "Standard Static IPv4"
    ip=$(q '.ipAddress // ""')
    ip_id=$(q '.id')
  else
    missing+=(ip)
  fi

  if look "the data disk" disk show --resource-group "$RESOURCE_GROUP" --name "$DISK_NAME"; then
    disk_there=yes
    exists+=("data disk $DISK_NAME")
    expect "data disk $DISK_NAME" "$(q '"\(.diskSizeGB // .diskSizeGb) GB \(.sku.name)"')" "$DISK_GB GB Premium_LRS"
    disk_id=$(q '.id')
    disk_user=$(q '.managedBy // ""')
  fi

  if look "the VM" vm show --resource-group "$RESOURCE_GROUP" --name "$VM_NAME"; then
    vm_there=yes
    exists+=("VM $VM_NAME")
    expect "size of $VM_NAME" "$(q '.hardwareProfile.vmSize')" "$VM_SIZE"
    expect "state of $VM_NAME" "$(q '.provisioningState')" Succeeded
    expect "sign-in with a password on $VM_NAME off" "$(q '.osProfile.linuxConfiguration.disablePasswordAuthentication')" true
    doomed=$(q 'any(.storageProfile.dataDisks[]?; .lun == 0 and .deleteOption == "Delete")') || die "could not check the data disk of $VM_NAME."
    # Never made here: a new, empty disk would hide that the data is elsewhere.
    if [ "$disk_there" = no ]; then
      drift+=("THE DATA DISK $DISK_NAME DOES NOT EXIST, while the VM does. It is not made here: first find out where the data is")
    elif [ "$(q --arg id "$disk_id" 'any(.storageProfile.dataDisks[]?; .lun == 0 and ((.managedDisk.id // "") | ascii_downcase) == ($id | ascii_downcase))')" != true ]; then
      drift+=("the data disk $DISK_NAME is not attached to $VM_NAME as LUN 0")
    elif [ "$doomed" = true ]; then
      drift+=("THE DATA DISK $DISK_NAME WOULD BE DELETED TOGETHER WITH THE VM (its delete option is Delete, expected Detach)")
    fi
    if [ "$(q '.tags."cloudinit-sha256" // ""')" != "$hash" ]; then
      drift+=("cloud-init of $VM_NAME: made with another version of the files. Normal after a change in the repository; it runs at the first boot only. Update the VM with reconciler/install.sh")
    fi
    inspect_nic
  else
    if [ "$disk_there" = no ]; then missing+=(disk); fi
    missing+=(vm)
  fi

  if [ "$backup" = yes ]; then
    if look "the vault" backup vault show --resource-group "$RESOURCE_GROUP" --name "$VAULT_NAME"; then
      exists+=("vault $VAULT_NAME")
      if look "the back-up policy" backup policy show --resource-group "$RESOURCE_GROUP" --vault-name "$VAULT_NAME" --name "$POLICY"; then
        days=$(q '.properties.retentionPolicy.dailySchedule.retentionDuration | select(.durationType == "Days") | .count')
        expect_backup "days that $POLICY of $VAULT_NAME keeps a back-up" "$days" "$RETENTION_DAYS"
      else
        backup_drift+=("the vault $VAULT_NAME has no policy $POLICY")
      fi
    else
      missing+=(vault)
    fi
    if [ "$vm_there" = no ]; then
      missing+=(protection)
    else
      az_run backup protection check-vm --resource-group "$RESOURCE_GROUP" --vm "$VM_NAME" --output tsv ||
        read_failed "the back-up of the VM"
      vault_id=$(tr -d '\r\n' <"$tmp/out")
      if [ -z "$vault_id" ] || [ "$vault_id" = None ]; then
        missing+=(protection)
      else
        exists+=("Azure Backup of $VM_NAME")
        expect_backup "vault that backs up $VM_NAME" "${vault_id##*/}" "$VAULT_NAME"
      fi
    fi
  fi
}

show_drift() {
  local d
  [ $((${#drift[@]} + ${#backup_drift[@]})) -gt 0 ] || return 0
  say "Different from what this script makes. It changes none of it:"
  for d in ${drift[@]+"${drift[@]}"} ${backup_drift[@]+"${backup_drift[@]}"}; do say "  ! $d"; done
}

read_az "the subscription" account show
subscription_name=$(q '.name // ""')
[ "$(q '.state // ""')" = Enabled ] || die "the subscription '$subscription_name' is not enabled. Nothing changed."
inspect

# --- what to do about it

describe() {
  case $1 in
    group) say "  + resource group $RESOURCE_GROUP" ;;
    nsg) say "  + network security group $NSG_NAME" ;;
    allow-http) say "  + NSG rule allow-http: port 80 open to everyone (it serves only the certificate check)" ;;
    allow-https) say "  + NSG rule allow-https: port 443 open to $(shown "$source") only" ;;
    allow-ssh-admin) say "  + NSG rule allow-ssh-admin: port 22 open to $(shown "$source") only" ;;
    vnet) say "  + virtual network $VNET_NAME ($VNET_PREFIX) with subnet $SUBNET_NAME ($SUBNET_PREFIX)" ;;
    ip) say "  + public IP $PUBLIC_IP_NAME (Standard, static, IPv4)" ;;
    disk) say "  + data disk $DISK_NAME ($DISK_GB GB, Premium SSD), empty" ;;
    vm)
      say "  + VM $VM_NAME ($VM_SIZE, $VM_IMAGE), SSH user $ADMIN_USER, key only"
      say "    its cloud-init is $size bytes, of at most $MAX_CUSTOM_DATA"
      if [ "$disk_there" = yes ]; then
        say "    with the data disk $DISK_NAME that is there already. Its data stays: nothing is formatted"
      fi
      ;;
    vault) say "  + Recovery Services vault $VAULT_NAME" ;;
    protection) say "  + Azure Backup of $VM_NAME and its disks, daily ($POLICY)" ;;
  esac
}

say "Subscription:   $subscription_name"
say "Region:         $LOCATION"
say "Resource group: $RESOURCE_GROUP$([ "$real" = yes ] || printf ' (NOT the real OpenKAT: a test)')"
say ""
if [ "${#exists[@]}" -gt 0 ]; then
  say "There already, left as it is:"
  for name in "${exists[@]}"; do say "  = $name"; done
fi
show_drift

if has vm; then
  if [ -n "$disk_user" ]; then
    die "the data disk $DISK_NAME is in use by another VM (${disk_user##*/}). Nothing changed."
  fi
  # There is no VM, so what differs is the network, the public IP or the disk: the VM
  # could be open to others, or not start. What differs in the back-up (a vault can be
  # there without the VM) is shown and does not stop it.
  if [ "${#drift[@]}" -gt 0 ]; then
    die "no VM is made while the things above differ. Solve them first. Nothing changed."
  fi
fi
if [ "${#missing[@]}" -eq 0 ]; then
  say ""
  say "Nothing to make. Nothing changed."
  if [ -n "$ip" ]; then say "Public IP: $ip"; fi
  exit 0
fi

say "To be made now:"
for name in "${missing[@]}"; do describe "$name"; done
[ "$backup" = yes ] || say "  (no Azure Backup: this is not the real OpenKAT)"
if has vm && command -v git >/dev/null; then
  if ! commit=$(git -C "$here" rev-parse --short HEAD 2>/dev/null) ||
    ! changes=$(cd "$here/.." && git status --porcelain -- provision "${BUNDLE_FILES[@]}" 2>/dev/null) || [ -n "$changes" ]; then
    say "NOTE: the files for the VM are not those of a commit: there are changes that were not committed."
  else
    say "The files for the VM are those of commit $commit."
  fi
fi
say "This costs money every month until you delete it."
say ""
if [ "$yes" = no ]; then
  seen() { printf '%s\n' "$disk_id" "$disk_user" ${missing[@]+"${missing[@]}"} - ${drift[@]+"${drift[@]}"} ${backup_drift[@]+"${backup_drift[@]}"}; }
  before=$(seen)
  confirm "Make this in $subscription_name?"
  # The question can stay open for hours.
  inspect
  [ "$(seen)" = "$before" ] ||
    die "something in Azure changed while you were reading, so this is no longer what you said yes to. Run this again. Nothing changed."
fi

# --- making it

# make WHAT ARGS...: one create, for something that was just seen to be missing.
make() {
  local what=$1
  shift
  say "making: $what"
  if ! az_run "$@" --output none; then
    az_message
    die "could not make $what. What was made before it stays. Solve the message above and run this again: it goes on where it stopped."
  fi
}
make_rule() { # make_rule NAME SOURCE
  has "$1" || return 0
  make "NSG rule $1" network nsg rule create --resource-group "$RESOURCE_GROUP" --nsg-name "$NSG_NAME" \
    --name "$1" --priority "${RULE_PRIORITY[$1]}" --direction Inbound --access Allow --protocol Tcp \
    --source-address-prefixes "$2" --source-port-ranges '*' \
    --destination-address-prefixes '*' --destination-port-ranges "${RULE_PORT[$1]}"
}

if has group; then
  make "resource group $RESOURCE_GROUP" group create --name "$RESOURCE_GROUP" --location "$LOCATION" --tags "$TAG=provision"
fi
# The NSG with its rules comes before anything that has an address.
if has nsg; then
  make "network security group $NSG_NAME" network nsg create --resource-group "$RESOURCE_GROUP" --name "$NSG_NAME" --location "$LOCATION"
fi
make_rule allow-http '*'
make_rule allow-https "$source"
make_rule allow-ssh-admin "$source"
if has vnet; then
  # The NSG is on the subnet, and so counts for the VM in it.
  make "virtual network $VNET_NAME" network vnet create --resource-group "$RESOURCE_GROUP" --name "$VNET_NAME" \
    --location "$LOCATION" --address-prefixes "$VNET_PREFIX" \
    --subnet-name "$SUBNET_NAME" --subnet-prefixes "$SUBNET_PREFIX" --network-security-group "$NSG_NAME"
fi
if has ip; then
  make "public IP $PUBLIC_IP_NAME" network public-ip create --resource-group "$RESOURCE_GROUP" --name "$PUBLIC_IP_NAME" \
    --location "$LOCATION" --sku Standard --allocation-method Static --version IPv4
fi
# A resource of its own, not --data-disk-sizes-gb of `vm create`: so it has this
# name, and a VM that is made again gets the same disk.
# Whether this run made it is remembered for the last lines: `inspect` finds one either way.
new_disk=no
if has disk; then
  new_disk=yes
  make "data disk $DISK_NAME" disk create --resource-group "$RESOURCE_GROUP" --name "$DISK_NAME" \
    --location "$LOCATION" --size-gb "$DISK_GB" --sku Premium_LRS
fi
# `vm create` looks for itself whether the network exists, and takes any error of
# Azure (no rights, too many requests, a failure) for "it does not exist"
# (check_existence in vm/_vm_utils.py of az 2.94). So it gets nothing to make again:
#   --nsg ""      no NSG on the interface; the one on the subnet counts. With a name,
#                 az could put an NSG of that name in its place that opens 22 to
#                 everyone; with --nsg-rule NONE too, one without any rules.
#   --subnet      by its id, without --vnet-name: az then stops. With names it could
#                 make the subnet again, without its NSG.
#   --public-ip-address  by its id: az would try to make one with the id as its name,
#                 which Azure refuses.
#   --attach-data-disks  is only ever attached, never made.
# Without a zone: this subscription has the size in one zone only.
if has vm; then
  # Nothing but the subnet's NSG stands before the VM, so look at it once more.
  inspect
  # `vm create` would change a VM that is there.
  [ "$vm_there" = no ] || die "the VM $VM_NAME exists by now, and this run did not make it. It was not changed. Is somebody else running this script? Run it again: it shows what is there."
  for name in nsg "${RULES[@]}" vnet ip disk; do
    if has "$name"; then die "Azure does not show $name (yet), so no VM is made. Wait a minute and run this again: it makes only what is missing."; fi
  done
  if [ "${#drift[@]}" -gt 0 ]; then
    show_drift
    die "no VM is made while the things above differ. Solve them and run this again. What was made before it stays."
  fi
  make "VM $VM_NAME (a few minutes)" vm create --resource-group "$RESOURCE_GROUP" --name "$VM_NAME" \
    --location "$LOCATION" --size "$VM_SIZE" --image "$VM_IMAGE" \
    --admin-username "$ADMIN_USER" --authentication-type ssh \
    --ssh-key-values "$ssh_key" --ssh-key-type "$az_key_type" \
    --custom-data "$tmp/cloud-init.yaml" --tags "cloudinit-sha256=$hash" \
    --nsg '' --subnet "$subnet_id" --public-ip-address "$ip_id" \
    --storage-sku os=Premium_LRS \
    --attach-data-disks "$DISK_NAME" --data-disk-delete-option Detach
fi
if has vault; then
  make "vault $VAULT_NAME" backup vault create --resource-group "$RESOURCE_GROUP" --name "$VAULT_NAME" --location "$LOCATION"
fi
# Every disk of the VM, as no list of disks is given. Soft delete stays on, the
# default of a new vault.
if has protection; then
  make "Azure Backup of $VM_NAME" backup protection enable-for-vm --resource-group "$RESOURCE_GROUP" \
    --vault-name "$VAULT_NAME" --vm "$VM_NAME" --policy-name "$POLICY"
fi

# --- and looking whether it is so

say "looking at the result"
inspect
say ""
if [ "${#missing[@]}" -gt 0 ]; then
  die "Azure does not show everything yet; not found: ${missing[*]}. Wait a minute and run this again: it makes only what is missing."
fi
show_drift
say "Done: everything exists."
say "Public IP: $ip"
say ""
say "The VM now installs itself, in about ten minutes. Then:"
say "  ssh $ADMIN_USER@$ip sudo cloud-init status --long"
say "has to say: status: done. OpenKAT itself does not start yet: the VM is on hold."
say "If it says error: /var/log/cloud-init-output.log on the VM tells why. Solve that, then"
say "run there: sudo openkat-first-boot"
if [ "$real" = yes ] && [ "$new_disk" = yes ]; then
  say "Next: deployment/openkat/owner.sh send secrets"
elif [ "$real" = yes ]; then
  # Data of an earlier VM, or an empty disk of a run that stopped halfway. Azure does not
  # say which; the first boot looks.
  say "The data disk $DISK_NAME was there before this run. Next, look what the VM found on it:"
  say "  ssh $ADMIN_USER@$ip sudo cat /opt/openkat/hold"
  say "When it holds data of an earlier VM, do NOT send secrets: new passwords do not fit that"
  say "data. Follow \"The old disk on a new VM\" in the README."
  say "Send secrets (deployment/openkat/owner.sh) only when it says: waiting for secrets"
else
  say "This is a test. Do not use owner.sh for this VM: it always acts on the real OpenKAT."
fi
