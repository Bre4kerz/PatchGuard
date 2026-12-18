#requires -Version 5.1
<#
    PatchGuard - Phase 3: plan with approval, packages, ring-based installation and verification.
    Uses the functions of PatchGuard.psm1. Does not reboot servers.
#>
$script:Raiz = $PSScriptRoot
# Download and cache of .msu/.cab packages (installation from the PatchGuard server).
Import-Module (Join-Path $PSScriptRoot 'PatchGuard.Packages.psm1') -Force -Global -DisableNameChecking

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
    # They are patched with their own care (maintenance mode, farm, federation): always by hand.
    if ($Equipo.Exchange) { $r += 'Exchange' }
    if ($Equipo.SharePoint) { $r += 'SharePoint' }
    if ($Equipo.ADFS) { $r += 'AD FS' }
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

    $resumen = foreach ($rol in 'IIS', 'ASP.NET', 'SQL', 'Hyper-V', 'DC', 'Exchange', 'SharePoint', 'AD FS', 'DNS', 'RRAS', 'iSCSI', 'OpenSSH', 'No special role') {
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
    param([string]$Plan, $Config, [switch]$Aplicar)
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
    $nivel = if ($Estado -in 'FAILED', 'ABORTED', 'DID NOT START', 'NOT REACHED', 'INTERRUPTED', 'NO RESULT', 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING', 'READY TO CONTINUE') { 'WARN' } else { 'INFO' }
    Write-PGLog "$($Registro.Servidor): $Estado $Detalle" $nivel
}

function Get-PGRegistro {
    param([string]$Plan, [string]$Servidor)
    @(Get-PGEstado | Where-Object { $_.Plan -eq $Plan -and $_.Servidor -eq $Servidor } | Sort-Object Inicio) | Select-Object -Last 1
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
        if ($reg -and $reg.Estado -in 'FAILED', 'DID NOT START', 'ABORTED', 'INTERRUPTED', 'NOT REACHED') {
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
    param([string]$Plan)
    if (-not $Plan) { return }
    $nombre = Split-Path $Plan -Leaf
    $ultimos = foreach ($g in @(Get-PGEstado | Where-Object { $_.Plan -eq $nombre } | Group-Object Servidor)) {
        $g.Group | Sort-Object Inicio | Select-Object -Last 1
    }
    @($ultimos | Where-Object { $_.Estado -in 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING' })
}

function Show-PGAlertaReinicio {
    param([string]$Plan)
    $r = @(Get-PGReinicioPendiente $Plan)
    if (-not $r.Count) { return }
    $linea = '=' * 78
    Write-Host ''
    Write-Host $linea -ForegroundColor Red
    Write-Host ' REBOOT REQUIRED: do not install another patch on these servers until they are rebooted' -ForegroundColor Red
    Write-Host ' (installing on top of a pending one can fail on reboot, e.g. 0x800f0840)' -ForegroundColor Red
    Write-Host $linea -ForegroundColor Red
    foreach ($x in $r) {
        $motivo = if ($x.Estado -eq 'PRE-REBOOT') { 'More patches remain to be installed after the reboot' } else { 'Reboot when finished' }
        Write-Host (' {0,-14} {1}' -f $x.Servidor, $motivo) -ForegroundColor Yellow
        Write-Host ('                {0}' -f $x.Detalle) -ForegroundColor Gray
    }
    Write-Host ' Reboot them in your window: option T schedules a reboot task (you choose date, time and servers).' -ForegroundColor Cyan
    Write-Host ' After rebooting: option 7 (Verify). If patches are missing, install the ring again.' -ForegroundColor Cyan
    Write-Host $linea -ForegroundColor Red
    Write-Host ''
}

#region Scheduled reboots --------------------------------------------------------
# A reboot is never launched by PatchGuard by itself: it is only a task that YOU create for a date and time you choose.
# It uses a one-time task on the server (SYSTEM) that runs shutdown.exe with a 2-minute warning (shutdown /a cancels it).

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
    param([datetime]$Cuando)
    $ini = $Cuando.ToString('yyyy-MM-ddTHH:mm:00')
    $fin = $Cuando.AddHours(1).ToString('yyyy-MM-ddTHH:mm:00')
    $args2 = '/r /t 120 /c &quot;PatchGuard: scheduled reboot after patching&quot; /d p:2:17'
@"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>PatchGuard: scheduled reboot after patching (created by hand, one time)</Description></RegistrationInfo>
  <Triggers><TimeTrigger><StartBoundary>$ini</StartBoundary><EndBoundary>$fin</EndBoundary><Enabled>true</Enabled></TimeTrigger></Triggers>
  <Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries><StopIfGoingOnBatteries>false</StopIfGoingOnBatteries><StartWhenAvailable>false</StartWhenAvailable><ExecutionTimeLimit>PT10M</ExecutionTimeLimit><DeleteExpiredTaskAfter>P1D</DeleteExpiredTaskAfter><Enabled>true</Enabled></Settings>
  <Actions Context="Author"><Exec><Command>shutdown.exe</Command><Arguments>$args2</Arguments></Exec></Actions>
</Task>
"@
}

function Get-PGReinicios {
    $ruta = Join-Path (Join-Path $script:Raiz 'Data') 'reboots.csv'
    if (Test-Path $ruta) { @(Import-PGCsv $ruta) }
}

# Creates (or replaces) the reboot task on one server and checks that it really exists. Returns Ok and Detail.
function New-PGTareaReinicio {
    param([string]$Servidor, [string]$DNS, [datetime]$Cuando, [string]$Plan = '')
    if (-not (Test-PGDNSValido $DNS)) { return [pscustomobject]@{ Ok = $false; Detalle = "Invalid DNS name: '$DNS'" } }
    if ($Cuando -le (Get-Date).AddMinutes(1)) { return [pscustomobject]@{ Ok = $false; Detalle = 'The date and time must be in the future' } }
    $xml = Join-Path ([IO.Path]::GetTempPath()) ('pg_reboot_{0}.xml' -f [guid]::NewGuid().ToString('N'))
    try {
        Set-Content -LiteralPath $xml -Value (Get-PGXmlReinicio $Cuando) -Encoding Unicode
        $c = Invoke-PGSchtasks '/Create', '/S', $DNS, '/TN', $script:TareaReinicio, '/XML', $xml, '/F'
        if ($c.Codigo -ne 0) { return [pscustomobject]@{ Ok = $false; Detalle = "schtasks /Create: $($c.Salida)" } }
        $q = Invoke-PGSchtasks '/Query', '/S', $DNS, '/TN', $script:TareaReinicio, '/FO', 'LIST'
        if ($q.Codigo -ne 0) { return [pscustomobject]@{ Ok = $false; Detalle = "The task was created but could not be read back: $($q.Salida)" } }
    }
    finally { Remove-Item -LiteralPath $xml -Force -ErrorAction SilentlyContinue }
    $otros = @(Get-PGReinicios | Where-Object { $_.Servidor -ne $Servidor })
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
    if ($Job) {
        if (-not (Test-PGJobValido $Job)) { throw "Invalid job name: '$Job'" }
        "$base\$Job"
    }
    else { $base }
}

# SYSTEM and Administrators only: what is here runs as SYSTEM.
function Protect-PGCarpeta {
    param([string]$Ruta)
    if (Test-Path -LiteralPath $Ruta) {
        if ((Get-Item -LiteralPath $Ruta -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "$Ruta is a link (reparse point). Check it before continuing." }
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
    $ErrorActionPreference = 'Continue'
    $salida = & schtasks.exe @Argumentos 2>&1
    [pscustomobject]@{ Codigo = $LASTEXITCODE; Salida = ($salida | Out-String).Trim() }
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
        if ($previo -and $previo.Estado -in 'LAUNCHED', 'NO RESULT', 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING', 'INSTALLED', 'VERIFIED') {
            Write-PGLog "$($f.Servidor): skipped, already in $($previo.Estado)"; return
        }
    }

    $origen = if ($Origen) { $Origen } elseif ($Config.Instalacion.Origen) { [string]$Config.Instalacion.Origen } else { 'Server' }
    if ($origen -notin 'Server', 'MicrosoftUpdate', 'Packages') { throw "Instalacion.Origen must be 'Server', 'MicrosoftUpdate' or 'Packages' (it says '$origen')" }

    # Live check: the plan may be stale.
    $eq = Get-PGInventarioEquipo ([pscustomobject]@{ Nombre = $f.Servidor; DNS = $f.DNS; EsDC = ($f.Rol -match '\bDC\b') })
    if (-not $eq.Build -or $eq.Error) { Write-PGLog "$($f.Servidor): skipped, incomplete inventory. $($eq.Error)" 'WARN'; return }
    if ($eq.Build -ne $f.Build) { Write-PGLog "$($f.Servidor): skipped, the build is no longer $($f.Build)" 'WARN'; return }
    if (-not $Buscar) {
        $rol = Get-PGRolManual $eq
        if ($rol -and $f.Anillo -ne 'MANUAL') { Write-PGLog "$($f.Servidor): skipped, it is $rol and goes in MANUAL" 'WARN'; return }
        if ($eq.ReinicioPendiente) { Write-PGLog "$($f.Servidor): skipped, it has a pending reboot. Reboot before installing another patch" 'WARN'; return }
    }

    $pasos = @(Get-PGPasos $Filas)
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
    try {
        Protect-PGCarpeta (Get-PGRutaRemota $f.DNS)
        $dir = Get-PGRutaRemota $f.DNS $job
        Protect-PGCarpeta $dir
        Copy-Item (Join-Path $script:Raiz 'Install-Local.ps1') $dir -ErrorAction Stop
        if (@($pasos | Where-Object { $_.Origenes -or $_.Origen }).Count) {
            # Fixed package folder per server (not inside the job): a package that is already complete is not copied again,
            # and a half-copied one (interrupted copy, closed window) continues from where it stopped. Install-Local.ps1 looks here too.
            $dp = Join-Path (Get-PGRutaRemota $f.DNS) '_packages'
            Protect-PGCarpeta $dp
            foreach ($a in @($pasos | ForEach-Object { if ($_.Origenes) { $_.Origenes } else { $_.Origen } } | Select-Object -Unique)) {
                $destino = Join-Path $dp (Split-Path $a -Leaf)
                $c = Copy-PGConAvance -Origen $a -Destino $destino -Etiqueta $f.Servidor -Reusar
                if ($c.Omitido) { Write-PGLog ("{0}: {1} is already on the server ({2:N0} MB), copy skipped" -f $f.Servidor, (Split-Path $a -Leaf), $c.MB) }
                elseif ($c.DesdeMB -gt 0) { Write-PGLog ("{0}: copied {1} ({2:N0} MB in {3} s, resumed from {4:N0} MB)" -f $f.Servidor, (Split-Path $a -Leaf), $c.MB, $c.Seg, $c.DesdeMB) }
                else { Write-PGLog ("{0}: copied {1} ({2:N0} MB in {3} s)" -f $f.Servidor, (Split-Path $a -Leaf), $c.MB, $c.Seg) }
            }
        }
        @{ Modo = $(if ($Buscar) { 'Search' } else { 'Install' }); Origen = $origen
            EspacioMinimoGB = [int]$Config.Instalacion.EspacioMinimoGB
            Pasos = @($pasos | Select-Object KBs, Etiqueta, SiUBRMenorQue, ReiniciarAntesDeSeguir, Familia, UBRObjetivo, Paquete, Alternativas, Instancias, SQLObjetivo)
        } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $dir 'trabajo.json') -Encoding UTF8

        $tn = "PatchGuard_$job"
        $tr = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\PatchGuard\$job\Install-Local.ps1"
        # /ST 00:00 has already passed: the task does not fire by itself, only with /Run.
        $c = Invoke-PGSchtasks '/Create', '/S', $f.DNS, '/TN', $tn, '/TR', $tr, '/SC', 'ONCE', '/ST', '00:00', '/RU', 'SYSTEM', '/RL', 'HIGHEST', '/F'
        if ($c.Codigo -ne 0) { throw "schtasks /Create: $($c.Salida)" }
        $c = Invoke-PGSchtasks '/Run', '/S', $f.DNS, '/TN', $tn
        if ($c.Codigo -ne 0) { throw "schtasks /Run: $($c.Salida)" }
    }
    catch {
        Remove-PGTrabajoRemoto $f.DNS $job
        & $guardar 'FAILED' $_.Exception.Message
        return
    }

    # schtasks can say SUCCESS without running: it only counts if the script wrote estado.json.
    $limite = (Get-Date).AddSeconds([int]$Config.Instalacion.TimeoutArranqueSeg)
    $arranco = $false
    $t0 = Get-Date
    do {
        if (Get-PGEstadoRemoto $f.DNS $job) { $arranco = $true; break }
        Write-PGAvance ('   {0}: waiting for the task to start on the server  {1}' -f $f.Servidor, (Format-PGReloj ((Get-Date) - $t0)))
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $limite)
    Write-PGAvance -Fin

    if (-not $arranco) {
        $q = Invoke-PGSchtasks '/Query', '/S', $f.DNS, '/TN', "PatchGuard_$job", '/V', '/FO', 'LIST'
        Write-PGLog $q.Salida 'WARN'
        Remove-PGTrabajoRemoto $f.DNS $job
        & $guardar 'DID NOT START' 'The task did not write estado.json; it was deleted'
        return
    }
    & $guardar 'LAUNCHED' 'The task started'

    if ($Buscar) {
        $fin = (Get-Date).AddMinutes(10)
        $t1 = Get-Date; $tick = 0
        do {
            $e = Get-PGEstadoRemoto $f.DNS $job
            if ($e -and $e.Estado -ne 'IN PROGRESS') { break }
            $tick++
            $msg = if ($e) { [string]$e.Mensaje } else { 'waiting for the server to answer' }
            $bar = if ($e -and $e.Progreso -is [ValueType]) { (Get-PGBarra $e.Progreso) + ' ' } else { '' }
            Write-PGAvance ('   {0} [{1}] {2}  {3}{4}' -f $f.Servidor, '|/-\'[$tick % 4], (Format-PGReloj ((Get-Date) - $t1)), $bar, $msg)
            Start-Sleep -Seconds 2
        } while ((Get-Date) -lt $fin)
        Write-PGAvance -Fin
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
    param($Registros, $Config)
    $pend = @($Registros)
    $todos = @($Registros)
    $limite = (Get-Date).AddMinutes([int]$Config.Instalacion.TimeoutInstalacionMin)
    Write-Host ''
    Write-Host ' Installing. Live progress (download and installation can take several minutes):' -ForegroundColor Cyan
    $panel = New-PGPanel $todos
    $final = @{}
    $ultimo = @{}
    $inicio = Get-Date
    while ($pend.Count -and (Get-Date) -lt $limite) {
        $siguen = @()
        foreach ($reg in $pend) {
            $e = Get-PGEstadoRemoto $reg.DNS $reg.Job
            if ($e) { $ultimo[$reg.Job] = $e }
            if (-not $e -or $e.Estado -eq 'IN PROGRESS') { $siguen += $reg; continue }
            $final[$reg.Job] = $e
        }
        $lineas = @(foreach ($reg in $todos) { Format-PGLineaPanel $reg.Servidor $ultimo[$reg.Job] $inicio $panel.Tick })
        Update-PGPanel $panel $lineas
        $pend = $siguen
        if ($pend.Count) { Start-Sleep -Seconds 2 }
    }
    # Records are saved at the end so the panel is not messed up.
    foreach ($reg in $todos) {
        if ($final.ContainsKey($reg.Job)) {
            $e = $final[$reg.Job]
            $cod = (@($e.Codigos) -join '; ')
            $det = if (-not $cod -or "$($e.Mensaje)".Contains($cod)) { "$($e.Mensaje)" } else { "$($e.Mensaje) [$cod]" }
            Save-PGLogRemoto $reg.Servidor $reg.DNS $reg.Job
            switch ($e.Estado) {
                'OK'       { Set-PGEstado $reg 'INSTALLED' $det }
                'REBOOT'   { Set-PGEstado $reg 'REBOOT' $det }
                default    { Set-PGEstado $reg $e.Estado $det }
            }
        }
        else { Set-PGEstado $reg 'NO RESULT' 'It may still be installing. Use Verify later' }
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

    $lanzados = @()
    $grupos = @($filas | Group-Object Servidor); $ig = 0
    foreach ($g in $grupos) {
        $ig++
        if ($grupos.Count -gt 1 -or -not $Simular) { Write-PGLog "[$ig/$($grupos.Count)] Preparing $($g.Name) (live check and copy)..." }
        try { $lanzados += @(Start-PGTrabajo -Filas $g.Group -Plan $Plan -Config $Config -Simular:$Simular -Origen $Origen) }
        catch { Write-PGLog "$($g.Name): $($_.Exception.Message)" 'ERROR' }
    }
    if ($lanzados.Count) { Wait-PGTrabajos $lanzados $Config }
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
    param([string]$Plan, $Config)
    $filas = @(Get-PGAprobados $Plan)
    if (-not $filas.Count) { throw 'There are no rows with Approve = YES.' }
    $grupos = @($filas | Group-Object Servidor); $ig = 0
    foreach ($g in $grupos) {
        $ig++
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
        $actual = if ($comp -eq 'Windows') { ConvertTo-PGVersion "10.0.$($Equipo.Build).$($Equipo.UBR)" }
                  elseif ($comp -eq '.NET 3.5') { $Equipo.NivelNET35 }
                  elseif ($comp -like 'SQL *') { $in = $comp -replace '^SQL\s+\d{4}\s+', ''; (@($Equipo.SQL | Where-Object { $_.Instancia -ieq $in }) | Select-Object -First 1).Version }
                  else { $Equipo.NivelNET4 }
        if (-not $actual -or $actual -lt (ConvertTo-PGVersion $obj)) { "$comp $actual (target $obj)" }
    }
}

function Test-PGPlan {
    param([string]$Plan, $Config)
    $nombre = Split-Path $Plan -Leaf
    $pendientes = @(Get-PGEstado | Where-Object { $_.Plan -eq $nombre -and $_.Estado -in 'LAUNCHED', 'NO RESULT', 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING', 'INSTALLED', 'NOT REACHED' })
    if (-not $pendientes.Count) { Write-PGLog 'Nothing to verify in this plan'; return }

    $ir = 0
    foreach ($reg in $pendientes) {
        $ir++
        Write-PGLog "[$ir/$($pendientes.Count)] Verifying $($reg.Servidor)..."
        try {
            $remoto = Get-PGEstadoRemoto $reg.DNS $reg.Job
            $eq = Get-PGInventarioEquipo ([pscustomobject]@{ Nombre = $reg.Servidor; DNS = $reg.DNS; EsDC = $false })
            if (-not $eq.Build -or $eq.Error) { Write-PGLog "$($reg.Servidor): no access yet. $($eq.Error)" 'WARN'; continue }
            if (-not $remoto) { Write-PGLog "$($reg.Servidor): could not read estado.json" 'WARN'; continue }
            $reinicio = $eq.UltimoArranque -and $eq.UltimoArranque -gt [datetime]$reg.Inicio

            if ($remoto.Estado -eq 'IN PROGRESS') {
                if ($reinicio) { Set-PGEstado $reg 'INTERRUPTED' "It rebooted in the middle of the installation ($($remoto.Mensaje))"; Restore-PGWindowsUpdate $reg.DNS }
                else { Write-PGLog "$($reg.Servidor): still installing. $($remoto.Mensaje)" }
                continue
            }
            if ($remoto.Estado -in 'FAILED', 'ABORTED') { Set-PGEstado $reg $remoto.Estado $remoto.Mensaje; continue }
            $sinReiniciar = $eq.ReinicioPendiente -or ($eq.UltimoArranque -and -not $reinicio)
            if (($remoto.Estado -in 'REBOOT', 'PRE-REBOOT') -and $sinReiniciar) {
                Set-PGEstado $reg 'REBOOT PENDING' "Reboot and verify again. $($remoto.Mensaje)"; continue
            }
            if ($remoto.Estado -eq 'PRE-REBOOT') {
                # Windows Update stays paused until the rest is installed.
                Set-PGEstado $reg 'READY TO CONTINUE' "Reboot done. Install this server again: $($remoto.Mensaje)"; continue
            }

            $falta = @(Get-PGNoAlcanzado $eq $reg.Objetivos)
            if ($falta.Count) {
                # Frees the server to retry: a prerequisite with a reboot or a rolled-back installation.
                Restore-PGWindowsUpdate $reg.DNS
                Set-PGEstado $reg 'NOT REACHED' ("$($falta -join ', '). Install again; if it failed on reboot (0x800f0840), check that the server is clean")
            }
            else {
                Restore-PGWindowsUpdate $reg.DNS
                Remove-PGTrabajoRemoto $reg.DNS $reg.Job
                Remove-PGPaquetesRemotos $reg.DNS
                Set-PGEstado $reg 'VERIFIED' "Build $($eq.Build).$($eq.UBR)"
            }
        }
        catch { Write-PGLog "$($reg.Servidor): $($_.Exception.Message)" 'ERROR' }
    }
    Show-PGAlertaReinicio $Plan
}

#endregion

Export-ModuleMember -Function Get-PGUltimoAlcance, Show-PGAnalisis, Initialize-PGInstalacion, New-PGPlan, Get-PGUltimoPlan, Get-PGAprobados, Get-PGPasos, Test-PGOferta, Set-PGAprobacionAuto, Show-PGResumenAnillos, Get-PGManuales, Get-PGManualesInfo, Get-PGNoManualesInfo, Move-PGAManual, Test-PGObjetivoSospechoso, Get-PGPorContinuar, Resume-PGPlan, Get-PGFilasInstalables, Get-PGPaquetesNecesarios, Invoke-PGDescargaPaquetes,
    Get-PGEstado, Install-PGPlan, Test-PGPlan, Restore-PGWindowsUpdate, Show-PGAlertaReinicio, Test-PGDNSValido, Get-PGReinicioPendiente, Convert-PGFechaHora, Get-PGReinicios, New-PGTareaReinicio, Remove-PGTareaReinicio, Get-PGFallidos, Get-PGDiferidos, Set-PGDiferido
