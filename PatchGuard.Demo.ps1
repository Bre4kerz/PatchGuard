<#
    PatchGuard - Demo. Loaded only with "Start-PatchGuard.ps1 -Demo": 15 invented servers that live in a folder of this machine
    (%TEMP%\PatchGuard-demo). The engine is the real one, but nothing reaches the network, nothing is installed and nothing reboots:
    Invoke-PGSchtasks, Invoke-PGShutdown and Get-PGRutaRemota (PatchGuard.Install.psm1) come here instead.
#>
function Get-PGDemoRuta { param([string]$DNS) Join-Path $global:PGDemo $DNS }
function Read-PGDemo { param([string]$DNS) for ($i = 0; $i -lt 10; $i++) { try { return (Get-Content -LiteralPath (Join-Path (Get-PGDemoRuta $DNS) 'server.json') -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { Start-Sleep -Milliseconds 60 } }; $null }
function Write-PGDemo { param($S) $r = Join-Path (Get-PGDemoRuta $S.DNS) 'server.json'; for ($i = 0; $i -lt 10; $i++) { try { $S | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $r -Encoding UTF8 -ErrorAction Stop; return } catch { Start-Sleep -Milliseconds 60 } } }

$script:DemoMeta = @{ '20348' = 6019; '17763' = 9625; '14393' = 9784 }

# Creates the demo folder from zero: settings copied from the real ones (without email) and the invented servers.
function New-PGDemo {
    param([string]$Origen, [string]$Raiz)
    if (Test-Path -LiteralPath $Raiz) { Remove-Item -LiteralPath $Raiz -Recurse -Force -ErrorAction SilentlyContinue }
    foreach ($d in 'Data', 'Plans', 'Packages', 'Logs', 'Reports', 'servers') { New-Item (Join-Path $Raiz $d) -ItemType Directory -Force | Out-Null }
    $de = { param($f) $p = Join-Path $Origen $f; if (Test-Path -LiteralPath $p) { $p } else { Join-Path (Join-Path $Origen 'defaults') $f } }
    foreach ($f in 'vigilancia.json', 'soporte.json', 'prerequisitos.json', 'checks.json', 'Install-Local.ps1', 'Health-Local.ps1', 'Reboot-Local.ps1') { Copy-Item -LiteralPath (& $de $f) $Raiz -Force }
    $cfg = Get-Content -LiteralPath (& $de 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $cfg.Cliente = 'Demo'; $cfg.Excluir = @(); $cfg.ESU = @()
    $cfg.Correo = [pscustomobject]@{ Habilitado = $false; Servidor = 'smtp.client.local'; Puerto = 25; De = 'patchguard@client.local'; Para = @('support@client.local') }
    $cfg.Instalacion.EsperaRegresoMin = 5
    $cfg | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $Raiz 'config.json') -Encoding UTF8
    '{ "Fecha": "' + (Get-Date -Format 'yyyy-MM') + '-10", "Windows": {}, "DotNet": {}, "SQL": {} }' | Set-Content (Join-Path $Raiz 'baseline.json') -Encoding ASCII
    # The demo is used on any day: the month of the invented bulletins is always the current one.
    $n = { param($Nombre, $Build, $UBR, $Net, $Roles, $Dias, $Mas) $s = [ordered]@{ Nombre = $Nombre; DNS = "$($Nombre.ToLower()).client.local"; Build = "$Build"; UBR = $UBR; Net = $Net; Roles = @($Roles); SQL = @(); Arranque = (Get-Date).AddDays(-$Dias).ToString('s'); Pendiente = $null; Reinicia = ''; Acceso = $true; Registro = $true; GB = (40 + $Dias * 3); Web = 'HTTP 200' }
        foreach ($k in $Mas.Keys) { $s[$k] = $Mas[$k] }
        $dir = Join-Path (Join-Path $Raiz 'servers') $s.DNS; New-Item (Join-Path $dir 'PatchGuard') -ItemType Directory -Force | Out-Null
        [pscustomobject]$s | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $dir 'server.json') -Encoding UTF8 }
    & $n 'WEB01' 20348 5210 '4.8.4770.0' @('IIS', 'ASP.NET') 58 @{}
    & $n 'WEB02' 20348 5210 '4.8.4770.0' @('IIS', 'ASP.NET') 58 @{ Web = 'HTTP 503' }
    & $n 'WEB03' 20348 5440 '4.8.4813.0' @('IIS', 'ASP.NET') 31 @{ Firewall = $true }
    & $n 'SQL01' 20348 4900 '4.8.4813.0' @('SQL') 121 @{ SQL = @(@{ Instancia = 'SALES'; Edicion = 'Standard'; Version = '16.0.1180.1' }, @{ Instancia = 'REPORTS'; Edicion = 'Standard'; Version = '16.0.1230.4' }, @{ Instancia = 'OLDAPP'; Edicion = 'Express'; Version = '16.0.1180.1'; Deshabilitada = $true }); GB = 7.5 }
    & $n 'HV01' 17763 9010 '4.8.4813.0' @('Hyper-V') 93 @{}
    & $n 'FS01' 17763 9320 '4.8.4813.0' @() 30 @{}
    & $n 'APP01' 17763 9320 '4.8.4813.0' @('IIS') 30 @{ Rompe = $true }
    & $n 'APP02' 20348 5440 '4.8.4813.0' @() 30 @{}
    & $n 'PRN01' 14393 9600 '4.8.4813.0' @() 30 @{}
    & $n 'DC01' 20348 5440 '4.8.4813.0' @('DC', 'DNS') 30 @{}
    & $n 'DC02' 20348 5440 '4.8.4813.0' @('DC', 'DNS') 29 @{ Registro = $false }
    & $n 'OLD01' 9600 22000 '4.7.3930.0' @() 282 @{}
    & $n 'BKP01' 17763 9625 '4.8.4813.0' @() 5 @{ Acceso = $false; Abre = @(3389) }
    & $n 'FS02' 20348 6019 '4.8.4813.0' @() 4 @{}
    & $n 'LIC01' 17763 9625 '4.8.4813.0' @() 4 @{}
}

function Get-PGDemoServidores { foreach ($d in @(Get-ChildItem -LiteralPath $global:PGDemo -Directory | Sort-Object Name)) { $s = Read-PGDemo $d.Name; if ($s) { [pscustomobject]@{ Nombre = $s.Nombre; DNS = $s.DNS; SO_AD = 'Windows Server'; EsDC = (@($s.Roles) -contains 'DC'); UltimoLogon = (Get-Date).AddDays(-1) } } } }

function Get-PGDemoEquipo {
    param($Servidor)
    $s = Read-PGDemo ([string]$Servidor.DNS)
    if (-not $s) { $s = Read-PGDemo "$(([string]$Servidor.Nombre).ToLower()).client.local" }
    $o = [ordered]@{ Nombre = [string]$Servidor.Nombre; DNS = [string]$Servidor.DNS; EsDC = $false; UltimoLogon = (Get-Date).AddDays(-1); Ping = $true; SMB = $false; WinRM = $false; SO = ''; Build = ''; UBR = 0; NET4 = ''; NivelNET4 = $null; NET35 = $false; NivelNET35 = $null
        IIS = $false; ASPNET = $false; HyperV = $false; SQL = @(); ADFS = $false; Veeam = $false; SharePoint = $false; Exchange = $false; ExchangeVersion = $null; RRAS = $false; DNSServer = $false; ISCSI = $false; OpenSSH = $false; Cluster = $false; ClusterNombre = ''; ReinicioPendiente = $false; UltimoArranque = $null; Error = 'No SMB access (port 445)' }
    if (-not $s -or -not $s.Acceso -or $s.Reinicia) { return [pscustomobject]$o }
    $r = @($s.Roles)
    $o.Nombre = $s.Nombre; $o.DNS = $s.DNS; $o.SMB = $true; $o.WinRM = $s.Nombre -notin 'WEB02', 'WEB03', 'OLD01'; $o.Error = ''; $o.Build = [string]$s.Build; $o.UBR = [int]$s.UBR
    $o.SO = @{ '20348' = 'Windows Server 2022 Standard'; '17763' = 'Windows Server 2019 Standard'; '14393' = 'Windows Server 2016 Standard'; '9600' = 'Windows Server 2012 R2 Standard' }[[string]$s.Build]
    $o.NET4 = if ($s.Build -eq '9600') { '4.7.2' } else { '4.8' }; $o.NivelNET4 = [version]$s.Net
    $o.EsDC = $r -contains 'DC'; $o.DNSServer = $r -contains 'DNS'; $o.IIS = $r -contains 'IIS'; $o.ASPNET = $r -contains 'ASP.NET'; $o.HyperV = $r -contains 'Hyper-V'
    $o.SQL = @($s.SQL | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Instancia = $_.Instancia; Edicion = $_.Edicion; Version = [version]$_.Version; Deshabilitada = [bool]($_.PSObject.Properties['Deshabilitada'] -and $_.Deshabilitada) } })
    $o.ReinicioPendiente = [bool]$s.Pendiente; $o.UltimoArranque = [datetime]$s.Arranque
    [pscustomobject]$o
}

