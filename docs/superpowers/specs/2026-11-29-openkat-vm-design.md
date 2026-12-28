# OpenKAT on an IOU VM — design

Date: 29 November 2026; revised 25 December 2026
Status: approved by the product owner on 25 December 2026
Repository: `open-regels/openkat-deploy` (new; the name is a proposal, see *Calls made in this design*)

## 1. Intent

OpenKAT becomes IOU's own vulnerability scanner. It scans the primary IOU components for
known weaknesses, so the IOU product owner sees problems before anyone else does. It runs
at `https://openkat.open-regels.nl`, on a VM of its own, and its one user is the IOU
product owner.

It is deployed the IOU way: the VM keeps itself in step with a branch of a public GitHub
repository. Nothing connects to the VM to deploy it; a merged pull request is a deploy.
The reconciler is a copy of the one that deploys ACC's Operaton engine
(`deployment/operaton-acc/reconciler/` in `open-regels/ronl-business-api`, #547). That one
descends from ACC Keycloak's (#578), which descends from CPRMV's
(`deployment/vm/` in `open-regels/cprmv`, the pattern decided in ronl-business-api#196). It
is the right ancestor because, like OpenKAT, the Operaton engine keeps a database that its
upgrades may migrate. Whether the copies become one shared reconciler is
ronl-business-api#585; OpenKAT is the fourth copy.

## 2. Goals, non-goals, anti-goals

**Goals**

- OpenKAT running at `openkat.open-regels.nl`, on a dedicated Azure VM.
- Deployment description, provisioning and reconciler in a new public repository under
  `open-regels`, laid out like RBA's `deployment/operaton-acc/`, so a reader of one
  recognises the other.
- An OpenKAT upgrade is one reviewed pull request that changes `compose.yml`: the pinned
  images, and with them whatever that release changed in OpenKAT's
  `docker-compose.release-example.yml` (new services, settings or commands).
- A failed upgrade never starts an older OpenKAT on data a newer one may have migrated.
- The site is reachable only from the product owner's address.
- No password in the repository, the status file, a command's output or a chat.
- Back-ups off the VM, with one tested restore before the deployment counts as done.
- OpenKAT appears in the IOU architecture documentation as a component.

**Non-goals (for this design)**

- Sign-in through IOU's Keycloak. That is the agreed follow-up (oauth2-proxy in front of
  Rocky, `REMOTE_USER_HEADER`); the design leaves room for it but does not build it.
- An acceptance tier. One VM, following `main`.
- Building OpenKAT images. The images published by the OpenKAT project are used as they are.
- One shared reconciler (#585).
- IPv6 scanning. The IOU hosts are reached over IPv4; dual-stack can follow.
- High availability. One VM; downtime during an upgrade is accepted.

**Anti-goals — it fails if any of these is true, even if it works**

- The VM holds a credential that can change IOU's DNS or any other IOU resource. A
  compromised scanner must not be able to redirect `keycloak.open-regels.nl`.
- The findings — a map of IOU's weaknesses — are readable from anywhere but the product
  owner's address.
- An older OpenKAT, Postgres or XTDB is started on data a newer one has changed.
- A merge that does not change the deployment restarts OpenKAT.
- OpenKAT scans a host that is not on the `SCOPE.md` allowlist.

## 3. Constraints

| Constraint | Consequence |
|---|---|
| Subscription *Platform Regelbeheer 2025 - C1427*, region `westeurope` | Same as the other IOU VMs. |
| `Standard_D4s_v5` is offered in zone 2 only in this subscription (zones 1 and 3 restricted) | The VM is created without a zone, or in zone 2. |
| The stack (Postgres, XTDB, RabbitMQ, Rocky, Octopoes, Bytes, boefjes, normalizers, scheduler) needs ~16 GB | `Standard_D4s_v5` (4 vCPU, 16 GB) of its own. `vm-cprmv-acc`, which carries CPRMV, Keycloak and Operaton for ACC, has about 6 GiB free. |
| Images come from `docker.underdark.nl/librekat/openkat-*`, a third-party registry whose tags can move | Every image is pinned by tag and digest in `compose.yml`, as in Operaton ACC's compose file. |
| The boefje runner starts scanner containers itself, with tags such as `openkat-nmap:latest`, through the Docker socket | Those runtime images are not pinned by this deployment (see *Limits*). The boefje container is root-equivalent on the VM, which is one more reason the VM runs nothing else. |
| Database migrations run in the containers' entrypoints when `DATABASE_MIGRATION=true`, and only forward | Going back after an upgrade means restoring the data as well as the code, by a person. |
| `OOI_database_seed.json` must be loaded after every install and upgrade | The reconciler loads it after each release with other OpenKAT images (it is idempotent). |
| Rocky's public, organisation-free health endpoint `/api/v1/health` (OpenKAT #5369, 23 October 2026) is **not in v1.23.0** (14 October 2026), the newest release; v1.23.0 has only per-organisation health pages that need a session | The health check is built from the services' own `/health` endpoints, which v1.23.0 has (Octopoes, Bytes, KAT-alogus, scheduler), plus Rocky's login page (6.5). When a pinned release contains `/api/v1/health`, the check moves to it in that upgrade's pull request. |
| Azure blocks outbound port 25 | Mail boefjes do not work; accepted. |
| `open-regels.nl` is an Azure DNS zone in `RG_PlatformRegelbeheer2025`, shared with Keycloak, CPRMV and Operaton | DNS is changed by the product owner from their own `az` session, never by the VM. |

## 4. Approaches considered

1. **A copy of the Operaton ACC reconciler — chosen.** The VM follows `main`; a change to
   `compose.yml` or the Caddyfile is deployed by the VM within minutes, after a snapshot of
   the data. Its rules for stateful services (hold file, no downgrade, restore only when no
   migration can be crossed, `retry` and `adopt`) are the ones OpenKAT needs.
2. **A copy of CPRMV's reconciler**, as first drafted. Rejected: it was made for a service
   without data, and its automatic rollback would start an older version on migrated data.
3. **Deploy by hand over SSH**, as the shared Keycloak/Operaton VM was. Rejected: what runs
   becomes what someone remembers doing, the direction #196 moved IOU away from.

The product owner chose approach 1 on 25 December 2026.

## 5. Decisions made with the product owner

- A dedicated VM, stable tier only; the VM follows `main`.
- Host name `openkat.open-regels.nl`.
- A new public repository under `open-regels`.
- The reconciler is a copy of RBA's Operaton ACC reconciler (25 December 2026).
- Keycloak sign-in is a follow-up; until then OpenKAT's own accounts with two-factor
  authentication.
- **Access, option A:** HTTPS (443) and SSH (22) only from the product owner's address.
- Port 80 open to everyone, answering only Let's Encrypt's HTTP challenge. No DNS-based
  certificate challenge: that would put a key for the shared zone on the VM.
- **Scan scope starts with the primary IOU components only:** TTL editor, Linked Data
  Explorer, RONL Business API and the Norm Editor; CPRMV was left out on 26 December 2026.
  Their hosts are confirmed and listed during the build (6.9). Nothing outside `open-regels.nl` and `open-rules.eu`;
  hosts at other providers and third-party services are out for now.

## 6. Design

### 6.1 Repository layout

```
open-regels/openkat-deploy
├── README.md                         runbook for the operator
├── SCOPE.md                          the scan allowlist (6.9)
├── deployment/openkat/
│   ├── compose.yml                   every service + Caddy, images by tag and digest; a release
│   ├── Caddyfile
│   ├── .env.example                  the names of the VM-only settings, no values
│   ├── owner.sh                      the owner's steps, run on their own machine (6.4)
│   ├── vm/
│   │   ├── secrets.sh                writes /opt/openkat/.env (sent by owner.sh)
│   │   ├── superuser.sh              creates the product owner's account (sent by owner.sh)
│   │   └── hold.sh                   writes or removes the hold file (sent by owner.sh)
│   ├── reconciler/
│   │   ├── reconcile.sh
│   │   ├── install.sh
│   │   ├── openkat-reconcile.service
│   │   ├── openkat-reconcile.timer
│   │   └── test/                     bats tests with stubbed docker, curl and sleep
│   ├── backup/
│   │   ├── backup.sh                 nightly dump (6.7)
│   │   ├── openkat-backup.service
│   │   └── openkat-backup.timer
│   ├── provision/
│   │   ├── provision.sh              creates the Azure resources (run by the product owner)
│   │   ├── cloud-init.yaml           template, rendered by provision.sh
│   │   ├── allow-my-ip.sh            moves the 443 and 22 rules to a new address
│   │   └── cutover-dns.sh            creates the openkat A record
│   └── test/                         compose and site checks
├── docs/superpowers/specs/           this document
└── .github/workflows/                CI (6.10)
```

### 6.2 The compose file

Derived from OpenKAT's `docker-compose.release-example.yml` at the pinned version, with
these changes:

- Every image is pinned by tag and digest in the file: the five OpenKAT images
  (`openkat-rocky`, `-octopoes`, `-boefjes`, `-bytes`, `-mula`, all at the same version,
  `v1.23.0` to start) and the third-party ones (`postgres:15`, `rabbitmq:3.12-management`,
  `xtdb-http-multinode`, `caddy:2.11.9-alpine`). The file is the release (6.5), so a moved
  tag upstream changes nothing until a pull request changes the digest.
- No ports published, except Rocky on `127.0.0.1:8000` for the reconciler's check, and
  Caddy on 80 and 443. RabbitMQ management, Postgres, XTDB and the internal APIs are
  reachable only on the Compose network.
- `restart: unless-stopped` and json-file logging capped at three 10 MB files.
- Memory limits per service (`mem_limit` equal to `memswap_limit`), as on Operaton ACC, so
  one runaway service cannot take the VM down.
- Health checks on Postgres, RabbitMQ (already there), Octopoes, Bytes, KAT-alogus and the
  scheduler (each on its own `/health`), and Rocky (its login page answers 200); Caddy
  starts once Rocky is healthy.
- Secrets come from `env_file: /opt/openkat/.env` (mode 0600, VM only, 6.4), never from
  the repository. Non-secret settings — `DEBUG=False`, `TWOFACTOR_ENABLED=True`,
  `DJANGO_ALLOWED_HOSTS=openkat.open-regels.nl`,
  `DJANGO_CSRF_TRUSTED_ORIGINS=https://openkat.open-regels.nl`, the internal endpoints —
  are in the compose file, so they are reviewed.
- Named volumes `postgres-data`, `xtdb-data`, `bytes-data`, `caddy_data`, `caddy_config`.
  The reconciler never removes a volume.
- The Compose project is `openkat`. The boefjes network name follows from it
  (`BOEFJES_DOCKER_NETWORK=openkat_boefjes`).

### 6.3 Caddy

- Site `openkat.open-regels.nl`: reverse proxy to `rocky:8000`, with the response headers
  from OpenKAT's `hardening.rst` (HSTS, `X-Frame-Options: DENY`, `nosniff`, CSP,
  `Referrer-Policy: same-origin`, `Permissions-Policy`, COOP/CORP), `-Server`,
  `/.well-known/security.txt`, and the status file at `/deploy-status.json` with
  `Cache-Control: no-store`, from a read-only mount of `/opt/openkat/www`.
- `auto_https disable_redirects`, and a catch-all `:80` site that answers 404. Caddy still
  answers the HTTP-01 challenge for the managed name on port 80; nothing else is served
  there. There is no plain-HTTP view by IP: the status and the application are not public.
- `Referrer-Policy` is `same-origin`, not `hardening.rst`'s `no-referrer`: under
  `no-referrer` browsers send `Origin: null` on a form POST, which Django's CSRF check
  rejects, so nobody could sign in. Only the HTTP-01 challenge is enabled (443 is closed
  to the CA), and only HTTP/1.1 and HTTP/2 (UDP 443 is not published). Amended during the
  build, 25 December 2026.
- Let's Encrypt uses the HTTP challenge. The TLS-ALPN challenge cannot work, because 443
  is closed to Let's Encrypt.
- The Caddyfile is part of the release, so a change to it is deployed like a change to
  `compose.yml`.

### 6.4 Secrets and the owner's script

As on Operaton ACC, no password passes through SSH, a chat or a command's output.
`owner.sh` runs on the product owner's machine, signed in with `az`:

| Command | What it does |
|---|---|
| `owner.sh generate <file>` | writes the superuser's password to a new file, mode 0600, and refuses a path inside a git repository |
| `owner.sh send secrets` | runs `vm/secrets.sh` on the VM: it generates the internal credentials (Postgres, RabbitMQ, Bytes, the per-database logins, Django's `SECRET_KEY`) with `openssl rand -hex 25`, as OpenKAT's `make env` does, into `/opt/openkat/.env`. Nobody needs to know them, so they never leave the VM. Refuses to overwrite an existing file, and to make new ones when PostgreSQL's volume is there without that file, or when Docker does not say. |
| `owner.sh send superuser <file>` | runs `vm/superuser.sh`, which creates the product owner's account non-interactively with the password from `<file>`, passed as a protected parameter |
| `owner.sh hold "<reason>"` / `owner.sh release` | runs `vm/hold.sh`, which writes or removes the hold file (6.5) |
| `owner.sh check` | from outside: the status file, and that the site answers only from the owner's address |

Each `send` uses `az vm run-command create --protected-parameters` and deletes the managed
run command afterwards, as RBA's `owner.sh` does. Nothing is printed that holds a value
from `.env` or `<file>`. SSH from the owner's address remains possible (decision A), but
no step needs it.

### 6.5 The reconciler

`reconcile.sh` is a copy of RBA's `deployment/operaton-acc/reconciler/reconcile.sh`, with
its own user (`openkat`, no login shell, in the `docker` group), lock, directories
(`/opt/openkat`), units and status file. It runs from `openkat-reconcile.timer`, one
minute after boot and two minutes after each run. It keeps everything that copy does:

- **A release is the content of the deployment, not a commit**: its id is a hash of the
  blobs of `compose.yml` and the Caddyfile and the tree of `static/` (added during the
  build, so a renewed `security.txt` reaches the site). A merge that changes none of them
  changes nothing on the VM.
- **The hold file** (`/opt/openkat/hold`): while it exists a run only fetches and writes
  the status, state `held`, with the file's first line as the reason.
- **No downgrade**: a release with a lower OpenKAT version, PostgreSQL major or XTDB
  version than the one that ran last, or one whose versions cannot be read, is refused.
  Going back is a restore by hand, then `adopt`.
- **A snapshot before every deploy that changes an image** (6.6), skipped until a release
  has run successfully once (`ever_ran`): before that there is nothing worth keeping. A
  failed snapshot stops the deploy.
- **Restore only when no migration can be crossed**: a failed deploy brings back the
  release that ran before it only when every image that owns data — the five OpenKAT
  images, Postgres, XTDB — is identical. Otherwise nothing is restored, and the run writes
  the hold file itself, naming the snapshot, so nothing starts against data that may be
  migrated until a person has looked. `migration_risk` in `state.json` names those images
  and survives a run that is killed.
- **A running release that turns unhealthy** is re-applied, and recreated once if that does
  not help; it is never rolled back.
- **The failed list, `retry <release>` and `adopt <release>`**, the lock that `retry` and
  `adopt` wait for, and the status file that carries only text the script writes, with any
  `.env` value replaced by `[redacted]`, as in the journal.
- **It never updates itself**; `install.sh` installs it, and the status reports whether what is
  installed (this script, the back-up script and the four units) matches the repository's, and
  names the files that do not.

What differs from Operaton ACC:

| | Operaton ACC | OpenKAT |
|---|---|---|
| Branch | `acc` of `ronl-business-api` | `main` of `openkat-deploy` |
| What a release covers | `compose.yml` | `compose.yml` and the Caddyfile (OpenKAT's Caddy is its own) |
| Verification | both services healthy; `/engine-rest/version` without credentials answers 401 | every service healthy; Rocky's login page answers 200 on `127.0.0.1:8000` (`/api/v1/health` with `healthy: true`, from the first release that has it); Rocky's `rocky.version.__version__` equals the pinned version; each container runs the digest in `compose.yml` |
| The guard against an open service | stops an engine that answers 200 without a login | a check that Rocky's login page asks for a login, and that `DEBUG` is off; on failure the stack is stopped and the hold file written, before anything that takes long, such as a pull. Exposure is also limited by the NSG. |
| After a release with other OpenKAT images | — | loads `OOI_database_seed.json` in the Rocky container before verifying |
| The snapshot | `pg_dump` of the `operaton` database | the whole stack stopped; `pg_dumpall` and `tar` of `xtdb-data` and `bytes-data` (6.6) |
| Apply time limit | 180 seconds | 10 minutes: first starts and migrations are slow |
| Status | public | behind the IP restriction (6.3) |

**Engine upgrades.** As on Operaton ACC, a minor or major OpenKAT, PostgreSQL or XTDB update
is done deliberately: the owner sets the hold file, merges, reads the status, then
releases the hold. Renovate proposes digest and patch updates as usual (6.10).

### 6.6 The snapshot before a deploy

A deploy that changes an image pauses OpenKAT. The reconciler:

1. stops every service except Postgres;
2. runs `pg_dumpall` into `/opt/openkat/backups/pre-<release>-<UTC time>/postgres.sql`;
3. stops Postgres and archives `xtdb-data` and `bytes-data` into the same directory with
   `tar`, from a throwaway container;
4. records the snapshot in `state.json`;
5. proceeds with the apply.

`<release>` is the release about to be deployed. The directory also holds `compose.yml` and
`release` (its id) of the release that wrote the data, because a restore needs that
version. It has its final name only when it is complete.

A snapshot that fails brings the old release back and writes the hold file. A run that is
cut off leaves a marker: the next run first brings the old release back and tries the
snapshot once more; after a second cut-off it writes the hold file. When the upgrade had
already started, the old release is not started again, because its data may have been
migrated. While OpenKAT is down, every status says so.

The stack is stopped while it is taken, so XTDB, Bytes and Postgres are consistent with
each other and no scan writes after it. Scans that were running are lost. The five most
recent snapshots are kept, as on Operaton ACC. `/opt/openkat/backups` is on the data disk
(6.8). Restoring one is a step for a person, described in the runbook, followed by
`adopt`.

### 6.7 Back-ups

- **Nightly**, `openkat-backup.timer` runs `backup.sh` at 03:00 UTC: `pg_dumpall`, and `tar`
  of `xtdb-data` and `bytes-data` taken while the stack is stopped for a few minutes, plus
  `.env` and the `compose.yml` and id of the release that ran, into
  `/opt/openkat/backups/nightly/<date>/`. Seven are kept. The back-up takes the
  reconciler's lock, so the two never run at once. It starts only what it stopped, and
  the reconciler does so when a back-up is cut off. The status shows the last back-up's
  time and result.
- **Off the VM:** Azure Backup protects the VM's disks daily, with 30 days' retention,
  configured by `provision.sh` from the product owner's `az` session. The VM holds no
  Azure credential. Microsoft lists VMs that run Docker as not supported for Azure Backup
  (found during the build), so it only counts after a restore has worked; until then the
  product owner also keeps a copy of a nightly back-up.
- **Restore test:** before the deployment counts as done, one nightly back-up is restored
  onto a fresh VM, and OpenKAT there shows the organisation and its findings. The runbook
  in `README.md` describes the steps:
  1. `provision.sh` with `RESOURCE_GROUP`, `VM_NAME` and the other names overridden
     (`rg-openkat-restoretest`, ...), the reconciler installed with the hold file in place;
  2. one nightly directory copied across from the product owner's machine;
  3. the restore run with the **scheduler, boefje and normalizer services left stopped**,
     so the test VM never scans IOU from a second address;
  4. checked through an SSH tunnel to the helper of 6.11 step 4; the test VM gets no
     certificate and no DNS name. That counts as passing;
  5. the test resource group deleted afterwards.

  Restoring Azure Backup's disk copy, also after the loss of the VM and its disk together, is
  described in the runbook.

  **Amended 28 December 2026:** both tests passed. The nightly back-up of that day gave IOU and
  the same findings on a fresh VM. The disks also came back from Azure Backup, and the nightly
  back-ups on them were the same as on the real VM. Getting them back is part of the test from now
  on. Not tried: starting OpenKAT straight from a restored disk.

### 6.8 Azure resources

Created by `provision.sh` (adapted from CPRMV's, run by the product owner, idempotent, with
`SUBSCRIPTION` and `ADMIN_SOURCE` from the environment and never written to a file):

| Resource | Name | Notes |
|---|---|---|
| Resource group | `rg-openkat` | |
| Virtual network, subnet | `vnet-openkat`, `snet-openkat` | its own address range |
| Network security group | `nsg-openkat` | 80 from anywhere; 443 and 22 from `ADMIN_SOURCE` only |
| Public IP | `pip-openkat` | Standard, static, IPv4. It is the address scans come from. |
| VM | `vm-openkat` | `Standard_D4s_v5`, Ubuntu 24.04 LTS x86-64, SSH key only, tagged with its cloud-init hash |
| Data disk | `disk-openkat-data` | 128 GB Premium SSD, mounted on `/srv/openkat-data`: Docker's and containerd's data, and `/opt/openkat/backups` through a bind mount. A resource of its own, so it outlives the VM. |
| Recovery Services vault | `rsv-openkat` | Azure Backup, daily, 30 days |

cloud-init (CPRMV's, extended): formats and mounts the data disk **before** Docker is
installed; installs Docker from Docker's repository after checking the key's fingerprint;
creates the `openkat` user; writes the hold file ("waiting for secrets"); installs the
reconciler, the back-up script and their units with `install.sh`; and enables both timers.
It writes no secret. The scripts and units travel in one compressed archive, checked by
its sha256, because they are too large for the custom data one by one.

A data disk that already holds a file system is never formatted. A new VM with a disk that was
used before gets a hold file that says so instead of "waiting for secrets", and `provision.sh`
then points to the runbook, not to `send secrets`: new passwords do not fit the old data. Without the data disk the
VM can be reached over SSH, but Docker, the reconciler and the back-up do not start. The VM
does not reboot or update Docker by itself, because that could cut off an upgrade or a
back-up; the runbook has a monthly maintenance step.

`provision.sh` shows what it will create and asks before it does. It deletes and replaces
nothing: a second run creates what is missing and reports what differs.

`allow-my-ip.sh` moves the 443 and 22 rules to the address given, so the product owner can
work from another network. `cutover-dns.sh` creates the `openkat` A record (TTL 300) in
`open-regels.nl`, from the product owner's `az` session.

Expected cost: about €140 a month for the VM, €20 for the disk, plus the vault.

### 6.9 Scan scope

`SCOPE.md` lists the hosts to scan, with the component each belongs to and what it runs
on. It is changed only through a pull request that says why. OpenKAT itself cannot limit
outbound scans to a domain, so the scope is procedural: only a listed host is given a
clearance level by hand.

**OpenKAT passes a level on by itself** (found during the build, on v1.23.0). A host at
L1 gives L1 to its address, its DNS zone, every other known host in that zone, and the
zone's name servers with their addresses and zone, which can be a third party's. A host
at L2 also gives **its address** L2, and the port scans work on the address, which
Static Web Apps, App Service and the Application Gateways share with other sites.
Therefore, until the product owner decides otherwise in a pull request: L1 for hosts on
a shared address, and at most L2 for a VM. L1 looks things up in DNS and public
registers, so the shared hosts are examined less deeply than was intended. One L1 plugin
contacts its target: `adr-validator` requests the URL of a `RESTAPI` object, which gets
no level from a host.

**The first scope is the primary IOU components**, decided by the product owner on
25 December 2026. Their hosts are confirmed and listed during the build: for each, the
builder checks the record in the DNS zone and that it runs in one of our own subscriptions,
Platform Regelbeheer 2025 - C1427 or PDR - C1380, and the product owner confirms the list
before any host gets a clearance level. All 16 were confirmed on 26 December 2026. They do
not have to move to C1427 first: OpenKAT scans by host name, over the internet.

| Component | Candidate hosts (from the DNS zones, 29 November 2026) |
|---|---|
| TTL editor | `cpsv-editor`, `acc.cpsv-editor`, `ttl`, `cpsv`, `acc.cpsv` (Static Web Apps) |
| Linked Data Explorer | `linkeddata`, `acc.linkeddata` (Static Web Apps); `backend.linkeddata`, `acc.backend.linkeddata` (App Service) |
| RONL Business API | `mijn`, `acc.mijn` (Static Web Apps); `api`, `acc.api` (App Service) |
| CPRMV | none for the first deployment, decided by the product owner on 26 December 2026. Left out: `cprmv`, `acc.cprmv`, and `cprmv.open-rules.eu`, which has the same address as `cprmv` |
| Norm Editor | in its own zone `norm-editor.open-regels.nl` (resource group `regels-general-rg`): the apex and `www` (Application Gateway `regels-appgw-pip` in `regels-production-rg`), `acc` (the one in `regels-acceptance-rg`), 25 December 2026. The gateways may front other sites, so the Norm Editor stays at L1. |

Everything else — the other IOU hosts in those subscriptions, hosts at other providers,
third-party services such as TriplyDB — is out of scope until a pull request to
`SCOPE.md` adds it.

### 6.10 CI and the repository

- CI: shellcheck on every script; the reconciler's and `install.sh`'s bats tests, copied
  from Operaton ACC and adapted (new cases: a stack whose Rocky reports another version,
  the seed load, a snapshot that fails); `owner.sh`'s bats tests; `docker compose config`
  on `compose.yml`; `caddy validate` on the Caddyfile with the pinned Caddy image.
- A ruleset on `main` requiring those checks and a pull request, as on CPRMV and RBA.
- Renovate for the pinned images in `compose.yml`, digest and patch updates only (6.5).
  **No automerge**: a merge is a deploy.

### 6.11 Going live

1. Merge the pull request: compose file, site, reconciler, scripts, tests, runbook.
2. `provision.sh`: the VM starts with the reconciler installed and the hold file in place.
3. `owner.sh send secrets`, then `owner.sh release`: the stack starts, reachable from the
   owner's address only, and without a certificate until step 5.
4. `owner.sh generate`, then `owner.sh send superuser`; through an SSH tunnel, the first
   sign-in sets up two-factor authentication. Rocky only accepts its public host name and
   origin, so the tunnel ends at a small temporary Caddy that sets both. It runs on the
   stack's own network and is published on the VM's loopback address only. OpenKAT's own
   services can reach it there, as they can reach Rocky itself; the scanner containers cannot.
5. `cutover-dns.sh`; then Caddy is restarted by hand, so that it requests the certificate at
   once: it has asked in vain since step 3, and waits up to a day between tries.
6. `owner.sh check`; then one organisation, *IOU*, created in the UI.
7. `SCOPE.md` confirmed (6.9); its hosts entered as objects with a clearance level, and
   nothing else.
8. The restore test (6.7).

### 6.12 IOU documentation

In `iou-architectuur`, on its own branch and pull request: an OpenKAT row in the
reference-deployment table of `psa/09-technical-infrastructure.md`, and an `openkat/`
component section with a deployment page based on this design. #585 gains OpenKAT as the
fourth copy of the reconciler.

## 7. Limits

- The scanner images that the boefje runner starts (`openkat-nmap:latest` and others) are
  pulled by tag at scan time and not pinned. Pinning them depends on what OpenKAT's
  KAT-alogus allows; a follow-up.
- The `openkat` and boefje users are root-equivalent through the Docker socket, on a VM
  that runs nothing else.
- The certificate for `openkat.open-regels.nl` is published in Certificate Transparency
  logs, so the name is public; the site is not.
- A deploy that changes an image pauses scans for the length of the snapshot and the
  migration.
- Nightly back-ups and the snapshots live on the same disk; the copy off the VM is Azure
  Backup's.
- Four copies of one reconciler can drift (#585).

## 8. Calls made in this design (not discussed with the product owner)

- The repository name `open-regels/openkat-deploy`.
- `Standard_D4s_v5` and a 128 GB data disk.
- A release covers the Caddyfile and `static/` as well as `compose.yml`.
- The internal credentials are generated on the VM; only the superuser's password is
  generated on the owner's machine.
- The guard against an open site checks Rocky's login page and `DEBUG`, and stops the stack.
- No public status; `deploy-status.json` only behind the IP restriction.
- Azure Backup for the off-VM copy, rather than a storage account the VM writes to.
- IPv4 only.
- The nightly back-up stops the stack for a few minutes at 03:00.
- Pinning v1.23.0 now, with a health check built from the services' own `/health`, rather
  than waiting for a release with `/api/v1/health` or running an unreleased `main` image.
- The restore test copies a nightly directory to a throwaway VM, with scanning switched
  off there, and is checked through an SSH tunnel.

## 9. Left to the builder

- The exact Caddy header values, within `hardening.rst`.
- The memory limits per service, the health-check intervals and the apply time limit.
- How the reconciler's tests stub `docker compose exec`, `pg_dumpall` and the version read.
- How much of Operaton ACC's test harness carries over.
- The README's runbook layout.
