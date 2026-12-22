#requires -Version 5.1
<#
    PatchGuard - Local packages: downloads the plan's KBs from the Microsoft Update Catalog, stores them in
    Packages\<build>\ and leaves them ready to be sent over the network to the servers (installation with wusa/dism).
    Any .msu/.cab that you leave by hand in Packages\ or Packages\<build>\ also works (the name must contain the KB).
    NOTE: the Catalog has no official API. If its page changes, the automatic download fails with a clear message and
    the Packages\ folder keeps working by hand. Test with Test-Catalog.ps1.
#>

# Catalog product per Windows Server build (regex on the package title).
$script:SOCatalogo = @{
    '7601'  = @{ Nombre = 'Windows Server 2008 R2'; Rx = 'Windows Server 2008 R2' }
    '9200'  = @{ Nombre = 'Windows Server 2012';    Rx = 'Windows Server 2012(?! R2)' }
    '9600'  = @{ Nombre = 'Windows Server 2012 R2'; Rx = 'Windows Server 2012 R2' }
    '14393' = @{ Nombre = 'Windows Server 2016';    Rx = 'Windows Server 2016' }
    '17763' = @{ Nombre = 'Windows Server 2019';    Rx = 'Windows Server 2019' }
    '20348' = @{ Nombre = 'Windows Server 2022';    Rx = 'Windows Server 2022|server operating system,? version 21H2' }
    '26100' = @{ Nombre = 'Windows Server 2025';    Rx = 'Windows Server 2025|server operating system,? version 24H2' }
    # SQL Server updates (CU / GDR): one folder (Packages\SQL\) for all versions; the package is an .exe, matched by KB.
    'SQL'   = @{ Nombre = 'SQL Server';             Rx = 'SQL Server' }
}

function Get-PGPaquetesConfig {
    param($Config)
    $d = @{ CatalogoUrl = 'https://www.catalog.update.microsoft.com'; TotalMin = 90; SinDatosSeg = 90; Reintentos = 2; ConsultaSeg = 40 }
    if ($Config -and $Config.PSObject.Properties['Instalacion'] -and $Config.Instalacion.PSObject.Properties['Paquetes'] -and $Config.Instalacion.Paquetes) {
        $p = $Config.Instalacion.Paquetes
        foreach ($k in @($d.Keys)) { if ($p.PSObject.Properties[$k] -and $null -ne $p.$k -and "$($p.$k)" -ne '') { $d[$k] = $p.$k } }
    }
    [pscustomobject]$d
}

function Get-PGSOCatalogo {
    param([string]$Build)
    $script:SOCatalogo[[string]$Build]
}

# ---- Local cache -------------------------------------------------------------------------------------------------

# Looks for the package of a KB (or of several, as alternatives) in Packages\<build>\ and then in Packages\.
function Find-PGPaquete {
    param([string]$Raiz, [string]$Build, [string[]]$KBs)
    $base = Join-Path $Raiz 'Packages'
    foreach ($kb in @($KBs)) {
        $n = [string]$kb -replace '\D'
        if (-not $n) { continue }
        foreach ($d in @((Join-Path $base $Build), $base)) {
            if (-not (Test-Path -LiteralPath $d)) { continue }
            $f = @(Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match "(?i)kb$n(?!\d)" -and $_.Name -notmatch '(?i)arm64|-x86' -and ($_.Extension -match '(?i)^\.(msu|cab)$' -or ($Build -eq 'SQL' -and $_.Extension -ieq '.exe')) -and $_.Length -gt 1MB } |
                Sort-Object LastWriteTime -Descending | Select-Object -First 1)
            if ($f.Count) { return [pscustomobject]@{ KB = "KB$n"; Archivo = $f[0].FullName; MB = [math]::Round($f[0].Length / 1MB, 1) } }
        }
    }
}

# ---- Catalog ----------------------------------------------------------------------------------------------------