# Invented bulletins: 6 months of cumulative updates, one of .NET, one of SQL and three exploited vulnerabilities.
function Get-PGDemoCorrecciones {
    $en = [Globalization.CultureInfo]::GetCultureInfo('en-US')
    $mes = { param($i) $f = (Get-Date).AddDays(1 - (Get-Date).Day).AddMonths(-$i); "$($f.Year)-$($en.DateTimeFormat.GetAbbreviatedMonthName($f.Month))" }
    $c = { param($CVE, $Prod, $Build, $KB, $M, $CVSS, $KEV, $Tit) [pscustomobject]@{ CVE = $CVE; Producto = $Prod; Build = [version]$Build; KB = $KB; CVSS = [double]$CVSS; KEV = [bool]$KEV; Explotada = [bool]$KEV; Mes = (& $mes $M); Titulo = $Tit } }
    $so = @{ '20348' = 'Windows Server 2022'; '17763' = 'Windows Server 2019'; '14393' = 'Windows Server 2016' }
    $b = @{ '20348' = @(6019, 5440, 5210, 5020, 4900, 4780); '17763' = @(9625, 9320, 9180, 9010, 8880, 8750); '14393' = @(9784, 9600, 9500, 9410, 9300, 9200) }
    $k = @{ '20348' = 'KB5143584'; '17763' = 'KB5143582'; '14393' = 'KB5143581' }
    foreach ($x in $so.Keys) { for ($i = 0; $i -lt 6; $i++) {
        $kb = if ($i) { "KB51$(30000 + 100 * (6 - $i) + [int]$x.Substring(0, 2))" } else { $k[$x] }
        foreach ($j in 1..4) { & $c "CVE-2026-9$i$($x.Substring(0, 2))$j" $so[$x] "10.0.$x.$($b[$x][$i])" $kb $i (6.5 + $j * 0.4) $false 'Windows, elevation of privilege' } } }
    & $c 'CVE-2026-96951' $so['20348'] '10.0.20348.5210' 'KB5130420' 2 8.8 $true 'Windows Shell, skips the SmartScreen warning'
    & $c 'CVE-2026-96951' $so['17763'] '10.0.17763.9320' 'KB5130517' 1 8.8 $true 'Windows Shell, skips the SmartScreen warning'
    & $c 'CVE-2026-105519' $so['20348'] '10.0.20348.5440' 'KB5130520' 1 8.1 $true 'IIS, remote code execution'
    & $c 'CVE-2026-142748' 'Microsoft .NET Framework 4.8 on Windows Server 2022' '4.8.4813.0' 'KB5137287' 0 9.8 $true '.NET Framework, remote code execution'
    foreach ($x in '17763', '14393') { & $c 'CVE-2026-142748' "Microsoft .NET Framework 4.8 on $($so[$x])" '4.8.4813.0' 'KB5137286' 0 9.8 $true '.NET Framework, remote code execution' }
    & $c 'CVE-2026-131002' 'Microsoft SQL Server 2022 for x64-based Systems (GDR)' '16.0.1230.4' 'KB5136059' 0 7.5 $false 'SQL Server, information disclosure'
}

