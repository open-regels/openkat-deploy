# OpenKAT VM Implementation Plan

Where this plan differs from the design, the design wins.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** OpenKAT v1.23.0 runs at `https://openkat.open-regels.nl` on its own Azure VM, deployed by a copy of RBA's Operaton ACC reconciler from `main` of `open-regels/openkat-deploy`.

**Architecture:** `deployment/openkat/` holds the compose project (OpenKAT's release services plus Caddy), the Caddyfile, a reconciler copied from `ronl-business-api/deployment/operaton-acc/reconciler/`, a nightly back-up, the VM-side scripts that `owner.sh` sends through `az vm run-command`, and the provisioning scripts adapted from `cprmv/deployment/vm/`. Everything that writes to Azure is run by the owner.

**Tech Stack:** Docker Compose, POSIX sh, bash (owner.sh, provision.sh), Caddy 2.11.9, systemd, cloud-init, bats, shellcheck, jq, GitHub Actions, Renovate, Azure CLI.

**Spec:** `docs/superpowers/specs/2026-11-29-openkat-vm-design.md`

**Sources to copy from** (read, never modify):
- `~/Development/ronl-business-api/deployment/operaton-acc/` at `acc` `43600653`: `reconciler/` (reconcile.sh, install.sh, units, test/ with stubs), `vm/secrets.sh`, `owner.sh`, `test/vm.bats`, `test/owner.bats`, and `.github/workflows/operaton-acc-site.yml` for the CI shape.
- `~/Development/cprmv` at `origin/main`: `deployment/vm/provision.sh`, `cloud-init.yaml`, `cutover-dns.sh` (`git show origin/main:<path>`).
- `~/Development/nl-kat-coordination` at tag `v1.23.0`: `docker-compose.release-example.yml`, `.env-dist`, `docs/source/installation-and-deployment/hardening.rst`.

## Global Constraints

- Repository `open-regels/openkat-deploy`, branch `main`; work on `feat/openkat-vm` in the main checkout at `~/Development/openkat-deploy`. No worktrees.
- Compose project `openkat`; system user `openkat`; reconciler variables start with `OKAT_`.
- VM paths: `/opt/openkat` (`.env` 0600, `hold`, `state.json`, `releases/`, `current`, `repo/`, `www/deploy-status.json`, `reconcile.lock`), `/opt/openkat/backups` (0700), `/usr/local/lib/openkat/reconcile.sh`, `/usr/local/lib/openkat/backup.sh`, units `openkat-reconcile.service|.timer`, `openkat-backup.service|.timer`.
- OpenKAT images: `docker.underdark.nl/librekat/openkat-{rocky,octopoes,boefjes,bytes,mula}:v1.23.0@sha256:<digest>`. Third-party images: `postgres:15`, `rabbitmq:3.12-management`, `docker.underdark.nl/librekat/xtdb-http-multinode:v1.1.2`, `caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0`. Every image is pinned by tag and digest in `compose.yml`.
- Service names as in OpenKAT's release example (`postgres`, `rabbitmq`, `crux`, `octopoes_api`, `octopoes_api_worker`, `octopoes_api_scanprofiles`, `boefje`, `normalizer`, `rocky`, `rocky_worker`, `bytes`, `katalogus`, `scheduler`) plus `caddy`. The reconciler addresses them through `docker compose -p openkat`, never by container name.
- Images that own data: the five OpenKAT images, `postgres`, `xtdb-http-multinode`.
- Host name `openkat.open-regels.nl`; Rocky on `127.0.0.1:8000` only; Caddy on 80 and 443.
- Azure: subscription *Platform Regelbeheer 2025 - C1427*, `westeurope`, names `rg-openkat`, `vnet-openkat`, `snet-openkat`, `nsg-openkat`, `pip-openkat`, `vm-openkat`, `disk-openkat-data`, `rsv-openkat`; `Standard_D4s_v5`; data disk 128 GB Premium SSD. The subscription id and the owner's address are passed in the environment and never written to a file.
- No password, address, subscription id or personal name in the repository, a status file, command output or a chat.
- Ask the owner before every commit, showing subject and body; no attribution lines. Never merge; never push to `main`; never bypass a hook; no server lifecycle commands against the owner's dev stacks. Throwaway compose projects (`-p okt-*`) are allowed and removed with `down -v`; they publish no host port the owner's local OpenKAT uses (8000-8006, 5432, 5672, 15672, 3000).
- Every Azure write (`provision.sh`, `owner.sh send`, `cutover-dns.sh`, `allow-my-ip.sh`) is run by the owner, as `! bash ~/<script>.sh` where the command is long.

## Review Focus

1. A key missing from `/opt/openkat/.env`: `docker compose config` refuses, so nothing starts with an empty password. (Task 1)
2. A snapshot that fails after the stack was stopped for it: the running release is brought back up, nothing new deploys, and the status says why. (Task 5)
3. Rocky comes up with `DEBUG` on, or its pages answer without a login: the deploy fails, the stack is stopped and the hold file written. (Task 4)
4. The nightly back-up fires while a deploy runs, or the reverse: one waits for the lock, and neither stops the other's containers. (Task 7)
5. `secrets.sh` run a second time: the existing `.env` is left as it is, because Postgres and RabbitMQ keep the credentials of their first start. (Task 8)

## File Structure

| File | Responsibility |
|---|---|
| `deployment/openkat/compose.yml`, `.env.example` | what runs; the release, with the Caddyfile |
| `deployment/openkat/Caddyfile`, `static/.well-known/security.txt` | the site |
| `deployment/openkat/reconciler/` | `reconcile.sh`, `install.sh`, units, `test/` (bats + stubs) |
| `deployment/openkat/backup/` | `backup.sh`, units, `test/backup.bats` |
| `deployment/openkat/vm/` | `secrets.sh`, `superuser.sh`, `hold.sh`, run as root through `az vm run-command` |
| `deployment/openkat/owner.sh` | the owner's steps |
| `deployment/openkat/provision/` | `provision.sh`, `cloud-init.yaml`, `allow-my-ip.sh`, `cutover-dns.sh` |
| `deployment/openkat/test/` | `compose.bats`, `site.bats`, `vm.bats`, `owner.bats`, `provision.bats`, `smoke.sh` |
| `README.md`, `SCOPE.md`, `renovate.json`, `.github/workflows/ci.yml` | runbook, scan allowlist, updates, CI |

Pull request: **A** Tasks 0 to 11 (this repository, before go-live). Task 13 is go-live. The IOU architecture documentation (design 6.12) is out of scope for this build: the `iou-architectuur` repository's own skill does it.

---

### Task 0: The repository

**Files:** none in git yet.

- [ ] **Step 1: The owner creates `open-regels/openkat-deploy`** on GitHub: public, with a README so `main` exists, licence as in `open-regels/cprmv`. The assistant does not create it.
- [ ] **Step 2: Clone and branch.** `git clone git@github.com:open-regels/openkat-deploy.git` into `~/Development/openkat-deploy` (move the existing `docs/` aside first and back after), then `git switch -c feat/openkat-vm`.
- [ ] **Step 3: Stage the design and this plan**, report, and ask before committing (`docs: design and plan for OpenKAT on its own VM`).

### Task 1: The compose project

**Files:** Create `deployment/openkat/compose.yml`, `deployment/openkat/.env.example`, `deployment/openkat/test/compose.bats`.

**Interfaces:** Produces the services above; `.env` keys exactly those of OpenKAT v1.23.0's `.env-dist` that hold `{%…}` placeholders (`POSTGRES_PASSWORD`, `RABBITMQ_DEFAULT_PASS`, `BYTES_PASSWORD`, `SECRET_KEY`, `ROCKY_DB_PASSWORD`, `KATALOGUS_DB_PASSWORD`, `BYTES_SECRET`, `BYTES_DB_PASSWORD`, `SCHEDULER_DB_PASSWORD`, and the URIs and `QUEUE_URI` that embed them). `DJANGO_SUPERUSER_PASSWORD` is not among them: Task 8 passes it at run time only.

- [ ] **Step 1: Resolve the digests.** For each image in Global Constraints run `docker buildx imagetools inspect <image:tag> --format '{{json .Manifest.Digest}}'` and note the linux/amd64-capable index digest.
- [ ] **Step 2: Confirm two facts against the real `openkat-rocky:v1.23.0` image** in a throwaway container (`docker run --rm --entrypoint python3 <rocky ref> -c '...'`): that `from rocky.version import __version__` prints `1.23.0`, and the path of `OOI_database_seed.json` relative to the working directory. Record both in a comment at the top of `compose.yml`. If either differs, stop and report.
- [ ] **Step 3: Write the failing tests** in `test/compose.bats`, each on `docker compose -p openkat -f compose.yml --env-file <fixture> config --format json | jq …` with a fixture `.env` of dummy values:
  - `@test "every image is pinned by tag and digest"`: every `.services[].image` matches `^[^@]+:[^@]+@sha256:[0-9a-f]{64}$`.
  - `@test "the five OpenKAT images share one version"`: the tags of the five `openkat-*` images are equal and equal `v1.23.0`.
  - `@test "only rocky and caddy publish ports"`: rocky publishes exactly `127.0.0.1:8000->8000`, caddy `80` and `443`, no other service has `ports`.
  - `@test "the settings that make it production are in the file"`: rocky's environment has `DEBUG=False`, `TWOFACTOR_ENABLED=True`, `DJANGO_ALLOWED_HOSTS=openkat.open-regels.nl`, `DJANGO_CSRF_TRUSTED_ORIGINS=https://openkat.open-regels.nl`.
  - `@test "a missing secret stops compose"`: with `POSTGRES_PASSWORD` removed from the fixture, `config` exits non-zero and names it.
  - `@test "every service has a memory limit equal to its swap limit"`.
  - `@test "the boefje network is openkat_boefjes"`.
  - `@test "caddy waits for a healthy rocky"`: `depends_on.rocky.condition == "service_healthy"`.
- [ ] **Step 4: Run** `bats deployment/openkat/test/compose.bats`. Expected: every test fails (no `compose.yml`).
- [ ] **Step 5: Write `compose.yml`** from the release example at v1.23.0 with the changes listed in design 6.2. Secrets as `${NAME:?NAME missing from /opt/openkat/.env}` through `env_file: /opt/openkat/.env` and the interpolation of `--env-file`. Health checks: `curl -fsS http://localhost:<port>/health` (or the image's `python3 -c urllib…` where curl is absent) for octopoes_api, bytes, katalogus, scheduler; rocky's checks `http://localhost:8000/en/login/` with header `Host: openkat.open-regels.nl`. Memory limits: start at postgres 1g, crux 3g, rocky 1g, each other OpenKAT service 768m, rabbitmq 512m, caddy 128m; the sum stays under 14g. `restart: unless-stopped`, json-file 3 × 10 MB. Volumes `postgres-data`, `xtdb-data`, `bytes-data`, `caddy_data`, `caddy_config`. Mount `/opt/openkat/www` read-only into caddy at `/srv/status` and `./static` at `/srv/static`.
- [ ] **Step 6: Write `.env.example`** with every key and no value.
- [ ] **Step 7: Run** the bats file. Expected: all pass.
- [ ] **Step 8: Stage, report, ask** (`feat(compose): OpenKAT v1.23.0 with every image pinned`).

### Task 2: The site

**Files:** Create `deployment/openkat/Caddyfile`, `deployment/openkat/static/.well-known/security.txt`, `deployment/openkat/test/site.bats`.

**Interfaces:** Consumes the caddy service and mounts of Task 1. Produces the routes `/deploy-status.json` and `/.well-known/security.txt`.

- [ ] **Step 1: Write the failing tests** in `site.bats`. They run the pinned Caddy image in a throwaway project `-p okt-site` with this Caddyfile and an upstream named `rocky` that is a second Caddy answering `respond "rocky" 200`, with `openkat.open-regels.nl` served on `tls internal` through a test override, ports 18080/18443 on 127.0.0.1:
  - `@test "port 80 answers 404 for any host and redirects nothing"`.
  - `@test "the site proxies to rocky"`: `curl -k --resolve openkat.open-regels.nl:18443:127.0.0.1 https://openkat.open-regels.nl:18443/` body `rocky`.
  - `@test "the hardening headers are sent"`: `Strict-Transport-Security`, `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`, `Content-Security-Policy`, `Referrer-Policy: no-referrer`, `Permissions-Policy`, `Cross-Origin-Opener-Policy: same-origin`, `Cross-Origin-Resource-Policy: same-origin`, and no `Server` header.
  - `@test "the status file is served with no-store"` from a fixture `deploy-status.json`.
  - `@test "security.txt is served"`.
- [ ] **Step 2: Run** `bats deployment/openkat/test/site.bats`. Expected: fail.
- [ ] **Step 3: Write the Caddyfile**: global `auto_https disable_redirects`; site `openkat.open-regels.nl` with the header snippet from `hardening.rst` (`Clear-Site-Data` and `Expect-CT` left out: the first logs people out on every page, the second is obsolete), `-Server`, `handle /deploy-status.json` (root `/srv/status`, `Cache-Control "no-store"`), `handle /.well-known/security.txt` (root `/srv/static`), `handle { reverse_proxy rocky:8000 }`; `:80 { respond 404 }`. `security.txt` as in `ronl-business-api/deployment/operaton-acc/static/.well-known/security.txt`, with this site's canonical URL.
- [ ] **Step 4: Run** the tests, and `docker run --rm -v $PWD/deployment/openkat/Caddyfile:/etc/caddy/Caddyfile:ro <caddy ref> caddy validate --config /etc/caddy/Caddyfile`. Expected: pass, `Valid configuration`. Then `docker compose -p okt-site down -v`.
- [ ] **Step 5: Stage, report, ask** (`feat(site): Caddy for openkat.open-regels.nl, nothing public on port 80`).

### Task 3: The reconciler, copied and renamed

**Files:** Create `deployment/openkat/reconciler/reconcile.sh`, `reconciler/test/reconcile.bats`, `reconciler/test/stubs/{docker,curl,sleep}`, copied from Operaton ACC.

**Interfaces:**
- `reconcile.sh [release-id <commit> | retry <release> | adopt <release>]`, exit 0 also when a deploy fails, 2 on bad usage.
- Env with defaults: `OKAT_ROOT=/opt/openkat`, `OKAT_REPO_URL=https://github.com/open-regels/openkat-deploy.git`, `OKAT_BRANCH=main`, `OKAT_STATUS_FILE=/opt/openkat/www/deploy-status.json`, `OKAT_BASE_URL=http://127.0.0.1:8000`, `OKAT_HEALTH_TIMEOUT=600`, `OKAT_VERIFY_TRIES=20`, `OKAT_KEEP_SNAPSHOTS=5`, `OKAT_INSTALLED_RECONCILER=/usr/local/lib/openkat/reconcile.sh`, `OKAT_LOCK_WAIT=300`.
- `release_id <git dir> <commit>`: the first 12 hex of `sha256("compose <blob of deployment/openkat/compose.yml>\ncaddy <blob of deployment/openkat/Caddyfile>\n")`; fails when either file is missing.
- `compose <release> <args…>` = `docker compose -p openkat -f $dir/releases/<release>/compose.yml --env-file $dir/.env <args…>`; a release directory holds `compose.yml`, `Caddyfile` and `static/` from `git archive`.
- `images <release>` → JSON `{rocky, octopoes, boefjes, bytes, mula, postgres, xtdb: {ref, digest}}`.
- `kat_version <ref>` (`1.23.0` from `…:v1.23.0@…`), `pg_major <ref>`, `xtdb_version <ref>` (`1.1.2`); empty when unreadable.
- `safe_restore <from> <to>`: true only when the five OpenKAT refs, the xtdb ref and the PostgreSQL major are identical.
- `downgrade <release>`: true when the OpenKAT version, the XTDB version or the PostgreSQL major is lower than what ran last, or unreadable.

- [ ] **Step 1: Copy** the Operaton ACC `reconcile.sh`, its stubs and `reconcile.bats`; rename every `OPACC_` to `OKAT_`, `operaton-acc` to `openkat`, paths as in Global Constraints. In `reconcile.bats`, set `OK_REF`/`PG_REF`/`XT_REF` constants for fake pinned images and a fixture `compose.yml` with all fourteen services.
- [ ] **Step 2: Change the tests that encode what differs** before the code:
  - `"a merge outside compose.yml and the Caddyfile changes nothing"` (commit touching `README.md` only).
  - `"a change to the Caddyfile alone is a new release"`, which deploys **without** a snapshot (no image changed) and restores the previous release on failure.
  - `"a failed deploy after an OpenKAT digest change restores nothing and holds"`, the same for an XTDB ref change, and `"a PostgreSQL major change restores nothing and holds"`.
  - `"a lower OpenKAT version is refused"`, `"a lower XTDB version is refused"`, `"an unreadable OpenKAT tag is refused"`; refused releases are not on the failed list.
  - Drop the Operaton-only login tests (401 on `/engine-rest/version`); Task 4 adds OpenKAT's.
- [ ] **Step 3: Run** `bats deployment/openkat/reconciler/test/reconcile.bats`. Expected: the changed tests fail, the copied ones pass or fail only on names.
- [ ] **Step 4: Adapt** `release_id`, `export_release` (archive `deployment/openkat/` minus `test/`), `images`, `safe_restore`, `downgrade`, `note_risk` to the interfaces above. Keep hold, failed list, retry, adopt, redaction, lock, prune and `matches_repo` as they are.
- [ ] **Step 5: Run** the bats file and `shellcheck deployment/openkat/reconciler/reconcile.sh deployment/openkat/reconciler/test/stubs/*`. Expected: all pass, no findings.
- [ ] **Step 6: Stage, report, ask** (`feat(reconciler): a copy of Operaton ACC's, for the OpenKAT stack`).

### Task 4: Verification, the seed and the guard

**Files:** Modify `reconciler/reconcile.sh`, `reconciler/test/reconcile.bats`, `reconciler/test/stubs/{docker,curl}`.

**Interfaces:** Consumes Task 3. Produces `verify <release>` (replaces Operaton's), `load_seed <release>`, `close_site`.

- [ ] **Step 1: Write the failing tests** (stub files: `rocky_version`, `login_status`, `login_form`, `debug_page`, `seed_fails`):
  - `"a release is verified when every service is healthy, the login page asks for a login, and Rocky reports the pinned version"`.
  - `"Rocky reporting another version fails verification"` (stub `rocky_version` = `1.22.1`).
  - `"a container running another digest than compose.yml pins fails verification"`.
  - `"after a release with other OpenKAT images the seed is loaded before verification"`; `"a Caddyfile-only release loads no seed"`; `"a failing seed load fails the deploy"`.
  - `"a login page without the login form: the stack is stopped and the hold file written"` (stub `login_form` empty).
  - `"Django's debug page on a missing path: the stack is stopped and the hold file written"` (stub `debug_page` = `Using the URLconf`).
  - `"verification waits for a Rocky that does not answer yet, up to OKAT_VERIFY_TRIES"`.
- [ ] **Step 2: Run**. Expected: these fail.
- [ ] **Step 3: Implement** in `reconcile.sh`:
  - `verify`: every service with a health check `healthy` and every other `running` (`compose <r> ps --format json`); `GET $OKAT_BASE_URL/en/login/` with `Host: openkat.open-regels.nl` answers 200 and the body contains the login form field confirmed in Step 5; `compose <r> exec -T rocky python3 -c 'from rocky.version import __version__; print(__version__)'` equals `kat_version` of the pinned rocky ref; `runs_pinned` for each OpenKAT service.
  - `load_seed`: `compose <r> exec -T rocky python3 manage.py loaddata OOI_database_seed.json`, only when the OpenKAT refs differ from the last release that ran, or on the first deploy.
  - `close_site`: `GET $OKAT_BASE_URL/api/v1/__okat_probe__/` with that Host header (not under `/en/`: Rocky redirects an anonymous request there to the login page, also with `DEBUG` on); a body containing `Using the URLconf` or a 200 on `GET /en/crisis-room/` without a session counts as open (not `/en/`: that is OpenKAT's public landing page and answers 200 to everyone): `compose <r> stop` every service except `postgres`, write the hold file with the reason, state `held`. Called wherever Operaton calls `close_engine`.
- [ ] **Step 4: Run** the bats file and shellcheck. Expected: all pass.
- [ ] **Step 5: Confirm the login form field and the redirect of `/en/crisis-room/`** against the real image with `test/smoke.sh` (Task 11, Step 1, may be written first): note the field name in a comment beside the check. If v1.23.0 renders the form differently, adapt the check and the stub, not the rule.
- [ ] **Step 6: Stage, report, ask** (`feat(reconciler): verify Rocky's version, load the seed, stop an open site`).

### Task 5: The snapshot before a deploy

**Files:** Modify `reconciler/reconcile.sh`, `reconciler/test/reconcile.bats`, `reconciler/test/stubs/docker`.

**Interfaces:** Produces `snapshot <release>` (replaces Operaton's `dump`): writes `/opt/openkat/backups/pre-<release>-<UTC timestamp>/{postgres.sql,xtdb-data.tgz,bytes-data.tgz}` and records `.last_backup` in `state.json`.

- [ ] **Step 1: Write the failing tests** (stub files `pg_dumpall_fails`, `pg_dumpall_empty`, `tar_fails_<volume>`):
  - `"a release with an image change stops every service but postgres, dumps, stops postgres, archives xtdb-data and bytes-data, then deploys"`: assert the order of the calls in `calls.log`.
  - `"a release without an image change takes no snapshot"`.
  - `"no snapshot before the first release has run"`.
  - `"a failed or empty dump brings the running release back up and deploys nothing"`: state `failed`, `last_attempt.result` `snapshot-failed`, the running release `up` again, not on the failed list.
  - `"a failed archive of xtdb-data does the same"`.
  - `"only the newest five snapshots are kept, and never the one migration_risk names"`.
  - `"the archive container uses the pinned postgres image and mounts the volume read-only"`.
- [ ] **Step 2: Run**. Expected: these fail.
- [ ] **Step 3: Implement `snapshot`**: `compose <running> stop` all but `postgres`; `compose <running> exec -T postgres sh -c 'pg_dumpall -U "$POSTGRES_USER"' > postgres.sql` (umask 077); `compose <running> stop postgres`; for `xtdb-data` and `bytes-data`: `docker run --rm -v openkat_<vol>:/v:ro -v <dir>:/out <pinned postgres ref> tar -C /v -czf /out/<vol>.tgz .`. On any failure remove the directory, `compose <running> up -d --wait`, and fail with the reason. Prune as Operaton's `dump` does.
- [ ] **Step 4: Run** the bats file and shellcheck. Expected: all pass, and the copied `"no run ever removes a volume"` still passes.
- [ ] **Step 5: Stage, report, ask** (`feat(reconciler): snapshot the whole stack before an image change`).

### Task 6: Install script and units

**Files:** Create `reconciler/install.sh`, `reconciler/openkat-reconcile.service`, `reconciler/openkat-reconcile.timer`, `reconciler/test/install.bats`, `reconciler/test/install-stubs/*`, copied from Operaton ACC.

**Interfaces:** `install.sh` (root, or `OKAT_PREFIX` for tests). Differs from Operaton's: it does **not** require `.env`; when `.env` is missing it writes the hold file `waiting for secrets` before enabling the timer. It also installs `../backup/backup.sh` and the back-up units (Task 7).

- [ ] **Step 1: Write the failing tests**: `"without .env it installs and writes the hold file"`, `"with .env it writes no hold file"`, `"a second run changes nothing but the installed copies"`, `"it installs and enables both timers"`, `"backups/ is 0700 and .env stays 0600"`.
- [ ] **Step 2: Run** `bats deployment/openkat/reconciler/test/install.bats`. Expected: fail.
- [ ] **Step 3: Implement**, and the units with `User=openkat`, `TimeoutStartSec=60min` with a comment adding up the worst case (fetch 3 min, snapshot, 10 min apply twice, verification).
- [ ] **Step 4: Run** tests and shellcheck. Expected: pass.
- [ ] **Step 5: Stage, report, ask** (`feat(reconciler): install script and units`).

### Task 7: Nightly back-up

**Files:** Create `deployment/openkat/backup/backup.sh`, `openkat-backup.service`, `openkat-backup.timer`, `backup/test/backup.bats` (reusing the reconciler's docker stub).

**Interfaces:** `backup.sh`, run as `openkat`; takes `/opt/openkat/reconcile.lock` with `flock -w $OKAT_LOCK_WAIT`; writes `/opt/openkat/backups/nightly/<YYYY-MM-DD>/` with the three files of Task 5 plus `.env`; keeps seven. Timer `OnCalendar=*-*-* 03:00:00 UTC`, `Persistent=false`.

- [ ] **Step 1: Write the failing tests**: `"it waits for a run that holds the lock"`, `"it gives up after OKAT_LOCK_WAIT and changes nothing"`, `"it stops all but postgres, dumps, archives, and brings the current release back up"`, `"under the hold file it backs up but starts nothing it did not stop"`, `"seven nightly directories are kept"`, `"a failed archive still brings the stack back up and exits non-zero"`.
- [ ] **Step 2: Run** `bats deployment/openkat/backup/test`. Expected: fail.
- [ ] **Step 3: Implement**, sharing nothing by import with `reconcile.sh` (a copy of the snapshot steps; drift is #585's question).
- [ ] **Step 4: Run** tests and shellcheck. Expected: pass.
- [ ] **Step 5: Stage, report, ask** (`feat(backup): nightly dump of the stack at 03:00`).

### Task 8: The VM scripts

**Files:** Create `deployment/openkat/vm/secrets.sh`, `vm/superuser.sh`, `vm/hold.sh`, `deployment/openkat/test/vm.bats` (runs as root in CI, as Operaton's).

**Interfaces:**
- `secrets.sh`: no input. Writes `/opt/openkat/.env` (0600, owner of `/opt/openkat`) with every key of `.env.example`, each secret `openssl rand -hex 25`, the URIs built from them as `.env-dist` builds them. Leaves an existing `.env` alone and says so. Ends with `DONE`.
- `superuser.sh`: env `SUPERUSER_EMAIL`, `SUPERUSER_NAME`, `SUPERUSER_PASSWORD` (at least 24 characters). Runs `docker compose -p openkat -f /opt/openkat/current/compose.yml --env-file /opt/openkat/.env exec -T -e DJANGO_SUPERUSER_PASSWORD rocky python3 manage.py createsuperuser --noinput --email "$SUPERUSER_EMAIL" --full_name "$SUPERUSER_NAME"` as `openkat`, the password in the environment only. Refuses while the state is not `running`. Ends with `DONE`.
- `hold.sh`: env `HOLD_ACTION=hold|release`; `hold` needs `HOLD_REASON` and writes `/opt/openkat/hold` (owner `openkat`), `release` removes it and takes no reason. `HOLD_FORCE=yes` releases in spite of a recorded risk. An explicit action, because Azure drops empty parameters. Ends with `DONE`.
- All: `OKAT_PREFIX` for tests; print no secret.

- [ ] **Step 1: Write the failing tests**: `"secrets.sh writes every key of .env.example, 0600"`, `"secrets.sh leaves an existing .env alone"`, `"no value of .env appears in secrets.sh's output"`, `"superuser.sh refuses a short password"`, `"superuser.sh refuses when the state is not running"`, `"superuser.sh never puts the password in an argument"` (docker stub logs argv), `"hold.sh writes and removes the hold file"`.
- [ ] **Step 2: Run** `sudo bats deployment/openkat/test/vm.bats`. Expected: fail.
- [ ] **Step 3: Implement** the three scripts.
- [ ] **Step 4: Run** tests and shellcheck. Expected: pass.
- [ ] **Step 5: Stage, report, ask** (`feat(vm): secrets, superuser and hold scripts for run-command`).

### Task 9: The owner's script

**Files:** Create `deployment/openkat/owner.sh`, `deployment/openkat/test/owner.bats` (with an `az` stub), adapted from Operaton ACC's.

**Interfaces:** `owner.sh generate <file>` · `send secrets` · `send superuser <file>` · `hold "<reason>"` · `release` · `check`. Env `OKAT_SUBSCRIPTION` (required for every `az` call); constants `VM_GROUP=rg-openkat`, `VM=vm-openkat`. `<file>` holds `SUPERUSER_EMAIL`, `SUPERUSER_NAME`, `SUPERUSER_PASSWORD` (generated, 32 characters), mode 0600, refused inside a git tree. `send` writes a wrapper that clones `main` of `openkat-deploy` on the VM and runs `deployment/openkat/vm/<script>.sh` from it, passes values with `--protected-parameters NAME=@<file>`, polls `show --instance-view`, prints the masked output, and deletes the run command. `check`: `https://openkat.open-regels.nl/deploy-status.json` reports `running` with `matches_repo: true`; `http://openkat.open-regels.nl/` answers 404; `https://openkat.open-regels.nl/en/login/` answers 200.

- [ ] **Step 1: Write the failing tests**, adapted from `operaton-acc/test/owner.bats`: masking, refusal of a git tree, the wrapper's branch is `main`, the run command is deleted also after a failure, no secret in any `az` argument, `check` passes and fails on fixture answers.
- [ ] **Step 2: Run** `bats deployment/openkat/test/owner.bats`. Expected: fail.
- [ ] **Step 3: Implement**, dropping Operaton's `switch`, `back` and accounts.
- [ ] **Step 4: Run** tests and shellcheck. Expected: pass.
- [ ] **Step 5: Stage, report, ask** (`feat(owner): the owner's script for secrets, superuser and hold`).

### Task 10: Provisioning

**Files:** Create `deployment/openkat/provision/provision.sh`, `cloud-init.yaml`, `allow-my-ip.sh`, `cutover-dns.sh`, `deployment/openkat/test/provision.bats`, adapted from CPRMV.

**Interfaces:**
- `provision.sh [--render <file>]`: env `SUBSCRIPTION`, `ADMIN_SOURCE` required (not for `--render`); every name in Global Constraints overridable by the same-named variable (for the restore test). Creates what is missing: the resource group, NSG with `allow-http` (100, 80, `*`), `allow-https` (110, 443, `ADMIN_SOURCE`), `allow-ssh-admin` (120, 22, `ADMIN_SOURCE`), VNet `10.30.0.0/24` / subnet `10.30.0.0/27`, static Standard IPv4 public IP, the VM without a zone with `--data-disk-sizes-gb 128 --storage-sku Premium_LRS` and the cloud-init hash tag, the vault and `az backup protection enable-for-vm` with the vault's `DefaultPolicy`.
- `cloud-init.yaml`: `disk_setup`/`fs_setup`/`mounts` for `/dev/disk/azure/scsi1/lun0` on `/srv/openkat-data`; `/etc/docker/daemon.json` with `"data-root": "/srv/openkat-data/docker"` written before Docker is installed; `/opt/openkat/backups` a bind mount of `/srv/openkat-data/backups`; Docker from Docker's repository with the fingerprint check copied from CPRMV; the repository's `reconciler/` and `backup/` files embedded base64, then `install.sh`. No secret.
- `allow-my-ip.sh <address>`: env `SUBSCRIPTION`; updates `allow-https` and `allow-ssh-admin` to that source.
- `cutover-dns.sh`: env `SUBSCRIPTION`; creates the A record `openkat` in `open-regels.nl` (`RG_PlatformRegelbeheer2025`), TTL 300, to `pip-openkat`'s address; refuses when a record exists with another address; prints old and new.

- [ ] **Step 1: Write the failing tests** (`az` stub logging argv): `"--render needs no Azure and leaves no placeholder"`, `"the rendered cloud-init is under 45000 bytes"`, `"the rendered cloud-init contains no secret placeholder and the reconciler byte for byte"`, `"provision.sh refuses without SUBSCRIPTION or ADMIN_SOURCE"`, `"443 and 22 take ADMIN_SOURCE, 80 takes *"`, `"a second run creates nothing"`, `"cutover-dns.sh refuses a record with another address"`.
- [ ] **Step 2: Run** `bats deployment/openkat/test/provision.bats`. Expected: fail.
- [ ] **Step 3: Implement** the four scripts.
- [ ] **Step 4: Run** tests, shellcheck, and `cloud-init schema --config-file <rendered>` if `cloud-init` is installed (else say it was skipped). Expected: pass.
- [ ] **Step 5: Stage, report, ask** (`feat(provision): the VM, its data disk, backup vault and DNS record`).

### Task 11: CI, Renovate, runbook and scope

**Files:** Create `.github/workflows/ci.yml`, `renovate.json`, `deployment/openkat/test/smoke.sh`, `README.md` (replace), `SCOPE.md`.

- [ ] **Step 1: Write `test/smoke.sh`**: brings `compose.yml` up as `-p okt-smoke` with an override that publishes nothing but rocky on `127.0.0.1:18000`, a generated throwaway `.env`, then runs the checks of Task 4's `verify` against it, prints PASS or the failing check, and always ends with `down -v`. The owner may run it locally; CI runs it on pull requests that change `compose.yml`.
- [ ] **Step 2: Write the workflows, following the IOU CI regime as `open-regels/cprmv` has it on `main`** (read `git -C ~/Development/cprmv show origin/main:.github/workflows/<name>.yml` and `SECURITY-PIPELINE.md`; copy their pinned action SHAs, runner `ubuntu-24.04` and comment style):
  - `ci.yml`, job `test`: shellcheck of every script and stub, every bats suite (`vm.bats` with sudo), Task 2's site tests and `caddy validate`; job `smoke` on pull requests that change `deployment/openkat/compose.yml`.
  - `semgrep.yml`, job `scan`: `semgrep ci --no-suppress-errors`, as CPRMV's.
  - `zizmor.yml` ("Supply-chain audit"), job `audit`: zizmor on the workflows and `renovate-config-validator --strict`, as CPRMV's, with no paths filter on `pull_request`.
  - `.semgrepignore` for `docs/` and the bats stubs, each line with its reason.
  - `SECURITY-PIPELINE.md`: which control runs where, adapted from CPRMV's. CPRMV's `dependency-audit`, `dependency-review` and `sbom` have no counterpart: this repository has no package manifest, and its only dependencies are the images Renovate pins by digest. Say so in the file.
- [ ] **Step 3: Write `renovate.json`** in CPRMV's form (`config:recommended`, `helpers:pinGitHubActionDigests`, `docker:pinDigests`, `minimumReleaseAge` 14 days, `prConcurrentLimit` 2, `internalChecksFilter` strict, the same `vulnerabilityAlerts`, majors behind Dependency Dashboard approval, runner-image majors disabled), no `automerge`, plus: for `openkat-*`, `postgres`, `xtdb-http-multinode`: `matchUpdateTypes: ["major","minor"]`, `enabled: false`, with a description pointing at design 6.5; the five OpenKAT images in one group. Leave out CPRMV's pip rules.
- [ ] **Step 4: Write `README.md`**, the runbook: what runs where; going live (design 6.11); upgrading (hold, merge, read the status, release); the status states and what to do in each; restoring a snapshot by hand then `adopt`; the restore test (design 6.7); `allow-my-ip.sh`; where the logs are (`journalctl -u openkat-reconcile.service`).
- [ ] **Step 5: Write `SCOPE.md`** with the candidate table of design 6.9, a column `Confirmed` empty for every host, and the rule that only confirmed hosts get a clearance level.
- [ ] **Step 6: Run** `actionlint .github/workflows/ci.yml` if installed, and every bats suite once more serially. Expected: pass; report counts per file.
- [ ] **Step 7: Stage, report, ask** (`ci: checks, Renovate, runbook and scan scope`). Then hand the owner: push `feat/openkat-vm`, open pull request A. Before it merges, the assistant writes `~/openkat-ruleset.sh` creating the ruleset "main gate" on `main` as CPRMV's "main promotion gate" has it (deletion, non-fast-forward, pull request with merge only, required checks `audit`, `scan`, `test`); the owner runs it, and enables the repository in Semgrep.

### Task 13: Go-live (owner runs, assistant checks)

Each step as design 6.11. The assistant prepares each command as `! bash ~/<script>.sh` where long, and checks the result before the next.

- [ ] **Step 1:** Pull request A merged (by the owner).
- [ ] **Step 2:** Owner: `provision.sh`. Assistant, read-only: the VM's cloud-init tag (`az vm show`) and that the NSG rules for 443 and 22 have one source each (without printing it). Owner, through an SSH tunnel: the status reads `held`, reason `waiting for secrets`.
- [ ] **Step 3:** Owner: `owner.sh send secrets`, then `owner.sh release`. Assistant: through the tunnel, state `running` and the release id of `main`.
- [ ] **Step 4:** Owner: `owner.sh generate`, `owner.sh send superuser`, first sign-in with two-factor set-up through the tunnel.
- [ ] **Step 5:** Owner: `cutover-dns.sh`. Assistant: `dig +short openkat.open-regels.nl`, then the certificate (`openssl s_client`), from the owner's address.
- [ ] **Step 6:** Owner: `owner.sh check`; organisation *IOU* created in the UI.
- [ ] **Step 7:** Assistant: confirm each `SCOPE.md` candidate (DNS record, resource in C1427); owner confirms the list; a pull request fills `Confirmed`; owner enters only those hosts with a clearance level.
- [ ] **Step 8:** The restore test (design 6.7), owner running the Azure steps; the test resource group deleted afterwards.
- [ ] **Step 9:** Assistant drafts a comment for ronl-business-api#585 naming OpenKAT as the fourth copy; posted only after the owner approves the text.