# Web access to the Catalog. Separate so it can be tested. Returns the response text.
function Invoke-PGCatalogoWeb {
    param([string]$Url, [string]$Cuerpo, $Config, [string]$Descripcion = 'querying the Catalog', [int]$LimiteSeg = 0)
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
    Add-Type -AssemblyName System.Net.Http
    $pc = Get-PGPaquetesConfig $Config
    $limite = if ($LimiteSeg -gt 0) { $LimiteSeg } else { [math]::Max(5, [int]$pc.ConsultaSeg) }
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
    $proxyTxt = 'no proxy'
    if ($Config -and $Config.Proxy) {
        $px = New-Object System.Net.WebProxy([string]$Config.Proxy); $px.UseDefaultCredentials = $true
        $handler.Proxy = $px; $handler.UseProxy = $true; $proxyTxt = "proxy $($Config.Proxy)"
    }
    else {
        try {
            $px = [System.Net.WebRequest]::GetSystemWebProxy(); $px.Credentials = [System.Net.CredentialCache]::DefaultCredentials
            $handler.Proxy = $px
            $dest = $px.GetProxy([uri]$Url)
            if ($dest -and $dest.AbsoluteUri -ne ([uri]$Url).AbsoluteUri) { $proxyTxt = "system proxy $($dest.Authority)" }
        } catch { }
    }
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($limite)
    $inicio = Get-Date; $tick = 0
    try {
        if ($Cuerpo) { $cont = New-Object System.Net.Http.StringContent($Cuerpo, [Text.Encoding]::UTF8, 'application/x-www-form-urlencoded'); $t = $client.PostAsync($Url, $cont) }
        else { $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $Url); [void]$req.Headers.TryAddWithoutValidation('User-Agent', 'PatchGuard/1.0'); $t = $client.SendAsync($req) }
        $leer = $null
        while ($true) {
            $listo = if ($leer) { $leer.IsCompleted } else { $t.IsCompleted }
            if ($listo) {
                if (-not $leer) {
                    if ($t.IsFaulted -or $t.IsCanceled) { break }
                    $resp = $t.Result
                    if (-not $resp.IsSuccessStatusCode) { throw "HTTP $([int]$resp.StatusCode) $($resp.ReasonPhrase)" }
                    $leer = $resp.Content.ReadAsStringAsync(); continue
                }
                break
            }
            $tick++
            Write-PGAvance ('   Catalog: {0} [{1}] {2}  (max wait {3} s; {4})' -f $Descripcion, '|/-\'[$tick % 4], (Format-PGReloj ((Get-Date) - $inicio)), $limite, $proxyTxt)
            Start-Sleep -Milliseconds 500
        }
        Write-PGAvance -Fin
        if ($leer) { if ($leer.IsFaulted -or $leer.IsCanceled) { $t = $leer } else { return $leer.Result } }
        $ex = $t.Exception
        while ($ex -and $ex.InnerException) { $ex = $ex.InnerException }
        if ($t.IsCanceled -or ($ex -and $ex -is [System.Threading.Tasks.TaskCanceledException])) { throw "No answer from the Catalog in $limite s ($proxyTxt). Check the proxy or firewall of the PatchGuard machine" }
        throw $(if ($ex) { $ex.Message } else { 'The Catalog query failed' })
    }
    finally { Write-PGAvance -Fin; $client.Dispose() }
}

# Quick check (10 s max) that this machine reaches the Catalog. Avoids waiting minutes to discover a network block.
function Test-PGAlcanceCatalogo {
    param($Config, [int]$Seg = 10)
    $cat = (Get-PGPaquetesConfig $Config).CatalogoUrl.TrimEnd('/')
    try { [void](Invoke-PGCatalogoWeb -Url "$cat/" -Config $Config -Descripcion 'checking that the Catalog is reachable' -LimiteSeg $Seg); [pscustomobject]@{ Ok = $true; Motivo = ''; Sitio = $cat } }
    catch { [pscustomobject]@{ Ok = $false; Motivo = [string]$_.Exception.Message; Sitio = $cat } }
}