# Replaces the functions of the engine that read or write outside this machine. It is called in every runspace.
function Enable-PGDemo {
    param([string]$Raiz)
    $global:PGDemo = Join-Path $Raiz 'servers'
    $cambios = @{
        'Get-PGServidores' = { param($Config) $ex = @($Config.Excluir); @(Get-PGDemoServidores | Where-Object { $ex -notcontains $_.Nombre }) }
        'Test-PGEnDominio' = { $true }
        'Get-PGEtiqueta' = { 'client.local' }
        'Get-PGInventarioEquipo' = { param($Servidor, [int]$TimeoutMs) Start-Sleep -Milliseconds 250; Get-PGDemoEquipo $Servidor }
        'Get-PGInventario' = { param($Servidores, [int]$Hilos, [int]$TimeoutMs) $l = @($Servidores); $i = 0; $t = Get-Date
            foreach ($s in $l) { if (Test-PGParar) { throw 'You stopped the inventory: nothing was saved' }; Get-PGDemoEquipo $s; $i++; Write-PGAvance ('   Inventory {0} {1} of {2} servers  {3}' -f (Get-PGBarraDescarga (100 * $i / $l.Count)), $i, $l.Count, (Format-PGReloj ((Get-Date) - $t))); Start-Sleep -Milliseconds $(if ($l.Count -gt 3) { 220 } else { 400 }) }; Write-PGAvance -Fin }
        'Update-PGFuentes' = { param($Config, [switch]$Forzar) $i = 0
            foreach ($e in 'CISA KEV catalog', 'Microsoft bulletin of this month', 'Microsoft bulletin of last month') { if (Test-PGParar) { throw 'You stopped the download' }; foreach ($p in 20, 45, 70, 100) { Write-PGAvance "$e $(Get-PGBarraDescarga $p)"; Start-Sleep -Milliseconds 460 }; Write-PGAvance -Fin; Write-PGLog "$e downloaded (demo)" }
            $d = Join-Path (Split-Path $global:PGDemo -Parent) 'Data'; Get-PGDemoCorrecciones | Export-Clixml (Join-Path $d 'correcciones.xml'); '{}' | Set-Content (Join-Path $d 'kev.json'); '{}' | Set-Content (Join-Path $d "msrc_$(Get-Date -Format 'yyyy-MM').json") }
        'Get-PGCorreccionesDesdeArchivos' = { Get-PGDemoCorrecciones }
        'Send-PGReporte' = { param([string]$Html, $Config, [string[]]$Para) if (-not $Para) { $Para = @($Config.Correo.Para) }; Start-Sleep 2; $l = Join-Path (Join-Path (Split-Path $global:PGDemo -Parent) 'Data') 'reports.csv'; $f = @(Import-PGCsv $l); foreach ($x in $f) { if ($x.Archivo -eq (Split-Path $Html -Leaf)) { $x.Enviado = $Para -join ', ' } }; $f | Export-PGCsv $l; Write-PGLog "Demo: it would be sent to $($Para -join ', ')" }
        'Test-PGEsEstaMaquina' = { param([string]$Servidor, [string]$DNS) $Servidor -eq 'DC01' }
        'Get-PGHostFisico' = { '' }
        'Test-PGReinicioLocal' = { $false }
        'Protect-PGCarpeta' = { param([string]$Ruta) New-Item $Ruta -ItemType Directory -Force | Out-Null }
        'Clear-PGAjenos' = { param([string]$Ruta, [string]$Servidor) }
        'Test-PGPropietario' = { $true }
        'Get-PGLibreGB' = { param([string]$Unc) $s = Read-PGDemo (Split-Path (Split-Path $Unc -Parent) -Leaf); if ($s) { [double]$s.GB } else { 148 } }
        'Test-PGAlcanceCatalogo' = { param($Config, [int]$Seg) [pscustomobject]@{ Ok = $true; Motivo = ''; Sitio = 'demo' } }
        'Sync-PGPaquetes' = { param([string]$Raiz, $Necesarios, $Config) $i = 0; $l = @($Necesarios)
            foreach ($n in $l) { $i++; if (Test-PGParar) { Write-PGLog "$($n.Etiqueta): not downloaded, you pressed Stop" 'WARN'; continue }
                $mb = @{ 'KB5143582' = 612; 'KB5143584' = 655; 'KB5143581' = 1655; 'KB5137287' = 79; 'KB5136059' = 455 }[[string]$n.KBs[0]]; if (-not $mb) { $mb = 300 }
                Write-PGLog "[$i/$($l.Count)] $($n.Etiqueta) found in the catalog, x64 (demo)"; $ok = $true; $t = Get-Date
                foreach ($p in 1..16) { if (Test-PGParar) { $ok = $false; break }; $q = [int]($p * 100 / 16); Send-PGEvento 'descarga' @{ Etiqueta = [string]$n.KBs[0]; MB = $mb * $p / 16; TotalMB = $mb; Pct = $q; Seg = ((Get-Date) - $t).TotalSeconds; Velocidad = '48.2 MB/s' }; Write-PGAvance ("$($n.Etiqueta) $(Get-PGBarraDescarga $q) {0:N0} of {1:N0} MB" -f ($mb * $p / 16), $mb); Start-Sleep -Milliseconds 260 }
                Write-PGAvance -Fin
                if (-not $ok) { Write-PGLog "$($n.Etiqueta): you stopped the download" 'WARN'; continue }
                $d = Join-Path (Join-Path $Raiz 'Packages') $n.Build; New-Item $d -ItemType Directory -Force | Out-Null
                $a = Join-Path $d "windows-$(([string]$n.KBs[0]).ToLower())-x64$(if ($n.Build -eq 'SQL') { '.exe' } else { '.msu' })"; [IO.File]::WriteAllBytes($a, (New-Object byte[] (12MB)))
                Write-PGLog "[$i/$($l.Count)] $($n.Etiqueta): DOWNLOADED (demo)"
                [pscustomobject]@{ Build = $n.Build; Etiqueta = $n.Etiqueta; Estado = 'DOWNLOADED'; Archivo = $a; MB = 12; Detalle = 'demo' } } }
    }
    foreach ($m in @(Get-Module | Where-Object { $_.Name -like 'PatchGuard*' })) {
        foreach ($k in $cambios.Keys) { & $m { param($N, $C) if (Test-Path "function:$N") { Set-Item "function:script:$N" ([scriptblock]::Create($C)) } } $k $cambios[$k].ToString() }
    }
    foreach ($k in $cambios.Keys) { Set-Item "function:global:$k" ([scriptblock]::Create($cambios[$k].ToString())) }
    # The question "is it back?" is asked from its own thread: it reads the file of the invented server.
    $mi = Get-Module PatchGuard.Install
    if ($mi) { & $mi { $script:AvisoAhoraSeg = 3; $script:SondaReinicio = {
        param([string]$DNS, [string[]]$Servicios, [string]$RutaLog)
        $s = Get-Content -LiteralPath (Join-Path (Split-Path (Split-Path (Split-Path $RutaLog -Parent) -Parent) -Parent) 'server.json') -Raw | ConvertFrom-Json
        if ($s.Reinicia) { return @{ SMB = $false; Arranque = $null; Faltan = @(); Log = '' } }
        @{ SMB = $true; Arranque = [datetime]$s.Arranque; Faltan = @(); Log = '' } } } }
}

