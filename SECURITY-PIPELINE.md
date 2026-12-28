# Pipeline supply-chain posture

Policy: nothing a pipeline downloads or runs may float. Use a commit hash, a digest or an
exact version wherever one exists. This is `open-regels/cprmv`'s light pipeline, without what
this repository has no use for. There is one branch, `main`, and one environment.

**CI deploys nothing and holds no credential for the VM or for Azure.** The VM fetches `main`
by itself. So whoever can merge to `main` decides what runs on the VM, as root in effect: the
ruleset on `main` is the gate to the VM.

## Manual prerequisites

For an admin of the `open-regels` organisation. Tick them off here, with the date.

- [x] `SEMGREP_APP_TOKEN` is a repository secret (25 December 2026).
- [ ] The Renovate (Mend) GitHub App has access to `open-regels/openkat-deploy`. Close its
      onboarding pull request once `renovate.json` is on `main`.
- [ ] Dependabot alerts are enabled. Renovate's fast route for security fixes needs them.
- [ ] Secret scanning and push protection are enabled. They were off on 26 December 2026.
      Check: `gh api repos/open-regels/openkat-deploy --jq .security_and_analysis`
- [ ] The issue label `security` exists, for Renovate's security fixes.
- [ ] The ruleset is on `main`, after `audit`, `scan` and `test` have reported once (see
      [Ruleset](#ruleset)).

## Pinned

| Dependency | Pin | Version | Maintained by |
| --- | --- | --- | --- |
| `actions/checkout` | `3d3c42e5aac5ba805825da76410c181273ba90b1` | v7.0.1 | Renovate |
| `actions/setup-node` | `949feb2413d6458794dcd2491c4babbbce0c15c1` | v7.1.0 | Renovate |
| `zizmorcore/zizmor-action` | `45d7276c9ca790aabd705e31ca99c6185c3e76dd` | v0.8.1 | Renovate |
| `bats-core/bats-core` | `eb7f42f8d608ac693d7a4b67474f6714ea68cfc5`, checked out with `actions/checkout` | v1.14.0 | Renovate |
| Node.js | `node-version` in `zizmor.yml` | 24.22.2 | Renovate; runs the Renovate validator only |
| zizmor | `version` in `zizmor.yml` | 1.29.0 | Renovate; merge the action's update first |
| semgrep | `semgrep==` in `semgrep.yml` | 1.176.1 | by hand |
| Renovate's validator | `renovate@` in `zizmor.yml` | 44.50.3 | by hand |
| The nine images of the stack | tag and digest in `deployment/openkat/compose.yml` | as there | Renovate for digests and patches; by hand for a new version of OpenKAT, PostgreSQL, XTDB or RabbitMQ |
| Docker's signing key for apt | fingerprint in `deployment/openkat/provision/cloud-init.yaml` | | by hand |

Not pinned, on purpose:

- **shellcheck, docker, jq, git** in CI: what the `ubuntu-24.04` image of GitHub ships.
- **cloud-init, python3-yaml, xz-utils, openssh-client** in `ci.yml`: from Ubuntu's archive,
  signed by Ubuntu. They only check files.
- **The dependencies of semgrep and of the Renovate validator.** Only the tools themselves are
  pinned, as in CPRMV.
- **Docker and Ubuntu's packages on the VM.** Ubuntu's security updates install themselves;
  Docker is updated by a person, monthly ([README](README.md#every-month)).
- **The scanner images** that OpenKAT starts itself (`openkat-nmap:latest` and others). OpenKAT
  pulls them by tag. They run on the VM. A known limit of the design.

## Checks

| Check | Workflow | Runs | Required | Covers |
| --- | --- | --- | --- | --- |
| `audit` | `zizmor.yml` | every pull request, `main` | yes | the workflows (zizmor: every action a commit hash, least permissions), and `renovate.json` |
| `scan` | `semgrep.yml` | every pull request, `main` | yes | Semgrep Code and Supply Chain |
| `test` | `ci.yml` | every pull request, `main` | yes | shellcheck, `security.txt` valid for 60 more days, `caddy validate`, `cloud-init schema`, all bats tests but the kill sweeps; `vm.bats` also as root |
| `smoke` | `smoke.yml` | pull requests that change `compose.yml`, the Caddyfile, `reconcile.sh`, `vm/secrets.sh` or the test; by hand | no | the real stack, started once by the real reconciler |
| `kill-sweep` | `kill-sweep.yml` | every night; pull requests that change `reconcile.sh`, `backup.sh` or the sweeps; by hand | no | kills the reconciler and the back-up before each command they run, and checks that OpenKAT comes back |

**Why `smoke` and `kill-sweep` are not required.** They run only for some files. GitHub waits
for a required check that did not start, and never lets such a pull request merge. So look at
them yourself: `smoke` before merging a change of a file that starts it, `kill-sweep` before
merging a change of the reconciler or the back-up.

Required checks match by job name: renaming a job means changing the ruleset. `audit`, `scan`
and `test` have no filter on branches or paths, so no pull request can skip them.

A bats file with fewer results than `@test` entries fails: `deployment/openkat/test/run-bats.sh`
counts.

**Pull requests from a fork** get no secrets, so `scan` fails for them. A contributor pushes a
branch to this repository instead.

**GitHub switches off a scheduled workflow** after 60 days without activity in a public
repository. The nightly `kill-sweep` can stop that way. It can be switched on again under
Actions.

If semgrep.dev does not answer, or the token is revoked, `scan` fails and nothing can be
merged until an admin changes the ruleset.

## Renovate

`renovate.json` follows CPRMV: updates wait until a release is 14 days old, at most two pull
requests are open, and major versions wait in the Dependency Dashboard for approval. Of
OpenKAT, PostgreSQL and XTDB it proposes digests and patches only: a person makes the pull
request for a new version ([README](README.md#upgrading)).
The 14 days stand in two package rules as well: a rule of Semgrep looks for them there, and JSON
has no place for a `nosemgrep` comment.

**Updates from `docker.underdark.nl` never come by themselves.** Renovate has to know how old a
release is, and only Docker Hub says so. For the images of OpenKAT and XTDB it cannot tell, and
then it holds the update back: it stays under the pending checks of the Dependency Dashboard
until somebody ticks it. That is safe, but nobody is told. So look at the dashboard, and at
OpenKAT's releases, every month.

**A Renovate pull request for a new patch version of OpenKAT fails `test`** until a person changes
the version in `deployment/openkat/test/compose.bats` as well, on the branch of that pull request.
That is on purpose: somebody has to look at the release first. A new digest of the same version
does not fail it.

## Ruleset

Rulesets are settings on GitHub, not files, so `.github/rulesets/main.json` is the record of
what the ruleset has to be. CI does not apply it.

| Ruleset | Branch | Required checks |
| --- | --- | --- |
| `main gate` | `main` | `audit`, `scan`, `test` |

It requires a pull request with zero approvals, merged with a merge commit, and it blocks
deleting `main` and force pushes. Nobody can bypass it.
`require_extra_approval_for_unattributed_changes` is off: there is nobody who could give that
extra approval, so it would block the merge.

An admin creates it once, after the three checks have reported on a pull request into `main`: a
required check that never reported blocks every merge.

```
gh api -X POST repos/open-regels/openkat-deploy/rulesets --input .github/rulesets/main.json
```

After a change to the file, with the id from
`gh api repos/open-regels/openkat-deploy/rulesets --jq '.[] | "\(.id) \(.name)"'`:

```
gh api -X PUT repos/open-regels/openkat-deploy/rulesets/<id> --input .github/rulesets/main.json
```

## Findings we accept, and why

- **Semgrep Code false positives** are suppressed in the file: a comment with the reason, then
  `nosemgrep: <full rule id>` above the line.
- **Everything else** is decided in the Semgrep UI with a comment, and gets a row here. A
  finding that is ignored there without a row here is a gap.

| Where | Rule or advisory | Decision | Reason | Look again when |
| --- | --- | --- | --- | --- |
| | | none yet | | |

`.semgrepignore` leaves out the design documents and the stand-ins for commands in the tests.

## Not carried over from CPRMV, and why

- **The requirements review, dependency audit, dependency review and SBOM.** They read the
  packages of an application. This repository has none: only images, by digest, which others
  build.
- **Build, publish, attest and deploy jobs.** Nothing is built here, and the VM fetches `main`
  itself.
- **The coverage floor.** There is no coverage for shell scripts here; the bats tests and the
  kill sweeps take its place.
