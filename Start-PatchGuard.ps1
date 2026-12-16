#requires -Version 5.1
<#
.SYNOPSIS
    PatchGuard: inventory of the servers, cross-check with Microsoft / CISA vulnerabilities, and patch installation with approval, by rings.

.DESCRIPTION
    One single launcher. The menu has two parts:
      S  SCAN (phases 1 and 2): read-only. It does not install patches, does not reboot and does not change configuration.
      I  INSTALLATION (phase 3): with approval, by rings. It never reboots by itself.
    With -Automatic it only runs the scan (updates the sources, takes the inventory and generates the report), without menus.

.EXAMPLE
    .\Start-PatchGuard.ps1
.EXAMPLE
    .\Start-PatchGuard.ps1 -Automatic -Threads 20
.EXAMPLE
    .\Start-PatchGuard.ps1 -ForceDownload   # downloads all bulletins again even if they already exist
#>
[CmdletBinding()]
param(
    [switch]$Automatic,
    [switch]$ForceDownload,
    [ValidateRange(1, 64)][int]$Threads = 10
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PatchGuard.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'PatchGuard.Install.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'PatchGuard.UI.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'PatchGuard.Requirements.psm1') -Force

if (-not (Test-PGAdmin)) {
    $fw = @()
    if ($Automatic) { $fw += '-Automatic' }
    if ($ForceDownload) { $fw += '-ForceDownload' }
    if ($PSBoundParameters.ContainsKey('Threads')) { $fw += '-Threads'; $fw += [string]$Threads }
    if (-not (Request-PGElevacion -Script $PSCommandPath -Argumentos $fw)) { Write-Host 'PatchGuard must run as administrator, with an account that has permissions on the servers.' -ForegroundColor Red }
    exit 1
}

$cfg   = Initialize-PGSesion -Ruta $PSScriptRoot
$ui    = Get-PGInterfaz $cfg
if (-not $Automatic) { Set-PGTema $ui; Disable-PGQuickEdit; Initialize-PGInstalacion -Ruta $PSScriptRoot }
$datos = Join-Path $PSScriptRoot 'Data'
$rutaInv  = Join-Path $datos 'inventario.xml'
$rutaCorr = Join-Path $datos 'correcciones.xml'

#region Scan (phases 1 and 2) ------------------------------------------------------

function Invoke-Inventario {
    Write-PGLog "Inventory started from $env:COMPUTERNAME as $env:USERDOMAIN\$env:USERNAME"
    $srv = @(Get-PGServidores $cfg)
    Write-PGLog "$($srv.Count) servers to inventory"
    $inv = @(Get-PGInventario -Servidores $srv -Hilos $Threads -TimeoutMs $cfg.TimeoutPuertoMs)
    $inv | Export-Clixml $rutaInv
    $sin = @($inv | Where-Object { -not $_.Build })
    Write-PGLog "Inventory finished: $($inv.Count - $sin.Count) with access, $($sin.Count) without access"
    foreach ($s in $sin) { $lg = if ($s.UltimoLogon) { ([datetime]$s.UltimoLogon).ToString('yyyy-MM-dd') } else { 'never' }
        Write-PGLog "  No access: $($s.Nombre) ($($s.Error)) last logon in AD: $lg" 'WARN' }
    $inv
}

function Get-Inventario {
    if (Test-Path $rutaInv) {
        $edad = (Get-Date) - (Get-Item $rutaInv).LastWriteTime
        Write-PGLog ("Using the saved inventory from {0:N0} minutes ago" -f $edad.TotalMinutes)
        Import-Clixml $rutaInv
    }
    else { Invoke-Inventario }
}

function Get-Correcciones {
    if (-not (Test-Path $rutaCorr)) { Update-PGFuentes $cfg -Forzar:$ForceDownload }
    if (Test-Path $rutaCorr) { Import-Clixml $rutaCorr } else { @() }
}

