#requires -Version 5.1
<#
    PatchGuard - Data and operations of the window (PatchGuard.App.ps1).
    Two parts: Get-PGApp* read local files and build the rows of each table; Invoke-PGAppOperacion runs one operation of the engine
    in the background runspace. Nothing here draws anything, so it can be tested without a window.
#>
$script:Raiz = $PSScriptRoot
$script:Codigo = $PSScriptRoot

function Initialize-PGApp { param([string]$Ruta) $script:Raiz = $Ruta; Initialize-PGInstalacion -Ruta $Ruta; [void](Initialize-PGSesion -Ruta $Ruta) }
function Get-PGAppConfig { Get-Content -LiteralPath (Join-Path $script:Raiz 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json }

#region Names and texts --------------------------------------------------------------------

# code -> mark, text, color (red, amber, green, dim, ink), order. The marks are the LEDs of the old rack.
$script:Estados = @{
    exposed     = 'x', 'Exposed', 'red', 1
    failed      = 'x', 'Failed', 'red', 0
    services    = 'x', 'Something stopped', 'red', 0
    installing  = '~', 'Installing', 'green', 0
    copying     = '~', 'Copying', 'green', 0
    rebooting   = '~', 'Rebooting', 'green', 0
    noanswer    = '~', 'Still installing', 'green', 0
    reboot      = '!', 'Needs reboot', 'amber', 2
    continue    = '!', 'Next patch ready', 'amber', 2
    verify      = '!', 'To verify', 'amber', 2
    outdated    = '-', 'Outdated', 'ink', 3
    review      = '?', 'To review', 'amber', 4
    unsupported = '#', 'No support', 'amber', 5
    noaccess    = '?', 'No access', 'dim', 6
    rolledback  = '*', 'Rolled back', 'ink', 7
    verified    = '*', 'Verified', 'ink', 7
    ok          = '*', 'Up to date', 'ink', 8
}
function Get-PGAppEstado { param([string]$Codigo) $e = $script:Estados[$Codigo]; if (-not $e) { $e = $script:Estados['review'] }; [pscustomobject]@{ Marca = $e[0]; Texto = $e[1]; Color = $e[2]; Orden = $e[3] } }

$script:DeAnalisis = @{ 'EXPOSED' = 'exposed'; 'REBOOT' = 'reboot'; 'SERVICES' = 'services'; 'OUTDATED' = 'outdated'; 'UNSUPPORTED' = 'unsupported'; 'NO ACCESS' = 'noaccess'; 'REVIEW' = 'review'; 'UP TO DATE' = 'ok' }
$script:DeTablero = @{ 'REBOOT' = 'reboot'; 'FAILED' = 'failed'; 'SERVICES' = 'services'; 'WORKING' = 'noanswer'; 'VERIFY' = 'verify'; 'CONTINUE' = 'continue'; 'ROLLBACK' = 'rolledback'; 'VERIFIED' = 'verified' }

$script:EnUS = [Globalization.CultureInfo]::GetCultureInfo('en-US')
function Format-PGAppFecha {
    param($Fecha, [switch]$Hora)
    if (-not $Fecha) { return '' }
    $f = [datetime]$Fecha; $hoy = (Get-Date).Date
    $d = if ($f.Date -eq $hoy) { 'Today' } elseif ($f.Date -eq $hoy.AddDays(-1)) { 'Yesterday' } elseif ($f.Year -eq $hoy.Year -or ($hoy - $f.Date).TotalDays -lt 300 -and $f -lt $hoy) { $f.ToString('MMM d', $script:EnUS) } else { $f.ToString('MMM d, yyyy', $script:EnUS) }
    if ($Hora) { "$d at $($f.ToString('HH:mm'))" } else { $d }
}
function Format-PGAppMeses { param([string]$Meses) if ($Meses -match '^(\d+)(\+?) mo$') { "$($Matches[1])$($Matches[2]) month$(if ($Matches[1] -ne '1' -or $Matches[2]) { 's' })" } else { '' } }
function Format-PGAppLista { param($Lista, [int]$Max = 0) $l = @($Lista | Where-Object { $_ }); if ($Max -and $l.Count -gt $Max) { return "$(($l | Select-Object -First $Max) -join ', ') and $($l.Count - $Max) more" }; if ($l.Count -le 1) { return "$($l -join '')" }; "$(($l | Select-Object -First ($l.Count - 1)) -join ', ') and $($l[-1])" }

#endregion

#region Reading ----------------------------------------------------------------------------

# Everything the window shows that is saved in files. It does not touch the network.
function Get-PGAppDatos {
    $cfg = Get-PGAppConfig
    $datos = Join-Path $script:Raiz 'Data'
    $ana = $null
    $ra = Join-Path $datos 'analysis.xml'
    if (Test-Path -LiteralPath $ra) { try { $ana = Import-Clixml -LiteralPath $ra } catch { $ana = $null } }
    $excl = @($cfg.Excluir | Where-Object { $_ })
    if ($ana -and $excl.Count) { $ana.Servidores = @($ana.Servidores | Where-Object { $excl -notcontains $_.Nombre }) }
    $plan = Get-PGUltimoPlan
    $filas = @(if ($plan) { Import-PGCsv $plan })
    $salud = @{}
    foreach ($f in @(Get-ChildItem (Join-Path $datos 'health') -Filter '*.json' -ErrorAction SilentlyContinue)) {
        try { $j = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json; $salud[$f.BaseName] = $j } catch { }
    }
    $d = [pscustomobject]@{
        Config = $cfg; Analisis = $ana; Plan = $plan; Filas = $filas; Tablero = @((Get-PGTablero).Servidores | Where-Object { $_ -and $excl -notcontains $_.Nombre }); Registros = @(Get-PGEstado); Reinicios = @(Get-PGReinicios); Salud = $salud
        Fuentes = $(Get-PGAppFuentes); Dominio = ''; Maquina = $(if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [Environment]::MachineName })
    }
    if ($global:PGDemo) { $d.Dominio = 'client.local (demo)'; $d.Maquina = 'DC01' }
    else { try { $d.Dominio = if (Test-PGEnDominio) { [string][DirectoryServices.ActiveDirectory.Domain]::GetComputerDomain().Name } else { '' } } catch { } }
    $d
}

