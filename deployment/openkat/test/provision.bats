#!/usr/bin/env bats
# Tests for deployment/openkat/provision/. `az` is the stub in provision-stubs/,
# which keeps what was made and lists the files that drive it: nothing here reaches
# Azure. The addresses and the subscription are made up. Needs jq, tar, xz,
# ssh-keygen, sha256sum and python3 with yaml.
# shellcheck disable=SC1091,SC2016,SC2030,SC2031,SC2154

setup() {
  DIR=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  P=$DIR/provision
  export STUB_DIR=$BATS_TEST_TMPDIR/stub
  export TMPDIR=$BATS_TEST_TMPDIR/tmp
  export HOME=$BATS_TEST_TMPDIR/home
  export TEST_SUBSCRIPTION=11111111-2222-3333-4444-555555555555
  mkdir -p "$STUB_DIR" "$TMPDIR" "$HOME/.ssh"
  PATH=$BATS_TEST_DIRNAME/provision-stubs:$PATH
  unset RESOURCE_GROUP VNET_NAME SUBNET_NAME NSG_NAME PUBLIC_IP_NAME VM_NAME DISK_NAME VAULT_NAME \
    LOCATION VM_SIZE VM_IMAGE ADMIN_USER ADMIN_SSH_PUBLIC_KEY BACKUP
  export SUBSCRIPTION=$TEST_SUBSCRIPTION
  export ADMIN_SOURCE=203.0.113.7
  ssh-keygen -q -t ed25519 -N '' -C owner@example.invalid -f "$HOME/.ssh/id_ed25519"
  G=$STUB_DIR/azure/rg-openkat
  zone '[]'
}

provision() { bash "$P/provision.sh" "$@"; }
allow() { bash "$P/allow-my-ip.sh" "$@"; }
cutover() { bash "$P/cutover-dns.sh" "$@"; }
zone() { printf '%s\n' "$1" >"$STUB_DIR/zone.json"; }
record() { # record NAME TYPE FIELDS
  printf '{"name": "%s", "type": "Microsoft.Network/dnszones/%s", "TTL": 3600, %s}' "$1" "$2" "$3"
}

absent() { if grep "$@"; then return 1; fi; }
says() { [[ $output == *"$1"* ]] || { echo "no \"$1\" in: $output"; return 1; }; }
silent_on() { if [[ $output == *"$1"* ]]; then echo "\"$1\" in: $output"; return 1; fi; }
passed() { [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }; }
failed() { [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }; }
no_az() { [ ! -e "$STUB_DIR/argv.log" ] || { cat "$STUB_DIR/argv.log"; return 1; }; }
no_writes() { [ ! -e "$STUB_DIR/writes.log" ] || { cat "$STUB_DIR/writes.log"; return 1; }; }
not_wrong() { [ ! -e "$STUB_DIR/wrong" ] || { cat "$STUB_DIR/wrong"; return 1; }; }
# on_terminal COMMAND...: with a terminal as stdout. script(1) gives it one.
on_terminal() { script -qec "$(printf '%q ' "$@")" /dev/null </dev/null | tr -d '\r'; }
# answer_after OUT COMMAND: waits for the question in OUT, runs COMMAND, says yes.
answer_after() {
  local i
  for ((i = 0; i < 300; i++)); do
    if grep -q 'Type yes' "$1" 2>/dev/null; then break; fi
    sleep 0.1
  done
  eval "$2"
  echo yes
}
grow() { # grow BYTES: a checkout with so much more in reconcile.sh, that does not compress
  rm -rf "$BATS_TEST_TMPDIR/copy"
  cp -r "$DIR" "$BATS_TEST_TMPDIR/copy"
  head -c "$1" /dev/urandom | base64 >>"$BATS_TEST_TMPDIR/copy/reconciler/reconcile.sh"
}
# jq_fails TEXT: from now on a call of jq with TEXT in its arguments fails, says
# nothing useful and gives no output.
jq_fails() {
  mkdir -p "$BATS_TEST_TMPDIR/jq"
  printf '%s\n' '#!/bin/bash' 'case "$*" in *"$JQ_FAILS"*) echo "jq: broken" >&2; exit 5 ;; esac' \
    "exec $(command -v jq) \"\$@\"" >"$BATS_TEST_TMPDIR/jq/jq"
  chmod 755 "$BATS_TEST_TMPDIR/jq/jq"
  export JQ_FAILS=$1
}
without_jq() { PATH=$BATS_TEST_TMPDIR/jq:$PATH "$@"; }
forget() { rm -f "$STUB_DIR/argv.log" "$STUB_DIR/writes.log"; }
made() { # everything exists, and the logs are empty
  provision --yes >/dev/null
  forget
}
edit() { # edit FILE JQ-PROGRAM: somebody changed it in Azure
  jq "$2" "$1" >"$1.new" && mv "$1.new" "$1"
}
call() { grep -F -- "az $1 " "$STUB_DIR/argv.log"; }
source_of() { jq -r --arg n "$1" '.[] | select(.name == $n) | .sourceAddressPrefix' "$G/rules.json"; }

render() {
  R=$BATS_TEST_TMPDIR/rendered.yaml
  provision --render "$R" >/dev/null
}
# file PATH: the content of a write_files entry, decoded as cloud-init does.
file() {
  python3 -c 'import base64, sys, yaml
for f in yaml.safe_load(open(sys.argv[1]))["write_files"]:
    if f["path"] == sys.argv[2]:
        c = f["content"]
        sys.stdout.buffer.write(base64.b64decode(c) if f.get("encoding") == "b64" else c.encode())' "$R" "$1"
}

# --- the cloud-init

@test "--render needs no Azure and leaves no placeholder" {
  unset SUBSCRIPTION ADMIN_SOURCE
  rm -r "$HOME/.ssh"
  R=$BATS_TEST_TMPDIR/rendered.yaml
  run provision --render "$R"
  passed
  says 'bytes'
  no_az
  absent -F '@@' "$R"
  absent '^## ' "$R"
  [ "$(head -n 1 "$R")" = '#cloud-config' ]
  python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$R"
}

@test "the rendered cloud-init is under 55000 bytes, where the warning starts" {
  render
  [ "$(wc -c <"$R")" -lt 55000 ]
}