function Invoke-Evaluacion {
    param($Inventario)
    $corr = @(Get-Correcciones)
    if (-not $corr.Count) { Write-PGLog 'No Microsoft bulletins: only the local baseline (baseline.json) is used' 'WARN' }
    $eval = @(Get-PGEvaluacion -Inventario $Inventario -Correcciones $corr -Config $cfg)
    $html = Export-PGReporte -Evaluacion $eval -Inventario $Inventario -Config $cfg
    $lista = @(Get-PGListaVigilancia)
    if ($lista.Count) { Show-PGVigilancia -Inventario $Inventario -Vigilancia @(Get-PGVigilancia -Inventario $Inventario -Correcciones $corr -Lista $lista) -Lista $lista -Config $cfg -Evaluacion $eval }

    $pend = @($eval | Where-Object { $_.Estado -ne 'OK' } | Sort-Object Puntaje -Descending)
    if ($pend.Count) {
        $pend | ConvertTo-PGVista | Format-Table Priority, Server, Component, Installed, Target, KB, Status -AutoSize | Out-String -Width 220 | Write-Host
    }
    else { Write-PGLog 'All the components reviewed are up to date' }
    $html
}

if ($Automatic) {
    try {
        Update-PGFuentes $cfg -Forzar:$ForceDownload
        $inv = Invoke-Inventario
        Invoke-Evaluacion $inv | Out-Null
        exit 0
    }
    catch {
        Write-PGLog "The automatic run failed: $($_.Exception.Message)" 'ERROR'
        exit 1
    }
}

function Show-MenuScan {
    $opciones = @(
        @{ Clave = '1'; Texto = 'Server inventory' }
        @{ Clave = '2'; Texto = 'Update vulnerabilities (Microsoft and CISA)' }
        @{ Clave = '3'; Texto = 'Evaluate and generate report' }
        @{ Clave = '4'; Texto = 'Everything (2, 1 and 3)' }
        @{ Clave = '5'; Texto = 'View details of a server' }
        @{ Clave = '6'; Texto = 'Check requirements (permissions, connections, server access)' }
        @{ Clave = '0'; Texto = 'Back' }
    )
    do {
        $op = Show-PGMenu -Titulo 'SCAN' -Subtitulo 'PHASES 1 AND 2 - READ ONLY' -Cliente $cfg.Cliente -Opciones $opciones -Interfaz $ui
        try {
            switch ($op) {
                '1' { Invoke-Inventario | Out-Null }
                '2' { Update-PGFuentes $cfg -Forzar:$ForceDownload }
                '3' { $h = Invoke-Evaluacion (Get-Inventario); if ((Read-Host 'Open the report? (y/n)') -match '^\s*[ys]') { Start-Process $h } }
                '4' { Update-PGFuentes $cfg -Forzar:$ForceDownload; $h = Invoke-Evaluacion (Invoke-Inventario); if ((Read-Host 'Open the report? (y/n)') -match '^\s*[ys]') { Start-Process $h } }
                '5' {
                    $nombre = Read-Host 'Server name'
                    $e = @(Get-Inventario) | Where-Object { $_.Nombre -eq $nombre }
                    if ($e) {
                        $e | ConvertTo-PGVista | Format-List Name, DNS, IsDC, Ping, SMB, WinRM, OS, Build, UBR, NET4, NET4Level, NET35, NET35Level,
                            IIS, ASPNET, HyperV, ADFS, SharePoint, Exchange, ExchangeVersion, RRAS, DNSServer, ISCSI, OpenSSH, RebootPending, LastBoot, Error | Out-String | Write-Host
                        $e.SQL | ConvertTo-PGVista | Format-Table Instance, Edition, Version -AutoSize | Out-String | Write-Host
                    }
                    else { Write-Host 'It is not in the inventory.' -ForegroundColor Yellow }
                }
                '6' {
                    $lista = @()
                    if ((Read-Host 'Also check access to the domain servers? (y/n, Enter = n)') -match '^\s*[ys]') {
                        $lista = @(Get-PGServidores $cfg | ForEach-Object { [pscustomobject]@{ Nombre = $_.Nombre; DNS = $_.DNS; Anillo = '' } })
                    }
                    [void](Invoke-PGRequisitos -Config $cfg -Raiz $PSScriptRoot -Servidores $lista -Reparar -Hilos $Threads)
                }
                '0' { }
                default { Write-Host 'Invalid option.' -ForegroundColor Yellow }
            }
        }
        catch { Write-PGLog $_.Exception.Message 'ERROR' }
        if ($op -ne '0') { Wait-PGContinuar -Interfaz $ui }
    } while ($op -ne '0')
}

#endregion

#region Installation (phase 3) --------------------------------------------------

function Get-Plan {
    $p = Get-PGUltimoPlan
    if (-not $p) { throw 'There is no plan. Use option 1.' }
    Write-Host "Plan: $p" -ForegroundColor DarkGray
    $p
}

