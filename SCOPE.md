# What OpenKAT may scan

This is the complete list. OpenKAT itself cannot be told to stay within a domain, so the
rule is ours: **only a host that is confirmed here is given a clearance level in OpenKAT.** The
level says how far OpenKAT may go, from L0 (nothing) to L4. It also spreads to other objects:
see [below](#a-level-spreads-read-this-before-you-give-one).

- `Confirmed` is empty until the product owner has confirmed that host. It then holds the
  date, as `yyyy-mm-dd`.
- The list changes only through a pull request that says why.
- A host that is taken off the list also loses its clearance level in OpenKAT.
- Enter each host in OpenKAT as a `Hostname`, never as an address.
- Nothing outside `open-regels.nl` and `open-rules.eu`.

The scope is these primary IOU components: TTL editor, Linked Data Explorer, RONL Business API
and Norm Editor. The hosts come from the DNS zones on 29 November and 25 December 2026.

On 26 December 2026 the product owner confirmed all of them. The hosts of the Norm Editor run in
the subscription Platform Regelbeheer 2025 - C1427, the others in PDR - C1380. Both are ours, and
each host was looked up there on that day.

| Component | Host | Runs on | Confirmed |
| --- | --- | --- | --- |
| TTL editor | `cpsv-editor.open-regels.nl` | Static Web App | 2026-12-26 |
| TTL editor | `acc.cpsv-editor.open-regels.nl` | Static Web App | 2026-12-26 |
| TTL editor | `ttl.open-regels.nl` | Static Web App | 2026-12-26 |
| TTL editor | `cpsv.open-regels.nl` | Static Web App | 2026-12-26 |
| TTL editor | `acc.cpsv.open-regels.nl` | Static Web App | 2026-12-26 |
| Linked Data Explorer | `linkeddata.open-regels.nl` | Static Web App | 2026-12-26 |
| Linked Data Explorer | `acc.linkeddata.open-regels.nl` | Static Web App | 2026-12-26 |
| Linked Data Explorer | `backend.linkeddata.open-regels.nl` | App Service | 2026-12-26 |
| Linked Data Explorer | `acc.backend.linkeddata.open-regels.nl` | App Service | 2026-12-26 |
| RONL Business API | `mijn.open-regels.nl` | Static Web App | 2026-12-26 |
| RONL Business API | `acc.mijn.open-regels.nl` | Static Web App | 2026-12-26 |
| RONL Business API | `api.open-regels.nl` | App Service | 2026-12-26 |
| RONL Business API | `acc.api.open-regels.nl` | App Service | 2026-12-26 |
| Norm Editor | `norm-editor.open-regels.nl` | Application Gateway | 2026-12-26 |
| Norm Editor | `www.norm-editor.open-regels.nl` | Application Gateway | 2026-12-26 |
| Norm Editor | `acc.norm-editor.open-regels.nl` | Application Gateway | 2026-12-26 |

## Before you confirm a host

1. The host is still in the DNS zone and belongs to the component in the table.
2. What it points to runs in one of our own subscriptions, Platform Regelbeheer 2025 - C1427 or
   PDR - C1380. A name that points to somebody else's service stays out.
3. You accept that it is scanned, also when it is a production host.

## A level spreads: read this before you give one

**OpenKAT passes a clearance level on by itself.** This was tried with v1.23.0; the part
about name servers comes from its source code:

| You give a host | OpenKAT gives by itself |
| --- | --- |
| L1 | its address L1; its DNS zone L1, and with that every host it knows in that zone L1; the name servers of the zone L1, also when they are somebody else's, with their addresses and their zone |
| L2 | **its address L2**; the zone and the other hosts in it still L1 |

- **L1** looks things up: in DNS, and in public registers about names and addresses. That all
  known hosts of `open-regels.nl` and the name servers get L1 cannot be avoided. There is one
  exception: the plugin `adr-validator` (API Design Rules) is L1 too, and requests the address of
  an API itself. It only works on a `RESTAPI` object, which gets no level from a host: do not give
  one a level by hand.
- **L2** and higher contact the host. The port scans (`nmap`) work on the **address**. Most
  hosts share theirs: the Application Gateways can front other sites of ours, and Static Web
  Apps and App Service use addresses that other customers of Azure use too. At L2 those would
  be scanned as well.

So:

| Runs on | Give the host | Why |
| --- | --- | --- |
| VM | at most L2 | the address is only ours |
| Static Web App, App Service, Application Gateway | L1, not higher | the address is shared |

L3 and L4 are intrusive. They need a pull request here first, also for a VM.

A shared host can only go to L2 by a decision of the product owner, in a pull request to this
file. Then, in OpenKAT, first set **each address** of that host to `Declared` with level 0: that
stops the spreading. An address of Azure can change, and a new one gets the level of the host
again, so this has to be looked at regularly.

After each change, look in OpenKAT under **Objects** at the addresses (`IPAddressV4` and
`IPAddressV6`) that have level 2 or higher. Only the addresses of our VMs may be there.

## Not in scope

**CPRMV**, by decision of the product owner for the first deployment (26 December 2026):
`cprmv.open-regels.nl` and `acc.cprmv.open-regels.nl`. `cprmv.open-rules.eu` is left out with
them, because it has the same address as `cprmv.open-regels.nl`: a scan of one is a scan of both.
Do not enter them in OpenKAT. When OpenKAT finds them by itself, they can still get L1, as
described above.

Everything else: the other IOU hosts, hosts at other providers, and services of others such as
TriplyDB. A pull request to this file can add a host of our own.