# What schtasks would do on the server.
function Invoke-PGDemoTarea {
    param([string[]]$Argumentos)
    $a = @($Argumentos); $dns = $a[[array]::IndexOf($a, '/S') + 1]; $tn = $a[[array]::IndexOf($a, '/TN') + 1]
    if ($a[0] -eq '/Create') { $s = Read-PGDemo $dns; if ($s -and $s.PSObject.Properties['Firewall'] -and $s.Firewall) { Start-Sleep -Milliseconds 900; return [pscustomobject]@{ Codigo = 1; Salida = 'ERROR: Unable to establish existence of the account specified.' } } }
    if ($a[0] -eq '/Run') {
        if ($tn -eq 'PatchGuard_Reboot') { [void](Invoke-PGDemoReinicio $dns) }
        elseif ($tn -match '^PatchGuard_(.+)$') { Start-PGDemoHilo $script:DemoTrabajo @{ Servidor = (Get-PGDemoRuta $dns); Job = $Matches[1]; Objetivos = $script:DemoMeta } }
    }
    [pscustomobject]@{ Codigo = 0; Salida = 'SUCCESS (demo)' }
}
function Invoke-PGDemoReinicio { param([string]$DNS) Start-PGDemoHilo $script:DemoReinicio @{ Servidor = (Get-PGDemoRuta $DNS) }; [pscustomobject]@{ Ok = $true; Detalle = 'Reboot ordered (demo)' } }
function Start-PGDemoHilo { param([scriptblock]$Codigo, [hashtable]$P) $ps = [powershell]::Create().AddScript($Codigo.ToString()); foreach ($k in $P.Keys) { [void]$ps.AddParameter($k, $P[$k]) }; [void]$ps.BeginInvoke(); if (-not $global:PGDemoHilos) { $global:PGDemoHilos = New-Object Collections.ArrayList }; [void]$global:PGDemoHilos.Add($ps) }