# Shows what the automatic approval would do and saves it only if you type APPROVE.
function Invoke-AprobacionAuto {
    param([string]$Plan)
    $r = Set-PGAprobacionAuto -Plan $Plan -Config $cfg
    if (-not $r.Aprobadas) { return }
    if ((Read-Host 'Type APPROVE to save this in the plan (Enter = do not save)') -ceq 'APPROVE') {
        [void](Set-PGAprobacionAuto -Plan $Plan -Config $cfg -Aplicar)
        Write-Host 'Done. Next: option 3 (check offer) or option 4 (download packages) and option 5 (install ring 1).' -ForegroundColor Green
    }
    else { Write-Host 'Nothing was saved.' -ForegroundColor Yellow }
}

# Source of the patches for this installation. With "Packages" they are downloaded here and sent over the network to each server.
function Select-Origen {
    param([string]$Anillo, [string[]]$Servidor)
    $actual = if ($cfg.Instalacion.Origen) { [string]$cfg.Instalacion.Origen } else { 'Server' }
    $def = if ($actual -eq 'Packages') { '2' } else { '1' }
    Write-Host ''
    Write-Host ' Where does each server get its patches from?' -ForegroundColor Cyan
    Write-Host '   1. Its own source (Windows Update or WSUS)'
    Write-Host '   2. Local packages: downloaded here (Microsoft Update Catalog) and sent over the network. The server does not need internet.'
    $r = (Read-Host "Choose 1 or 2 (Enter = $def)").Trim()
    if (-not $r) { $r = $def }
    if ($r -ne '2') {
        # SQL updates (CU/GDR) are an .exe that Windows Update does not offer: they always go from a local package.
        $filasSQL = @(Get-PGFilasInstalables -Plan (Get-PGUltimoPlan) -Anillo $Anillo -Servidor $Servidor | Where-Object { $_.Componente -like 'SQL *' })
        if ($filasSQL.Count) {
            Write-Host 'SQL updates always use a local package (.exe), downloaded here from the Microsoft Update Catalog.' -ForegroundColor Cyan
            if (-not (Invoke-PGDescargaPaquetes -Plan (Get-PGUltimoPlan) -Anillo $Anillo -Servidor $Servidor -Config $cfg -SoloSQL)) {
                Write-Host 'The SQL package is missing: the servers that need it are skipped. Copy the .exe (name with the KB) into Packages\SQL\ and run again.' -ForegroundColor Yellow
            }
        }
    }
    if ($r -eq '2') {
        if (-not (Invoke-PGDescargaPaquetes -Plan (Get-PGUltimoPlan) -Anillo $Anillo -Servidor $Servidor -Config $cfg)) {
            $al = Get-PGUltimoAlcance
            if ($al -and -not $al.Ok) {
                $c = (Read-Host 'Use each server''s own source instead of local packages? (Y = yes; Enter = no, I will copy the .msu files by hand)').Trim()
                if ($c -match '^(y|yes)$') {
                    Write-Host 'Each server''s own source will be used (Windows Update or WSUS depending on its configuration).' -ForegroundColor Cyan
                    if ($actual -eq 'MicrosoftUpdate') { return 'MicrosoftUpdate' }
                    return 'Server'
                }
            }
            Write-Host 'Packages are missing: servers without their package will be skipped.' -ForegroundColor Yellow
        }
        return 'Packages'
    }
    if ($actual -eq 'MicrosoftUpdate') { return 'MicrosoftUpdate' }
    'Server'
}

function Read-Ejecutar {
    (Read-Host 'Type INSTALL to run it (Enter = simulate only)') -ceq 'INSTALL'
}

# "1,3", "ALL", "SQL", "DC,2" or names -> distinct MANUAL server names.
function ConvertFrom-ManualSeleccion {
    param([string]$Texto, $Info)
    $info = @($Info)
    $sel = New-Object System.Collections.ArrayList
    foreach ($t in ($Texto -split '[,\s;]+' | Where-Object { $_ })) {
        $tn = $t -replace '-', ''
        $m = @()
        if ($t -ieq 'ALL') { $m = @($info | Where-Object { -not $_.PSObject.Properties['Anillo'] -or $_.Anillo -eq 'MANUAL' }); if (-not $m.Count) { $m = @($info) } }
        elseif ($t -match '^\d+$') { if ([int]$t -ge 1 -and [int]$t -le $info.Count) { $m = @($info[[int]$t - 1]) } }
        else {
            $m = @($info | Where-Object { $_.Servidor -ieq $t })
            if (-not $m.Count) { $m = @($info | Where-Object { (($_.Rol -replace '-', '') -split ',\s*') -contains $tn }) }
        }
        if (-not $m.Count) { throw "'$t' is not a number, a MANUAL server or a role of the list." }
        foreach ($x in $m) { if ($sel -notcontains $x.Servidor) { [void]$sel.Add($x.Servidor) } }
    }
    @($sel)
}

