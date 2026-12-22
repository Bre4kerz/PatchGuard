<#
    PatchGuard - Report. Loaded by PatchGuard.psm1 (it is not run by itself).
    The HTML is one file without links to the internet: it opens on a server that has no internet access. Without scripts
    (Internet Explorer blocks them until you allow them) everything is shown unfolded; with them it can be filtered and folded.
#>

function ConvertTo-PGHtml { param($Texto) [Net.WebUtility]::HtmlEncode([string]$Texto) }

# Missing months of Windows: monthly patches of the bulletins that are newer than the installed build. Bulletins only go back
# MesesMSRC months, so if all of them are missing it is "at least" that many.
function Get-PGMesesAtraso {
    param([hashtable]$PorMes, $Instalado)
    if (-not $PorMes -or -not $PorMes.Count -or -not $Instalado) { return '' }
    $n = @($PorMes.Keys | Where-Object { $PorMes[$_] -gt $Instalado }).Count
    if (-not $n) { '' } elseif ($n -eq $PorMes.Count -and $n -gt 1) { "$n+ mo" } else { "$n mo" }
}

# One object per server with everything the report says about it. It only reads local files (Data and Plans).
function Get-PGResumenReporte {
    param($Evaluacion, $Inventario, $Correcciones, $Vigilancia)
    $rutaReg = Join-Path (Join-Path $script:Raiz 'Data') 'installation.csv'
    $regs = @{}
    if (Test-Path $rutaReg) { foreach ($g in @(Import-PGCsv $rutaReg | Group-Object Servidor)) { $regs[$g.Name] = @($g.Group | Sort-Object Inicio, Job)[-1] } }
    $anillo = @{}
    $plan = Get-ChildItem (Join-Path $script:Raiz 'Plans') -Filter 'plan_*.csv' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($plan) { try { foreach ($f in @(Import-PGCsv $plan.FullName)) { if ($f.Anillo) { $anillo[[string]$f.Servidor] = [string]$f.Anillo } } } catch { } }
    $prog = @{}
    $rutaProg = Join-Path (Join-Path $script:Raiz 'Data') 'reboots.csv'
    if (Test-Path $rutaProg) { foreach ($p in @(Import-PGCsv $rutaProg)) { $prog[[string]$p.Servidor] = [string]$p.Fecha } }

    # Newest Windows build of each month, per product.
    $meses = @{}
    foreach ($c in @($Correcciones)) {
        if (-not $c -or -not $c.PSObject.Properties['Mes'] -or -not $c.Mes -or $c.Producto -notlike 'Windows Server*') { continue }
        $pr = [string]$c.Producto -replace ' \(Server Core installation\)$'
        if (-not $meses.ContainsKey($pr)) { $meses[$pr] = @{} }
        if (-not $meses[$pr].ContainsKey($c.Mes) -or $c.Build -gt $meses[$pr][$c.Mes]) { $meses[$pr][$c.Mes] = $c.Build }
    }
    $porSrv = @{}; foreach ($g in @($Evaluacion | Group-Object Servidor)) { $porSrv[$g.Name] = @($g.Group) }
    $vigSrv = @{}
    foreach ($g in @($Vigilancia | Where-Object { $_ -and $_.Estado -eq 'OUTDATED' -and ($_.KEV -or $_.Explotada) } | Group-Object Servidor)) { $vigSrv[$g.Name] = @($g.Group | ForEach-Object { $_.CVE }) }

    foreach ($e in @($Inventario)) {
        $n = [string]$e.Nombre
        $filas = @($porSrv[$n] | Where-Object { $_ })
        $reg = $regs[$n]
        $arranque = if ($e.PSObject.Properties['UltimoArranque'] -and $e.UltimoArranque) { [datetime]$e.UltimoArranque } else { $null }
        $yaReinicio = $reg -and $arranque -and $arranque -gt [datetime]$reg.Inicio
        $espera = $reg -and $reg.Estado -in 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING', 'FAILED REBOOT' -and -not $yaReinicio
        # What is already installed and only waits for the reboot is not installed again.
        $instaladas = @{}
        if ($espera -and $reg.Estado -in 'REBOOT', 'REBOOT PENDING' -and $reg.Origen -ne 'Rollback') { foreach ($p in ([string]$reg.Objetivos).Split(';')) { if ($p) { $instaladas[$p.Split('=')[0]] = $true } } }

        $cves = @(@($filas | Where-Object { $_.PSObject.Properties['CVEsExplotados'] -and $_.CVEsExplotados } | ForEach-Object { $_.CVEsExplotados -split '; ' }) + @($vigSrv[$n]) | Where-Object { $_ } | Sort-Object -Unique)
        $atraso = @($filas | Where-Object { $_.Estado -eq 'OUTDATED' })
        $explotado = $cves.Count -or @($atraso | Where-Object { $_.KEV -or $_.Explotada }).Count
        $servicios = $reg -and $reg.Estado -in 'SERVICES DOWN', 'SERVICES UNKNOWN'
        $reinicio = $e.Build -and ($espera -or $e.ReinicioPendiente)

        $estado = if (-not $e.Build) { 'NO ACCESS' } elseif ($explotado) { 'EXPOSED' } elseif ($reinicio) { 'REBOOT' } elseif ($servicios) { 'SERVICES' }
            elseif ($atraso.Count) { 'OUTDATED' } elseif (@($filas | Where-Object { $_.Estado -eq 'UNSUPPORTED' }).Count) { 'UNSUPPORTED' }
            elseif (-not $filas.Count -or @($filas | Where-Object { $_.Estado -ne 'OK' }).Count) { 'REVIEW' } else { 'UP TO DATE' }

        $notas = @()
        if ($espera) { $notas += "Patch installed, waiting for the reboot: it does not protect until then$(if ($prog[$n]) { ". Reboot scheduled for $($prog[$n])" } else { '. No reboot scheduled' })" }
        elseif ($reinicio) { $notas += "Windows has a reboot pending$(if ($prog[$n]) { ". Reboot scheduled for $($prog[$n])" })" }
        elseif ($reg -and $reg.Estado -in 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING', 'FAILED REBOOT', 'INSTALLED', 'ROLLBACK DONE') { $notas += 'It already rebooted or finished: verify it (option 7)' }
        elseif ($reg -and $reg.Estado -eq 'READY TO CONTINUE') { $notas += 'Rebooted, ready for the next patch: verify (option 7) to continue' }
        if ($servicios) { $notas += [string]$reg.Detalle }
        elseif ($reg -and $reg.Estado -in 'FAILED', 'ABORTED', 'DID NOT START', 'INTERRUPTED', 'NOT REACHED', 'FAILED REBOOT', 'NO RESULT') { $notas += "Last installation $($reg.Estado): $($reg.Detalle)" }
        $notas += @($filas | Where-Object { $_.Detalle } | ForEach-Object { if ($filas.Count -gt 1) { "$($_.Componente): $($_.Detalle)" } else { [string]$_.Detalle } })

        $so = $script:NombreSO[[string]$e.Build]
        $meta = ''
        if ($so -and $e.Build -match '^\d+$') { $meta = Get-PGMesesAtraso $meses[$so] (New-Object Version 10, 0, ([int]$e.Build), ([int]$e.UBR)) }
        [pscustomobject]@{
            Nombre = $n; Estado = $estado; Reinicio = [bool]$reinicio; Servicios = [bool]$servicios
            Anillo = $(if ($anillo[$n]) { $anillo[$n] } else { '-' }); SO = $(if ($so) { $so } else { [string]$e.SO })
            Roles = (@(Get-PGRoles $e) -join ', '); Arranque = $arranque; Meses = $meta; Filas = $filas; Instaladas = $instaladas
            CVEs = $cves; Notas = @($notas | Select-Object -Unique); Registro = $reg
            Puntaje = [int](($filas | Measure-Object Puntaje -Maximum).Maximum); Build = [string]$e.Build; Error = [string]$e.Error
            Salud = $(Get-PGReporteSalud $n $reg)
            UltimoLogon = $(if ($e.PSObject.Properties['UltimoLogon']) { $e.UltimoLogon })
        }
    }
}

# Before and after of the functional checks of the last verification of a server; $null if there is none for its last installation.
function Get-PGReporteSalud {
    param([string]$Servidor, $Registro)
    if ($Servidor -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' -or -not $Registro) { return $null }
    $f = Join-Path (Join-Path (Join-Path $script:Raiz 'Data') 'health') "$Servidor.json"
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    try { $j = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json; if ([datetime]$j.Ahora -ge [datetime]$Registro.Inicio) { $j } } catch { $null }
}

# Packages of what is missing: one row per KB and product, with the servers and whether the package is already in Packages\.
function Get-PGReporteKB {
    param($Resumen)
    $mapa = [ordered]@{}
    foreach ($s in @($Resumen)) {
        foreach ($r in @($s.Filas | Where-Object { $_.Estado -eq 'OUTDATED' -and $_.KB })) {
            if ($s.Instaladas.ContainsKey([string]$r.Componente)) { continue }
            $sql = $r.Componente -like 'SQL *'
            $para = if ($r.Componente -eq 'Windows') { $s.SO } elseif ($sql) { 'SQL Server ' + ([string]$r.Componente).Split(' ')[1] } else { "$($r.Componente) on $($s.SO)" }
            $k = "$($r.KB)|$para"
            if (-not $mapa.Contains($k)) { $mapa[$k] = [pscustomobject]@{ KB = [string]$r.KB; Para = $para; Servidores = @(); Build = $(if ($sql) { 'SQL' } else { $s.Build }); Listo = $false; Paquete = ''; Reinicio = $(if ($sql) { 'If it asks' } else { 'Yes' }) } }
            if ($mapa[$k].Servidores -notcontains $s.Nombre) { $mapa[$k].Servidores += $s.Nombre }
        }
    }
    foreach ($x in $mapa.Values) {
        if ($x.Build -eq '26100') { $x.Paquete = 'From its own source' }
        else {
            $f = $null
            if (Get-Command Find-PGPaquete -ErrorAction SilentlyContinue) { try { $f = Find-PGPaquete -Raiz $script:Raiz -Build $x.Build -KBs ($x.KB -split ',\s*') } catch { } }
            if ($f) { $x.Listo = $true; $x.Paquete = 'READY, {0:N0} MB' -f $f.MB } else { $x.Paquete = 'NOT DOWNLOADED' }
        }
        $x
    }
}

# What PatchGuard installed in the last days: build before (from the plan) -> target, and how it ended.
function Get-PGReporteHistorial {
    param([int]$Dias = 30)
    $ruta = Join-Path (Join-Path $script:Raiz 'Data') 'installation.csv'
    if (-not (Test-Path $ruta)) { return }
    $planes = @{}
    foreach ($r in @(Import-PGCsv $ruta | Sort-Object Inicio -Descending)) {
        $d = [datetime]::MinValue
        if (-not [datetime]::TryParse([string]$r.Inicio, [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$d) -or $d -lt (Get-Date).AddDays(-$Dias)) { continue }
        if (-not $planes.ContainsKey([string]$r.Plan)) {
            $h = @{}; $p = Join-Path (Join-Path $script:Raiz 'Plans') ([string]$r.Plan)
            if ($r.Plan -and (Test-Path -LiteralPath $p)) { try { foreach ($f in @(Import-PGCsv $p)) { $h["$($f.Servidor)|$($f.Componente)"] = [string]$f.Instalado } } catch { } }
            $planes[[string]$r.Plan] = $h
        }
        $cambios = foreach ($x in ([string]$r.Objetivos).Split(';')) {
            if (-not $x) { continue }
            $c, $o = $x.Split('=', 2)
            $antes = $planes[[string]$r.Plan]["$($r.Servidor)|$c"]
            if ($r.Origen -eq 'Rollback') { "$c back to $o" } elseif ($antes) { "$c $antes to $o" } else { "$c to $o" }
        }
        [pscustomobject]@{ Fecha = $d; Servidor = $r.Servidor; Cambio = (@($cambios) -join '; '); Estado = [string]$r.Estado; Detalle = [string]$r.Detalle }
    }
}

$script:EstilosReporte = [ordered]@{ 'EXPOSED' = 'r', 'X'; 'REBOOT' = 'y', '!'; 'SERVICES' = 'y', '!'; 'OUTDATED' = 'o', '-'; 'UNSUPPORTED' = 's', '#'; 'NO ACCESS' = 's', '?'; 'REVIEW' = 'c', '?'; 'UP TO DATE' = 'g', '*' }

$script:CssReporte = @'
*{box-sizing:border-box}html{background:#0a0c0a}
body{margin:0;background:#0a0c0a;color:#dfe6df;font:15px/1.5 Consolas,"Cascadia Mono",Menlo,monospace}
main{display:block;max-width:1280px;margin:0 auto;padding:28px 24px}
h1{font-size:32px;line-height:1.15;margin:0 0 8px;color:#3ddc5a}h2{font-size:19px;margin:42px 0 10px;color:#fff}p{margin:4px 0}
.dim{color:#96a396}.r{color:#ff6b6b}.o{color:#f79a6c}.y{color:#fbb315}.g{color:#3ddc5a}.s{color:#b3b3b3}.c{color:#5fd3e6}
table{border-collapse:collapse;width:100%}th{color:#96a396;font-weight:400;text-align:left}
td,th{padding:7px 16px 7px 0;border-bottom:1px solid #2b332b;vertical-align:top}.n{white-space:nowrap}
.scroll{overflow-x:auto}.top{border-bottom:1px solid #3ddc5a;padding-bottom:20px;overflow:hidden}
.tit{float:left;width:60%;padding-right:32px}.cnt{float:right;width:40%}.cnt td{border:0;padding:1px 10px 1px 0;white-space:nowrap;vertical-align:middle}.cnt td.b{width:100%}
.bar{height:12px;background:#2b332b}.bar i{display:block;height:12px;background-color:currentColor}
#tools{display:none;margin:0 0 12px}button,input{font:inherit;min-height:40px;background:#121612;color:#dfe6df;border:1px solid #2b332b;border-radius:3px;padding:0 12px;margin:0 6px 6px 0}
button{cursor:pointer}#tools button.on{background:#3ddc5a;color:#000;border-color:#3ddc5a}button:focus,input:focus{outline:2px solid #5fd3e6}
input{width:330px}#rack{border:1px solid #2b332b;background:#121612}#rack>thead th,#rack .h>td{padding-left:14px;padding-right:4px}#rack .h b{color:#fff}
#rack .d>td{padding:0 14px 16px 48px}#rack .d table{width:auto;margin:8px 0}#rack .d td,#rack .d th{padding-right:28px}#rack .d>td{border-bottom:1px solid #2b332b}
.js #rack .h{cursor:pointer}.js #rack .h:hover{background:#1a211a}.js #rack .open .h>td{border-bottom:0}.js #rack .d{display:none}.js #rack .open .d{display:table-row}
.t{min-height:0;border:0;padding:0;margin:0;width:16px;background:none;color:#96a396;display:none}.js .t{display:inline}
@media screen and (max-width:820px){.tit,.cnt{float:none;width:100%;padding:0 0 14px}main{padding:16px}h1{font-size:25px}#rack{min-width:860px}}
@media print{html,body,#rack{background:#fff;color:#000}body{font-size:8pt;-webkit-print-color-adjust:exact;print-color-adjust:exact}main{max-width:none;padding:0}#tools{display:none!important}
h1{font-size:19pt}h2{color:#000;margin-top:18px}#rack .h b{color:#000}td,th{padding-top:3px;padding-bottom:3px;border-color:#ccc!important}tr{page-break-inside:avoid}
.dim,th{color:#444}.r{color:#b00020}.o{color:#9a3a00}.y{color:#7a5200}.g,h1{color:#006c10}.s{color:#444}.c{color:#00566b}.bar{background:#ddd}@page{size:landscape;margin:12mm}}
'@

# Plain old JavaScript on purpose: Internet Explorer 11 is still the browser of many servers.
$script:JsReporte = @'
(function(){
var d=document,rack=d.getElementById('rack'),tools=d.getElementById('tools'),q=d.getElementById('q'),none=d.getElementById('none');
var rows=rack.tBodies,bs=tools.getElementsByTagName('button'),f='';
d.body.className='js';tools.style.display='block';
function flip(b){var o=b.className!=='open';b.className=o?'open':'';var t=b.getElementsByTagName('button')[0];t.innerHTML=o?'-':'+';t.setAttribute('aria-expanded',o?'true':'false');}
function go(){var s=q.value.toLowerCase().replace(/^\s+|\s+$/g,''),n=0;
for(var i=0;i<rows.length;i++){var b=rows[i],ok=(!f||(' '+b.getAttribute('data-s')+' ').indexOf(' '+f+' ')>=0)&&b.getAttribute('data-q').indexOf(s)>=0;b.style.display=ok?'':'none';if(ok)n++;}
none.style.display=n?'none':'block';}
for(var i=0;i<rows.length;i++)(function(b){b.getElementsByTagName('tr')[0].onclick=function(){flip(b);};})(rows[i]);
for(var j=0;j<bs.length;j++)(function(b){b.onclick=function(){f=b.getAttribute('data-f');for(var k=0;k<bs.length;k++)bs[k].className=bs[k]===b?'on':'';go();};})(bs[j]);
q.onkeyup=q.oninput=go;if(rows.length)flip(rows[0]);
})();
'@

# Saves what the last analysis found (Data\analysis.xml): the window reads it instead of calculating everything again.
# Returns the servers, worst first.
function Save-PGAnalisis {
    param($Evaluacion, $Inventario, $Config, $Correcciones, $Vigilancia, $FechaInventario)
    $orden = @($script:EstilosReporte.Keys)
    $res = @(Get-PGResumenReporte $Evaluacion $Inventario $Correcciones $Vigilancia | Sort-Object @{ Expression = { [array]::IndexOf($orden, $_.Estado) } }, @{ Expression = 'Puntaje'; Descending = $true }, Nombre)
    $datos = Join-Path $script:Raiz 'Data'
    # The menus show this in the server rack (also when there is nothing to install and therefore no plan).
    $ahora = Get-Date -Format s
    if ($res.Count) { $res | ForEach-Object { [pscustomobject]@{ Servidor = $_.Nombre; Estado = $_.Estado; Fecha = $ahora; Detalle = $(if ($_.Notas.Count) { [string]$_.Notas[0] } else { '' }) } } | Export-PGCsv (Join-Path $datos 'last_analysis.csv') }

    $inv = @{}; foreach ($e in @($Inventario)) { $inv[[string]$e.Nombre] = $e }
    $servidores = foreach ($s in $res) {
        $e = $inv[$s.Nombre]
        $acceso = if ($s.Error) { $s.Error } else { @(if ($e.SMB) { 'SMB' }; if ($e.WinRM) { 'WinRM' }) -join ', ' }
        [pscustomobject]@{
            Nombre = $s.Nombre; DNS = [string]$e.DNS; Estado = $s.Estado; Anillo = $s.Anillo; SO = $s.SO; Build = $s.Build; UBR = [string]$e.UBR; Roles = $s.Roles; Manual = [bool]@($s.Roles -split ', ' | Where-Object { $_ -in 'DC', 'SQL', 'Hyper-V', 'Cluster', 'Exchange', 'SharePoint', 'AD FS' }).Count
            Arranque = $s.Arranque; Meses = $s.Meses; Reinicio = $s.Reinicio; CVEs = @($s.CVEs); Notas = @($s.Notas); Error = $s.Error; Acceso = $acceso; UltimoLogon = $s.UltimoLogon; NET = [string]$e.NET4
            Filas = @($s.Filas | ForEach-Object { [pscustomobject]@{ Componente = [string]$_.Componente; Instalado = [string]$_.Instalado; Objetivo = [string]$_.Objetivo; KB = [string]$_.KB; Estado = [string]$_.Estado; CVEsPendientes = [int]$_.CVEsPendientes; CVSS = [double]$_.CVSS; Detalle = [string]$_.Detalle } })
        }
    }
    $abiertos = @{}; foreach ($s in $res) { foreach ($c in $s.CVEs) { if (-not $abiertos.ContainsKey($c)) { $abiertos[$c] = New-Object Collections.ArrayList }; [void]$abiertos[$c].Add($s.Nombre) } }
    $dato = @{}
    foreach ($c in @($Correcciones)) {
        if (-not $c -or -not $abiertos.ContainsKey([string]$c.CVE)) { continue }
        $k = [string]$c.CVE
        if (-not $dato.ContainsKey($k)) { $dato[$k] = @{ CVSS = 0.0; Titulo = $(if ($c.PSObject.Properties['Titulo']) { [string]$c.Titulo } else { '' }); KEV = $false } }
        if ([double]$c.CVSS -gt $dato[$k].CVSS) { $dato[$k].CVSS = [double]$c.CVSS }
        if ($c.KEV) { $dato[$k].KEV = $true }
    }
    foreach ($w in @($Vigilancia)) {
        if (-not $w -or -not $abiertos.ContainsKey([string]$w.CVE)) { continue }
        $k = [string]$w.CVE; if (-not $dato.ContainsKey($k)) { $dato[$k] = @{ CVSS = [double]$w.CVSS; Titulo = ''; KEV = [bool]$w.KEV } }
        if (-not $dato[$k].Titulo) { $dato[$k].Titulo = "$($w.Componente)$(if ($w.Impacto) { ', ' + $w.Impacto })" }
    }
    $porNombre = @{}; foreach ($s in $servidores) { $porNombre[$s.Nombre] = $s }
    $explotadas = foreach ($k in $abiertos.Keys) {
        $d = $dato[$k]
        # The KB to install is the cumulative of the plan: the newest one of each component that is behind.
        $kb = @($abiertos[$k] | ForEach-Object { $porNombre[$_].Filas } | Where-Object { $_.Estado -eq 'OUTDATED' -and $_.KB } | Where-Object { -not $d -or -not $d.Titulo -or $_.Componente -like $(if ($d.Titulo -match '\.NET') { '.NET*' } elseif ($d.Titulo -match 'SQL') { 'SQL *' } else { 'Windows' }) } | ForEach-Object { $_.KB } | Select-Object -Unique)
        [pscustomobject]@{ CVE = $k; CVSS = $(if ($d) { $d.CVSS } else { 0.0 }); Titulo = $(if ($d) { $d.Titulo } else { '' }); KEV = [bool]($d -and $d.KEV); KB = ($kb -join ', '); Servidores = @($abiertos[$k]) }
    }
    $mes = Get-PGMesDatos $Correcciones (Get-PGLineaBase)
    [pscustomobject]@{
        Fecha = Get-Date; Inventario = $(if ($FechaInventario) { [datetime]$FechaInventario } else { Get-Date }); Cliente = [string]$Config.Cliente
        Servidores = @($servidores); Explotadas = @($explotadas | Sort-Object CVSS -Descending); KBs = @(Get-PGReporteKB $res | Select-Object KB, Para, Servidores, Build, Reinicio)
        Vigilancia = @($Vigilancia | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ CVE = [string]$_.CVE; Servidor = [string]$_.Servidor; Estado = [string]$_.Estado; Parche = [string]$_.Parche; Instalado = [string]$_.Instalado; Objetivo = [string]$_.Objetivo; KB = [string]$_.KB; Detalle = [string]$_.Detalle } })
        MesDatos = $mes; HayMsrc = [bool]@($Correcciones | Where-Object { $_ }).Count
    } | Export-Clixml (Join-Path $datos 'analysis.xml') -Depth 6
    Send-PGEvento 'analisis'
    $res
}

# Counters of a list of servers, and the sentence that sums them up.
function Get-PGConteoReporte {
    param($Resumen)
    $num = [ordered]@{}; foreach ($k in $script:EstilosReporte.Keys) { $num[$k] = @($Resumen | Where-Object { $_.Estado -eq $k }).Count }
    $num
}

# Sends a report (html and csv) by email. Throws if it could not.
function Send-PGReporte {
    param([string]$Html, $Config, [string[]]$Para)
    if (-not $Config.Correo -or -not $Config.Correo.Servidor -or -not $Config.Correo.De) { throw 'The email server and the sender are missing (Settings)' }
    if (-not $Para) { $Para = @($Config.Correo.Para | Where-Object { $_ }) }
    if (-not $Para.Count) { throw 'There is nobody to send it to (Settings)' }
    if (-not (Test-Path -LiteralPath $Html)) { throw "The report does not exist: $Html" }
    $doc = Get-Content -LiteralPath $Html -Raw -Encoding UTF8
    $h1 = if ($doc -match '<h1>(.*?)</h1>') { $Matches[1] } else { 'Report' }
    # Outlook ignores most of the design: the message is a short plain summary and the full report goes attached.
    $tabla = if ($doc -match '(?s)<!--mail(.*?)mail-->') { $Matches[1] } else { '' }
    $cuerpo = "<div style=`"font-family:Segoe UI,Arial,sans-serif;font-size:14px;color:#222`"><p style=`"font-size:18px`"><b>$h1</b></p>$tabla<p>The full report is attached (open the .html in a browser).</p></div>"
    $adj = @($Html); $csv = [IO.Path]::ChangeExtension($Html, '.csv'); if (Test-Path -LiteralPath $csv) { $adj += $csv }
    Send-MailMessage -SmtpServer $Config.Correo.Servidor -Port $Config.Correo.Puerto -From $Config.Correo.De -To $Para -ErrorAction Stop `
        -Subject "PatchGuard $(Get-PGEtiqueta): $([Net.WebUtility]::HtmlDecode($h1))" -Body $cuerpo -BodyAsHtml -Attachments $adj -Encoding UTF8
    $lista = Join-Path (Join-Path $script:Raiz 'Data') 'reports.csv'
    if (Test-Path $lista) { $f = @(Import-PGCsv $lista); foreach ($x in $f) { if ($x.Archivo -eq (Split-Path $Html -Leaf)) { $x.Enviado = $Para -join ', ' } }; $f | Export-PGCsv $lista }
    Write-PGLog "Report sent by email to $($Para -join ', ')"
}

function Export-PGReporte {
    param($Evaluacion, $Inventario, $Config, $Correcciones, $Vigilancia, $FechaInventario)
    $carpeta = Join-Path $script:Raiz 'Reports'
    $sello = '{0:yyyyMMdd_HHmm}' -f (Get-Date)
    $csv  = Join-Path $carpeta "PatchGuard_$($Config.Cliente)_$sello.csv"
    $html = Join-Path $carpeta "PatchGuard_$($Config.Cliente)_$sello.html"
    @($Evaluacion | Sort-Object @{ Expression = 'Puntaje'; Descending = $true }, Servidor, Componente) | Export-PGCsv $csv

    $est = $script:EstilosReporte
    $orden = @($est.Keys)
    $res = @(Save-PGAnalisis -Evaluacion $Evaluacion -Inventario $Inventario -Config $Config -Correcciones $Correcciones -Vigilancia $Vigilancia -FechaInventario $FechaInventario)
    $total = $res.Count
    $num = @{}; foreach ($k in $orden) { $num[$k] = @($res | Where-Object { $_.Estado -eq $k }).Count }
    $terminar = $num['REBOOT'] + $num['SERVICES']
    $titulo = @(if (-not $num['EXPOSED'] -and -not $num['OUTDATED'] -and $num['UP TO DATE'] -and $num['UP TO DATE'] -lt $total) { "$($num['UP TO DATE']) up to date" }; if ($num['EXPOSED']) { "$($num['EXPOSED']) exposed" }; if ($num['OUTDATED']) { "$($num['OUTDATED']) behind" }; if ($terminar) { "$terminar to finish" }
        if ($num['UNSUPPORTED']) { "$($num['UNSUPPORTED']) without support" }; if ($num['REVIEW']) { "$($num['REVIEW']) to review" }; if ($num['NO ACCESS']) { "$($num['NO ACCESS']) not reviewed" })
    $h1 = "$total server$(if ($total -ne 1) { 's' }): $(if ($titulo.Count) { $titulo -join ', ' } else { 'all up to date' })"

    $contador = foreach ($k in $orden) {
        if (-not $num[$k] -and $k -in 'REVIEW', 'UNSUPPORTED', 'NO ACCESS', 'SERVICES', 'REBOOT') { continue }
        "<tr class=`"$($est[$k][0])`"><td>$k</td><td class=`"b`"><div class=`"bar`"><i style=`"width:$([int](100 * $num[$k] / [math]::Max(1, $total)))%`"></i></div></td><td>$($num[$k])/$total</td></tr>"
    }

    # Cell of a component family: OK, or the installed version of the worst one (how many more there are, in the detail).
    $celda = {
        param($S, [string]$Patron, [string]$Extra)
        $f = @($S.Filas | Where-Object { $_.Componente -match $Patron })
        if (-not $f.Count) { return '<span class="dim">-</span>' }
        $m = @($f | Where-Object { $_.Estado -ne 'OK' } | Sort-Object Puntaje -Descending)
        if (-not $m.Count) { return '<span class="g">OK</span>' }
        $x = $m[0]
        $v = [string]$x.Instalado; if ($x.Componente -eq 'Windows') { $v = $v -replace '^10\.0\.' }
        if ($x.Componente -match '^SQL (\d{4})') { $v = "$($Matches[1]) $v" }
        if (-not $v) { $v = [string]$x.Estado }
        $cl = switch ($x.Estado) { 'OUTDATED' { 'o' } 'UNSUPPORTED' { 's' } default { 'c' } }
        $mas = @(if ($S.Instaladas.ContainsKey([string]$x.Componente)) { 'reboot' } elseif ($Extra) { $Extra }; if ($m.Count -gt 1) { "+$($m.Count - 1)" }) -join ' '
        $res2 = "<span class=`"$cl`">$(ConvertTo-PGHtml $v)</span>"
        if ($mas) { $res2 += " <span class=`"dim`">$mas</span>" }
        $res2
    }
    $hist = @(Get-PGReporteHistorial)
    $filas = foreach ($s in $res) {
        $e = $est[$s.Estado]
        $marcas = @($s.Estado.ToLower() -replace ' ', '-'); if ($s.Reinicio -or $s.Servicios) { $marcas += 'finish' }; if ($s.Estado -in 'UNSUPPORTED', 'NO ACCESS', 'REVIEW') { $marcas += 'other' }
        $busca = (@($s.Nombre, $s.Estado, $s.SO, $s.Roles, "ring $($s.Anillo)") + @($s.CVEs) + @($s.Filas | ForEach-Object { $_.Componente; $_.Instalado; $_.Objetivo; $_.KB }) -join ' ').ToLower()
        $det = @()
        $det += "<p>$(ConvertTo-PGHtml $(if ($s.SO) { $s.SO } else { 'Unknown system' })) &nbsp;|&nbsp; roles: $(ConvertTo-PGHtml $(if ($s.Roles) { $s.Roles } else { '-' })) &nbsp;|&nbsp; last boot: $(if ($s.Arranque) { $s.Arranque.ToString('yyyy-MM-dd HH:mm') } else { 'unknown' })</p>"
        $comp = @($s.Filas | Where-Object { $_.Instalado -or $_.Objetivo })
        if ($comp.Count) {
            $det += '<table><tr><th>Component</th><th>Installed</th><th>Target</th><th>KB</th><th>Missing CVEs</th><th>Worst CVSS</th><th>State</th></tr>'
            $det += foreach ($r in $comp) {
                $ins = $s.Instaladas.ContainsKey([string]$r.Componente)
                $cl = switch ($r.Estado) { 'OK' { 'g' } 'OUTDATED' { 'o' } 'UNSUPPORTED' { 's' } default { 'c' } }
                "<tr><td>$(ConvertTo-PGHtml $r.Componente)</td><td>$(ConvertTo-PGHtml $r.Instalado)</td><td>$(ConvertTo-PGHtml $(if ($r.Objetivo) { $r.Objetivo } else { '-' }))</td><td>$(ConvertTo-PGHtml $(if ($r.KB) { $r.KB } else { '-' }))</td><td>$($r.CVEsPendientes)</td><td>$(if ($r.CVSS) { ([double]$r.CVSS).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) } else { '-' })</td><td class=`"$(if ($ins) { 'y' } else { $cl })`">$(if ($ins) { 'INSTALLED, REBOOT' } else { $r.Estado })</td></tr>"
            }
            $det += '</table>'
        }
        if ($s.CVEs.Count) { $det += "<p class=`"r`">Exploited and open: $(ConvertTo-PGHtml ($s.CVEs -join ', '))</p>" }
        elseif ($s.Estado -eq 'EXPOSED') { $det += '<p class="r">It misses patches for vulnerabilities that are being exploited</p>' }
        if ($s.Salud) {
            $df = @($s.Salud.Diferencias | Where-Object { $_ }); $ig = @($df | Where-Object { $_.Resultado -eq 'SAME' }).Count
            $det += "<p>Checks before ($(([datetime]$s.Salud.Antes).ToString('yyyy-MM-dd HH:mm'))) and after patching ($(([datetime]$s.Salud.Ahora).ToString('yyyy-MM-dd HH:mm'))): $ig of $($df.Count) the same</p>"
            # Ports, folders and machines only if they changed: there can be dozens.
            $ver = @($df | Where-Object { $_.Resultado -ne 'SAME' -or $_.Tipo -notin 'port', 'share', 'vm' } | Sort-Object @{ Expression = { [array]::IndexOf(@('BROKEN', 'UNKNOWN', 'ALREADY', 'FIXED', 'SAME'), [string]$_.Resultado) } })
            if ($ver.Count) {
                $det += '<table><tr><th>Check</th><th>Before</th><th>After</th><th>Result</th></tr>'
                $det += foreach ($x in $ver) {
                    $cl = switch ($x.Resultado) { 'BROKEN' { if ($x.Leve) { 'y' } else { 'r' } } 'SAME' { 'g' } 'FIXED' { 'g' } default { 'y' } }
                    $tx = switch ($x.Resultado) { 'BROKEN' { if ($x.Leve) { 'TO WATCH' } else { 'BROKEN' } } 'ALREADY' { 'ALREADY FAILED' } 'UNKNOWN' { 'NOT CHECKED' } default { [string]$x.Resultado } }
                    "<tr><td>$(ConvertTo-PGHtml $x.Nombre)</td><td>$(ConvertTo-PGHtml $x.Antes)</td><td>$(ConvertTo-PGHtml $x.Ahora)$(if ($x.Nota) { ', ' + (ConvertTo-PGHtml $x.Nota) })</td><td class=`"$cl`">$tx</td></tr>"
                }
                $det += '</table>'
            }
        }
        $det += foreach ($t in $s.Notas) { "<p class=`"y`">$(ConvertTo-PGHtml $t)</p>" }
        $det += foreach ($h in @($hist | Where-Object { $_.Servidor -eq $s.Nombre } | Select-Object -First 3)) { "<p class=`"dim`">$($h.Fecha.ToString('yyyy-MM-dd')): $(ConvertTo-PGHtml $h.Cambio), $(ConvertTo-PGHtml $h.Estado)</p>" }
        "<tbody data-s=`"$($marcas -join ' ')`" data-q=`"$(ConvertTo-PGHtml $busca)`"><tr class=`"h`"><td class=`"n`"><button class=`"t`" type=`"button`" aria-expanded=`"false`" aria-label=`"Details`">+</button> <b>$(ConvertTo-PGHtml $s.Nombre)</b></td><td class=`"n $($e[0])`">($($e[1])) $($s.Estado)</td><td class=`"n`">$(ConvertTo-PGHtml $s.Anillo)</td><td class=`"n`">$(& $celda $s '^Windows$' $s.Meses)</td><td class=`"n`">$(& $celda $s '^\.NET' '')</td><td class=`"n`">$(& $celda $s '^SQL' '')</td><td class=`"$(if ($s.CVEs.Count) { 'r' } else { 'dim' })`">$(if ($s.CVEs.Count) { $s.CVEs.Count } else { '-' })</td></tr><tr class=`"d`"><td colspan=`"7`">$($det -join '')</td></tr></tbody>"
    }

    $kbs = @(Get-PGReporteKB $res)
    $tKB = if ($kbs.Count) {
        '<div class="scroll"><table><tr><th>KB</th><th>For</th><th>Servers</th><th>Local package</th><th>Reboot</th></tr>'
        foreach ($k in $kbs) { "<tr><td class=`"n`"><b>$(ConvertTo-PGHtml $k.KB)</b></td><td>$(ConvertTo-PGHtml $k.Para)</td><td>$(ConvertTo-PGHtml ($k.Servidores -join ', '))</td><td class=`"n $(if ($k.Listo) { 'g' } elseif ($k.Paquete -eq 'NOT DOWNLOADED') { 'y' } else { 'dim' })`">$($k.Paquete)</td><td class=`"n`">$($k.Reinicio)</td></tr>" }
        '</table></div><p class="dim">The local package is only needed when you install from local packages; with Windows Update or WSUS each server downloads it.</p>'
    } else { '<p class="g">Nothing to install.</p>' }

    # Exploited CVEs: the data of each one comes from the bulletins (or the watch list if the bulletins do not have it).
    $abiertos = @{}; foreach ($s in $res) { foreach ($c in $s.CVEs) { if (-not $abiertos.ContainsKey($c)) { $abiertos[$c] = @() }; $abiertos[$c] += $s.Nombre } }
    $dato = @{}
    if ($abiertos.Count) {
        foreach ($c in @($Correcciones)) { if ($c -and $abiertos.ContainsKey([string]$c.CVE) -and -not $dato.ContainsKey([string]$c.CVE)) { $dato[[string]$c.CVE] = [pscustomobject]@{ CVSS = [double]$c.CVSS; Titulo = $(if ($c.PSObject.Properties['Titulo']) { [string]$c.Titulo } else { '' }); KEV = [bool]$c.KEV } } }
        foreach ($w in @($Vigilancia)) { if ($w -and $abiertos.ContainsKey([string]$w.CVE)) { if (-not $dato.ContainsKey([string]$w.CVE)) { $dato[[string]$w.CVE] = [pscustomobject]@{ CVSS = [double]$w.CVSS; Titulo = ''; KEV = [bool]$w.KEV } }; if (-not $dato[[string]$w.CVE].Titulo) { $dato[[string]$w.CVE].Titulo = "$($w.Componente) ($($w.Impacto))" } } }
    }
    $tCVE = if ($abiertos.Count) {
        '<div class="scroll"><table><tr><th>CVE</th><th>CVSS</th><th>What it is</th><th>In the CISA list</th><th>Open on</th></tr>'
        foreach ($c in @($abiertos.Keys | Sort-Object @{ Expression = { if ($dato[$_]) { $dato[$_].CVSS } else { 0 } }; Descending = $true }, @{ Expression = { $_ } })) {
            $x = $dato[$c]
            "<tr><td class=`"n r`">$(ConvertTo-PGHtml $c)</td><td>$(if ($x -and $x.CVSS) { $x.CVSS.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) } else { '-' })</td><td>$(ConvertTo-PGHtml $(if ($x) { $x.Titulo } else { '-' }))</td><td>$(if ($x -and $x.KEV) { 'Yes' } else { 'No' })</td><td>$(ConvertTo-PGHtml ($abiertos[$c] -join ', '))</td></tr>"
        }
        '</table></div>'
    }
    elseif ($num['EXPOSED']) { '<p class="r">There are exposed servers, but the bulletins do not say which vulnerabilities.</p>' }
    elseif (-not @($Correcciones | Where-Object { $_ }).Count) { '<p class="y">Not known: there are no Microsoft bulletins loaded. Update the vulnerabilities (option 2).</p>' }
    else { '<p class="g">None on the servers that were reviewed.</p>' }

    $tHist = if ($hist.Count) {
        '<div class="scroll"><table><tr><th>Date</th><th>Server</th><th>Change</th><th>Result</th></tr>'
        foreach ($h in $hist) {
            $cl = if ($h.Estado -eq 'VERIFIED') { 'g' } elseif ($h.Estado -in 'FAILED', 'ABORTED', 'DID NOT START', 'INTERRUPTED', 'NOT REACHED', 'FAILED REBOOT', 'NO RESULT') { 'r' } else { 'y' }
            "<tr><td class=`"n`">$($h.Fecha.ToString('yyyy-MM-dd HH:mm'))</td><td class=`"n`"><b>$(ConvertTo-PGHtml $h.Servidor)</b></td><td>$(ConvertTo-PGHtml $h.Cambio)</td><td class=`"n $cl`">$(ConvertTo-PGHtml $h.Estado)</td></tr>"
        }
        '</table></div>'
    } else { '<p class="dim">Nothing was installed with PatchGuard from this folder in the last 30 days.</p>' }

    # Can the report be trusted: age of each source and servers that could not be read.
    $conf = @()
    $datos = Join-Path $script:Raiz 'Data'
    $msrc = @(Get-ChildItem $datos -Filter 'msrc_*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    $hayMsrc = @($Correcciones | Where-Object { $_ }).Count
    $mes = Get-PGMesDatos $Correcciones (Get-PGLineaBase); $esperado = Get-PGMesEsperado
    $en = [Globalization.CultureInfo]::InvariantCulture
    $txt = "$(if ($hayMsrc) { 'Microsoft bulletins' } else { 'No Microsoft bulletins: only baseline.json' })$(if ($mes) { ', up to ' + $mes.ToString('MMMM yyyy', $en) })$(if ($hayMsrc -and $msrc.Count) { ', downloaded on ' + $msrc[0].LastWriteTime.ToString('yyyy-MM-dd HH:mm') })"
    if ($mes -and $mes -lt $esperado) { $txt += ". The patches of $($esperado.ToString('MMMM yyyy', $en)) are already published: update" }
    $conf += , @($(if ($hayMsrc -and $mes -and $mes -ge $esperado) { 'OK' } else { 'GAP' }), 'Vulnerabilities', $txt)
    $kev = Join-Path $datos 'kev.json'
    if (Test-Path $kev) { $fk = (Get-Item $kev).LastWriteTime; $conf += , @($(if (((Get-Date) - $fk).TotalDays -le 7) { 'OK' } else { 'GAP' }), 'CISA list (KEV)', "Downloaded on $($fk.ToString('yyyy-MM-dd HH:mm'))") }
    else { $conf += , @('GAP', 'CISA list (KEV)', 'Not downloaded: only what Microsoft marks as exploited is known') }
    $fi = if ($FechaInventario) { [datetime]$FechaInventario } else { Get-Date }
    $conf += , @($(if (((Get-Date) - $fi).TotalHours -le 24) { 'OK' } else { 'GAP' }), 'Inventory', "$($total - $num['NO ACCESS']) of $total servers read on $($fi.ToString('yyyy-MM-dd HH:mm'))")
    foreach ($s in @($res | Where-Object { $_.Estado -eq 'NO ACCESS' })) { $conf += , @('GAP', $s.Nombre, "Not reviewed: $(if ($s.Error) { $s.Error } else { 'no access' })$(if ($s.UltimoLogon) { ". Last logon in AD: $(([datetime]$s.UltimoLogon).ToString('yyyy-MM-dd'))" })") }
    $tConf = foreach ($c in $conf) { "<tr><td class=`"n $(if ($c[0] -eq 'OK') { 'g' } else { 'r' })`">$(if ($c[0] -eq 'OK') { '(*) OK' } else { '(X) GAP' })</td><td class=`"n`">$(ConvertTo-PGHtml $c[1])</td><td>$(ConvertTo-PGHtml $c[2])</td></tr>" }

    $botones = foreach ($b in @('', 'All'), @('exposed', 'Exposed'), @('outdated', 'Outdated'), @('finish', 'To finish'), @('other', 'No support / access'), @('up-to-date', 'Up to date')) { "<button type=`"button`" data-f=`"$($b[0])`"$(if (-not $b[0]) { ' class="on"' })>$($b[1])</button>" }
    $doc = @"
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta http-equiv="X-UA-Compatible" content="IE=edge"><meta name="viewport" content="width=device-width">
<title>PatchGuard - $(ConvertTo-PGHtml (Get-PGEtiqueta))</title>
<style>
$($script:CssReporte)
</style></head><body><main>
<div class="top"><div class="tit"><h1>$(ConvertTo-PGHtml $h1)</h1>
<p>$(ConvertTo-PGHtml $Config.Cliente) &nbsp;|&nbsp; $(Get-Date -Format 'yyyy-MM-dd HH:mm') &nbsp;|&nbsp; from $(ConvertTo-PGHtml $env:COMPUTERNAME) &nbsp;|&nbsp; $(ConvertTo-PGHtml (Get-PGEtiqueta))</p>
<p class="dim">Exposed: it misses a patch for a vulnerability that is already being exploited.</p></div>
<div class="cnt"><table>$($contador -join '')</table></div></div>
<h2>Servers, worst first</h2>
<div id="tools">$($botones -join '')<input id="q" type="text" placeholder="Server, build, KB, CVE or role" aria-label="Search"></div>
<div class="scroll"><table id="rack"><thead><tr><th>Server</th><th>State</th><th>Ring</th><th>Windows</th><th>.NET</th><th>SQL</th><th>Exploited</th></tr></thead>
$($filas -join "`n")
</table></div><p id="none" class="y" style="display:none">No server matches.</p>
<h2>KBs to install</h2>
$($tKB -join "`n")
<h2>Exploited vulnerabilities still open</h2>
$($tCVE -join "`n")
<h2>What PatchGuard did in the last 30 days</h2>
$($tHist -join "`n")
<h2>Can you trust this report?</h2>
<div class="scroll"><table>$($tConf -join "`n")</table></div>
<p class="dim" style="margin-top:18px">Target: minimum fixed build according to the Microsoft bulletins or baseline.json. For .NET the highest version among the main framework files is compared, which is an approximation: confirm doubtful cases with the installed KB. "mo": monthly Windows patches missing among the bulletins loaded.</p>
</main><script>
$($script:JsReporte)
</script></body></html>
"@
    # Short table for the email, kept inside the report as a comment.
    $peores = foreach ($s in @($res | Where-Object { $_.Estado -ne 'UP TO DATE' } | Select-Object -First 15)) { "<tr><td style=`"padding:4px 16px 4px 0`"><b>$(ConvertTo-PGHtml $s.Nombre)</b></td><td style=`"padding:4px 16px 4px 0`">$($s.Estado)</td><td style=`"padding:4px 0`">$(ConvertTo-PGHtml (@($s.Filas | Where-Object { $_.Estado -eq 'OUTDATED' -and $_.KB } | ForEach-Object { $_.KB } | Select-Object -Unique) -join ', '))</td></tr>" }
    $resto = @($res | Where-Object { $_.Estado -ne 'UP TO DATE' }).Count - 15
    $tabla = if ($peores) { "<table style=`"border-collapse:collapse;font-size:14px`"><tr><th align=`"left`">Server</th><th align=`"left`">State</th><th align=`"left`">KB</th></tr>$($peores -join '')</table>" } else { '' }
    if ($resto -gt 0) { $tabla += "<p>And $resto more.</p>" }
    $doc = $doc.Replace('</main><script>', ('</main><!--mail' + $tabla + 'mail--><script>'))
    Set-Content $html $doc -Encoding UTF8
    Write-PGLog "Report: $html"

    # List of reports with their counters, and the state of each server in this one (to compare with the next).
    $datos2 = Join-Path $script:Raiz 'Data'
    $lista = Join-Path $datos2 'reports.csv'
    $previos = @(if (Test-Path $lista) { Import-PGCsv $lista | Where-Object { $_.Archivo -ne (Split-Path $html -Leaf) } })
    $previos + [pscustomobject]@{ Archivo = (Split-Path $html -Leaf); Fecha = (Get-Date -Format s); Total = $total; Exposed = $num['EXPOSED']; Outdated = $num['OUTDATED']; ToFinish = $terminar; UpToDate = $num['UP TO DATE']; Unsupported = $num['UNSUPPORTED']; NoAccess = ($num['NO ACCESS'] + $num['REVIEW']); Enviado = '' } | Export-PGCsv $lista
    $dirE = Join-Path $datos2 'states'; New-Item $dirE -ItemType Directory -Force | Out-Null
    $res | ForEach-Object { [pscustomobject]@{ Servidor = $_.Nombre; Estado = $_.Estado; Build = $(if ($_.Build) { "$($_.Build).$(@($_.Filas | Where-Object { $_.Componente -eq 'Windows' } | ForEach-Object { ([string]$_.Instalado).Split('.')[-1] })[0])" }) } } | Export-PGCsv (Join-Path $dirE ([IO.Path]::GetFileNameWithoutExtension($html) + '.csv'))

    if ($Config.Correo -and $Config.Correo.Habilitado) {
        try { Send-PGReporte -Html $html -Config $Config }
        catch { Write-PGLog "Could not send the email: $($_.Exception.Message)" 'WARN' }
    }
    $html
}
