#requires -Version 5.1
<#
    PatchGuard - Runs ON the target server as SYSTEM (scheduled task).
    Uses the Windows Update API (WUA): the server itself searches its source (WSUS or Microsoft Update),
    downloads and installs the KBs from trabajo.json, in order and one by one. Never reboots.
    Search mode: it only checks whether the server offers each KB; it installs nothing.
    Leaves the progress in estado.json, which PatchGuard reads over SMB.
#>
$ErrorActionPreference = 'Stop'
$carpeta    = $PSScriptRoot

# A package is looked up in the job folder and in the fixed package folder of the server (..\_packages), where PatchGuard copies it.
function Resolve-RutaPaquete {
    param([string]$Rel)
    $a = Join-Path $carpeta $Rel
    if (Test-Path -LiteralPath $a) { return $a }
    $b = Join-Path (Join-Path (Split-Path $carpeta -Parent) '_packages') (($Rel -split '[\\/]')[-1])
    if (Test-Path -LiteralPath $b) { return $b }
    $null
}
$rutaEstado = Join-Path $carpeta 'estado.json'
$rutaLog    = Join-Path $carpeta 'install.log'
$rutaWU     = Join-Path (Split-Path $carpeta -Parent) 'wu_original.json'
$claveAU    = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
$idMU       = '7971f918-a847-4430-9279-4a52d1efe18d'
$codigos    = @()
$etiquetaActual = ''
$trabajo    = $null

# region Sistema
function Get-LibreGB { [math]::Round((Get-PSDrive ($env:SystemDrive.Substring(0, 1))).Free / 1GB, 1) }

