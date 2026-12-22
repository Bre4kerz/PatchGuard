<div align="center">

# PatchGuard

**Scan and patch Windows Server vulnerabilities from one window, without WSUS.**

[![License: MIT](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)
![PowerShell 5.1+](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell&logoColor=white)
![Windows Server 2016-2025](https://img.shields.io/badge/Windows%20Server-2016%E2%80%932025-0078D6)
[![Release](https://img.shields.io/github/v/release/Bre4kerz/PatchGuard)](https://github.com/Bre4kerz/PatchGuard/releases)

![PatchGuard installing the first ring](docs/installing.png)

<sub>All the screenshots are from the demo mode: the servers are invented.</sub>

</div>

PatchGuard is a PowerShell tool that inventories your Windows servers, checks them against the Microsoft Security Response Center (MSRC) bulletins and the CISA Known Exploited Vulnerabilities (KEV) catalog, builds a patch plan and installs it in approval-gated rings. It never reboots a server on its own.

**New in v1.1:** a window with everything, a restore point with rollback, and checks of services, web sites and databases before and after each patch. See the [changelog](CHANGELOG.md).

**New in v1.1.1:** what stops an installation (a closed firewall, port 445, little free space) is fixed from the window.

## Why

Patching dozens of servers by hand every month does not scale, and many small and mid-size environments have no WSUS. PatchGuard answers three questions for every server: what is missing, how urgent it is, and how to install it safely.

## Screenshots

| Inventory | Vulnerabilities |
|---|---|
| ![Every server, its build, roles and access](docs/inventory.png) | ![Exploited vulnerabilities and where they are open](docs/vulnerabilities.png) |
| **The patch is in, but a web site stopped working** | **Reboot, in order and only when you confirm it** |
| ![Before and after of each check, with roll back](docs/checks.png) | ![The reboot dialog](docs/reboot.png) |

It follows the light or dark theme of Windows:

![Dark theme](docs/dark.png)

## Features

- **One window** for patching, inventory, vulnerabilities, packages, reports and requirements. It is WPF from PowerShell: nothing to install. Without a desktop (Server Core), text menus do the same.
- **Inventory** of the servers from Active Directory, or from a `servers.txt` list on machines outside a domain (for example Hyper-V hosts).
- **Vulnerability check** of Windows (build and UBR), .NET 4.x / 3.5 and SQL Server (`PatchLevel` per instance) against MSRC and CISA KEV, with a local `baseline.json` fallback when there is no internet.
- **Role-aware**: detects DC, IIS, ASP.NET, SQL, Hyper-V, Exchange, SharePoint, AD FS, DNS, RRAS, iSCSI and OpenSSH, and only flags the CVEs that apply to each server.
- **Prioritization**: exploited and KEV vulnerabilities, exposed roles, CVSS and DCs go first.
- **Watchlist** of specific CVEs you want to track (`vigilancia.json`).
- **Installation in rings** with confirmations, through the Windows Update API inside each server, launched as a SYSTEM task. It does not depend on WinRM.
- **Local packages**: download each `.msu` once and copy it over SMB, so servers need no internet, proxy or WSUS approval.
- **SQL Server CU/GDR** installation, always manual and with backup confirmation.
- **Checks before and after**: services, IIS sites, SQL databases, DC health, ports, and your own checks. A server is only `VERIFIED` if what worked before still works.
- **Restore point and rollback**: uninstalls only what PatchGuard added.
- **Reboots** at the time you choose, or right now in a safe order: DCs, SQL and cluster nodes one at a time, and this machine last.
- **HTML and CSV reports**, with what changed since the previous one, and by email.
- **Fixes what gets in the way**: opens the firewall of a server only for the PatchGuard machine, or frees the Windows Update cache, and installs again. It can leave the firewall as it was.
- **Demo mode** with 15 invented servers, to try it without touching the network.

## Safety first

- **Read-only by default.** Analyzing never changes anything on the servers.
- **Never reboots on its own.** Reboots only happen when you confirm them, now or at the date and time you choose.
- **Approval-gated.** Nothing is installed, rebooted or rolled back without a dialog that says what is going to happen (in the text menus, typed words such as `INSTALL` and `BACKUP OK`).
- **No restore point, no install.** If it cannot be created, that server is not touched.
- **Verified packages.** The SHA256 of each package is checked on the server before running it.
- **Critical roles stay manual.** DCs, SQL, Hyper-V, Exchange, SharePoint, AD FS and cluster nodes are never installed in a ring; they go one selection at a time, after a backup confirmation.
- **Pilot ring first.** Ring N only runs after the previous rings are verified.
- **Defensive by design.** Server names from CSV files are validated before building any path, and nothing is deleted when a name looks wrong.

## Requirements

- Windows Server 2016 or later with PowerShell 5.1 and the ActiveDirectory module (RSAT). Server 2016, 2019, 2022 and 2025 are supported as targets.
- An account with local admin on the servers (Domain Admin or a dedicated group).
- From the PatchGuard machine to the servers: SMB (445), Remote Registry and remote Task Scheduler (RPC 135 and dynamic ports).
- HTTPS out to `api.msrc.microsoft.com` and `www.cisa.gov`. Without internet it uses `baseline.json`.
- To download packages locally: `www.catalog.update.microsoft.com` (443), `download.windowsupdate.com` (80) and `dl.delivery.mp.microsoft.com` (80).

## Quick start

1. Download the latest [release](https://github.com/Bre4kerz/PatchGuard/releases) and copy the folder to `C:\PatchGuard` on a DC or management server.
2. Unblock the files:
   ```powershell
   Get-ChildItem C:\PatchGuard -Recurse | Unblock-File
   ```
3. Open PatchGuard once: it creates `config.json` from `defaults`. Then fill in **Settings** (Requirements tab): client name, servers to exclude and proxy if needed.
4. Restrict the folder to administrators: it stores the inventory of the whole network.
5. Try the demo first: double click `PatchGuard demo.cmd`. It uses invented servers and does not touch the network.
6. Double click `PatchGuard.cmd` (Windows asks for administrator permission), or:
   ```powershell
   cd C:\PatchGuard
   .\Start-PatchGuard.ps1              # the window
   .\Start-PatchGuard.ps1 -Demo        # the window with 15 invented servers
   .\Start-PatchGuard.ps1 -Console     # text menus: S = scan (read only), I = install (with approval)
   .\Start-PatchGuard.ps1 -Automatic   # scan everything in one go, for a scheduled task
   ```

**To update:** close PatchGuard and copy the new version on top of the folder. Your settings, watchlist, checks, plan and records are kept.

Reports are saved in `Reports\` (HTML and CSV) and logs in `Logs\`. Run **Check** in the Requirements tab (option `C` or `6` in the text menus) the first time you use it in a new environment.

## How it works

```
1 Analyze        inventory + MSRC + KEV, and creates the plan (read only)
2 Rings          assign and approve
3 Check offer    what each server would install (optional)
4 Download       packages, before the window (optional)
5 Install ring   checks + restore point + patch, ring by ring
6 Install manual DC, SQL, Hyper-V, clusters: with a backup
T Reboot         now or on a date
7 Verify         final build and the same checks as before
R Roll back      only if something broke
```

The numbers are the keys, the same in the window and in the text menus.

### How the status is decided

| Component | What it compares |
|---|---|
| Windows (includes IIS) | Build and UBR against the fixed build |
| .NET 4.x and 3.5 (ASP.NET) | Highest version of the main framework files |
| SQL Server | `PatchLevel` of each instance, in its branch (GDR or CU) |

Statuses: `OK`, `OUTDATED`, `REVIEW`, `NO ACCESS`, `UNSUPPORTED`, `NO MSRC DATA`, `NO MSRC ROW`. Priority adds up exploited or KEV vulnerabilities, exposed role (IIS, ASP.NET), CVSS and whether it is a DC. Priority levels: Maximum, Critical, High, Medium.

## Documentation

The steps name the options of the text menus; the buttons of the window do the same.

<details>
<summary><b>The window</b></summary>

The line under the toolbar always says **what comes next** and gives the button for it. With nothing done yet it starts in Analyze; then Rings, Install ring 1, Reboot, Verify, Install ring 2...

| Tab | What it is for |
|---|---|
| Patching | The servers of the plan, grouped by ring, with a progress bar per server. Below: the installation line by line, the checks before and after, the restore point and the history |
| Inventory | Every server and how it is: system, build, roles, .NET, SQL, last boot, access. Filters by state |
| Vulnerabilities | The ones being exploited that are open on your servers, and the ones you follow (`vigilancia.json`) |
| Packages | The packages of the plan, and where the servers take their patches from |
| Reports | The reports made, what changed since the previous one, and sending by email |
| Requirements | What this machine and the servers need, repairs, and the settings |

The keys of the menus still work (they are next to each button): `1` analyze, `2` rings, `3` check offer, `4` download, `5` install ring, `6` install manual, `7` verify, `T` reboot, `R` roll back, `D` set aside, `9` restore Windows Update. `Ctrl+F` searches a server, a KB or a CVE in every tab, `F5` reads the files again and `Esc` closes a dialog.

- **Nothing is installed, rebooted or rolled back without a dialog that says what is going to happen.** Manual servers (DC, SQL, Hyper-V, cluster...) ask for the backup confirmation. It never reboots by itself.
- One operation at a time. The window does not freeze: the line shows what it is doing, the percentage and the time. **Stop** starts no more servers and stops waiting; what is already being installed goes on in the server, and Verify picks it up.
- If you close the window during an installation, the same: it goes on in the servers.
- What the console used to write is in the **Activity** tab, and in `Logs\`.
- A new analysis creates a new plan and keeps the rings you had chosen (and the approval, if the patch is the same).
- Settings (Requirements tab, Edit settings) changes `config.json`; the previous one is kept in `config.previous.json`. The theme follows Windows (light or dark) or can be fixed there.
- **Add server** and **Exclude** write `Agregar` and `Excluir` in `config.json`. Added servers are read even if they are not in Active Directory.
- The window and the menus share the same files (plan, records, packages): you can go from one to the other, but not install from both at the same time.

</details>

<details>
<summary><b>What PatchGuard fixes by itself, and port 445 closed</b></summary>

When a server cannot be installed for one of these reasons, the notice has the button **Fix and install**: it fixes it and installs again. The same fixes are in Requirements, **Repair**, to do them before.

| Problem | What it does |
|---|---|
| The firewall blocks remote scheduled tasks | Enables the rules `Remote Scheduled Tasks Management` on that server, only for the address of this machine. It goes through SMB with a temporary service that runs `Firewall-Local.ps1` once and is deleted. **Close firewall** (Requirements) leaves the rules as they were |
| Port 445 is closed, but the server answers WinRM or WMI | Creates on the server the rule `PatchGuard_445`, only for the address of this machine. **Close firewall** deletes it |
| Less free space than `EspacioMinimoGB` | Empties `C:\Windows\SoftwareDistribution\Download`, the Windows Update cache. Nothing else is deleted |
| Remote Registry stopped | Starts it |

**Port 445 closed and nothing else to go in through.** Requirements, **Open by policy**: creates the group policy `PatchGuard access`, which opens port 445 and remote scheduled tasks only for the address of this machine and only on the servers you check. It is linked to their OUs. They pick it up by themselves in up to two hours, without rebooting. PatchGuard looks every minute while it is open and says which ones opened. It needs a Domain Admin and a machine of the domain. **Close firewall** deletes the policy. It does not help if what blocks is the firewall of the network or of the antivirus.

**Open now** does not wait, with or without the policy. It gives the command that opens the port, to run it on the server as administrator, and three ways to get there:

- **Remote Desktop**: opens the connection with the command already copied; you paste it.
- **Copy command**: for the console of an antivirus that runs commands on several servers at once.
- **Through Hyper-V**: PatchGuard goes into the virtual machines through their host (PowerShell Direct), without using their network. It asks for an account that is an administrator inside them, uses it once and does not save it. The host needs WinRM, and both need Windows Server 2016 or later.

`No answer` in the Port 445 column means that nothing answered: the server is off, or its firewall closes everything. The date of its last sign-in to the domain helps to tell; after more than 45 days PatchGuard takes it as off or retired and does not offer the policy.

Outside a domain (a Hyper-V host with `servers.txt`) there is no policy: only WinRM or WMI, with an account that is an administrator on those servers.

Without asking:

- After a reboot or a verification it **reads those servers again**: build, last boot and what is missing.
- **Between two patches** of the same server it compares services and checks with those from before. If something stopped, it does not go on with the next patch until you review it.
- A SQL instance whose service is **disabled** is not patched: it shows as `REVIEW`.
- A Veeam server (role `Veeam`) is always manual, and the reboot dialog reminds you to check that no backup is running.
- If PatchGuard is inside a **temporary Windows profile**, it offers to copy itself to `C:\PatchGuard`: Windows deletes that profile when you sign out.

An antivirus or XDR can block the temporary service. Then PatchGuard says so and the rules are enabled by hand.

</details>

<details>
<summary><b>Watchlist of specific CVEs (vigilancia.json)</b></summary>

List of CVEs that you want to check even if they already appear in the general cross-check. Each one carries the role that needs it (`Roles`), the affected builds if applicable (`Builds`), the priority and the patch type (`Windows`, `DotNet`, `Exchange`, `SharePoint`). The scan detects the active roles, crosses each CVE only with the servers that have the role, and gives the KB and the target build. It is shown when evaluating (option 3 or 4) and in the installation plan (column `WatchedCVEs`), and is saved in `Reports\Watchlist_*.csv`.

- The fixed build comes from the MSRC bulletins per CVE. If the CVE is not in the downloaded months it shows `NO MSRC DATA`: raise `MesesMSRC` (now 6) or check the ID.
- Exchange and SharePoint show as `REVIEW` with the target build: they are patched by hand. Servers with Exchange, SharePoint or AD FS always go in MANUAL.
- Roles are detected by an installed, non-disabled service (AD FS, RRAS, DNS, sshd, iSCSI) or by the install key (Exchange); SharePoint by the SPTimerV4 service. Confirm once on a server of each role.

</details>

<details>
<summary><b>Installation step by step (menu I)</b></summary>

Interactive only. It never reboots servers on its own. It installs with the Windows Update API (WUA) **inside each server**, launched as a SYSTEM task: it does not depend on WinRM.

1. **Analyze and create a plan (option 1).** Shows per server and per role what each one is missing, crosses the `vigilancia.json` list and generates `Plans\plan_*.csv` with the columns `Reason` and `WatchedCVEs`. It also leaves `Reports\Analysis_*.csv` and `Reports\Watchlist_*.csv`.
2. **Assign rings and approve automatically (option 2).** No need to edit the CSV row by row. It first shows what it would do and only saves if you type `APPROVE` (it leaves a `backup_plan_*.csv` of the original). Rules:
   - **Ring 1 (pilot):** those in `Instalacion.Auto.Pilotos`; if you set none, the `CantidadPiloto` (3) lowest-risk ones: test/OLD names (`-T001`, `TEST`, `-OLD`...), then no special role.
   - **Ring 2:** servers with no special role (files, backups, etc.). **Ring 3:** those with IIS or ASP.NET. Change them with `AnilloSinRol` and `AnilloWeb`.
   - **MANUAL** (DC, SQL, Hyper-V, Exchange, SharePoint, AD FS): not touched here. They are approved when installed (option 6), with the `BACKUP OK` confirmation.
   - **Exclude:** those in `Instalacion.Auto.Excluir` are never assigned nor approved. Rings you define in `Instalacion.Anillos` and what you already wrote in the `Approve` column (`YES` or `NO`) are respected.
   - **Protection:** if a target looks misread (for example `2.0.50727.90774` against `2.0.50727.9047` installed), that row is not approved and the `Note` column explains it.

   You can still adjust the CSV by hand (`Approve` and `Ring`) and run option 2 again: it only fills what is empty.
3. **Check offer (option 3).** Each approved server searches for its KBs and says `OFFERED`, `ALREADY INSTALLED` or `NOT OFFERED` (with what it does offer). It installs nothing. Do it before installing: it detects KBs not approved in WSUS. If a row carries several KBs (`KB5137289, KB5137290`) they are alternatives: the one the server offers is installed.
4. **Download packages (option 4, optional).** See *Local packages* below.
5. **Install ring (option 5).** Shows the approved rings and asks for the number. It simulates first (Enter). With `INSTALL` it copies only the script and the KB list (folder restricted to SYSTEM and administrators), creates the task and confirms it started. Ring N requires the previous ones to be `VERIFIED`. If some servers failed and you cannot move on, use **option D (defer)**: it moves the failed servers to ring `DEFERRED` (still approved; the original ring is kept in the `Note` column and the plan is backed up), so the next ring is no longer blocked. To retry them, option 5 with ring `DEFERRED`; to put them back, option D and type `RETURN`.
6. **MANUAL (option 6).** Lists the plan's MANUAL servers with their roles and lets you pick **several at once**: numbers (`1,3,5`), names, `ALL`, or a role (`SQL`, `DC`, `Hyper-V`...; e.g. `SQL,2`). One source choice, one `INSTALL` and **one `BACKUP OK`** for the whole selection; they install in parallel with the same live panel. It installs their Windows, .NET and SQL rows. If the selection has several DCs, it reminds you to reboot them at different times. A row marked `NO` in `Approve` is skipped.
7. **Reboot (option T).** When the red **REBOOT REQUIRED** box appears, choose the servers, the date and time (`yyyy-MM-dd HH:mm`, or `HH:mm` for today, server local time) and confirm with `REBOOT`. It creates a one-time `PatchGuard_Reboot` task (SYSTEM) on each server that runs `shutdown /r /t 120` (`shutdown /a` cancels it). Tasks are recorded in `Data\reboots.csv`; `CANCEL` removes them. If a patch needs a reboot before the next one (e.g. KB5062560 on Server 2016), installation stops there: do not install anything else on that server until it is rebooted.
8. **Verify (option 7).** Compares the final build, restores Windows Update and deletes the task and files. Servers that need another step become `READY TO CONTINUE` and option 7 offers to continue. Each server's log is saved in `Logs\Install_<server>_*.log`.

States: `LAUNCHED`, `IN PROGRESS`, `INSTALLED`, `REBOOT`, `PRE-REBOOT`, `REBOOT PENDING`, `READY TO CONTINUE`, `VERIFIED`, `NOT REACHED`, `FAILED`, `ABORTED`, `DID NOT START`, `INTERRUPTED`, `NO RESULT`.

While installing, PatchGuard pauses Windows Update with the `NoAutoUpdate` policy (a domain GPO can overwrite it). If a server stays paused, use option 9.

</details>

<details>
<summary><b>Reboot now, in a safe order</b></summary>

**Reboot now (option T, then `NOW`).** You choose the servers (numbers, `ALL`, or names) and type `NOW` instead of a date. PatchGuard checks each one live, shows the order and only starts if you type `REBOOT NOW`:
1. The ordinary servers, all together.
2. SQL, Exchange, cluster nodes and DCs, one at a time: the next one only when the previous one is back (for a DC, with `NTDS` and `Netlogon` running). They need `BACKUP OK`; without it they are left out.
3. Hyper-V hosts, one at a time and after the rest, because all their virtual machines stop.
4. **This machine, the last one**, if it is in the list (also if Windows says that it has a reboot pending). PatchGuard closes: open it again and use option 7.

Users get a 30-second warning (`shutdown /a` on the server cancels it). While it waits it shows what each server is doing (`Q` stops waiting). If one does not come back in `Instalacion.EsperaRegresoMin` minutes (45), it stops and asks before touching the next ones. Left out, with the reason: servers without access or being installed, the second node of a cluster, and the Hyper-V host of the machine that runs PatchGuard (schedule that one with a date). If an antivirus/XDR blocks the task, it offers to use `shutdown.exe` directly.

</details>

<details>
<summary><b>Restore point and rollback</b></summary>

Windows Server has no System Restore (it is only for Windows clients), so PatchGuard takes its own restore point **before the first change of each plan**: installed packages, build, running services and started IIS sites and application pools. It is saved on the server in `C:\ProgramData\PatchGuard\_restore\` (the newest 5 are kept). **If it cannot be created, nothing is installed** (`ABORTED`). If a plan continues after a reboot, the original one is kept.

Option R uninstalls, with `DISM /Remove-Package`, **only what PatchGuard added after the restore point** (.NET first, the Windows cumulative last). Type `ROLLBACK` to confirm. It never reboots: schedule the reboot with option T and verify with option 7, which checks that the build went back and leaves the server as `ROLLED BACK`, with its rows as `NO` in the plan so that the ring does not install it again.

What it does not cover:
- **A server that does not start.** For that you need the backup or a checkpoint of the VM.
- **SQL Server updates** (use the backup or uninstall the KB by hand) and the **servicing stack**, which Windows does not allow uninstalling.
- Updates that Windows marks as permanent (`0x800F0825`), or a server whose component store was cleaned with `/ResetBase`.
- Installations made with versions before 1.1: they have no restore point.

After a rollback, if the server updates by itself (Windows Update or WSUS), it can install the same patch again: block it there.

</details>

<details>
<summary><b>Checks of services and applications, before and after</b></summary>

A server is only `VERIFIED` if the build is correct **and** what was running before patching is running again: automatic services, critical services of the roles (AD, DNS, DHCP, SQL, IIS, Hyper-V, cluster, Exchange, AD FS...) and IIS sites and pools. It waits up to `Validacion.EsperaMin` minutes (5) for delayed services.

- `SERVICES DOWN`: the patch is in, but something did not come back. It lists what (critical first) and blocks the next ring. Start it and verify again, roll back, or type `ACCEPT` if it is normal.
- `SERVICES UNKNOWN`: they could not be compared.
- `config.json` -> `Instalacion.Validacion`: `Ignorar` (services to leave out) and `Criticos` (more critical services); both accept `*` and are added to the default ones. `"Servicios": false` turns it off.

**Functional checks**

A running service does not mean that the application works. That is why PatchGuard does the **same checks before and after** and compares them (`Health-Local.ps1`, on the server, as SYSTEM; it only reads):

| Group | What it does |
|---|---|
| Web sites | Asks this server for each started IIS site and application, by each binding, and compares the HTTP code |
| SQL Server | Connects to each instance and reads the state of its databases |
| Domain controller | SYSVOL and NETLOGON shared, LDAP, DNS of the domain; replication (only a warning) |
| Hyper-V, folders | Virtual machines that were running, shared folders that exist (not in a cluster, where they move) |
| Ports | TCP ports that services listen on |
| Your own | What you write in `checks.json` |

When:
1. **Before installing** (options 5 and 6, after `INSTALL`). If something already fails, it lists it and you choose: `CONTINUE`, `SKIP` (leave those servers out) or Enter to cancel.
2. **In the restore point**, just before the first patch: this is the photo everything is compared with.
3. **Right before rebooting** (option T): it tells whether something broke with the reboot or before it. It never prevents the reboot.
4. **After rebooting** (option 7), waiting up to `Validacion.EsperaMin` minutes.

Result: what worked and does not now leaves the server in `SERVICES DOWN`, with the exact check, and blocks the next ring. Option 7 then lets you `ACCEPT`, or `ROLLBACK`. It never rolls back by itself. What already failed before is written down and does not block. The report shows the before and after of each server.

`checks.json`, your own checks (they run on that server):

```json
{ "Checks": [
  { "Server": "APP01", "Name": "ERP login", "Type": "url",     "Value": "http://app01:8080/login", "Contains": "Password" },
  { "Server": "APP02", "Name": "Invoicing",  "Type": "port",    "Value": "9080" },
  { "Server": "*",     "Name": "Antivirus",  "Type": "service", "Value": "ekrn" },
  { "Server": "FS01",  "Name": "Data disk",  "Type": "file",    "Value": "D:\\Data\\index.txt" },
  { "Server": "SQL01", "Name": "Test query", "Type": "script",  "Value": "C:\\Checks\\test.ps1" }
] }
```

`url` is correct below HTTP 400 (and with the text of `Contains`, if you write it). `script` is correct with exit code 0; it runs **as SYSTEM**, so keep it in a folder that only administrators can write to.

Limits: it does not log in to the applications (add a `script` check for that, and have a user test it too). If SYSTEM has no login in SQL, only that the instance answers is checked. `"Salud": false` in `Validacion` turns the functional checks off.

</details>

<details>
<summary><b>What is never done at the same time</b></summary>

- **Domain controllers, Exchange and cluster nodes** are installed one after another. If one ends badly, the next ones are not started.
- **Cluster nodes** (role `Cluster`, always MANUAL): only one node per cluster until it is `VERIFIED`. PatchGuard does not move the roles: drain the node before (`Suspend-ClusterNode -Drain`).
- **Reboots (option T)** of DCs and cluster nodes are spaced (30 minutes by default, minimum 10).
- **Two installations on the same server:** blocked, even from another plan or another PatchGuard machine. Two windows cannot be in the installation menu of the same folder either.
- **A reboot during an installation:** the reboot task runs `Reboot-Local.ps1`, which does not reboot if something is being installed and leaves the reason in `_reboot\reboot.log` (option 7 shows it). `Instalacion.EsperaReinicioMin` lets it wait some minutes (0 by default: it never reboots later than the time you chose).

`FAILED REBOOT` means that one patch failed but an earlier one is installed and waits for the reboot: Windows Update stays paused and the server appears in option T.

Creating a new plan does not lose the earlier one: options 7 and T include what was left unfinished in any plan.

</details>

<details>
<summary><b>Update source and local packages</b></summary>

Set the default in `config.json` -> `Instalacion.Origen`:

- `Server` (default): the server uses whatever it has configured. With WSUS, it only sees what is **approved** in WSUS.
- `MicrosoftUpdate`: searches Microsoft Update directly (the server needs internet; it ignores WSUS).
- `Packages`: local packages.

With local packages:

- The `.msu` files are downloaded **only once** from the Microsoft Update Catalog to the PatchGuard machine and stored in `Packages\<build>\` (e.g. `Packages\17763\` for Server 2019). Option 4 downloads them before the window. Size and SHA1 are verified.
- Each server only receives the package it needs (over SMB), and the SYSTEM task installs it with `dism`, without rebooting. DISM shows a **real percentage** in the progress bar. DISM cannot install an `.msu` directly (Server 2016 answers `0x80070032`), so the task first extracts the `.cab` packages inside it with `expand.exe` into `msu_extract\` in the job folder (about 1.2x the size of the `.msu` in free space; deleted afterwards) and installs them in the order of `PkgInstallOrder.txt` (servicing stack first). If DISM cannot process the package (code 87 or 50, it does not start, or the `.msu` cannot be extracted) it falls back to `wusa`, which only shows the elapsed time. Server 2012 R2 and earlier always use `wusa`. Codes: `0`/`3010` = installed (3010 asks for a reboot), `0x00240006` (wusa) = already installed, `0x80240017` (wusa) or `0x800F081E` (DISM) = not applicable.
- **Packages are not copied twice.** On each server they go to a fixed folder, `C:\ProgramData\PatchGuard\_packages\`. If the file is already there with the same size and date it is skipped; the copy is written as `<file>.part` and renamed only when complete, so an interrupted copy resumes from where it stopped (rewinding 8 MB to be safe). The folder is kept if the server ends FAILED / NOT REACHED / READY TO CONTINUE and deleted when the server is VERIFIED.
- **Integrity:** the SHA256 of each package travels in the job and the server checks it before running it. If it does not match, the package is deleted and nothing is installed.
- **Windows Server 2025 is not installed from local packages:** its cumulatives come as several `.msu` (checkpoints). PatchGuard uses the server's own source for it.
- The server **does not need internet, proxy or WSUS approval**, and the slow Windows Update search is avoided. It also works for out-of-band patches that Windows Update does not offer.
- You can drop any `.msu`/`.cab` by hand in `Packages\<build>\` or `Packages\` (the file name must contain the KB). This is plan B if the Catalog does not answer.
- Known prerequisites (`prerequisitos.json`, e.g. Server 2016) are downloaded and installed in order with their reboot. Other missing prerequisites fail with `0x80240017` without touching anything.
- The Catalog has no official API: PatchGuard reads its web page. `Test-Catalog.ps1 -KB KB5143582 -Build 17763` shows what it finds (add `-Download` to download it).
- Before downloading, PatchGuard tests the Catalog in 10 s. If a firewall or web filter blocks it, it lists the sites to allow and can generate `Packages\Manual_download.html` with one link per KB, to download from any PC with internet.
- When a step has alternative KBs (for example .NET 4.8 and 4.7.2), all downloaded ones are sent and tried in order; the next one is only tried if Windows answers "not applicable".

**Automatic catch-up.** A server far behind, or an out-of-band patch, may not offer the plan's KB. If so, PatchGuard installs the most recent security cumulative the server does offer (never .NET, SQL, Exchange, previews or MSRT), stops at `PRE-REBOOT`, and after reboot and verification continues until it reaches the target build. .NET works the same way. If the server offers neither the KB nor a substitute, it fails without installing anything and lists what it does offer.

</details>

<details>
<summary><b>SQL Server updates (CU / GDR)</b></summary>

Instances that are behind show in the plan as `SQL <year> <instance>` rows (always MANUAL). Install them with option 6:

- The package is the KB `.exe` (e.g. `SQLServer2022-KB5136059-x64.exe`), downloaded from the Microsoft Update Catalog into `Packages\SQL\` (or placed there by hand; the name must contain the KB).
- It runs on the server as SYSTEM: `/quiet /IAcceptSQLServerLicenseTerms /Action=Patch /AllInstances`. **It stops and restarts the SQL services of all instances** (usually 10 to 40 minutes of downtime) and **never reboots**: if it asks for one (3010), schedule it with option T.
- Two instances that need the same KB are one step. It is skipped if every instance already reached the target.
- The SQL setup refuses to run with a reboot pending: reboot, verify (option 7) and install again.
- Take a backup first: option 6 asks for `BACKUP OK`. If the setup fails, check `C:\Program Files\Microsoft SQL Server\<version>\Setup Bootstrap\Log\Summary.txt` on the server.

</details>

<details>
<summary><b>End of support and age of the data</b></summary>

- `soporte.json` has the end of support of each Windows Server and SQL Server version. PatchGuard warns 180 days before; after that date, a server that is up to date shows as `UNSUPPORTED`. If you have paid Extended Security Updates, add the key to `ESU` in `config.json` (e.g. `"ESU": ["14393"]`).
- If the data (MSRC bulletins or `baseline.json`) does not reach the last Patch Tuesday, what looks up to date is shown as `REVIEW`, not `OK`.

</details>

<details>
<summary><b>Standalone mode (machines outside a domain)</b></summary>

If the machine that runs PatchGuard is not in a domain (or Active Directory does not answer), it still works: the check shows only a warning and the servers are read from `servers.txt` (one per line: name, IP or DNS name; `#` starts a comment). If the file does not exist, PatchGuard asks for the servers the first time and saves them. Use a local administrator with the **same user and password** on the PatchGuard machine and on the servers (or a domain account). If this machine is itself one of the servers, add it to `servers.txt` too.

</details>

<details>
<summary><b>Scheduled scan</b></summary>

Use a service account (gMSA) with local admin on the servers. The DC machine account does not have those permissions.

```powershell
$a = New-ScheduledTaskAction -Execute powershell.exe -Argument '-NoProfile -ExecutionPolicy Bypass -File C:\PatchGuard\Start-PatchGuard.ps1 -Automatic'
$t = New-ScheduledTaskTrigger -Daily -At 6:40am
$p = New-ScheduledTaskPrincipal -UserId 'DOMAIN\gmsaPatchGuard$' -LogonType Password -RunLevel Highest
Register-ScheduledTask -TaskName PatchGuard -Action $a -Trigger $t -Principal $p
```

The installation menu is interactive only; `-Automatic` never installs.

</details>

<details>
<summary><b>Check requirements and repair</b></summary>

Checks, without changing anything, that PatchGuard has what it needs:

- **This machine:** PowerShell version, administrator rights, domain membership, ActiveDirectory module, write access to the working folders, free space, valid JSON files and TLS 1.2.
- **Internet:** MSRC, CISA KEV, Microsoft Update Catalog and the package download hosts, with response time and proxy used (407 is a failure, 403 is a warning). Configurable in `config.json` -> `Requisitos.Conexiones`.
- **Servers** (in parallel): DNS, SMB 445, RPC 135, Remote Registry, write to `C$`, free space on `C:` and remote scheduled tasks.

`[ !! ]` is a warning and `[FAIL]` will prevent working; each failure says how to fix it. The detail is saved in `Logs\Requirements_<date>.csv`. At the end, PatchGuard offers fixes it can apply itself (install `RSAT-AD-PowerShell`, enable TLS 1.2 for .NET, start Remote Registry) and only applies them if you type `REPAIR`.

</details>

<details>
<summary><b>Bulletin download and cache</b></summary>

- A monthly Microsoft bulletin already complete in `Data\` is not downloaded again. Only the current month, the previous one and the CISA KEV catalog are refreshed every `Descarga.CacheHoras` (24 by default). To force everything: `.\Start-PatchGuard.ps1 -ForceDownload`.
- Downloads show progress, are cut after `Descarga.SinDatosSeg` (60 s) without data, retried `Descarga.Reintentos` times (2), and fall back to the last complete local copy. A half-written file is never kept.
- Each processed month is cached in `Data\cache_msrc_*.xml`. The first run is the slow one; later runs take seconds.

</details>

<details>
<summary><b>Interface and configuration</b></summary>

- `Interfaz.Ventana`: `System` (default), `Light` or `Dark`. `Agregar` and `Excluir`: servers to add or leave out. Both can be changed from the window.
- Text menus: arrow keys and Enter, the option number as a shortcut, Esc to exit. Non-interactive consoles (ISE, redirection) get the same menu with typed numbers.
- `config.json` -> `Interfaz`: `"Estilo": "ascii"` if your font does not draw the blocks, `"Sonido": true` for a short beep, `"Tema": "Normal"` to keep your console colors instead of green on black.
- Optional e-mail summary: `config.json` -> `Correo`.
- `-Threads` (1 to 64, default 10) sets how many servers are scanned in parallel.

</details>

## Known limitations

- It only checks Windows, .NET and SQL Server, not other software.
- The .NET comparison is an approximation. If a server shows `OUTDATED` and you think it is patched, confirm the installed KB.
- The cross-check depends on Microsoft product names matching. Whatever does not match uses `baseline.json`, which must be updated every month (together with `prerequisitos.json`).
- Rollback does not cover SQL Server updates, the servicing stack, or a server that does not start: for those you need the backup.
- Server 2008, 2008 R2, 2012, 2012 R2 and SQL 2016 show as `UNSUPPORTED`.
- Exchange and SharePoint patches are reported but not installed.
- Everything the user sees is in English, but the keys of `config.json` and internal function names are still in Spanish. Plans and logs from earlier versions with Spanish columns are still read; re-run the analysis to get a clean plan.

## Troubleshooting

**The console looks frozen until I press Enter.** (Text menus.) That is the Windows console QuickEdit mode: a click starts a text selection and pauses output. PatchGuard turns QuickEdit off while it runs and restores it on exit. If you still see it, press Enter or Esc once, or turn it off in the window's Properties > Options.

**A server stays with Windows Update paused.** Use **Restore Windows Update** (`9`).

## Roadmap

- [x] Post-patch validation by role (services and applications), beyond the patch-level check (v1.1)
- [x] Restore point and rollback (v1.1)
- [x] Graphical window (v1.1)
- [x] Fix firewall, port 445 and free space from the window (v1.1.1)
- [ ] English keys in `config.json` (keeping the Spanish ones readable)
- [ ] PowerShell Gallery module (`Install-Module PatchGuard`)
- [ ] Pester tests and PSScriptAnalyzer in CI

## Contributing

Issues and pull requests are welcome. If PatchGuard behaves unexpectedly, open an issue with the PowerShell version, the Windows Server build and the relevant lines from `Logs\` (remove server names and IPs first).

## Disclaimer

PatchGuard changes production servers when you approve it. Test it in a lab or a pilot ring first, keep backups, and patch inside your maintenance window. It is provided as is, without warranty (see [LICENSE](LICENSE)).

## License

[MIT](LICENSE) © 2026 Federico Arredondo