function Get-PGAppFuentes {
    $datos = Join-Path $script:Raiz 'Data'
    $m = @(Get-ChildItem $datos -Filter 'msrc_*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    $k = Get-Item (Join-Path $datos 'kev.json') -ErrorAction SilentlyContinue
    $b = Get-PGLineaBase
    [pscustomobject]@{ Boletines = $m.Count; Msrc = $(if ($m.Count) { $m[0].LastWriteTime }); Kev = $(if ($k) { $k.LastWriteTime }); Base = $(if ($b -and $b.Fecha) { [string]$b.Fecha } else { '' }) }
}

# State of a server: what PatchGuard did to it wins; if there is nothing pending, what the last analysis said.
function Get-PGAppCodigo {
    param($Tab, $Srv)
    $c = if ($Tab) { $script:DeTablero[[string]$Tab.Estado] }
    if ($c) { return $c }
    if ($Srv -and $script:DeAnalisis[[string]$Srv.Estado]) { return $script:DeAnalisis[[string]$Srv.Estado] }
    if ($Tab) { switch ([string]$Tab.Estado) { 'OK' { return 'ok' } 'NO PATCH' { return 'unsupported' } 'NO ACCESS' { return 'noaccess' } 'REVIEW' { return 'review' } } }
    'outdated'
}

# Build of a server: the one of the last verification if it is newer than the analysis.
function Get-PGAppBuild {
    param($Tab, $Srv)
    if ($Tab -and $Tab.Estado -in 'VERIFIED', 'ROLLBACK', 'SERVICES' -and [string]$Tab.Detalle -match '^Build (\d+\.\d+)') { return $Matches[1] }
    if ($Srv -and $Srv.Build) { "$($Srv.Build).$($Srv.UBR)" } else { '' }
}

function Get-PGAppCelda {
    param($Srv, [string]$Patron, [switch]$ConVersion)
    $f = @($Srv.Filas | Where-Object { $_.Componente -match $Patron })
    if (-not $f.Count) { return @('', 'dim') }
    $m = @($f | Where-Object { $_.Estado -ne 'OK' })
    if (-not $m.Count) { return @('OK', 'dim') }
    @("$(if ($m[0].Instalado) { $m[0].Instalado } else { $m[0].Estado.ToLower() })$(if ($m.Count -gt 1) { " +$($m.Count - 1)" })", 'amber')
}

function New-PGAppFila {
    param([string]$Codigo, [hashtable]$Mas)
    $e = Get-PGAppEstado $Codigo
    $o = @{ Est = $Codigo; Marca = $e.Marca; Texto = $e.Texto; Color = $e.Color; SOrden = $e.Orden; Trabaja = ''; Pct = 0; PctTxt = '' }
    foreach ($k in $Mas.Keys) { $o[$k] = $Mas[$k] }
    [pscustomobject]$o
}

# Patching tab: one row per server, grouped by ring.
function Get-PGAppPatching {
    param($D)
    $srv = @{}; foreach ($s in @(if ($D.Analisis) { $D.Analisis.Servidores })) { $srv[[string]$s.Nombre] = $s }
    $fp = @{}; foreach ($g in @($D.Filas | Where-Object { $_.Accion -eq 'Install' } | Group-Object Servidor)) { $fp[$g.Name] = @($g.Group) }
    $anillos = @{}
    $atras = @{}; foreach ($x in @($D.Registros | Sort-Object Inicio, Job)) { $atras[[string]$x.Servidor] = $x.Origen -eq 'Rollback' }
    $r = foreach ($t in $D.Tablero) {
        $n = [string]$t.Nombre; $s = $srv[$n]; $p = @($fp[$n] | Where-Object { $_ })
        $cod = Get-PGAppCodigo $t $s
        $an = if ($p.Count) { [string]$p[0].Anillo } else { '' }
        # What an earlier plan left half done stays on top, in its own group.
        if (-not $p.Count -and $cod -in 'reboot', 'verify', 'continue', 'failed', 'services', 'noanswer') { $an = 'OPEN' }
        $ap = @($p | Where-Object { $_.Aprobar -match '^\s*[ys]' }).Count
        $win = @($p | Where-Object { $_.Componente -eq 'Windows' })[0]
        $sw = if ($s) { @($s.Filas | Where-Object { $_.Componente -eq 'Windows' })[0] }
        $inst = if (Get-PGAppBuild $t $s) { Get-PGAppBuild $t $s } elseif ($win) { ([string]$win.Instalado) -replace '^10\.0\.' } else { '' }
        $obj = if ($cod -in 'verified', 'ok') { '' } elseif ($cod -in 'reboot', 'verify', 'services') { if ($atras[$n]) { 'rolled back' } else { 'installed' } } elseif ($win) { ([string]$win.Objetivo).Split('.')[-1] } elseif ($sw -and $sw.Estado -eq 'OUTDATED') { ([string]$sw.Objetivo).Split('.')[-1] } else { '' }
        $net = if ($s) { Get-PGAppCelda $s '^\.NET' } else { '', 'dim' }
        $sql = if ($s) { Get-PGAppCelda $s '^SQL' } else { '', 'dim' }
        $h = $D.Salud[$n]; $chk = ''
        if ($h) { $df = @($h.Diferencias | Where-Object { $_ }); if ($df.Count) { $chk = "$(@($df | Where-Object { $_.Resultado -in 'SAME', 'FIXED' }).Count) of $($df.Count) same" } }
        if ($an) { if (-not $anillos.ContainsKey($an)) { $anillos[$an] = New-Object Collections.ArrayList }; [void]$anillos[$an].Add([pscustomobject]@{ Est = $cod; Aprobado = $ap }) }
        New-PGAppFila $cod @{ Servidor = $n; Anillo = $an; Rol = $(if ($s) { $s.Roles } elseif ($p.Count) { $p[0].Rol } else { '' }); Windows = $inst; Objetivo = $obj; Atraso = $(if ($s -and $cod -notin 'verified', 'reboot', 'verify', 'services') { Format-PGAppMeses $s.Meses } else { '' })
            Net = $net[0]; NetColor = $net[1]; Sql = $(if ($sql[0] -eq 'OK') { 'OK' } else { $sql[0] }); SqlColor = $sql[1]; Explotadas = $(if ($s -and @($s.CVEs).Count -and $cod -in 'exposed', 'failed', 'installing', 'noanswer') { [string]@($s.CVEs).Count } else { '' }); Pruebas = $chk
            Aprobado = $(if ($ap) { '1' } else { '' }); KB = (@($p | ForEach-Object { $_.KB } | Where-Object { $_ } | Select-Object -Unique) -join ', '); CVE = $(if ($s) { @($s.CVEs) -join ' ' } else { '' }); Nota = [string]$t.Detalle; DNS = $(if ($s) { $s.DNS } elseif ($p.Count) { $p[0].DNS } else { '' }) }
    }
    # Title, order and note of each group.
    $cerrado = { param($x) $x.Est -in 'verified', 'rolledback', 'ok' }
    $num = @($anillos.Keys | Where-Object { $_ -match '^\d+$' } | Sort-Object { [int]$_ })
    $falta = @($num | Where-Object { @($anillos[$_] | Where-Object { -not (& $cerrado $_) }).Count })
    foreach ($f in $r) {
        $a = [string]$f.Anillo; $x = @($anillos[$a] | Where-Object { $_ })
        $tit = ''; $nota = ''; $ord = 90
        if ($a -match '^\d+$') {
            $tit = "Ring $a"; $previo = @($falta | Where-Object { [int]$_ -lt [int]$a })
            $sinAp = @($x | Where-Object { -not $_.Aprobado -and -not (& $cerrado $_) }).Count
            $hechos = @($x | Where-Object { & $cerrado $_ }).Count
            $ord = 10 + [int]$a
            $nota = if ($hechos -eq $x.Count) { $ord = 60 + [int]$a; 'verified' } elseif ($previo.Count) { "opens when ring $($previo[-1]) is verified" } elseif ($sinAp -eq $x.Count) { 'not approved yet' } elseif ($hechos) { "$hechos of $($x.Count) verified" } elseif (@($x | Where-Object { $_.Est -in 'reboot', 'verify', 'continue', 'noanswer', 'failed', 'services' }).Count) { 'in progress' } else { "ready to install$(if ($sinAp) { ", $sinAp not approved" })" }
        }
        elseif ($a -eq 'OPEN') { $tit = 'From an earlier plan'; $nota = 'finish these first'; $ord = 5 }
        elseif ($a -eq 'MANUAL') { $tit = 'Manual'; $nota = 'DC, SQL, Hyper-V and clusters: with a backup'; $ord = 50 }
        elseif ($a -eq 'DEFERRED') { $tit = 'Set aside'; $nota = 'they failed and do not block the next ring'; $ord = 55 }
        elseif ($a) { $tit = 'No ring yet'; $nota = 'use Rings to choose when each one goes'; $ord = 8 }
        else { $tit = 'Nothing to install'; $nota = 'up to date, without support or without access'; $ord = 95 }
        $f | Add-Member -NotePropertyMembers @{ Grupo = $tit; GNota = $nota; GOrden = $ord }
    }
    @($r)
}

# Inventory tab: every server and how it is.
function Get-PGAppInventario {
    param($D)
    $tab = @{}; foreach ($t in $D.Tablero) { $tab[[string]$t.Nombre] = $t }
    foreach ($s in @(if ($D.Analisis) { $D.Analisis.Servidores })) {
        $cod = Get-PGAppCodigo $tab[[string]$s.Nombre] $s
        # Here what counts is how the server is; "verified" is how it got there.
        if ($cod -eq 'verified') { $cod = 'ok' }
        $n = Get-PGAppCelda $s '^\.NET'; $q = Get-PGAppCelda $s '^SQL'
        $anios = @($s.Filas | Where-Object { $_.Componente -match '^SQL (\d{4})' } | ForEach-Object { ([string]$_.Componente).Split(' ')[1] } | Select-Object -Unique) -join ', '
        $yo = Test-PGEsEstaMaquina $s.Nombre $s.DNS
        New-PGAppFila $cod @{ Servidor = [string]$s.Nombre; Sistema = ([string]$s.SO -replace '^Windows ' -replace ' (Standard|Datacenter|Essentials).*$'); Build = (Get-PGAppBuild $tab[[string]$s.Nombre] $s); Rol = $(if ($s.Roles) { $s.Roles } elseif ($s.Build) { 'None' } else { '' })
            Net = $(if (-not $n[0]) { [string]$s.NET } elseif ($n[0] -eq 'OK') { "$($s.NET), OK".TrimStart(', ') } else { "$($s.NET), behind".TrimStart(', ') }); NetColor = $(if ($n[1] -eq 'amber') { 'amber' } else { 'ink' })
            Sql = $(if (-not $q[0]) { '' } elseif ($q[0] -eq 'OK') { "$anios, OK" } else { "$anios, behind" }); SqlColor = $(if ($q[1] -eq 'amber') { 'amber' } else { 'ink' })
            Arranque = (Format-PGAppFecha $s.Arranque); Reinicio = $(if ($s.Reinicio) { 'Pending' } else { '' }); Acceso = $(if ($yo) { 'This machine' } else { ([string]$s.Acceso -replace '^No SMB access \(port 445\)$', 'Port 445 closed') }); AccesoColor = $(if ($s.Error) { 'red' } else { 'ink' })
            KB = (@($s.Filas | ForEach-Object { $_.KB } | Where-Object { $_ } | Select-Object -Unique) -join ', '); CVE = (@($s.CVEs) -join ' '); DNS = [string]$s.DNS
            ArranqueOrden = $(if ($s.Arranque) { ([datetime]$s.Arranque).ToString('s') } else { '' }) }
    }
}

# Vulnerabilities tab: the exploited ones that are open, and the watch list.
function Get-PGAppExplotadas {
    param($D)
    foreach ($c in @(if ($D.Analisis) { $D.Analisis.Explotadas })) {
        [pscustomobject]@{ CVE = [string]$c.CVE; CVSS = $(if ($c.CVSS) { ([double]$c.CVSS).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) } else { '' }); Que = [string]$c.Titulo; Kev = $(if ($c.KEV) { 'Yes' } else { 'No' }); KB = [string]$c.KB; Donde = (@($c.Servidores) -join ', ') }
    }
}
function Get-PGAppVigilancia {
    param($D)
    $vig = @{}; foreach ($g in @(if ($D.Analisis) { $D.Analisis.Vigilancia } ) | Group-Object CVE) { $vig[$g.Name] = @($g.Group) }
    $ord = @{ 'Maximum' = 0; 'Critical' = 1; 'High' = 2 }
    $r = foreach ($w in @(Get-PGListaVigilancia)) {
        $f = @($vig[[string]$w.CVE] | Where-Object { $_ })
        $falta = @($f | Where-Object { $_.Estado -eq 'OUTDATED' } | ForEach-Object { $_.Servidor } | Select-Object -Unique)
        $duda = @($f | Where-Object { $_.Estado -notin 'OUTDATED', 'OK' } | ForEach-Object { $_.Servidor } | Select-Object -Unique)
        $res, $col = if (-not $D.Analisis) { 'Not analyzed', 'dim' } elseif (-not $f.Count) { 'No servers with that role', 'dim' } elseif ($falta.Count) { 'Patch', 'red' } elseif (@($f | Where-Object { $_.Estado -notin 'OUTDATED', 'OK', 'NO MSRC DATA' }).Count) { 'Review', 'amber' } elseif ($duda.Count) { 'Not in the bulletins', 'dim' } else { 'Correct', 'ink' }
        [pscustomobject]@{ CVE = [string]$w.CVE; Prioridad = [string]$w.Prioridad; Componente = [string]$w.Componente; Rol = (@($w.Roles) -join ', '); Aplica = [string]@($f | ForEach-Object { $_.Servidor } | Select-Object -Unique).Count; Falta = [string]$falta.Count; Duda = [string]$duda.Count; Resultado = $res; Color = $col
            FaltaColor = $(if ($falta.Count) { 'red' } else { 'ink' }); Impacto = [string]$w.Impacto; Nota = [string]$w.Nota; Donde = ($falta -join ', '); DudaDonde = ($duda -join ', '); KB = (@($f | Where-Object { $_.Estado -eq 'OUTDATED' } | ForEach-Object { $_.KB } | Where-Object { $_ } | Select-Object -Unique) -join ', ')
            Orden = $(if ($ord.ContainsKey([string]$w.Prioridad)) { $ord[[string]$w.Prioridad] } else { 3 }) }
    }
    @($r | Sort-Object Orden, @{ Expression = { [int]$_.Falta }; Descending = $true }, CVE)
}