function Get-UBR { [int](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').UBR }

function Test-ReinicioPendiente {
    $r = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
         (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    if (-not $r) { try { $r = [bool](New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired } catch { } }
    $r
}

function Test-InstaladorActivo { [bool](Get-Process wusa, dism -ErrorAction SilentlyContinue) }

# Pauses automatic installation with the NoAutoUpdate policy (the WUA API keeps working).
function Suspend-WU {
    if (-not (Test-Path $rutaWU)) {
        $actual = Get-ItemProperty $claveAU -Name NoAutoUpdate -ErrorAction SilentlyContinue
        $valor = if ($actual) { $actual.NoAutoUpdate } else { $null }
        @{ Existia = [bool]$actual; Valor = $valor } | ConvertTo-Json | Set-Content $rutaWU -Encoding UTF8
    }
    if (-not (Test-Path $claveAU)) { New-Item $claveAU -Force | Out-Null }
    Set-ItemProperty $claveAU -Name NoAutoUpdate -Value 1 -Type DWord
    Stop-Service UsoSvc -Force -ErrorAction SilentlyContinue
}

function Resume-WU {
    if (-not (Test-Path $rutaWU)) { return }
    $o = Get-Content $rutaWU -Raw | ConvertFrom-Json
    if ($o.Existia) { Set-ItemProperty $claveAU -Name NoAutoUpdate -Value $o.Valor -Type DWord }
    else { Remove-ItemProperty $claveAU -Name NoAutoUpdate -ErrorAction SilentlyContinue }
    Remove-Item $rutaWU -Force
}

function Test-KBInstalado { param([string]$KB) [bool](Get-HotFix -Id $KB -ErrorAction SilentlyContinue) }

# What this server offers according to its configuration (WSUS with approvals, or Microsoft Update).
function Get-WUAOferta {
    $sesion = New-Object -ComObject Microsoft.Update.Session
    $buscador = $sesion.CreateUpdateSearcher()
    if ($trabajo.Origen -eq 'MicrosoftUpdate') {
        try { (New-Object -ComObject Microsoft.Update.ServiceManager).AddService2($idMU, 3, '') | Out-Null } catch { }
        $buscador.ServerSelection = 3
        $buscador.ServiceID = $idMU
    }
    $r = $buscador.Search("IsInstalled=0 AND Type='Software' AND IsHidden=0")
    foreach ($u in $r.Updates) {
        $kbs = @(); foreach ($k in $u.KBArticleIDs) { $kbs += "KB$k" }
        $cats = @(); foreach ($c in $u.Categories) { $cats += [string]$c.CategoryID }
        [pscustomobject]@{ KBs = $kbs; Titulo = $u.Title; Cats = $cats; Fecha = $u.LastDeploymentChangeTime; Update = $u }
    }
}

# Downloads and installs ONE update. The collection must be UpdateColl (a PowerShell array does not work).
function Install-WUAUpdate {
    param($Update)
    $sesion = New-Object -ComObject Microsoft.Update.Session
    $col = New-Object -ComObject Microsoft.Update.UpdateColl
    [void]$col.Add($Update)
    try { $Update.AcceptEula() } catch { }
    $d = $sesion.CreateUpdateDownloader()
    $d.Updates = $col
    # Asynchronous download and installation to report the real progress (PatchGuard reads estado.json).
    # If the asynchronous API is not available, the synchronous one is used.
    $job = $null
    try { $job = $d.BeginDownload($null, $null, $null) } catch { $job = $null }
    if ($job) {
        while (-not $job.IsCompleted) {
            $pr = $job.GetProgress()
            $tot = [math]::Round($pr.CurrentUpdateBytesToDownload / 1MB)
            $hecho = [math]::Round($pr.CurrentUpdateBytesDownloaded / 1MB)
            Set-Estado 'IN PROGRESS' "Downloading $etiquetaActual ($hecho of $tot MB)" -Pct $pr.PercentComplete -SinRegistro
            Start-Sleep -Seconds 3
        }
        $dr = $d.EndDownload($job)
    }
    else { $dr = $d.Download() }
    if ($dr.ResultCode -notin 2, 3) {
        return [pscustomobject]@{ Fase = 'Download'; ResultCode = [int]$dr.ResultCode; HResult = [int]$dr.HResult; Reinicio = $false }
    }
    $i = $sesion.CreateUpdateInstaller()
    $i.Updates = $col
    $job = $null
    try { $job = $i.BeginInstall($null, $null, $null) } catch { $job = $null }
    if ($job) {
        while (-not $job.IsCompleted) {
            $pr = $job.GetProgress()
            Set-Estado 'IN PROGRESS' "Installing $etiquetaActual (Windows Update is working; it can take several minutes)" -Pct $pr.PercentComplete -SinRegistro
            Start-Sleep -Seconds 3
        }
        $ir = $i.EndInstall($job)
    }
    else { $ir = $i.Install() }
    $hr = [int]$ir.HResult
    try { $hr = [int]$ir.GetUpdateResult(0).HResult } catch { }
    [pscustomobject]@{ Fase = 'Installation'; ResultCode = [int]$ir.ResultCode; HResult = $hr; Reinicio = [bool]$ir.RebootRequired }
}
# Windows build of this server (registry: it does not depend on the application manifest).
function Get-BuildSO { try { [int](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber } catch { 0 } }

# Last bytes of a file that another process is still writing (the DISM output).
function Read-ColaArchivo {
    param([string]$Ruta, [int]$Bytes = 65536)
    try {
        $fs = [IO.File]::Open($Ruta, 'Open', 'Read', 'ReadWrite')
        try {
            $n = [int][math]::Min($fs.Length, $Bytes)
            if ($n -le 0) { return '' }
            [void]$fs.Seek(-$n, 'End')
            $b = New-Object byte[] $n
            $k = $fs.Read($b, 0, $n)
            [Text.Encoding]::ASCII.GetString($b, 0, $k)
        }
        finally { $fs.Dispose() }
    }
    catch { '' }
}

# DISM prints "Processing 1 of 2 - Adding package ..." and then a bar "[====  42.0%  ====]" that it redraws with carriage returns.
# Returns the step (Paso/Total, null if the text has no "Processing" line) and the percentage of the CURRENT step (Pct, -1 if there is none yet).
# Only the percentages after the last "Processing" line count: the 100% of the previous step must not be taken as the new one's.
function Get-ProgresoDism {
    param([string]$Texto)
    $r = @{ Paso = $null; Total = $null; Pct = -1.0 }
    if (-not $Texto) { return $r }
    $resto = $Texto
    $m = [regex]::Matches($Texto, 'Processing (\d+) of (\d+)')
    if ($m.Count) {
        $u = $m[$m.Count - 1]
        $r.Paso = [int]$u.Groups[1].Value
        $r.Total = [math]::Max(1, [int]$u.Groups[2].Value)
        $resto = $Texto.Substring($u.Index + $u.Length)
        $r.Pct = 0.0
    }
    $p = [regex]::Matches($resto, '(\d{1,3}(?:\.\d+)?)%')
    if ($p.Count) {
        $v = [double]::Parse($p[$p.Count - 1].Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
        if ($v -le 100) { $r.Pct = $v }
    }
    $r
}

# Overall percentage (0-99 while it is running) from the step and its percentage.
function Get-PctGlobalDism {
    param($Paso, $Total, [double]$Pct)
    if ($Pct -lt 0) { return -1 }
    if (-not $Total) { $Paso = 1; $Total = 1 }
    [int][math]::Min(99, [math]::Floor((([int]$Paso - 1) * 100 + $Pct) / [int]$Total))
}

# Installs with DISM (.cab, or .msu on Server 2016 and later) and shows the REAL percentage in estado.json.
# DISM writes to dism_out.txt in the job folder; the percentage is read from there every 3 seconds.
# Returns the exit code, or $null if DISM could not even be started.
function Install-PaqueteDism {
    param([string[]]$Rutas)
    $exe = Join-Path $env:windir 'System32\dism.exe'
    $salida = Join-Path $carpeta 'dism_out.txt'
    $errores = Join-Path $carpeta 'dism_err.txt'
    foreach ($f in @($salida, $errores)) { try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch { } }
    $arg = '/Online /Add-Package ' + ((@($Rutas) | ForEach-Object { '/PackagePath:"' + $_ + '"' }) -join ' ') + ' /NoRestart'
    try { $pr = Start-Process -FilePath $exe -ArgumentList $arg -PassThru -WindowStyle Hidden -RedirectStandardOutput $salida -RedirectStandardError $errores -ErrorAction Stop }
    catch { Write-Reg "Could not start DISM: $($_.Exception.Message)"; return $null }
    [void]$pr.Handle
    $ini = Get-Date
    $paso = $null; $total = $null
    while (-not $pr.WaitForExit(3000)) {
        $min = [int][math]::Floor(((Get-Date) - $ini).TotalMinutes)
        $pg = Get-ProgresoDism (Read-ColaArchivo $salida)
        # If the tail of the file no longer contains the "Processing" line, keep the last step seen.
        if ($pg.Paso) { $paso = $pg.Paso; $total = $pg.Total }
        $pct = Get-PctGlobalDism $paso $total $pg.Pct
        $txtPaso = if ($total -and $total -gt 1) { ", step $paso of $total" } else { '' }
        if ($pct -ge 0) { Set-Estado 'IN PROGRESS' "Installing $etiquetaActual from local package (DISM$txtPaso, $min min)" -Pct $pct -SinRegistro }
        else { Set-Estado 'IN PROGRESS' "Installing $etiquetaActual from local package (DISM is preparing the package, $min min)" -SinRegistro }
    }
    $codigo = [int]$pr.ExitCode
    if ($codigo -ne 0 -and $codigo -ne 3010) {
        # Leaves the useful lines in install.log to diagnose the failure.
        $cola = (Read-ColaArchivo $salida 8192) -split "[`r`n]+" | Where-Object { $_ -match '[A-Za-z]{3}' } | Select-Object -Last 8
        foreach ($l in $cola) { Write-Reg "DISM: $($l.Trim())" }
        Write-Reg 'DISM log: C:\Windows\Logs\DISM\dism.log'
    }
    $codigo
}

# DISM cannot install an .msu online (Server 2016: 0x80070032 "not supported"), but it does install the .cab packages inside it.
# Extracts them with expand.exe into msu_extract\ (job folder) and returns @{ Dir; Cabs } in installation order
# (PkgInstallOrder.txt if the .msu has it; otherwise the servicing stack, "ssu", first). WSUSSCAN.cab is not a package. $null if it cannot.
function Expand-PaqueteMsu {
    param([string]$Ruta)
    $dir = Join-Path $carpeta 'msu_extract'
    try {
        if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop }
        $tam = (Get-Item -LiteralPath $Ruta -ErrorAction Stop).Length
        $necesarioGB = [math]::Ceiling($tam * 1.2 / 1GB)
        if ((Get-LibreGB) -lt ($necesarioGB + 1)) { Write-Reg "Not enough free space to extract the package ($necesarioGB GB + 1 GB needed, $(Get-LibreGB) GB free)"; return $null }
        New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
        $exe = Join-Path $env:windir 'System32\expand.exe'
        $pr = Start-Process -FilePath $exe -ArgumentList "-F:* `"$Ruta`" `"$dir`"" -PassThru -WindowStyle Hidden -ErrorAction Stop
        [void]$pr.Handle
        $ini = Get-Date
        while (-not $pr.WaitForExit(3000)) {
            $min = [int][math]::Floor(((Get-Date) - $ini).TotalMinutes)
            Set-Estado 'IN PROGRESS' "Installing $etiquetaActual from local package (extracting the .cab from the .msu, $min min)" -SinRegistro
        }
        if ([int]$pr.ExitCode -ne 0) { Write-Reg "expand.exe returned $($pr.ExitCode)"; Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue; return $null }
        $todos = @(Get-ChildItem -LiteralPath $dir -Filter *.cab -File -ErrorAction Stop | Where-Object { $_.Name -ine 'WSUSSCAN.cab' })
        if (-not $todos.Count) { Write-Reg 'The .msu has no .cab package inside'; Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue; return $null }
        $orden = @()
        $archOrden = Join-Path $dir 'PkgInstallOrder.txt'
        if (Test-Path -LiteralPath $archOrden) {
            foreach ($l in @(Get-Content -LiteralPath $archOrden -ErrorAction SilentlyContinue)) {
                $n = ([string]$l).Trim().Trim([char]0xFEFF)
                $f = $todos | Where-Object { $_.Name -ieq $n } | Select-Object -First 1
                if ($f) { $orden += $f }
            }
        }
        foreach ($f in @($todos | Sort-Object @{ Expression = { if ($_.Name -match 'ssu') { 0 } else { 1 } } }, Name)) { if (@($orden | ForEach-Object { $_.Name }) -notcontains $f.Name) { $orden += $f } }
        @{ Dir = $dir; Cabs = @($orden | ForEach-Object { $_.FullName }) }
    }
    catch {
        Write-Reg "Could not extract the .msu: $($_.Exception.Message)"
        try { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        $null
    }
}

# Installs a local package. Runs as SYSTEM, so there is no remote session problem. Returns the exit code.
# .cab, and .msu on Server 2016 or later: DISM (real percentage; the .msu is extracted first because DISM cannot install it directly).
# If DISM cannot process it (87 invalid parameter, 50 not supported, it does not start, or the .msu cannot be extracted),
# it falls back to wusa, which does not report a percentage (only the elapsed time).
function Install-Paquete {
    param([string]$Ruta)
    $esCab = [IO.Path]::GetExtension($Ruta) -ieq '.cab'
    if ($esCab) {
        $codigo = Install-PaqueteDism @($Ruta)
        if ($null -eq $codigo) { return 1 } else { return [int]$codigo }
    }
    if ((Get-BuildSO) -ge 14393) {
        $ex = Expand-PaqueteMsu $Ruta
        if ($ex) {
            try { $codigo = Install-PaqueteDism $ex.Cabs }
            finally { try { Remove-Item -LiteralPath $ex.Dir -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
            if ($null -ne $codigo -and $codigo -notin @(87, 50)) { return [int]$codigo }
            $motivo = if ($null -eq $codigo) { 'it did not start' } else { "it returned $codigo" }
            Write-Reg "DISM could not process the package from $([IO.Path]::GetFileName($Ruta)) ($motivo): trying wusa"
        }
        else { Write-Reg "Could not prepare $([IO.Path]::GetFileName($Ruta)) for DISM: trying wusa" }
    }
    $exe = Join-Path $env:windir 'System32\wusa.exe'
    $arg = "`"$Ruta`" /quiet /norestart"
    $pr = Start-Process -FilePath $exe -ArgumentList $arg -PassThru -WindowStyle Hidden
    [void]$pr.Handle
    $ini = Get-Date
    while (-not $pr.WaitForExit(3000)) {
        $min = [int][math]::Floor(((Get-Date) - $ini).TotalMinutes)
        Set-Estado 'IN PROGRESS' "Installing $etiquetaActual from local package ($min min; wusa does not report a percentage)" -SinRegistro
    }
    # wusa can return control before its service finishes.
    $fin = (Get-Date).AddMinutes(30)
    while ((Get-Process wusa -ErrorAction SilentlyContinue) -and (Get-Date) -lt $fin) { Start-Sleep -Seconds 3 }
    [int]$pr.ExitCode
}

# SQL Server: PatchLevel of each instance (instance name -> version), read from the registry.
function Get-SQLNiveles {
    $res = @{}
    $base = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server'
    $k = Get-Item "$base\Instance Names\SQL" -ErrorAction SilentlyContinue
    if (-not $k) { return $res }
    foreach ($n in $k.GetValueNames()) {
        $id = [string]$k.GetValue($n)
        $pl = (Get-ItemProperty "$base\$id\Setup" -ErrorAction SilentlyContinue).PatchLevel
        $v = $null
        if ($pl -and [version]::TryParse([string]$pl, [ref]$v)) { $res[$n] = $v }
    }
    $res
}

# Installs a SQL Server CU/GDR package (.exe) on all the instances. Runs as SYSTEM. It does NOT reboot.
# The SQL services of the instances are stopped and started by the installer (downtime). Returns the exit code.
function Install-SQLPaquete {
    param([string]$Ruta)
    $pr = Start-Process -FilePath $Ruta -ArgumentList '/quiet /IAcceptSQLServerLicenseTerms /Action=Patch /AllInstances' -PassThru -WindowStyle Hidden
    [void]$pr.Handle
    $ini = Get-Date
    while (-not $pr.WaitForExit(3000)) {
        $min = [int][math]::Floor(((Get-Date) - $ini).TotalMinutes)
        Set-Estado 'IN PROGRESS' "Installing $etiquetaActual (SQL setup, $min min; the SQL services restart during the update; it does not report a percentage)" -SinRegistro
    }
    [int]$pr.ExitCode
}

# endregion Sistema

# When the server does not offer the plan's KB (out-of-band patch, a server so far behind that it must catch up first...),
# it uses the MOST RECENT security cumulative update of the same family that it does offer: 'Windows' (system
# cumulative) or 'DotNet'. Classification by ID (language independent). The final verification compares against the target.
$clasSeguridad = @('0fa1201d-4330-4fa8-8ae9-b877473b6441', 'e6cf1350-c01b-414d-a61f-263d14d133b4')
function Get-Sustitutos {
    param($Oferta, [string]$Familia)
    if (-not $Familia) { return @() }
    $c = foreach ($o in @($Oferta)) {
        if (-not @($o.KBs).Count) { continue }
        if (-not @($o.Cats | Where-Object { $clasSeguridad -contains $_ }).Count) { continue }
        $t = [string]$o.Titulo
        if ($t -match '(?i)preview|vista|silverlight|SQL Server|Exchange|SharePoint|Office|Visual Studio|Malicious|Defender') { continue }
        $esNet = $t -match '\.NET'
        if ($Familia -eq 'DotNet' -and $esNet) { $o }
        elseif ($Familia -eq 'Windows' -and -not $esNet -and $t -match 'Windows') { $o }
    }
    @($c | Sort-Object Fecha -Descending | Select-Object -First 1)
}

# Exit codes of wusa/dism: 0 and 3010 = installed (3010 asks for a reboot); 2359302 = already installed;
# 3017 = failure that requires a reboot (it stops and is retried after rebooting).
function Get-ResultadoPaquete {
    param([int]$Codigo)
    $hex = '0x{0:X8}' -f $Codigo
    switch ($Codigo) {
        0           { return @{ Ok = $true;  Reinicio = $false; Texto = "installed ($hex)" } }
        3010        { return @{ Ok = $true;  Reinicio = $true;  Texto = 'installed, reboot pending (3010)' } }
        3017        { return @{ Ok = $false; Reinicio = $true;  Texto = 'the installation failed and requires a reboot (3017): reboot and install again' } }
        1618        { return @{ Ok = $false; Reinicio = $false; Texto = 'another installation is in progress on the server (1618): wait for it to finish and install again' } }
        -2145124330 { return @{ Ok = $false; Reinicio = $false; Texto = "another Windows Update installation is in progress ($hex): wait and install again" } }
        2359302     { return @{ Ok = $true;  Reinicio = $false; Texto = 'was already installed (0x00240006)' } }
        -2145124329 { return @{ Ok = $false; Reinicio = $false; Texto = "does not apply to this server ($hex): a prerequisite is missing (e.g. the previous cumulative or the SSU) or the package is for another version" } }
        -2146498530 { return @{ Ok = $false; Reinicio = $false; Texto = "does not apply to this server ($hex): a prerequisite is missing or it is already superseded by another patch" } }
        default     { return @{ Ok = $false; Reinicio = $false; Texto = "wusa/DISM returned $Codigo ($hex)" } }
    }
}

# Exit codes of the SQL Server setup: 0 = installed; 3010 / 1641 = installed, reboot pending.
function Get-ResultadoSQL {
    param([int]$Codigo)
    $hex = '0x{0:X8}' -f $Codigo
    switch ($Codigo) {
        0    { return @{ Ok = $true; Reinicio = $false; Texto = "SQL installed ($hex)" } }
        3010 { return @{ Ok = $true; Reinicio = $true;  Texto = 'SQL installed, reboot pending (3010)' } }
        1641 { return @{ Ok = $true; Reinicio = $true;  Texto = 'SQL installed, reboot pending (1641)' } }
        1618 { return @{ Ok = $false; Reinicio = $false; Texto = 'another installation is in progress on the server (1618): wait and install again' } }
        default { return @{ Ok = $false; Reinicio = $false; Texto = "SQL setup returned $Codigo ($hex). Details: C:\Program Files\Microsoft SQL Server\<version>\Setup Bootstrap\Log\Summary.txt (a package for another track, GDR/CU, or a pending reboot are the usual causes)" } }
    }
}

function Get-TituloCorto { param($Oferta) $t = [string]$Oferta.Titulo; if ($t.Length -gt 60) { $t.Substring(0, 60) + '...' } else { $t } }

function Write-Reg { param([string]$Mensaje) try { ('{0:HH:mm:ss} {1}' -f (Get-Date), $Mensaje) | Add-Content -Path $rutaLog -Encoding UTF8 -ErrorAction Stop } catch { } }

# -Pct: progress percentage (for the PatchGuard bar). -SinRegistro: only updates estado.json, not the log.
# PatchGuard reads estado.json over SMB while it is rewritten: a write failure is retried and never stops the installation.
function Set-Estado {
    param([string]$Estado, [string]$Mensaje = '', [int]$Pct = -1, [switch]$SinRegistro)
    if (-not $SinRegistro) { Write-Reg "$Estado - $Mensaje" }
    $json = @{ Estado = $Estado; Mensaje = $Mensaje; Progreso = $(if ($Pct -ge 0) { $Pct } else { $null }); Codigos = @($codigos); Actualizado = (Get-Date -Format s) } |
        ConvertTo-Json -Depth 4
    $tmp = "$rutaEstado.tmp"
    for ($n = 1; $n -le 3; $n++) {
        try {
            Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8 -ErrorAction Stop
            Move-Item -LiteralPath $tmp -Destination $rutaEstado -Force -ErrorAction Stop
            return
        }
        catch { Start-Sleep -Milliseconds (200 * $n) }
    }
    try { Set-Content -LiteralPath $rutaEstado -Value $json -Encoding UTF8 -ErrorAction Stop }
    catch { Write-Reg "Could not write estado.json: $($_.Exception.Message)" }
}

function Get-OfrecidoPara {
    param($Oferta, $Paso)
    @($Oferta | Where-Object { @($_.KBs | Where-Object { @($Paso.KBs) -contains $_ }).Count })
}

try {
    # First thing: record that the task DID start.
    Set-Estado 'IN PROGRESS' 'Preliminary checks'
    $trabajo = Get-Content (Join-Path $carpeta 'trabajo.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $pasos = @($trabajo.Pasos)
    Write-Reg "Mode=$($trabajo.Modo) Source=$($trabajo.Origen) Steps=$(@($pasos | ForEach-Object { $_.Etiqueta }) -join ' > ')"

    if ($trabajo.Modo -eq 'Search') {
        $oferta = @(Get-WUAOferta)
        Write-Reg "The server offers $($oferta.Count) updates"
        foreach ($p in $pasos) {
            if ($p.Familia -eq 'SQL') { $codigos += "$($p.Etiqueta): SQL, installed from a local package (not checked with Windows Update)"; continue }
            if (@(Get-OfrecidoPara $oferta $p).Count) { $codigos += "$($p.Etiqueta): OFFERED" }
            elseif (@($p.KBs | Where-Object { Test-KBInstalado $_ }).Count) { $codigos += "$($p.Etiqueta): ALREADY INSTALLED" }
            else {
                $alt = @(Get-Sustitutos $oferta $p.Familia)
                $extra = if ($alt.Count) { " -> $($alt[0].KBs -join '/') ($(Get-TituloCorto $alt[0])) would be installed instead" } else { '' }
                $codigos += "$($p.Etiqueta): NOT OFFERED (offers: $((@($oferta | ForEach-Object { $_.KBs }) | Select-Object -Unique) -join ', '))$extra"
            }
        }
        Set-Estado 'OK' 'Search finished'
        exit 0
    }

    $libre = Get-LibreGB
    if ($libre -lt $trabajo.EspacioMinimoGB) { Set-Estado 'ABORTED' "Not enough space: $libre GB free"; exit 2 }
    if (Test-ReinicioPendiente) { Set-Estado 'ABORTED' 'A reboot is pending. Reboot and try again'; exit 2 }
    if (Test-InstaladorActivo) { Set-Estado 'ABORTED' 'Another installer (wusa or DISM) is already running'; exit 2 }

    Suspend-WU
    $reiniciar = $false
    $reescaneos = @{}
    for ($i = 0; $i -lt $pasos.Count; $i++) {
        $p = $pasos[$i]
        if ($p.SiUBRMenorQue -and (Get-UBR) -ge [int]$p.SiUBRMenorQue) {
            $codigos += "$($p.Etiqueta): skipped (UBR already satisfied)"
            continue
        }
        if ($p.UBRObjetivo -and (Get-UBR) -ge [int]$p.UBRObjetivo) {
            $codigos += "$($p.Etiqueta): skipped (the build already reached the target)"
            continue
        }
        if ($p.Familia -eq 'SQL') {
            # SQL: always from the local package. Skipped if every instance already reached the target.
            $niv = Get-SQLNiveles
            $obj = $null
            if ($p.SQLObjetivo -and -not [version]::TryParse([string]$p.SQLObjetivo, [ref]$obj)) { $obj = $null }
            $pend = @(@($p.Instancias) | Where-Object { -not $niv.ContainsKey($_) -or ($obj -and $niv[$_] -lt $obj) })
            if (-not $pend.Count) { $codigos += "$($p.Etiqueta): SQL already at the target"; continue }
            # The SQL setup refuses to run with a reboot pending: reboot first and continue afterwards.
            if ($reiniciar -or (Test-ReinicioPendiente)) {
                $faltan = @($pasos[$i..($pasos.Count - 1)] | ForEach-Object { $_.Etiqueta }) -join ', '
                Set-Estado 'PRE-REBOOT' "A reboot is pending: reboot BEFORE installing SQL ($faltan)"
                exit 0
            }
            $cands = @(@($p.Alternativas) | Where-Object { $_ })
            if (-not $cands.Count -and $p.Paquete) { $cands = @($p.Paquete) }
            $ruta = $null
            foreach ($rel in $cands) { $c = Resolve-RutaPaquete $rel; if ($c) { $ruta = $c; break } }
            if (-not $ruta) { Resume-WU; Set-Estado 'FAILED' "The SQL package for $($p.Etiqueta) did not reach this server"; exit 1 }
            $etiquetaActual = "SQL $($p.Etiqueta) ($(@($p.Instancias) -join ', '))"
            Set-Estado 'IN PROGRESS' "Installing $etiquetaActual from $([IO.Path]::GetFileName($ruta))"
            $codigo = Install-SQLPaquete $ruta
            $r = Get-ResultadoSQL $codigo
            $codigos += "$($p.Etiqueta) [$([IO.Path]::GetFileName($ruta))]: $($r.Texto)"
            if (-not $r.Ok) { Resume-WU; Set-Estado 'FAILED' "$($p.Etiqueta): $($r.Texto)"; exit 1 }
            if ($r.Reinicio -or (Test-ReinicioPendiente)) { $reiniciar = $true }
            continue
        }
        if ($trabajo.Origen -eq 'Packages') {
            if (@($p.KBs | Where-Object { Test-KBInstalado $_ }).Count) { $codigos += "$($p.Etiqueta): already installed"; continue }
            # If the step carries alternative KBs, each package is tried in order; it only moves to the next one if Windows says "not applicable".
            $cands = @(@($p.Alternativas) | Where-Object { $_ })
            if (-not $cands.Count -and $p.Paquete) { $cands = @($p.Paquete) }
            $r = $null; $codigo = $null
            foreach ($rel in $cands) {
                $ruta = Resolve-RutaPaquete $rel
                if (-not $ruta) { continue }
                $etiquetaActual = $p.Etiqueta
                Set-Estado 'IN PROGRESS' "Installing $($p.Etiqueta) from local package ($([IO.Path]::GetFileName($ruta)))"
                $codigo = Install-Paquete $ruta
                $r = Get-ResultadoPaquete $codigo
                $codigos += "$($p.Etiqueta) [$([IO.Path]::GetFileName($ruta))]: $($r.Texto)"
                if ($r.Ok -or $r.Reinicio) { break }
                if ($codigo -notin @(-2145124329, -2146498530)) { break }
            }
            if (-not $r) {
                Resume-WU
                Set-Estado 'FAILED' "The package for $($p.Etiqueta) did not reach this server"
                exit 1
            }
            if (-not $r.Ok -and $r.Reinicio) {
                # Failure that requires a reboot (3017): Windows Update stays paused; after rebooting it installs again from this step.
                $faltan = @($pasos[$i..($pasos.Count - 1)] | ForEach-Object { $_.Etiqueta }) -join ', '
                Set-Estado 'PRE-REBOOT' "$($p.Etiqueta): $($r.Texto). Pending: $faltan"
                exit 0
            }
            if (-not $r.Ok) {
                Resume-WU
                Set-Estado 'FAILED' "$($p.Etiqueta): $($r.Texto)"
                exit 1
            }
            if ($r.Reinicio -or (Test-ReinicioPendiente)) { $reiniciar = $true }
            if ($reiniciar -and $p.ReiniciarAntesDeSeguir -and $i -lt $pasos.Count - 1) {
                $faltan = @($pasos[($i + 1)..($pasos.Count - 1)] | ForEach-Object { $_.Etiqueta }) -join ', '
                Set-Estado 'PRE-REBOOT' "$($p.Etiqueta) installed. Reboot BEFORE installing: $faltan"
                exit 0
            }
            continue
        }
        Set-Estado 'IN PROGRESS' "Searching $($p.Etiqueta)"
        $oferta = @(Get-WUAOferta)
        $hits = @(Get-OfrecidoPara $oferta $p)
        $sustituto = $false
        if (-not $hits.Count) {
            if (@($p.KBs | Where-Object { Test-KBInstalado $_ }).Count) { $codigos += "$($p.Etiqueta): already installed"; continue }
            $alt = @(Get-Sustitutos $oferta $p.Familia)
            if ($alt.Count) {
                $hits = $alt; $sustituto = $true
                $codigos += "$($p.Etiqueta): not offered; using $($alt[0].KBs -join '/') (most recent cumulative that it does offer)"
            }
        }
        if (-not $hits.Count) {
            Resume-WU
            $of = (@($oferta | ForEach-Object {
                $kb = (@($_.KBs) -join '/'); $ti = [string]$_.Titulo
                if ($ti.Length -gt 60) { $ti = $ti.Substring(0, 60) + '...' }
                if ($kb) { "$kb ($ti)" } elseif ($ti) { "($ti)" }
            }) | Select-Object -Unique) -join '; '
            if (-not $of) { $of = 'nothing' }
            $donde = if ($trabajo.Origen -eq 'MicrosoftUpdate') { 'Microsoft Update' } else { 'its configured source (WSUS or Windows Update)' }
            Set-Estado 'FAILED' "The server does not offer $($p.Etiqueta) in $donde. If it uses WSUS, approve the KB for the server group or change Instalacion.Origen to MicrosoftUpdate. It offers: $of"
            exit 1
        }
        foreach ($h in $hits) {
            $etiquetaActual = $h.KBs -join '/'
            Set-Estado 'IN PROGRESS' "Installing $etiquetaActual - $($h.Titulo)"
            $x = Install-WUAUpdate $h.Update
            $codigos += ("{0}: {1} rc={2} hr=0x{3:X8} reboot={4}" -f ($h.KBs -join '/'), $x.Fase, $x.ResultCode, $x.HResult, $x.Reinicio)
            if ($x.ResultCode -ne 2) {
                Resume-WU
                Set-Estado 'FAILED' "$($h.KBs -join '/'): $($x.Fase) returned rc=$($x.ResultCode) hr=0x$('{0:X8}' -f $x.HResult)"
                exit 1
            }
            if ($x.Reinicio) { $reiniciar = $true }
        }
        if ($sustituto -and $p.Familia -eq 'Windows') {
            # Intermediate step: the target is not offered yet. After rebooting it searches again and continues up to the target.
            if ($reiniciar -or (Test-ReinicioPendiente)) {
                $faltan = @($pasos[$i..($pasos.Count - 1)] | ForEach-Object { $_.Etiqueta }) -join ', '
                Set-Estado 'PRE-REBOOT' "Intermediate patch $($hits[0].KBs -join '/') installed (the server did not offer $($p.Etiqueta) until it caught up). Reboot and install again to continue with: $faltan"
                exit 0
            }
            $reescaneos[$i] = 1 + [int]$reescaneos[$i]
            if ($reescaneos[$i] -le 3) { $i--; continue }
        }
        if ($reiniciar -and $p.ReiniciarAntesDeSeguir -and $i -lt $pasos.Count - 1) {
            $faltan = @($pasos[($i + 1)..($pasos.Count - 1)] | ForEach-Object { $_.Etiqueta }) -join ', '
            Set-Estado 'PRE-REBOOT' "$($p.Etiqueta) installed. Reboot BEFORE installing: $faltan"
            exit 0
        }
    }

    if ($reiniciar -or (Test-ReinicioPendiente)) {
        # Windows Update stays paused until verification after the reboot.
        Set-Estado 'REBOOT' 'Installed. A reboot is pending'
    }
    else {
        Resume-WU
        Set-Estado 'OK' 'Installed without a reboot'
    }
    exit 0
}
catch {
    $msg = $_.Exception.Message
    try { Resume-WU } catch { $msg += " | Could not restore Windows Update: $($_.Exception.Message)" }
    Set-Estado 'FAILED' $msg
    exit 1
}