$script:DemoReinicio = {
    param([string]$Servidor)
    $r = Join-Path $Servidor 'server.json'
    $lee = { Get-Content -LiteralPath $r -Raw | ConvertFrom-Json }; $graba = { param($s) for ($i = 0; $i -lt 10; $i++) { try { $s | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $r -Encoding UTF8 -ErrorAction Stop; return } catch { Start-Sleep -Milliseconds 80 } } }
    Start-Sleep -Seconds 4
    $s = & $lee; $s.Reinicia = 'si'; & $graba $s
    Start-Sleep -Seconds (6 + (Get-Random -Maximum 5))
    $s = & $lee; $s.Reinicia = ''; $s.Arranque = (Get-Date -Format s)
    if ($s.Pendiente) { if ($s.Pendiente.UBR) { $s.UBR = $s.Pendiente.UBR }; if ($s.Pendiente.Net) { $s.Net = $s.Pendiente.Net }; $s.Pendiente = $null; if ($s.PSObject.Properties['Rompe'] -and $s.Rompe) { $s.Web = 'HTTP 503'; $s.Rompe = $false } }
    & $graba $s
}

# What Install-Local.ps1 would do, only writing its files.
$script:DemoTrabajo = {
    param([string]$Servidor, [string]$Job, $Objetivos)
    $base = Join-Path $Servidor 'PatchGuard'; $dir = Join-Path $base $Job; $rs = Join-Path $Servidor 'server.json'
    $t = Get-Content -LiteralPath (Join-Path $dir 'trabajo.json') -Raw | ConvertFrom-Json
    $s = Get-Content -LiteralPath $rs -Raw | ConvertFrom-Json
    $log = { param($m) "$(Get-Date -Format 'HH:mm:ss') $m" | Add-Content -LiteralPath (Join-Path $dir 'install.log') -Encoding UTF8 }
    $est = { param($e, $m, $p, $c = @(), [switch]$Callado) if (-not $Callado) { & $log $m }; $j = @{ Estado = $e; Mensaje = $m; Progreso = $p; Reinicio = $false; Codigos = @($c); Actualizado = (Get-Date -Format s) } | ConvertTo-Json; $f = Join-Path $dir 'estado.json'; for ($i = 0; $i -lt 10; $i++) { try { Set-Content -LiteralPath "$f.tmp" -Value $j -Encoding UTF8 -ErrorAction Stop; Move-Item -LiteralPath "$f.tmp" $f -Force -ErrorAction Stop; return } catch { Start-Sleep -Milliseconds 80 } } }
    $graba = { param($x) for ($i = 0; $i -lt 10; $i++) { try { $x | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $rs -Encoding UTF8 -ErrorAction Stop; return } catch { Start-Sleep -Milliseconds 80 } } }
    $pruebas = {
        $l = @(@{ Id = 'port:445|System'; Tipo = 'port'; Nombre = 'Port 445 (System)'; Valor = 'open'; Ok = $true }, @{ Id = 'port:135|svchost'; Tipo = 'port'; Nombre = 'Port 135 (svchost)'; Valor = 'open'; Ok = $true }, @{ Id = 'svc:BackupAgent'; Tipo = 'service'; Nombre = 'Service Backup Agent'; Valor = 'running'; Ok = $true })
        if ($s.Nombre -like 'FS*') { foreach ($x in 'Accounting', 'Scans', 'Projects') { $l += @{ Id = "share:$x"; Tipo = 'share'; Nombre = "Shared folder $x"; Valor = 'available'; Ok = $true } } }
        if (@($s.Roles) -contains 'IIS') { $l += @{ Id = 'web:Default'; Tipo = 'web'; Nombre = 'Default Web Site'; Valor = $s.Web; Ok = ($s.Web -eq 'HTTP 200') }; $l += @{ Id = 'pool:App'; Tipo = 'pool'; Nombre = 'Application pool DefaultAppPool'; Valor = 'started'; Ok = $true } }
        if (@($s.Roles) -contains 'DC') { $l += @{ Id = 'dc:ldap'; Tipo = 'dc'; Nombre = 'Active Directory answers'; Valor = 'yes'; Ok = $true }; $l += @{ Id = 'dc:sysvol'; Tipo = 'dc'; Nombre = 'SYSVOL is shared'; Valor = 'yes'; Ok = $true } }
        if (@($s.Roles) -contains 'SQL') { foreach ($x in 'SALES', 'REPORTS') { $l += @{ Id = "sql:$x"; Tipo = 'sql'; Nombre = "SQL instance $x"; Valor = 'answers, 6 databases'; Ok = $true } } }
        $l | ForEach-Object { $_.Normal = $false; $_.Leve = $false; [pscustomobject]$_ } }
    & $est 'IN PROGRESS' 'Started' $null
    $punto = Join-Path $base "_restore"; New-Item $punto -ItemType Directory -Force | Out-Null; $rp = Join-Path $punto "restore_$($t.Punto).json"
    if ($t.Modo -eq 'Health') {
        $p = @(& $pruebas); Start-Sleep -Milliseconds (1200 + (Get-Random -Maximum 1500)); @{ Fecha = (Get-Date -Format s); Pruebas = $p; Errores = @() } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $dir 'salud.json') -Encoding UTF8
        & $est 'OK' "$($p.Count) checks" 100; return
    }
    if ($t.Modo -eq 'Search') { Start-Sleep 2; & $est 'OK' 'Search finished' 100 @($t.Pasos | ForEach-Object { "$($_.Etiqueta): OFFERED" }); return }
    if ($t.Modo -eq 'Check') {
        Start-Sleep 3
        $a = Get-Content -LiteralPath $rp -Raw | ConvertFrom-Json; $h = @(& $pruebas); $idx = @{}; foreach ($x in $h) { $idx[$x.Id] = $x }
        $d = @(foreach ($x in $a.Salud.Pruebas) { $y = $idx[$x.Id]; [pscustomobject]@{ Tipo = $x.Tipo; Nombre = $x.Nombre; Antes = $x.Valor; Ahora = $y.Valor; Leve = $false; Resultado = $(if ($x.Ok -and $y.Ok) { 'SAME' } elseif ($x.Ok) { 'BROKEN' } elseif ($y.Ok) { 'FIXED' } else { 'ALREADY' }); Nota = $(if ($x.Ok -and -not $y.Ok) { "still worked on $(Get-Date -Format 'yyyy-MM-dd HH:mm'), before rebooting" } else { '' }) } })
        @{ Antes = $a.Creado; Ahora = (Get-Date -Format s); Diferencias = $d } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $dir 'salud.json') -Encoding UTF8
        $mal = @($d | Where-Object { $_.Resultado -eq 'BROKEN' })
        if ($mal.Count) { & $est 'SERVICES DOWN' "it no longer works: $(@($mal | ForEach-Object { "$($_.Nombre) ($($_.Antes) before, $($_.Ahora) now)" }) -join '; ')" 100 } else { & $est 'OK' "$(@($d | Where-Object { $_.Resultado -eq 'SAME' }).Count) of $($d.Count) checks the same" 100 }
        return
    }
    if ($t.Modo -eq 'Rollback') {
        $a = Get-Content -LiteralPath $rp -Raw | ConvertFrom-Json
        foreach ($i in 0..20) { & $est 'IN PROGRESS' 'Uninstalling the patches added after the restore point' ($i * 5) -Callado:($i -gt 0); Start-Sleep -Milliseconds 500 }
        $s.Pendiente = @{ UBR = $a.UBR; Net = $a.Net }; & $graba $s; & $est 'REBOOT' "Uninstalled. Reboot to go back to build $($a.Build).$($a.UBR)" 100; return
    }
    $p = @(& $pruebas); $mal = @($p | Where-Object { -not $_.Ok }).Count
    & $est 'IN PROGRESS' "$($p.Count) checks done, $(if ($mal) { "$mal already failing" } else { 'all correct' })" $null; Start-Sleep -Milliseconds 900
    if (-not (Test-Path $rp)) { @{ Version = 1; Creado = (Get-Date -Format s); Build = $s.Build; UBR = $s.UBR; Net = $s.Net; Paquetes = @(1..214 | ForEach-Object { "Package_$_" }); Servicios = @(1..61); IIS = @(); Agregados = @(); Registrado = $false; Salud = @{ Pruebas = $p; Errores = @() } } | ConvertTo-Json -Depth 5 | Set-Content $rp -Encoding UTF8 }
    & $est 'IN PROGRESS' "Restore point created: build $($s.Build).$($s.UBR), 214 packages, 61 services" $null; Start-Sleep -Milliseconds 900
    $n = 0; $pasos = @($t.Pasos); $meta = @{}
    foreach ($q in $pasos) {
        $n++; & $est 'IN PROGRESS' "Installing $($q.Etiqueta) (DISM), step $n of $($pasos.Count)" 0
        $v = 3 + (Get-Random -Maximum 3); $x = 0; while ($x -lt 100) { $x = [math]::Min(100, $x + $v); & $est 'IN PROGRESS' "Installing $($q.Etiqueta) (DISM), step $n of $($pasos.Count)" $x -Callado; Start-Sleep -Milliseconds 550 }
        & $log "$($q.Etiqueta) installed"
        if ($q.Familia -eq 'Windows') { $meta.UBR = $Objetivos[[string]$s.Build] } elseif ($q.Familia -eq 'DotNet') { $meta.Net = '4.8.4813.0' } elseif ($q.Familia -eq 'SQL') { $s = Get-Content -LiteralPath $rs -Raw | ConvertFrom-Json; foreach ($i in $s.SQL) { $i.Version = '16.0.1230.4' }; & $graba $s }
    }
    $s = Get-Content -LiteralPath $rs -Raw | ConvertFrom-Json; $s.Pendiente = $meta; & $graba $s
    $a = Get-Content -LiteralPath $rp -Raw | ConvertFrom-Json; $a.Agregados = @($pasos | ForEach-Object { "Package_for_RollupFix~31bf3856ad364e35~amd64~~$($_.Etiqueta)" }); $a.Registrado = $true; $a | ConvertTo-Json -Depth 5 | Set-Content $rp -Encoding UTF8
    & $est 'REBOOT' "Installed: $(@($pasos | ForEach-Object { $_.Etiqueta }) -join ', '). Reboot when finished" 100
}

