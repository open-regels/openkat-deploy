# OpenKAT for IOU

[![CI](https://github.com/open-regels/openkat-deploy/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/open-regels/openkat-deploy/actions/workflows/ci.yml)
[![Supply-chain audit](https://github.com/open-regels/openkat-deploy/actions/workflows/zizmor.yml/badge.svg?branch=main)](https://github.com/open-regels/openkat-deploy/actions/workflows/zizmor.yml)
[![Semgrep](https://github.com/open-regels/openkat-deploy/actions/workflows/semgrep.yml/badge.svg?branch=main)](https://github.com/open-regels/openkat-deploy/actions/workflows/semgrep.yml)

OpenKAT scans the primary IOU components for known weaknesses. It runs on a VM of its
own in Azure, at `https://openkat.open-regels.nl`. This repository holds everything that
runs there. This page is the runbook: what to do, in which order, and what to do when
something is wrong.

**A merge to `main` is a deployment.** The VM looks at `main` every two minutes and
installs what changed. Nobody connects to the VM to deploy.

| Read | For |
| --- | --- |
| this page | going live, upgrading, looking, recovering, back-ups, maintenance |
| [SCOPE.md](SCOPE.md) | which hosts may be scanned |
| [SECURITY-PIPELINE.md](SECURITY-PIPELINE.md) | the checks on this repository |
| [the design](docs/superpowers/specs/2026-11-29-openkat-vm-design.md) | why it is built this way |

- [What runs where](#what-runs-where)
- [Before you start](#before-you-start)
- [Going live](#going-live)
- [Looking at OpenKAT before it has its address](#looking-at-openkat-before-it-has-its-address)
- [How is it doing?](#how-is-it-doing)
- [Upgrading](#upgrading)
- [Recovering after an image change](#recovering-after-an-image-change)
- [Other trouble](#other-trouble)
- [Back-ups](#back-ups)
- [The restore test](#the-restore-test)
- [Maintenance](#maintenance)

## What runs where

| Where | What |
| --- | --- |
| Azure, resource group `rg-openkat` | the VM `vm-openkat`, its data disk `disk-openkat-data`, its address `pip-openkat`, its firewall `nsg-openkat`, and the back-up vault `rsv-openkat` |
| the VM, `/opt/openkat` | the settings, the secrets (`.env`), the status and the hold file |
| the VM, `/srv/openkat-data` | the data disk: OpenKAT's data, the images and the back-ups |
| the VM, `openkat-reconcile.timer` | starts the **reconciler** every two minutes: the program that installs what is on `main` |
| the VM, `openkat-backup.timer` | starts the **nightly back-up** at 03:00 UTC |
| your computer | the scripts in `deployment/openkat/`: `owner.sh` and the ones in `provision/` |

Only your own address can open the site (port 443) and sign in to the VM (port 22).
Port 80 is open to everyone and answers "404": it is there for the certificate only.

The **hold file** is the pause button. While it is there, the reconciler installs nothing.
You set it with `owner.sh hold` and remove it with `owner.sh release`. The reconciler also
sets it itself, when a person has to look first.

## Before you start

You need Linux (or WSL on Windows) with `az`, `jq`, `curl`, `git`, `tar`, `xz` and an SSH
key in `~/.ssh/id_ed25519`.

Use `az` version 2.73.0 or later. The first deployment was done with 2.94. `az version` shows
yours, and `az upgrade` updates it. The VM has the security type `Standard`, not Trusted Launch.

Run every command for your own computer in the directory of this repository:

```
git clone https://github.com/open-regels/openkat-deploy.git
cd openkat-deploy
```

In each new terminal, first sign in and say which subscription to use. The scripts use two
names for it:

```
az login
export SUBSCRIPTION="<name of the Azure subscription>"
export OKAT_SUBSCRIPTION="$SUBSCRIPTION"
```

`az account list --output table` shows the names.

**The first time in a subscription**, switch on the Azure service for back-ups. Without it,
`provision.sh` cannot make the vault. It does no harm when it is on already:

```
az provider register --subscription "$SUBSCRIPTION" \
  --namespace Microsoft.RecoveryServices --wait
```

**Copying commands.** Copy them from this page on GitHub or from the file itself. A terminal can
break a long line in two, and then each half runs as a command of its own. When the prompt is
only `>`, press Ctrl-C and paste again.

To sign in to the VM, ask for its address and use it:

```
az network public-ip show --subscription "$SUBSCRIPTION" --resource-group rg-openkat --name pip-openkat --query ipAddress --output tsv
ssh openkatadmin@<address of the VM>
```

Below, **"on the VM"** means: after that `ssh` command. `exit` brings you back.

Text between `<` and `>` is for you to fill in. Leave the `<` and `>` out.

## Going live

Do these steps once, in this order. Do not go on when a step does not give the good result.

### 1. Merge

Merge the pull request with everything in it to `main`. The VM reads `main`, and
`owner.sh` runs the scripts of `main` on it. Then update your copy:

```
git checkout main
git pull
```

### 2. Make the VM

Look up your own public address, for example with your internet provider. Then:

```
ADMIN_SOURCE=<your address> bash deployment/openkat/provision/provision.sh
```

It shows the subscription and what it will make, and asks. Type `yes` only when the
subscription is the right one.

- **Good:** it says `Done: everything exists.`, the public IP of the VM, and what comes next.
- **Not good:** it says what went wrong. Solve that and run the same command again. It
  makes only what is missing, and never deletes or replaces anything.

Wait ten minutes for the VM to install itself. Then look:

```
ssh openkatadmin@<address of the VM> sudo cloud-init status --long
```

- **Good:** `status: done`.
- **Not good:** `status: error`. On the VM, `sudo tail -n 50 /var/log/cloud-init-output.log`
  says why. Solve it, and run `sudo openkat-first-boot` on the VM. After such a repair
  `cloud-init status` keeps saying `error`. Look at this file instead; when it exists, the
  installation is complete:

  ```
  ls /usr/local/src/openkat/done
  ```

### 3. Check the VM

On your own computer, run the command of step 2 once more.

- **Good:** `Nothing to make. Nothing changed.`, and no lines that begin with `!`.

On the VM:

```
for m in /srv/openkat-data /opt/openkat/backups /var/lib/containerd; do mountpoint "$m"; done
ls -l /dev/disk/azure/scsi1/
systemctl list-timers 'openkat-*'
sudo cat /opt/openkat/hold
jq . /opt/openkat/www/deploy-status.json
```

- **Good:** three times `is a mountpoint`; a line with `lun0`; two timers, and
  `openkat-reconcile.timer` has a time under `LAST`; the hold file says
  `waiting for secrets`; the status says `"state": "held"`.
- **The hold file starts with `used data disk`:** the disk is one of an earlier VM. Do not go on
  with step 4, but with [The old disk on a new VM](#the-old-disk-on-a-new-vm).

From another network, for example a phone with Wi-Fi off, neither of these may connect:
`https://<address of the VM>/` in a browser, and SSH to that address.

### 4. Make the secrets and start OpenKAT

```
bash deployment/openkat/owner.sh send secrets
```

This is the first time that `owner.sh` talks to the real Azure. Watch it, and keep what it
prints when something is odd.

- **Good:** `Done: OpenKAT's internal passwords are on the VM.` You never see them, and you
  do not need them.
- **Not good:** the lines above the last one say why. When it says that you can safely
  repeat the command, do that. When it says `STILL TO DO`, run the command it shows. When it
  says that there is data that needs the old `.env`, see
  [The old disk on a new VM](#the-old-disk-on-a-new-vm).

Then let it start:

```
bash deployment/openkat/owner.sh release
```

The first start gets about 10 GB of images and takes a while, up to half an hour. On the VM,
look now and then:

```
jq . /opt/openkat/www/deploy-status.json
```

- **Good:** `"state": "running"`.
- **Not good:** another state after half an hour. See [How is it doing?](#how-is-it-doing).

### 5. Make your account and sign in

Make a file for the password, outside this repository:

```
bash deployment/openkat/owner.sh generate ~/openkat-account
```

Open `~/openkat-account` in a text editor. Fill in your e-mail address and your name behind
the `=` signs, and save it. Then:

```
bash deployment/openkat/owner.sh send superuser ~/openkat-account
```

- **Good:** `Done: your OpenKAT account exists.`

Now sign in. The site has no address yet, so follow
[Looking at OpenKAT before it has its address](#looking-at-openkat-before-it-has-its-address).

1. Sign in with the e-mail address and the password from the file.
2. OpenKAT asks you to set up two-factor authentication. Scan the code with the
   authenticator app on your phone.
3. OpenKAT shows its welcome. Make one organisation: name `IOU`, code `iou`.
4. Read the indemnification statement and accept it. It says that you may scan what you
   enter.
5. At the page about your clearance level, choose **Skip onboarding**. The next pages would
   scan a first address, and the scope is not confirmed yet.

Put the password in your password manager, and delete the file: `rm ~/openkat-account`.

### 6. Give the site its address

```
bash deployment/openkat/provision/cutover-dns.sh
```

It shows the old and the new record and asks. It only creates: it never changes or deletes
a record.

- **Good:** `Done: the record exists.`

OpenKAT has asked for a certificate since step 4, in vain, and waits longer after each time, up to
a day. So let it ask again now. On the VM:

```
sudo docker compose -p openkat restart caddy
```

Wait five minutes. Then, on your own computer:

```
bash deployment/openkat/owner.sh check
```

- **Good:** `Done: every part is ok.` `none yet` for the nightly back-up is fine on the
  first day.
- **Not good:** see [How is it doing?](#how-is-it-doing). `no valid certificate (yet)`
  means: do the restart above once more and wait five minutes. When it stays, this shows why, on
  the VM: `sudo docker compose -p openkat logs --tail 50 caddy`.

Do what the last lines of `check` say: open the site on a phone with Wi-Fi off. You may not
get an answer.

### 7. Make one back-up of each kind

**The nightly back-up.** On the VM. OpenKAT is down for about a minute:

```
cd / && sudo -u openkat /usr/local/lib/openkat/backup.sh
```

- **Good:** `nightly back-up complete: /opt/openkat/backups/nightly/<date>`.

**The back-up in Azure.** On your own computer. Give a date about a month from now, as
day-month-year:

```
az backup protection backup-now --subscription "$SUBSCRIPTION" --resource-group rg-openkat --vault-name rsv-openkat --container-name vm-openkat --item-name vm-openkat --backup-management-type AzureIaasVM --retain-until <dd-mm-yyyy>
```

This can take hours; the first one took an hour. Azure can also have started one by itself. Then
this one says `Failed`, with "another backup operation is currently in progress": that is no
problem, wait for the other one. Then look at what it made:

```
az backup recoverypoint list --subscription "$SUBSCRIPTION" --resource-group rg-openkat --vault-name rsv-openkat --container-name vm-openkat --item-name vm-openkat --backup-management-type AzureIaasVM --query "[].{time:properties.recoveryPointTime, type:properties.recoveryPointType}" --output table
```

- **Good:** a line of today with the type `FileSystemConsistent`.
- **Not good:** `CrashConsistent`. The back-up exists, but the VM did not cooperate. Look at
  the back-up job in the Azure portal, under the vault `rsv-openkat`.

In the portal, open the vault `rsv-openkat`, then the back-up item `vm-openkat`. Check that
no disk is excluded.

The next morning, `owner.sh check` has to say that the nightly back-up is `complete`, with
the time of last night. That shows that the timer works.

### 8. Confirm the scope and start scanning

1. Look at each host in [SCOPE.md](SCOPE.md). Confirm it with a pull request that fills in
   the column `Confirmed`.
2. Make a file with the confirmed hosts, outside this repository, for example
   `~/openkat-hosts.csv`:

   ```
   name,network,clearance
   ttl.open-regels.nl,internet,1
   linkeddata.open-regels.nl,internet,1
   ```

   The last column is the clearance level that [SCOPE.md](SCOPE.md) allows: `1`, or at most `2`
   for a VM. **Not higher:** OpenKAT passes the level on to the address of the host, and most of
   our hosts share their address with others.
3. In OpenKAT, open **Objects** and choose **Upload CSV**. Take `Hostname` as the object type, and
   the file. Then look under **Objects**: every host is there once, with the right level and
   `Declared`.
4. Enter nothing else, and give no other object a clearance level.
5. Under **KAT-alogus**, start with these three plugins: **DNS records**, **DNSSEC** and **RPKI**.
   They only look things up, about the hosts themselves. Leave these off:
   - **DNS zone**, **Subfinder** and **CRT**: they look for more hosts in the whole zone, also
     outside the scope.
   - **Shodan**, **Shodan InternetDB**, **LeakIX** and **Censys**: they ask other companies about
     our addresses, and most of those addresses are shared with others.
6. The next day, look under **Objects** at the addresses (`IPAddressV4`, `IPAddressV6`) with
   level 2 or higher. Only the addresses of our VMs may be there. Is there another one? Set the
   host it belongs to back to L1.

**What the first findings mean** (v1.23.0, December 2026):

- **DNSSEC not enabled:** true for all of `open-regels.nl`, but the list is not complete. For a host
  that is an alias (`CNAME`) the plugin often fails or reports nothing. So no finding does not mean
  that DNSSEC is on. The same finding on a name server `ns…azure-dns…` is about Microsoft's zone.
- **Name server without IPv6:** can show up in the first hours, and goes away when OpenKAT has
  looked up the addresses.

### 9. Do the restore test

The deployment is done when [the restore test](#the-restore-test) has passed.

## Looking at OpenKAT before it has its address

Use this before DNS is set, and in the restore test. OpenKAT only answers to its own name,
so a plain tunnel is not enough: a small helper on the VM adds the name. The helper can only be
reached on the VM itself, so through the tunnel, and by OpenKAT's own services.

Sign in to the VM with a tunnel:

```
ssh -L 8080:127.0.0.1:8080 openkatadmin@<address of the VM>
```

In that window, on the VM, start the helper:

```
image=$(cat /opt/openkat/releases/*/compose.yml |
  awk '$1 == "image:" && $2 ~ /^caddy:/ { print $2; exit }')
sudo docker run --rm -it --network openkat_default \
  -p 127.0.0.1:8080:8080 "$image" \
  caddy reverse-proxy --from http://localhost:8080 --to rocky:8000 \
  --header-up "Host: openkat.open-regels.nl" \
  --header-up "Origin: https://openkat.open-regels.nl"
```

Leave the window open. In Chrome, Edge or Firefox on your own computer, open
`http://localhost:8080/en/login/`. Use `localhost`, not `127.0.0.1`: with that, signing in
does not work. Safari does not work either.

- **Good:** the sign-in page of OpenKAT.
- **Not good:** "502", or no page. OpenKAT is not up: look at the status on the VM.

When you are done, press Ctrl-C in the window, and type `exit`. Do not leave the helper running.

## How is it doing?

On your own computer:

```
bash deployment/openkat/owner.sh check
```

**When it says "no connection":** first try `ssh` to the VM.

- `ssh` does not answer either: your address has probably changed. See
  [Your address changed](#your-address-changed).
- `ssh` works: OpenKAT is down. The status page is part of the site, so it is down too.
  `check` cannot know this, and names your address first. Read the status on the VM.

**On the VM** you can always read the status and the messages of the last runs:

```
jq . /opt/openkat/www/deploy-status.json
sudo journalctl -u openkat-reconcile.service -n 100 --no-pager
sudo journalctl -u openkat-backup.service -n 100 --no-pager
sudo docker compose -p openkat ps -a
```

First look at `checked_at` in the status: the time (UTC) of the last run. More than ten
minutes ago means that an upgrade or a back-up is busy, or that the reconciler has stopped.
See [The status is old](#the-status-is-old).

### The states

| `state` | What it means | What to do |
| --- | --- | --- |
| `running` | What is on `main` runs and is healthy. | Nothing. Read `warning` when there is one. |
| `waiting` | Something is not ready yet, such as an image that could not be fetched. The VM tries again every two minutes. What ran before is left as it is. | Wait ten minutes. When it stays, read `warning`. |
| `held` | The hold file is there: nothing is installed. `hold_reason` says why. OpenKAT itself may run, or be stopped. | Was it your own hold? Go on with your work and release it. Else read `hold_reason` and the table below. |
| `failed` | A deployment or a repair did not work. The older version may still run, or OpenKAT is down. | Read `warning` and `last_attempt`, and see the table below. |
| `broken` | OpenKAT is down, or the site was open to others and could not be stopped. | Do this now: read `warning`, and see the table below. |

`last_attempt.result` says what came of the last deployment:

| `result` | What happened |
| --- | --- |
| `deployed` | It worked. |
| `restored` | It failed, and the version before it runs again. |
| `failed` | It failed, and nothing was put back. |
| `snapshot-failed` | The copy of the data that comes before an upgrade failed. Nothing was upgraded. |
| `reapply-failed` | OpenKAT became unhealthy, and starting it again did not help. The next run tries again. |

### The messages, and what to do

| `warning`, `hold_reason` or `last_attempt.error` says | What to do |
| --- | --- |
| `failed after an image change` or `may have changed the data` | [Recovering after an image change](#recovering-after-an-image-change). Do not release the hold first. |
| `the snapshot before release … failed` or `was cut off` | When it says `runs`, the old version is up. Solve the cause, often a full disk (`df -h /srv/openkat-data`), and release the hold. When it says `is down`: [Recovering after an image change](#recovering-after-an-image-change). When it says `tried once more next run` or `retried next run`, wait for that first. |
| `the site was open and has been stopped` | [The site was open](#the-site-was-open). |
| `the site was open and stopping it failed` or `may still be open` | [The site was open](#the-site-was-open), now. |
| `cannot be read by the reconciler` | `compose.yml` has a form that the reconciler does not accept. See [What is refused](#what-is-refused). |
| `would go back to an older` | See [What is refused](#what-is-refused). |
| `used data disk` | [The old disk on a new VM](#the-old-disk-on-a-new-vm). Do not release the hold first. |
| `would start other images than release` | A failed upgrade was not solved yet. [Recovering after an image change](#recovering-after-an-image-change). |
| `pull of the images of release … failed` or `fetch of main … failed` | The registry or GitHub does not answer. Wait: it is tried again. |
| `docker daemon not reachable` | On the VM: `sudo systemctl status docker`. See [The data disk is missing](#the-data-disk-is-missing). |
| `the nightly back-up of …`, `no nightly back-up since` | [When a back-up fails](#when-a-back-up-fails). |
| `the services that the nightly back-up stopped are not all up again` | Wait for the next run, which starts them. When it stays, read the messages of the last runs. |
| nothing: `failed` without a warning | The release on `main` failed earlier, and is not tried again by itself. Read `last_attempt.error`. Then see [After a failed deployment](#after-a-failed-deployment). |

### After a failed deployment

This is for `failed` when the hold file is **not** there. A release that failed is not tried
again until something changes. Choose one:

- **The release is wrong.** Merge a pull request with the fix, or one that undoes the change.
  The VM installs that by itself.
- **The cause was outside it**, and is gone. Take the release off the list of failed ones, on
  the VM. The release is the 12 characters under `target` in the status:

  ```
  cd / && sudo -u openkat /usr/local/lib/openkat/reconcile.sh retry <release>
  ```

  It prints nothing when it worked. The next run tries the release again.

`retry` and `adopt` wait up to 300 seconds for a run that is busy. A run can take two hours.
When they say `did nothing, try again`, wait and do that.

## Upgrading

A new version of OpenKAT is one pull request that changes `deployment/openkat/compose.yml`.
OpenKAT is down while it is installed, usually for some minutes. Scans that are busy are lost.

Renovate proposes new digests and patch versions. It never proposes a new minor or major
version of OpenKAT, PostgreSQL, XTDB or RabbitMQ. Look yourself at the
[releases of OpenKAT](https://github.com/SSC-ICT-Innovatie/nl-kat-coordination/releases).
Updates of images from `docker.underdark.nl` wait in the Dependency Dashboard (an issue in
this repository) under the pending checks, until you tick them.

### Before you merge

1. **The pull request** has the new tags and digests, and whatever the release changed in
   OpenKAT's own `docker-compose.release-example.yml`. The version is also in
   `deployment/openkat/test/compose.bats`.
2. **The check `smoke` is green.** It starts the new version for real and asks the three
   requests that the VM asks too:

   | Request | Expected |
   | --- | --- |
   | `/en/login/` | the sign-in page, with a field `auth-username` |
   | `/en/crisis-room/` | sends you to the sign-in page |
   | `/api/v1/__okat_probe__/` | "404", and not Django's debug page |

   When a new version renames that field, the VM takes the site for open: it stops it and
   sets the hold file. Then `reconcile.sh` has to change first. `smoke` is not a required
   check, so look at it yourself.
3. **There is room.** The VM first makes a copy of the data. The first time it cannot
   compare with an earlier copy, so look yourself, on the VM:

   ```
   df -h /srv/openkat-data
   sudo du -sh /srv/openkat-data/docker/volumes
   ```

   `Avail` has to be more than that second number plus 15 GB for the new images.
4. **It is not almost 03:00 UTC.** A deployment that is busy for more than 30 minutes at that
   time costs that night's back-up.
5. **The programs on the VM are up to date.** `owner.sh check` says so, behind `reconciler`.

### The upgrade

1. Pause:

   ```
   bash deployment/openkat/owner.sh hold "upgrade to <version>"
   ```

   A hold does not stop a run that is busy: that one finishes first. The output says so.
2. Merge the pull request.
3. Wait three minutes and run `bash deployment/openkat/owner.sh check`. **Good:** the state is
   `on hold` with your reason, and nothing else has failed.
4. Go:

   ```
   bash deployment/openkat/owner.sh release
   ```

5. OpenKAT goes down, so `check` says "no connection". Follow it on the VM:

   ```
   jq '{checked_at, state, warning}' /opt/openkat/www/deploy-status.json
   ```

   The status does not change while the run is busy. It takes minutes with little data, and
   can take two hours.
6. **Good:** `"state": "running"`. Run `check` once more and sign in.
7. **Not good:** `failed`, `held` or `broken`. See
   [The messages, and what to do](#the-messages-and-what-to-do).

**When a release is bad while it is on hold:** merge the fix first, then release. The other
way round, the VM starts with the bad one.

### What is refused

The reconciler refuses a release without starting it, and what runs stays up. The state is
`failed`, and `warning` says why.

- **A service with an image of its own data is gone, or a service uses `profiles:`.** The
  reconciler has to know the seven images that own data: the five of OpenKAT, PostgreSQL and
  XTDB. When OpenKAT drops one, or its compose file starts to use `profiles:`,
  `deployment/openkat/reconciler/reconcile.sh` has to change first, and has to be
  [installed again](#installing-the-reconciler-again).
- **An image that is not written out**, such as one with a variable.
- **An older version** of OpenKAT, PostgreSQL or XTDB. Going back means restoring the data
  too: [Recovering after an image change](#recovering-after-an-image-change).

## Recovering after an image change

Read this when an upgrade failed. The new version may have changed the data, and the old
version may not run on that. So the VM started nothing and set the hold file. You put the data
of before the upgrade back, with the version that wrote it.

**You lose what OpenKAT found since that copy was made.** Take your time: with the hold file
there, nothing gets worse.

Do everything in one SSH session **on the VM**. When it breaks off, start again at step 2; it
does no harm to do a step twice.

### Step 1. Stop the timers

```
sudo systemctl stop openkat-reconcile.timer openkat-backup.timer
systemctl is-active openkat-reconcile.service openkat-backup.service
sudo cat /opt/openkat/hold
```

- **Good:** two times `inactive`, and a reason in the hold file, often with the name of the
  snapshot.
- `activating` means that a run is busy. Wait and look again.
- There is no hold file: set it first, on your own computer, with
  `bash deployment/openkat/owner.sh hold "restoring"`.

### Step 2. Choose the copy

```
sudo ls -1 /opt/openkat/backups /opt/openkat/backups/nightly
```

Take the snapshot that the hold file names. It is a directory that starts with `pre-`. When
the hold file says `snapshot: none`, or that it is gone, take the newest nightly back-up from
before the upgrade. Fill in one of these two:

```
S=/opt/openkat/backups/<name that starts with pre->
S=/opt/openkat/backups/nightly/<date>
```

Then check it:

```
sudo sh -c 'cd "$1" && tail -n 5 postgres.sql | grep "cluster dump complete" && gzip -t xtdb-data.tgz bytes-data.tgz && echo GOOD' sh "$S"
R=$(sudo cat "$S/release")
echo "$R"
ls "/opt/openkat/releases/$R"
```

- **Good:** `GOOD`, 12 characters, and `Caddyfile  compose.yml  static`.
- **No `GOOD`:** this copy is damaged. Take another one.
- **`No such file or directory`** for the last command: first do
  [When the old release is not on the VM](#when-the-old-release-is-not-on-the-vm).

### Step 3. Put the data back

This removes the data that the failed upgrade left. The copy itself stays.

```
oc() { sudo docker compose -p openkat -f "/opt/openkat/releases/$R/compose.yml" --env-file /opt/openkat/.env "$@"; }
image=$(awk '$1 == "image:" && $2 ~ /^postgres:/ { print $2; exit }' "/opt/openkat/releases/$R/compose.yml")
oc down --remove-orphans
sudo docker volume rm openkat_postgres-data openkat_xtdb-data openkat_bytes-data
oc create
```

```
for v in xtdb-data bytes-data; do
  sudo docker run --rm --network none \
    -v "openkat_$v:/v" -v "$S:/in:ro" "$image" \
    tar -C /v -xzpf "/in/$v.tgz" && echo "$v is back"
done
oc up -d --wait postgres
```

```
sudo cat "$S/postgres.sql" |
  oc exec -T postgres psql -q -U postgres -d postgres 2>&1 >/dev/null |
  grep -vE '^ERROR: +(role|database) "[a-z_]+" already exists$'; [ "${PIPESTATUS[*]}" = "0 0 1" ] &&
  sudo tail -n 5 "$S/postgres.sql" | grep -q "cluster dump complete" && echo LOADED
```

- **Good:** `xtdb-data is back`, `bytes-data is back`, and after the last command `LOADED` and
  nothing else.
- **Not good:** one of the three is not there, or the last command prints any other line. Then
  the data is not back, or only a part of it. **Do not go on to step 4:** that would record an
  empty or half database as good. The hold file stays, and the copy is not changed. Do this:
  1. Look at `oc ps -a postgres`, `oc logs --tail 50 postgres` and `df -h /srv/openkat-data`. When
     PostgreSQL has stopped or the disk is full, solve that.
  2. Do step 3 again, from its first command. Not only the last one: that would load on top of
     what is there.
  3. When it fails again, or says `No such file or directory`, the copy is not good. Take another
     one in step 2, and do step 3 from its first command.

### Step 4. Start the old version and record it

Only after `LOADED` in step 3.

```
oc up -d --wait --wait-timeout 600 && echo UP
cd / && sudo -u openkat /usr/local/lib/openkat/reconcile.sh adopt "$R" && echo ADOPTED
```

- **Good:** `UP` and `ADOPTED`. OpenKAT runs again, with the data of the copy.
- **No `UP`:** `oc ps -a` shows which service is not healthy, and `oc logs --tail 50 <service>`
  why.
- **Not adopted:** it says what is wrong. Solve that and run the second line again.

Start the timers again:

```
sudo systemctl start openkat-reconcile.timer openkat-backup.timer
```

### Step 5. Decide about `main`

The bad release is still on `main`. **First** merge a pull request that fixes it, or one that
undoes the change. **Then** release the hold, on your own computer:

```
bash deployment/openkat/owner.sh release
```

- `The VM refused, to protect your data` means that step 4 did not work. Do not use
  `--force` to get past it.
- **Good:** after a few minutes `check` says `running`.

### When the old release is not on the VM

The VM keeps only the last two releases. This gets an older one from the history. On the VM,
after step 2:

```
cd /opt/openkat/repo
id_of() { sudo -u openkat /usr/local/lib/openkat/reconcile.sh release-id "$1" 2>/dev/null; }
C=$(for c in $(sudo -u openkat git rev-list refs/remotes/origin/main); do
  if [ "$(id_of "$c")" = "$R" ]; then echo "$c"; break; fi
done)
echo "${C:-not found}"
sudo -u openkat mkdir -p "/opt/openkat/releases/$R"
sudo -u openkat git archive "$C:deployment/openkat" compose.yml Caddyfile static |
  sudo -u openkat tar -x -C "/opt/openkat/releases/$R"
ls "/opt/openkat/releases/$R"
cd /
```

- **Good:** 40 characters, and `Caddyfile  compose.yml  static`. Go on with step 3.
- `not found`: ask somebody who knows this repository.

## Other trouble

### Your address changed

Look up your new public address, for example with your internet provider. On your own
computer:

```
bash deployment/openkat/provision/allow-my-ip.sh <your new address>
```

It shows the old and the new address and asks.

- **Good:** two lines that start with `ok:` and end with `only`, and then `Done.`
- A line `WARNING` says that others may get in too. Look at `nsg-openkat` in the Azure portal.

### The site was open

The reconciler asks after every run whether the site shows anything without signing in. When
it does, it stops OpenKAT and sets the hold file. A new version that looks different also
counts: see [Before you merge](#before-you-merge).

1. When it says that stopping failed, stop it yourself, on the VM:

   ```
   sudo docker compose -p openkat stop
   ```

2. Read in `hold_reason` what was open.
3. Merge a pull request that solves it.
4. Release the hold with `bash deployment/openkat/owner.sh release`. The reconciler looks
   again, and stops it again when it is still open.
5. When `release` is refused because the site may still be open: wait for the next run. It
   removes that note once it sees that the site is closed or stopped. When it is refused because
   the data may have been changed by an upgrade, waiting does not help: follow
   [Recovering after an image change](#recovering-after-an-image-change).

### The status is old

`checked_at` is more than ten minutes ago. On the VM:

```
systemctl is-active openkat-reconcile.service openkat-backup.service
systemctl list-timers 'openkat-*'
sudo journalctl -u openkat-reconcile.service -n 50 --no-pager
```

- `activating`: a run or the back-up is busy. Wait, up to two hours.
- No timers in the list: `sudo systemctl enable --now openkat-reconcile.timer openkat-backup.timer`
- `Permission denied` about `state.json` or `reconcile.lock`: somebody ran a script as `root`.
  Give the files back:

  ```
  sudo chown openkat:openkat /opt/openkat/state.json /opt/openkat/reconcile.lock
  sudo chown -R openkat:openkat /opt/openkat/backups
  ```

  The second line is for a back-up that ran as `root`: the directory it made is of `root` too.

- `Dependency failed`: see the next part.

### The data disk is missing

Without its data disk the VM starts, but Docker, the reconciler and the back-up do not. That
is on purpose. Nothing reports it: only the old `checked_at` shows it. On the VM:

```
mountpoint /srv/openkat-data
```

When it says `is not a mountpoint`: look in the Azure portal whether `disk-openkat-data` is
attached to `vm-openkat` as LUN 0. Attach it, and restart the VM with `sudo reboot`.

### Installing the reconciler again

Nothing on the VM updates the reconciler, the back-up script or their timers. `owner.sh check`
says so when one of them is not the one on `main`, and names the files. On the VM:

```
cd ~ && rm -rf openkat-deploy
git clone --quiet --depth 1 https://github.com/open-regels/openkat-deploy.git
sudo sh openkat-deploy/deployment/openkat/reconciler/install.sh
```

- **Good:** the last line starts with `installed;`. After three minutes `check` says `ok` for
  the reconciler.

This installs all of them. It switches both timers on again, also one that you had switched off;
it says so.

## Back-ups

| What | When | Where | Kept |
| --- | --- | --- | --- |
| Nightly back-up | 03:00 UTC; OpenKAT is down for some minutes | the VM, `/opt/openkat/backups/nightly/<date>` | 7 |
| Snapshot | before every upgrade | the VM, `/opt/openkat/backups/pre-<release>-<time>` | 5 |
| Azure Backup, of all disks | daily | the vault `rsv-openkat` | 30 days |

The first two are on the same disk as the data. Only Azure Backup survives the loss of that
disk, and **Microsoft does not support it for a VM that runs Docker**
([support matrix](https://learn.microsoft.com/en-us/azure/backup/backup-support-matrix-iaas),
November 2026). So we do not rely on the running data on a restored disk, but on the nightly
back-ups that are on it: those are ordinary, finished files. On 28 December 2026 they came back
from Azure unchanged. Look at that again every year, in [the restore test](#the-restore-test).

When a test fails, or when Azure Backup is off for a while, copy a nightly back-up to an encrypted
disk of your own computer:

```
D=<date>
(umask 077 && ssh openkatadmin@<address of the VM> \
  sudo tar -C /opt/openkat/backups/nightly -cf - "$D" > "openkat-$D.tar")
```

A nightly back-up holds all secrets and all findings: do not copy it to a place where others can
read it.

**By hand**, on the VM, and only like this. Never as `root`: files of `root` stop the
reconciler.

```
cd / && sudo -u openkat /usr/local/lib/openkat/backup.sh
```

There is one a day. A second one on the same day says `is already there, nothing done`. A
service that you stop while the back-up is busy is started again at the end.

**To pause the nightly back-up**, on the VM. The hold file does not do that:

```
sudo systemctl disable --now openkat-backup.timer
```

And to start it again: `sudo systemctl enable --now openkat-backup.timer`

### When a back-up fails

**Nothing sends you a message.** Only `owner.sh check` shows it. Run that at least once a
week.

- `not enough room`: see [Every month](#every-month) about room.
- `a run of the reconciler held the lock`, or only `no nightly back-up since`: a deployment was
  busy at 03:00 UTC, or the timer is off. Make one by hand.
- `OpenKAT is down since a deploy`, `a failed upgrade may have changed the data`: solve that
  first. See [How is it doing?](#how-is-it-doing).
- `exists and is not complete`: move that directory away, and make one by hand.

### The old disk on a new VM

The data disk stays when the VM is deleted. `provision.sh` gives it to a new VM and formats
nothing. The secrets were on the old VM, so they have to come from a back-up.

**Do not use `owner.sh send secrets`.** It would make new passwords, which do not fit the old
data. It refuses when it finds that data.

**Do not release the hold before step 4.** The new VM does not know that the data exists. When
`main` has a newer version than the one that wrote the data, the VM starts that version on it. That
can change the data for good, and **no snapshot is made first**.

1. **After disk damage**, first make a copy of the disk, before anything else touches it:

   ```
   az snapshot create --subscription "$SUBSCRIPTION" --resource-group rg-openkat --name snap-openkat-data --source disk-openkat-data
   ```

2. Make the VM as in [Going live](#going-live), steps 2 and 3. `provision.sh` says that the disk
   was there before, and the hold file starts with `used data disk`.

   Does it say `waiting for secrets`? Then the disk was empty, and you can go on with step 4 of
   Going live. That happens when `provision.sh` stopped after it made the disk.
3. On the VM, put the secrets back from the newest back-up:

   ```
   N=$(sudo ls -1 /opt/openkat/backups/nightly | tail -n 1)
   S=/opt/openkat/backups/nightly/$N
   sudo install -o openkat -g openkat -m 0600 "$S/.env" /opt/openkat/.env
   ```

   When there is no back-up in that directory, look whether there is any data:
   `sudo docker volume ls -q | grep postgres-data`. When that prints nothing, OpenKAT never ran on
   this disk: go on with step 4 of Going live. Else ask somebody who knows this repository.
4. **Never skip this.** Compare the version that wrote the data with the one on `main`:

   ```
   sudo cat "$S/release"
   jq -r .target.release /opt/openkat/www/deploy-status.json
   ```

   - **The same:** `bash deployment/openkat/owner.sh release` on your own computer. OpenKAT
     starts on the old data.
   - **Not the same, or one of them is empty or `null`:** do **not** release. The VM would
     upgrade without a snapshot. Do
     [Recovering after an image change](#recovering-after-an-image-change) from step 1, with
     this back-up. You go back to that night.

### Azure Backup's copy

Use this when the disk itself is lost or damaged, and the VM still works. Restoring the disk was
tried on 28 December 2026, and the nightly back-ups on it were good. Starting OpenKAT from such a
disk, step 3 and further, was not tried yet. When OpenKAT does not start well on the restored data,
put back the nightly back-up that is on that disk, with
[Recovering after an image change](#recovering-after-an-image-change) from step 1.

1. Set the hold file, on your own computer. Without it the VM installs what is on `main` as soon
   as it has the old data:

   ```
   bash deployment/openkat/owner.sh hold "restoring the disk"
   ```

   Does the VM not work any more, or is it gone? Then follow
   [The VM and its disk are both lost](#the-vm-and-its-disk-are-both-lost) instead.
2. In the Azure portal: vault `rsv-openkat`, back-up item `vm-openkat`, **Restore VM**, then
   **Restore disks** into `rg-openkat`. Choose a point of type file-system consistent.
3. Stop the VM and change the data disk. Fill in the name of the restored data disk, the one
   of 128 GB:

   ```
   az vm deallocate --subscription "$SUBSCRIPTION" --resource-group rg-openkat --name vm-openkat
   az vm disk detach --subscription "$SUBSCRIPTION" --resource-group rg-openkat --vm-name vm-openkat --name disk-openkat-data
   az vm disk attach --subscription "$SUBSCRIPTION" --resource-group rg-openkat --vm-name vm-openkat --name <name of the restored disk> --lun 0
   az vm start --subscription "$SUBSCRIPTION" --resource-group rg-openkat --name vm-openkat
   ```

4. The VM remembers which version ran last, on its other disk. The restored data can be from
   before that. Compare them, on the VM:

   ```
   N=$(sudo ls -1 /opt/openkat/backups/nightly | tail -n 1)
   S=/opt/openkat/backups/nightly/$N
   sudo cat "$S/release"
   jq -r .running.release /opt/openkat/www/deploy-status.json
   ```

   - **The same:** `bash deployment/openkat/owner.sh release` on your own computer.
   - **Not the same, or `null`:** do **not** release. The VM would start the newer version on the
     old data, without a snapshot. Do
     [Recovering after an image change](#recovering-after-an-image-change) from step 1, with this
     back-up.
5. `provision.sh` will say from now on that `disk-openkat-data` is not attached. Keep the old disk
   until everything works.

### The VM and its disk are both lost

**Only steps 2 to 4 were tried**, on 28 December 2026, in another resource group. The rest follows
from the scripts and from the help of `az` 2.94. Read them all first, and stop when a step does not give what it says. You get the data disk back from
the vault, give it the name that `provision.sh` looks for, and make a new VM around it. Everything
is on your own computer.

The vault keeps its copies when the VM is deleted. **Never choose "delete backup data" there**, and
do not delete the resource group `rg-openkat`: the vault is in it.

1. Look what is left:

   ```
   az vm list --subscription "$SUBSCRIPTION" --resource-group rg-openkat --query "[].name" --output tsv
   az disk list --subscription "$SUBSCRIPTION" --resource-group rg-openkat --query "[].{name:name, GB:diskSizeGB, system:osType, made:timeCreated}" --output table
   ```

   - **`disk-openkat-data` is still there, and good:** do not go on. Delete only the VM, when it is
     still there, and follow [The old disk on a new VM](#the-old-disk-on-a-new-vm).
   - **`disk-openkat-data` is still there, and damaged:** its name has to become free. First make a
     copy of it, and look that the copy exists. Only then delete the VM and that disk, in the Azure
     portal:

     ```
     az snapshot create --subscription "$SUBSCRIPTION" --resource-group rg-openkat --name snap-openkat-damaged --source disk-openkat-data
     ```

   - **Neither is there:** go on.

2. Choose a copy in the vault. Take the newest one from before the trouble, with the type
   `FileSystemConsistent`, and keep its `name`:

   ```
   az backup recoverypoint list --subscription "$SUBSCRIPTION" --resource-group rg-openkat --vault-name rsv-openkat --container-name vm-openkat --item-name vm-openkat --backup-management-type AzureIaasVM --query "[].{name:name, time:properties.recoveryPointTime, type:properties.recoveryPointType}" --output table
   ```

3. Make a storage account. Azure needs one for the settings of the old VM. Think of a name of 3 to 24
   small letters and digits that nobody in the world uses yet. Then restore the disks:

   ```
   az storage account create --subscription "$SUBSCRIPTION" --resource-group rg-openkat --name <name of the storage account> --location westeurope --sku Standard_LRS --min-tls-version TLS1_2 --allow-blob-public-access false
   C=$(az backup container list --subscription "$SUBSCRIPTION" --resource-group rg-openkat \
     --vault-name rsv-openkat --backup-management-type AzureIaasVM --query "[0].name" --output tsv)
   I=$(az backup item list --subscription "$SUBSCRIPTION" --resource-group rg-openkat \
     --vault-name rsv-openkat --query "[0].name" --output tsv)
   az backup restore restore-disks --subscription "$SUBSCRIPTION" --resource-group rg-openkat \
     --vault-name rsv-openkat --container-name "$C" --item-name "$I" \
     --rp-name <name of the copy> --storage-account <name of the storage account> \
     --target-resource-group rg-openkat
   ```

   In the test, with a copy of the day before, this took two minutes. An older copy can take hours. Look now and then, until it says `Completed`:

   ```
   az backup job list --subscription "$SUBSCRIPTION" --resource-group rg-openkat --vault-name rsv-openkat --operation Restore --query "[].{status:properties.status, started:properties.startTime}" --output table
   ```

4. Look for the restored data disk, with the second command of step 1. It has a name that Azure made,
   128 GB, and nothing under `System`. The one with `Linux` is the old system disk: leave it.
5. Azure cannot rename a disk. So make a snapshot of the restored one, and from that a disk with the
   right name. The restored disk itself stays as it is:

   ```
   az snapshot create --subscription "$SUBSCRIPTION" --resource-group rg-openkat --name snap-openkat-restored --source <name of the restored disk>
   az disk create --subscription "$SUBSCRIPTION" --resource-group rg-openkat --name disk-openkat-data --location westeurope --sku Premium_LRS --source snap-openkat-restored
   ```

6. Follow [The old disk on a new VM](#the-old-disk-on-a-new-vm) from step 2. `provision.sh` has to
   say `with the data disk disk-openkat-data that is there already`. When it lists that disk under
   `To be made now`, answer `no`: the disk has another name.
7. Make a back-up in Azure and look at it, as in
   [step 7 of Going live](#7-make-one-back-up-of-each-kind). The vault knew a VM with this name
   already, and it is not known whether it goes on by itself. When it fails, look at the back-up item
   in the portal. Choose there **Stop backup** with **Retain backup data**, and run `provision.sh`
   again.
8. When everything works for some days, delete in the portal what this made: the restored disks, the
   snapshots and the storage account. They cost money.

## The restore test

Do this before the deployment counts as done, and after that once a year. It puts one nightly
back-up on a new VM, and looks whether the organisation and its findings are there. Then it gets
the disk back from Azure Backup. It takes about an hour and a half and costs a few euros.

| Date | Nightly back-up on a new VM | Azure Backup |
| --- | --- | --- |
| 2026-12-28 | passed: IOU with the same 9 findings, from the back-up of 2026-12-28 | passed: the nightly back-ups of 2026-12-26 and 2026-12-27 were the same, from the copy of 2026-12-27 |

**Never use `owner.sh` for the test VM.** It always acts on the real one. **Never restart the test
VM** once OpenKAT is on it.

1. Make the test VM, on your own computer:

   ```
   export ADMIN_SOURCE=<your address>
   RESOURCE_GROUP=rg-openkat-restoretest VM_NAME=vm-openkat-restoretest \
     bash deployment/openkat/provision/provision.sh
   ```

   It has to say `(NOT the real OpenKAT: a test)`. Wait ten minutes and check
   `sudo cloud-init status --long`, as in [Going live](#going-live). Leave the hold file there.
2. Copy one nightly back-up from the real VM to the test VM. It goes through your computer and
   is not stored there:

   ```
   N=/opt/openkat/backups/nightly
   REAL=openkatadmin@<address of the VM>
   TEST=openkatadmin@<address of the test VM>
   ssh "$TEST" sudo mkdir -p "$N"
   ssh "$REAL" sudo tar -C "$N" -cf - <date> | ssh "$TEST" sudo tar -C "$N" -xpf -
   ```

3. **On the test VM**, put the secrets back and choose the copy. Look first that the prompt says
   `vm-openkat-restoretest`: the next step removes data.

   ```
   sudo chown -R openkat:openkat /opt/openkat/backups/nightly
   S=/opt/openkat/backups/nightly/<date>
   sudo install -o openkat -g openkat -m 0600 "$S/.env" /opt/openkat/.env
   R=$(sudo cat "$S/release")
   ```

4. Do [When the old release is not on the VM](#when-the-old-release-is-not-on-the-vm), and
   then step 3 of [Recovering after an image change](#recovering-after-an-image-change).
   Go on only after `LOADED`. **Do not do step 4.** `No such volume` is fine: this VM is new.
5. Start OpenKAT without the three services that scan, and without the public site. A test VM
   may never scan IOU:

   ```
   oc up -d --no-deps --wait --wait-timeout 600 \
     postgres rabbitmq crux bytes katalogus rocky rocky_worker \
     octopoes_api octopoes_api_worker octopoes_api_scanprofiles && echo UP
   oc ps --services --status running |
     grep -E 'scheduler|boefje|normalizer|caddy' || echo "no scanner runs"
   ```

   **Good:** `UP` and `no scanner runs`.
6. Follow [Looking at OpenKAT before it has its address](#looking-at-openkat-before-it-has-its-address)
   with the address of the test VM. Sign in with your ordinary account and authenticator app.
   A page can say that the scheduler does not answer: it is off.

   **Passed:** the organisation *IOU* is there, with its objects and findings.
7. Test [the copy of Azure Backup](#testing-azure-backups-copy) too.
8. Delete the test. It holds copies of all secrets and findings. Look twice at the name:

   ```
   az group delete --subscription "$SUBSCRIPTION" --name rg-openkat-restoretest
   ```

Add the date and the results to the table above, in a pull request.

### Testing Azure Backup's copy

This restores the disks into the test group and puts the data disk on the test VM, **next to** its
own disk. Nothing starts from it. The real VM is only read. Everything is on your own computer.

1. Look for the newest copy of the type `FileSystemConsistent`, and keep its `name`: step 2 of
   [The VM and its disk are both lost](#the-vm-and-its-disk-are-both-lost).
2. Do step 3 there, with `rg-openkat-restoretest` as the resource group of the storage account and
   as `--target-resource-group`. The vault stays in `rg-openkat`. For `--storage-account`, give the
   whole id, because the account is not in the group of the vault:

   ```
   az storage account show --subscription "$SUBSCRIPTION" --name <name of the storage account> \
     --resource-group rg-openkat-restoretest --query id --output tsv
   ```

3. When the job says `Completed`, look for the restored data disk. It has 128 GB, nothing under
   `System`, and another name than `disk-openkat-data`:

   ```
   az disk list --subscription "$SUBSCRIPTION" --resource-group rg-openkat-restoretest \
     --query "[].{name:name, GB:diskSizeGB, system:osType}" --output table
   ```

4. Put it on the test VM, and open it read-only:

   ```
   az vm disk attach --subscription "$SUBSCRIPTION" --resource-group rg-openkat-restoretest \
     --vm-name vm-openkat-restoretest --name <name of the restored disk> --lun 1
   TEST=openkatadmin@<address of the test VM>
   ssh "$TEST" sudo mkdir -p /mnt/azure-copy
   ssh "$TEST" sudo mount -o ro /dev/disk/azure/scsi1/lun1-part1 /mnt/azure-copy
   ssh "$TEST" sudo ls /mnt/azure-copy/backups/nightly
   ```

5. Compare one of those dates with the same back-up on the real VM:

   ```
   D=<date>
   REAL=openkatadmin@<address of the VM>
   sums() { ssh "$1" "sudo sh -c 'cd $2/$D && find . -type f -exec sha256sum {} + | sort -k2'"; }
   a=$(sums "$TEST" /mnt/azure-copy/backups/nightly)
   b=$(sums "$REAL" /opt/openkat/backups/nightly)
   [ -n "$a" ] && [ "$a" = "$b" ] && echo SAME
   ```

   **Passed:** `SAME`.

## Maintenance

### Every month

The VM installs security updates by itself, but it never restarts by itself and never updates
Docker: that could cut off an upgrade or a back-up. So you do it. OpenKAT is down for some
minutes. Not around 03:00 UTC.

1. On your own computer: `bash deployment/openkat/owner.sh hold "monthly maintenance"`
2. On the VM, look whether something is busy:

   ```
   systemctl is-active openkat-reconcile.service openkat-backup.service
   ```

   Go on when it says `inactive` twice. The reconciler runs for a moment every two minutes, so
   look again when it says `activating`.
3. Update and restart:

   ```
   sudo apt update && sudo apt upgrade
   sudo reboot
   ```

4. After five minutes, sign in again and check:

   ```
   for m in /srv/openkat-data /opt/openkat/backups /var/lib/containerd; do mountpoint "$m"; done
   ls /var/run/reboot-required
   systemctl list-timers 'openkat-*'
   sudo docker compose -p openkat ps -a
   df -h / /srv/openkat-data
   ```

   **Good:** three times `is a mountpoint`; `No such file or directory` for
   `reboot-required`; two timers; every service `Up`; `Use%` under 70%.
5. On your own computer: `bash deployment/openkat/owner.sh release`, and after five minutes
   `bash deployment/openkat/owner.sh check`.

**When the disk gets full:** old images stay after an upgrade. While the state is `running`,
this removes the ones that nothing uses. OpenKAT gets its scanners again when it needs them:

```
sudo docker image prune -a
```

### Every week

Run `bash deployment/openkat/owner.sh check`. It is the only thing that tells you about a
failed nightly back-up. It does not look at Azure Backup. This does:

```
az backup job list --subscription "$SUBSCRIPTION" --resource-group rg-openkat \
  --vault-name rsv-openkat --operation Backup --output table \
  --query "[].{status:properties.status, started:properties.startTime}"
```

**Good:** `Completed` for each of the last days.

### Renewing security.txt

`deployment/openkat/static/.well-known/security.txt` has an end date. The check `test` turns
red when that is less than 60 days away, and then blocks every merge. Change the line
`Expires:` to a date at most a year from now, in a pull request:

```
Expires: <yyyy-mm-dd>T00:00:00.000Z
```

Try it with `sh deployment/openkat/test/security-txt.sh`. After the merge the VM installs it by
itself.

## For developers

```
deployment/openkat/
├── compose.yml, Caddyfile, static/   the release: a change here is deployed
├── owner.sh                          the owner's steps, from their own computer
├── vm/                               what owner.sh runs on the VM
├── reconciler/, backup/              the two programs on the VM, their units and tests
├── provision/                        the Azure resources, the first boot and the DNS record
└── test/                             the other tests, smoke.sh and run-bats.sh
```

The tests need bats, jq, docker compose, and what the head of each file names:

```
bash deployment/openkat/test/run-bats.sh -j 4 deployment/openkat/reconciler/test/reconcile.bats
sh deployment/openkat/test/smoke.sh
```

The licence is EUPL 1.2 ([LICENSE](LICENSE)).