function ConvertFrom-PGCatalogoHtml {
    param([string]$Html)
    $limpio = { param($t) (($t -replace '(?s)<[^>]+>', ' ') -replace '&nbsp;', ' ' -replace '&amp;', '&' -replace '&#39;', "'" -replace '&quot;', '"' -replace '\s+', ' ').Trim() }
    foreach ($m in [regex]::Matches($Html, '(?s)<tr[^>]*\sid="([0-9a-fA-F-]{36})_R\d+"[^>]*>(.*?)</tr>')) {
        $celdas = @([regex]::Matches($m.Groups[2].Value, '(?s)<td[^>]*>(.*?)</td>') | ForEach-Object { & $limpio $_.Groups[1].Value } | Where-Object { $_ })
        if ($celdas.Count -lt 4) { continue }
        $fecha = $null
        $dt = [datetime]::MinValue
        foreach ($c in $celdas) { if ($c -match '^\d{1,2}/\d{1,2}/\d{4}$' -and [datetime]::TryParse($c, [Globalization.CultureInfo]::GetCultureInfo('en-US'), 'None', [ref]$dt)) { $fecha = $dt; break } }
        [pscustomobject]@{ Id = $m.Groups[1].Value; Titulo = $celdas[0]; Productos = $celdas[1]; Clasificacion = $celdas[2]; Fecha = $fecha; Tamano = ($celdas | Where-Object { $_ -match '^\d+(\.\d+)?\s*[MGK]B$' } | Select-Object -First 1) }
    }
}

# Search results for a KB (all products).
function Get-PGCatalogoBusqueda {
    param([string]$KB, $Config)
    $c = Get-PGPaquetesConfig $Config
    $n = [string]$KB -replace '\D'
    $html = Invoke-PGCatalogoWeb -Url ("{0}/Search.aspx?q=KB{1}" -f $c.CatalogoUrl.TrimEnd('/'), $n) -Config $Config -Descripcion "searching KB$n"
    @(ConvertFrom-PGCatalogoHtml $html)
}

# From the results, the x64 package of the product of that build (the most recent).
function Select-PGCatalogoPaquete {
    param($Resultados, [string]$Build, [string]$KB)
    $so = Get-PGSOCatalogo $Build
    if (-not $so) { return $null }
    $n = [string]$KB -replace '\D'
    if ($Build -eq 'SQL') {
        # SQL Server package: the title carries the KB and the product says SQL Server (it is x64; ARM and x86 are left out).
        return @($Resultados | Where-Object {
            ($_.Titulo -match 'SQL Server' -or $_.Productos -match 'SQL Server') -and $_.Titulo -match "KB$n" -and $_.Titulo -notmatch '(?i)arm64|x86-based|itanium|preview'
        } | Sort-Object Fecha -Descending | Select-Object -First 1)
    }
    @($Resultados | Where-Object {
        ($_.Titulo -match $so.Rx -or $_.Productos -match $so.Rx) -and $_.Titulo -match "KB$n" -and $_.Titulo -match '(?i)x64' -and
        $_.Titulo -notmatch '(?i)arm64|x86-based|itanium|dynamic update|preview'
    } | Sort-Object Fecha -Descending | Select-Object -First 1)
}