@test "the rendered cloud-init contains no secret placeholder and the reconciler byte for byte" {
  render
  absent -iE 'password[^A-Za-z]*[:=]|SECRET_KEY|PRIVATE KEY|203\.0\.113' "$R"
  mkdir "$BATS_TEST_TMPDIR/x"
  file /usr/local/src/openkat/files.tar.xz >"$BATS_TEST_TMPDIR/files.tar.xz"
  tar -xJf "$BATS_TEST_TMPDIR/files.tar.xz" -C "$BATS_TEST_TMPDIR/x"
  local f n=0
  for f in reconciler/{reconcile.sh,install.sh,openkat-reconcile.service,openkat-reconcile.timer} \
    backup/{backup.sh,openkat-backup.service,openkat-backup.timer}; do
    cmp "$DIR/$f" "$BATS_TEST_TMPDIR/x/$f"
    n=$((n + 1))
  done
  [ "$(find "$BATS_TEST_TMPDIR/x" -type f | wc -l)" -eq "$n" ]
  # The checksum that the VM compares is that of this archive.
  file /usr/local/sbin/openkat-first-boot |
    grep -qF "$(sha256sum <"$BATS_TEST_TMPDIR/files.tar.xz" | cut -d' ' -f1)  "
}

@test "the same files give the same bytes, whatever their times and modes in the checkout" {
  render
  cp -r "$DIR" "$BATS_TEST_TMPDIR/copy"
  find "$BATS_TEST_TMPDIR/copy" -type f -exec touch -d 2001-02-03 {} + -exec chmod g+w,o-r {} +
  TAR_OPTIONS=--mtime=@5 XZ_OPT=-0 bash "$BATS_TEST_TMPDIR/copy/provision/provision.sh" --render "$BATS_TEST_TMPDIR/again.yaml"
  cmp "$R" "$BATS_TEST_TMPDIR/again.yaml"
}

@test "a cloud-init above 60000 bytes is refused, and from 55000 it warns" {
  grow 10500
  run bash "$BATS_TEST_TMPDIR/copy/provision/provision.sh" --render "$BATS_TEST_TMPDIR/r.yaml"
  passed
  says 'close to the limit'
  local n
  n=$(wc -c <"$BATS_TEST_TMPDIR/r.yaml")
  [ "$n" -ge 55000 ] && [ "$n" -le 60000 ]
  grow 15000
  run bash "$BATS_TEST_TMPDIR/copy/provision/provision.sh" --render "$BATS_TEST_TMPDIR/r.yaml"
  failed
  says 'the limit here is 60000'
}

