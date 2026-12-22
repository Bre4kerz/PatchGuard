#requires -Version 5.1
<#
    PatchGuard - Phase 3: plan with approval, packages, ring-based installation and verification.
    Uses the functions of PatchGuard.psm1. Does not reboot servers.
#>
$script:Raiz = $PSScriptRoot
# Download and cache of .msu/.cab packages (installation from the PatchGuard server).
Import-Module (Join-Path $PSScriptRoot 'PatchGuard.Packages.psm1') -Force -Global -DisableNameChecking

# Ends the detail of a server that failed the checks BETWEEN two patches: accepting it does not finish it.
$script:FaltaMas = ' (more patches remain)'

function Initialize-PGInstalacion {
    param([string]$Ruta = $script:Raiz)
    $script:Raiz = $Ruta
    foreach ($d in 'Data', 'Plans', 'Packages') { New-Item (Join-Path $Ruta $d) -ItemType Directory -Force | Out-Null }
}

#region Plan ---------------------------------------------------------------------

# Returns why a server must go separately; empty if it can go in a ring.
function Get-PGRolManual {
    param($Equipo)
    $r = @()
    if ($Equipo.EsDC) { $r += 'DC' }
    if (@($Equipo.SQL | Where-Object { $_ }).Count) { $r += 'SQL' }
    if ($Equipo.HyperV) { $r += 'Hyper-V' }
    if ($Equipo.Cluster) { $r += 'Cluster' }
    # They are patched with their own care (maintenance mode, farm, federation): always by hand.
    if ($Equipo.Exchange) { $r += 'Exchange' }
    if ($Equipo.SharePoint) { $r += 'SharePoint' }
    if ($Equipo.ADFS) { $r += 'AD FS' }
    # The backup server: rebooting it in the middle of a backup cuts the job.
    if ($Equipo.PSObject.Properties['Veeam'] -and $Equipo.Veeam) { $r += 'Veeam' }
    $r -join ', '
}

function Get-PGAnilloDe {
    param($Config, [string]$Servidor)
    $a = $Config.Instalacion.Anillos
    if ($a) {
        foreach ($p in $a.PSObject.Properties) {
            if (@($p.Value) -contains $Servidor) { return $p.Name }
        }
    }
    'NO RING'
}

function Get-PGResumenEstado {
    param($Filas)
    $Filas = @($Filas)
    if (-not $Filas.Count) { return '-' }
    $falta = @($Filas | Where-Object { $_.Estado -eq 'OUTDATED' })
    if ($falta.Count) { return 'OUTDATED ' + ((@($falta | ForEach-Object { $_.KB }) | Sort-Object -Unique) -join ', ') }
    $otros = @($Filas | Where-Object { $_.Estado -ne 'OK' })
    if ($otros.Count) { return ((@($otros | ForEach-Object { $_.Estado }) | Sort-Object -Unique) -join ', ') }
    'OK'
}

# One row per server: which roles it has and what is missing in each component.
function Get-PGAnalisis {
    param($Inventario, $Evaluacion)
    foreach ($e in @($Inventario)) {
        if (-not $e.Build) {
            [pscustomobject]@{ Servidor = $e.Nombre; Roles = ''; Windows = 'NO ACCESS'; DotNet = ''; SQL = ''; Instalacion = ''; Prioridad = '-' }
            continue
        }
        $ev = @($Evaluacion | Where-Object { $_.Servidor -eq $e.Nombre })
        $roles = @(Get-PGRoles $e)
        $mejor = $ev | Sort-Object Puntaje -Descending | Select-Object -First 1
        [pscustomobject]@{
            Servidor    = $e.Nombre
            Roles       = if ($roles.Count) { $roles -join ', ' } else { 'No special role' }
            Windows     = Get-PGResumenEstado ($ev | Where-Object { $_.Componente -eq 'Windows' })
            DotNet      = Get-PGResumenEstado ($ev | Where-Object { $_.Componente -like '.NET *' })
            SQL         = Get-PGResumenEstado ($ev | Where-Object { $_.Componente -like 'SQL *' })
            Instalacion = if (Get-PGRolManual $e) { 'MANUAL' } else { 'Ring' }
            Prioridad   = if ($mejor -and $mejor.Puntaje) { $mejor.Prioridad } else { '-' }
        }
    }
}

function Show-PGAnalisis {
    param($Inventario, $Evaluacion, $Config)
    $a = @(Get-PGAnalisis $Inventario $Evaluacion)
    $a | Sort-Object Servidor | ConvertTo-PGVista | Format-Table Server, Roles, Windows, DotNet, SQL, Install, Priority -AutoSize -Wrap | Out-String -Width 220 | Write-Host

    $resumen = foreach ($rol in 'IIS', 'ASP.NET', 'SQL', 'Hyper-V', 'Cluster', 'DC', 'Exchange', 'SharePoint', 'AD FS', 'DNS', 'RRAS', 'iSCSI', 'OpenSSH', 'No special role') {
        $g = @($a | Where-Object { ($_.Roles -split ', ') -contains $rol })
        [pscustomobject]@{
            Role = $rol; Servers = $g.Count
            'Windows OUTDATED' = @($g | Where-Object { $_.Windows -like 'OUTDATED*' }).Count
            '.NET OUTDATED'    = @($g | Where-Object { $_.DotNet -like 'OUTDATED*' }).Count
            'SQL OUTDATED'     = @($g | Where-Object { $_.SQL -like 'OUTDATED*' }).Count
        }
    }
    $resumen | Format-Table -AutoSize | Out-String -Width 120 | Write-Host
    Write-Host 'IIS has no separate patch: its fix ships in the Windows cumulative update (Windows column).' -ForegroundColor Cyan
    Write-Host '.NET is only patched where it is installed. SQL is patched per instance, separately from Windows.' -ForegroundColor Cyan
    Write-Host 'DC, SQL and Hyper-V stay as MANUAL: with backup confirmation. SQL updates (CU/GDR) are installed from a local package (.exe) that PatchGuard downloads, and they restart the SQL services.' -ForegroundColor Cyan

    $ruta = Join-Path $script:Raiz ('Reports\Analysis_{0}_{1:yyyyMMdd_HHmm}.csv' -f $Config.Cliente, (Get-Date))
    $a | Sort-Object Servidor | Export-PGCsv $ruta
    Write-PGLog "Analysis by role: $ruta"
}

function New-PGPlan {
    param($Inventario, $Evaluacion, $Config, $Vigilancia)
    $equipos = @{}
    foreach ($e in @($Inventario)) { $equipos[$e.Nombre] = $e }

    $filas = foreach ($r in @($Evaluacion | Where-Object { $_.Estado -eq 'OUTDATED' })) {
        $e = $equipos[$r.Servidor]
        $rol = Get-PGRolManual $e
        $esSQL = $r.Componente -like 'SQL *'
        $cves = @($Vigilancia | Where-Object { $_.Servidor -eq $r.Servidor -and $_.Estado -eq 'OUTDATED' -and $_.Parche -eq $r.Componente })
        [pscustomobject]@{
            Aprobar    = ''
            Anillo     = if ($rol) { 'MANUAL' } else { Get-PGAnilloDe $Config $r.Servidor }
            Servidor   = $r.Servidor
            DNS        = $e.DNS
            Build      = $e.Build
            Rol        = (@(Get-PGRoles $e) -join ', ')
            Componente = $r.Componente
            Accion     = 'Install'
            Motivo     = if ($esSQL) { 'SQL instance' }
                         elseif ($r.Componente -eq 'Windows') { if ($e.IIS) { 'Windows cumulative update (includes IIS/HTTP.sys)' } else { 'Windows cumulative update' } }
                         elseif ($e.ASPNET) { '.NET with ASP.NET in use' } else { '.NET installed' }
            Instalado  = $r.Instalado
            Objetivo   = $r.Objetivo
            KB         = $r.KB
            Prioridad  = if (@($cves | Where-Object { $_.Prioridad -eq 'Maximum' }).Count) { 'Maximum' } elseif ($cves.Count -and $r.Prioridad -notin 'Critical') { 'Critical' } else { $r.Prioridad }
            CVEsVigilados = (@($cves | ForEach-Object { $_.CVE } | Sort-Object -Unique) -join ', ')
            Cluster    = [string]$e.ClusterNombre
        }
    }
    $filas = @($filas | Sort-Object Anillo, Servidor, Componente)
    if (-not $filas.Count) { Write-PGLog 'No components are OUTDATED: no plan is created'; return }
    $ruta = Join-Path $script:Raiz ('Plans\plan_{0}_{1:yyyyMMdd_HHmm}.csv' -f $Config.Cliente, (Get-Date))
    $filas | Export-PGCsv $ruta
    Write-PGLog "Plan created: $ruta"
    $ruta
}

# A target shaped like the installed version but ~10 times larger (e.g. 9047 -> 90774) is almost certainly a misread value.
function Test-PGObjetivoSospechoso {
    param([string]$Instalado, [string]$Objetivo)
    $i = ConvertTo-PGVersion $Instalado
    $o = ConvertTo-PGVersion $Objetivo
    if (-not $i -or -not $o) { return $false }
    $ci = @($i.Major, $i.Minor, $i.Build, $i.Revision)
    $co = @($o.Major, $o.Minor, $o.Build, $o.Revision)
    for ($k = 0; $k -lt 4; $k++) {
        if ($ci[$k] -lt 0 -or $co[$k] -lt 0) { return $false }
        if ($ci[$k] -ne $co[$k]) { return ($ci[$k] -ge 1000 -and $co[$k] -ge (10 * $ci[$k])) }
    }
    $false
}

# Your own checks for a server (checks.json). What is badly written is skipped with a warning.
function Get-PGPruebasPropias {
    param([string]$Servidor, [switch]$Callado)
    $ruta = Join-Path $script:Raiz 'checks.json'
    if (-not (Test-Path -LiteralPath $ruta)) { return }
    try { $j = Get-Content -LiteralPath $ruta -Raw -Encoding UTF8 | ConvertFrom-Json } catch { throw "checks.json is not valid JSON: $($_.Exception.Message)" }
    foreach ($c in @($j.Checks | Where-Object { $_ })) {
        $tipo = ([string]$c.Type).ToLower(); $valor = [string]$c.Value
        $mal = if (-not $c.Server) { 'Server is missing' } elseif (-not $valor) { 'Value is missing' }
            elseif ($tipo -notin 'url', 'port', 'service', 'file', 'script') { "Type '$($c.Type)' does not exist (url, port, service, file, script)" }
            elseif ($tipo -eq 'url' -and $valor -notmatch '^https?://[^/]+') { 'the url must start with http:// or https://' }
            elseif ($tipo -eq 'port' -and $valor -notmatch '^(.+:)?\d{1,5}$') { 'the port must be 8080 or server:8080' }
            elseif ($tipo -eq 'script' -and $valor -notmatch '^[A-Za-z]:\\.+\.ps1$') { 'the script must be a .ps1 with a local path of the server (C:\...)' }
        if ($mal) { if (-not $Callado) { Write-PGLog "checks.json: '$($c.Name)' skipped, $mal" 'WARN' }; continue }
        if ($Servidor -notlike [string]$c.Server) { continue }
        @{ Nombre = $(if ($c.Name) { [string]$c.Name } else { "$tipo $valor" }); Tipo = $tipo; Valor = $valor; Contiene = [string]$c.Contains }
    }
}

# What each job on the server needs to compare services and do the checks.
function Get-PGValidacionJob {
    param([string]$Servidor, $Config)
    $val = Get-PGValidacionConfig $Config
    @{ Ignorar = @($val.Ignorar); Criticos = @($val.Criticos); EsperaMin = $val.EsperaMin; Servicios = $val.Servicios; Salud = $val.Salud; Pruebas = @(if ($val.Salud) { Get-PGPruebasPropias $Servidor -Callado }) }
}

# What is compared after patching (config.json -> Instalacion.Validacion). All optional.
function Get-PGValidacionConfig {
    param($Config)
    $d = [ordered]@{
        Servicios = $true; Salud = $true; EsperaMin = 5
        # They stop by themselves or are paused by PatchGuard: not running is normal.
        Ignorar = @('sppsvc', 'gupdate*', 'edgeupdate*', 'GoogleUpdater*', 'MapsBroker', 'TrustedInstaller', 'wuauserv', 'UsoSvc', 'WaaSMedicSvc', 'BITS', 'DoSvc', 'clr_optimization*', 'RemoteRegistry', 'CDPSvc', 'tiledatamodelsvc', 'msiserver', 'InstallService')
        # Critical services per role: compared even if they are not automatic, and listed first.
        Criticos = @('NTDS', 'Netlogon', 'Kdc', 'DNS', 'DFSR', 'ADWS', 'DHCPServer', 'LanmanServer', 'W3SVC', 'WAS', 'MSSQLSERVER', 'MSSQL$*', 'SQLSERVERAGENT', 'SQLAgent$*', 'vmms', 'ClusSvc', 'adfssrv', 'MSExchange*', 'SPTimerV4', 'CertSvc', 'IAS', 'TermService', 'WinTarget', 'RemoteAccess')
    }
    $v = $null
    if ($Config -and $Config.PSObject.Properties['Instalacion'] -and $Config.Instalacion.PSObject.Properties['Validacion']) { $v = $Config.Instalacion.Validacion }
    if ($v) {
        if ($v.PSObject.Properties['Servicios'] -and $null -ne $v.Servicios) { $d.Servicios = [bool]$v.Servicios }
        if ($v.PSObject.Properties['Salud'] -and $null -ne $v.Salud) { $d.Salud = [bool]$v.Salud }
        if ($v.PSObject.Properties['EsperaMin'] -and $null -ne $v.EsperaMin) { $d.EsperaMin = [double]$v.EsperaMin }
        # The lists of config.json are added to the default ones.
        foreach ($k in 'Ignorar', 'Criticos') { if ($v.PSObject.Properties[$k]) { $d[$k] = @(@($d[$k]) + @($v.$k) | Where-Object { $_ } | Select-Object -Unique) } }
    }
    [pscustomobject]$d
}

# Automatic approval settings (config.json -> Instalacion.Auto). All optional.
function Get-PGAutoConfig {
    param($Config)
    $d = [ordered]@{ CantidadPiloto = 3; Pilotos = @(); Excluir = @(); AnilloSinRol = '2'; AnilloWeb = '3' }
    $a = $null
    if ($Config -and $Config.PSObject.Properties['Instalacion'] -and $Config.Instalacion.PSObject.Properties['Auto']) { $a = $Config.Instalacion.Auto }
    if ($a) {
        if ($a.PSObject.Properties['CantidadPiloto'] -and $null -ne $a.CantidadPiloto) { $d.CantidadPiloto = [int]$a.CantidadPiloto }
        foreach ($k in 'Pilotos', 'Excluir') { if ($a.PSObject.Properties[$k] -and $null -ne $a.$k) { $d[$k] = @($a.$k | Where-Object { $_ }) } }
        foreach ($k in 'AnilloSinRol', 'AnilloWeb') { if ($a.PSObject.Properties[$k] -and $a.$k) { $d[$k] = [string]$a.$k } }
    }
    [pscustomobject]$d
}

# Assigns rings and approves (Approve = YES) by rules, without editing the CSV by hand.
#  - MANUAL servers (DC, SQL, Hyper-V...) are not touched: they are approved when installed, with the backup confirmation.
#  - Rings already defined in config.json (Instalacion.Anillos) and values you already wrote in Approve are respected.
#  - Ring 1 (pilot): those in Auto.Pilotos; if none, the lowest risk ones (test/OLD names, then no role).
#  - No special role -> Auto.AnilloSinRol (2). IIS / ASP.NET -> Auto.AnilloWeb (3).
#  - Auto.Excluir: never assigned nor approved. A suspicious target is not approved either.
# Without -Aplicar it only shows what it would do.
function Set-PGAprobacionAuto {
    param([string]$Plan, $Config, [switch]$Aplicar, [switch]$SoloFilas)
    $filas = @(Import-PGCsv $Plan)
    if (-not $filas.Count) { throw 'The plan is empty.' }
    foreach ($f in $filas) { if (-not $f.PSObject.Properties['Nota']) { $f | Add-Member -NotePropertyName Nota -NotePropertyValue '' } }
    $auto = Get-PGAutoConfig $Config

    $servidores = foreach ($g in ($filas | Group-Object Servidor)) {
        $primera = $g.Group[0]
        [pscustomobject]@{
            Servidor = $g.Name; Anillo = [string]$primera.Anillo; Rol = [string]$primera.Rol
            N = @($g.Group | Where-Object { $_.Accion -eq 'Install' }).Count
            Prueba = ($g.Name -match '(?i)([-_](t\d+|old|dev|qa)$)|test|prueba')
        }
    }
    $excluidos = @($servidores | Where-Object { $auto.Excluir -contains $_.Servidor } | ForEach-Object { $_.Servidor })
    $libres = @($servidores | Where-Object { $_.Anillo -eq 'NO RING' -and $excluidos -notcontains $_.Servidor })

    if ($auto.Pilotos.Count) { $pilotos = @($libres | Where-Object { $auto.Pilotos -contains $_.Servidor } | ForEach-Object { $_.Servidor }) }
    else {
        # Lowest risk first: test/OLD names, then no role, then those with fewer patches. If there are not enough without a role, fills up with the rest.
        $pilotos = @($libres | Sort-Object @{ Expression = { -not $_.Prueba } }, @{ Expression = { [bool]$_.Rol } }, N, Servidor |
            Select-Object -First $auto.CantidadPiloto | ForEach-Object { $_.Servidor })
    }
    $anillo = @{}
    foreach ($s in $libres) {
        $roles = @($s.Rol -split ',\s*' | Where-Object { $_ })
        $anillo[$s.Servidor] = if ($pilotos -contains $s.Servidor) { '1' }
                               elseif ($roles -contains 'IIS' -or $roles -contains 'ASP.NET') { $auto.AnilloWeb }
                               else { $auto.AnilloSinRol }
    }

    $aprobadas = 0; $sospechosas = @()
    foreach ($f in $filas) {
        if ($f.Anillo -eq 'NO RING' -and $anillo.ContainsKey($f.Servidor)) { $f.Anillo = $anillo[$f.Servidor] }
        if ($excluidos -contains $f.Servidor) { if (-not $f.Nota) { $f.Nota = 'Excluded (Instalacion.Auto.Excluir)' }; continue }
        if ($f.Anillo -notmatch '^\d+$' -or $f.Accion -ne 'Install' -or $f.Aprobar.Trim()) { continue }
        if (Test-PGObjetivoSospechoso $f.Instalado $f.Objetivo) {
            $f.Nota = "Suspicious target ($($f.Objetivo) vs installed $($f.Instalado)): not approved. Please review it"
            $sospechosas += $f; continue
        }
        $f.Aprobar = 'YES'; $aprobadas++
    }
    # The window only wants the proposal, to show it before saving anything.
    if ($SoloFilas) { return $filas }

    # Resumen
    $res = foreach ($g in ($filas | Where-Object { $_.Anillo -match '^\d+$' } | Group-Object Anillo | Sort-Object { [int]$_.Name })) {
        [pscustomobject]@{
            Ring = $g.Name
            Servers = @($g.Group | Select-Object -ExpandProperty Servidor -Unique).Count
            'Approved rows' = @($g.Group | Where-Object { $_.Aprobar -match '^\s*[ys]' }).Count
            Machines = (@($g.Group | Select-Object -ExpandProperty Servidor -Unique | Sort-Object) -join ', ')
        }
    }
    Write-Host ''
    if ($res) { $res | Format-Table -AutoSize -Wrap | Out-String -Width 200 | Write-Host }
    $man = @($filas | Where-Object { $_.Anillo -eq 'MANUAL' } | Select-Object -ExpandProperty Servidor -Unique | Sort-Object)
    if ($man.Count) { Write-Host ("MANUAL ({0}): {1}`n  They are approved when installed with the BACKUP OK confirmation:`n  option 6 lets you pick several at once (numbers, ALL or a role such as SQL or DC) with a single confirmation." -f $man.Count, ($man -join ', ')) -ForegroundColor Cyan }
    if ($excluidos.Count) { Write-Host ("Excluded ({0}): {1}" -f $excluidos.Count, ($excluidos -join ', ')) -ForegroundColor Yellow }
    foreach ($x in ($sospechosas | Select-Object -ExpandProperty Servidor -Unique)) { Write-Host "NOT APPROVED $x : suspicious target (see the Note column)" -ForegroundColor Yellow }
    $sinAnillo = @($filas | Where-Object { $_.Anillo -eq 'NO RING' } | Select-Object -ExpandProperty Servidor -Unique)
    if ($sinAnillo.Count) { Write-Host ("No ring ({0}): {1}" -f $sinAnillo.Count, ($sinAnillo -join ', ')) -ForegroundColor Yellow }
    if ($aprobadas -gt 0) { Write-Host ("{0} rows would be approved." -f $aprobadas) -ForegroundColor Green }
    elseif ($man.Count -and -not $res) {
        Write-Host 'Nothing to approve automatically: all servers in the plan are MANUAL.' -ForegroundColor Yellow
        Write-Host '  Use option 6 (Install MANUAL servers): pick several at once and confirm once with BACKUP OK.' -ForegroundColor Yellow
    }
    else { Write-Host 'No new rows to approve (already approved, or MANUAL, excluded or suspicious).' -ForegroundColor Yellow }

    if ($Aplicar) {
        $resp = Join-Path (Split-Path $Plan -Parent) ('backup_' + (Split-Path $Plan -Leaf))
        if (-not (Test-Path $resp)) { Copy-Item $Plan $resp }
        $filas | Export-PGCsv $Plan
        Write-PGLog "Plan updated: $aprobadas rows approved. Backup of the original: $resp"
    }
    [pscustomobject]@{ Aprobadas = $aprobadas; Pilotos = $pilotos; Sospechosas = $sospechosas.Count }
}

