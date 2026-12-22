#requires -Version 5.1
<#
.SYNOPSIS
    PatchGuard: inventory of the servers, cross-check with Microsoft / CISA vulnerabilities, and patch installation with approval, by rings.

.DESCRIPTION
    One single launcher. It has two parts:
      S  SCAN (phases 1 and 2): read-only. It does not install patches, does not reboot and does not change configuration.
      I  INSTALLATION (phase 3): with approval, by rings. It only reboots when you order it (option T).
    It opens a window. Where there is no desktop (Server Core), or with -Console, it uses the text menus: they do the same.
    With -Automatic it only runs the scan (updates the sources, takes the inventory and generates the report), without window or menus.
    With -Demo the window opens with 15 invented servers: it does not touch the network, install or reboot anything.

.EXAMPLE
    .\Start-PatchGuard.ps1
.EXAMPLE
    .\Start-PatchGuard.ps1 -Console     # text menus
.EXAMPLE
    .\Start-PatchGuard.ps1 -Demo        # window with invented servers
.EXAMPLE
    .\Start-PatchGuard.ps1 -Automatic -Threads 20
.EXAMPLE
    .\Start-PatchGuard.ps1 -ForceDownload   # downloads all bulletins again even if they already exist
#>
[CmdletBinding()]
param(
    [switch]$Automatic,
    [switch]$ForceDownload,
    [switch]$Console,
    [switch]$Demo,
    [ValidateRange(1, 64)][int]$Threads = 10
)

