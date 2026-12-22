# Changelog

## v1.1 (2026-12-22)

PatchGuard now has a window, can undo what it installed, and checks that the applications still work after each patch.

### The window
- Six tabs: Patching, Inventory, Vulnerabilities, Packages, Reports and Requirements. The line under the toolbar always says what comes next.
- A progress bar per server, the installation line by line, and a Stop button. It does not freeze while it works.
- Light and dark theme, search across servers, KBs and CVEs, and the same keys as the menus.
- WPF from PowerShell 5.1: nothing to install. The text menus are still there with `-Console`, and on Server Core.
- **Demo mode** (`PatchGuard demo.cmd`): 15 invented servers, without touching the network.

### Safer patching
- **Restore point and rollback.** Before the first change it saves packages, build, services and IIS sites. Rollback uninstalls only what PatchGuard added. If the restore point cannot be created, nothing is installed.
- **Checks before and after.** Services, IIS sites, SQL databases, DC health, shared folders, ports and your own checks (`checks.json`). If something that worked stops working, the next ring is blocked.
- **Reboot now**, besides a date: ordinary servers first, then DCs, SQL and cluster nodes one at a time, and this machine last. It still never reboots on its own.
- The SHA256 of each package is checked on the server before running it.
- Two installations on the same server are blocked, and a scheduled reboot does not run while something is being installed.
- Failover clusters: one node at a time, always manual.

### Reports and data
- New HTML report: state of every server, KBs to install, exploited vulnerabilities still open, and what was done in the last 30 days. The window also shows what changed since the previous report.
- End of support for Windows Server and SQL Server (`soporte.json`), with a warning 180 days before.
- If the bulletins are older than the last Patch Tuesday, a server shows as `REVIEW` instead of `OK`.

### Changes to know about
- `Start-PatchGuard.ps1` now opens the window. For the menus, use `-Console`.
- Windows Server 2025 is no longer installed from local packages: it uses the server's own source.
- New keys in `config.json`: `Agregar`, `ESU`, `Instalacion.Validacion`, `Instalacion.EsperaReinicioMin`, `Instalacion.EsperaRegresoMin` and `Interfaz.Ventana`.
- Servers patched with an earlier version have no restore point, so they cannot be rolled back from here.

## v1.0.1 (2026-12-18)

- Installs with DISM and shows a real percentage. Falls back to `wusa` when DISM cannot process the package.
- Packages are copied once per server, and an interrupted copy resumes.
- The check before installing also detects a running DISM.

## v1.0 (2026-12-16)

- First public version: inventory, MSRC and CISA KEV cross-check, patch plan, installation in rings and scheduled reboots.