# Creates (or cancels) a reboot task on the servers that need it. PatchGuard never reboots by itself: only at the date and time you type.
function Invoke-ReinicioProgramado {
    param([string]$Plan)
    $pend = @(Get-PGReinicioPendiente $Plan)
    $prog = @(Get-PGReinicios)
    Write-Host ''
    if ($pend.Count) {
        Write-Host 'Servers waiting for a reboot:' -ForegroundColor Yellow
        for ($i = 0; $i -lt $pend.Count; $i++) {
            $p = $prog | Where-Object { $_.Servidor -eq $pend[$i].Servidor } | Select-Object -Last 1
            Write-Host ('  {0,2}. {1,-16} {2}{3}' -f ($i + 1), $pend[$i].Servidor, $pend[$i].Estado, $(if ($p) { "   (reboot task: $($p.Fecha))" } else { '' }))
        }
    }
    else { Write-Host 'No server is waiting for a reboot according to the plan.' -ForegroundColor Green }
    if ($prog.Count) {
        Write-Host 'Reboot tasks created by PatchGuard:' -ForegroundColor Cyan
        foreach ($p in $prog) { Write-Host ('      {0,-16} {1} (server local time)' -f $p.Servidor, $p.Fecha) }
    }
    Write-Host ''
    $hint = 'Numbers separated by commas, ALL, or the name / IP / DNS name of another server'
    if ($prog.Count) { $hint += '; CANCEL = remove a scheduled reboot' }
    $r = (Read-Host "$hint (Enter = back)").Trim()
    if (-not $r) { return }

    if ($r -ieq 'CANCEL') {
        if (-not $prog.Count) { throw 'There are no reboot tasks created by PatchGuard.' }
        for ($i = 0; $i -lt $prog.Count; $i++) { Write-Host ('  {0,2}. {1,-16} {2}' -f ($i + 1), $prog[$i].Servidor, $prog[$i].Fecha) }
        $c = (Read-Host 'Numbers to cancel, separated by commas, or ALL (Enter = back)').Trim()
        if (-not $c) { return }
        $sel = if ($c -ieq 'ALL') { $prog } else { @($c.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+$' -and [int]$_ -ge 1 -and [int]$_ -le $prog.Count } | ForEach-Object { $prog[[int]$_ - 1] }) }
        if (-not $sel.Count) { throw 'Nothing selected.' }
        foreach ($x in $sel) { $o = Remove-PGTareaReinicio -Servidor $x.Servidor -DNS $x.DNS; Write-Host ("  {0,-16} {1}" -f $x.Servidor, $o.Detalle) -ForegroundColor $(if ($o.Ok) { 'Green' } else { 'Red' }) }
        return
    }

    $dest = @()
    if ($r -ieq 'ALL') { $dest = @($pend | ForEach-Object { [pscustomobject]@{ Servidor = $_.Servidor; DNS = $_.DNS } }) }
    elseif ($r -match '^[\d,\s]+$') {
        $dest = @($r.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+$' -and [int]$_ -ge 1 -and [int]$_ -le $pend.Count } | ForEach-Object { $pend[[int]$_ - 1] } | ForEach-Object { [pscustomobject]@{ Servidor = $_.Servidor; DNS = $_.DNS } })
    }
    else {
        foreach ($n in $r.Split(',')) {
            $n = $n.Trim(); if (-not $n) { continue }
            $m = $pend | Where-Object { $_.Servidor -ieq $n -or $_.DNS -ieq $n } | Select-Object -First 1
            if ($m) { $dest += [pscustomobject]@{ Servidor = $m.Servidor; DNS = $m.DNS } }
            elseif (Test-PGDNSValido $n) { $dest += [pscustomobject]@{ Servidor = $(if ($n -match '^\d{1,3}(\.\d{1,3}){3}$') { $n } else { $n.Split('.')[0] }); DNS = $n } }
            else { throw "'$n' is not a valid server name." }
        }
    }
    if (-not $dest.Count) { throw 'Nothing selected.' }

    $cuando = $null
    while (-not $cuando) {
        $t = (Read-Host 'Date and time of the reboot, server local time (yyyy-MM-dd HH:mm, or HH:mm = today; Enter = back)').Trim()
        if (-not $t) { return }
        $cuando = Convert-PGFechaHora $t
        if (-not $cuando) { Write-Host 'Could not read it. Examples: 2026-12-19 23:30   or   23:30' -ForegroundColor Yellow }
        elseif ($cuando -le (Get-Date).AddMinutes(2)) { Write-Host 'It must be at least 2 minutes from now.' -ForegroundColor Yellow; $cuando = $null }
    }
    Write-Host ''
    Write-Host ('Reboot on {0:dddd yyyy-MM-dd HH:mm} (server local time), with a 2-minute warning on screen, for:' -f $cuando) -ForegroundColor Cyan
    foreach ($x in $dest) { Write-Host "   $($x.Servidor)  ($($x.DNS))" }
    Write-Host 'Make sure nothing is running on them at that time. shutdown /a on the server cancels it during the warning.' -ForegroundColor Yellow
    if ((Read-Host 'Type REBOOT to create the task (Enter = cancel)') -cne 'REBOOT') { Write-Host 'Nothing was created.' -ForegroundColor Yellow; return }
    foreach ($x in $dest) {
        $o = New-PGTareaReinicio -Servidor $x.Servidor -DNS $x.DNS -Cuando $cuando -Plan $Plan
        Write-Host ("  {0,-16} {1}" -f $x.Servidor, $o.Detalle) -ForegroundColor $(if ($o.Ok) { 'Green' } else { 'Red' })
    }
    Write-Host 'After the reboot: option 7 (Verify).' -ForegroundColor Cyan
}

# After a real installation: if servers need a reboot, offers to schedule it.
function Offer-Reinicio {
    param([string]$Plan)
    if (-not @(Get-PGReinicioPendiente $Plan).Count) { return }
    if ((Read-Host 'Schedule a reboot task for them now? (y/n, Enter = n)') -match '^\s*[ys]') { Invoke-ReinicioProgramado $Plan }
}

function Show-MenuInstalacion {
    if (-not $cfg.Instalacion) { Write-Host 'The "Instalacion" section is missing in config.json.' -ForegroundColor Red; Wait-PGContinuar -Interfaz $ui; return }
    $opciones = @(
        @{ Clave = '1'; Texto = 'Analyze the domain (roles and needed patches) and create a plan' }
        @{ Clave = '2'; Texto = 'Assign rings and approve automatically (by rules)' }
        @{ Clave = '3'; Texto = 'Check that each approved server offers its KBs (does not install)' }
        @{ Clave = '4'; Texto = 'Download the plan packages to install locally (does not install)' }
        @{ Clave = '5'; Texto = 'Install a ring'; Peligro = $true }
        @{ Clave = '6'; Texto = 'Install MANUAL servers (DC, Hyper-V, SQL): pick several at once'; Peligro = $true }
        @{ Clave = '7'; Texto = 'Verify (after rebooting)' }
        @{ Clave = 'T'; Texto = 'Schedule a reboot task (choose date, time and servers) / cancel it' }
        @{ Clave = 'D'; Texto = 'Defer servers that failed (take them out of their ring to move on) / bring them back' }
        @{ Clave = '8'; Texto = 'View status' }
        @{ Clave = '9'; Texto = 'Restore Windows Update on a server' }
        @{ Clave = 'C'; Texto = 'Check requirements (permissions, connections, server access)' }
        @{ Clave = '0'; Texto = 'Back' }
    )
    do {
        $op = Show-PGMenu -Titulo 'INSTALLATION' -Subtitulo 'PHASE 3 - WITH APPROVAL' -Cliente $cfg.Cliente -Opciones $opciones -Interfaz $ui
        try {
            switch ($op) {
                '1' {
                    Update-PGFuentes $cfg -Forzar:$ForceDownload
                    $inv = @(Get-PGInventario -Servidores (Get-PGServidores $cfg) -TimeoutMs $cfg.TimeoutPuertoMs)
                    $corr = @(Get-PGCorreccionesDesdeArchivos)
                    $eval = @(Get-PGEvaluacion -Inventario $inv -Correcciones $corr -Config $cfg)
                    Export-PGReporte -Evaluacion $eval -Inventario $inv -Config $cfg | Out-Null
                    Show-PGAnalisis -Inventario $inv -Evaluacion $eval -Config $cfg
                    $vig = @(Get-PGVigilancia -Inventario $inv -Correcciones $corr -Lista @(Get-PGListaVigilancia))
                    Show-PGVigilancia -Inventario $inv -Vigilancia $vig -Lista @(Get-PGListaVigilancia) -Config $cfg -Evaluacion $eval
                    $plan = New-PGPlan -Inventario $inv -Evaluacion $eval -Config $cfg -Vigilancia $vig
                    if ($plan) {
                        if ((Read-Host 'Assign rings and approve automatically by rules? (y/n, Enter = y)') -notmatch '^\s*n') { Invoke-AprobacionAuto $plan }
                        else { Write-Host 'Open the CSV, put YES in the Approve column, review Ring and KB, and save.' -ForegroundColor Yellow }
                    }
                }
                '2' { Invoke-AprobacionAuto (Get-Plan) }
                '3' { Test-PGOferta -Plan (Get-Plan) -Config $cfg }
                '4' { [void](Invoke-PGDescargaPaquetes -Plan (Get-Plan) -Config $cfg) }
                '5' {
                    $plan = Get-Plan
                    Show-PGResumenAnillos $plan
                    $anillo = (Read-Host 'Ring number (or DEFERRED to retry the deferred servers)').Trim().ToUpper()
                    if ($anillo -notmatch '^(\d+|DEFERRED)$') { throw 'The ring is a number (or DEFERRED).' }
                    $origen = Select-Origen -Anillo $anillo
                    $real = Read-Ejecutar
                    Install-PGPlan -Plan $plan -Anillo $anillo -Config $cfg -Simular:(-not $real) -Origen $origen
                    if ($real) { Offer-Reinicio $plan }
                }
                '6' {
                    $plan = Get-Plan
                    $man = @(Get-PGManualesInfo $plan | ForEach-Object { $_ | Add-Member -NotePropertyName Anillo -NotePropertyValue 'MANUAL' -PassThru })
                    $otros = @(Get-PGNoManualesInfo $plan)
                    $info = @($man + $otros)
                    if (-not $info.Count) {
                        $pend = @(Import-PGCsv $plan | Where-Object { $_.Accion -ne 'Install' })
                        if ($pend.Count) {
                            Write-Host ''
                            Write-Host 'Nothing PatchGuard can install in this plan. What is still pending is not installed by PatchGuard (install it by hand):' -ForegroundColor Yellow
                            $pend | ConvertTo-PGVista | Select-Object Server, Component, Action, Installed, Target, KB | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
                        }
                        throw 'There are no servers with Windows/.NET patches to install in this plan (everything is installed, marked NO, or the rest has another action in the plan).'
                    }
                    Write-Host ''
                    if ($man.Count) {
                        Write-Host 'MANUAL servers (SQL, DC, Hyper-V...: they need a recent, reviewed backup before patching):' -ForegroundColor Cyan
                        for ($i = 0; $i -lt $man.Count; $i++) { Write-Host ('  {0,2}. {1,-16} {2,-28} {3} patch step(s)' -f ($i + 1), $man[$i].Servidor, $man[$i].Rol, $man[$i].N) }
                    }
                    else { Write-Host 'There are no MANUAL servers with patches in this plan.' -ForegroundColor Yellow }
                    if ($otros.Count) {
                        Write-Host ''
                        Write-Host 'Other servers of the plan with patches pending (not MANUAL). You can install them here too; they are moved to MANUAL in the plan:' -ForegroundColor Cyan
                        for ($i = 0; $i -lt $otros.Count; $i++) {
                            $rol = if ($otros[$i].Rol) { $otros[$i].Rol } else { '-' }
                            Write-Host ('  {0,2}. {1,-16} {2,-28} {3} patch step(s)   ring: {4}' -f ($man.Count + $i + 1), $otros[$i].Servidor, $rol, $otros[$i].N, $otros[$i].Anillo)
                        }
                    }
                    Write-Host ''
                    Write-Host 'Pick several at once: numbers (1,3,5), names, ALL (the MANUAL ones), or a role (SQL, DC, ...). Example: SQL,2' -ForegroundColor Gray
                    $r = (Read-Host 'Servers').Trim()
                    if (-not $r) { break }
                    $sel = @(ConvertFrom-ManualSeleccion $r $info)
                    $mover = @($sel | Where-Object { $otros.Servidor -contains $_ })
                    if ($mover.Count) {
                        Write-Host ("Moving to MANUAL in the plan (backup_plan_*.csv is kept): {0}" -f ($mover -join ', ')) -ForegroundColor Yellow
                        [void](Move-PGAManual -Plan $plan -Servidores $mover)
                    }
                    $origen = Select-Origen -Anillo 'MANUAL' -Servidor $sel
                    $real = Read-Ejecutar
                    if ($real) {
                        $sqlFilas = @(Get-PGFilasInstalables -Plan $plan -Anillo 'MANUAL' -Servidor $sel | Where-Object { $_.Componente -like 'SQL *' })
                        if ($sqlFilas.Count) {
                            Write-Host ''
                            Write-Host ('SQL Server will be updated on: {0}' -f (($sqlFilas | ForEach-Object { $_.Servidor } | Sort-Object -Unique) -join ', ')) -ForegroundColor Yellow
                            Write-Host '  The installer stops and starts the SQL services of ALL the instances (downtime, usually 10-40 min). It does not reboot: the reboot is scheduled afterwards (option T).' -ForegroundColor Yellow
                            Write-Host '  Make sure there are no jobs, backups or users working on them.' -ForegroundColor Yellow
                        }
                        $dcs = @($info | Where-Object { $sel -contains $_.Servidor -and (($_.Rol -split ',\s*') -contains 'DC') })
                        if ($dcs.Count -gt 1) { Write-Host "Note: $($dcs.Count) domain controllers ($(($dcs | ForEach-Object { $_.Servidor }) -join ', ')). Reboot them at different times (option T, one at a time)." -ForegroundColor Yellow }
                        $q = if ($sel.Count -eq 1) { "Confirm that $($sel[0]) has a recent, reviewed backup. Type BACKUP OK" } else { "Confirm that ALL of these have a recent, reviewed backup: $($sel -join ', '). Type BACKUP OK" }
                        if ((Read-Host $q) -cne 'BACKUP OK') { throw 'No backup confirmation: nothing is installed.' }
                    }
                    Install-PGPlan -Plan $plan -Anillo 'MANUAL' -Servidor $sel -Config $cfg -Simular:(-not $real) -AprobarManual -Origen $origen
                    if ($real) { Offer-Reinicio $plan }
                }
                '7' {
                    $plan = Get-Plan
                    Test-PGPlan -Plan $plan -Config $cfg
                    $sig = @(Get-PGPorContinuar $plan)
                    if ($sig.Count) {
                        Write-Host ''
                        Write-Host 'Ready for the next step (they already rebooted):' -ForegroundColor Cyan
                        foreach ($r in $sig) { Write-Host ("  {0,-16} ring {1,-7} {2}" -f $r.Servidor, $r.Anillo, $r.Detalle) }
                        $man = @($sig | Where-Object { $_.Anillo -eq 'MANUAL' })
                        $txt = if ($man.Count) { 'Type BACKUP OK to continue the MANUAL ones too (' + (($man | ForEach-Object { $_.Servidor }) -join ', ') + '); Enter = simulate only' }
                               else { 'Type INSTALL to continue (Enter = simulate only)' }
                        $resp = Read-Host $txt
                        $real = if ($man.Count) { $resp -ceq 'BACKUP OK' } else { $resp -ceq 'INSTALL' }
                        Resume-PGPlan -Plan $plan -Config $cfg -Simular:(-not $real)
                        if ($real) { Offer-Reinicio $plan }
                    }
                }
                'T' { Invoke-ReinicioProgramado (Get-Plan) }
                'D' {
                    $plan = Get-Plan
                    $fall = @(Get-PGFallidos $plan)
                    $dif = @(Get-PGDiferidos $plan)
                    if ($fall.Count) {
                        Write-Host ''
                        Write-Host 'Failed servers still in their ring (they block the next ring):' -ForegroundColor Yellow
                        for ($i = 0; $i -lt $fall.Count; $i++) { Write-Host ('  {0,2}. {1,-16} ring {2}  {3}' -f ($i + 1), $fall[$i].Servidor, $fall[$i].Anillo, $fall[$i].Estado) }
                    }
                    else { Write-Host 'No failed servers in numbered rings.' -ForegroundColor Green }
                    if ($dif.Count) {
                        Write-Host ''
                        Write-Host 'Deferred servers (ring DEFERRED):' -ForegroundColor Cyan
                        foreach ($d in $dif) { Write-Host ('      {0,-16} was ring {1}  {2}' -f $d.Servidor, $d.Anillo, $d.Estado) }
                    }
                    if (-not $fall.Count -and -not $dif.Count) { break }
                    Write-Host ''
                    $hint = @()
                    if ($fall.Count) { $hint += 'numbers separated by commas or ALL = defer' }
                    if ($dif.Count) { $hint += 'RETURN = put the deferred ones back in their ring' }
                    $r = (Read-Host ($hint -join '; ') + '; Enter = cancel').Trim()
                    if (-not $r) { break }
                    if ($r -ieq 'RETURN' -and $dif.Count) {
                        [void](Set-PGDiferido -Plan $plan -Servidores @($dif | ForEach-Object { $_.Servidor }) -Restaurar)
                    }
                    elseif ($fall.Count) {
                        $sel = if ($r -ieq 'ALL') { $fall } else { @($r.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+$' -and [int]$_ -ge 1 -and [int]$_ -le $fall.Count } | ForEach-Object { $fall[[int]$_ - 1] }) }
                        if (-not $sel.Count) { throw 'Nothing selected.' }
                        [void](Set-PGDiferido -Plan $plan -Servidores @($sel | ForEach-Object { $_.Servidor }))
                        Write-Host 'Done. The next ring is no longer blocked by them. To retry them later: option 5, ring DEFERRED.' -ForegroundColor Green
                    }
                }
                '8' { Get-PGEstado | Sort-Object Inicio | ConvertTo-PGVista | Format-Table Server, Ring, Status, Start, Detail -Wrap | Out-String -Width 220 | Write-Host; Show-PGAlertaReinicio (Get-PGUltimoPlan) }
                '9' { $s = Read-Host 'DNS name of the server'; Restore-PGWindowsUpdate $s }
                'C' {
                    $plan = Get-PGUltimoPlan
                    Write-Host ' Which servers to check besides this machine?' -ForegroundColor Cyan
                    if ($plan) { Write-Host '   1. Those that will be installed (approved and MANUAL ones of the plan)'; Write-Host '   2. All of the plan' }
                    Write-Host '   3. A single one (DNS name)'
                    $r = (Read-Host 'Choose (Enter = only this machine)').Trim()
                    $lista = @()
                    if ($r -eq '1' -and $plan) { $lista = @(Get-PGServidoresDePlan -Plan $plan -Filas @(Get-PGFilasInstalables $plan)) }
                    elseif ($r -eq '2' -and $plan) { $lista = @(Get-PGServidoresDePlan -Plan $plan) }
                    elseif ($r -eq '3') { $n = (Read-Host 'DNS name of the server').Trim(); if ($n) { $lista = @([pscustomobject]@{ Nombre = $(if ($n -match '^\d{1,3}(\.\d{1,3}){3}$') { $n } else { $n.Split('.')[0] }); DNS = $n; Anillo = '' }) } }
                    [void](Invoke-PGRequisitos -Config $cfg -Raiz $PSScriptRoot -Servidores $lista -Reparar)
                }
                '0' { }
                default { Write-Host 'Invalid option.' -ForegroundColor Yellow }
            }
        }
        catch { Write-PGLog $_.Exception.Message 'ERROR' }
        if ($op -ne '0') { Wait-PGContinuar -Interfaz $ui }
    } while ($op -ne '0')
}

#endregion

# Main menu
$principal = @(
    @{ Clave = 'S'; Texto = 'SCAN: inventory, vulnerabilities and report (read only)' }
    @{ Clave = 'I'; Texto = 'INSTALL: plan, rings, patches and reboots (with approval)'; Peligro = $true }
    @{ Clave = '0'; Texto = 'Exit' }
)
do {
    $op = Show-PGMenu -Titulo 'MAIN MENU' -Subtitulo 'PATCH MANAGEMENT' -Cliente $cfg.Cliente -Opciones $principal -Interfaz $ui
    switch ($op) {
        'S' { Show-MenuScan }
        'I' { Show-MenuInstalacion }
        '0' { }
        default { Write-Host 'Invalid option.' -ForegroundColor Yellow; Start-Sleep -Milliseconds 700 }
    }
} while ($op -ne '0')
Show-PGFin -Interfaz $ui