function Get-PGDemoSondas {
    @{
        Dns = { param($dns) @{ Ok = $true; Detalle = '10.0.0.10' } }
        Tcp = { param($dns, $puerto, $ms) Start-Sleep -Milliseconds 60; if (Test-PGDemoPuerto $dns $puerto) { @{ Ok = $true; Detalle = "port $puerto open" } } else { @{ Ok = $false; Detalle = "port $puerto closed or filtered" } } }
        Vida = { param($dns, $nombre) @{ Ping = $false; Vecino = $true; Ultimo = (Get-Date).AddDays(-3) } }
        Registro = { param($dns) $s = Read-PGDemo $dns; if ($s.Registro) { @{ Ok = $true; Detalle = "build $($s.Build)" } } else { @{ Ok = $false; Detalle = 'The network path was not found.' } } }
        Escritura = { param($dns) @{ Ok = $true; Detalle = 'can write to C$' } }
        Disco = { param($dns) $s = Read-PGDemo $dns; @{ Ok = $true; Detalle = "$($s.GB) GB free on C:"; GB = $s.GB } }
        Tareas = { param($dns) $s = Read-PGDemo $dns; if ($s -and $s.PSObject.Properties['Firewall'] -and $s.Firewall) { @{ Ok = $false; Detalle = 'blocked by the firewall of the server'; Firewall = $true } } else { @{ Ok = $true; Detalle = 'can create scheduled tasks' } } }
    }
}
function Repair-PGDemo { param([string[]]$Servidores) foreach ($n in @($Servidores | Select-Object -Unique)) { $dns = "$($n.ToLower()).client.local"; $s = Read-PGDemo $dns; if (-not $s) { continue }
        if (-not $s.Acceso) { if ($s.PSObject.Properties['Abre'] -and $s.Abre -contains 5985) { $o = Open-PGAcceso $n $dns; Write-PGLog "${n}: $($o.Detalle) (demo)" }; continue }
        if (-not $s.Registro) { $s.Registro = $true; Write-PGDemo $s; Write-PGLog "${n}: Remote Registry service started (demo)" }
        if ($s.PSObject.Properties['Firewall'] -and $s.Firewall) { [void](Set-PGFirewallTareas $n $dns); Write-PGLog "${n}: firewall open only for this machine (demo)" }
        if ([double]$s.GB -lt 10) { $o = Clear-PGEspacio $n $dns; Write-PGLog "${n}: $($o.Detalle) (demo)" } } }