$ErrorActionPreference = 'Stop'
# Your settings do not come in the download, only their first version (defaults): copying a new version on top keeps yours.
# Without permission to write here it is done after asking for administrator; the demo does not need it.
foreach ($f in 'config.json', 'checks.json', 'vigilancia.json') {
    $de = Join-Path (Join-Path $PSScriptRoot 'defaults') $f; $en = Join-Path $PSScriptRoot $f
    if (-not (Test-Path -LiteralPath $en) -and (Test-Path -LiteralPath $de)) { try { Copy-Item -LiteralPath $de $en } catch { } }
}
Import-Module (Join-Path $PSScriptRoot 'PatchGuard.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'PatchGuard.Install.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'PatchGuard.UI.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'PatchGuard.Requirements.psm1') -Force

# The window, if this machine can open one.
$ventana = $false
if (-not $Automatic -and -not $Console) {
    Import-Module (Join-Path $PSScriptRoot 'PatchGuard.Datos.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'PatchGuard.App.psm1') -Force -DisableNameChecking
    $ventana = Test-PGVentana
    if (-not $ventana) { Write-Host 'This session cannot open windows: the text menus are used (they do the same).' -ForegroundColor Yellow }
}
if ($Demo) {
    if (-not $ventana) { Write-Host 'The demo needs the window.' -ForegroundColor Red; exit 1 }
    . (Join-Path $PSScriptRoot 'PatchGuard.Demo.ps1')
    $raizDemo = Join-Path ([IO.Path]::GetTempPath()) 'PatchGuard-demo'
    New-PGDemo -Origen $PSScriptRoot -Raiz $raizDemo
    Enable-PGDemo $raizDemo; Initialize-PGApp $raizDemo
    Start-PGApp -Raiz $raizDemo -Demo
    exit 0
}

if (-not (Test-PGAdmin)) {
    # The window asks for permission directly with the Windows prompt; the menus ask first.
    if ($ventana) { if (Request-PGElevacion -Script $PSCommandPath -Argumentos @(if ($PSBoundParameters.ContainsKey('Threads')) { '-Threads', [string]$Threads }) -SinPreguntar -Ventana) { exit 0 }; Read-Host 'PatchGuard needs administrator permission. Press Enter to close'; exit 1 }
    $fw = @()
    if ($Console) { $fw += '-Console' }
    if ($Automatic) { $fw += '-Automatic' }
    if ($ForceDownload) { $fw += '-ForceDownload' }
    if ($PSBoundParameters.ContainsKey('Threads')) { $fw += '-Threads'; $fw += [string]$Threads }
    if (-not (Request-PGElevacion -Script $PSCommandPath -Argumentos $fw)) { Write-Host 'PatchGuard must run as administrator, with an account that has permissions on the servers.' -ForegroundColor Red }
    exit 1
}

if ($ventana) {
    Initialize-PGApp $PSScriptRoot
    try { Start-PGApp -Raiz $PSScriptRoot -Hilos $Threads; exit 0 }
    catch {
        Write-PGLog "The window could not be opened: $($_.Exception.Message) $($_.ScriptStackTrace)" 'ERROR'
        Write-Host 'The text menus are used instead.' -ForegroundColor Yellow
    }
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
    $lista = @(Get-PGListaVigilancia)
    $vig = @(if ($lista.Count) { Get-PGVigilancia -Inventario $Inventario -Correcciones $corr -Lista $lista })
    $html = Export-PGReporte -Evaluacion $eval -Inventario $Inventario -Config $cfg -Correcciones $corr -Vigilancia $vig -FechaInventario $(if (Test-Path $rutaInv) { (Get-Item $rutaInv).LastWriteTime })
    if ($lista.Count) { Show-PGVigilancia -Inventario $Inventario -Vigilancia $vig -Lista $lista -Config $cfg -Evaluacion $eval }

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
        $op = Show-PGMenu -Titulo 'SCAN' -Subtitulo 'PHASES 1 AND 2 - READ ONLY' -Cliente $cfg.Cliente -Opciones $opciones -Interfaz $ui -Tablero (Get-PGTablero)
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
                            IIS, ASPNET, HyperV, Cluster, ClusterName, ADFS, SharePoint, Exchange, ExchangeVersion, RRAS, DNSServer, ISCSI, OpenSSH, RebootPending, LastBoot, Error | Out-String | Write-Host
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

# Before installing: checks what works on those servers. If something already fails, you decide. Returns the servers to install ($null = cancel).
function Confirm-SaludPrevia {
    param([string]$Plan, [string]$Anillo, [string[]]$Servidor)
    $filas = @(Get-PGFilasInstalables -Plan $Plan -Anillo $Anillo -Servidor $Servidor)
    if ($Anillo -ne 'MANUAL') { $ap = @(Get-PGAprobados $Plan | ForEach-Object { $_.Servidor }); $filas = @($filas | Where-Object { $ap -contains $_.Servidor }) }
    $srv = @($filas | Group-Object Servidor | ForEach-Object { [pscustomobject]@{ Servidor = $_.Name; DNS = $_.Group[0].DNS } })
    # The ones already installed (or waiting for something) are not going to be installed again.
    $nombre = Split-Path $Plan -Leaf
    $srv = @($srv | Where-Object { $u = Get-PGUltimoRegistro $_.Servidor; -not $u -or -not ($u.Estado -in 'LAUNCHED', 'NO RESULT', 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING', 'FAILED REBOOT', 'INSTALLED', 'SERVICES DOWN', 'SERVICES UNKNOWN', 'ROLLBACK DONE' -or ($u.Estado -eq 'VERIFIED' -and $u.Plan -eq $nombre)) })
    $todos = @($filas | ForEach-Object { $_.Servidor } | Select-Object -Unique)
    if (-not $srv.Count) { return $todos }
    $malas = @(Get-PGFallasPrevias -Servidores $srv -Config $cfg)
    if (-not $malas.Count) { return $todos }
    Write-Host ''
    Write-Host 'This ALREADY fails, before installing anything:' -ForegroundColor Yellow
    foreach ($m in $malas) { Write-Host ('  {0,-16} {1}: {2}' -f $m.Servidor, $m.Nombre, $m.Valor) -ForegroundColor Yellow }
    Write-Host 'If you go on, it is written down as "already failed before patching" and the patch is not blamed for it.' -ForegroundColor Gray
    $r = (Read-Host 'Type CONTINUE to install anyway, SKIP to leave those servers out (Enter = cancel)').Trim()
    if ($r -ceq 'CONTINUE') { return $todos }
    if ($r -ceq 'SKIP') { return @($todos | Where-Object { @($malas | ForEach-Object { $_.Servidor }) -notcontains $_ }) }
    $null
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

# Roles of each server according to the plan or the last inventory: name -> "DC, DNS".
function Get-RolesConocidos {
    param([string]$Plan)
    $rol = @{}
    try { foreach ($f in @(Import-PGCsv $Plan)) { $rol[[string]$f.Servidor] = [string]$f.Rol } } catch { }
    try { if (Test-Path $rutaInv) { foreach ($e in @(Import-Clixml $rutaInv)) { if ($e.Build -and -not $rol.ContainsKey([string]$e.Nombre)) { $rol[[string]$e.Nombre] = (@(Get-PGRoles $e) -join ', ') } } } } catch { }
    $rol
}

# Of the chosen servers, the ones that are domain controllers or cluster nodes.
function Get-Redundantes {
    param([string]$Plan, $Destinos)
    $rol = Get-RolesConocidos $Plan
    foreach ($d in @($Destinos)) { if (@(([string]$rol[[string]$d.Servidor]) -split ',\s*' | Where-Object { $_ -in 'DC', 'Cluster' }).Count) { $d.Servidor } }
}

# Undo an installation: uninstalls what PatchGuard added after the restore point of that server.
function Invoke-MenuRollback {
    $c = @(Get-PGRollbackInfo)
    if (-not $c.Count) { Write-Host 'There are no installations to roll back.' -ForegroundColor Yellow; return }
    Write-Host ''
    Write-Host 'Last installation of each server:' -ForegroundColor Cyan
    for ($i = 0; $i -lt $c.Count; $i++) { Write-Host ('  {0,2}. {1,-16} {2,-18} {3}  {4}' -f ($i + 1), $c[$i].Servidor, $c[$i].Estado, $c[$i].Inicio, $c[$i].Plan) }
    $r = (Read-Host 'Numbers to roll back, separated by commas (Enter = back)').Trim()
    if (-not $r) { return }
    $sel = @($r.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+$' -and [int]$_ -ge 1 -and [int]$_ -le $c.Count } | Select-Object -Unique | ForEach-Object { $c[[int]$_ - 1] })
    if (-not $sel.Count) { throw 'Nothing selected.' }
    $ok = @()
    foreach ($x in $sel) {
        Write-Host ''
        $pt = Get-PGPuntoRemoto $x.DNS $x.Plan
        if (-not $pt) { Write-Host "  $($x.Servidor): no restore point on the server (installed with a version before 1.1, or deleted). It cannot be rolled back from here." -ForegroundColor Red; continue }
        Write-Host ("  {0}: back to build {1}.{2} (restore point of {3})" -f $x.Servidor, $pt.Build, $pt.UBR, $pt.Creado) -ForegroundColor Cyan
        $q = @($pt.Agregados | Where-Object { $_ -and $_ -notmatch 'ServicingStack' })
        if ($q.Count) { foreach ($p in $q) { Write-Host "      uninstall $p" } } elseif (-not $pt.Registrado) { Write-Host '      the installation was cut: what was added is worked out on the server' }
        else { Write-Host '      nothing to uninstall was recorded' -ForegroundColor Yellow }
        if ("$($x.Objetivos)" -match '(^|;)SQL ') { Write-Host '      SQL Server updates are NOT rolled back: for SQL use the backup or uninstall the KB by hand' -ForegroundColor Yellow }
        $ok += $x
    }
    if (-not $ok.Count) { return }
    Write-Host ''
    Write-Host 'The server becomes vulnerable again to what those patches fixed. It is not rebooted: the reboot is scheduled afterwards (option T).' -ForegroundColor Yellow
    Write-Host 'If the server does not start, this does not help: use the backup or the VM checkpoint.' -ForegroundColor Yellow
    if ((Read-Host "Type ROLLBACK to uninstall on: $(@($ok | ForEach-Object { $_.Servidor }) -join ', ') (Enter = cancel)") -cne 'ROLLBACK') { Write-Host 'Nothing was done.' -ForegroundColor Yellow; return }
    Invoke-PGRollback $ok $cfg
    Offer-Reinicio (Get-PGUltimoPlan)
}

# Only one PatchGuard at a time can install from this folder (they share Data\installation.csv). $true if this window has it.
function Enter-Instalacion {
    $f = Join-Path $datos 'installing.lock'
    try {
        $script:candado = [IO.File]::Open($f, 'Create', 'Write', 'Read')
        $b = [Text.Encoding]::ASCII.GetBytes("$env:USERNAME since $(Get-Date -Format 'yyyy-MM-dd HH:mm')"); $script:candado.Write($b, 0, $b.Length); $script:candado.Flush()
        return $true
    }
    catch {
        $q = ''; try { $fs = [IO.File]::Open($f, 'Open', 'Read', 'ReadWrite'); $sr = New-Object IO.StreamReader $fs; $q = $sr.ReadToEnd(); $sr.Dispose() } catch { }
        Write-Host "Another PatchGuard window is already in the installation menu of this folder$(if ($q) { " ($q)" }). Close it first." -ForegroundColor Red
        $false
    }
}

# NOW in option T: reboots the chosen servers in a safe order, waits for them and, at the end, reboots this machine if it is in the list.
function Invoke-ReinicioAhora {
    param([string]$Plan, $Destinos)
    Write-Host ''
    Write-Host 'Checking the chosen servers (access, roles and whether something is being installed)...' -ForegroundColor Cyan
    $eq = @(Get-PGInventario -Servidores @($Destinos | ForEach-Object { [pscustomobject]@{ Nombre = $_.Servidor; DNS = $_.DNS; EsDC = $false } }) -TimeoutMs $cfg.TimeoutPuertoMs)
    # In case something did not return its DNS name (read error), the one that was chosen is used.
    foreach ($e in $eq) { if (-not $e.PSObject.Properties['DNS'] -or -not $e.DNS) { $e | Add-Member -NotePropertyName DNS -NotePropertyValue (@($Destinos | Where-Object { $_.Servidor -eq $e.Nombre })[0].DNS) -Force } }
    $orden = @(Get-PGOrdenReinicio -Equipos $eq -Roles (Get-RolesConocidos $Plan) -HostFisico (Get-PGHostFisico))

    $crit = @($orden | Where-Object { $_.Grupo -ne 'OUT' -and $_.Criticos.Count })
    if ($crit.Count) {
        Write-Host ''
        Write-Host 'These are rebooted apart, one at a time, and need a recent, reviewed backup:' -ForegroundColor Yellow
        foreach ($x in $crit) { Write-Host ('   {0,-16} {1}{2}' -f $x.Servidor, ($x.Criticos -join ', '), $(if ($x.Criticos -contains 'Hyper-V') { '   ALL its virtual machines stop' } elseif ($x.Criticos -contains 'Cluster') { '   PatchGuard does not move its roles: drain it before' })) -ForegroundColor Yellow }
        if ((Read-Host 'Type BACKUP OK to include them (Enter = leave them out)') -cne 'BACKUP OK') { foreach ($x in $crit) { $x.Grupo = 'OUT'; $x.Motivo = 'without backup confirmation' } }
    }
    $van = @($orden | Where-Object { $_.Grupo -ne 'OUT' })
    Write-Host ''
    foreach ($x in @($orden | Where-Object { $_.Grupo -eq 'OUT' })) { Write-Host ('   Left out: {0}, {1}' -f $x.Servidor, $x.Motivo) -ForegroundColor Yellow }
    if (-not $van.Count) { Write-Host 'There is nothing to reboot.' -ForegroundColor Yellow; return }
    Write-Host ("Reboot NOW ({0:yyyy-MM-dd HH:mm}), in this order:" -f (Get-Date)) -ForegroundColor Cyan
    $k = 1; $todos = @($van | Where-Object { $_.Grupo -eq 'ALL' })
    if ($todos.Count) { Write-Host ("   {0}. Together:      {1}" -f $k++, (@($todos | ForEach-Object { $_.Servidor }) -join ', ')) }
    foreach ($x in @($van | Where-Object { $_.Grupo -in 'ONE', 'HOST' })) { Write-Host ("   {0}. {1,-14} {2}" -f $k++, $(if ($x.Grupo -eq 'HOST') { 'Hyper-V host:' } else { 'Alone:' }), $x.Servidor) }
    $yo = @($van | Where-Object { $_.Grupo -eq 'SELF' })
    if ($yo.Count) { Write-Host ("   {0}. This machine:  {1}   (the last one: PatchGuard closes)" -f $k, $yo[0].Servidor) -ForegroundColor Yellow }
    Write-Host 'Users get a 30-second warning. Each step waits until the previous servers are back.' -ForegroundColor Gray
    if ((Read-Host 'Type REBOOT NOW to start (Enter = cancel)') -cne 'REBOOT NOW') { Write-Host 'Nothing was rebooted.' -ForegroundColor Yellow; return }
    $verificar = $van.Count -gt $yo.Count -and (Read-Host 'Verify them (option 7) as soon as they are back? (y/n, Enter = y)') -notmatch '^\s*n'

    $script:directo = $null
    $preguntar = { if ($null -eq $script:directo) { $script:directo = (Read-Host 'The task could not be used (an antivirus/XDR can block it). Reboot with shutdown.exe directly instead? (y/n, Enter = n)') -match '^\s*[ys]' }; $script:directo }
    $seguir = {
        param($Malos)
        Write-Host ''
        foreach ($m in $Malos) { Write-Host ('   {0}: {1}' -f $m.Servidor, $m.Motivo) -ForegroundColor Red }
        (Read-Host 'Check it before going on. Type CONTINUE to reboot the next ones anyway (Enter = stop here)') -ceq 'CONTINUE'
    }
    $r = Invoke-PGReinicioAhora -Orden $orden -Config $cfg -Continuar $seguir -PreguntarDirecto $preguntar
    Write-Host ''
    if ($r.Bien.Count) { Write-Host "Rebooted and back: $($r.Bien -join ', ')" -ForegroundColor Green }
    foreach ($m in $r.Mal) { Write-Host "To check: $($m.Servidor), $($m.Motivo)" -ForegroundColor Red }
    if ($verificar -and $r.Bien.Count) { Test-PGPlan -Plan $Plan -Config $cfg -Todos }
    if ($r.Parado) { Write-Host 'Stopped: the rest was not rebooted.' -ForegroundColor Yellow; return }
    if ($yo.Count) {
        if (Send-PGReinicio $yo[0] $preguntar) {
            Write-Host ''
            Write-Host "THIS MACHINE ($($yo[0].Servidor)) REBOOTS IN A MOMENT, after a 30-second warning. To cancel it then: shutdown /a" -ForegroundColor Red
            Write-Host 'When it is back, open PatchGuard again and use option 7 (Verify).' -ForegroundColor Cyan
        }
    }
    elseif (-not $verificar) { Write-Host 'Next: option 7 (Verify).' -ForegroundColor Cyan }
}

# Reboots NOW, creates (or cancels) a reboot task on the servers that need it. PatchGuard never reboots by itself: only when you type it.
function Invoke-ReinicioProgramado {
    param([string]$Plan)
    $pend = @(Get-PGReinicioPendiente $Plan -Todos)
    # This machine too, if Windows says it waits for a reboot (even if PatchGuard did not install that patch).
    $yo = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [Environment]::MachineName }
    if ((Test-PGReinicioLocal) -and -not @($pend | Where-Object { Test-PGEsEstaMaquina $_.Servidor $_.DNS }).Count) { $pend += [pscustomobject]@{ Servidor = $yo; DNS = $yo; Estado = 'REBOOT (Windows)' } }
    $prog = @(Get-PGReinicios)
    Write-Host ''
    if ($pend.Count) {
        Write-Host 'Servers waiting for a reboot:' -ForegroundColor Yellow
        for ($i = 0; $i -lt $pend.Count; $i++) {
            $p = $prog | Where-Object { $_.Servidor -eq $pend[$i].Servidor } | Select-Object -Last 1
            Write-Host ('  {0,2}. {1,-16} {2}{3}{4}' -f ($i + 1), $pend[$i].Servidor, $pend[$i].Estado, $(if (Test-PGEsEstaMaquina $pend[$i].Servidor $pend[$i].DNS) { '   (this machine)' }), $(if ($p) { "   (reboot task: $($p.Fecha))" } else { '' }))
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
        $t = (Read-Host 'When? NOW, or date and time, server local time (yyyy-MM-dd HH:mm, or HH:mm = today; Enter = back)').Trim()
        if (-not $t) { return }
        if ($t -ieq 'NOW') { Invoke-ReinicioAhora $Plan $dest; return }
        $cuando = Convert-PGFechaHora $t
        if (-not $cuando) { Write-Host 'Could not read it. Examples: NOW   or   2026-12-19 23:30   or   23:30' -ForegroundColor Yellow }
        elseif ($cuando -le (Get-Date).AddMinutes(2)) { Write-Host 'It must be at least 2 minutes from now.' -ForegroundColor Yellow; $cuando = $null }
    }
    # Domain controllers and cluster nodes back each other up: they never reboot at the same time.
    $horas = @{}; foreach ($x in $dest) { $horas[$x.Servidor] = $cuando }
    $redundantes = @(Get-Redundantes $Plan $dest)
    if ($redundantes.Count -gt 1) {
        Write-Host ''
        Write-Host ("Domain controllers / cluster nodes ({0}): they must not reboot at the same time." -f ($redundantes -join ', ')) -ForegroundColor Yellow
        $mm = 0
        while ($mm -lt 10) { $t = (Read-Host 'Minutes between one and the next (Enter = 30, minimum 10)').Trim(); $mm = if (-not $t) { 30 } elseif ($t -match '^\d{1,3}$') { [int]$t } else { 0 } }
        for ($k = 0; $k -lt $redundantes.Count; $k++) { $horas[$redundantes[$k]] = $cuando.AddMinutes($mm * $k) }
    }
    $espera = 0; if ($cfg.Instalacion.PSObject.Properties['EsperaReinicioMin']) { $espera = [int]$cfg.Instalacion.EsperaReinicioMin }
    Write-Host ''
    Write-Host 'Reboots (server local time), with a 2-minute warning on screen:' -ForegroundColor Cyan
    foreach ($x in @($dest | Sort-Object { $horas[$_.Servidor] })) { Write-Host ('   {0:dddd yyyy-MM-dd HH:mm}  {1}  ({2})' -f $horas[$x.Servidor], $x.Servidor, $x.DNS) }
    Write-Host 'If an installation is running on a server at that time, it is NOT rebooted (option 7 tells you). shutdown /a on the server cancels it during the warning.' -ForegroundColor Yellow
    if ((Read-Host 'Type REBOOT to create the task (Enter = cancel)') -cne 'REBOOT') { Write-Host 'Nothing was created.' -ForegroundColor Yellow; return }
    foreach ($x in $dest) {
        $o = New-PGTareaReinicio -Servidor $x.Servidor -DNS $x.DNS -Cuando $horas[$x.Servidor] -Plan $Plan -EsperaMin $espera
        Write-Host ("  {0,-16} {1}" -f $x.Servidor, $o.Detalle) -ForegroundColor $(if ($o.Ok) { 'Green' } else { 'Red' })
    }
    Write-Host 'After the reboot: option 7 (Verify).' -ForegroundColor Cyan
}

# After a real installation: if servers need a reboot, offers to do it now or schedule it.
function Offer-Reinicio {
    param([string]$Plan)
    if (-not @(Get-PGReinicioPendiente $Plan -Todos).Count) { return }
    if ((Read-Host 'Reboot them now or schedule it? (y/n, Enter = n)') -match '^\s*[ys]') { Invoke-ReinicioProgramado $Plan }
}

# The server rack in full, as a list with the detail (option 8, or after an analysis that leaves nothing to install).
function Show-Tablero {
    $t = Get-PGTablero
    if (-not @($t.Servidores).Count) { return }
    Write-Host ''
    Write-Host "Servers$(if ($t.Analisis) { " (last analysis: $($t.Analisis))" }):" -ForegroundColor Cyan
    foreach ($s in $t.Servidores) {
        $txt = switch ($s.Estado) { 'OK' { 'UP TO DATE' } 'NO PATCH' { 'UNSUPPORTED' } 'VERIFY' { 'TO VERIFY' } default { $s.Estado } }
        Write-Host ('  {0,-16} {1,-12} {2}' -f $s.Nombre, $txt, $s.Detalle) -ForegroundColor $(switch ($s.Estado) { { $_ -in 'OK', 'VERIFIED' } { 'Green' } { $_ -in 'FAILED', 'SERVICES' } { 'Red' } { $_ -in 'REBOOT', 'PENDING' } { 'Yellow' } default { 'Gray' } })
    }
}

function Show-MenuInstalacion {
    if (-not $cfg.Instalacion) { Write-Host 'The "Instalacion" section is missing in config.json.' -ForegroundColor Red; Wait-PGContinuar -Interfaz $ui; return }
    if (-not (Enter-Instalacion)) { Wait-PGContinuar -Interfaz $ui; return }
    $opciones = @(
        @{ Clave = '1'; Texto = 'Analyze the domain (roles and needed patches) and create a plan' }
        @{ Clave = '2'; Texto = 'Assign rings and approve automatically (by rules)' }
        @{ Clave = '3'; Texto = 'Check that each approved server offers its KBs (no install)' }
        @{ Clave = '4'; Texto = 'Download the plan packages (does not install)' }
        @{ Clave = '5'; Texto = 'Install a ring'; Peligro = $true }
        @{ Clave = '6'; Texto = 'Install MANUAL servers (DC, Hyper-V, SQL, cluster)'; Peligro = $true }
        @{ Clave = '7'; Texto = 'Verify (after rebooting): build and services' }
        @{ Clave = 'T'; Texto = 'Reboot servers: NOW or scheduled / cancel a scheduled one' }
        @{ Clave = 'R'; Texto = 'Rollback: uninstall what was installed on a server'; Peligro = $true }
        @{ Clave = 'D'; Texto = 'Defer servers that failed, to move on / bring them back' }
        @{ Clave = '8'; Texto = 'View status' }
        @{ Clave = '9'; Texto = 'Restore Windows Update on a server' }
        @{ Clave = 'C'; Texto = 'Check requirements (permissions, connections, server access)' }
        @{ Clave = '0'; Texto = 'Back' }
    )
    do {
        $op = Show-PGMenu -Titulo 'INSTALLATION' -Subtitulo 'PHASE 3 - WITH APPROVAL' -Cliente $cfg.Cliente -Opciones $opciones -Interfaz $ui -Tablero (Get-PGTablero)
        try {
            switch ($op) {
                '1' {
                    $abiertos = @(Get-PGPorVerificar -Todos)
                    if ($abiertos.Count) { Write-Host ("Not finished yet from an earlier plan: {0}. They are not lost: option 7 (Verify) and option T still include them." -f (@($abiertos | ForEach-Object { "$($_.Servidor) ($($_.Estado))" }) -join ', ')) -ForegroundColor Yellow }
                    Update-PGFuentes $cfg -Forzar:$ForceDownload
                    $inv = @(Get-PGInventario -Servidores (Get-PGServidores $cfg) -TimeoutMs $cfg.TimeoutPuertoMs)
                    $corr = @(Get-PGCorreccionesDesdeArchivos)
                    $eval = @(Get-PGEvaluacion -Inventario $inv -Correcciones $corr -Config $cfg)
                    $vig = @(Get-PGVigilancia -Inventario $inv -Correcciones $corr -Lista @(Get-PGListaVigilancia))
                    Export-PGReporte -Evaluacion $eval -Inventario $inv -Config $cfg -Correcciones $corr -Vigilancia $vig | Out-Null
                    Show-PGAnalisis -Inventario $inv -Evaluacion $eval -Config $cfg
                    Show-PGVigilancia -Inventario $inv -Vigilancia $vig -Lista @(Get-PGListaVigilancia) -Config $cfg -Evaluacion $eval
                    $plan = New-PGPlan -Inventario $inv -Evaluacion $eval -Config $cfg -Vigilancia $vig
                    if ($plan) {
                        if ((Read-Host 'Assign rings and approve automatically by rules? (y/n, Enter = y)') -notmatch '^\s*n') { Invoke-AprobacionAuto $plan }
                        else { Write-Host 'Open the CSV, put YES in the Approve column, review Ring and KB, and save.' -ForegroundColor Yellow }
                    }
                    else { Show-Tablero }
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
                    $van = $null
                    if ($real -and $anillo -match '^\d+$') { $b = @(Get-PGBloqueoAnillo $plan ([int]$anillo) | Sort-Object -Unique); if ($b.Count) { throw "Previous rings still need to be verified: $($b -join ', ')" } }
                    if ($real -and @(Get-PGFilasInstalables -Plan $plan -Anillo $anillo).Count) { $van = @(Confirm-SaludPrevia $plan $anillo | Where-Object { $_ }); if (-not $van.Count) { Write-Host 'Nothing was installed.' -ForegroundColor Yellow; break } }
                    Install-PGPlan -Plan $plan -Anillo $anillo -Servidor $van -Config $cfg -Simular:(-not $real) -Origen $origen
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
                        $sel = @(Confirm-SaludPrevia $plan 'MANUAL' $sel | Where-Object { $_ })
                        if (-not $sel.Count) { Write-Host 'Nothing was installed.' -ForegroundColor Yellow; break }
                    }
                    Install-PGPlan -Plan $plan -Anillo 'MANUAL' -Servidor $sel -Config $cfg -Simular:(-not $real) -AprobarManual -Origen $origen
                    if ($real) { Offer-Reinicio $plan }
                }
                '7' {
                    $plan = Get-Plan
                    Test-PGPlan -Plan $plan -Config $cfg -Todos
                    $caidos = @(Get-PGServiciosCaidos)
                    if ($caidos.Count) {
                        Write-Host ''
                        Write-Host 'Patched, but with services or checks to review:' -ForegroundColor Red
                        foreach ($x in $caidos) { Write-Host ('  {0,-16} {1}' -f $x.Servidor, $x.Detalle) -ForegroundColor Yellow }
                        Write-Host '  Fix it and verify again (option 7), accept it if it is normal, or roll back.' -ForegroundColor Cyan
                        $rc = (Read-Host 'Type ACCEPT to mark them as VERIFIED as they are, ROLLBACK to undo the installation (Enter = leave them pending)').Trim()
                        if ($rc -ceq 'ACCEPT') { Confirm-PGServicios @($caidos | ForEach-Object { $_.Servidor }) }
                        elseif ($rc -ceq 'ROLLBACK') { Invoke-MenuRollback; break }
                    }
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
                'T' { Invoke-ReinicioProgramado (Get-PGUltimoPlan) }
                'R' { Invoke-MenuRollback }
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
                '8' { Show-Tablero; Get-PGEstado | Sort-Object Inicio | ConvertTo-PGVista | Format-Table Server, Ring, Status, Start, Detail -Wrap | Out-String -Width 220 | Write-Host; Show-PGAlertaReinicio (Get-PGUltimoPlan) -Todos }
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
    if ($script:candado) { $script:candado.Dispose(); $script:candado = $null }
}

#endregion

# Main menu
$principal = @(
    @{ Clave = 'S'; Texto = 'SCAN: inventory, vulnerabilities and report (read only)' }
    @{ Clave = 'I'; Texto = 'INSTALL: plan, rings, patches and reboots (with approval)'; Peligro = $true }
    @{ Clave = '0'; Texto = 'Exit' }
)
do {
    $op = Show-PGMenu -Titulo 'MAIN MENU' -Subtitulo 'PATCH MANAGEMENT' -Cliente $cfg.Cliente -Opciones $principal -Interfaz $ui -Tablero (Get-PGTablero)
    switch ($op) {
        'S' { Show-MenuScan }
        'I' { Show-MenuInstalacion }
        '0' { }
        default { Write-Host 'Invalid option.' -ForegroundColor Yellow; Start-Sleep -Milliseconds 700 }
    }
} while ($op -ne '0')
Show-PGFin -Interfaz $ui