# Download links of a Catalog update: url, digest (SHA1 in base64) and file name.
function Get-PGCatalogoEnlaces {
    param([string]$Id, $Config)
    $c = Get-PGPaquetesConfig $Config
    $json = '[{"size":0,"languages":"","uidInfo":"' + $Id + '","updateID":"' + $Id + '"}]'
    $cuerpo = 'updateIDs=' + [uri]::EscapeDataString($json) + '&updateIDsBlockedForImport=&wsusApiPresent=&contentImport=&sku=&serverName=&ssl=&portNumber=&version='
    $txt = Invoke-PGCatalogoWeb -Url ("{0}/DownloadDialog.aspx" -f $c.CatalogoUrl.TrimEnd('/')) -Cuerpo $cuerpo -Config $Config -Descripcion "requesting the download link"
    # Some links carry www.download.windowsupdate.com, which does not resolve: the correct host has no www.
    $txt = $txt -replace '(?i)www\.download\.windowsupdate', 'download.windowsupdate'
    foreach ($m in [regex]::Matches($txt, "(?i)downloadInformation\[(\d+)\]\.files\[(\d+)\]\.url\s*=\s*'([^']+)'")) {
        $pref = [regex]::Escape(("downloadInformation[{0}].files[{1}]" -f $m.Groups[1].Value, $m.Groups[2].Value))
        $dg = [regex]::Match($txt, "(?i)$pref\.digest\s*=\s*'([^']*)'")
        $al = [regex]::Match($txt, "(?i)$pref\.digestAlgorithm\s*=\s*'([^']*)'")
        $url = $m.Groups[3].Value
        [pscustomobject]@{ Url = $url; Digest = $(if ($dg.Success) { $dg.Groups[1].Value } else { '' }); Algoritmo = $(if ($al.Success) { $al.Groups[1].Value } else { 'SHA1' })
            Archivo = [IO.Path]::GetFileName(($url -split '\?')[0]) }
    }
}