function Set-PGDemoFirewall { param([string]$DNS, [bool]$Abierto) Start-Sleep 2; $s = Read-PGDemo $DNS; $s | Add-Member -NotePropertyName Firewall -NotePropertyValue (-not $Abierto) -Force; Write-PGDemo $s }
# The policy of the demo arrives in 15 seconds, not in two hours.
function Test-PGDemoPuerto { param([string]$DNS, [int]$Puerto) $s = Read-PGDemo $DNS
    if ($s -and -not $s.Acceso -and $s.PSObject.Properties['Politica'] -and ((Get-Date) - [datetime]$s.Politica).TotalSeconds -gt 15) { $s.Acceso = $true; Write-PGDemo $s }
    [bool]($s -and ($s.Acceso -or ($s.PSObject.Properties['Abre'] -and $s.Abre -contains $Puerto))) }
function Set-PGDemoAcceso { param([string]$DNS, [switch]$Politica) Start-Sleep 2; $s = Read-PGDemo $DNS; if ($Politica) { $s | Add-Member -NotePropertyName Politica -NotePropertyValue (Get-Date -Format s) -Force } else { $s.Acceso = $true }; Write-PGDemo $s }
function Clear-PGDemoEspacio { param([string]$DNS) foreach ($p in 1..6) { Write-PGAvance "Emptying the Windows Update cache, $($p * 40) of 240"; Start-Sleep -Milliseconds 400 }; Write-PGAvance -Fin; $s = Read-PGDemo $DNS; $a = $s.GB; $s.GB = 13.1; Write-PGDemo $s; [pscustomobject]@{ Ok = $true; Antes = $a; Libre = 13.1; Detalle = "it had $a GB free and now it has 13.1 GB" } }
