# AutomatedPatching

A Windows service, a PowerShell engine and a small website that patch a **two-site Hyper-V estate** the way an orchestrator would: fail one site over, patch it, reboot only what needs rebooting, fail back, then do the same to the other site. Windows updates are delivered by [Action1](https://www.action1.com/); Ubuntu VMs are patched over SSH; Docker compose stacks are updated with a health check and rollback.

It was written for one specific homelab (two sites, an Exchange DAG, a SQL Server availability group, domain controllers, Veeam, a handful of Ubuntu VMs) and it has run live cycles there. It is **not** a general-purpose product. Treat it as a worked example you adapt, read it before you run it, and expect to change things.

> The `GBC` prefix in service, file and group names is left over from the environment it was built for. It is cosmetic. Host names, addresses, domain and Action1 identifiers in this repository are placeholders.

## What a cycle does

```
PREP     gates -> pause Veeam jobs -> pause alerts (RollCall, Cloudflare)
SIDE 1   gates -> plan -> checkpoints -> canary VM first -> fail over (drain Exchange, move the SQL AG
         and cluster roles to the other site) -> patch via Action1 -> Ubuntu apt and Docker -> assess
         -> notice -> stop guests -> reboot host (only if it needs it) -> start guests
         -> reboot VMs (only the ones that need it) -> post-boot checks -> fail back -> soak
         -> remove checkpoints
SIDE 2   the same, with the roles swapped
FINAL    health snapshot -> resume Veeam jobs -> resume alerts -> run report (saved, and emailed)
```

Design points worth knowing:

- **The executor of each side is the host of the *other* side.** The side being patched cannot run its own orchestration while it is being failed over and rebooted. The two hosts run the same service and hand over to each other (status `Handoff`), so nothing waits for a person between sites.
- **Reboots are conditional.** The host reboots only if it needs one; a VM reboots only if only that VM needs one.
- **Safety gates** run before anything is touched: DAG and AG health, cluster quorum and witness, free space on the hosts, no running Veeam sessions, Action1 reachable. A brief blip is waited out rather than blocking the cycle.
- **A canary VM** is patched, rebooted and watched before the real servers. If it fails, the cycle stops before real servers are touched.
- **Resumable.** State is kept in `state.json`. A cycle that is interrupted can be resumed or recovered from the website, which also lists any checkpoints that still need removing.
- **A failure on one machine does not stop the cycle.** That machine is left alone (not rebooted), the cycle carries on, and it finishes as *Done with warnings*, with the unpatched machines named on the page, in the log, in the report and in the email subject.

Run states shown on the page: `Idle`, `Running`, `Handoff`, `Hold`, `Blocked`, `Done` (shown as *Done with warnings* when any warning was raised), `Failed`, `Aborted`, `Interrupted`, `Recovered`.

### Automatic cycles

When enabled, the starter host checks Action1 on a schedule and starts a cycle by itself **only when at least `MinPending` critical updates are missing** across the patch targets. Updates rated "other" never start a cycle on their own, but they are included in the run once one starts (or when you press *Start cycle*). The same set of critical updates will not start a second automatic cycle within seven days.

### Ubuntu and Docker

Ubuntu VMs are reached over SSH as an unprivileged user. That user may run exactly one program as root through sudo, the **patch agent** (`/usr/local/sbin/gbc-patch-agent`), which does:

- `status`: package and reboot state, packages held back
- `apt`: `apt-get update`, then `full-upgrade` (a plain `upgrade` never installs a new package, so new kernels would be held back for ever). If a `full-upgrade` would *remove* packages, the agent falls back to plain `upgrade` and the engine raises a warning for a person to look at; it never removes packages unattended.
- `docker`: update compose projects with a health check and rollback

The engine reboots a VM only when the agent reports `reboot=yes`. The agent is installed by hand, once per VM, so an older agent can still be there; the engine logs the agent version it finds and keeps working with it. To move a VM to a newer agent run `dist/gbc_ubuntu_agent_update.sh` as root on it (it replaces only the agent program).

### Integrations (all optional except Action1)

| Integration | What it is used for |
|---|---|
| Action1 | Required. The engine reads an automation (default name `ORCH-Patch`, which must contain only a *Deploy Update* action) and launches it for the machines of one side at a time, then reads missing-update counts. |
| Veeam Backup and Replication | Backup jobs are disabled for the cycle and re-enabled at the end; the cycle waits for running sessions to finish. |
| RollCall | Alerts for the machines being patched are paused for the cycle and resumed at the end. Only machines this cycle paused are resumed. |
| Cloudflare | Load-balancing health notification policies that are on at the start are switched off and back on at the end (the origins go unhealthy on purpose while a side is patched). The change is read back, retried once, and only then reported. |
| SMTP | An HTML run report is emailed when a cycle completes or stops. A **Send test report** button on the page checks the mail settings without waiting for a cycle. |

A problem in RollCall, Cloudflare or mail is only ever a warning. It never stops a cycle.

## The website

Each Hyper-V host serves the same page over HTTPS (default port 8443): live status and progress, controls (check now, dry run, start, resume, abort, recover), a **merged live log of both hosts**, per-machine results, a health snapshot (clusters, DAG copies, SQL, Hyper-V), run reports, history and all settings. Sign-in is Active Directory (the user must be in the configured admin group). The page is a single self-contained HTML file with no external requests.

## Repository layout

```
src/service/GBC_Action1.cs        Windows service (C# 5): website, sign-in, host-to-host sync, settings, schedules, hosts the engine
src/engine/engine.ps1             the orchestration engine (Windows PowerShell 5.1), hosted in-process by the service
src/engine/veeam.ps1              Veeam helper run on the Veeam server
src/web/index.html                the website (one file, plain JavaScript)
src/installers/glue_dc.ps1        script 1: Active Directory and Group Policy side of the install
src/installers/glue_hv.ps1        script 2: installs both Hyper-V hosts (the engine, service and website are embedded at build time)
src/ubuntu/gbc_ubuntu_agent.sh    one-time setup of the patch agent on an Ubuntu VM
tools/build.py                    joins the sources into the installers in dist/ (needs only Python 3)
tools/psparse.py pslint.py cslint.py   parse-only checkers used while developing (see below)
```

`dist/` is generated and is not committed.

## Requirements

- Two Hyper-V hosts (one per site) in an Active Directory domain, with WinRM between them and to every patch target and to the Veeam server.
- The patch targets as VMs on those hosts: per site one Exchange server in a DAG, one SQL Server in an availability group, one domain controller. The engine drives these with the Exchange management tools, SQL queries, FailoverClusters and Hyper-V cmdlets.
- Windows PowerShell 5.1 and the .NET Framework 4 C# compiler (`csc.exe`) that ship with Windows. The service is compiled on each host during install, which is why the C# is kept to C# 5.
- An Action1 organisation with an API client, and the `ORCH-Patch` automation described above.
- AD Certificate Services (a certificate for the website; the installer tries a `WebServer` template, then `Machine`).
- Optional: Veeam B&R (its PowerShell module is driven through PowerShell 7, so `pwsh` must be installed on the Veeam server), RollCall, a Cloudflare API token, an SMTP relay, Ubuntu VMs with `openssh-server`.

Action1's API base defaults to the EU region (`https://app.eu.action1.com/api/3.0`); change `A1Base` in Settings for another region.

## Installing

1. **Edit the environment block** at the top of `src/installers/glue_hv.ps1` (domain, host names, site layout, optional Ubuntu hosts and RollCall address), and `$HostNames` in `src/installers/glue_dc.ps1`. Both scripts stop immediately while the examples are still in place.
2. Build: `python3 tools/build.py`
3. On a domain controller, elevated, as a domain admin: `.\GBC_Action1_1_DC.ps1` (shows the plan), then `-Go`. This creates the service account and the website sign-in group, adds the account to the groups it needs, and grants *Log on as a service* in Group Policy (backing up each GPO it edits first).
4. After replication, on the first Hyper-V host: `.\GBC_Action1_2_HV.ps1` (plan), then `-Go`. It prompts for the service-account password, grants the Exchange role, local-admin and SQL rights, copies the source to both hosts, compiles it, gets a certificate, binds it, opens the port, and installs and starts the service on both hosts. It refuses to run while a cycle is `Running` or `Handoff`.
5. Sign in to the website, fill in the Action1 organisation, client id and client secret (and any optional integrations) under *Settings*, then press *Dry run* before the first real cycle.
6. For Ubuntu VMs: edit `ALLOW_FROM` (and optionally paste the hosts' public keys into `PUBKEYS`) in `src/ubuntu/gbc_ubuntu_agent.sh`, then run `sudo bash gbc_ubuntu_agent.sh` on each VM. It creates the user, installs the agent, limits sudo to that one program, and opens tcp/22 in `ufw` for the two hosts only. The script stops while `ALLOW_FROM` holds the example addresses.

Both installers show what they would do and change nothing unless run with `-Go`.

## Security notes

Read these before installing; the design has real privilege.

- **The service account is domain-admin equivalent.** Script 1 adds it to the domain *Administrators* group so it can reboot and check domain controllers. It is also a local administrator on every patch target. Give it a long password and keep it in a password manager.
- Anyone in the website's admin group can start, abort and recover cycles and change settings. The website listens on the hosts only and should not be exposed beyond your management network.
- Secrets (Action1 client secret, RollCall key, Cloudflare token, SMTP password, the host-to-host key) are stored encrypted with DPAPI in the service configuration and are never written into the scripts or logs. The settings page never sends a stored secret back to the browser.
- Host-to-host calls are signed with an HMAC over time, method, path and body. Website sessions use an `HttpOnly; Secure; SameSite=Strict` cookie, and every state-changing request needs a custom header.
- The Ubuntu user can run only the patch agent as root, and that program is root-owned. Because only the agent may be run, the engine cannot update it itself; updating means running the update script on each VM.

## Developing

`tools/build.py` writes pure ASCII (Windows PowerShell 5.1 reads a script without a byte-order mark in the local code page) and refuses a source line that would end an embedded here-string early. The checkers parse only and execute nothing:

```
pip install tree-sitter tree-sitter-powershell tree-sitter-c-sharp
python3 tools/psparse.py dist/GBC_Action1_2_HV.ps1   # PowerShell syntax errors (a third-party grammar: needs a human look)
python3 tools/pslint.py  dist/GBC_Action1_2_HV.ps1   # balanced quotes, braces, here-strings; PowerShell 7-only syntax
python3 tools/cslint.py  src/service/GBC_Action1.cs  # syntax newer than C# 5
bash -n src/ubuntu/gbc_ubuntu_agent.sh
```

These catch syntax slips, not behaviour. Nothing here replaces a dry run on your own estate.

## Status and licence

Provided as is, with no warranty. It patches production servers, fails clusters over and reboots machines; test it on a lab first. There is no licence file yet, so all rights are reserved until one is added.