# Packages tab: what the plan (or, without a plan, the analysis) needs, and whether it is in Packages\.
function Get-PGAppPaquetes {
    param($D)
    $nec = @()
    if ($D.Plan) { $f = @(Get-PGFilasInstalables -Plan $D.Plan); if (-not $f.Count) { $f = @($D.Filas | Where-Object { $_.Accion -eq 'Install' }) }; if ($f.Count) { $nec = @(Get-PGPaquetesNecesarios $f) } }
    $vistos = @{}
    foreach ($n in $nec) {
        $q = Find-PGPaquete -Raiz $script:Raiz -Build $n.Build -KBs $n.KBs
        $so = Get-PGSOCatalogo $n.Build
        $net = @($D.Filas | Where-Object { $n.Servidores -contains $_.Servidor -and $_.Componente -like '.NET*' -and @(([string]$_.KB) -split ',\s*' | Where-Object { $n.KBs -contains $_ }).Count })[0]
        $sha = ''
        if ($q) { $vistos[$q.Archivo] = $true; $sha = Get-PGAppHash $q.Archivo }
        [pscustomobject]@{ Marca = $(if ($q) { '*' } else { '-' }); Texto = $(if ($q) { 'Ready' } else { 'Missing' }); Color = $(if ($q) { 'ink' } else { 'amber' }); Trabaja = ''; Pct = 0; PctTxt = ''; KB = [string]$n.Etiqueta
            Para = $(if ($net) { "$($net.Componente) on $(if ($so) { $so.Nombre } else { $n.Build })" } elseif ($so) { $so.Nombre } else { "build $($n.Build)" }); Servidores = (@($n.Servidores) -join ', '); MB = $(if ($q) { '{0:N0} MB' -f $q.MB } else { '' }); SHA = $sha; Build = [string]$n.Build; Archivo = $(if ($q) { $q.Archivo } else { '' }) }
    }
    # Files that are there but this plan does not need.
    foreach ($a in @(Get-ChildItem (Join-Path $script:Raiz 'Packages') -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -match '(?i)^\.(msu|cab|exe)$' -and -not $vistos[$_.FullName] })) {
        $b = Split-Path (Split-Path $a.FullName -Parent) -Leaf; $so = Get-PGSOCatalogo $b
        [pscustomobject]@{ Marca = '*'; Texto = 'Not needed now'; Color = 'dim'; Trabaja = ''; Pct = 0; PctTxt = ''; KB = $(if ($a.Name -match '(?i)kb\d{6,8}') { $Matches[0].ToUpper() } else { $a.Name }); Para = $(if ($so) { $so.Nombre } else { '' }); Servidores = ''; MB = '{0:N0} MB' -f ($a.Length / 1MB); SHA = (Get-PGAppHash $a.FullName); Build = $b; Archivo = $a.FullName }
    }
}
# SHA256 that the engine already calculated for that file (it is not calculated here: it is slow).
function Get-PGAppHash {
    param([string]$Archivo)
    $h = "$Archivo.sha256"
    try { if ((Test-Path -LiteralPath $h) -and (Get-Item -LiteralPath $h).LastWriteTime -ge (Get-Item -LiteralPath $Archivo).LastWriteTime) { $t = (Get-Content -LiteralPath $h -Raw); if ($t -match '\b([0-9A-Fa-f]{64})\b') { return $Matches[1].Substring(0, 8).ToLower() + '...' } } } catch { }
    ''
}