@test "what is unpacked installs with install.sh and ends on hold" {
  render
  local x=$BATS_TEST_TMPDIR/x bin=$BATS_TEST_TMPDIR/bin t
  mkdir -p "$x" "$bin"
  file /usr/local/src/openkat/files.tar.xz | tar -xJf - -C "$x" --no-same-owner
  cp "$DIR"/reconciler/test/install-stubs/* "$bin/"
  for t in docker jq git curl flock; do
    printf '#!/bin/sh\nexit 1\n' >"$bin/$t"
    chmod 0755 "$bin/$t"
  done
  export OKAT_PREFIX=$BATS_TEST_TMPDIR/root
  mkdir -p "$OKAT_PREFIX/opt/openkat/backups"
  PATH=$bin:/usr/bin:/bin run sh "$x/reconciler/install.sh"
  passed
  [ "$(cat "$OKAT_PREFIX/opt/openkat/hold")" = 'waiting for secrets' ]
  cmp "$DIR/reconciler/reconcile.sh" "$OKAT_PREFIX/usr/local/lib/openkat/reconcile.sh"
  cmp "$DIR/backup/backup.sh" "$OKAT_PREFIX/usr/local/lib/openkat/backup.sh"
  grep -q 'enable --now openkat-reconcile.timer openkat-backup.timer' "$STUB_DIR/calls.log"
}

@test "no disk with a file system is formatted, and nothing starts without the data disk" {
  render
  python3 -c 'import sys, yaml
c = yaml.safe_load(open(sys.argv[1]))
disk = "/dev/disk/azure/scsi1/lun0"
assert c["disk_setup"] == {disk: {"table_type": "gpt", "layout": True, "overwrite": False}}
(fs,) = c["fs_setup"]
assert fs["device"] == disk and fs["overwrite"] is False
assert fs["partition"] == "any", "cloud-init formats with a number or none"
assert "replace_fs" not in fs and "cmd" not in fs
m = {x[1]: x for x in c["mounts"]}
assert m["/srv/openkat-data"][0] == disk + "-part1"
assert m["/opt/openkat/backups"][0] == "/srv/openkat-data/backups"
assert m["/var/lib/containerd"][0] == "/srv/openkat-data/containerd"
assert all("nofail" in x[3].split(",") for x in m.values()), "no SSH without the disk"
assert c["ssh_pwauth"] is False' "$R"
  file /etc/docker/daemon.json | jq -e '."data-root" == "/srv/openkat-data/docker"'
  file /etc/systemd/system/docker.service.d/openkat-data.conf | grep -qx 'RequiresMountsFor=/srv/openkat-data /var/lib/containerd'
  file /etc/systemd/system/containerd.service.d/openkat-data.conf | grep -qx 'RequiresMountsFor=/var/lib/containerd'
  grep -qx 'RequiresMountsFor=/opt/openkat/backups' "$DIR/reconciler/openkat-reconcile.service"
  grep -qx 'RequiresMountsFor=/opt/openkat/backups' "$DIR/backup/openkat-backup.service"
  file /etc/apt/apt.conf.d/60openkat | grep -qx 'Unattended-Upgrade::Automatic-Reboot "false";'
}

@test "the first boot installs nothing when the data disk is not mounted, or the archive is damaged" {
  render
  local bin=$BATS_TEST_TMPDIR/bin t
  mkdir -p "$bin"
  for t in apt-get curl systemctl docker mount; do
    printf '#!/bin/sh\necho "%s $*" >>"$STUB_DIR/boot.log"\nexit 1\n' "$t" >"$bin/$t"
  done
  printf '#!/bin/sh\necho 0\n' >"$bin/id"
  printf '#!/bin/sh\n[ -e "$STUB_DIR/mounted" ]\n' >"$bin/mountpoint"
  chmod 0755 "$bin"/*
  file /usr/local/sbin/openkat-first-boot | sed "s|/usr/local/src/openkat|$BATS_TEST_TMPDIR/src|; s|/srv/openkat-data|$BATS_TEST_TMPDIR/data|" >"$BATS_TEST_TMPDIR/boot"
  sh -n "$BATS_TEST_TMPDIR/boot"
  PATH=$bin:$PATH run sh "$BATS_TEST_TMPDIR/boot"
  failed
  says 'the data disk is not mounted'
  says 'Solve this, then run: sudo openkat-first-boot'
  [ "$(cat "$STUB_DIR/boot.log")" = "mount $BATS_TEST_TMPDIR/data" ]
  touch "$STUB_DIR/mounted"
  mkdir "$BATS_TEST_TMPDIR/src"
  echo damaged >"$BATS_TEST_TMPDIR/src/files.tar.xz"
  PATH=$bin:$PATH run sh "$BATS_TEST_TMPDIR/boot"
  failed
  says 'is damaged'
  absent -E '^(apt-get|curl|docker)' "$STUB_DIR/boot.log"
}

# first_boot: the script of the first boot, with its paths under $BATS_TEST_TMPDIR,
# up to the point where it installs packages: apt-get fails.
first_boot() {
  local bin=$BATS_TEST_TMPDIR/bin t=$BATS_TEST_TMPDIR
  if [ ! -d "$bin" ]; then
    render
    mkdir -p "$bin" "$t/src"
    printf '#!/bin/sh\necho "apt-get $*" >>"$STUB_DIR/boot.log"\nexit 1\n' >"$bin/apt-get"
    printf '#!/bin/sh\necho 0\n' >"$bin/id"
    printf '#!/bin/sh\nexit 0\n' >"$bin/mountpoint"
    chmod 0755 "$bin"/*
    file /usr/local/src/openkat/files.tar.xz >"$t/src/files.tar.xz"
    file /usr/local/sbin/openkat-first-boot |
      sed "s|/usr/local/src/openkat|$t/src|; s|/srv/openkat-data|$t/data|; s|/opt/openkat|$t/opt|g; s|/usr/bin/dockerd|$t/dockerd|g" >"$t/boot"
  fi
  rm -f "$STUB_DIR/boot.log"
  PATH=$bin:$PATH run sh "$t/boot"
  failed
  grep -q '^apt-get' "$STUB_DIR/boot.log"
}

@test "the first boot with a disk that was used before holds with a reason of its own" {
  local t=$BATS_TEST_TMPDIR
  mkdir -p "$t/data/docker/containers/abc" "$t/opt"
  first_boot
  [ "$(cat "$t/opt/hold")" = 'used data disk: do not send secrets, see the README, "The old disk on a new VM"' ]
  [ ! -e "$t/data/docker/containers" ]
  # Run again after it stopped, also with Docker there: the reason stays.
  first_boot
  printf '#!/bin/sh\n' >"$t/dockerd"
  chmod 0755 "$t/dockerd"
  first_boot
  grep -q '^used data disk' "$t/opt/hold"
  # That of a person is not replaced.
  rm "$t/dockerd"
  echo 'a person' >"$t/opt/hold"
  first_boot
  [ "$(cat "$t/opt/hold")" = 'a person' ]
  # install.sh leaves it too.
  local x=$t/x bin=$t/bin2 c
  mkdir -p "$x" "$bin" "$t/root/opt/openkat/backups"
  echo 'used data disk' >"$t/root/opt/openkat/hold"
  tar -xJf "$t/src/files.tar.xz" -C "$x" --no-same-owner
  cp "$DIR"/reconciler/test/install-stubs/* "$bin/"
  for c in docker jq git curl flock; do
    printf '#!/bin/sh\nexit 1\n' >"$bin/$c"
    chmod 0755 "$bin/$c"
  done
  OKAT_PREFIX=$t/root PATH=$bin:/usr/bin:/bin run sh "$x/reconciler/install.sh"
  passed
  [ "$(cat "$t/root/opt/openkat/hold")" = 'used data disk' ]
}

@test "a new disk is not taken for a used one, also when the first boot stopped after Docker was there" {
  local t=$BATS_TEST_TMPDIR
  mkdir -p "$t/data" "$t/opt"
  first_boot
  [ ! -e "$t/opt/hold" ]
  mkdir -p "$t/data/docker/volumes"
  printf '#!/bin/sh\n' >"$t/dockerd"
  chmod 0755 "$t/dockerd"
  first_boot
  [ ! -e "$t/opt/hold" ]
}

# --- provision.sh: what it asks for

@test "provision.sh refuses without SUBSCRIPTION or ADMIN_SOURCE" {
  SUBSCRIPTION='' run provision --yes
  failed
  says 'SUBSCRIPTION is required'
  ADMIN_SOURCE='' run provision --yes
  failed
  says 'ADMIN_SOURCE is required'
  run provision --nonsense
  [ "$status" -eq 2 ]
  no_az
}

@test "an address is one public IPv4 address, for provision.sh and allow-my-ip.sh" {
  local a
  for a in '*' 0.0.0.0/0 0.0.0.0 Internet internet Any VirtualNetwork 203.0.113.0/24 203.0.113.7/31 203.0.113.7/0 \
    203.0.113.7-203.0.113.9 '203.0.113.7 203.0.113.8' 203.0.113.7,203.0.113.8 10.1.2.3 172.16.0.1 172.31.255.1 \
    192.168.1.5 127.0.0.1 169.254.1.1 100.64.0.1 100.127.9.9 192.0.0.5 198.18.0.1 224.0.0.1 255.255.255.255 \
    203.0.113 203.0.113.256 203.0.113.07 1.2.3.4.5 2001:db8::1 ' 203.0.113.7' $'203.0.113.7\n0.0.0.0/0' 203.0.113.7/32/32 @file; do
    ADMIN_SOURCE=$a run provision --yes
    [ "$status" -eq 1 ] || { echo "provision.sh took $a"; return 1; }
    says 'exactly one public IPv4 address'
    run allow "$a"
    [ "$status" -eq 1 ] || { echo "allow-my-ip.sh took $a"; return 1; }
    says 'exactly one public IPv4 address'
  done
  no_az
  for a in 172.15.0.1 172.32.0.1 100.63.0.1 100.128.0.1 192.169.0.1 9.9.9.9 223.255.255.1; do
    (. "$P/common.sh" && one_address "$a" && [ "$address" = "$a" ]) || { echo "refused $a"; return 1; }
  done
}

@test "the SSH key has to be one public key" {
  ADMIN_SSH_PUBLIC_KEY=$HOME/nothing run provision --yes
  failed
  says 'no SSH public key'
  ADMIN_SSH_PUBLIC_KEY=$HOME/.ssh/id_ed25519 run provision --yes
  failed
  says 'PRIVATE key'
  local content
  for content in 'ssh-ed25519 AAAAdamaged' 'hello' '' 'ssh-dss AAAA'; do
    printf '%s\n' "$content" >"$HOME/bad.pub"
    ADMIN_SSH_PUBLIC_KEY=$HOME/bad.pub run provision --yes
    failed
  done
  cat "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_ed25519.pub" >"$HOME/two.pub"
  ADMIN_SSH_PUBLIC_KEY=$HOME/two.pub run provision --yes
  failed
  says 'exactly one public key'
  no_az
}

@test "it says what it will make and where, and makes nothing without a yes" {
  local answer
  for answer in no y '' YES; do
    run provision <<<"$answer"
    failed
    says 'not confirmed. Nothing changed.'
  done
  run provision </dev/null
  failed
  says 'Subscription:   Fake Subscription'
  says 'Region:         westeurope'
  says 'Resource group: rg-openkat'
  says '+ VM vm-openkat (Standard_D4s_v5, Canonical:ubuntu-24_04-lts:server:latest)'
  says '+ data disk disk-openkat-data (128 GB, Premium SSD), empty'
  says 'port 443 open to 203.0.x.x only'
  no_writes
  run provision <<<yes
  passed
  [ -e "$G/vm/vm-openkat.json" ]
}

# --- provision.sh: what it makes

@test "443 and 22 take ADMIN_SOURCE, 80 takes *" {
  ADMIN_SOURCE=203.0.113.7/32 run provision --yes
  passed
  [ "$(jq -c 'map([.name, .priority, .destinationPortRange, .sourceAddressPrefix, .direction, .access, .protocol])' "$G/rules.json")" = \
    '[["allow-http",100,"80","*","Inbound","Allow","Tcp"],["allow-https",110,"443","203.0.113.7","Inbound","Allow","Tcp"],["allow-ssh-admin",120,"22","203.0.113.7","Inbound","Allow","Tcp"]]' ]
  # They were there before the VM was.
  cmp "$G/rules.json" "$STUB_DIR/rules_at_vm_create.json"
}

@test "the first run makes everything, the network rules before the address and the VM" {
  run provision --yes
  passed
  says 'Done: everything exists.'
  says 'Public IP: 203.0.113.77'
  silent_on 'Different from'
  not_wrong
  [ "$(cat "$STUB_DIR/writes.log")" = "$(printf '%s\n' 'group create rg-openkat' 'network nsg create nsg-openkat' \
    'network nsg rule create allow-http' 'network nsg rule create allow-https' 'network nsg rule create allow-ssh-admin' \
    'network vnet create vnet-openkat' 'network public-ip create pip-openkat' 'disk create disk-openkat-data' \
    'vm create vm-openkat' 'backup vault create rsv-openkat' 'backup protection enable-for-vm vm-openkat')" ]
  local vm
  vm=$(call 'vm create')
  for want in '--size Standard_D4s_v5' '--authentication-type ssh' '--ssh-key-type Ed25519' "--nsg ''" \
    '--attach-data-disks disk-openkat-data' '--data-disk-delete-option Detach' 'cloudinit-sha256=' \
    '/virtualNetworks/vnet-openkat/subnets/snet-openkat ' '/publicIPAddresses/pip-openkat '; do
    [[ $vm == *"$want"* ]] || { echo "no $want in $vm"; return 1; }
  done
  [[ $vm != *--zone* && $vm != *--vnet-name* ]]
  # The rules reach the VM through its subnet.
  jq -e '.subnets[0].networkSecurityGroup.id | endswith("/nsg-openkat")' "$STUB_DIR/vnet_at_vm_create.json"
  call 'network vnet create' | grep -F -- '--address-prefixes 10.30.0.0/24' | grep -F -- '--subnet-prefixes 10.30.0.0/27' | grep -qF -- '--network-security-group nsg-openkat'
  call 'network public-ip create' | grep -F -- '--sku Standard' | grep -qF -- '--allocation-method Static'
  call 'disk create' | grep -F -- '--size-gb 128' | grep -qF -- '--sku Premium_LRS'
  call 'backup protection enable-for-vm' | grep -qF -- '--policy-name DefaultPolicy'
  render
  cmp "$R" "$STUB_DIR/custom-data"
}

@test "the subscription id, the address and the e-mail of the key are not shown or left behind" {
  run provision --yes
  passed
  silent_on "$TEST_SUBSCRIPTION"
  silent_on 00000000-1111-2222-3333-444444444444
  absent -rF example.invalid "$STUB_DIR"
  absent -F 203.0.113.7 <(sed 's/203\.0\.113\.77//g' "$STUB_DIR/custom-data")
  [ -z "$(ls -A "$TMPDIR")" ]
  forget
  rm -r "$G/vm"
  edit "$G/disk/disk-openkat-data.json" '.managedBy = null'
  printf 'ERROR: account owner@example.invalid of /subscriptions/00000000-1111-2222-3333-444444444444 and %s from 203.0.113.7\n' "$TEST_SUBSCRIPTION" >"$STUB_DIR/fail_vm_create"
  run provision --yes
  failed
  says 'could not make VM vm-openkat'
  says '***'
  silent_on 00000000-1111
  silent_on "$TEST_SUBSCRIPTION"
  silent_on example.invalid
  silent_on 'from 203.0.113.7'
}

# --- provision.sh: a second run

@test "a second run creates nothing" {
  made
  run provision
  passed
  says 'Nothing to make. Nothing changed.'
  silent_on 'Different from'
  no_writes
}

@test "a run that stopped halfway goes on where it stopped" {
  echo 'ERROR: (QuotaExceeded) no cores' >"$STUB_DIR/fail_vm_create"
  run provision --yes
  failed
  says 'QuotaExceeded'
  rm "$STUB_DIR/fail_vm_create"
  forget
  run provision --yes
  passed
  [ "$(cat "$STUB_DIR/writes.log")" = "$(printf '%s\n' 'vm create vm-openkat' 'backup vault create rsv-openkat' 'backup protection enable-for-vm vm-openkat')" ]
  not_wrong
  # This run cannot know that the disk is empty; the VM does, and both ways are named.
  says 'sudo cat /opt/openkat/hold'
  says '"The old disk on a new VM"'
  says 'only when it says: waiting for secrets'
}

@test "the next step is to send the secrets only when this run made the data disk" {
  run provision --yes
  passed
  says 'Next: deployment/openkat/owner.sh send secrets'
  silent_on 'The old disk on a new VM'
  # An old disk, and a run that stops after the VM is there: the one after it does not
  # make the VM, and does not say anything else.
  rm -r "$G/vm" "$G/protected"
  edit "$G/disk/disk-openkat-data.json" '.managedBy = null'
  echo 'ERROR: (Busy) try later' >"$STUB_DIR/fail_backup_protection_enable-for-vm"
  run provision --yes
  failed
  rm "$STUB_DIR/fail_backup_protection_enable-for-vm"
  run provision --yes
  passed
  silent_on 'Next: deployment/openkat/owner.sh send secrets'
  says '"The old disk on a new VM"'
}

@test "when Azure cannot be read nothing is taken for missing" {
  made
  local f n=0
  for f in group_show network_nsg_show network_nsg_rule_list network_vnet_show network_public-ip_show disk_show vm_show \
    network_nic_show backup_vault_show backup_policy_show backup_protection_check-vm account_show; do
    echo 'ERROR: Failed to establish a new connection' >"$STUB_DIR/fail_$f"
    run provision --yes
    failed
    says 'could not look at'
    rm "$STUB_DIR/fail_$f"
    n=$((n + 1))
  done
  [ "$n" -eq 12 ]
  # Exit code 3 alone is not enough: this one is about the subscription.
  echo "ERROR: (SubscriptionNotFound) The subscription 'x' could not be found." >"$STUB_DIR/fail_vm_show"
  echo 3 >"$STUB_DIR/rc_vm_show"
  run provision --yes
  failed
  says 'could not look at the VM'
  # Nor are the words alone: a name server that does not answer says them too.
  echo 'ERROR: Name or service not found' >"$STUB_DIR/fail_vm_show"
  echo 1 >"$STUB_DIR/rc_vm_show"
  run provision --yes
  failed
  says 'could not look at the VM'
  rm "$STUB_DIR/fail_vm_show"
  echo "ERROR: AADSTS70043: The refresh token has expired. Run az login" >"$STUB_DIR/fail_disk_show"
  run provision --yes
  failed
  says 'not signed in'
  no_writes
}

@test "a second run reports what differs and does not change it" {
  made
  edit "$G/rules.json" 'map(if .name == "allow-https" then .sourceAddressPrefix = "*" else . end)
    | map(if .name == "allow-ssh-admin" then .destinationPortRange = "22-3389" else . end)
    + [{name: "surprise", priority: 200, direction: "Inbound", access: "Allow", protocol: "*", sourceAddressPrefix: "*", destinationPortRange: "*", destinationAddressPrefix: "*"}]'
  edit "$G/vm/vm-openkat.json" '.hardwareProfile.vmSize = "Standard_D2s_v5" | .tags["cloudinit-sha256"] = "0"
    | .storageProfile.dataDisks[0].deleteOption = "Delete"'
  edit "$G/disk/disk-openkat-data.json" '.diskSizeGB = 256'
  edit "$G/vnet/vnet-openkat.json" '.subnets[0].networkSecurityGroup = null'
  echo 7 >"$STUB_DIR/retention"
  cp -r "$G" "$BATS_TEST_TMPDIR/before"
  run provision --yes
  passed
  says 'NSG rule allow-https lets in *, not your ADMIN_SOURCE 203.0.x.x'
  says 'allow-my-ip.sh'
  says 'NSG rule allow-ssh-admin: it is Inbound Allow tcp port 22-3389'
  says 'rule surprise'
  says 'size of vm-openkat: it is Standard_D2s_v5'
  says 'WOULD BE DELETED TOGETHER WITH THE VM'
  says 'made with another version of the files'
  says 'it is 256 GB'
  says 'network security group on snet-openkat: it is empty'
  says 'keeps a back-up: it is 7, expected 30'
  no_writes
  diff -r "$G" "$BATS_TEST_TMPDIR/before"
}

@test "a VM that is made again gets the old data disk, and no new one" {
  made
  rm -r "$G/vm" "$G/protected"
  edit "$G/disk/disk-openkat-data.json" '.managedBy = null | .mark = "the old disk"'
  run provision --yes
  passed
  says 'Its data stays: nothing is formatted'
  silent_on 'Next: deployment/openkat/owner.sh send secrets'
  says 'The data disk disk-openkat-data was there before this run'
  says '"The old disk on a new VM"'
  [ "$(cat "$STUB_DIR/writes.log")" = "$(printf '%s\n' 'vm create vm-openkat' 'backup protection enable-for-vm vm-openkat')" ]
  [ "$(jq -r .mark "$G/disk/disk-openkat-data.json")" = 'the old disk' ]
}

@test "a data disk in use by another VM, or gone while the VM is there, is not replaced" {
  made
  mv "$G/vm" "$BATS_TEST_TMPDIR/vm"
  edit "$G/disk/disk-openkat-data.json" '.managedBy = "/x/virtualMachines/vm-other"'
  run provision --yes
  failed
  says 'in use by another VM (vm-other)'
  mv "$BATS_TEST_TMPDIR/vm" "$G/vm"
  rm "$G/disk/disk-openkat-data.json"
  run provision --yes
  passed
  says 'THE DATA DISK disk-openkat-data DOES NOT EXIST'
  no_writes
}

@test "no VM is made behind rules that let others in" {
  made
  rm -r "$G/vm"
  edit "$G/disk/disk-openkat-data.json" '.managedBy = null'
  edit "$G/rules.json" 'map(if .name == "allow-https" then .sourceAddressPrefix = "" | .sourceAddressPrefixes = ["203.0.113.7", "198.51.100.0/24"] else . end)'
  run provision --yes
  failed
  says 'lets in 198.51.x.x/24 203.0.x.x'
  says 'no VM is made'
  no_writes
}

@test "a create that says it went well, but made nothing, is not called done" {
  touch "$STUB_DIR/ignore_backup_protection_enable-for-vm"
  run provision --yes
  failed
  says 'not found: protection'
}

@test "after the yes it looks again, and stops when something changed" {
  local out=$BATS_TEST_TMPDIR/out rc=0
  # shellcheck disable=SC2094 # it waits for the question in the output
  provision < <(answer_after "$out" 'az group create --name rg-openkat --location x --tags openkat-deploy=provision --subscription "$SUBSCRIPTION" --output none; forget') >"$out" 2>&1 || rc=$?
  output=$(cat "$out")
  [ "$rc" -eq 1 ]
  says 'changed while you were reading'
  no_writes
}

@test "a subnet that lost its NSG stops the VM, also when the NSG itself is gone" {
  made
  rm -r "$G/vm"
  edit "$G/disk/disk-openkat-data.json" '.managedBy = null'
  edit "$G/vnet/vnet-openkat.json" '.subnets[0].networkSecurityGroup = null'
  run provision --yes
  failed
  says 'no VM is made'
  rm -r "$G/nsg"
  run provision --yes
  failed
  says 'no VM is made'
  no_writes
}

@test "a rule that changes while it makes things stops the VM" {
  # A colleague opens 443 while the disk is being made.
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '%s\n' '#!/bin/bash' '"$REAL_AZ" "$@" || exit' 'if [ "$1 $2" = "disk create" ]; then' \
    '  f=$STUB_DIR/azure/rg-openkat/rules.json' \
    '  jq "map(if .name == \"allow-https\" then .sourceAddressPrefix = \"*\" else . end)" "$f" >"$f.x" && mv "$f.x" "$f"' 'fi' >"$BATS_TEST_TMPDIR/bin/az"
  chmod 755 "$BATS_TEST_TMPDIR/bin/az"
  REAL_AZ=$BATS_TEST_DIRNAME/provision-stubs/az PATH=$BATS_TEST_TMPDIR/bin:$PATH run provision --yes
  failed
  says 'lets in *'
  says 'no VM is made'
  [ ! -e "$G/vm" ]
}

@test "a VM that appears while it makes things is not touched" {
  made
  # Everything is right but the disk and the VM; both come back while it runs.
  mv "$G/vm/vm-openkat.json" "$BATS_TEST_TMPDIR/vm"
  rm "$G/disk/disk-openkat-data.json"
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '%s\n' '#!/bin/bash' '"$REAL_AZ" "$@" || exit' \
    "if [ \"\$1 \$2\" = 'disk create' ]; then cp '$BATS_TEST_TMPDIR/vm' '$G/vm/vm-openkat.json'; fi" >"$BATS_TEST_TMPDIR/bin/az"
  chmod 755 "$BATS_TEST_TMPDIR/bin/az"
  REAL_AZ=$BATS_TEST_DIRNAME/provision-stubs/az PATH=$BATS_TEST_TMPDIR/bin:$PATH run provision --yes
  failed
  says 'vm-openkat exists by now'
  absent 'vm create' "$STUB_DIR/writes.log"
  not_wrong
}

@test "a check that fails by itself stops provision.sh" {
  made
  local text
  # Of the rules as a whole, of one rule (else it looks missing), of the disk.
  for text in ARGS.positional sourceApplicationSecurityGroups .deleteOption; do
    jq_fails "$text"
    run without_jq provision --yes
    [ "$status" -ne 0 ] || { echo "$text: $output"; return 1; }
    silent_on 'Nothing to make'
    no_writes
  done
}

@test "files of which git cannot tell the state are not called those of a commit" {
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '%s\n' '#!/bin/bash' 'case "$*" in *rev-parse*) echo abc1234 ;; *) exit 128 ;; esac' >"$BATS_TEST_TMPDIR/bin/git"
  chmod 755 "$BATS_TEST_TMPDIR/bin/git"
  PATH=$BATS_TEST_TMPDIR/bin:$PATH run provision --yes
  passed
  silent_on 'are those of commit'
}

@test "another NSG, subnet or address on the interface of the VM is reported" {
  made
  local n=$G/nic/vm-openkatVMNic.json change
  cp "$n" "$BATS_TEST_TMPDIR/nic"
  for change in '.networkSecurityGroup = {id: "/subscriptions/00000000-1111-2222-3333-444444444444/resourceGroups/rg-x/providers/y/z/nsg-x"}|network security group on the interface of vm-openkat: it is rg-x/nsg-x' \
    '.ipConfigurations[0].subnet.id = "/s/x/resourceGroups/rg-x/p/y/virtualNetworks/v/subnets/other"|subnet of vm-openkat: it is rg-x/v/other' \
    '.ipConfigurations[0].publicIPAddress = null|public IP of vm-openkat: it is empty' \
    '.ipConfigurations += [{}]|more than one address'; do
    cp "$BATS_TEST_TMPDIR/nic" "$n"
    edit "$n" "${change%|*}"
    run provision --yes
    passed
    says "${change##*|}"
    silent_on 00000000-1111
  done
  cp "$BATS_TEST_TMPDIR/nic" "$n"
  edit "$G/vm/vm-openkat.json" '.networkProfile.networkInterfaces += [{id: "/x"}]'
  run provision --yes
  says 'more than one network interface'
  no_writes
}

@test "another retention of the vault is reported, and does not stop a VM" {
  made
  rm -r "$G/vm" "$G/protected"
  edit "$G/disk/disk-openkat-data.json" '.managedBy = null'
  echo 7 >"$STUB_DIR/retention"
  run provision --yes
  passed
  says 'keeps a back-up: it is 7, expected 30'
  [ -e "$G/vm/vm-openkat.json" ]
}

@test "another version of xz does not look like other files for the VM" {
  made
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexec %s -1\n' "$(command -v xz)" >"$BATS_TEST_TMPDIR/bin/xz"
  chmod 755 "$BATS_TEST_TMPDIR/bin/xz"
  PATH=$BATS_TEST_TMPDIR/bin:$PATH run provision --yes
  passed
  silent_on 'Different from'
}

@test "the end says how to go on when the first boot stopped" {
  run provision --yes
  passed
  says 'sudo openkat-first-boot'
}

@test "the owner's address is whole on a terminal only" {
  run provision --yes
  passed
  absent -F 203.0.113.7 <(echo "${output//203.0.113.77/}") # without that of the VM
  run on_terminal bash "$P/provision.sh"
  silent_on x.x
  run on_terminal bash "$P/allow-my-ip.sh" --yes 198.51.100.9
  says 'allow-https: old 203.0.113.7, new 198.51.100.9'
  says 'ok: allow-https lets in 198.51.100.9 only'
  run provision
  says 'lets in 198.51.x.x, not your ADMIN_SOURCE 203.0.x.x'
  silent_on 198.51.100
  run allow --yes 203.0.113.8
  passed
  silent_on 198.51.100
  silent_on 203.0.113
}

@test "the owner's address is not whole when only the messages go to a file" {
  made
  echo 'ERROR: broken' >"$STUB_DIR/fail_network_nsg_rule_update.allow-https"
  local err=$BATS_TEST_TMPDIR/err
  run on_terminal bash -c "bash '$P/allow-my-ip.sh' --yes 198.51.100.9 2>'$err'"
  says 'old 203.0.x.x, new 198.51.x.x'
  grep -qF 'still lets in 203.0.x.x' "$err"
  absent -E '203\.0\.113|198\.51\.100' "$err"
}

@test "an old address in a message of az is not whole" {
  made
  echo 'ERROR: rule allow-https has 203.0.113.7 and 203.0.113.0/24, wanted 198.51.100.9' >"$STUB_DIR/fail_network_nsg_rule_update.allow-https"
  run allow --yes 198.51.100.9
  failed
  says 'rule allow-https has 203.0.x.x and 203.0.x.x/24'
  silent_on 203.0.113
  silent_on 198.51.100
}

# --- the restore test beside the real one

@test "a name of a test without its own resource group is refused" {
  local v
  for v in VNET_NAME SUBNET_NAME NSG_NAME PUBLIC_IP_NAME VM_NAME DISK_NAME VAULT_NAME; do
    run env "$v=test-name" bash "$P/provision.sh" --yes
    failed
    says "$v is test-name, but RESOURCE_GROUP is that of the real OpenKAT"
    run env "$v=test-name" RESOURCE_GROUP=RG-OpenKAT bash "$P/provision.sh" --yes
    failed
  done
  BACKUP=no run provision --yes
  failed
  says 'not made without Azure Backup'
  VM_NAME='@/etc/passwd' RESOURCE_GROUP=rg-test run provision --yes
  failed
  ADMIN_USER=openkat run provision --yes
  failed
  no_az
}

@test "a test in its own group leaves the real one alone, and has no back-up vault" {
  made
  cp -r "$G" "$BATS_TEST_TMPDIR/before"
  RESOURCE_GROUP=rg-openkat-restoretest run provision --yes
  passed
  says 'NOT the real OpenKAT'
  silent_on 'send secrets'
  says 'Do not use owner.sh for this VM: it always acts on the real OpenKAT'
  diff -r "$G" "$BATS_TEST_TMPDIR/before"
  absent -E 'create|enable' <(grep -v -- 'rg-openkat-restoretest' "$STUB_DIR/argv.log")
  absent 'az backup' "$STUB_DIR/argv.log"
  [ -e "$STUB_DIR/azure/rg-openkat-restoretest/vm/vm-openkat.json" ]
}

@test "a resource group that this script did not make is refused" {
  mkdir -p "$STUB_DIR/azure/rg-other"
  echo '{"name": "rg-other", "tags": null}' >"$STUB_DIR/azure/rg-other/group.json"
  RESOURCE_GROUP=rg-other run provision --yes
  failed
  says 'provision.sh did not make it'
  no_writes
}

# --- allow-my-ip.sh

@test "allow-my-ip.sh prints old and new and changes both rules" {
  made
  SUBSCRIPTION='' run allow --yes 198.51.100.9
  failed
  run allow
  [ "$status" -eq 2 ]
  no_az
  run allow --yes 198.51.100.9/32
  passed
  says 'allow-https: old 203.0.x.x, new 198.51.x.x'
  says 'allow-ssh-admin: old 203.0.x.x, new 198.51.x.x'
  says 'ok: allow-https lets in 198.51.x.x only'
  [ "$(source_of allow-https) $(source_of allow-ssh-admin) $(source_of allow-http)" = '198.51.100.9 198.51.100.9 *' ]
  forget
  run allow --yes 198.51.100.9
  passed
  no_writes
}

@test "allow-my-ip.sh says which rule it did not change" {
  made
  echo 'ERROR: conflict' >"$STUB_DIR/fail_network_nsg_rule_update.allow-https"
  run allow --yes 198.51.100.9
  failed
  says 'NOT CHANGED: allow-https still lets in 203.0.x.x'
  says 'ok: allow-ssh-admin lets in 198.51.x.x only'
  says 'not done: allow-https'
  rm "$STUB_DIR/fail_network_nsg_rule_update.allow-https"
  touch "$STUB_DIR/ignore_network_nsg_rule_update.allow-https"
  run allow --yes 198.51.100.9
  failed
  says 'NOT CHANGED: allow-https'
}

@test "allow-my-ip.sh asks before it writes" {
  made
  run allow 198.51.100.9 <<<no
  failed
  says 'new 198.51.x.x'
  says 'not confirmed. Nothing changed.'
  no_writes
  run allow 198.51.100.9 <<<yes
  passed
  [ "$(source_of allow-https)" = 198.51.100.9 ]
}

@test "allow-my-ip.sh does not say only when more is let in" {
  made
  cp "$G/rules.json" "$BATS_TEST_TMPDIR/rules"
  local change
  for change in '. + [{name: "surprise", priority: 200, direction: "Inbound", access: "Allow", protocol: "*", sourceAddressPrefix: "*", destinationPortRange: "443"}]|surprise' \
    'map(if .name == "allow-http" then .destinationPortRange = "80-443" else . end)|port 80-443' \
    'map(if .name == "allow-ssh-admin" then .destinationPortRange = "*" else . end)|port *'; do
    cp "$BATS_TEST_TMPDIR/rules" "$G/rules.json"
    edit "$G/rules.json" "${change%|*}"
    run allow --yes 198.51.100.9
    passed
    says "WARNING"
    says "${change##*|}"
    silent_on ' only'
  done
}

@test "allow-my-ip.sh says so when it could not check what else is let in" {
  made
  local text
  for text in ARGS.positional 'n allow-http '; do
    jq_fails "$text"
    run without_jq allow --yes 198.51.100.9
    passed
    says 'WARNING: could not check'
    says 'ok: allow-https lets in 198.51.x.x'
    silent_on ' only'
  done
}

@test "allow-my-ip.sh changes nothing when a rule is missing, or the names are mixed" {
  made
  NSG_NAME=nsg-test run allow --yes 198.51.100.9
  failed
  edit "$G/rules.json" 'map(select(.name != "allow-ssh-admin"))'
  run allow --yes 198.51.100.9
  failed
  says 'there is no rule allow-ssh-admin'
  no_writes
}

# --- cutover-dns.sh

@test "cutover-dns.sh creates the record, once" {
  made
  zone "[$(record @ NS '"NSRecords": []'), $(record keycloak A '"ARecords": [{"ipv4Address": "198.51.100.1"}]')]"
  run cutover --yes
  passed
  says 'old: none'
  says 'new: 203.0.113.77 (TTL 300)'
  [ "$(jq -c '.[] | select(.name == "openkat") | [.ARecords[0].ipv4Address, .TTL]' "$STUB_DIR/zone.json")" = '["203.0.113.77",300]' ]
  [ "$(jq length "$STUB_DIR/zone.json")" -eq 3 ]
  call 'network dns record-set a add-record' | grep -qF -- --if-none-match
  says 'sudo docker compose -p openkat restart caddy'
  forget
  run cutover --yes
  passed
  says 'there already. Nothing changed.'
  no_writes
}

@test "cutover-dns.sh asks before it writes" {
  made
  run cutover <<<no
  failed
  says 'new: 203.0.113.77 (TTL 300)'
  says 'not confirmed. Nothing changed.'
  no_writes
  run cutover <<<yes
  passed
  [ "$(jq length "$STUB_DIR/zone.json")" -eq 1 ]
}

@test "cutover-dns.sh refuses a record with another address" {
  made
  local r
  for r in '"ARecords": [{"ipv4Address": "198.51.100.1"}]' '"ARecords": [{"ipv4Address": "203.0.113.77"}, {"ipv4Address": "198.51.100.1"}]' \
    '"ARecords": [], "targetResource": {"id": "/x"}' '"ARecords": [{"ipv4Address": "203.0.113.77"}]'; do
    zone "[$(record openkat A "$r")]" # the last one has another TTL
    run cutover --yes
    failed
    says 'only creates'
  done
  says 'old: 203.0.113.77 (TTL 3600)'
  no_writes
}

@test "cutover-dns.sh refuses a CNAME, an AAAA and a delegation, and names a wildcard" {
  made
  local t
  for t in 'CNAME "CNAMERecord": {"cname": "x.example"}' 'AAAA "AAAARecords": [{"ipv6Address": "2001:db8::1"}]' 'NS "NSRecords": []'; do
    zone "[$(record openkat "${t%% *}" "${t#* }")]"
    run cutover --yes
    failed
    says "there is a ${t%% *} record openkat"
  done
  no_writes
  zone "[$(record '*' CNAME '"CNAMERecord": {"cname": "x.example"}')]"
  run cutover --yes
  passed
  says 'NOTE: until now the wildcard record * (CNAME)'
}

@test "a check that fails by itself stops cutover-dns.sh" {
  made
  jq_fails 't CNAME'
  run without_jq cutover --yes
  [ "$status" -ne 0 ]
  no_writes
  zone "[$(record openkat A '"ARecords": [{"ipv4Address": "203.0.113.77"}], "targetResource": {"id": "/x"}' | sed 's/3600/300/')]"
  jq_fails trafficManagementProfile
  run without_jq cutover --yes
  [ "$status" -ne 0 ]
  silent_on 'there already'
}

@test "cutover-dns.sh refuses when CAA keeps Let's Encrypt out" {
  made
  caa() { record "$1" CAA "\"caaRecords\": [$2]"; }
  tag() { printf '{"flags": %s, "tag": "%s", "value": "%s"}' "$1" "$2" "$3"; }
  local bad good
  for bad in "$(caa @ "$(tag 0 issue digicert.com)")" "$(caa @ "$(tag 0 issue ';')")" \
    "$(caa @ "$(tag 0 issue letsencrypt.org)"), $(caa openkat "$(tag 0 issue digicert.com)")" \
    "$(caa @ "$(tag 0 issue 'letsencrypt.org; validationmethods=dns-01')")" \
    "$(caa @ "$(tag 0 issue 'letsencrypt.org; accounturi=https://x.example/1')")" \
    "$(caa @ "$(tag 0 issue letsencrypt.org), $(tag 128 future x)")"; do
    zone "[$bad]"
    run cutover --yes
    failed
    says 'does not let letsencrypt.org'
  done
  no_writes
  for good in "$(caa @ "$(tag 0 issue digicert.com), $(tag 0 issue letsencrypt.org)")" "$(caa @ "$(tag 0 iodef mailto:x)")" \
    "$(caa openkat "$(tag 0 issue 'LetsEncrypt.org; validationmethods=http-01,dns-01')"), $(caa @ "$(tag 0 issue digicert.com)")" \
    "$(caa other "$(tag 0 issue digicert.com)")"; do
    zone "[$good]"
    run cutover --yes
    passed
  done
}

@test "cutover-dns.sh refuses the address of a test, or one that no VM has" {
  made
  RESOURCE_GROUP=rg-openkat-restoretest run cutover --yes
  failed
  PUBLIC_IP_NAME=pip-test run cutover --yes
  failed
  no_az
  edit "$G/ip/pip-openkat.json" 'del(.ipConfiguration)'
  run cutover --yes
  failed
  says 'no VM uses the public IP'
  no_writes
}

@test "no script holds a here-document or asks an outside service" {
  absent -nE '<<-?["'"'"' ]?[A-Z]' "$P"/*
  absent -nE '(curl|wget|dig|nslookup) ' "$P"/*.sh
}