# Downloads the missing packages. $Necesarios: objects with Build, KBs, Etiqueta. Returns one result per package.
function Sync-PGPaquetes {
    param([string]$Raiz, $Necesarios, $Config)
    $pc = Get-PGPaquetesConfig $Config
    $lista = @($Necesarios); $idx = 0; $totalPaq = $lista.Count; $sinResp = 0
    foreach ($nec in $lista) {
        $idx++; $pref = "[$idx/$totalPaq] "
        if (Test-PGParar) { Write-PGLog "${pref}$($nec.Etiqueta): not downloaded, you pressed Stop" 'WARN'; continue }
        $res = [pscustomobject]@{ Build = $nec.Build; Etiqueta = $nec.Etiqueta; Estado = ''; Archivo = ''; MB = 0; Detalle = '' }
        $ya = Find-PGPaquete -Raiz $Raiz -Build $nec.Build -KBs $nec.KBs
        if ($ya) { Write-PGLog "${pref}$($nec.Etiqueta): already downloaded"; $res.Estado = 'ALREADY DOWNLOADED'; $res.Archivo = $ya.Archivo; $res.MB = $ya.MB; $res; continue }
        if ($sinResp -ge 2) { $res.Estado = 'NOT FOUND'; $res.Detalle = 'The Catalog did not answer in the previous attempts; skipped. Check proxy/firewall or copy the .msu into Packages\' + $nec.Build + '\'; Write-PGLog "${pref}$($nec.Etiqueta): skipped, the Catalog does not answer" 'WARN'; $res; continue }
        if (-not (Get-PGSOCatalogo $nec.Build)) { $res.Estado = 'UNSUPPORTED'; $res.Detalle = "Build $($nec.Build) is not in the product table. Copy the .msu into Packages\$($nec.Build)\ by hand."; $res; continue }
        $errores = New-Object System.Collections.ArrayList
        function Err { param($m) [void]$errores.Add($m); Write-PGLog "${pref}$m" 'WARN' }
        foreach ($kb in @($nec.KBs)) {
            try {
                Write-PGLog "${pref}Catalog: searching $kb for Windows build $($nec.Build)..."
                $busq = @(Get-PGCatalogoBusqueda -KB $kb -Config $Config)
                if (-not $busq.Count) { Err "$kb : the Catalog returned no results (if the page changed, download by hand)"; continue }
                $sel = Select-PGCatalogoPaquete -Resultados $busq -Build $nec.Build -KB $kb
                if (-not $sel) { Err "$kb : no x64 package for $((Get-PGSOCatalogo $nec.Build).Nombre) among $($busq.Count) results"; continue }
                $ext = if ($nec.Build -eq 'SQL') { '(?i)\.exe$' } else { '(?i)\.(msu|cab)$' }
                $enl = @(Get-PGCatalogoEnlaces -Id $sel.Id -Config $Config | Where-Object { $_.Archivo -match $ext } | Sort-Object { $_.Archivo -notmatch '(?i)\.msu$' })
                if (-not $enl.Count) { Err "$kb : the Catalog gave no $(if ($nec.Build -eq 'SQL') { '.exe' } else { '.msu/.cab' }) download link"; continue }
                # Several files (e.g. checkpoint cumulatives): only the one whose name carries this KB is the right one. Never the first one that comes.
                $kbN = [string]$kb -replace '\D'
                $propios = @($enl | Where-Object { $_.Archivo -match "(?i)kb$kbN(?!\d)" })
                if ($propios.Count) { $e = $propios[0] }
                elseif ($enl.Count -eq 1) { $e = $enl[0] }
                else { Err "$kb : the Catalog offers $($enl.Count) files and none carries this KB in its name ($(@($enl | ForEach-Object { $_.Archivo }) -join ', ')). Download the right one by hand"; continue }
                $dir = Join-Path (Join-Path $Raiz 'Packages') $nec.Build
                New-Item $dir -ItemType Directory -Force | Out-Null
                $dest = Join-Path $dir $e.Archivo
                if ($e.Archivo -notmatch "(?i)kb$([string]$kb -replace '\D')") { $dest = Join-Path $dir ("{0}_{1}" -f $kb, $e.Archivo) }
                Write-PGLog "${pref}Catalog: downloading $kb ($($sel.Titulo))"
                $ok = $false; $ultimo = ''
                for ($i = 0; $i -le [int]$pc.Reintentos -and -not $ok -and -not (Test-PGParar); $i++) {
                    try {
                        $sha = if ($e.Digest) { $e.Digest } else { '' }
                        $r = Invoke-PGDescarga -Url $e.Url -Destino $dest -Config $Config -Etiqueta $kb -Prefijo $pref -Binario -TotalMin ([int]$pc.TotalMin) -SinDatosSeg ([int]$pc.SinDatosSeg) -DigestBase64 $sha -Algoritmo $e.Algoritmo
                        $ok = $true; $res.MB = $r.MB; Write-PGLog ("${pref}$kb : DOWNLOADED {0:N0} MB in {1} s" -f $r.MB, $r.Seg)
                    }
                    catch { $ultimo = $_.Exception.Message; Write-PGLog "Catalog: attempt $($i + 1) failed: $ultimo" 'WARN' }
                }
                if (-not $ok) { Err "$kb : the download failed ($ultimo)"; continue }
                $sinResp = 0; $res.Estado = 'DOWNLOADED'; $res.Archivo = $dest; $res.Detalle = $sel.Titulo
                break
            }
            catch { if ($_.Exception.Message -match '^No answer') { $sinResp++ }; Err "$kb : $($_.Exception.Message)" }
        }
        if (-not $res.Estado) { $res.Estado = 'NOT FOUND'; $res.Detalle = ($errores -join ' | ') + " -> Download the .msu from the Catalog by hand and copy it to Packages\$($nec.Build)\" }
        $res
    }
}

Export-ModuleMember -Function Get-PGPaquetesConfig, Get-PGSOCatalogo, Find-PGPaquete, Invoke-PGCatalogoWeb, Test-PGAlcanceCatalogo, ConvertFrom-PGCatalogoHtml, Get-PGCatalogoBusqueda, Select-PGCatalogoPaquete, Get-PGCatalogoEnlaces, Sync-PGPaquetes