# Reports tab.
function Get-PGAppReportes {
    $dir = Join-Path $script:Raiz 'Reports'
    $lista = Join-Path (Join-Path $script:Raiz 'Data') 'reports.csv'
    $dat = @{}; if (Test-Path $lista) { foreach ($x in @(Import-PGCsv $lista)) { $dat[[string]$x.Archivo] = $x } }
    foreach ($f in @(Get-ChildItem $dir -Filter 'PatchGuard_*.html' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)) {
        $x = $dat[$f.Name]
        $fecha = if ($x) { [datetime]$x.Fecha } else { $f.LastWriteTime }
        [pscustomobject]@{ Fecha = (Format-PGAppFecha $fecha -Hora); FechaOrden = $fecha.ToString('s'); Total = "$(if ($x) { $x.Total })"; Exp = "$(if ($x) { $x.Expuesto })"; ExpColor = $(if ($x -and [int]$x.Expuesto) { 'red' } else { 'ink' }); Atras = "$(if ($x) { $x.Outdated })"; Fin = "$(if ($x) { $x.ToFinish })"; FinColor = $(if ($x -and [int]$x.ToFinish) { 'amber' } else { 'ink' })
            Ok = "$(if ($x) { $x.UpToDate })"; Sin = "$(if ($x) { $x.Unsupported })"; NoAcc = "$(if ($x) { $x.NoAccess })"; Enviado = $(if ($x -and $x.Enviado) { [string]$x.Enviado } else { 'Not sent' }); EnviadoColor = $(if ($x -and $x.Enviado) { 'ink' } else { 'dim' })
            Html = $f.FullName; Csv = $(if (Test-Path -LiteralPath ([IO.Path]::ChangeExtension($f.FullName, '.csv'))) { [IO.Path]::ChangeExtension($f.FullName, '.csv') } else { '' }) }
    }
}
function Get-PGAppArchivos {
    param($D)
    $r = Join-Path $script:Raiz 'Reports'; $l = Join-Path $script:Raiz 'Logs'
    $ult = { param($Dir, $Filtro) Get-ChildItem $Dir -Filter $Filtro -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1 }
    $def = @(
        @('Domain analysis', (& $ult $r 'Analysis_*.csv'), 'Roles of each server and the patches it needs', 'CSV'),
        @('Watch list', (& $ult $r 'Watchlist_*.csv'), 'The vulnerabilities you follow against the servers with that role', 'CSV'),
        @('Patch plan', $(if ($D.Plan) { Get-Item -LiteralPath $D.Plan }), 'Rings, approvals and KBs of each server', 'CSV'),
        @('Requirements', (& $ult $l 'Requirements_*.csv'), 'Permissions, connections and access', 'CSV'),
        @('Installation logs', (& $ult $l 'Install_*.log'), "One per server and installation, $(@(Get-ChildItem $l -Filter 'Install_*.log' -ErrorAction SilentlyContinue).Count) files", 'Folder'),
        @('PatchGuard log', (& $ult $l 'PatchGuard_*.log'), 'Everything it did that day', 'Log'))
    foreach ($x in $def) { if ($x[1]) { [pscustomobject]@{ Archivo = $x[0]; Fecha = (Format-PGAppFecha $x[1].LastWriteTime -Hora); Que = $x[2]; Abrir = $x[3]; Ruta = $(if ($x[3] -eq 'Folder') { Split-Path $x[1].FullName -Parent } else { $x[1].FullName }) } } }
}
# What changed between a report and the one before it.
function Get-PGAppCambios {
    param([string]$Html)
    $dir = Join-Path (Join-Path $script:Raiz 'Data') 'states'
    $este = Join-Path $dir ([IO.Path]::GetFileNameWithoutExtension($Html) + '.csv')
    if (-not (Test-Path -LiteralPath $este)) { return [pscustomobject]@{ Hay = $false; Contra = $null; Filas = @(); Iguales = 0 } }
    $antes = Get-ChildItem $dir -Filter '*.csv' | Where-Object { $_.Name -lt (Split-Path $este -Leaf) } | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $antes) { return [pscustomobject]@{ Hay = $false; Contra = $null; Filas = @(); Iguales = 0 } }
    $a = @{}; foreach ($x in @(Import-PGCsv $antes.FullName)) { $a[[string]$x.Servidor] = $x }
    $txt = { param($x) (Get-PGAppEstado $script:DeAnalisis[[string]$x.Estado]).Texto }
    $reg = @(Get-PGEstado); $ig = 0; $vistos = @{}
    $f = foreach ($x in @(Import-PGCsv $este)) {
        $vistos[[string]$x.Servidor] = $true; $y = $a[[string]$x.Servidor]
        if ($y -and $y.Estado -eq $x.Estado -and $y.Build -eq $x.Build) { $ig++; continue }
        $u = @($reg | Where-Object { $_.Servidor -eq $x.Servidor -and [datetime]$_.Inicio -ge $antes.LastWriteTime })
        [pscustomobject]@{ Servidor = [string]$x.Servidor; Antes = $(if ($y) { "$(& $txt $y)$(if ($y.Build) { ", $($y.Build)" })" } else { 'Not there' }); Ahora = "$(& $txt $x)$(if ($x.Build) { ", $($x.Build)" })"; Quien = $(if ($u.Count) { 'PatchGuard' } elseif ($y -and $y.Build -ne $x.Build) { 'Someone else' } else { '' }) }
    }
    foreach ($k in $a.Keys) { if (-not $vistos[$k]) { $f = @($f) + [pscustomobject]@{ Servidor = $k; Antes = (& $txt $a[$k]); Ahora = 'Not there any more'; Quien = '' } } }
    [pscustomobject]@{ Hay = $true; Contra = $antes.LastWriteTime; Filas = @($f | Where-Object { $_ }); Iguales = $ig }
}

# Requirements tab: the last check, from its CSV.
function Get-PGAppRequisitos {
    $u = Get-ChildItem (Join-Path $script:Raiz 'Logs') -Filter 'Requirements_*.csv' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $u) { return [pscustomobject]@{ Fecha = $null; Local = @(); Servidores = @(); Crudo = @() } }
    $f = @(Import-PGCsv $u.FullName)
    $loc = foreach ($x in @($f | Where-Object { $_.Grupo -eq 'This machine' })) {
        $m, $t, $c, $o = switch ($x.Estado) { 'OK' { '*', 'Correct', 'ink', 2 } 'WARN' { '!', 'Warning', 'amber', 1 } default { 'x', 'Failed', 'red', 0 } }
        [pscustomobject]@{ Marca = $m; Texto = $t; Color = $c; Trabaja = ''; Pct = 0; PctTxt = ''; Prueba = [string]$x.Prueba; Detalle = $(if ($x.Estado -ne 'OK' -and $x.Solucion) { "$($x.Detalle). $($x.Solucion)" } else { [string]$x.Detalle }); Orden = $o }
    }
    $gpo = Get-PGGpo
    $srv = foreach ($g in @($f | Where-Object { $_.Grupo -ne 'This machine' } | Group-Object Grupo)) {
        $v = @{}; foreach ($x in $g.Group) { $v[[string]$x.Prueba] = $x }
        $mal = @($g.Group | Where-Object { $_.Estado -eq 'FAILED' }); $av = @($g.Group | Where-Object { $_.Estado -eq 'WARN' })
        $rl = @($g.Group | Where-Object { $_.Reparar -and $_.Estado -ne 'OK' } | ForEach-Object { [string]$_.Reparar }); $rep = $rl.Count; $rr = $rl -contains 'RegistroRemoto'
        $m, $t, $c, $o = if ($rep) { '!', 'Fixable', 'amber', 1 } elseif ($mal.Count) { 'x', 'Failed', 'red', 0 } elseif ($av.Count) { '!', 'Warning', 'amber', 1 } else { '*', 'Correct', 'ink', 2 }
        $cel = { param($p, $bien, $nombre) $x = $v[$p]; if (-not $x -or $x.Detalle -like 'skipped:*') { '', 'dim' } elseif ($x.Estado -eq 'OK') { $bien, 'dim' } elseif ($x.Estado -eq 'WARN') { $nombre, 'amber' } else { $nombre, 'red' } }
        $d1 = & $cel 'DNS' 'Correct' 'Not found'; $d2 = & $cel 'SMB 445' 'Yes' $(if ($v['SMB 445'] -and $v['SMB 445'].Detalle -like 'nothing answers*') { 'No answer' } else { 'Closed' }); $d3 = & $cel 'Remote registry' 'Yes' $(if ($rr) { 'Service stopped' } else { 'Denied' }); $d4 = & $cel 'Write to C$' 'Yes' 'Denied'; $d5 = & $cel 'Remote scheduled tasks' 'Yes' $(if ($rl -contains 'Firewall') { 'Firewall' } else { 'Denied' })
        $gb = if ($v['Space on C:'] -and $v['Space on C:'].Detalle -match '^([\d.,]+) GB') { "$($Matches[1]) GB" } else { '' }
        $sol = @($g.Group | Where-Object { $_.Estado -ne 'OK' -and $_.Solucion })[0]
        if ($gpo -and $gpo.Servidores -contains $g.Name -and $v['SMB 445'] -and $v['SMB 445'].Estado -ne 'OK') {
            $hg = [datetime]$gpo.Fecha
            $sol = [pscustomobject]@{ Solucion = $(if (((Get-Date) - $hg).TotalHours -lt 3) { "Waiting for the group policy of $($hg.ToString('HH:mm')). It takes up to 2 hours; Open now does it at once." } else { "The group policy is from $($hg.ToString('yyyy-MM-dd HH:mm')) and it is still closed: it is off, or another firewall blocks it." }) }
        }
        [pscustomobject]@{ Marca = $m; Texto = $t; Color = $c; Trabaja = ''; Pct = 0; PctTxt = ''; Servidor = $g.Name; Nombre = $d1[0]; NombreColor = $d1[1]; P445 = $d2[0]; P445Color = $(if ($rl -contains 'Acceso' -or $rl -contains 'Politica') { 'amber' } else { $d2[1] }); Reg = $d3[0]; RegColor = $(if ($rr) { 'amber' } else { $d3[1] }); C = $d4[0]; CColor = $d4[1]; Tareas = $d5[0]; TareasColor = $(if ($rl -contains 'Firewall') { 'amber' } else { $d5[1] }); Espacio = $gb; Arreglo = $(if ($sol) { [string]$sol.Solucion } else { '' }); Reparable = [bool]$rep; Repara = ($rl -join ','); Orden = $o }
    }
    [pscustomobject]@{ Fecha = $u.LastWriteTime; Local = @($loc | Sort-Object Orden); Servidores = @($srv | Sort-Object Orden, Servidor); Crudo = $f }
}

#endregion

#region Detail of a server -----------------------------------------------------------------