# Rings of the plan with what is already approved in each one.
function Show-PGResumenAnillos {
    param([string]$Plan)
    $a = @(Get-PGAprobados $Plan)
    if (-not $a.Count) { Write-Host 'No approved rows. Use option 2 (approve automatically) or set Approve = YES in the CSV.' -ForegroundColor Yellow; return }
    $a | Group-Object Anillo | Sort-Object Name | ForEach-Object {
        [pscustomobject]@{ Ring = $_.Name; Servers = @($_.Group | Select-Object -ExpandProperty Servidor -Unique).Count; Rows = $_.Count
            Machines = (@($_.Group | Select-Object -ExpandProperty Servidor -Unique | Sort-Object) -join ', ') }
    } | Format-Table -AutoSize -Wrap | Out-String -Width 200 | Write-Host
}

# MANUAL servers of the plan with install rows (Windows / .NET), to pick them from a list.
# MANUAL servers with their roles and the number of patches to install (for the selection menu).
function Get-PGManualesInfo {
    param([string]$Plan)
    foreach ($g in (Import-PGCsv $Plan | Where-Object { $_.Anillo -eq 'MANUAL' -and $_.Accion -eq 'Install' } | Group-Object Servidor | Sort-Object Name)) {
        [pscustomobject]@{ Servidor = $g.Name; Rol = [string]$g.Group[0].Rol; N = $g.Count }
    }
}

# Servers of the plan with patches to install that are NOT in MANUAL (numbered ring, NO RING, DEFERRED): option 6 can still install them.
function Get-PGNoManualesInfo {
    param([string]$Plan)
    foreach ($g in (Import-PGCsv $Plan | Where-Object { $_.Anillo -ne 'MANUAL' -and $_.Accion -eq 'Install' -and $_.Aprobar -notmatch '^\s*n' } | Group-Object Servidor | Sort-Object Name)) {
        [pscustomobject]@{ Servidor = $g.Name; Rol = [string]$g.Group[0].Rol; N = $g.Count; Anillo = [string]$g.Group[0].Anillo }
    }
}

# Moves the rows of those servers to MANUAL (the original ring goes in Note as [Ring X]); backup of the plan first.
function Move-PGAManual {
    param([string]$Plan, [string[]]$Servidores)
    $filas = @(Import-PGCsv $Plan)
    foreach ($f in $filas) { if (-not $f.PSObject.Properties['Nota']) { $f | Add-Member -NotePropertyName Nota -NotePropertyValue '' } }
    $n = 0
    foreach ($f in $filas) {
        if ($Servidores -notcontains $f.Servidor -or $f.Anillo -eq 'MANUAL' -or $f.Accion -ne 'Install') { continue }
        $f.Nota = ("[Ring $($f.Anillo)] " + $f.Nota).Trim(); $f.Anillo = 'MANUAL'; $n++
    }
    if (-not $n) { return 0 }
    $resp = Join-Path (Split-Path $Plan -Parent) ('backup_' + (Split-Path $Plan -Leaf))
    if (-not (Test-Path $resp)) { Copy-Item $Plan $resp }
    $filas | Export-PGCsv $Plan
    Write-PGLog "Plan updated: $n rows moved to MANUAL for $($Servidores -join ', ')"
    $n
}

function Get-PGManuales {
    param([string]$Plan)
    @(Import-PGCsv $Plan | Where-Object { $_.Anillo -eq 'MANUAL' -and $_.Accion -eq 'Install' } | Select-Object -ExpandProperty Servidor -Unique | Sort-Object)
}

function Get-PGUltimoPlan {
    Get-ChildItem (Join-Path $script:Raiz 'Plans') -Filter 'plan_*.csv' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
}

function Get-PGAprobados {
    param([string]$Plan)
    @(Import-PGCsv $Plan | Where-Object { $_.Aprobar -match '^\s*[ys].{0,2}\s*$' -and $_.Accion -eq 'Install' })
}

#endregion

#region Steps --------------------------------------------------------------------

# Steps for a server: prerequisites, then Windows and finally .NET. One plan row can carry
# several KBs (e.g. "KB5137289, KB5137290"): they are taken as alternatives and the one the server offers is installed.
function Get-PGPasos {
    param($Filas)
    $Filas = @($Filas)
    $build = [string]$Filas[0].Build
    $pasos = @()
    $ruta = Join-Path $script:Raiz 'prerequisitos.json'
    if (Test-Path $ruta) {
        $pre = Get-Content $ruta -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in @($pre.$build | Where-Object { $_ })) {
            $pasos += [pscustomobject]@{ KBs = @([string]$p.KB); Etiqueta = [string]$p.KB; SiUBRMenorQue = $p.SiUBRMenorQue; ReiniciarAntesDeSeguir = [bool]$p.ReiniciarAntesDeSeguir }
        }
    }
    $orden = @($Filas | Where-Object { $_.Componente -eq 'Windows' }) + @($Filas | Where-Object { $_.Componente -ne 'Windows' -and $_.Componente -notlike 'SQL *' }) + @($Filas | Where-Object { $_.Componente -like 'SQL *' })
    foreach ($f in $orden) {
        $kbs = @(([string]$f.KB) -split '[,;\s]+' | Where-Object { $_ })
        if (-not $kbs.Count) { throw "$($f.Servidor) / $($f.Componente): the plan has no KB." }
        foreach ($kb in $kbs) {
            if ($kb -notmatch '^KB\d{6,8}$') { throw "$($f.Servidor) / $($f.Componente): '$kb' is not a valid KB. Fix the plan." }
        }
        $esSQL = $f.Componente -like 'SQL *'
        $repetido = @($pasos | Where-Object { @($_.KBs | Where-Object { $kbs -contains $_ }).Count })
        if ($repetido.Count) {
            # Two SQL instances that need the same package: ONE step (the installer patches them together).
            if ($esSQL -and $repetido[0].Familia -eq 'SQL') {
                $inst = ([string]$f.Componente) -replace '^SQL\s+\d{4}\s+', ''
                if ($repetido[0].Instancias -notcontains $inst) { $repetido[0].Instancias = @($repetido[0].Instancias) + $inst }
                $o = ConvertTo-PGVersion $f.Objetivo
                $oa = ConvertTo-PGVersion $repetido[0].SQLObjetivo
                if ($o -and (-not $oa -or $o -gt $oa)) { $repetido[0].SQLObjetivo = [string]$f.Objetivo }
            }
            continue
        }
        $familia = if ($f.Componente -eq 'Windows') { 'Windows' } elseif ($f.Componente -match '^\.NET') { 'DotNet' } elseif ($esSQL) { 'SQL' } else { $null }
        $ubrObj = $null
        if ($familia -eq 'Windows') { $o = ConvertTo-PGVersion $f.Objetivo; if ($o -and $o.Revision -ge 0) { $ubrObj = $o.Revision } }
        $inst = if ($esSQL) { @(([string]$f.Componente) -replace '^SQL\s+\d{4}\s+', '') } else { @() }
        $pasos += [pscustomobject]@{ KBs = $kbs; Etiqueta = ($kbs -join '/'); SiUBRMenorQue = $null; ReiniciarAntesDeSeguir = ($familia -eq 'Windows'); Familia = $familia; UBRObjetivo = $ubrObj
            Instancias = $inst; SQLObjetivo = $(if ($esSQL) { [string]$f.Objetivo } else { $null }) }
    }
    $pasos
}

#endregion

#region State -------------------------------------------------------------------

function Get-PGEstado {
    $ruta = Join-Path $script:Raiz 'Data\installation.csv'
    if (Test-Path $ruta) { @(Import-PGCsv $ruta) }
}