# Lines of the last installation of a server. While it is being installed they are read from the server itself (slow: background only).
function Get-PGAppBitacora {
    param([string]$Servidor, [string]$DNS, [string]$Job)
    $lin = @()
    # Without DNS: the copy that was brought to Logs\ when it finished.
    if (-not $DNS -and $Job) { $f = Join-Path (Join-Path $script:Raiz 'Logs') "Install_${Servidor}_$Job.log"; if (Test-Path -LiteralPath $f) { try { $lin = @(Get-Content -LiteralPath $f -Encoding UTF8 | Where-Object { $_ }) } catch { } } }
    if ($DNS -and $Job) {
        try {
            $fs = [IO.File]::Open((Join-Path (Get-PGRutaRemota $DNS $Job) 'install.log'), [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try { $lin = @((New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)).ReadToEnd() -split '\r?\n' | Where-Object { $_ }) } finally { $fs.Dispose() }
        }
        catch { }
    }
    if (-not $lin.Count) {
        $f = Get-ChildItem (Join-Path $script:Raiz 'Logs') -Filter "Install_${Servidor}_*.log" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($f) { try { $lin = @(Get-Content -LiteralPath $f.FullName -Encoding UTF8 | Where-Object { $_ }) } catch { } }
    }
    foreach ($l in @($lin | Select-Object -Last 200)) { if ($l -match '^(\d\d:\d\d:\d\d) (?:IN PROGRESS - )?(.*)$') { [pscustomobject]@{ Hora = $Matches[1]; Texto = $Matches[2] } } else { [pscustomobject]@{ Hora = ''; Texto = $l } } }
}

function Get-PGAppPruebas {
    param($Salud)
    if (-not $Salud) { return }
    $ord = @('BROKEN', 'UNKNOWN', 'ALREADY', 'FIXED', 'SAME')
    foreach ($x in @($Salud.Diferencias | Where-Object { $_ } | Sort-Object @{ Expression = { [array]::IndexOf($ord, [string]$_.Resultado) } }, Nombre)) {
        $t, $c = switch ($x.Resultado) { 'BROKEN' { if ($x.Leve) { 'To watch', 'amber' } else { 'Broken', 'red' } } 'ALREADY' { 'Already failed', 'amber' } 'UNKNOWN' { 'Not checked', 'amber' } 'FIXED' { 'Works now', 'ink' } default { 'Same', 'dim' } }
        [pscustomobject]@{ Prueba = [string]$x.Nombre; Antes = [string]$x.Antes; Ahora = "$($x.Ahora)$(if ($x.Nota) { ", $($x.Nota)" })"; Resultado = $t; Color = $c }
    }
}

function Get-PGAppHistoria {
    param([string]$Servidor)
    foreach ($h in @(Get-PGReporteHistorial -Dias 730 | Where-Object { $_.Servidor -eq $Servidor })) {
        [pscustomobject]@{ Fecha = (Format-PGAppFecha $h.Fecha -Hora); Cambio = [string]$h.Cambio; Estado = [string]$h.Estado; Detalle = [string]$h.Detalle; Color = $(if ($h.Estado -in 'VERIFIED', 'ROLLED BACK') { 'ink' } elseif ($h.Estado -in 'FAILED', 'ABORTED', 'DID NOT START', 'INTERRUPTED', 'NOT REACHED', 'FAILED REBOOT') { 'red' } else { 'amber' }) }
    }
}

# Restore point saved in the server (it is on the network: background only).
function Get-PGAppPunto {
    param([string]$Servidor)
    $u = Get-PGUltimoRegistro $Servidor
    if (-not $u) { return [pscustomobject]@{ Servidor = $Servidor; Hay = $false; Motivo = 'PatchGuard has not installed anything on it.' } }
    $p = Get-PGPuntoRemoto $u.DNS $u.Plan
    if (-not $p) { return [pscustomobject]@{ Servidor = $Servidor; Hay = $false; Motivo = 'There is no restore point of the last plan on the server (or it does not answer).' } }
    [pscustomobject]@{ Servidor = $Servidor; Hay = $true; Motivo = ''; Creado = (Format-PGAppFecha $p.Creado -Hora); Build = "$($p.Build).$($p.UBR)"; Paquetes = @($p.Paquetes).Count; Servicios = @($p.Servicios).Count; Pruebas = $(if ($p.PSObject.Properties['Salud'] -and $p.Salud) { @($p.Salud.Pruebas).Count } else { 0 }); Agregados = @($p.Agregados | Where-Object { $_ }); Registrado = [bool]$p.Registrado; Estado = [string]$u.Estado; Plan = [string]$u.Plan }
}

#endregion

#region Rings ------------------------------------------------------------------------------

# Servers of the plan with the ring they have (or, with -Reglas, the one that the rules propose) and why.
function Get-PGAppAnillos {
    param([string]$Plan, $Config, [switch]$Reglas)
    $antes = @{}; foreach ($f in @(Import-PGCsv $Plan)) { if (-not $antes[[string]$f.Servidor]) { $antes[[string]$f.Servidor] = $f } }
    $filas = @(if ($Reglas) { Set-PGAprobacionAuto -Plan $Plan -Config $Config -SoloFilas } else { Import-PGCsv $Plan })
    $auto = $Config.Instalacion.Auto
    $r = foreach ($g in @($filas | Where-Object { $_.Accion -eq 'Install' } | Group-Object Servidor)) {
        $p = $g.Group[0]; $rol = @([string]$p.Rol -split ',\s*' | Where-Object { $_ })
        $man = @($rol | Where-Object { $_ -in 'DC', 'SQL', 'Hyper-V', 'Cluster', 'Exchange', 'SharePoint', 'AD FS' })
        $nota = [string]$(if ($p.PSObject.Properties['Nota']) { $p.Nota })
        $u = Get-PGUltimoRegistro $g.Name
        $por = if ($nota -match 'Suspicious target') { 'The target looks wrong: review it before approving' } elseif ($nota -match 'Rolled back') { 'It was rolled back' } elseif (@($auto.Excluir) -contains $g.Name) { 'Left out in Settings' }
            elseif ($p.Anillo -eq 'MANUAL') { if ($man.Count) { "$($man -join ', '): goes apart, with a backup" } else { 'Moved to manual by hand' } } elseif ($p.Anillo -eq 'DEFERRED') { 'It failed and was set aside' }
            elseif ($p.Anillo -eq '1') { if ($g.Name -match '(?i)([-_](t\d+|old|dev|qa)$)|test|prueba') { 'Test server: first to try the patch' } else { 'Pilot: lowest risk of the list' } } elseif (@($rol | Where-Object { $_ -in 'IIS', 'ASP.NET' }).Count) { 'Web server: after the others' } elseif ($p.Anillo -match '^\d+$') { 'No special role' } else { '' }
        [pscustomobject]@{ Servidor = $g.Name; Rol = [string]$p.Rol; Parches = (@($g.Group | ForEach-Object { $_.KB } | Where-Object { $_ } | Select-Object -Unique) -join ', '); Anillo = [string]$p.Anillo; Aprobado = [bool]@($g.Group | Where-Object { $_.Aprobar -match '^\s*[ys]' }).Count; Manual = [bool]($p.Anillo -eq 'MANUAL'); Porque = $por
            Hecho = [bool]($u -and $u.Plan -eq (Split-Path $Plan -Leaf) -and $u.Estado -notin 'FAILED', 'DID NOT START', 'ABORTED', 'NOT REACHED', 'INTERRUPTED') }
    }
    @($r | Sort-Object @{ Expression = { switch -Regex ($_.Anillo) { '^\d+$' { [int]$_; break } 'MANUAL' { 50; break } 'DEFERRED' { 55; break } default { 0 } } } }, Servidor)
}

# Saves the rings and approvals chosen in the window. Cambios: server -> @{ Anillo; Aprobado }.
function Set-PGAppAnillos {
    param([string]$Plan, [hashtable]$Cambios)
    $filas = @(Import-PGCsv $Plan)
    $resp = Join-Path (Split-Path $Plan -Parent) ('backup_' + (Split-Path $Plan -Leaf))
    if (-not (Test-Path -LiteralPath $resp)) { Copy-Item -LiteralPath $Plan $resp }
    $n = @{}
    foreach ($f in $filas) {
        if (-not $f.PSObject.Properties['Nota']) { $f | Add-Member -NotePropertyName Nota -NotePropertyValue '' }
        $c = $Cambios[[string]$f.Servidor]
        if (-not $c -or $f.Accion -ne 'Install' -or $f.Anillo -eq 'MANUAL') { continue }
        $f.Anillo = [string]$c.Anillo
        $f.Aprobar = if ($c.Aprobado) { 'YES' } else { '' }
        if ($c.Aprobado) { $n[[string]$f.Servidor] = $true }
    }
    $filas | Export-PGCsv $Plan
    Write-PGLog "Rings saved: $($n.Count) servers approved ($(@($n.Keys | Sort-Object) -join ', '))"
}

# A new analysis makes a new plan: what was already decided for the same servers is kept (the approval, only if it is the same patch).
function Copy-PGAppAnillos {
    param([string]$Antes, [string]$Nuevo)
    if (-not $Antes -or -not (Test-Path -LiteralPath $Antes) -or $Antes -eq $Nuevo) { return }
    if ((Get-Item -LiteralPath $Antes).LastWriteTime -lt (Get-Date).AddDays(-45)) { return }
    $v = @{}; $an = @{}
    foreach ($f in @(Import-PGCsv $Antes)) { $v["$($f.Servidor)|$($f.Componente)"] = $f; $an[[string]$f.Servidor] = $f }
    $filas = @(Import-PGCsv $Nuevo); $n = 0
    foreach ($f in $filas) {
        $a = $an[[string]$f.Servidor]
        if (-not $f.PSObject.Properties['Nota']) { $f | Add-Member -NotePropertyName Nota -NotePropertyValue '' }
        if ($a -and $f.Anillo -eq 'NO RING' -and $a.Anillo -match '^(\d+|DEFERRED)$') { $f.Anillo = [string]$a.Anillo; if ($a.PSObject.Properties['Nota']) { $f.Nota = [string]$a.Nota }; $n++ }
        elseif ($a -and $a.Anillo -eq 'MANUAL' -and $f.Anillo -ne 'MANUAL') { $f.Anillo = 'MANUAL'; $n++ }
        $m = $v["$($f.Servidor)|$($f.Componente)"]
        if ($m -and $m.KB -eq $f.KB -and $m.Objetivo -eq $f.Objetivo -and $f.Anillo -eq $m.Anillo) { $f.Aprobar = [string]$m.Aprobar }
    }
    if ($n) { $filas | Export-PGCsv $Nuevo; Write-PGLog 'The rings of the previous plan were kept for the servers that are still in this one' }
}

#endregion

#region Settings ---------------------------------------------------------------------------

# JSON with 2 spaces, the same on every PowerShell (ConvertTo-Json of 5.1 leaves a file that is hard to read).
function ConvertTo-PGAppJson {
    param($V, [int]$N = 0)
    $s = '  ' * ($N + 1); $c = '  ' * $N
    if ($null -eq $V) { return 'null' }
    if ($V -is [bool]) { return $V.ToString().ToLower() }
    if ($V -is [string] -or $V -is [char]) { return ('"' + (([string]$V) -replace '\\', '\\' -replace '"', '\"' -replace "`r", '\r' -replace "`n", '\n' -replace "`t", '\t') + '"') }
    if ($V -is [ValueType]) { return ([IFormattable]$V).ToString($null, [Globalization.CultureInfo]::InvariantCulture) }
    if ($V -is [Collections.IDictionary]) { $V = [pscustomobject]$V }
    if ($V -is [Collections.IEnumerable]) {
        $l = @($V); if (-not $l.Count) { return '[]' }
        if (-not @($l | Where-Object { $_ -isnot [string] -and $_ -isnot [ValueType] }).Count) { return '[' + (@($l | ForEach-Object { ConvertTo-PGAppJson $_ }) -join ', ') + ']' }
        return "[`r`n" + (@($l | ForEach-Object { $s + (ConvertTo-PGAppJson $_ ($N + 1)) }) -join ",`r`n") + "`r`n$c]"
    }
    $p = @($V.PSObject.Properties | Where-Object { $_.MemberType -eq 'NoteProperty' }); if (-not $p.Count) { return '{}' }
    "{`r`n" + (@($p | ForEach-Object { "$s`"$($_.Name)`": $(ConvertTo-PGAppJson $_.Value ($N + 1))" }) -join ",`r`n") + "`r`n$c}"
}

# Changes config.json. Cambios: 'Instalacion.EspacioMinimoGB' -> value. The previous file is kept as config.previous.json.
function Set-PGAppConfig {
    param([hashtable]$Cambios)
    $ruta = Join-Path $script:Raiz 'config.json'
    $cfg = Get-PGAppConfig
    foreach ($k in $Cambios.Keys) {
        $o = $cfg; $partes = $k.Split('.')
        for ($i = 0; $i -lt $partes.Count - 1; $i++) {
            if (-not $o.PSObject.Properties[$partes[$i]] -or $null -eq $o.($partes[$i])) { $o | Add-Member -NotePropertyName $partes[$i] -NotePropertyValue ([pscustomobject]@{}) -Force }
            $o = $o.($partes[$i])
        }
        # Changed in place: the file keeps its order.
        if ($o.PSObject.Properties[$partes[-1]]) { $o.($partes[-1]) = $Cambios[$k] } else { $o | Add-Member -NotePropertyName $partes[-1] -NotePropertyValue $Cambios[$k] }
    }
    $t = ConvertTo-PGAppJson $cfg
    [void]($t | ConvertFrom-Json)
    Copy-Item -LiteralPath $ruta (Join-Path $script:Raiz 'config.previous.json') -Force
    Set-Content -LiteralPath $ruta -Value $t -Encoding UTF8
    Write-PGLog "Settings changed: $(@($Cambios.Keys | Sort-Object) -join ', ')"
}

#endregion

#region Operations (background runspace) -----------------------------------------------------

# Asks the person something from an operation and waits for the answer. Botones: @{ Clave; Texto }. Returns the key ('' = closed).
function Read-PGApp {
    param([string]$Titulo, [string]$Texto, $Botones)
    $id = [guid]::NewGuid().ToString('N')
    Send-PGEvento 'pregunta' @{ Id = $id; Titulo = $Titulo; Texto = $Texto; Botones = @($Botones) }
    while (-not $global:PGControl.ContainsKey("R$id")) { if ($global:PGControl.Cerrar) { return '' }; Start-Sleep -Milliseconds 150 }
    $r = [string]$global:PGControl["R$id"]; $global:PGControl.Remove("R$id"); $r
}

function Write-PGAppPaso { param([int]$N, [int]$De, [string]$Texto) Send-PGEvento 'paso' @{ N = $N; De = $De; Texto = $Texto }; Write-PGLog $Texto }

function Get-PGAppCorrecciones {
    param($Cfg)
    $r = Join-Path (Join-Path $script:Raiz 'Data') 'correcciones.xml'
    if (-not (Test-Path $r)) { Update-PGFuentes $Cfg }
    $c = @(if (Test-Path $r) { Import-Clixml $r })
    if (-not $c.Count) { Write-PGLog 'No Microsoft bulletins: only the local baseline (baseline.json) is used' 'WARN' }
    $c
}

function Get-PGAppLectura {
    param($Cfg, [int]$Hilos = 10)
    $r = Join-Path (Join-Path $script:Raiz 'Data') 'inventario.xml'
    $srv = @(Get-PGServidores $Cfg)
    if (-not $srv.Count) { throw 'No servers were found' }
    $inv = @(Get-PGInventario -Servidores $srv -Hilos $Hilos -TimeoutMs $Cfg.TimeoutPuertoMs | Group-Object Nombre | ForEach-Object { $_.Group[0] })
    $inv | Export-Clixml $r
    $sin = @($inv | Where-Object { -not $_.Build })
    Write-PGLog "Inventory finished: $($inv.Count - $sin.Count) with access, $($sin.Count) without access"
    foreach ($s in $sin) { Write-PGLog "No access: $($s.Nombre) ($($s.Error))" 'WARN' }
    $inv
}

# Reads some servers again and compares them: after a reboot what was read before is old (build, last boot, what is missing).
function Update-PGAppServidores {
    param($Cfg, [string[]]$Servidores, [int]$Hilos = 10)
    $inv = @(Get-PGAppInventarioGuardado)
    $q = @($inv | Where-Object { $Servidores -contains $_.Nombre -and $_.DNS }); if (-not $q.Count) { return }
    try {
        Write-PGLog "Reading again: $(@($q | ForEach-Object { $_.Nombre }) -join ', ')"
        $n = @(Get-PGInventario -Servidores @($q | ForEach-Object { [pscustomobject]@{ Nombre = $_.Nombre; DNS = $_.DNS; SO_AD = $null; EsDC = $_.EsDC; UltimoLogon = $_.UltimoLogon } }) -Hilos $Hilos -TimeoutMs $Cfg.TimeoutPuertoMs | Where-Object { $_.Build })
        if (-not $n.Count) { return }
        $nom = @($n | ForEach-Object { $_.Nombre })
        $nuevo = @($inv | Where-Object { $nom -notcontains $_.Nombre }) + $n
        $ri = Join-Path (Join-Path $script:Raiz 'Data') 'inventario.xml'; $f = (Get-Item $ri).LastWriteTime
        $nuevo | Export-Clixml $ri; (Get-Item $ri).LastWriteTime = $f
        [void](Invoke-PGAppEvaluacion $Cfg $nuevo)
    }
    catch { Write-PGLog "They could not be read again: $($_.Exception.Message)" 'WARN' }
}

function Get-PGAppInventarioGuardado { $r = Join-Path (Join-Path $script:Raiz 'Data') 'inventario.xml'; if (Test-Path $r) { @(Import-Clixml $r) } }

# Compares an inventory with the vulnerabilities. With -Reporte it also writes the html; without it, only what the window shows.
function Invoke-PGAppEvaluacion {
    param($Cfg, $Inv, [switch]$Reporte)
    $corr = @(Get-PGAppCorrecciones $Cfg)
    $eval = @(Get-PGEvaluacion -Inventario $Inv -Correcciones $corr -Config $Cfg)
    $lista = @(Get-PGListaVigilancia)
    $vig = @(if ($lista.Count) { Get-PGVigilancia -Inventario $Inv -Correcciones $corr -Lista $lista })
    $ri = Join-Path (Join-Path $script:Raiz 'Data') 'inventario.xml'
    $p = @{ Evaluacion = $eval; Inventario = $Inv; Config = $Cfg; Correcciones = $corr; Vigilancia = $vig; FechaInventario = $(if (Test-Path $ri) { (Get-Item $ri).LastWriteTime }) }
    $html = ''
    if ($Reporte) { $html = Export-PGReporte @p; if ($lista.Count) { Show-PGVigilancia -Inventario $Inv -Vigilancia $vig -Lista $lista -Config $Cfg -Evaluacion $eval } } else { [void](Save-PGAnalisis @p) }
    [pscustomobject]@{ Eval = $eval; Vig = $vig; Html = $html }
}

function Invoke-PGAppOperacion {
    param([string]$Nombre, [hashtable]$P = @{})
    $cfg = Get-PGAppConfig
    $hilos = if ($P.Hilos) { $P.Hilos } else { 10 }
    $demo = @{}; if ($global:PGDemo) { $demo = @{ Sondas = (Get-PGDemoSondas); SinInternet = $true } }
    switch ($Nombre) {
        'analizar' {
            Write-PGAppPaso 1 4 'Updating the vulnerabilities (Microsoft and CISA)'
            Update-PGFuentes $cfg
            Write-PGAppPaso 2 4 'Reading the servers'
            $inv = @(Get-PGAppLectura $cfg $hilos)
            Write-PGAppPaso 3 4 'Comparing the servers with the vulnerabilities'
            $antes = Get-PGUltimoPlan
            $e = Invoke-PGAppEvaluacion $cfg $inv -Reporte
            Show-PGAnalisis -Inventario $inv -Evaluacion $e.Eval -Config $cfg
            Write-PGAppPaso 4 4 'Creating the plan'
            $plan = New-PGPlan -Inventario $inv -Evaluacion $e.Eval -Config $cfg -Vigilancia $e.Vig
            if ($plan) { Copy-PGAppAnillos $antes $plan }
            $sinAp = 0
            if ($plan) { $sinAp = @(Import-PGCsv $plan | Where-Object { $_.Accion -eq 'Install' -and $_.Anillo -ne 'MANUAL' -and -not "$($_.Aprobar)".Trim() } | Select-Object -ExpandProperty Servidor -Unique).Count }
            [pscustomobject]@{ Plan = $plan; SinAprobar = $sinAp; Servidores = $inv.Count }
        }
        'inventario' {
            Write-PGAppPaso 1 2 'Reading the servers'
            $inv = @(Get-PGAppLectura $cfg $hilos)
            Write-PGAppPaso 2 2 'Comparing the servers with the vulnerabilities'
            [void](Invoke-PGAppEvaluacion $cfg $inv)
            [pscustomobject]@{ Servidores = $inv.Count; SinAcceso = @($inv | Where-Object { -not $_.Build }).Count }
        }
        'leeruno' {
            $inv = @(Get-PGAppInventarioGuardado)
            Write-PGAppPaso 1 2 "Reading $($P.Servidor)"
            $a = @($inv | Where-Object { $_.Nombre -eq $P.Servidor })[0]
            $s = if ($a -and $a.DNS) { [pscustomobject]@{ Nombre = $a.Nombre; DNS = $a.DNS; SO_AD = $null; EsDC = $a.EsDC; UltimoLogon = $a.UltimoLogon } } else { [pscustomobject]@{ Nombre = $P.Servidor; DNS = $(if ($P.DNS) { $P.DNS } else { $P.Servidor }); SO_AD = $null; EsDC = $false; UltimoLogon = $null } }
            $n = @(Get-PGInventario -Servidores @($s) -TimeoutMs $cfg.TimeoutPuertoMs)[0]
            $nuevo = @($inv | Where-Object { $_.Nombre -ne $P.Servidor -and $_.Nombre -ne $n.Nombre }) + $n
            $ri = Join-Path (Join-Path $script:Raiz 'Data') 'inventario.xml'; $f = if (Test-Path $ri) { (Get-Item $ri).LastWriteTime }
            $nuevo | Export-Clixml $ri
            # The date of the inventory is that of the last full reading, not that of this server.
            if ($f) { (Get-Item $ri).LastWriteTime = $f }
            Write-PGAppPaso 2 2 'Comparing it with the vulnerabilities'
            [void](Invoke-PGAppEvaluacion $cfg $nuevo)
            [pscustomobject]@{ Servidor = $n.Nombre; Error = [string]$n.Error; Acceso = [bool]$n.Build }
        }
        'fuentes' {
            Write-PGAppPaso 1 2 'Updating the vulnerabilities (Microsoft and CISA)'
            Update-PGFuentes $cfg -Forzar:([bool]$P.Forzar)
            $inv = @(Get-PGAppInventarioGuardado)
            if ($inv.Count) { Write-PGAppPaso 2 2 'Comparing the saved inventory with them'; [void](Invoke-PGAppEvaluacion $cfg $inv) }
            [pscustomobject]@{ Comparado = [bool]$inv.Count }
        }
        'reporte' {
            if ($P.Todo) { Write-PGAppPaso 1 3 'Updating the vulnerabilities (Microsoft and CISA)'; Update-PGFuentes $cfg; Write-PGAppPaso 2 3 'Reading the servers'; $inv = @(Get-PGAppLectura $cfg $hilos); Write-PGAppPaso 3 3 'Writing the report' }
            else { $inv = @(Get-PGAppInventarioGuardado); if (-not $inv.Count) { throw 'There is no inventory yet. Use "Update, read and generate"' }; Write-PGAppPaso 1 1 'Writing the report' }
            [pscustomobject]@{ Html = (Invoke-PGAppEvaluacion $cfg $inv -Reporte).Html }
        }
        'correo' { Send-PGReporte -Html $P.Html -Config $cfg -Para $P.Para; [pscustomobject]@{ Para = @($P.Para) -join ', ' } }
        'oferta' { Test-PGOferta -Plan $P.Plan -Config $cfg -Servidor $P.Servidores }
        'descargar' {
            $ok = Invoke-PGDescargaPaquetes -Plan $P.Plan -Config $cfg -SinPreguntar
            $al = Get-PGUltimoAlcance
            [pscustomobject]@{ Ok = [bool]$ok; Bloqueado = [bool]($al -and -not $al.Ok); Motivo = $(if ($al) { [string]$al.Motivo } else { '' }) }
        }
        'previas' {
            $filas = @(Get-PGFilasInstalables -Plan $P.Plan -Servidor $P.Servidores)
            $srv = @($filas | Group-Object Servidor | ForEach-Object { [pscustomobject]@{ Servidor = $_.Name; DNS = $_.Group[0].DNS } })
            @(Get-PGFallasPrevias -Servidores $srv -Config $cfg)
        }
        'instalar' {
            $srv = @($P.Servidores); $an = [string]$P.Anillo
            if ($P.Mover) { [void](Move-PGAManual -Plan $P.Plan -Servidores @($P.Mover)) }
            if ($P.Origen -eq 'Packages') { if (-not $P.Simular -or $true) { if (-not (Invoke-PGDescargaPaquetes -Plan $P.Plan -Anillo $an -Servidor $srv -Config $cfg -SinPreguntar)) { Write-PGLog 'Packages are missing: the servers without their package are skipped' 'WARN' } } }
            elseif (@(Get-PGFilasInstalables -Plan $P.Plan -Anillo $an -Servidor $srv | Where-Object { $_.Componente -like 'SQL *' }).Count) {
                if (-not (Invoke-PGDescargaPaquetes -Plan $P.Plan -Anillo $an -Servidor $srv -Config $cfg -SoloSQL -SinPreguntar)) { Write-PGLog 'The SQL package is missing: the servers that need it are skipped' 'WARN' }
            }
            Install-PGPlan -Plan $P.Plan -Anillo $an -Servidor $srv -Config $cfg -Simular:([bool]$P.Simular) -AprobarManual:($an -eq 'MANUAL') -Origen $P.Origen
        }
        'continuar' { Resume-PGPlan -Plan $P.Plan -Config $cfg }
        'verificar' {
            $v = @(Get-PGPorVerificar -Todos | Where-Object { -not $P.Servidores -or $P.Servidores -contains $_.Servidor } | ForEach-Object { [string]$_.Servidor })
            Test-PGPlan -Plan $P.Plan -Config $cfg -Todos -Servidor $P.Servidores
            if ($v.Count) { Update-PGAppServidores $cfg $v $hilos }
        }
        'arreglar' {
            # What stopped an installation and can be fixed from here. What could not be fixed is returned with the reason.
            foreach ($x in @($P.Items)) {
                try {
                    if ($x.Que -eq 'Firewall') { Write-PGLog "$($x.Servidor): opening its firewall for this machine"; $o = Set-PGFirewallTareas $x.Servidor $x.DNS }
                    else {
                        Write-PGLog "$($x.Servidor): emptying its Windows Update cache"; $o = Clear-PGEspacio $x.Servidor $x.DNS
                        if ($null -ne $o.Libre -and [double]$o.Libre -lt [double]$cfg.Instalacion.EspacioMinimoGB) { throw "$($o.Detalle), but it needs $($cfg.Instalacion.EspacioMinimoGB) GB. Free the rest by hand (old logs, backups, the recycle bin) or lower the minimum in Settings" }
                    }
                    Write-PGLog "$($x.Servidor): $($o.Detalle)"
                    [pscustomobject]@{ Servidor = $x.Servidor; Ok = $true; Detalle = [string]$o.Detalle }
                }
                catch { Write-PGLog "$($x.Servidor): $($_.Exception.Message)" 'WARN'; [pscustomobject]@{ Servidor = $x.Servidor; Ok = $false; Detalle = $_.Exception.Message } }
            }
        }
        'cerrarfirewall' {
            foreach ($x in @(Get-PGFirewallAbiertos)) {
                try { $o = Set-PGFirewallTareas $x.Server $x.DNS -Cerrar; Write-PGLog "$($x.Server): $($o.Detalle)"; [pscustomobject]@{ Servidor = $x.Server; Ok = $true; Detalle = [string]$o.Detalle } }
                catch { Write-PGLog "$($x.Server): $($_.Exception.Message)" 'WARN'; [pscustomobject]@{ Servidor = $x.Server; Ok = $false; Detalle = $_.Exception.Message } }
            }
            if (Get-PGGpo) {
                try { $o = Remove-PGGpo; Write-PGLog $o.Detalle; [pscustomobject]@{ Servidor = 'Group policy'; Ok = $true; Detalle = [string]$o.Detalle } }
                catch { Write-PGLog "Group policy: $($_.Exception.Message)" 'WARN'; [pscustomobject]@{ Servidor = 'Group policy'; Ok = $false; Detalle = $_.Exception.Message } }
            }
        }
        'hyperv' { Open-PGPorHyperV -Destinos @($P.Destinos) -Hosts @($P.Hosts) -Cred $P.Cred }
        'politica' {
            $o = New-PGGpo @($P.Destinos)
            Write-PGLog "Group policy created for $(@($o.Van) -join ', '): they pick it up by themselves in up to two hours"
            foreach ($n in @($o.No)) { Write-PGLog "${n}: it is not a computer of the domain, the group policy does not reach it" 'WARN' }
            $o
        }
        'mudar' {
            # The folder is in a temporary profile: Windows deletes it when signing out.
            if (Test-Path -LiteralPath $P.Destino) { throw "$($P.Destino) already exists" }
            New-Item $P.Destino -ItemType Directory -Force | Out-Null
            $todo = @(Get-ChildItem -LiteralPath $script:Raiz -Recurse -Force -File); $k = 0
            foreach ($a in $todo) {
                $d = Join-Path $P.Destino $a.FullName.Substring($script:Raiz.TrimEnd('\').Length + 1); $c = Split-Path $d -Parent
                if (-not (Test-Path -LiteralPath $c)) { New-Item $c -ItemType Directory -Force | Out-Null }
                Copy-Item -LiteralPath $a.FullName $d -Force; $k++
                if ($k % 5 -eq 0) { Write-PGAvance "Copying $k of $($todo.Count) files" }
            }
            foreach ($d in 'Data', 'Plans', 'Packages', 'Logs', 'Reports') { New-Item (Join-Path $P.Destino $d) -ItemType Directory -Force | Out-Null }
            Write-PGAvance -Fin
            [pscustomobject]@{ Destino = $P.Destino }
        }
        'aceptar' { Confirm-PGServicios @($P.Servidores) }
        'orden' {
            $eq = @(Get-PGInventario -Servidores @($P.Destinos | ForEach-Object { [pscustomobject]@{ Nombre = $_.Servidor; DNS = $_.DNS; EsDC = $false } }) -TimeoutMs $cfg.TimeoutPuertoMs)
            foreach ($e in $eq) { if (-not $e.PSObject.Properties['DNS'] -or -not $e.DNS) { $e | Add-Member -NotePropertyName DNS -NotePropertyValue (@($P.Destinos | Where-Object { $_.Servidor -eq $e.Nombre })[0].DNS) -Force } }
            @(Get-PGOrdenReinicio -Equipos $eq -Roles $P.Roles -HostFisico (Get-PGHostFisico))
        }
        'reiniciar' {
            $script:directo = $null
            $directo = { if ($null -eq $script:directo) { $script:directo = (Read-PGApp 'The reboot task could not be used' 'An antivirus or XDR can block it. PatchGuard can order the reboot directly with shutdown.exe instead.' @(@{ Clave = 'no'; Texto = 'Do not reboot' }, @{ Clave = 'si'; Texto = 'Use shutdown.exe'; Principal = $true })) -eq 'si' }; $script:directo }
            $seguir = { param($Malos) (Read-PGApp "$(Format-PGAppLista @($Malos | ForEach-Object { $_.Servidor })) did not come back" ("$(@($Malos | ForEach-Object { "$($_.Servidor): $($_.Motivo)" }) -join "`n")`n`nCheck it before rebooting the next ones.") @(@{ Clave = 'seguir'; Texto = 'Reboot the next ones' }, @{ Clave = 'parar'; Texto = 'Stop here'; Principal = $true })) -eq 'seguir' }
            $r = Invoke-PGReinicioAhora -Orden $P.Orden -Config $cfg -Continuar $seguir -PreguntarDirecto $directo
            if ($P.Verificar -and $r.Bien.Count) { Write-PGLog 'Verifying the ones that are back'; Test-PGPlan -Plan (Get-PGUltimoPlan) -Config $cfg -Todos -Servidor $r.Bien; Update-PGAppServidores $cfg $r.Bien $hilos }
            $yo = @($P.Orden | Where-Object { $_.Grupo -eq 'SELF' }); $mio = $false
            if ($yo.Count -and -not $r.Parado) { $mio = [bool](Send-PGReinicio $yo[0] $directo) }
            [pscustomobject]@{ Bien = @($r.Bien); Mal = @($r.Mal); Parado = [bool]$r.Parado; Yo = $mio }
        }
        'programar' {
            $esp = 0; if ($cfg.Instalacion.PSObject.Properties['EsperaReinicioMin']) { $esp = [int]$cfg.Instalacion.EsperaReinicioMin }
            foreach ($x in @($P.Destinos)) {
                $o = New-PGTareaReinicio -Servidor $x.Servidor -DNS $x.DNS -Cuando $x.Cuando -Plan (Get-PGUltimoPlan) -EsperaMin $esp
                Write-PGLog "$($x.Servidor): $($o.Detalle)" $(if ($o.Ok) { 'INFO' } else { 'WARN' })
                [pscustomobject]@{ Servidor = $x.Servidor; Ok = [bool]$o.Ok; Detalle = [string]$o.Detalle }
            }
        }
        'cancelarreinicio' { foreach ($x in @($P.Destinos)) { $o = Remove-PGTareaReinicio -Servidor $x.Servidor -DNS $x.DNS; Write-PGLog "$($x.Servidor): $($o.Detalle)" $(if ($o.Ok) { 'INFO' } else { 'WARN' }); [pscustomobject]@{ Servidor = $x.Servidor; Ok = [bool]$o.Ok; Detalle = [string]$o.Detalle } } }
        'puntos' { foreach ($s in @($P.Servidores)) { Get-PGAppPunto $s } }
        'rollback' { Invoke-PGRollback @(Get-PGRollbackInfo | Where-Object { $P.Servidores -contains $_.Servidor }) $cfg }
        'restaurarwu' { Restore-PGWindowsUpdate $P.DNS }
        'requisitos' {
            $lista = @($P.Servidores | Where-Object { $_ })
            if ($P.Dominio) { $lista = @(Get-PGServidores $cfg | ForEach-Object { [pscustomobject]@{ Nombre = $_.Nombre; DNS = $_.DNS; Anillo = '' } }) }
            [void](Invoke-PGRequisitos -Config $cfg -Raiz $script:Raiz -Servidores $lista -Hilos $hilos @demo)
        }
        'reparar' {
            $cr = @((Get-PGAppRequisitos).Crudo)
            $inv = @(Get-PGAppInventarioGuardado)
            $srv = @($cr | Where-Object { $_.Grupo -ne 'This machine' } | Select-Object -ExpandProperty Grupo -Unique | ForEach-Object { $n = $_; $i = @($inv | Where-Object { $_.Nombre -eq $n })[0]; [pscustomobject]@{ Nombre = $n; DNS = $(if ($i -and $i.DNS) { $i.DNS } else { $n }); Anillo = '' } })
            $solo = @($cr | Where-Object { -not $P.Solo -or $P.Solo -contains $_.Grupo })
            if ($global:PGDemo) { Repair-PGDemo @($solo | Where-Object { $_.Reparar } | ForEach-Object { $_.Grupo }) }
            else { [void](Invoke-PGReparaciones -Resultados $solo -Servidores $srv -SinPreguntar) }
            [void](Invoke-PGRequisitos -Config $cfg -Raiz $script:Raiz -Servidores $srv -Hilos $hilos @demo)
        }
        default { throw "Unknown operation: $Nombre" }
    }
}

#endregion

Export-ModuleMember -Function Initialize-PGApp, Get-PGApp*, Set-PGApp*, Copy-PGAppAnillos, New-PGAppFila, Format-PGApp*, ConvertTo-PGAppJson, Read-PGApp, Invoke-PGAppOperacion