function Set-PGEstado {
    param($Registro, [string]$Estado, [string]$Detalle = '')
    $Registro.Estado = $Estado
    $Registro.Detalle = $Detalle
    $otros = @(Get-PGEstado | Where-Object { $_.Job -ne $Registro.Job })
    @($otros + $Registro) | Export-PGCsv (Join-Path $script:Raiz 'Data\installation.csv')
    $nivel = if ($Estado -in 'FAILED', 'ABORTED', 'DID NOT START', 'NOT REACHED', 'INTERRUPTED', 'NO RESULT', 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING', 'READY TO CONTINUE', 'FAILED REBOOT', 'SERVICES DOWN', 'SERVICES UNKNOWN') { 'WARN' } else { 'INFO' }
    Write-PGLog "$($Registro.Servidor): $Estado $Detalle" $nivel
    Send-PGEvento 'estado' @{ Servidor = [string]$Registro.Servidor; Estado = $Estado; Detalle = $Detalle }
}

function Get-PGRegistro {
    param([string]$Plan, [string]$Servidor)
    @(Get-PGEstado | Where-Object { $_.Plan -eq $Plan -and $_.Servidor -eq $Servidor } | Sort-Object Inicio) | Select-Object -Last 1
}

# Last record of a server in ANY plan: a new plan must not hide what the previous one left half done.
function Get-PGUltimoRegistro {
    param([string]$Servidor)
    @(Get-PGEstado | Where-Object { $_.Servidor -eq $Servidor } | Sort-Object Inicio, Job) | Select-Object -Last 1
}

# States that still need something (a reboot or a verification) before that server can be considered done.
$script:EstadosAbiertos = 'LAUNCHED', 'NO RESULT', 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING', 'INSTALLED', 'NOT REACHED', 'FAILED REBOOT', 'SERVICES DOWN', 'SERVICES UNKNOWN', 'ROLLBACK DONE'

# State of each server for the rack of the menus: the ones of the last plan and, the rest, what the last analysis said of them.
# It only reads local files (the plan, Data\installation.csv and Data\last_analysis.csv).
function Get-PGTablero {
    $vacio = [pscustomobject]@{ Plan = ''; Analisis = ''; Servidores = @() }
    try {
        $plan = Get-PGUltimoPlan
        $nombre = if ($plan) { Split-Path $plan -Leaf } else { '' }
        $porSrv = @{}
        foreach ($g in @(Get-PGEstado | Group-Object Servidor)) { $porSrv[$g.Name] = @($g.Group | Sort-Object Inicio, Job) }
        $lista = @(if ($plan) { Import-PGCsv $plan | Where-Object { $_.Accion -eq 'Install' } | Select-Object -ExpandProperty Servidor -Unique })
        # What an earlier plan left half done is also shown.
        $lista = @($lista) + @(Get-PGPorVerificar -Todos | ForEach-Object { $_.Servidor }) | Select-Object -Unique | Sort-Object
        $ana = @{}; $fecha = $null
        $rutaAna = Join-Path (Join-Path $script:Raiz 'Data') 'last_analysis.csv'
        if (Test-Path $rutaAna) { foreach ($a in @(Import-PGCsv $rutaAna)) { $ana[[string]$a.Servidor] = $a; $fecha = [datetime]$a.Fecha } }
        $lista = @(@($lista) + @($ana.Keys) | Where-Object { $_ } | Select-Object -Unique | Sort-Object)
        $enPlan = @{}; if ($plan) { foreach ($f in @(Import-PGCsv $plan | Where-Object { $_.Accion -eq 'Install' })) { $enPlan[[string]$f.Servidor] = $true } }
        $srv = foreach ($n in $lista) {
            $u = if ($porSrv.ContainsKey($n)) { $porSrv[$n][-1] }
            # A finished record of an earlier plan says nothing about the patches of this one.
            if ($u -and $u.Plan -ne $nombre -and $u.Estado -notin $script:EstadosAbiertos) { $u = $null }
            $e = if (-not $u) { 'PENDING' } else {
                switch -Regex ($u.Estado) {
                    '^VERIFIED$' { 'VERIFIED'; break }
                    '^ROLLED BACK$' { 'ROLLBACK'; break }
                    '^SERVICES' { 'SERVICES'; break }
                    'REBOOT' { 'REBOOT'; break }
                    '^(LAUNCHED|NO RESULT)$' { 'WORKING'; break }
                    '^(INSTALLED|ROLLBACK DONE)$' { 'VERIFY'; break }
                    '^READY TO CONTINUE$' { 'CONTINUE'; break }
                    '^(FAILED|ABORTED|DID NOT START|INTERRUPTED|NOT REACHED)$' { 'FAILED'; break }
                    default { 'PENDING' }
                }
            }
            # The analysis decides for servers without a record, and for finished ones if it is more recent (e.g. next month's patch came out).
            $a = $ana[$n]
            if ($a -and ((-not $u -and (-not $enPlan[$n] -or $a.Estado -notin 'NO ACCESS', 'REVIEW')) -or ($u -and $u.Estado -eq 'VERIFIED' -and $fecha -gt [datetime]$u.Inicio -and $a.Estado -in 'EXPOSED', 'OUTDATED', 'REBOOT'))) {
                $e = switch ($a.Estado) { 'UP TO DATE' { 'OK' } 'UNSUPPORTED' { 'NO PATCH' } 'REVIEW' { 'REVIEW' } 'NO ACCESS' { 'NO ACCESS' } 'REBOOT' { 'REBOOT' } default { 'PENDING' } }
            }
            [pscustomobject]@{ Nombre = $n; Estado = $e; Detalle = $(if ($u) { [string]$u.Detalle } elseif ($a) { [string]$a.Detalle } else { '' }) }
        }
        [pscustomobject]@{ Plan = $nombre; Analisis = $(if ($fecha) { $fecha.ToString('dd/MM HH:mm') } else { '' }); Servidores = @($srv) }
    }
    catch { $vacio }
}

# Records to verify: only the last one of each server. Without -Todos, only those of that plan.
function Get-PGPorVerificar {
    param([string]$Plan, [switch]$Todos)
    $nombre = if ($Plan) { Split-Path $Plan -Leaf } else { '' }
    foreach ($g in @(Get-PGEstado | Where-Object { $Todos -or $_.Plan -eq $nombre } | Group-Object Servidor)) {
        $u = $g.Group | Sort-Object Inicio, Job | Select-Object -Last 1
        if ($u.Estado -in $script:EstadosAbiertos) { $u }
    }
}

# Previous rings must be verified.
# Servers of the numbered rings whose last attempt did not work (they can be deferred so the next ring is not blocked).
function Get-PGFallidos {
    param([string]$Plan)
    $nombre = Split-Path $Plan -Leaf
    $vistos = @{}
    foreach ($f in Get-PGAprobados $Plan) {
        if ($f.Anillo -notmatch '^\d+$' -or $vistos.ContainsKey($f.Servidor)) { continue }
        $vistos[$f.Servidor] = $true
        $reg = Get-PGRegistro $nombre $f.Servidor
        if ($reg -and $reg.Estado -in 'FAILED', 'DID NOT START', 'ABORTED', 'INTERRUPTED', 'NOT REACHED', 'FAILED REBOOT', 'SERVICES DOWN', 'SERVICES UNKNOWN') {
            [pscustomobject]@{ Servidor = $f.Servidor; Anillo = $f.Anillo; Estado = $reg.Estado; Detalle = $reg.Detalle }
        }
    }
}

# Servers already moved out of their ring (ring DEFERRED), with the ring they came from.
function Get-PGDiferidos {
    param([string]$Plan)
    $nombre = Split-Path $Plan -Leaf
    foreach ($g in (Import-PGCsv $Plan | Where-Object { $_.Anillo -eq 'DEFERRED' -and $_.Accion -eq 'Install' } | Group-Object Servidor)) {
        $orig = if ("$($g.Group[0].Nota)" -match '\[Ring (\d+)\]') { $Matches[1] } else { '' }
        $reg = Get-PGRegistro $nombre $g.Name
        [pscustomobject]@{ Servidor = $g.Name; Anillo = $orig; Estado = $(if ($reg) { $reg.Estado } else { '' }); Detalle = $(if ($reg) { $reg.Detalle } else { '' }) }
    }
}

# Moves the rows of those servers to ring DEFERRED (they stay approved) or puts them back in their original ring.
# The original ring is kept in the Note column as "[Ring N]". The original plan is backed up once.
function Set-PGDiferido {
    param([string]$Plan, [string[]]$Servidores, [switch]$Restaurar)
    $filas = @(Import-PGCsv $Plan)
    foreach ($f in $filas) { if (-not $f.PSObject.Properties['Nota']) { $f | Add-Member -NotePropertyName Nota -NotePropertyValue '' } }
    $n = 0
    foreach ($f in $filas) {
        if ($Servidores -notcontains $f.Servidor) { continue }
        if (-not $Restaurar -and $f.Anillo -match '^\d+$') {
            $f.Nota = ("[Ring $($f.Anillo)] " + $f.Nota).Trim(); $f.Anillo = 'DEFERRED'; $n++
        }
        elseif ($Restaurar -and $f.Anillo -eq 'DEFERRED' -and "$($f.Nota)" -match '\[Ring (\d+)\]\s*') {
            $f.Anillo = $Matches[1]; $f.Nota = ("$($f.Nota)" -replace '\[Ring \d+\]\s*', '').Trim(); $n++
        }
    }
    if (-not $n) { Write-PGLog 'No rows were changed' 'WARN'; return 0 }
    $resp = Join-Path (Split-Path $Plan -Parent) ('backup_' + (Split-Path $Plan -Leaf))
    if (-not (Test-Path $resp)) { Copy-Item $Plan $resp }
    $filas | Export-PGCsv $Plan
    $que = if ($Restaurar) { 'returned to their ring' } else { 'deferred (ring DEFERRED)' }
    Write-PGLog "Plan updated: $n rows $que for $($Servidores -join ', ')"
    $n
}

function Get-PGBloqueoAnillo {
    param([string]$Plan, [int]$Anillo)
    $nombre = Split-Path $Plan -Leaf
    foreach ($f in Get-PGAprobados $Plan) {
        $n = 0
        if ([int]::TryParse($f.Anillo, [ref]$n) -and $n -lt $Anillo) {
            $reg = Get-PGRegistro $nombre $f.Servidor
            if (-not $reg -or $reg.Estado -ne 'VERIFIED') { "$($f.Servidor) (ring $n)" }
        }
    }
}

#endregion

# Alert box: servers that must be rebooted before installing any other patch.
# Servers whose last record says a reboot is needed before anything else is installed.
function Get-PGReinicioPendiente {
    param([string]$Plan, [switch]$Todos)
    if (-not $Plan -and -not $Todos) { return }
    @(Get-PGPorVerificar -Plan $Plan -Todos:$Todos | Where-Object { $_.Estado -in 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING', 'FAILED REBOOT' })
}

function Show-PGAlertaReinicio {
    param([string]$Plan, [switch]$Todos)
    $r = @(Get-PGReinicioPendiente $Plan -Todos:$Todos)
    if (-not $r.Count) { return }
    $linea = '=' * 78
    Write-Host ''
    Write-Host $linea -ForegroundColor Red
    Write-Host ' REBOOT REQUIRED: do not install another patch on these servers until they are rebooted' -ForegroundColor Red
    Write-Host ' (installing on top of a pending one can fail on reboot, e.g. 0x800f0840)' -ForegroundColor Red
    Write-Host $linea -ForegroundColor Red
    foreach ($x in $r) {
        $motivo = switch ($x.Estado) { 'PRE-REBOOT' { 'More patches remain to be installed after the reboot' } 'FAILED REBOOT' { 'One patch failed, but an earlier one is installed and waits for the reboot' } default { 'Reboot when finished' } }
        Write-Host (' {0,-14} {1}' -f $x.Servidor, $motivo) -ForegroundColor Yellow
        Write-Host ('                {0}' -f $x.Detalle) -ForegroundColor Gray
    }
    Write-Host ' Reboot them in your window: option T reboots them NOW or at the date and time you choose.' -ForegroundColor Cyan
    Write-Host ' After rebooting: option 7 (Verify). If patches are missing, install the ring again.' -ForegroundColor Cyan
    Write-Host $linea -ForegroundColor Red
    Write-Host ''
}

#region Scheduled reboots --------------------------------------------------------
# A reboot is never launched by PatchGuard by itself: it is only a task that YOU create for a date and time you choose.
# It uses a one-time task on the server (SYSTEM) that runs Reboot-Local.ps1: if nothing is being installed at that moment it calls
# shutdown.exe with a 2-minute warning (shutdown /a cancels it); if something is, it does not reboot and says why in reboot.log.

$script:TareaReinicio = 'PatchGuard_Reboot'

# Accepts "yyyy-MM-dd HH:mm", "dd/MM/yyyy HH:mm" or just "HH:mm" (today; if it already passed, tomorrow).
function Convert-PGFechaHora {
    param([string]$Texto, [datetime]$Ahora = (Get-Date))
    $t = $Texto.Trim()
    $ci = [Globalization.CultureInfo]::InvariantCulture
    $d = [datetime]::MinValue
    if ([datetime]::TryParseExact($t, [string[]]@('yyyy-MM-dd HH:mm', 'dd/MM/yyyy HH:mm', 'yyyy-MM-dd H:mm', 'd/M/yyyy H:mm'), $ci, 'None', [ref]$d)) { return $d }
    if ([datetime]::TryParseExact($t, [string[]]@('HH:mm', 'H:mm'), $ci, 'None', [ref]$d)) {
        $r = $Ahora.Date.Add($d.TimeOfDay)
        if ($r -le $Ahora.AddMinutes(2)) { $r = $r.AddDays(1) }
        return $r
    }
    $null
}

function Get-PGXmlReinicio {
    param([datetime]$Cuando, [int]$EsperaMin = 0, [int]$AvisoSeg = 120, [switch]$Ahora)
    # NOW: a start date already past, so it only runs when it is ordered (schtasks /Run); the end date makes Windows delete it later.
    $ini = if ($Ahora) { '2020-01-01T00:00:00' } else { $Cuando.ToString('yyyy-MM-ddTHH:mm:00') }
    $fin = $Cuando.AddHours($(if ($Ahora) { 24 } else { 1 })).ToString('yyyy-MM-ddTHH:mm:00')
    $args2 = "-NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\PatchGuard\_reboot\Reboot-Local.ps1 -EsperaMin $EsperaMin -AvisoSeg $AvisoSeg"
@"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>PatchGuard: reboot after patching (created by hand, one time)</Description></RegistrationInfo>
  <Triggers><TimeTrigger><StartBoundary>$ini</StartBoundary><EndBoundary>$fin</EndBoundary><Enabled>true</Enabled></TimeTrigger></Triggers>
  <Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries><StopIfGoingOnBatteries>false</StopIfGoingOnBatteries><StartWhenAvailable>false</StartWhenAvailable><ExecutionTimeLimit>PT$($EsperaMin + 15)M</ExecutionTimeLimit><DeleteExpiredTaskAfter>P1D</DeleteExpiredTaskAfter><Enabled>true</Enabled></Settings>
  <Actions Context="Author"><Exec><Command>powershell.exe</Command><Arguments>$args2</Arguments></Exec></Actions>
</Task>
"@
}

function Get-PGReinicios {
    $ruta = Join-Path (Join-Path $script:Raiz 'Data') 'reboots.csv'
    if (Test-Path $ruta) { @(Import-PGCsv $ruta) }
}

# Creates (or replaces) the reboot task on one server and checks that it really exists. Returns Ok and Detail.
function New-PGTareaReinicio {
    param([string]$Servidor, [string]$DNS, [datetime]$Cuando = (Get-Date), [string]$Plan = '', [int]$EsperaMin = 0, [switch]$Ahora)
    if (-not (Test-PGDNSValido $DNS)) { return [pscustomobject]@{ Ok = $false; Detalle = "Invalid DNS name: '$DNS'" } }
    if (-not $Ahora -and $Cuando -le (Get-Date).AddMinutes(1)) { return [pscustomobject]@{ Ok = $false; Detalle = 'The date and time must be in the future' } }
    $act = Get-PGTrabajoActivo $DNS
    if ($act) { return [pscustomobject]@{ Ok = $false; Detalle = "Something is being installed on it right now ($($act.Mensaje)). Schedule the reboot when it finishes" } }
    try {
        Protect-PGCarpeta (Get-PGRutaRemota $DNS)
        $dr = Join-Path (Get-PGRutaRemota $DNS) '_reboot'
        Protect-PGCarpeta $dr
        foreach ($x in 'Reboot-Local.ps1', 'Health-Local.ps1') { Copy-Item (Join-Path $script:Raiz $x) $dr -Force -ErrorAction Stop }
    }
    catch { return [pscustomobject]@{ Ok = $false; Tarea = $true; Detalle = "Could not copy Reboot-Local.ps1: $($_.Exception.Message)" } }
    $xml = Join-Path ([IO.Path]::GetTempPath()) ('pg_reboot_{0}.xml' -f [guid]::NewGuid().ToString('N'))
    try {
        Set-Content -LiteralPath $xml -Value (Get-PGXmlReinicio $Cuando $EsperaMin $(if ($Ahora) { $script:AvisoAhoraSeg } else { 120 }) -Ahora:$Ahora) -Encoding Unicode
        $c = Invoke-PGSchtasks '/Create', '/S', $DNS, '/TN', $script:TareaReinicio, '/XML', $xml, '/F'
        if ($c.Codigo -ne 0) { return [pscustomobject]@{ Ok = $false; Tarea = $true; Detalle = "schtasks /Create: $($c.Salida)" } }
        $q = Invoke-PGSchtasks '/Query', '/S', $DNS, '/TN', $script:TareaReinicio, '/FO', 'LIST'
        if ($q.Codigo -ne 0) { return [pscustomobject]@{ Ok = $false; Tarea = $true; Detalle = "The task was created but could not be read back: $($q.Salida)" } }
        if ($Ahora) {
            $x = Invoke-PGSchtasks '/Run', '/S', $DNS, '/TN', $script:TareaReinicio
            if ($x.Codigo -ne 0) { return [pscustomobject]@{ Ok = $false; Tarea = $true; Detalle = "schtasks /Run: $($x.Salida)" } }
        }
    }
    finally { Remove-Item -LiteralPath $xml -Force -ErrorAction SilentlyContinue }
    $otros = @(Get-PGReinicios | Where-Object { $_.Servidor -ne $Servidor })
    if ($Ahora) {
        # It takes the place of the reboot that was scheduled for that server, if there was one.
        if (Test-Path (Join-Path (Join-Path $script:Raiz 'Data') 'reboots.csv')) { $otros | Export-PGCsv (Join-Path (Join-Path $script:Raiz 'Data') 'reboots.csv') }
        return [pscustomobject]@{ Ok = $true; Detalle = "Reboot ordered: it checks what works, warns the users and reboots $script:AvisoAhoraSeg seconds later (shutdown /a on the server cancels it)" }
    }
    @($otros + [pscustomobject]@{ Servidor = $Servidor; DNS = $DNS; Fecha = $Cuando.ToString('yyyy-MM-dd HH:mm'); Creado = (Get-Date -Format s); Plan = $(if ($Plan) { Split-Path $Plan -Leaf } else { '' }) }) |
        Export-PGCsv (Join-Path (Join-Path $script:Raiz 'Data') 'reboots.csv')
    [pscustomobject]@{ Ok = $true; Detalle = "Reboot scheduled for $($Cuando.ToString('yyyy-MM-dd HH:mm')) (server local time)" }
}

function Remove-PGTareaReinicio {
    param([string]$Servidor, [string]$DNS)
    if (-not (Test-PGDNSValido $DNS)) { return [pscustomobject]@{ Ok = $false; Detalle = "Invalid DNS name: '$DNS'" } }
    $c = Invoke-PGSchtasks '/Delete', '/S', $DNS, '/TN', $script:TareaReinicio, '/F'
    $ya = $c.Codigo -ne 0 -and $c.Salida -match 'cannot find|no se puede encontrar|does not exist'
    if ($c.Codigo -ne 0 -and -not $ya) { return [pscustomobject]@{ Ok = $false; Detalle = "schtasks /Delete: $($c.Salida)" } }
    @(Get-PGReinicios | Where-Object { $_.Servidor -ne $Servidor }) | Export-PGCsv (Join-Path (Join-Path $script:Raiz 'Data') 'reboots.csv')
    [pscustomobject]@{ Ok = $true; Detalle = $(if ($ya) { 'There was no task on the server (record removed)' } else { 'Scheduled reboot cancelled' }) }
}

# Takes a reboot task that has already been done out of the list.
function Remove-PGReinicioPasado {
    param([string]$Servidor)
    $r = @(Get-PGReinicios)
    $quedan = @($r | Where-Object { $_.Servidor -ne $Servidor -or [datetime]$_.Fecha -gt (Get-Date) })
    if ($quedan.Count -ne $r.Count) { $quedan | Export-PGCsv (Join-Path (Join-Path $script:Raiz 'Data') 'reboots.csv') }
}

#endregion

#region Reboot now -----------------------------------------------------------------
# Option T with NOW: you choose the servers and confirm. The ordinary ones go together; DC, SQL, Exchange and cluster nodes, one at a
# time and only when the previous one is back; Hyper-V hosts after all of them (their VMs stop); and this machine, the last one.

$script:AvisoAhoraSeg = 30

# True if that server is the machine where PatchGuard is running.
function Test-PGEsEstaMaquina {
    param([string]$Servidor, [string]$DNS)
    $yo = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [Environment]::MachineName }
    foreach ($x in $Servidor, $DNS) {
        if (-not $x) { continue }
        if ($x -match '^\d{1,3}(\.\d{1,3}){3}$') {
            if ($x -like '127.*') { return $true }
            try { if (@([Net.Dns]::GetHostAddresses([Net.Dns]::GetHostName()) | ForEach-Object { $_.ToString() }) -contains $x) { return $true } } catch { }
        }
        elseif ($x.Split('.')[0] -ieq $yo -or $x -ieq 'localhost') { return $true }
    }
    $false
}

# Name of the Hyper-V host of this machine, if it is a virtual machine; empty if it is not (or it cannot be known).
function Get-PGHostFisico {
    try { ([string](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Virtual Machine\Guest\Parameters' -ErrorAction Stop).PhysicalHostName).Split('.')[0] } catch { '' }
}

# True if Windows says that this machine has a reboot pending (whoever installed the patch).
function Test-PGReinicioLocal {
    try { (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') } catch { $false }
}

# Order of the reboots. Equipos: live inventory of the chosen servers. Roles: name -> roles known before (plan or last inventory).
# Grupo: ALL (together), ONE (one at a time), HOST (Hyper-V, after the rest), SELF (this machine, last) or OUT (left out, with the reason).
function Get-PGOrdenReinicio {
    param($Equipos, [hashtable]$Roles = @{}, [string]$HostFisico = '')
    $clusters = @{}
    $lista = foreach ($e in @($Equipos)) {
        $rol = @(@(Get-PGRoles $e) + @(([string]$Roles[[string]$e.Nombre]) -split ',\s*') | Where-Object { $_ } | Select-Object -Unique)
        $criticos = @($rol | Where-Object { $_ -in 'DC', 'SQL', 'Hyper-V', 'Cluster', 'Exchange', 'Veeam' })
        $yo = Test-PGEsEstaMaquina $e.Nombre $e.DNS
        $g = if ($yo) { 'SELF' } elseif ($rol -contains 'Hyper-V') { 'HOST' } elseif ($criticos.Count) { 'ONE' } else { 'ALL' }
        $m = ''
        if (-not $e.Build) { $g = 'OUT'; $m = "no access: $($e.Error)" }
        elseif (-not $yo -and $HostFisico -and $rol -contains 'Hyper-V' -and ([string]$e.Nombre) -ieq $HostFisico) { $g = 'OUT'; $m = 'this machine is a VM on that host: rebooting it now would cut PatchGuard halfway. Schedule it with a date (option T)' }
        else { $act = Get-PGTrabajoActivo $e.DNS $e.UltimoArranque; if ($act) { $g = 'OUT'; $m = "something is being installed on it ($($act.Mensaje))" } }
        [pscustomobject]@{ Servidor = [string]$e.Nombre; DNS = [string]$e.DNS; Roles = $rol; Criticos = $criticos; Cluster = [string]$e.ClusterNombre; Arranque = $e.UltimoArranque; Grupo = $g; Motivo = $m }
    }
    $orden = @{ ALL = 0; ONE = 1; HOST = 2; SELF = 3; OUT = 4 }
    foreach ($x in @($lista | Sort-Object @{ Expression = { $orden[$_.Grupo] } }, @{ Expression = { $_.Roles -contains 'DC' } }, Servidor)) {
        if ($x.Grupo -ne 'OUT' -and $x.Roles -contains 'Cluster') {
            $c = if ($x.Cluster) { $x.Cluster } else { '(unnamed)' }
            if ($clusters.ContainsKey($c)) { $x.Grupo = 'OUT'; $x.Motivo = "another node of the same cluster ($c) reboots now: $($clusters[$c]). Verify it first and repeat with this one" }
            else { $clusters[$c] = $x.Servidor }
        }
        $x
    }
}

# Asks a server how it is: port 445, boot time, services it needs to be useful again, and the last line of reboot.log.
# It runs in its own thread: a server that is going down can leave the question without an answer for a long time.
$script:SondaReinicio = {
    param([string]$DNS, [string[]]$Servicios, [string]$RutaLog)
    $r = @{ SMB = $false; Arranque = $null; Faltan = @(); Log = '' }
    $c = New-Object Net.Sockets.TcpClient
    try { $a = $c.BeginConnect($DNS, 445, $null, $null); $r.SMB = $a.AsyncWaitHandle.WaitOne(2000, $false) -and $c.Connected } catch { } finally { $c.Close() }
    if (-not $r.SMB) { return $r }
    try { $r.Log = [string](Get-Content -LiteralPath $RutaLog -Tail 1 -ErrorAction Stop) } catch { }
    try {
        $os = Get-WmiObject Win32_OperatingSystem -ComputerName $DNS -ErrorAction Stop
        $r.Arranque = $os.ConvertToDateTime($os.LastBootUpTime)
        foreach ($s in $Servicios) { if (@(Get-WmiObject Win32_Service -ComputerName $DNS -Filter "Name='$s' AND State<>'Running'" -ErrorAction Stop).Count) { $r.Faltan += $s } }
    }
    catch { }
    $r
}

function Get-PGLogReinicio {
    param([string]$DNS)
    try { [string](Get-Content -LiteralPath (Join-Path (Join-Path (Get-PGRutaRemota $DNS) '_reboot') 'reboot.log') -Tail 1 -ErrorAction Stop) } catch { '' }
}

# Orders the reboot of one server right now. The task does it (with its "is something being installed" check); if the task cannot be
# created (an antivirus/XDR can block it) and you accepted it, shutdown.exe asks for it directly.
function Send-PGReinicio {
    param($Servidor, [scriptblock]$PreguntarDirecto)
    $Servidor | Add-Member -NotePropertyName LogAntes -NotePropertyValue (Get-PGLogReinicio $Servidor.DNS) -Force
    $o = New-PGTareaReinicio -Servidor $Servidor.Servidor -DNS $Servidor.DNS -Ahora
    if (-not $o.Ok -and $o.Tarea) {
        Write-PGLog "$($Servidor.Servidor): the reboot task could not be used. $($o.Detalle)" 'WARN'
        if ($PreguntarDirecto -and (& $PreguntarDirecto)) { $o = Invoke-PGShutdown $Servidor.DNS (Test-PGEsEstaMaquina $Servidor.Servidor $Servidor.DNS) }
    }
    Write-PGLog "$($Servidor.Servidor): $($o.Detalle)" $(if ($o.Ok) { 'INFO' } else { 'WARN' })
    [bool]$o.Ok
}

function Invoke-PGShutdown {
    param([string]$DNS, [bool]$Local)
    if (-not (Test-PGDNSValido $DNS)) { return [pscustomobject]@{ Ok = $false; Detalle = "Invalid DNS name: '$DNS'" } }
    if ($global:PGDemo) { return (Invoke-PGDemoReinicio $DNS) }
    $a = @('/r', '/t', "$script:AvisoAhoraSeg", '/c', 'PatchGuard: reboot after patching', '/d', 'p:2:17')
    if (-not $Local) { $a = @('/m', "\\$DNS") + $a }
    $ErrorActionPreference = 'Continue'
    $s = (& shutdown.exe @a 2>&1 | Out-String).Trim()
    $c = $LASTEXITCODE
    # 1190 / 1115: a shutdown was already in progress.
    if ($c -in 0, 1190, 1115) { [pscustomobject]@{ Ok = $true; Detalle = 'Reboot ordered directly (shutdown)' } }
    else { [pscustomobject]@{ Ok = $false; Detalle = "shutdown returned $c. $s" } }
}

# Waits until those servers have rebooted and answer again, showing what is missing. Returns the ones that did not make it.
function Wait-PGRegreso {
    param($Servidores, [double]$LimiteMin = 45, [double]$CadaSeg = 5)
    $ini = Get-Date
    $trab = @(foreach ($s in @($Servidores)) {
        $sv = @(); if ($s.Roles -contains 'DC') { $sv += 'NTDS', 'Netlogon' }; if ($s.Roles -contains 'Cluster') { $sv += 'ClusSvc' }; if ($s.Roles -contains 'Hyper-V') { $sv += 'vmms' }
        [pscustomobject]@{ S = $s; Servicios = $sv; Fase = 'shutting down'; Bajo = $false; Vistas = 0; Listo = $false; Mal = ''; PS = $null; H = $null; Desde = [datetime]::MinValue }
    })
    $soltar = $false
    try {
        while (-not $soltar) {
            $abiertos = @($trab | Where-Object { -not $_.Listo -and -not $_.Mal })
            if (-not $abiertos.Count) { break }
            if (((Get-Date) - $ini).TotalMinutes -ge $LimiteMin) { foreach ($t in $abiertos) { $t.Mal = "did not come back in $LimiteMin min ($($t.Fase))" }; break }
            foreach ($t in $abiertos) {
                if (-not $t.PS) {
                    if (((Get-Date) - $t.Desde).TotalSeconds -lt $CadaSeg) { continue }
                    $log = ''; try { $log = Join-Path (Join-Path (Get-PGRutaRemota $t.S.DNS) '_reboot') 'reboot.log' } catch { }
                    $t.PS = [powershell]::Create().AddScript($script:SondaReinicio.ToString()).AddParameter('DNS', $t.S.DNS).AddParameter('Servicios', $t.Servicios).AddParameter('RutaLog', $log)
                    $t.Desde = Get-Date; $t.H = $t.PS.BeginInvoke(); continue
                }
                if (-not $t.H.IsCompleted) {
                    # Without an answer for a minute: it is dropped (without waiting for it) and asked again.
                    if (((Get-Date) - $t.Desde).TotalSeconds -gt 60) { try { [void]$t.PS.BeginStop($null, $null) } catch { }; $t.PS = $null; $t.H = $null }
                    continue
                }
                $r = $null; try { $r = @($t.PS.EndInvoke($t.H))[-1] } catch { }
                $t.PS.Dispose(); $t.PS = $null; $t.H = $null
                if (-not $r) { continue }
                if (-not $r.SMB) { if (-not $t.Bajo) { $t.Bajo = $true; Write-PGAvance -Fin; Write-PGLog "$($t.S.Servidor): it went down, waiting for it to come back" }; $t.Vistas = 0; $t.Fase = 'restarting'; continue }
                if (-not $t.Bajo -and $r.Log -and $r.Log -ne $t.S.LogAntes -and $r.Log -match 'NOT REBOOTED: (.+)$') { $t.Mal = "not rebooted: $($Matches[1])"; continue }
                if (-not $t.Bajo -and $r.Log -and $r.Log -ne $t.S.LogAntes -and $r.Log -match 'shutdown returned (\d+)' -and $Matches[1] -notin '0', '1190', '1115') { $t.Mal = "Windows refused the reboot (shutdown returned $($Matches[1]))"; continue }
                $nuevo = if ($r.Arranque -and $t.S.Arranque) { ([datetime]$r.Arranque - [datetime]$t.S.Arranque).TotalSeconds -gt 60 } else { $t.Bajo }
                if (-not $nuevo) { continue }
                $t.Bajo = $true
                if ($r.Faltan.Count) { $t.Fase = "starting $($r.Faltan -join ', ')"; $t.Vistas = 0; continue }
                # Two answers in a row: Windows can restart again while it finishes configuring the patch.
                $t.Fase = 'starting'; $t.Vistas++
                if ($t.Vistas -ge 2) { $t.Listo = $true; Write-PGAvance -Fin; Write-PGLog "$($t.S.Servidor): rebooted and back$(if ($r.Arranque) { " (boot of $(([datetime]$r.Arranque).ToString('HH:mm')))" } else { ' (its boot time could not be read)' })" }
            }
            $ya = @($trab | Where-Object { $_.Listo }).Count
            $falta = @($trab | Where-Object { -not $_.Listo -and -not $_.Mal } | ForEach-Object { "$($_.S.Servidor) ($($_.Fase))" })
            if ($falta.Count) { Write-PGAvance ('   Back {0} {1} of {2}  {3}  Q = stop waiting  |  {4}' -f (Get-PGBarraDescarga (100 * $ya / $trab.Count)), $ya, $trab.Count, (Format-PGReloj ((Get-Date) - $ini)), ($falta -join ', ')) }
            if ($global:PGSink) { $soltar = Test-PGParar; foreach ($t in $trab) { Send-PGEvento 'servidor' @{ Servidor = [string]$t.S.Servidor; Estado = $(if ($t.Listo) { 'BACK' } elseif ($t.Mal) { 'NOT BACK' } else { 'REBOOTING' }); Pct = $null; Mensaje = $(if ($t.Listo) { 'Back' } elseif ($t.Mal) { $t.Mal } else { $t.Fase.Substring(0, 1).ToUpper() + $t.Fase.Substring(1) }); Inicio = $ini } } }
            else { try { while ([Console]::KeyAvailable) { if ([Console]::ReadKey($true).Key -eq 'Q') { $soltar = $true } } } catch { } }
            Start-Sleep -Milliseconds 500
        }
    }
    finally { Write-PGAvance -Fin; foreach ($t in $trab) { if ($t.PS) { try { [void]$t.PS.BeginStop($null, $null) } catch { } } } }
    foreach ($t in $trab) {
        if ($t.Listo) { continue }
        if (-not $t.Mal) { $t.Mal = "you stopped waiting ($($t.Fase))" }
        Write-PGLog "$($t.S.Servidor): $($t.Mal)" 'WARN'
        [pscustomobject]@{ Servidor = $t.S.Servidor; Motivo = $t.Mal }
    }
}

# Reboots the list of Get-PGOrdenReinicio, in order (this machine is not included: Start-PatchGuard sends it at the end).
# Continuar: called with the servers that did not come back, if there are more to reboot; $false stops everything there.
function Invoke-PGReinicioAhora {
    param($Orden, $Config, [scriptblock]$Continuar, [scriptblock]$PreguntarDirecto)
    $lim = 45; if ($Config.Instalacion.PSObject.Properties['EsperaRegresoMin'] -and [double]$Config.Instalacion.EsperaRegresoMin -gt 0) { $lim = [double]$Config.Instalacion.EsperaRegresoMin }
    $tandas = @(); $todos = @($Orden | Where-Object { $_.Grupo -eq 'ALL' })
    if ($todos.Count) { $tandas += , $todos }
    foreach ($x in @($Orden | Where-Object { $_.Grupo -in 'ONE', 'HOST' })) { $tandas += , @($x) }
    $hayYo = @($Orden | Where-Object { $_.Grupo -eq 'SELF' }).Count
    $mal = @(); $bien = @(); $parado = $false
    for ($i = 0; $i -lt $tandas.Count; $i++) {
        $t = @($tandas[$i])
        Write-PGLog "[$($i + 1)/$($tandas.Count)] Rebooting now: $(@($t | ForEach-Object { $_.Servidor }) -join ', ')"
        $malos = @(); $enviados = @()
        foreach ($s in $t) { if (Send-PGReinicio $s $PreguntarDirecto) { $enviados += $s } else { $malos += [pscustomobject]@{ Servidor = $s.Servidor; Motivo = 'the reboot could not be ordered' } } }
        if ($enviados.Count) { $malos += @(Wait-PGRegreso $enviados $lim) }
        $bien += @($t | Where-Object { @($malos | ForEach-Object { $_.Servidor }) -notcontains $_.Servidor } | ForEach-Object { $_.Servidor })
        $mal += $malos
        if ($malos.Count -and ($i -lt $tandas.Count - 1 -or $hayYo) -and -not (& $Continuar $malos)) { $parado = $true; break }
    }
    [pscustomobject]@{ Bien = $bien; Mal = $mal; Parado = $parado }
}

#endregion

#region Remote access ------------------------------------------------------------

# Names come from the plan and from Data\installation.csv (they can be edited by hand): they are validated before building \\server\C$\... paths
# A server name can also be an IP address (standalone mode): dots are allowed, but not '..' and it must start with a letter or digit.
function Test-PGNombreServidor { param([string]$Nombre) ($Nombre -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$') -and ($Nombre -notmatch '\.\.') }
function Test-PGDNSValido { param([string]$DNS) ($DNS -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,252}$') -and ($DNS -notmatch '\.\.') }
function Test-PGJobValido { param([string]$Job) ($Job -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,62}_\d{14}$') -and ($Job -notmatch '\.\.') }

function Get-PGRutaRemota {
    param([string]$DNS, [string]$Job)
    if (-not (Test-PGDNSValido $DNS)) { throw "Invalid DNS name: '$DNS'" }
    $base = "\\$DNS\C`$\ProgramData\PatchGuard"
    if ($global:PGDemo) { $base = Join-Path (Join-Path $global:PGDemo $DNS) 'PatchGuard' }
    if ($Job) {
        if (-not (Test-PGJobValido $Job)) { throw "Invalid job name: '$Job'" }
        Join-Path $base $Job
    }
    else { $base }
}

# Who owns a file or folder of the server: only SYSTEM, Administrators, TrustedInstaller or a domain/enterprise admin group are trusted.
# Any user can create folders in C:\ProgramData, so what was already there is not trusted just because it is there.
function Test-PGPropietario {
    param([string]$Ruta)
    $sid = (Get-Acl -LiteralPath $Ruta -ErrorAction Stop).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($sid -in 'S-1-5-18', 'S-1-5-32-544' -or $sid -like 'S-1-5-80-*' -or $sid -match '^S-1-5-21-.*-(500|512|519)$') { return $true }
    # The account that runs PatchGuard is also trusted (it is an administrator of the server).
    $sid -eq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
}

# Empties a folder of packages of whatever was not put there by an administrator.
function Clear-PGAjenos {
    param([string]$Ruta, [string]$Servidor)
    foreach ($x in @(Get-ChildItem -LiteralPath $Ruta -Force -ErrorAction SilentlyContinue)) {
        $ok = $false; try { $ok = (-not ($x.Attributes -band [IO.FileAttributes]::ReparsePoint)) -and (Test-PGPropietario $x.FullName) } catch { }
        if (-not $ok) { Write-PGLog "${Servidor}: $($x.Name) was not created by an administrator; deleted and copied again" 'WARN'; Remove-Item -LiteralPath $x.FullName -Recurse -Force -ErrorAction Stop }
    }
}

# SYSTEM and Administrators only: what is here runs as SYSTEM.
function Protect-PGCarpeta {
    param([string]$Ruta)
    if (Test-Path -LiteralPath $Ruta) {
        if ((Get-Item -LiteralPath $Ruta -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "$Ruta is a link (reparse point). Check it before continuing." }
        if (-not (Test-PGPropietario $Ruta)) { throw "$Ruta was created by a user who is not an administrator. Check what it contains and delete it before continuing." }
    }
    else { New-Item $Ruta -ItemType Directory -Force -ErrorAction Stop | Out-Null }
    $admins = New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetOwner($admins)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $quien = New-Object Security.Principal.SecurityIdentifier $sid
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($quien, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    Set-Acl -LiteralPath $Ruta -AclObject $acl -ErrorAction Stop
}

function Invoke-PGSchtasks {
    param([string[]]$Argumentos)
    # Demo (Start-PatchGuard.ps1 -Demo): invented servers, no order ever leaves this machine.
    if ($global:PGDemo) { return (Invoke-PGDemoTarea $Argumentos) }
    $ErrorActionPreference = 'Continue'
    $salida = & schtasks.exe @Argumentos 2>&1
    [pscustomobject]@{ Codigo = $LASTEXITCODE; Salida = (Format-PGSalidaTareas $salida) }
}

# Only what schtasks says. Windows PowerShell wraps its error output with the position in the script, which hid the real
# error, and the warning about /ST always comes out because the hour is in the past on purpose.
function Format-PGSalidaTareas {
    param($Salida)
    $l = @($Salida | ForEach-Object { if ($_ -is [Management.Automation.ErrorRecord]) { [string]$_.Exception.Message } else { [string]$_ } } | ForEach-Object { $_ -split '\r?\n' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $sin = @($l | Where-Object { $_ -notmatch '/ST\b' })
    if ($sin.Count) { $sin -join ' ' } else { $l -join ' ' }
}

# With the firewall closed for remote tasks, Windows falls back (after a long wait) to an old way that lists tasks but
# cannot create them as SYSTEM, and it blames the account. In that way the task folders do not exist.
function Test-PGTareasBloqueadas {
    param([string]$DNS)
    if ($global:PGDemo) { $s = Read-PGDemo $DNS; return [bool]($s -and $s.PSObject.Properties['Firewall'] -and $s.Firewall) }
    try { $s = New-Object -ComObject Schedule.Service; $s.Connect($DNS) } catch { return $false }
    try { $null = $s.GetFolder('\Microsoft'); $false } catch { $_.Exception.GetBaseException().HResult -ne -2147024891 }
}

# This machine's address, as the server sees it.
function Get-PGDireccionPropia {
    param([string]$DNS)
    $c = New-Object Net.Sockets.TcpClient
    try { $x = $c.BeginConnect($DNS, 445, $null, $null); if (-not $x.AsyncWaitHandle.WaitOne(5000, $false) -or -not $c.Connected) { throw "port 445 of $DNS does not answer" }; $c.EndConnect($x); $ip = $c.Client.LocalEndPoint.Address; if ($ip.IsIPv4MappedToIPv6) { $ip = $ip.MapToIPv4() }; $ip.IPAddressToString -replace '%.*$' }
    finally { $c.Close() }
}

function Invoke-PGSc {
    param([string[]]$Argumentos)
    $ErrorActionPreference = 'Continue'
    $s = & sc.exe @Argumentos 2>&1
    [pscustomobject]@{ Codigo = $LASTEXITCODE; Salida = (@($s | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) -join ' ') }
}

# Servers whose firewall PatchGuard opened, to be able to leave them as they were.
function Set-PGFirewallLista {
    param([string]$Servidor, [string]$DNS, [switch]$Quitar)
    $lista = Join-Path (Join-Path $script:Raiz 'Data') 'firewall.csv'
    $q = @(@(if (Test-Path -LiteralPath $lista) { Import-Csv -LiteralPath $lista }) | Where-Object { $_.Server -ne $Servidor })
    if (-not $Quitar) { $q += [pscustomobject]@{ Server = $Servidor; DNS = $DNS; Date = (Get-Date -Format s) } }
    if ($q.Count) { $q | Export-Csv -LiteralPath $lista -NoTypeInformation -Encoding UTF8 } else { Remove-Item -LiteralPath $lista -Force -ErrorAction SilentlyContinue }
}

# Opens (or closes again) the firewall of a server for remote scheduled tasks, only for this machine. With the firewall closed
# there is no task, WMI or WinRM: it goes through SMB, with a temporary service that runs Firewall-Local.ps1 once and is deleted.
function Set-PGFirewallTareas {
    param([string]$Servidor, [string]$DNS, [switch]$Cerrar)
    if ($global:PGDemo) { Set-PGDemoFirewall $DNS (-not $Cerrar); Set-PGFirewallLista $Servidor $DNS -Quitar:$Cerrar; return [pscustomobject]@{ Ok = $true; Detalle = $(if ($Cerrar) { 'the rules are as they were' } else { 'open only for this machine' }) } }
    $base = Get-PGRutaRemota $DNS; Protect-PGCarpeta $base
    $dir = Join-Path $base '_firewall'; Protect-PGCarpeta $dir
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Firewall-Local.ps1') $dir -Force -ErrorAction Stop
    $res = Join-Path $dir 'result.json'; Remove-Item -LiteralPath $res -Force -ErrorAction SilentlyContinue
    $que = if ($Cerrar) { '-Cerrar' } else { "-Desde $(Get-PGDireccionPropia $DNS)" }
    $sv = "PatchGuard_FW_$(Get-Date -Format 'yyyyMMddHHmmss')"
    # cmd ends at once and the script goes on by itself: that is why "start" always answers with an error. What counts is result.json.
    $bin = "C:\Windows\System32\cmd.exe /c start /b powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\ProgramData\PatchGuard\_firewall\Firewall-Local.ps1 $que"
    $c = Invoke-PGSc "\\$DNS", 'create', $sv, 'binPath=', $bin, 'start=', 'demand'
    if ($c.Codigo -ne 0) { throw "the temporary service could not be created: $($c.Salida). An antivirus or XDR can block it; then enable the rules 'Remote Scheduled Tasks Management' on the server by hand" }
    $r = $null
    try {
        [void](Invoke-PGSc "\\$DNS", 'start', $sv)
        $t0 = Get-Date
        while (((Get-Date) - $t0).TotalSeconds -lt 90) {
            if (Test-Path -LiteralPath $res) { try { $r = Get-Content -LiteralPath $res -Raw -Encoding UTF8 | ConvertFrom-Json; break } catch { } }
            Write-PGAvance ('   {0}: changing its firewall  {1}' -f $Servidor, (Format-PGReloj ((Get-Date) - $t0)))
            Start-Sleep -Seconds 1
        }
    }
    finally { Write-PGAvance -Fin; [void](Invoke-PGSc "\\$DNS", 'delete', $sv) }
    if (-not $r) { throw 'the server did not answer in 90 s: an antivirus or XDR may have stopped it. The firewall may not have changed' }
    if (-not $r.Ok) { throw [string]$r.Detalle }
    Set-PGFirewallLista $Servidor $DNS -Quitar:$Cerrar
    if (-not $Cerrar) { Start-Sleep -Seconds 2; if (Test-PGTareasBloqueadas $DNS) { throw 'the Windows rules are open, but it is still blocked: check the firewall of the antivirus, the one of the network, or a group policy' } }
    [pscustomobject]@{ Ok = $true; Detalle = [string]$r.Detalle }
}
function Get-PGFirewallAbiertos { $l = Join-Path (Join-Path $script:Raiz 'Data') 'firewall.csv'; if (Test-Path -LiteralPath $l) { Import-Csv -LiteralPath $l } }

#region Port 445 closed ---------------------------------------------------------------------

# This machine's addresses towards a server, without needing any open port: Windows only chooses the network card, nothing is sent.
function Get-PGDireccionesPropias {
    param([string]$DNS)
    $r = foreach ($ip in @([Net.Dns]::GetHostAddresses($DNS))) {
        $s = New-Object Net.Sockets.Socket ($ip.AddressFamily, [Net.Sockets.SocketType]::Dgram, [Net.Sockets.ProtocolType]::Udp)
        try { $s.Connect((New-Object Net.IPEndPoint ($ip, 9))); $s.LocalEndPoint.Address.IPAddressToString -replace '%.*$' } catch { } finally { $s.Close() }
    }
    $r = @($r | Where-Object { $_ -match '^[0-9A-Fa-f:.]+$' } | Select-Object -Unique)
    if (-not $r.Count) { throw "this machine has no address towards $DNS" }
    $r
}

# It runs ON the server. Its own rule, with its own name: it does not touch the ones of Windows and it is deleted by name.
$script:Regla445 = @'
$ErrorActionPreference = 'Stop'
$ip = @('__IP__' -split ',')
if (Get-NetFirewallRule -Name 'PatchGuard_445' -ErrorAction SilentlyContinue) { Set-NetFirewallRule -Name 'PatchGuard_445' -Enabled True -RemoteAddress $ip }
else { New-NetFirewallRule -Name 'PatchGuard_445' -DisplayName 'PatchGuard: port 445, only from the machine that patches' -Direction Inbound -Protocol TCP -LocalPort 445 -RemoteAddress $ip -Action Allow | Out-Null }
[string](Get-Service -Name LanmanServer).Status
'@
$script:Via445 = @{
    WinRM = { param($DNS, $Texto) Invoke-Command -ComputerName $DNS -ScriptBlock ([scriptblock]::Create($Texto)) -SessionOption (New-PSSessionOption -OpenTimeout 20000 -OperationTimeout 60000) -ErrorAction Stop | Select-Object -Last 1 | ForEach-Object { "$_" } }
    WMI   = { param($DNS, $Texto)
        $c = 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Texto))
        $o = Invoke-WmiMethod -Class Win32_Process -Name Create -ArgumentList $c -ComputerName $DNS -ErrorAction Stop
        if ($o.ReturnValue -ne 0) { throw "Windows did not start the process (code $($o.ReturnValue))" }; 'sent' }
}

# Opens port 445 of a server, only for this machine, through WinRM or WMI. Then the scheduled tasks, if they are closed too.
function Open-PGAcceso {
    param([string]$Servidor, [string]$DNS)
    if (-not (Test-PGDNSValido $DNS)) { throw "Invalid DNS name: '$DNS'" }
    if ($global:PGDemo) { Set-PGDemoAcceso $DNS; Set-PGFirewallLista $Servidor $DNS; return [pscustomobject]@{ Ok = $true; Detalle = 'port 445 open only for this machine, through WinRM' } }
    $texto = $script:Regla445.Replace('__IP__', (@(Get-PGDireccionesPropias $DNS) -join ',')); $por = ''; $mal = @()
    # If the rule was no use, it is not left there.
    $quitar = { param($Via) try { [void](Invoke-PGConReloj -Script $script:Via445[$Via] -Argumentos @($DNS, "Remove-NetFirewallRule -Name 'PatchGuard_445'") -Descripcion "${Servidor}: removing the rule again" -LimiteSeg 60) } catch { } }
    foreach ($v in @(@('WinRM', 5985), @('WMI', 135))) {
        if (-not (Test-PGPuerto $DNS $v[1] 3000)) { continue }
        try {
            $o = Invoke-PGConReloj -Script $script:Via445[$v[0]] -Argumentos @($DNS, $texto) -Descripcion "${Servidor}: opening port 445 through $($v[0])" -LimiteSeg 90
            if ("$o" -eq 'Stopped') { & $quitar $v[0]; throw 'the "Server" service (LanmanServer) of Windows is stopped on it: without it there is no port 445' }
            $t0 = Get-Date; while (((Get-Date) - $t0).TotalSeconds -lt 30) { if (Test-PGPuerto $DNS 445 2000) { $por = $v[0]; break }; Write-PGAvance ('   {0}: waiting for port 445  {1}' -f $Servidor, (Format-PGReloj ((Get-Date) - $t0))); Start-Sleep -Seconds 1 }
            Write-PGAvance -Fin
            if ($por) { Set-PGFirewallLista $Servidor $DNS; break }
            & $quitar $v[0]
            $mal += "$($v[0]): the Windows rule was tried, but port 445 is still closed (firewall of the network or of the antivirus)"
        }
        catch { if (Test-PGParar) { throw }; $mal += "$($v[0]): $($_.Exception.Message)" }
    }
    if (-not $por) { throw "port 445 could not be opened. $(if ($mal.Count) { $mal -join '. ' } else { 'Neither WinRM nor WMI answers' }). Use 'Open by policy' if it is in the domain" }
    if (Test-PGTareasBloqueadas $DNS) { try { [void](Set-PGFirewallTareas $Servidor $DNS) } catch { throw "port 445 is open, but the scheduled tasks are not: $($_.Exception.Message)" } }
    [pscustomobject]@{ Ok = $true; Detalle = "port 445 open only for this machine, through $por" }
}

# The group policy: for the servers that answer nothing. They pick it up by themselves, so no port is needed.
$script:NombreGpo = 'PatchGuard access'
$script:CrearGpo = {
    param($Nombre, $Id, [string[]]$Ips, [string[]]$Equipos)
    $ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
    if (-not (Get-Module -ListAvailable -Name GroupPolicy)) {
        if (-not (Get-Command Install-WindowsFeature -ErrorAction SilentlyContinue)) { throw 'the Group Policy tools (GPMC) are missing on this machine' }
        if (-not (Install-WindowsFeature -Name GPMC).Success) { throw 'Windows could not install the Group Policy tools (GPMC)' }
    }
    Import-Module GroupPolicy; Import-Module NetSecurity
    $d = [DirectoryServices.ActiveDirectory.Domain]::GetComputerDomain(); $dom = $d.Name; $dc = $d.PdcRoleOwner.Name
    # First who gets it: if a name is not there, nothing has been touched yet.
    $van = @(foreach ($e in $Equipos) {
        $b = New-Object DirectoryServices.DirectorySearcher ($d.GetDirectoryEntry(), "(&(objectCategory=computer)(sAMAccountName=$e`$))"); $r = $b.FindOne()
        if ($r) { $dn = [string]$r.Properties['distinguishedname'][0]; do { $dn = $dn -replace '^(?:\\.|[^,\\])+,', '' } while ($dn -like 'CN=*'); [pscustomobject]@{ Nombre = $e; En = $dn } }
    })
    if (-not $van.Count) { throw "none of them is a computer of the domain $dom" }
    $g = $null; $nueva = $false
    if ($Id) { $g = Get-GPO -Guid $Id -Domain $dom -Server $dc -ErrorAction SilentlyContinue }
    if (-not $g) {
        if (Get-GPO -Name $Nombre -Domain $dom -Server $dc -ErrorAction SilentlyContinue) { throw "there is already a group policy called '$Nombre' that this PatchGuard did not create: rename it or delete it" }
        $g = New-GPO -Name $Nombre -Domain $dom -Server $dc -Comment 'Created by PatchGuard. Opens port 445 and remote scheduled tasks, only from the machine that patches.'; $nueva = $true
    }
    try {
        # Before linking it: nobody applies it except the chosen servers.
        $todos = ((New-Object Security.Principal.SecurityIdentifier 'S-1-5-11').Translate([Security.Principal.NTAccount]).Value -split '\\')[-1]
        [void](Set-GPPermission -Guid $g.Id -Domain $dom -Server $dc -TargetName $todos -TargetType Group -PermissionLevel GpoRead -Replace -Confirm:$false)
        if ([string](Get-GPPermission -Guid $g.Id -Domain $dom -Server $dc -TargetName $todos -TargetType Group).Permission -ne 'GpoRead') { throw 'the policy could not be limited to the chosen servers: it was not linked' }
        $s = Open-NetGPO -PolicyStore "$dom\$($g.DisplayName)" -DomainController $dc
        $re = @(@{ N = 'PatchGuard_445'; D = 'PatchGuard: port 445'; P = @{ LocalPort = '445' } }, @{ N = 'PatchGuard_RPC'; D = 'PatchGuard: RPC endpoint mapper'; P = @{ LocalPort = 'RPCEPMap' } }, @{ N = 'PatchGuard_Tasks'; D = 'PatchGuard: scheduled tasks'; P = @{ LocalPort = 'RPC'; Program = '%SystemRoot%\system32\svchost.exe'; Service = 'Schedule' } })
        foreach ($x in $re) { if (-not $nueva) { Remove-NetFirewallRule -Name $x.N -GPOSession $s -ErrorAction SilentlyContinue }; $p = $x.P; [void](New-NetFirewallRule -GPOSession $s -Name $x.N -DisplayName $x.D -Direction Inbound -Protocol TCP -RemoteAddress $Ips -Action Allow @p) }
        Save-NetGPO -GPOSession $s
        foreach ($v in $van) { [void](Set-GPPermission -Guid $g.Id -Domain $dom -Server $dc -TargetName $v.Nombre -TargetType Computer -PermissionLevel GpoApply -Confirm:$false) }
        # Linked where each server is, not to the whole domain. The ones in the "Computers" container only admit the root.
        foreach ($o in @($van | Select-Object -ExpandProperty En -Unique)) { if (-not @((Get-GPInheritance -Target $o -Domain $dom -Server $dc).GpoLinks | Where-Object { [string]$_.GpoId -eq [string]$g.Id }).Count) { [void](New-GPLink -Guid $g.Id -Target $o -LinkEnabled Yes -Domain $dom -Server $dc) } }
    }
    catch { $e = $_; if ($nueva) { try { Remove-GPO -Guid $g.Id -Domain $dom -Server $dc -Confirm:$false } catch { } }; throw $e }
    @{ Id = [string]$g.Id; Dominio = $dom; Van = @($van | ForEach-Object { $_.Nombre }) }
}
$script:QuitarGpo = {
    param($Id, $Dominio)
    $ErrorActionPreference = 'Stop'; Import-Module GroupPolicy
    $dc = [DirectoryServices.ActiveDirectory.Domain]::GetComputerDomain().PdcRoleOwner.Name
    # It may have been deleted by hand.
    if (@(Get-GPO -All -Domain $Dominio -Server $dc | Where-Object { [string]$_.Id -eq $Id }).Count) { Remove-GPO -Guid $Id -Domain $Dominio -Server $dc -Confirm:$false }
    @{ Ok = $true }
}

# Servers that will open port 445 by themselves (a policy) or because you run the command on them: they are looked at every minute.
# Via: Policy, or Rule (the rule PatchGuard_445, which Close firewall has to be able to delete).
function Get-PGEspera { $f = Join-Path (Join-Path $script:Raiz 'Data') 'waiting.csv'; if (Test-Path -LiteralPath $f) { Import-Csv -LiteralPath $f } }
function Set-PGEspera {
    param([object[]]$Agregar = @(), [string]$Via = 'Policy', [string[]]$Quitar = @(), [switch]$QuitarPoliticas)
    $f = Join-Path (Join-Path $script:Raiz 'Data') 'waiting.csv'; $nuevos = @($Agregar | ForEach-Object { [string]$_.Servidor })
    $q = @(Get-PGEspera | Where-Object { $_ -and $Quitar -notcontains $_.Server -and $nuevos -notcontains $_.Server -and -not ($QuitarPoliticas -and $_.Via -eq 'Policy') })
    $q += @($Agregar | ForEach-Object { [pscustomobject]@{ Server = [string]$_.Servidor; DNS = [string]$_.DNS; Via = $Via; Date = (Get-Date -Format s) } })
    if ($q.Count) { $q | Export-Csv -LiteralPath $f -NoTypeInformation -Encoding UTF8 } else { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
}
# Looks at all of them at once (3 seconds at most) and takes out of the list the ones that are open.
function Test-PGEspera {
    $q = @(Get-PGEspera | Where-Object { $_ }); if (-not $q.Count) { return }
    if ($global:PGDemo) { $si = @($q | Where-Object { Test-PGDemoPuerto $_.DNS 445 }) }
    else {
        $p = @(foreach ($x in $q) { $c = New-Object Net.Sockets.TcpClient; try { [pscustomobject]@{ X = $x; C = $c; H = $c.BeginConnect([string]$x.DNS, 445, $null, $null) } } catch { $c.Close() } })
        $t0 = Get-Date; while (((Get-Date) - $t0).TotalSeconds -lt 3 -and @($p | Where-Object { -not $_.H.IsCompleted }).Count) { Start-Sleep -Milliseconds 100 }
        $si = @($p | Where-Object { $_.C.Connected } | ForEach-Object { $_.X }); foreach ($x in $p) { $x.C.Close() }
    }
    foreach ($x in @($si | Where-Object { $_.Via -eq 'Rule' })) { Set-PGFirewallLista $x.Server $x.DNS }
    if ($si.Count) { Set-PGEspera -Quitar @($si | ForEach-Object { $_.Server }) }
    [pscustomobject]@{ Abiertos = @($si | ForEach-Object { [string]$_.Server }); Quedan = ($q.Count - $si.Count) }
}

# What has to be run on the server to open it right now. With the policy already created it is enough to ask for it.
function Get-PGComandoAbrir {
    param([object[]]$Destinos)
    $g = Get-PGGpo; if ($g -and -not @($Destinos | Where-Object { $g.Servidores -notcontains $_.Servidor }).Count) { return [pscustomobject]@{ Via = 'Policy'; Texto = 'gpupdate /target:computer /force' } }
    $ips = if ($global:PGDemo) { @('10.0.0.10') } else { @($Destinos | ForEach-Object { try { Get-PGDireccionesPropias $_.DNS } catch { } } | Select-Object -Unique) }
    if (-not $ips.Count) { throw 'the address of this machine could not be read' }
    [pscustomobject]@{ Via = 'Rule'; Texto = "powershell -NoProfile -Command `"New-NetFirewallRule -Name PatchGuard_445 -DisplayName 'PatchGuard: port 445, only from the machine that patches' -Direction Inbound -Protocol TCP -LocalPort 445 -RemoteAddress $($ips -join ',') -Action Allow`"" }
}

# Through the Hyper-V host: PowerShell Direct goes into the virtual machine without using its network, so its firewall does not matter.
$script:PorHyperV = {
    param([string[]]$Nombres, [pscredential]$Cred, [string]$Texto)
    $ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
    Import-Module Hyper-V
    $kvp = @{}
    foreach ($k in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_KvpExchangeComponent -ErrorAction SilentlyContinue)) {
        foreach ($i in @($k.GuestIntrinsicExchangeItems)) { $x = [xml]$i; if (($x.INSTANCE.PROPERTY | Where-Object { $_.NAME -eq 'Name' }).VALUE -eq 'FullyQualifiedDomainName') { $kvp[[string]$k.SystemName] = ([string]($x.INSTANCE.PROPERTY | Where-Object { $_.NAME -eq 'Data' }).VALUE).Split('.')[0] } }
    }
    $vms = @(Get-VM)
    foreach ($n in $Nombres) {
        # The name that Windows has inside; the one of the virtual machine only if Windows does not say it.
        $v = @($vms | Where-Object { $kvp[[string]$_.Id] -eq $n }); if (-not $v.Count) { $v = @($vms | Where-Object { $_.Name -eq $n -and -not $kvp[[string]$_.Id] }) }
        if ($v.Count -ne 1) { continue }
        if ([string]$v[0].State -ne 'Running') { [pscustomobject]@{ Servidor = $n; Ok = $false; Detalle = "the virtual machine is not running ($($v[0].State))" }; continue }
        try { $o = Invoke-Command -VMId $v[0].Id -Credential $Cred -ScriptBlock ([scriptblock]::Create($Texto)) -ErrorAction Stop | Select-Object -Last 1; [pscustomobject]@{ Servidor = $n; Ok = ("$o" -ne 'Stopped'); Detalle = $(if ("$o" -eq 'Stopped') { 'the "Server" service (LanmanServer) of Windows is stopped on it' } else { 'opened' }) } }
        catch { [pscustomobject]@{ Servidor = $n; Ok = $false; Detalle = $_.Exception.Message } }
    }
}
$script:PorHost = { param($DNS, $Texto, $Nombres, $Cred, $Regla) Invoke-Command -ComputerName $DNS -ScriptBlock ([scriptblock]::Create($Texto)) -ArgumentList @($Nombres, $Cred, $Regla) -SessionOption (New-PSSessionOption -OpenTimeout 20000 -OperationTimeout 180000) -ErrorAction Stop }

# Hosts: Nombre, DNS, Local. The credential is only used here: it is not saved or written in any log.
function Open-PGPorHyperV {
    param([object[]]$Destinos, [object[]]$Hosts, [pscredential]$Cred)
    $faltan = New-Object Collections.ArrayList; foreach ($x in $Destinos) { [void]$faltan.Add($x) }; $mal = @{}; $hm = @()
    if ($global:PGDemo) { foreach ($x in $Destinos) { Set-PGDemoAcceso $x.DNS; Set-PGFirewallLista $x.Servidor $x.DNS; Write-PGLog "$($x.Servidor): port 445 open only for this machine, through HV01 (demo)"; [pscustomobject]@{ Servidor = $x.Servidor; Ok = $true; Detalle = 'through HV01' } }; return }
    $regla = $script:Regla445.Replace('__IP__', (@($Destinos | ForEach-Object { try { Get-PGDireccionesPropias $_.DNS } catch { } } | Select-Object -Unique) -join ','))
    if ($regla -match "@\(''") { throw 'the address of this machine could not be read' }
    foreach ($h in $Hosts) {
        if (-not $faltan.Count -or (Test-PGParar)) { break }
        $n = [string[]]@($faltan | ForEach-Object { $_.Servidor })
        try {
            if (-not $h.Local -and -not (Test-PGPuerto $h.DNS 5985 3000)) { throw 'it does not answer WinRM (port 5985)' }
            $r = @(if ($h.Local) { & $script:PorHyperV $n $Cred $regla } else { Invoke-PGConReloj -Script $script:PorHost -Argumentos @($h.DNS, $script:PorHyperV.ToString(), $n, $Cred, $regla) -Descripcion "Looking for them in the host $($h.Nombre)" -LimiteSeg 300 -Todo })
        }
        catch { if (Test-PGParar) { throw }; $hm += "$($h.Nombre): $($_.Exception.Message)"; Write-PGLog "Host $($h.Nombre): $($_.Exception.Message)" 'WARN'; continue }
        foreach ($o in @($r | Where-Object { $_ -and $_.Servidor })) {
            $x = @($faltan | Where-Object { $_.Servidor -eq $o.Servidor })[0]; if (-not $x) { continue }
            if (-not $o.Ok) { $mal[[string]$x.Servidor] = "in the host $($h.Nombre): $($o.Detalle)"; continue }
            $ya = $false; $t0 = Get-Date; while (((Get-Date) - $t0).TotalSeconds -lt 30) { if (Test-PGPuerto $x.DNS 445 2000) { $ya = $true; break }; Write-PGAvance ('   {0}: waiting for port 445  {1}' -f $x.Servidor, (Format-PGReloj ((Get-Date) - $t0))); Start-Sleep -Seconds 1 }
            Write-PGAvance -Fin; $faltan.Remove($x)
            # The rule is there in any case. If 445 opens later, it is noted down then.
            if (-not $ya) { Set-PGEspera -Agregar @($x) -Via 'Rule'; $mal[[string]$x.Servidor] = 'the rule was created in it, but port 445 is still closed: another firewall blocks it'; continue }
            Set-PGFirewallLista $x.Servidor $x.DNS; Set-PGEspera -Quitar @($x.Servidor); $d = "port 445 open only for this machine, through the host $($h.Nombre)"
            if (Test-PGTareasBloqueadas $x.DNS) { try { [void](Set-PGFirewallTareas $x.Servidor $x.DNS) } catch { $mal[[string]$x.Servidor] = "$d, but not the scheduled tasks: $($_.Exception.Message)"; continue } }
            Write-PGLog "$($x.Servidor): $d"; $mal.Remove([string]$x.Servidor); [pscustomobject]@{ Servidor = $x.Servidor; Ok = $true; Detalle = $d }
        }
    }
    foreach ($x in $Destinos) {
        $m = if ($mal.ContainsKey([string]$x.Servidor)) { $mal[[string]$x.Servidor] } elseif ($faltan.Contains($x)) { "it was not found in $(@($Hosts | ForEach-Object { $_.Nombre }) -join ', ')$(if ($hm.Count) { ". $($hm -join '. ')" })" } else { continue }
        Write-PGLog "$($x.Servidor): $m" 'WARN'; [pscustomobject]@{ Servidor = $x.Servidor; Ok = $false; Detalle = $m }
    }
}

function Get-PGGpo { $f = Join-Path (Join-Path $script:Raiz 'Data') 'gpo.json'; if (Test-Path -LiteralPath $f) { try { Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json } catch { } } }

# Creates the policy, or adds servers to the one that PatchGuard already had. $Destinos: Servidor, DNS.
function New-PGGpo {
    param([object[]]$Destinos)
    $a = Get-PGGpo; $ya = @(if ($a) { $a.Servidores })
    $ips = @(@(if ($a) { $a.Desde }) + @($Destinos | ForEach-Object { try { Get-PGDireccionesPropias $_.DNS } catch { } }) | Where-Object { $_ } | Select-Object -Unique)
    if ($global:PGDemo) { foreach ($x in $Destinos) { Set-PGDemoAcceso $x.DNS -Politica }; $r = @{ Id = 'demo'; Dominio = 'client.local'; Van = @($Destinos | ForEach-Object { $_.Servidor }) } }
    else {
        if (-not $ips.Count) { throw 'the address of this machine could not be read' }
        $r = Invoke-PGConReloj -Script $script:CrearGpo -Argumentos @($script:NombreGpo, $(if ($a) { $a.Id } else { '' }), [string[]]$ips, [string[]]@($Destinos | ForEach-Object { $_.Servidor })) -Descripcion 'Creating the group policy' -LimiteSeg 600
        if (-not $r -or -not $r.Id) { throw 'the group policy was not confirmed' }
    }
    [pscustomobject]@{ Id = $r.Id; Nombre = $script:NombreGpo; Dominio = $r.Dominio; Desde = $ips; Fecha = (Get-Date -Format s); Servidores = @($ya + @($r.Van) | Select-Object -Unique) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path (Join-Path $script:Raiz 'Data') 'gpo.json') -Encoding UTF8
    Set-PGEspera -Agregar @($Destinos | Where-Object { $r.Van -contains $_.Servidor }) -Via 'Policy'
    [pscustomobject]@{ Ok = $true; Van = @($r.Van); No = @($Destinos | ForEach-Object { $_.Servidor } | Where-Object { $r.Van -notcontains $_ }) }
}
function Remove-PGGpo {
    $a = Get-PGGpo; if (-not $a) { return }
    if (-not $global:PGDemo) { [void](Invoke-PGConReloj -Script $script:QuitarGpo -Argumentos @([string]$a.Id, [string]$a.Dominio) -Descripcion 'Deleting the group policy' -LimiteSeg 300) }
    Remove-Item -LiteralPath (Join-Path (Join-Path $script:Raiz 'Data') 'gpo.json') -Force
    Set-PGEspera -QuitarPoliticas
    [pscustomobject]@{ Ok = $true; Detalle = "the group policy '$($a.Nombre)' was deleted: the servers drop it by themselves in up to two hours" }
}

#endregion

# Frees space on C: of a server: only the Windows Update download cache, which Windows downloads again if it needs it.
function Clear-PGEspacio {
    param([string]$Servidor, [string]$DNS)
    if ($global:PGDemo) { return (Clear-PGDemoEspacio $DNS) }
    if (-not (Test-PGDNSValido $DNS)) { throw "Invalid DNS name: '$DNS'" }
    if (Get-PGTrabajoActivo $DNS) { throw 'something is being installed on it: wait for it to finish' }
    $base = Get-PGRutaRemota $DNS; $antes = Get-PGLibreGB $base
    $dir = "\\$DNS\C`$\Windows\SoftwareDistribution\Download"
    if (-not (Test-Path -LiteralPath $dir)) { throw 'the Windows Update cache was not found' }
    if ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "$dir is a link: it is not touched" }
    $corria = (Invoke-PGSc "\\$DNS", 'query', 'wuauserv').Salida -match 'RUNNING'
    if ($corria) { [void](Invoke-PGSc "\\$DNS", 'stop', 'wuauserv'); Start-Sleep -Seconds 5 }
    try {
        $todo = @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue); $k = 0; $t0 = Get-Date
        foreach ($x in $todo) {
            if (Test-PGParar) { break }
            $k++; Write-PGAvance ('   {0}: emptying the Windows Update cache, {1} of {2}  {3}' -f $Servidor, $k, $todo.Count, (Format-PGReloj ((Get-Date) - $t0)))
            # What is in use stays there.
            if ($x.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            Remove-Item -LiteralPath $x.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    finally { Write-PGAvance -Fin; if ($corria) { [void](Invoke-PGSc "\\$DNS", 'start', 'wuauserv') } }
    $desp = Get-PGLibreGB $base
    [pscustomobject]@{ Ok = $true; Antes = $antes; Libre = $desp; Detalle = "it had $antes GB free and now it has $desp GB" }
}

function Get-PGEstadoRemoto {
    param([string]$DNS, [string]$Job)
    try {
        $ruta = Join-Path (Get-PGRutaRemota $DNS $Job) 'estado.json'
        # FileShare with Delete: the server replaces estado.json while it is being read and that must not fail.
        $fs = [IO.File]::Open($ruta, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try { $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8); $sr.ReadToEnd() | ConvertFrom-Json }
        finally { $fs.Dispose() }
    }
    catch { $null }
}

# Job of PatchGuard that is running on the server right now (whatever plan or PatchGuard machine launched it); $null if there is none.
function Get-PGTrabajoActivo {
    param([string]$DNS, $UltimoArranque = $null)
    try { $dirs = @(Get-ChildItem -LiteralPath (Get-PGRutaRemota $DNS) -Directory -ErrorAction Stop | Where-Object { Test-PGJobValido $_.Name }) } catch { return $null }
    foreach ($d in ($dirs | Sort-Object Name -Descending)) {
        $e = Get-PGEstadoRemoto $DNS $d.Name
        if (-not $e -or $e.Estado -ne 'IN PROGRESS') { continue }
        # Without news for 6 hours, or rebooted since then: it was cut, it is not running. The lock on the server is the final protection.
        $act = [datetime]::MinValue; try { $act = [datetime]$e.Actualizado } catch { }
        if (((Get-Date) - $act).TotalHours -gt 6 -or ($UltimoArranque -and $UltimoArranque -gt $act)) { continue }
        return [pscustomobject]@{ Job = $d.Name; Mensaje = [string]$e.Mensaje }
    }
    $null
}

# Free GB of the drive behind a UNC path; $null if it cannot be read.
function Get-PGLibreGB {
    param([string]$Unc)
    try {
        if (-not ('PatchGuard.Disco' -as [type])) {
            Add-Type -Namespace PatchGuard -Name Disco -MemberDefinition '[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool GetDiskFreeSpaceEx(string d, out ulong libre, out ulong total, out ulong libreTotal);' -ErrorAction Stop
        }
        $a = [uint64]0; $b = [uint64]0; $c = [uint64]0
        if ([PatchGuard.Disco]::GetDiskFreeSpaceEx(($Unc.TrimEnd('\') + '\'), [ref]$a, [ref]$b, [ref]$c)) { return [math]::Round($a / 1GB, 1) }
    }
    catch { }
    $null
}

# SHA256 of a local package; it is calculated once per session and file.
$script:PGHashes = @{}
function Get-PGHashPaquete {
    param([string]$Archivo)
    $i = Get-Item -LiteralPath $Archivo
    $k = "$($i.FullName)|$($i.Length)|$($i.LastWriteTimeUtc.Ticks)"
    if (-not $script:PGHashes.ContainsKey($k)) {
        $sha = [Security.Cryptography.SHA256]::Create(); $fs = $null
        try {
            $fs = [IO.File]::OpenRead($i.FullName)
            $buf = New-Object byte[] (4MB); $hecho = 0L; $ini = Get-Date; $ult = $ini
            while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
                [void]$sha.TransformBlock($buf, 0, $n, $null, 0); $hecho += $n
                if (((Get-Date) - $ult).TotalSeconds -ge 1) { $ult = Get-Date; Write-PGAvance ('   Fingerprint (SHA256) of {0} {1}  {2}' -f $i.Name, (Get-PGBarraDescarga (100 * $hecho / $i.Length)), (Format-PGReloj ((Get-Date) - $ini))) }
            }
            [void]$sha.TransformFinalBlock($buf, 0, 0)
            $script:PGHashes[$k] = ([BitConverter]::ToString($sha.Hash) -replace '-', '')
            # Only to show it in the window: the one that is compared on the server is always the calculated one.
            try { Set-Content -LiteralPath "$($i.FullName).sha256" -Value "$($script:PGHashes[$k])  $($i.Name)" -Encoding ASCII -ErrorAction Stop } catch { }
        }
        finally { if ($fs) { $fs.Dispose() }; $sha.Dispose(); Write-PGAvance -Fin }
    }
    $script:PGHashes[$k]
}

# Name of the restore point of a plan (the same on every job of that plan, so the one taken before the first patch is kept).
function Get-PGPunto { param([string]$Plan) $n = ([IO.Path]::GetFileNameWithoutExtension((Split-Path $Plan -Leaf)) -replace '[^A-Za-z0-9._-]', '_'); $n.Substring(0, [math]::Min(150, $n.Length)) }

# Creates the job folder, writes trabajo.json, creates and launches the SYSTEM task and waits until it really starts.
# -Copiar: block that copies the packages and returns their hashes. Returns Estado ('' = started) and Detalle.
function New-PGJobRemoto {
    param([string]$Servidor, [string]$DNS, [string]$Job, [hashtable]$Contenido, $Config, [scriptblock]$Copiar)
    try {
        Protect-PGCarpeta (Get-PGRutaRemota $DNS)
        $dir = Get-PGRutaRemota $DNS $Job
        Protect-PGCarpeta $dir
        foreach ($x in 'Install-Local.ps1', 'Health-Local.ps1') { Copy-Item (Join-Path $script:Raiz $x) $dir -ErrorAction Stop }
        if ($Copiar) { $Contenido.Hashes = @(& $Copiar) }
        $Contenido | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $dir 'trabajo.json') -Encoding UTF8

        $tn = "PatchGuard_$Job"
        $tr = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\PatchGuard\$Job\Install-Local.ps1"
        # /ST 00:00 has already passed: the task does not fire by itself, only with /Run.
        $c = Invoke-PGSchtasks '/Create', '/S', $DNS, '/TN', $tn, '/TR', $tr, '/SC', 'ONCE', '/ST', '00:00', '/RU', 'SYSTEM', '/RL', 'HIGHEST', '/F'
        if ($c.Codigo -ne 0) { throw $(if (Test-PGTareasBloqueadas $DNS) { "The firewall of the server blocks remote scheduled tasks. PatchGuard can open it only for this machine. Nothing was installed" } else { "schtasks /Create: $($c.Salida)" }) }
        $c = Invoke-PGSchtasks '/Run', '/S', $DNS, '/TN', $tn
        if ($c.Codigo -ne 0) { throw "schtasks /Run: $($c.Salida)" }
    }
    catch {
        Remove-PGTrabajoRemoto $DNS $Job
        return [pscustomobject]@{ Estado = 'FAILED'; Detalle = $_.Exception.Message }
    }

    # schtasks can say SUCCESS without running: it only counts if the script wrote estado.json.
    $limite = (Get-Date).AddSeconds([int]$Config.Instalacion.TimeoutArranqueSeg)
    $t0 = Get-Date
    do {
        if (Get-PGEstadoRemoto $DNS $Job) { Write-PGAvance -Fin; return [pscustomobject]@{ Estado = ''; Detalle = '' } }
        Write-PGAvance ('   {0}: waiting for the task to start on the server  {1}' -f $Servidor, (Format-PGReloj ((Get-Date) - $t0)))
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $limite)
    Write-PGAvance -Fin
    $q = Invoke-PGSchtasks '/Query', '/S', $DNS, '/TN', "PatchGuard_$Job", '/V', '/FO', 'LIST'
    Write-PGLog $q.Salida 'WARN'
    Remove-PGTrabajoRemoto $DNS $Job
    [pscustomobject]@{ Estado = 'DID NOT START'; Detalle = 'The task did not write estado.json; it was deleted' }
}

# Waits for a short job (search, services) showing a clock. Returns its last state, or $null.
function Wait-PGJobCorto {
    param([string]$Servidor, [string]$DNS, [string]$Job, [double]$Minutos)
    $fin = (Get-Date).AddMinutes($Minutos); $t1 = Get-Date; $tick = 0; $e = $null
    do {
        $e = Get-PGEstadoRemoto $DNS $Job
        if ($e -and $e.Estado -ne 'IN PROGRESS') { break }
        $tick++
        $msg = if ($e) { [string]$e.Mensaje } else { 'waiting for the server to answer' }
        $bar = if ($e -and $e.Progreso -is [ValueType]) { (Get-PGBarra $e.Progreso) + ' ' } else { '' }
        Write-PGAvance ('   {0} [{1}] {2}  {3}{4}' -f $Servidor, '|/-\'[$tick % 4], (Format-PGReloj ((Get-Date) - $t1)), $bar, $msg)
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $fin)
    Write-PGAvance -Fin
    $e
}

function Remove-PGTrabajoRemoto {
    param([string]$DNS, [string]$Job)
    # Never delete without a valid job name: with an empty Job the path would be the base folder of all jobs.
    if (-not (Test-PGDNSValido $DNS) -or -not (Test-PGJobValido $Job)) {
        Write-PGLog "Nothing is deleted: server '$DNS' or job '$Job' is not valid (check Data\installation.csv)" 'WARN'
        return
    }
    $ruta = Get-PGRutaRemota $DNS $Job
    Invoke-PGSchtasks '/End', '/S', $DNS, '/TN', "PatchGuard_$Job" | Out-Null
    Invoke-PGSchtasks '/Delete', '/S', $DNS, '/TN', "PatchGuard_$Job", '/F' | Out-Null
    Remove-Item -LiteralPath $ruta -Recurse -Force -ErrorAction SilentlyContinue
}

# Deletes the package folder of a server (only when its installation is VERIFIED; after a failure it stays so that the retry does not copy again).
function Remove-PGPaquetesRemotos {
    param([string]$DNS)
    if (-not (Test-PGDNSValido $DNS)) { return }
    $ruta = Join-Path (Get-PGRutaRemota $DNS) '_packages'
    if (-not (Test-Path -LiteralPath $ruta)) { return }
    if ((Get-Item -LiteralPath $ruta -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { Write-PGLog "${DNS}: $ruta is a link (reparse point); it is not deleted" 'WARN'; return }
    Remove-Item -LiteralPath $ruta -Recurse -Force -ErrorAction SilentlyContinue
}

function Restore-PGWindowsUpdate {
    param([string]$DNS)
    $guardado = Join-Path (Get-PGRutaRemota $DNS) 'wu_original.json'
    if (-not (Test-Path -LiteralPath $guardado)) { return }
    $o = Get-Content -LiteralPath $guardado -Raw | ConvertFrom-Json
    $hklm = [Microsoft.Win32.RegistryKey]::OpenRemoteBaseKey('LocalMachine', $DNS)
    try {
        $k = $hklm.OpenSubKey('SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU', $true)
        if ($k) {
            if ($o.Existia) { $k.SetValue('NoAutoUpdate', [int]$o.Valor, [Microsoft.Win32.RegistryValueKind]::DWord) }
            else { $k.DeleteValue('NoAutoUpdate', $false) }
            $k.Close()
        }
    }
    finally { $hklm.Close() }
    Remove-Item -LiteralPath $guardado -Force
    Write-PGLog "${DNS}: Windows Update restored"
}

#endregion

#region Installation --------------------------------------------------------------

# Copies the script, creates the SYSTEM task, launches it and checks that it started. With -Buscar it only checks the offer.
function Start-PGTrabajo {
    param($Filas, [string]$Plan, $Config, [switch]$Simular, [switch]$Buscar, [string]$Origen = '')
    $Filas = @($Filas)
    $f = $Filas[0]
    $nombrePlan = Split-Path $Plan -Leaf
    if (-not (Test-PGNombreServidor $f.Servidor) -or -not (Test-PGDNSValido $f.DNS)) {
        Write-PGLog "Server '$($f.Servidor)' / DNS '$($f.DNS)': invalid name in the plan; skipped" 'WARN'; return
    }

    $previo = $null
    if (-not $Buscar) {
        $previo = Get-PGRegistro $nombrePlan $f.Servidor
        if ($previo -and $previo.Estado -in 'LAUNCHED', 'NO RESULT', 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING', 'INSTALLED', 'VERIFIED', 'SERVICES DOWN', 'SERVICES UNKNOWN', 'ROLLBACK DONE') {
            Write-PGLog "$($f.Servidor): skipped, already in $($previo.Estado)"; return
        }
        $ult = Get-PGUltimoRegistro $f.Servidor
        if ($ult -and $ult.Plan -ne $nombrePlan -and $ult.Estado -in 'LAUNCHED', 'NO RESULT', 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING', 'FAILED REBOOT', 'ROLLBACK DONE') {
            Write-PGLog "$($f.Servidor): skipped, an earlier plan ($($ult.Plan)) left it in $($ult.Estado). Verify it first (option 7)" 'WARN'; return
        }
    }

    $origen = if ($Origen) { $Origen } elseif ($Config.Instalacion.Origen) { [string]$Config.Instalacion.Origen } else { 'Server' }
    if ($origen -notin 'Server', 'MicrosoftUpdate', 'Packages') { throw "Instalacion.Origen must be 'Server', 'MicrosoftUpdate' or 'Packages' (it says '$origen')" }

    # Live check: the plan may be stale.
    $eq = Get-PGInventarioEquipo ([pscustomobject]@{ Nombre = $f.Servidor; DNS = $f.DNS; EsDC = ($f.Rol -match '\bDC\b') })
    if (-not $eq.Build -or $eq.Error) { Write-PGLog "$($f.Servidor): skipped, $(if ($eq.Error -match 'not allowed|denied|unauthorized') { "$env:USERDOMAIN\$env:USERNAME does not have administrator permission on this server. If it is a Domain Admin, check on the server that Domain Admins is in its local Administrators group" } else { "incomplete inventory. $($eq.Error)" })" 'WARN'; return }
    if ($eq.Build -ne $f.Build) { Write-PGLog "$($f.Servidor): skipped, the build is no longer $($f.Build)" 'WARN'; return }
    if (-not $Buscar) {
        $rol = Get-PGRolManual $eq
        if ($rol -and $f.Anillo -ne 'MANUAL') { Write-PGLog "$($f.Servidor): skipped, it is $rol and goes in MANUAL" 'WARN'; return }
        if ($eq.ReinicioPendiente) { Write-PGLog "$($f.Servidor): skipped, it has a pending reboot. Reboot before installing another patch" 'WARN'; return }
        $act = Get-PGTrabajoActivo $f.DNS $eq.UltimoArranque
        if ($act) { Write-PGLog "$($f.Servidor): skipped, something is already being installed on it ($($act.Mensaje))" 'WARN'; return }
    }

    # Local packages do not work for Windows Server 2025 (checkpoint cumulatives, .wim/.psf): it uses its own source.
    if ($origen -eq 'Packages' -and [string]$f.Build -eq '26100') {
        $origen = if ($Config.Instalacion.Origen -eq 'MicrosoftUpdate') { 'MicrosoftUpdate' } else { 'Server' }
        Write-PGLog "$($f.Servidor): Windows Server 2025 is not installed from local packages; it uses its own source ($origen)" 'WARN'
    }

    # What is already at its target is neither copied nor installed.
    if (-not $Buscar) {
        $filasPlan = $Filas
        $Filas = @($Filas | Where-Object { @(Get-PGNoAlcanzado $eq "$($_.Componente)=$($_.Objetivo)").Count })
        if (-not $Filas.Count) {
            if ($Simular) { Write-PGLog "SIMULATION $($f.Servidor): nothing to install, everything is already at its target"; return }
            $reg = [pscustomobject]@{ Plan = $nombrePlan; Servidor = $f.Servidor; DNS = $f.DNS; Anillo = $f.Anillo; Job = ('{0}_{1:yyyyMMddHHmmss}' -f $f.Servidor, (Get-Date))
                Inicio = (Get-Date -Format s); Objetivos = (@($filasPlan | ForEach-Object { "$($_.Componente)=$($_.Objetivo)" }) -join ';'); Origen = $origen; Estado = ''; Detalle = '' }
            Set-PGEstado $reg 'VERIFIED' "Build $($eq.Build).$($eq.UBR). It was already at the target: nothing was installed"
            return
        }
    }
    $pasos = @(Get-PGPasos $Filas)
    if (-not $Buscar) {
        $saltar = @($pasos | Where-Object { $_.SiUBRMenorQue -and [int]$eq.UBR -ge [int]$_.SiUBRMenorQue })
        if ($saltar.Count) {
            Write-PGLog "$($f.Servidor): $(@($saltar | ForEach-Object { $_.Etiqueta }) -join ', ') not needed (build $($eq.Build).$($eq.UBR) already covers it); not copied"
            $pasos = @($pasos | Where-Object { $saltar -notcontains $_ })
        }
    }
    $copias = @()
    # SQL updates always go from a local package (the SQL CU/GDR is an .exe that Windows Update does not offer), whatever the source is.
    $haySQL = @($pasos | Where-Object { $_.Familia -eq 'SQL' }).Count -gt 0
    if (($origen -eq 'Packages' -or $haySQL) -and -not $Buscar) {
        # Each step needs its package in Packages\ (downloaded with the download-packages option).
        $faltan = @(); $resueltos = @()
        foreach ($p in $pasos) {
            if ($origen -ne 'Packages' -and $p.Familia -ne 'SQL') { $resueltos += $p; continue }
            $bPaq = if ($p.Familia -eq 'SQL') { 'SQL' } else { [string]$f.Build }
            # A step can carry alternative KBs (e.g. .NET 4.8 / 4.7.2): all downloaded ones are sent and the server tries them in order.
            $alts = @()
            foreach ($kbAlt in @($p.KBs)) {
                $rAlt = Find-PGPaquete -Raiz $script:Raiz -Build $bPaq -KBs @($kbAlt)
                if ($rAlt) { $alts += $rAlt }
            }
            if (-not $alts.Count) { $faltan += $p.Etiqueta; continue }
            $resueltos += [pscustomobject]@{ KBs = @($alts | ForEach-Object { $_.KB }); Etiqueta = (@($alts | ForEach-Object { $_.KB }) -join '/'); SiUBRMenorQue = $p.SiUBRMenorQue; ReiniciarAntesDeSeguir = $p.ReiniciarAntesDeSeguir
                Familia = $p.Familia; UBRObjetivo = $p.UBRObjetivo; Paquete = ('packages\' + (Split-Path $alts[0].Archivo -Leaf)); Origen = $alts[0].Archivo
                Alternativas = @($alts | ForEach-Object { 'packages\' + (Split-Path $_.Archivo -Leaf) }); Origenes = @($alts | ForEach-Object { $_.Archivo })
                Instancias = $p.Instancias; SQLObjetivo = $p.SQLObjetivo
                MB = [math]::Round((($alts | Measure-Object MB -Sum).Sum), 1) }
        }
        if ($faltan.Count) { Write-PGLog "$($f.Servidor): skipped, missing packages for $($faltan -join ', '). Use 'Download packages' or copy the file into Packages\$($f.Build)\ (SQL: Packages\SQL\)" 'WARN'; return }
        $pasos = $resueltos
    }
    if ($Simular) {
        $det = if ($origen -eq 'Packages' -or $haySQL) { ($pasos | ForEach-Object { if ($_.MB) { "$($_.Etiqueta) ($($_.MB) MB)" } else { $_.Etiqueta } }) -join ' -> ' } else { ($pasos | ForEach-Object { $_.Etiqueta }) -join ' -> ' }
        Write-PGLog "SIMULATION $($f.Servidor): would install $det (source: $origen)"
        return
    }

    # Retry: deletes the task and the files of the previous attempt.
    if ($previo) { Remove-PGTrabajoRemoto $previo.DNS $previo.Job }

    $job = '{0}_{1:yyyyMMddHHmmss}' -f $f.Servidor, (Get-Date)
    $reg = [pscustomobject]@{
        Plan = $nombrePlan; Servidor = $f.Servidor; DNS = $f.DNS; Anillo = $f.Anillo; Job = $job
        Inicio = (Get-Date -Format s); Objetivos = (@($Filas | ForEach-Object { "$($_.Componente)=$($_.Objetivo)" }) -join ';')
        Origen = $origen; Estado = ''; Detalle = ''
    }
    # The search is not stored in the installation state: it is only displayed.
    $guardar = { param($estado, $detalle) if ($Buscar) { Write-PGLog "$($f.Servidor): $estado $detalle" } else { Set-PGEstado $reg $estado $detalle } }
    $archivos = @($pasos | ForEach-Object { if ($_.Origenes) { $_.Origenes } else { $_.Origen } } | Where-Object { $_ } | Select-Object -Unique)
    $copiar = $null
    if ($archivos.Count) {
        # Fixed package folder per server (not inside the job): a package that is already complete is not copied again,
        # and a half-copied one (interrupted copy, closed window) continues from where it stopped. Install-Local.ps1 looks here too
        # and checks the SHA256 of each package before running it.
        $copiar = {
            $dp = Join-Path (Get-PGRutaRemota $f.DNS) '_packages'
            Protect-PGCarpeta $dp
            Clear-PGAjenos $dp $f.Servidor
            $falta = 0L
            foreach ($a in $archivos) {
                $io = Get-Item -LiteralPath $a; $falta += $io.Length
                foreach ($x in @((Join-Path $dp $io.Name), (Join-Path $dp ($io.Name + '.part')))) { if (Test-Path -LiteralPath $x) { $falta -= [math]::Min($io.Length, (Get-Item -LiteralPath $x).Length); break } }
            }
            $libre = Get-PGLibreGB (Get-PGRutaRemota $f.DNS)
            $min = [double]$Config.Instalacion.EspacioMinimoGB + [math]::Round($falta / 1GB, 1)
            if ($null -ne $libre -and $libre -lt $min) { throw "Not enough space on the server: $libre GB free and $min GB needed ($([math]::Round($falta / 1GB, 1)) GB of packages + the minimum of EspacioMinimoGB). Nothing was copied" }
            foreach ($a in $archivos) {
                $n = Split-Path $a -Leaf
                $h = Get-PGHashPaquete $a
                $c = Copy-PGConAvance -Origen $a -Destino (Join-Path $dp $n) -Etiqueta $f.Servidor -Reusar
                if ($c.Omitido) { Write-PGLog ("{0}: {1} is already on the server ({2:N0} MB), copy skipped" -f $f.Servidor, $n, $c.MB) }
                elseif ($c.DesdeMB -gt 0) { Write-PGLog ("{0}: copied {1} ({2:N0} MB in {3} s, resumed from {4:N0} MB)" -f $f.Servidor, $n, $c.MB, $c.Seg, $c.DesdeMB) }
                else { Write-PGLog ("{0}: copied {1} ({2:N0} MB in {3} s)" -f $f.Servidor, $n, $c.MB, $c.Seg) }
                @{ Archivo = $n; SHA256 = $h }
            }
        }
    }
    $contenido = @{ Modo = $(if ($Buscar) { 'Search' } else { 'Install' }); Origen = $origen; Punto = (Get-PGPunto $nombrePlan)
        EspacioMinimoGB = [int]$Config.Instalacion.EspacioMinimoGB
        Validacion = (Get-PGValidacionJob $f.Servidor $Config)
        Pasos = @($pasos | Select-Object KBs, Etiqueta, SiUBRMenorQue, ReiniciarAntesDeSeguir, Familia, UBRObjetivo, Paquete, Alternativas, Instancias, SQLObjetivo) }
    $j = New-PGJobRemoto -Servidor $f.Servidor -DNS $f.DNS -Job $job -Contenido $contenido -Config $Config -Copiar $copiar
    if ($j.Estado) { & $guardar $j.Estado $j.Detalle; return }
    & $guardar 'LAUNCHED' 'The task started'

    if ($Buscar) {
        $e = Wait-PGJobCorto $f.Servidor $f.DNS $job 10
        Send-PGEvento 'oferta' @{ Servidor = [string]$f.Servidor; Codigos = @($(if ($e) { $e.Codigos }) | Where-Object { $_ } | ForEach-Object { [string]$_ }); Estado = $(if ($e) { [string]$e.Estado } else { 'NO ANSWER' }); Mensaje = $(if ($e) { [string]$e.Mensaje } else { '' }) }
        foreach ($cod in @($e.Codigos)) { Write-PGLog "$($f.Servidor): $cod" $(if ($cod -match 'NOT OFFERED') { 'WARN' } else { 'INFO' }) }
        if (-not $e -or $e.Estado -ne 'OK') { Write-PGLog "$($f.Servidor): search $(if ($e) { $e.Estado + ' ' + $e.Mensaje } else { 'no answer' })" 'WARN' }
        Save-PGLogRemoto $f.Servidor $f.DNS $job
        Remove-PGTrabajoRemoto $f.DNS $job
        return
    }
    return $reg
}

# Copies the server log to Logs\ so it can be reviewed later.
function Save-PGLogRemoto {
    param([string]$Servidor, [string]$DNS, [string]$Job)
    try {
        $origen = Join-Path (Get-PGRutaRemota $DNS $Job) 'install.log'
        if (Test-Path -LiteralPath $origen) {
            Copy-Item -LiteralPath $origen (Join-Path $script:Raiz ('Logs\Install_{0}_{1}.log' -f $Servidor, $Job)) -Force
        }
    }
    catch { }
}

# Progress panel: one line per server with a clock, the server message and a bar. It is redrawn in place; if the
# console does not allow it (redirected output), it prints a line when the message changes and a notice every minute.
function New-PGPanel {
    param($Registros)
    $p = [pscustomobject]@{ Interactivo = $false; N = @($Registros).Count; Alto = 1; Y = 0; Ancho = 100; Inicio = (Get-Date); Tick = 0; Ultimo = @{}; UltimoAviso = (Get-Date) }
    try {
        if (-not [Console]::IsOutputRedirected -and $Host.Name -eq 'ConsoleHost') {
            $ui = $Host.UI.RawUI
            # 3 lines per server (a long message wraps instead of being cut) if they fit in the window; otherwise 1.
            if (($p.N * 3 + 12) -le $ui.WindowSize.Height) { $p.Alto = 3 }
            $total = $p.N * $p.Alto
            for ($k = 0; $k -lt $total; $k++) { Write-Host '' }
            $y = $ui.CursorPosition.Y - $total
            if ($y -ge 0) { $p.Y = $y; $p.Ancho = [math]::Max(40, $ui.WindowSize.Width - 1); $p.Interactivo = $true }
        }
    }
    catch { $p.Interactivo = $false }
    $p
}

function Get-PGBarra {
    param($Pct, [int]$Largo = 20)
    if ($null -eq $Pct -or "$Pct" -eq '') { return '' }
    $n = [math]::Min([math]::Max([int]$Pct, 0), 100)
    $llenos = [int][math]::Floor($Largo * $n / 100)
    '[' + ('#' * $llenos) + ('-' * ($Largo - $llenos)) + ('{0,4}%' -f $n) + ']'
}

# One server line. $Estado = content of estado.json (or $null if it has not answered yet).
function Format-PGLineaPanel {
    param([string]$Servidor, $Estado, [datetime]$Inicio, [int]$Tick)
    $t = (Get-Date) - $Inicio
    $reloj = '{0:00}:{1:00}' -f [int][math]::Floor($t.TotalMinutes), $t.Seconds
    if (-not $Estado) { return @{ Servidor = $Servidor; Clave = 'no answer'; Texto = ('  {0,-16} [{1}] {2}  Waiting for the server to answer...' -f $Servidor, '|/-\'[$Tick % 4], $reloj); Color = 'Gray' } }
    $fin = $Estado.Estado -ne 'IN PROGRESS'
    $marca = if ($fin) { switch ($Estado.Estado) { 'OK' { '+' } 'REBOOT' { '!' } 'PRE-REBOOT' { '!' } default { 'X' } } } else { '|/-\'[$Tick % 4] }
    $color = if (-not $fin) { 'Cyan' } else { switch ($Estado.Estado) { 'OK' { 'Green' } 'REBOOT' { 'Yellow' } 'PRE-REBOOT' { 'Yellow' } default { 'Red' } } }
    $barra = if (-not $fin) { Get-PGBarra $Estado.Progreso } else { '' }
    $msg = [string]$Estado.Mensaje
    if ($fin) { $msg = "$($Estado.Estado): $msg" }
    $extra = ''
    if (-not $fin) {
        try {
            $edad = (Get-Date) - [datetime]$Estado.Actualizado
            if ($edad.TotalSeconds -gt 120) { $extra = ' (no news for {0} min; Windows is still working)' -f [int][math]::Floor($edad.TotalMinutes) }
        } catch { }
    }
    @{ Servidor = $Servidor; Clave = "$($Estado.Estado)|$msg|$(if ($Estado.Progreso -is [ValueType]) { [int]([int]$Estado.Progreso / 10) })"; Texto = ('  {0,-16} [{1}] {2}  {3} {4}{5}' -f $Servidor, $marca, $reloj, $barra, $msg, $extra); Color = $color }
}

# Splits a panel text into at most $Alto lines of $Ancho characters (continuations are indented); if it does not fit, ends with "...".
function Split-PGPanelTexto {
    param([string]$Texto, [int]$Ancho, [int]$Alto)
    $x = $Texto
    $sang = ' ' * 22
    $partes = @()
    while ($x.Length -gt 0 -and $partes.Count -lt $Alto) {
        $w = if ($partes.Count -eq 0) { $Ancho } else { $Ancho - $sang.Length }
        $pre = if ($partes.Count -eq 0) { '' } else { $sang }
        if ($x.Length -le $w) { $partes += ($pre + $x); $x = ''; break }
        $partes += ($pre + $x.Substring(0, $w)); $x = $x.Substring($w)
    }
    if ($x.Length -gt 0) { $z = $partes[-1]; $partes[-1] = $z.Substring(0, $z.Length - 3) + '...' }
    $partes
}

function Update-PGPanel {
    param($Panel, $Lineas)
    $Panel.Tick++
    if ($Panel.Interactivo) {
        try {
            $Host.UI.RawUI.CursorPosition = New-Object System.Management.Automation.Host.Coordinates 0, $Panel.Y
            foreach ($l in $Lineas) {
                $partes = @(Split-PGPanelTexto ([string]$l.Texto) $Panel.Ancho $Panel.Alto)
                for ($k = 0; $k -lt $Panel.Alto; $k++) {
                    $t = if ($k -ge $partes.Count) { '' } else { $partes[$k] }
                    Write-Host $t.PadRight($Panel.Ancho) -ForegroundColor $l.Color
                }
            }
            return
        }
        catch { $Panel.Interactivo = $false }
    }
    # Line mode: one line when a server message changes and a notice every minute if nothing changed.
    $cambio = $false
    foreach ($l in $Lineas) {
        if ($Panel.Ultimo[$l.Servidor] -ne $l.Clave) { $Panel.Ultimo[$l.Servidor] = $l.Clave; $cambio = $true; Write-Host $l.Texto -ForegroundColor $l.Color }
    }
    if ($cambio) { $Panel.UltimoAviso = Get-Date }
    elseif (((Get-Date) - $Panel.UltimoAviso).TotalSeconds -ge 60) {
        $Panel.UltimoAviso = Get-Date
        foreach ($l in $Lineas) { Write-Host $l.Texto -ForegroundColor $l.Color }
    }
}

function Wait-PGTrabajos {
    param($Registros, $Config, [string]$Que = 'Installing. Live progress (download and installation can take several minutes):')
    $pend = @($Registros)
    $todos = @($Registros)
    $limite = (Get-Date).AddMinutes([int]$Config.Instalacion.TimeoutInstalacionMin)
    Write-Host ''
    Write-Host " $Que" -ForegroundColor Cyan
    $panel = New-PGPanel $todos
    $final = @{}
    $ultimo = @{}
    $inicio = Get-Date
    $soltar = $false
    while ($pend.Count -and (Get-Date) -lt $limite -and -not $soltar) {
        $siguen = @()
        foreach ($reg in $pend) {
            $e = Get-PGEstadoRemoto $reg.DNS $reg.Job
            if ($e) { $ultimo[$reg.Job] = $e }
            if (-not $e -or $e.Estado -eq 'IN PROGRESS') { $siguen += $reg; continue }
            $final[$reg.Job] = $e
        }
        if ($global:PGSink) {
            foreach ($reg in $todos) {
                $e = $ultimo[$reg.Job]
                Send-PGEvento 'servidor' @{ Servidor = [string]$reg.Servidor; DNS = [string]$reg.DNS; Job = [string]$reg.Job; Inicio = $inicio
                    Estado = $(if ($e) { [string]$e.Estado } else { 'IN PROGRESS' }); Pct = $(if ($e -and $e.Progreso -is [ValueType]) { [int]$e.Progreso }); Mensaje = $(if ($e) { [string]$e.Mensaje } else { 'Waiting for the server to answer' }) }
            }
            $soltar = Test-PGParar
        }
        else {
            $lineas = @(foreach ($reg in $todos) { Format-PGLineaPanel $reg.Servidor $ultimo[$reg.Job] $inicio $panel.Tick })
            Update-PGPanel $panel $lineas
        }
        $pend = $siguen
        if ($pend.Count -and -not $soltar) { Start-Sleep -Seconds 2 }
    }
    # Records are saved at the end so the panel is not messed up.
    foreach ($reg in $todos) {
        if ($final.ContainsKey($reg.Job)) {
            $e = $final[$reg.Job]
            $cod = (@($e.Codigos) -join '; ')
            $det = if (-not $cod -or "$($e.Mensaje)".Contains($cod)) { "$($e.Mensaje)" } else { "$($e.Mensaje) [$cod]" }
            Save-PGLogRemoto $reg.Servidor $reg.DNS $reg.Job
            switch ($e.Estado) {
                'OK'       { Set-PGEstado $reg $(if ($reg.Origen -eq 'Rollback') { 'ROLLBACK DONE' } else { 'INSTALLED' }) $det }
                'REBOOT'   { Set-PGEstado $reg 'REBOOT' $det }
                'FAILED'   { Set-PGEstado $reg $(if ($e.Reinicio) { 'FAILED REBOOT' } else { 'FAILED' }) $det }
                default    { Set-PGEstado $reg $e.Estado $det }
            }
        }
        else { Set-PGEstado $reg 'NO RESULT' $(if ($soltar) { 'You stopped waiting: the installation goes on in the server. Use Verify later' } else { 'It may still be installing. Use Verify later' }) }
    }
    # The panel can cut long messages: here the complete message of each server that did not finish well.
    $malos = @($todos | Where-Object { $final.ContainsKey($_.Job) -and $final[$_.Job].Estado -notin 'OK', 'REBOOT', 'PRE-REBOOT' })
    if ($malos.Count) {
        Write-Host ''
        Write-Host ' Full details of what failed (also in Logs\ and option 8):' -ForegroundColor Red
        foreach ($reg in $malos) {
            $e = $final[$reg.Job]
            Write-Host ('  {0}  [{1}]' -f $reg.Servidor, $e.Estado) -ForegroundColor Yellow
            Write-Host ('      {0}' -f $e.Mensaje) -ForegroundColor Red
            $cod = (@($e.Codigos) -join '; ')
            if ($cod -and -not "$($e.Mensaje)".Contains($cod)) { Write-Host ('      {0}' -f $cod) -ForegroundColor Gray }
        }
    }
}

# Another node of the same cluster with something half done (being installed, waiting for a reboot or not verified).
function Get-PGNodoAbierto {
    param([string]$Plan, [string]$Cluster, [string]$Servidor)
    foreach ($s in @(Import-PGCsv $Plan | Where-Object { $_.Servidor -ne $Servidor -and (($_.Rol -split ',\s*') -contains 'Cluster') -and $(if ($_.Cluster) { $_.Cluster } else { '(unnamed)' }) -eq $Cluster } | Select-Object -ExpandProperty Servidor -Unique)) {
        $u = Get-PGUltimoRegistro $s
        if ($u -and ($u.Estado -in $script:EstadosAbiertos -or $u.Estado -in 'READY TO CONTINUE', 'INTERRUPTED')) { return $s }
    }
    $null
}

function Install-PGPlan {
    param([string]$Plan, [string]$Anillo, [string[]]$Servidor, $Config, [switch]$Simular, [switch]$AprobarManual, [string]$Origen = '')
    # In MANUAL the approval is the confirmation typed at install time (-AprobarManual): it covers all install rows
    # of that server, except those marked NO in the CSV.
    if ($AprobarManual -and $Anillo -eq 'MANUAL' -and $Servidor) {
        $filas = @(Import-PGCsv $Plan | Where-Object { $_.Anillo -eq 'MANUAL' -and $Servidor -contains $_.Servidor -and $_.Accion -eq 'Install' -and $_.Aprobar -notmatch '^\s*n' })
    }
    else { $filas = @(Get-PGAprobados $Plan | Where-Object { $_.Anillo -eq $Anillo -and (-not $Servidor -or $Servidor -contains $_.Servidor) }) }
    if ($Anillo -eq 'MANUAL' -and -not $Servidor) { throw 'In MANUAL you must name the servers to install' }
    if (-not $filas.Count) { Write-PGLog "Nothing approved (Approve = YES) in ring $Anillo $($Servidor -join ', ')" 'WARN'; return }

    $n = 0
    if ([int]::TryParse($Anillo, [ref]$n)) {
        $bloqueo = @(Get-PGBloqueoAnillo $Plan $n | Sort-Object -Unique)
        if ($bloqueo.Count -and -not $Simular) { throw "Previous rings still need to be verified: $($bloqueo -join ', ')" }
    }

    $grupos = @($filas | Group-Object Servidor); $script:PGIg = 0
    $lanzar = {
        param($g)
        $script:PGIg++
        if (Test-PGParar) { Write-PGLog "$($g.Name): not started, you pressed Stop" 'WARN'; return }
        if ($grupos.Count -gt 1 -or -not $Simular) { Write-PGLog "[$script:PGIg/$($grupos.Count)] Preparing $($g.Name) (live check and copy)..." }
        try { @(Start-PGTrabajo -Filas $g.Group -Plan $Plan -Config $Config -Simular:$Simular -Origen $Origen) }
        catch { Write-PGLog "$($g.Name): $($_.Exception.Message)" 'ERROR' }
    }
    # Domain controllers, Exchange and cluster nodes are redundant among themselves: never two at the same time.
    $uno = @($grupos | Where-Object { @(([string]$_.Group[0].Rol) -split ',\s*' | Where-Object { $_ -in 'DC', 'Exchange', 'Cluster' }).Count })
    $lanzados = @(foreach ($g in @($grupos | Where-Object { $uno -notcontains $_ })) { & $lanzar $g })
    if ($lanzados.Count) { Wait-PGTrabajos $lanzados $Config }

    if ($uno.Count -gt 1) { Write-PGLog "One at a time (DC, Exchange or cluster nodes): $(@($uno | ForEach-Object { $_.Name }) -join ', ')" }
    $clusters = @{}; $parar = ''
    foreach ($g in $uno) {
        if (-not $parar -and (Test-PGParar)) { $parar = 'you pressed Stop' }
        if ($parar) { $script:PGIg++; Write-PGLog "$($g.Name): not started, $parar" 'WARN'; continue }
        if ((([string]$g.Group[0].Rol) -split ',\s*') -contains 'Cluster') {
            $cl = if ($g.Group[0].Cluster) { [string]$g.Group[0].Cluster } else { '(unnamed)' }
            $otro = if ($clusters.ContainsKey($cl)) { $clusters[$cl] } else { Get-PGNodoAbierto $Plan $cl $g.Name }
            if ($otro) { $script:PGIg++; Write-PGLog "$($g.Name): skipped, node $otro of the same cluster ($cl) must be rebooted and VERIFIED first" 'WARN'; continue }
            $clusters[$cl] = $g.Name
            if (-not $Simular) { Write-PGLog "$($g.Name): node of cluster $cl. PatchGuard does not move its roles: drain it before (Suspend-ClusterNode -Drain)" 'WARN' }
        }
        $l = @(& $lanzar $g)
        if (-not $l.Count) { continue }
        Wait-PGTrabajos $l $Config
        if ($l[0].Estado -notin 'INSTALLED', 'REBOOT', 'PRE-REBOOT') { $parar = "$($g.Name) ended in $($l[0].Estado). Check it before patching the next one" }
    }
    if (-not $Simular) { Show-PGAlertaReinicio $Plan }
}

# Install rows of the plan: the approved ones (rings) and the MANUAL ones with patches to install (except those marked NO).
function Get-PGFilasInstalables {
    param([string]$Plan, [string]$Anillo, [string[]]$Servidor)
    $a = @(Get-PGAprobados $Plan)
    $m = @(Import-PGCsv $Plan | Where-Object { $_.Anillo -eq 'MANUAL' -and $_.Accion -eq 'Install' -and $_.Aprobar -notmatch '^\s*n' })
    $todas = @($a + $m | Sort-Object Servidor, Componente -Unique)
    if ($Anillo) { $todas = @($todas | Where-Object { $_.Anillo -eq $Anillo }) }
    if ($Servidor) { $todas = @($todas | Where-Object { $Servidor -contains $_.Servidor }) }
    $todas
}

# Distinct packages (by build and KB) needed for those rows, with the servers that use them.
function Get-PGPaquetesNecesarios {
    param($Filas, [switch]$SoloSQL)
    $mapa = [ordered]@{}
    foreach ($g in @($Filas) | Group-Object Servidor) {
        foreach ($p in @(Get-PGPasos $g.Group)) {
            if ($SoloSQL -and $p.Familia -ne 'SQL') { continue }
            # Windows Server 2025 does not use local packages (it takes them from its own source).
            if ($p.Familia -ne 'SQL' -and [string]$g.Group[0].Build -eq '26100') { continue }
            # SQL packages live in Packages\SQL\ (not per Windows build).
            $build = if ($p.Familia -eq 'SQL') { 'SQL' } else { [string]$g.Group[0].Build }
            $k = "$build|$($p.KBs -join ',')"
            if (-not $mapa.Contains($k)) { $mapa[$k] = [pscustomobject]@{ Build = $build; KBs = @($p.KBs); Etiqueta = $p.Etiqueta; Servidores = @() } }
            $mapa[$k].Servidores += $g.Name
        }
    }
    @($mapa.Values)
}

# Manual download list: Catalog link per KB and the folder where the .msu goes.
function Write-PGListaManual {
    param($Items, $Config)
    Write-Host 'Manual download (from any PC with internet) and copy the .msu into the indicated folder:' -ForegroundColor Yellow
    $cat = (Get-PGPaquetesConfig $Config).CatalogoUrl.TrimEnd('/')
    foreach ($m in $Items) {
        $so = if (Get-PGSOCatalogo $m.Build) { (Get-PGSOCatalogo $m.Build).Nombre } else { "build $($m.Build)" }
        foreach ($kb in @(([string]$m.Etiqueta) -split '/' | Where-Object { $_ })) {
            Write-Host ("  {0} ({1}, x64): {2}/Search.aspx?q={0}" -f $kb, $so, $cat) -ForegroundColor Yellow
        }
        Write-Host ("     target folder: {0}" -f (Join-Path (Join-Path $script:Raiz 'Packages') $m.Build)) -ForegroundColor DarkGray
    }
    Write-Host '  Keep the original file name (it must contain the KB number). Then run this option again: it detects the files by itself.' -ForegroundColor DarkGray
    try {
        $dirP = Join-Path $script:Raiz 'Packages'
        if (-not (Test-Path -LiteralPath $dirP)) { [void](New-Item -ItemType Directory -Path $dirP -Force) }
        $arch = Join-Path $dirP 'Manual_download.html'
        $enc = { param($t) [System.Net.WebUtility]::HtmlEncode([string]$t) }
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine('<!DOCTYPE html><html><head><meta charset="utf-8"><title>PatchGuard - manual KB download</title>')
        [void]$sb.AppendLine('<style>body{font-family:Segoe UI,Arial,sans-serif;margin:30px;max-width:900px;color:#222}h1{font-size:22px}table{border-collapse:collapse;width:100%}th,td{border:1px solid #bbb;padding:8px;text-align:left;vertical-align:top}th{background:#eee}code{background:#f3f3f3;padding:1px 4px}ol li{margin:6px 0}</style></head><body>')
        [void]$sb.AppendLine('<h1>PatchGuard - manual package download</h1>')
        [void]$sb.AppendLine(('<p>Generated: {0}. Open this page on a PC with internet access (the PatchGuard machine cannot reach the Microsoft Update Catalog).</p>' -f (& $enc (Get-Date -Format 'yyyy-MM-dd HH:mm'))))
        [void]$sb.AppendLine('<ol><li>Open the KB link.</li><li>In the table, pick the row for the indicated system, <b>x64</b> (not ARM64, not Preview) and click <b>Download</b>.</li><li>In the window, click the <code>.msu</code> file link and save it <b>with its original name</b> (it must contain the KB number).</li><li>Copy the file to the target folder from the table (on the PatchGuard machine).</li><li>Run the download option in PatchGuard again: it detects the files by itself.</li></ol>')
        [void]$sb.AppendLine('<table><tr><th>KB</th><th>System</th><th>Link</th><th>Target folder</th></tr>')
        foreach ($m in $Items) {
            $so2 = if (Get-PGSOCatalogo $m.Build) { (Get-PGSOCatalogo $m.Build).Nombre } else { "build $($m.Build)" }
            $dest = Join-Path (Join-Path $script:Raiz 'Packages') $m.Build
            foreach ($kb2 in @(([string]$m.Etiqueta) -split '/' | Where-Object { $_ })) {
                $kb2 = $kb2.Trim()
                $url2 = "$cat/Search.aspx?q=$kb2"
                [void]$sb.AppendLine(('<tr><td><b>{0}</b></td><td>{1} x64</td><td><a href="{2}" target="_blank">Search {0} in the Catalog</a></td><td><code>{3}</code></td></tr>' -f (& $enc $kb2), (& $enc $so2), (& $enc $url2), (& $enc $dest)))
            }
        }
        [void]$sb.AppendLine('</table></body></html>')
        Set-Content -LiteralPath $arch -Value $sb.ToString() -Encoding UTF8
        Write-Host "  Page with clickable links: $arch" -ForegroundColor Cyan
    }
    catch { Write-PGLog "Could not create Manual_download.html: $($_.Exception.Message)" 'WARN' }
}

# Result of the last Catalog reachability check (so the menu can offer another source).
function Get-PGUltimoAlcance { $script:PGAlcance }

function Invoke-PGDescargaPaquetes {
    param([string]$Plan, [string]$Anillo, [string[]]$Servidor, $Config, [switch]$SinPreguntar, [switch]$SoloSQL)
    $filas = @(Get-PGFilasInstalables -Plan $Plan -Anillo $Anillo -Servidor $Servidor)
    if (-not $filas.Count) { Write-PGLog 'No approved rows and no MANUAL rows with patches to install.' 'WARN'; return $false }
    $nec = @(Get-PGPaquetesNecesarios $filas -SoloSQL:$SoloSQL)
    if (-not $nec.Count) { return $true }
    $estado = foreach ($n in $nec) {
        $r = Find-PGPaquete -Raiz $script:Raiz -Build $n.Build -KBs $n.KBs
        [pscustomobject]@{ Windows = $(if (Get-PGSOCatalogo $n.Build) { (Get-PGSOCatalogo $n.Build).Nombre } else { "build $($n.Build)" }); KB = $n.Etiqueta
            Status = $(if ($r) { "READY ($($r.MB) MB)" } else { 'MISSING' }); Servers = $n.Servidores.Count }
    }
    Write-Host ''
    $estado | Format-Table -AutoSize | Out-String -Width 160 | Write-Host
    $faltan = @($nec | Where-Object { -not (Find-PGPaquete -Raiz $script:Raiz -Build $_.Build -KBs $_.KBs) })
    if (-not $faltan.Count) { Write-Host 'All packages are in Packages\.' -ForegroundColor Green; return $true }
    $script:PGAlcance = $null
    $al = Test-PGAlcanceCatalogo -Config $Config
    $script:PGAlcance = $al
    if (-not $al.Ok) {
        Write-Host ''
        Write-Host "[BLOCKED] This machine cannot reach the Microsoft Update Catalog: $($al.Motivo)" -ForegroundColor Red
        Write-Host '  This is not a PatchGuard failure: the network (firewall, web filter or proxy) is cutting the connection. For the download to be automatic, allow once:' -ForegroundColor Yellow
        Write-Host '    www.catalog.update.microsoft.com (443), download.windowsupdate.com (80) and dl.delivery.mp.microsoft.com (80)' -ForegroundColor Yellow
        Write-Host '  Meanwhile: use "their own source" (each server downloads its own patches, from WSUS or Windows Update) or copy the .msu files by hand:' -ForegroundColor Yellow
        Write-PGListaManual -Items $faltan -Config $Config
        return $false
    }
    if (-not $SinPreguntar -and (Read-Host "$($faltan.Count) packages are missing. Type DOWNLOAD to get them from the Microsoft Update Catalog (Enter = no)") -cne 'DOWNLOAD') { return $false }
    $res = @(Sync-PGPaquetes -Raiz $script:Raiz -Necesarios $faltan -Config $Config)
    Write-Host ''
    $res | ConvertTo-PGVista | Format-Table Build, Label, Status, MB, Detail -Wrap | Out-String -Width 200 | Write-Host
    $mal = @($res | Where-Object { $_.Estado -notin 'DOWNLOADED', 'ALREADY DOWNLOADED' })
    if ($mal.Count) {
        Write-Host 'Some packages were not downloaded.' -ForegroundColor Yellow
        Write-PGListaManual -Items $mal -Config $Config
        return $false
    }
    $true
}

# Servers that have already rebooted and wait for the next step (e.g. after an intermediate patch).
function Get-PGPorContinuar {
    param([string]$Plan)
    $n = Split-Path $Plan -Leaf
    foreach ($s in (@(Get-PGEstado | Where-Object { $_.Plan -eq $n } | Select-Object -ExpandProperty Servidor -Unique))) {
        $r = Get-PGRegistro $n $s
        if ($r -and $r.Estado -eq 'READY TO CONTINUE') { $r }
    }
}

# Installs again, server by server, those that are READY TO CONTINUE.
function Resume-PGPlan {
    param([string]$Plan, $Config, [switch]$Simular)
    foreach ($r in @(Get-PGPorContinuar $Plan)) {
        try { Install-PGPlan -Plan $Plan -Anillo $r.Anillo -Servidor $r.Servidor -Config $Config -Simular:$Simular -AprobarManual:($r.Anillo -eq 'MANUAL') -Origen ([string]$r.Origen) }
        catch { Write-PGLog "$($r.Servidor): $($_.Exception.Message)" 'ERROR' }
    }
}

# Asks each approved server whether it sees its KBs (approved in WSUS or available in Microsoft Update). Does not install.
function Test-PGOferta {
    param([string]$Plan, $Config, [string[]]$Servidor)
    # With a list of servers (the window) the MANUAL ones can also be asked; without it, the approved ones.
    $filas = @(if ($Servidor) { Get-PGFilasInstalables -Plan $Plan -Servidor $Servidor } else { Get-PGAprobados $Plan })
    if (-not $filas.Count) { throw 'There are no rows with Approve = YES.' }
    $grupos = @($filas | Group-Object Servidor); $ig = 0
    foreach ($g in $grupos) {
        $ig++
        if (Test-PGParar) { Write-PGLog 'Stopped: the rest was not asked' 'WARN'; break }
        Write-PGLog "[$ig/$($grupos.Count)] Checking the offer of $($g.Name)..."
        try { Start-PGTrabajo -Filas $g.Group -Plan $Plan -Config $Config -Buscar }
        catch { Write-PGLog "$($g.Name): $($_.Exception.Message)" 'ERROR' }
    }
}

#endregion

#region Verification -------------------------------------------------------------

# Compares what is installed against the saved targets. Returns what was not reached.
function Get-PGNoAlcanzado {
    param($Equipo, [string]$Objetivos)
    foreach ($par in $Objetivos.Split(';')) {
        $comp, $obj = $par.Split('=')
        if ($comp -like 'SQL *') {
            $in = $comp -replace '^SQL\s+\d{4}\s+', ''
            if (@($Equipo.SQL | Where-Object { $_.Instancia -ieq $in -and $_.PSObject.Properties['Deshabilitada'] -and $_.Deshabilitada }).Count) { Write-PGLog "$($Equipo.Nombre): the service of $comp is disabled: it is not patched" 'WARN'; continue }
        }
        $actual = if ($comp -eq 'Windows') { ConvertTo-PGVersion "10.0.$($Equipo.Build).$($Equipo.UBR)" }
                  elseif ($comp -eq '.NET 3.5') { $Equipo.NivelNET35 }
                  elseif ($comp -like 'SQL *') { $in = $comp -replace '^SQL\s+\d{4}\s+', ''; (@($Equipo.SQL | Where-Object { $_.Instancia -ieq $in }) | Select-Object -First 1).Version }
                  else { $Equipo.NivelNET4 }
        if (-not $actual -or $actual -lt (ConvertTo-PGVersion $obj)) { "$comp $actual (target $obj)" }
    }
}

# Compares the services of the server with those of the restore point. Returns Estado (OK, SERVICES DOWN or SERVICES UNKNOWN) and Detalle.
function Test-PGServicios {
    param([string]$Servidor, [string]$DNS, [string]$Plan, $Config)
    $val = Get-PGValidacionConfig $Config
    if (-not $val.Servicios -and -not $val.Salud) { return [pscustomobject]@{ Estado = 'OK'; Detalle = 'services not compared (turned off in Validacion)' } }
    $punto = Get-PGPunto $Plan
    try { $hay = Test-Path -LiteralPath (Join-Path (Join-Path (Get-PGRutaRemota $DNS) '_restore') "restore_$punto.json") } catch { $hay = $false }
    if (-not $hay) { return [pscustomobject]@{ Estado = 'OK'; Detalle = 'services not compared: there is no restore point of this plan on the server' } }
    $job = '{0}_{1:yyyyMMddHHmmss}' -f $Servidor, (Get-Date)
    $j = New-PGJobRemoto -Servidor $Servidor -DNS $DNS -Job $job -Config $Config -Contenido @{ Modo = 'Check'; Origen = 'Server'; Punto = $punto; Pasos = @()
        Validacion = (Get-PGValidacionJob $Servidor $Config) }
    if ($j.Estado) { return [pscustomobject]@{ Estado = 'SERVICES UNKNOWN'; Detalle = "the services could not be compared: $($j.Estado) $($j.Detalle)" } }
    $e = Wait-PGJobCorto $Servidor $DNS $job ($val.EsperaMin + 10)
    # Before and after of each check, for the report.
    try {
        $f = Join-Path (Get-PGRutaRemota $DNS $job) 'salud.json'
        if (Test-Path -LiteralPath $f) {
            $dir = Join-Path (Join-Path $script:Raiz 'Data') 'health'; New-Item $dir -ItemType Directory -Force | Out-Null
            Copy-Item -LiteralPath $f (Join-Path $dir "$Servidor.json") -Force
        }
    }
    catch { Write-PGLog "${Servidor}: the before/after of the checks could not be saved: $($_.Exception.Message)" 'WARN' }
    Save-PGLogRemoto $Servidor $DNS $job
    Remove-PGTrabajoRemoto $DNS $job
    if ($e -and $e.Estado -in 'OK', 'SERVICES DOWN') { return [pscustomobject]@{ Estado = $e.Estado; Detalle = [string]$e.Mensaje } }
    [pscustomobject]@{ Estado = 'SERVICES UNKNOWN'; Detalle = "the services could not be compared: $(if ($e) { "$($e.Estado) $($e.Mensaje)" } else { 'the server did not answer' })" }
}

# Checks before installing: launches them on all the servers at once and returns what already fails (Servidor, Nombre, Valor).
# It changes nothing on them. A server that cannot be checked is only reported: the installation does its own checks later.
function Get-PGFallasPrevias {
    param($Servidores, $Config)
    if (-not (Get-PGValidacionConfig $Config).Salud) { return }
    [void]@(Get-PGPruebasPropias '')
    $jobs = @(); $lista = @($Servidores); $k = 0
    foreach ($s in $lista) {
        $k++
        if (-not (Test-PGNombreServidor $s.Servidor) -or -not (Test-PGDNSValido $s.DNS)) { continue }
        Write-PGLog "[$k/$($lista.Count)] $($s.Servidor): checking what works before installing..."
        $job = '{0}_{1:yyyyMMddHHmmss}' -f $s.Servidor, (Get-Date)
        $j = New-PGJobRemoto -Servidor $s.Servidor -DNS $s.DNS -Job $job -Config $Config -Contenido @{ Modo = 'Health'; Origen = 'Server'; Pasos = @(); Validacion = (Get-PGValidacionJob $s.Servidor $Config) }
        if ($j.Estado) { Write-PGLog "$($s.Servidor): could not be checked before installing ($($j.Estado) $($j.Detalle))" 'WARN'; continue }
        $jobs += [pscustomobject]@{ S = $s; Job = $job }
    }
    foreach ($x in $jobs) {
        $e = Wait-PGJobCorto $x.S.Servidor $x.S.DNS $x.Job 10
        try {
            if (-not $e -or $e.Estado -ne 'OK') { Write-PGLog "$($x.S.Servidor): could not be checked before installing. $(if ($e) { $e.Mensaje } else { 'No answer' })" 'WARN'; continue }
            $h = Get-Content -LiteralPath (Join-Path (Get-PGRutaRemota $x.S.DNS $x.Job) 'salud.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            $malas = @($h.Pruebas | Where-Object { $_ -and -not $_.Ok -and -not $_.Normal })
            Send-PGEvento 'previa' @{ Servidor = [string]$x.S.Servidor; Total = @($h.Pruebas | Where-Object { $_ }).Count; Malas = @($malas | ForEach-Object { "$($_.Nombre): $($_.Valor)" }) }
            Write-PGLog "$($x.S.Servidor): $(@($h.Pruebas).Count) checks, $(if ($malas.Count) { "$($malas.Count) already failing" } else { 'all correct' })" $(if ($malas.Count) { 'WARN' } else { 'INFO' })
            foreach ($m in $malas) { [pscustomobject]@{ Servidor = $x.S.Servidor; Nombre = [string]$m.Nombre; Valor = [string]$m.Valor } }
        }
        catch { Write-PGLog "$($x.S.Servidor): could not be checked before installing. $($_.Exception.Message)" 'WARN' }
        finally { Remove-PGTrabajoRemoto $x.S.DNS $x.Job }
    }
}

# Why a scheduled reboot did not happen (last line of reboot.log on the server), if it left a reason.
function Get-PGMotivoNoReinicio {
    param([string]$DNS, $Desde)
    try {
        $l = Get-Content -LiteralPath (Join-Path (Join-Path (Get-PGRutaRemota $DNS) '_reboot') 'reboot.log') -Tail 1 -ErrorAction Stop
        if ($l -match '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) NOT REBOOTED: (.+)$' -and [datetime]$Matches[1] -gt [datetime]$Desde) { return " The scheduled reboot of $($Matches[1]) was not done: $($Matches[2])." }
    }
    catch { }
    ''
}

# Takes the rows of a rolled back server out of the approval, so that installing the ring again does not put the patch back.
function Set-PGNoAprobado {
    param([string]$NombrePlan, [string]$Servidor, [string]$Nota)
    $ruta = Join-Path (Join-Path $script:Raiz 'Plans') $NombrePlan
    if (-not (Test-Path -LiteralPath $ruta)) { return }
    $filas = @(Import-PGCsv $ruta)
    foreach ($f in $filas) {
        if (-not $f.PSObject.Properties['Nota']) { $f | Add-Member -NotePropertyName Nota -NotePropertyValue '' }
        if ($f.Servidor -eq $Servidor -and $f.Componente -notlike 'SQL *') { $f.Aprobar = 'NO'; $f.Nota = ("$Nota " + $f.Nota).Trim() }
    }
    $filas | Export-PGCsv $ruta
}

function Test-PGPlan {
    param([string]$Plan, $Config, [switch]$Todos, [string[]]$Servidor)
    $pendientes = @(Get-PGPorVerificar -Plan $Plan -Todos:$Todos | Where-Object { -not $Servidor -or $Servidor -contains $_.Servidor })
    if (-not $pendientes.Count) { Write-PGLog 'Nothing to verify in this plan'; return }
    $actual = if ($Plan) { Split-Path $Plan -Leaf } else { '' }

    $ir = 0
    foreach ($reg in $pendientes) {
        $ir++
        if (Test-PGParar) { Write-PGLog 'Verification stopped: the rest stays pending' 'WARN'; break }
        Write-PGLog "[$ir/$($pendientes.Count)] Verifying $($reg.Servidor)...$(if ($reg.Plan -ne $actual) { " (from an earlier plan: $($reg.Plan))" })"
        try {
            $remoto = Get-PGEstadoRemoto $reg.DNS $reg.Job
            # If nobody waited for the installation, its log has not been brought yet and would be lost with the job.
            if ($remoto -and $remoto.Estado -ne 'IN PROGRESS' -and -not (Test-Path -LiteralPath (Join-Path $script:Raiz "Logs\Install_$($reg.Servidor)_$($reg.Job).log"))) { Save-PGLogRemoto $reg.Servidor $reg.DNS $reg.Job }
            $eq = Get-PGInventarioEquipo ([pscustomobject]@{ Nombre = $reg.Servidor; DNS = $reg.DNS; EsDC = $false })
            if (-not $eq.Build -or $eq.Error) { Write-PGLog "$($reg.Servidor): no access yet. $($eq.Error)" 'WARN'; continue }
            $reinicio = $eq.UltimoArranque -and $eq.UltimoArranque -gt [datetime]$reg.Inicio
            if ($reinicio) { Remove-PGReinicioPasado $reg.Servidor }
            if (-not $remoto) {
                # The job folder may have been deleted on the server: then the inventory decides. If it is there but cannot be read, it is tried later.
                if (Test-Path -LiteralPath (Get-PGRutaRemota $reg.DNS $reg.Job)) { Write-PGLog "$($reg.Servidor): could not read estado.json" 'WARN'; continue }
                Write-PGLog "$($reg.Servidor): the job folder no longer exists on the server; it is verified with the inventory. If Windows Update was paused, check its NoAutoUpdate policy" 'WARN'
                $remoto = [pscustomobject]@{ Estado = 'REBOOT'; Mensaje = 'The job folder was deleted on the server'; Reinicio = $false }
            }

            if ($remoto.Estado -eq 'IN PROGRESS') {
                if ($reinicio) { Set-PGEstado $reg 'INTERRUPTED' "It rebooted in the middle of the installation ($($remoto.Mensaje))"; Restore-PGWindowsUpdate $reg.DNS }
                else { Write-PGLog "$($reg.Servidor): still installing. $($remoto.Mensaje)" }
                continue
            }
            $sinReiniciar = $eq.ReinicioPendiente -or ($eq.UltimoArranque -and -not $reinicio)
            if ($remoto.Estado -eq 'FAILED' -and $remoto.Reinicio) {
                if ($sinReiniciar) { Set-PGEstado $reg 'FAILED REBOOT' "$($remoto.Mensaje).$(Get-PGMotivoNoReinicio $reg.DNS $reg.Inicio)"; continue }
                Restore-PGWindowsUpdate $reg.DNS
                Set-PGEstado $reg 'FAILED' "Already rebooted. Install again. $($remoto.Mensaje)"; continue
            }
            if ($remoto.Estado -in 'FAILED', 'ABORTED') { Set-PGEstado $reg $remoto.Estado $remoto.Mensaje; continue }
            if (($remoto.Estado -in 'REBOOT', 'PRE-REBOOT') -and $sinReiniciar) {
                Set-PGEstado $reg 'REBOOT PENDING' "Reboot and verify again.$(Get-PGMotivoNoReinicio $reg.DNS $reg.Inicio) $($remoto.Mensaje)"; continue
            }
            if ($remoto.Estado -eq 'PRE-REBOOT') {
                # The first patch is in: what worked must still work before going on with the next one.
                $sv = Test-PGServicios $reg.Servidor $reg.DNS $reg.Plan $Config
                if ($sv.Estado -eq 'SERVICES DOWN') { Set-PGEstado $reg 'SERVICES DOWN' "Build $($eq.Build).$($eq.UBR) is correct, but $($sv.Detalle)$script:FaltaMas"; continue }
                Write-PGLog "$($reg.Servidor): $($sv.Detalle)"
                # Windows Update stays paused until the rest is installed.
                Set-PGEstado $reg 'READY TO CONTINUE' "Reboot done. Install this server again: $($remoto.Mensaje)"; continue
            }

            if ($reg.Origen -eq 'Rollback') {
                Restore-PGWindowsUpdate $reg.DNS
                $obj = ConvertTo-PGVersion (($reg.Objetivos -split '=')[-1])
                if ($obj -and $eq.UBR -gt $obj.Revision) { Set-PGEstado $reg 'FAILED' "Rollback not effective: the build is still $($eq.Build).$($eq.UBR) (expected $($obj.Build).$($obj.Revision))"; continue }
                $sv = Test-PGServicios $reg.Servidor $reg.DNS $reg.Plan $Config
                Set-PGNoAprobado $reg.Plan $reg.Servidor '[Rolled back]'
                Remove-PGTrabajoRemoto $reg.DNS $reg.Job
                Set-PGEstado $reg 'ROLLED BACK' "Build $($eq.Build).$($eq.UBR). Its rows are now NO in the plan. $($sv.Detalle)"
                continue
            }

            $falta = @(Get-PGNoAlcanzado $eq $reg.Objetivos)
            if ($falta.Count) {
                # Frees the server to retry: a prerequisite with a reboot or a rolled-back installation.
                Restore-PGWindowsUpdate $reg.DNS
                Set-PGEstado $reg 'NOT REACHED' ("$($falta -join ', '). Install again; if it failed on reboot (0x800f0840), check that the server is clean")
            }
            else {
                Restore-PGWindowsUpdate $reg.DNS
                # The patch is in: now, that the server still does its job.
                $sv = Test-PGServicios $reg.Servidor $reg.DNS $reg.Plan $Config
                if ($sv.Estado -ne 'OK') { Set-PGEstado $reg $sv.Estado "Build $($eq.Build).$($eq.UBR) is correct, but $($sv.Detalle)"; continue }
                Remove-PGTrabajoRemoto $reg.DNS $reg.Job
                Remove-PGPaquetesRemotos $reg.DNS
                Set-PGEstado $reg 'VERIFIED' "Build $($eq.Build).$($eq.UBR). $($sv.Detalle)"
            }
        }
        catch { Write-PGLog "$($reg.Servidor): $($_.Exception.Message)" 'ERROR' }
    }
    Show-PGAlertaReinicio $Plan -Todos:$Todos
}

# Servers with the patch correct but with services stopped (or that could not be compared).
function Get-PGServiciosCaidos { param([string]$Plan) @(Get-PGPorVerificar -Plan $Plan -Todos | Where-Object { $_.Estado -in 'SERVICES DOWN', 'SERVICES UNKNOWN' }) }

# You reviewed those services and accept the server as it is.
function Confirm-PGServicios {
    param([string[]]$Servidores)
    foreach ($reg in @(Get-PGServiciosCaidos | Where-Object { $Servidores -contains $_.Servidor })) {
        if ([string]$reg.Detalle -like "*$script:FaltaMas") { Set-PGEstado $reg 'READY TO CONTINUE' "Accepted by hand by $env:USERNAME. Install this server again: more patches remain"; continue }
        Remove-PGTrabajoRemoto $reg.DNS $reg.Job
        Remove-PGPaquetesRemotos $reg.DNS
        Set-PGEstado $reg 'VERIFIED' "Accepted by hand by $env:USERNAME. $($reg.Detalle)"
    }
}

#endregion

#region Rollback ------------------------------------------------------------------

# Servers that can be rolled back: their last installation left a restore point.
function Get-PGRollbackInfo {
    foreach ($g in @(Get-PGEstado | Group-Object Servidor | Sort-Object Name)) {
        $u = $g.Group | Sort-Object Inicio, Job | Select-Object -Last 1
        if ($u.Estado -in 'ROLLED BACK', 'ROLLBACK DONE', 'DID NOT START', 'LAUNCHED') { continue }
        $u
    }
}

# What the restore point of a server says: build before, packages that would be removed. $null if there is none.
function Get-PGPuntoRemoto {
    param([string]$DNS, [string]$Plan)
    try {
        $r = Join-Path (Join-Path (Get-PGRutaRemota $DNS) '_restore') "restore_$(Get-PGPunto $Plan).json"
        if (-not (Test-Path -LiteralPath $r)) { return $null }
        Get-Content -LiteralPath $r -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    catch { $null }
}

# Launches the rollback on those servers (one at a time) and waits. It never reboots: the reboot is scheduled afterwards (option T).
function Invoke-PGRollback {
    param($Registros, $Config)
    $lista = @($Registros); $n = 0
    foreach ($u in $lista) {
        $n++
        Write-PGLog "[$n/$($lista.Count)] Rollback of $($u.Servidor): live check..."
        try {
            if (-not (Test-PGNombreServidor $u.Servidor) -or -not (Test-PGDNSValido $u.DNS)) { throw 'invalid name' }
            $pt = Get-PGPuntoRemoto $u.DNS $u.Plan
            if (-not $pt) { throw 'there is no restore point of that plan on the server' }
            $eq = Get-PGInventarioEquipo ([pscustomobject]@{ Nombre = $u.Servidor; DNS = $u.DNS; EsDC = $false })
            if (-not $eq.Build -or $eq.Error) { throw "no access. $($eq.Error)" }
            if ($eq.ReinicioPendiente) { throw 'it has a pending reboot. Reboot first and then roll back' }
            $act = Get-PGTrabajoActivo $u.DNS $eq.UltimoArranque
            if ($act) { throw "something is being installed on it ($($act.Mensaje))" }
            Remove-PGTrabajoRemoto $u.DNS $u.Job
            $job = '{0}_{1:yyyyMMddHHmmss}' -f $u.Servidor, (Get-Date)
            $reg = [pscustomobject]@{ Plan = $u.Plan; Servidor = $u.Servidor; DNS = $u.DNS; Anillo = $u.Anillo; Job = $job; Inicio = (Get-Date -Format s)
                Objetivos = "Windows=10.0.$($pt.Build).$($pt.UBR)"; Origen = 'Rollback'; Estado = ''; Detalle = '' }
            $j = New-PGJobRemoto -Servidor $u.Servidor -DNS $u.DNS -Job $job -Config $Config -Contenido @{ Modo = 'Rollback'; Origen = 'Rollback'; Punto = (Get-PGPunto $u.Plan); Pasos = @() }
            if ($j.Estado) { Set-PGEstado $reg $j.Estado $j.Detalle; continue }
            Set-PGEstado $reg 'LAUNCHED' 'Rollback started'
            Wait-PGTrabajos @($reg) $Config 'Rolling back. Live progress:'
        }
        catch { Write-PGLog "$($u.Servidor): not rolled back, $($_.Exception.Message)" 'WARN' }
    }
    Show-PGAlertaReinicio -Todos
}

#endregion

Export-ModuleMember -Function Get-PGEspera, Set-PGEspera, Test-PGEspera, Get-PGComandoAbrir, Open-PGPorHyperV, Open-PGAcceso, New-PGGpo, Remove-PGGpo, Get-PGGpo, Set-PGFirewallTareas, Get-PGFirewallAbiertos, Clear-PGEspacio, Get-PGUltimoAlcance, Show-PGAnalisis, Initialize-PGInstalacion, New-PGPlan, Get-PGUltimoPlan, Get-PGAprobados, Get-PGPasos, Test-PGOferta, Set-PGAprobacionAuto, Show-PGResumenAnillos, Get-PGManuales, Get-PGManualesInfo, Get-PGNoManualesInfo, Move-PGAManual, Test-PGObjetivoSospechoso, Get-PGPorContinuar, Resume-PGPlan, Get-PGFilasInstalables, Get-PGPaquetesNecesarios, Invoke-PGDescargaPaquetes,
    Get-PGEstado, Install-PGPlan, Test-PGPlan, Restore-PGWindowsUpdate, Show-PGAlertaReinicio, Test-PGDNSValido, Get-PGReinicioPendiente, Convert-PGFechaHora, Get-PGReinicios, New-PGTareaReinicio, Remove-PGTareaReinicio, Get-PGFallidos, Get-PGDiferidos, Set-PGDiferido,
    Get-PGPorVerificar, Get-PGServiciosCaidos, Confirm-PGServicios, Get-PGRollbackInfo, Get-PGPuntoRemoto, Invoke-PGRollback, Get-PGValidacionConfig, Get-PGUltimoRegistro, Get-PGTablero,
    Get-PGFallasPrevias, Get-PGPruebasPropias, Get-PGBloqueoAnillo, Test-PGReinicioLocal, Test-PGEsEstaMaquina, Get-PGHostFisico, Get-PGOrdenReinicio, Send-PGReinicio, Invoke-PGReinicioAhora, Get-PGFilasInstalables, Get-PGEstadoRemoto, Get-PGRutaRemota, Get-PGPunto, Get-PGRolManual
