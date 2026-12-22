<#
    PatchGuard - Functional checks. Runs ON the server as SYSTEM, loaded by Install-Local.ps1 and Reboot-Local.ps1.
    The same checks are done before patching, right before rebooting and after rebooting; what counts is the difference.
    It only reads: it opens connections, asks for web pages (GET) and queries states. The only thing that can do more is a check of type
    "script" that YOU write in checks.json.
    Each check: Id, Tipo, Nombre, Ok, Valor, Leve (a difference is shown but does not block), Normal (it is stopped on purpose: not a fault).
#>

function New-Salud {
    param([string]$Tipo, [string]$Id, [string]$Nombre, [bool]$Ok, [string]$Valor, [switch]$Leve, [switch]$Normal)
    [pscustomobject]@{ Id = "${Tipo}:$Id"; Tipo = $Tipo; Nombre = $Nombre; Ok = $Ok; Valor = $Valor; Leve = [bool]$Leve; Normal = [bool]$Normal }
}

# region Sistema salud
function Test-SaludDC { try { (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ProductOptions' -ErrorAction Stop).ProductType -eq 'LanmanNT' } catch { $false } }
function Test-SaludServicio { param([string]$Nombre) [bool](Get-Service -Name $Nombre -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Running' }) }

# TCP ports that a service listens on: port and process. Left out: dynamic ports, the ones Windows opens and closes by itself (5040, 5357, 7680) and programs opened by someone in a session.
function Get-SaludEscuchas {
    $proc = @{}; foreach ($p in @(Get-Process)) { $proc[[int]$p.Id] = $p }
    foreach ($c in @(Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object { $_.LocalPort -lt 49152 -and $_.LocalPort -notin 5040, 5357, 7680 } | Sort-Object LocalPort, OwningProcess -Unique)) {
        $p = $proc[[int]$c.OwningProcess]
        if (-not $p -or $p.SessionId -ne 0) { continue }
        [pscustomobject]@{ Puerto = [int]$c.LocalPort; Proceso = [string]$p.ProcessName }
    }
}

# Started IIS sites: name, bindings ("http/*:80:,https/*:443:www.x.com") and the paths of their applications.
function Get-SaludSitios {
    $app = Join-Path $env:windir 'System32\inetsrv\appcmd.exe'
    if (-not (Test-Path -LiteralPath $app) -or -not (Test-SaludServicio 'W3SVC')) { return }
    $ErrorActionPreference = 'Continue'
    foreach ($s in @(& $app list site '/state:Started' '/text:name' | Where-Object { $_ })) {
        [pscustomobject]@{ Nombre = [string]$s; Enlaces = [string]@(& $app list site "$s" '/text:bindings')[0]; Rutas = @(& $app list app "/site.name:$s" '/text:path' | Where-Object { $_ }) }
    }
}

# SQL instances: name to connect to and whether its service is running. In a cluster the name is the virtual one.
function Get-SaludInstancias {
    $b = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server'
    $k = Get-Item "$b\Instance Names\SQL" -ErrorAction SilentlyContinue
    if (-not $k) { return }
    foreach ($i in $k.GetValueNames()) {
        $srv = 'localhost'; try { $v = (Get-ItemProperty "$b\$($k.GetValue($i))\Cluster" -ErrorAction Stop).ClusterName; if ($v) { $srv = $v } } catch { }
        $def = $i -eq 'MSSQLSERVER'
        [pscustomobject]@{ Nombre = $i; Conexion = $(if ($def) { $srv } else { "$srv\$i" }); Corre = (Test-SaludServicio $(if ($def) { 'MSSQLSERVER' } else { "MSSQL`$$i" })) }
    }
}

# Databases of an instance and their state. Throws if it does not answer.
function Get-SaludBases {
    param([string]$Conexion)
    $cn = New-Object Data.SqlClient.SqlConnection "Server=$Conexion;Integrated Security=SSPI;Connect Timeout=15;Application Name=PatchGuard"
    try {
        $cn.Open()
        $cmd = $cn.CreateCommand(); $cmd.CommandTimeout = 20; $cmd.CommandText = 'SELECT name, state_desc FROM sys.databases WHERE name <> ''tempdb'''
        $rd = $cmd.ExecuteReader()
        while ($rd.Read()) { [pscustomobject]@{ Nombre = [string]$rd[0]; Estado = [string]$rd[1] } }
    }
    finally { $cn.Dispose() }
}

function Get-SaludDirectorio {
    $r = [ordered]@{}
    $com = @(Get-CimInstance Win32_Share -ErrorAction Stop | ForEach-Object { [string]$_.Name })
    foreach ($x in 'SYSVOL', 'NETLOGON') { $r["share $x"] = @(($com -contains $x), $(if ($com -contains $x) { 'shared' } else { 'not shared' })) }
    $dom = ''
    try {
        $root = [ADSI]'LDAP://localhost/RootDSE'
        $nc = [string]$root.Properties['defaultNamingContext'].Value; $sin = [string]$root.Properties['isSynchronized'].Value
        $dom = ($nc -replace '^DC=', '' -replace ',DC=', '.')
        $r['LDAP'] = @(($nc -and $sin -eq 'TRUE'), $(if (-not $nc) { 'no answer' } elseif ($sin -eq 'TRUE') { 'answers' } else { 'answers, not synchronized yet' }))
    }
    catch { $r['LDAP'] = @($false, 'no answer') }
    if ($dom -and (Test-SaludServicio 'DNS')) {
        $n = 0; try { $n = @(Resolve-DnsName "_ldap._tcp.dc._msdcs.$dom" -Type SRV -Server 127.0.0.1 -DnsOnly -ErrorAction Stop | Where-Object { [string]$_.Type -eq 'SRV' }).Count } catch { }
        $r['DNS of the domain'] = @(($n -gt 0), $(if ($n) { 'resolves' } else { 'does not resolve' }))
    }
    $r
}

# Replication links of a DC: partner and result of the last attempt (0 = correct).
function Get-SaludReplicas {
    foreach ($g in @(Get-CimInstance -Namespace 'root\MicrosoftActiveDirectory' -ClassName MSAD_ReplNeighbor -ErrorAction Stop | Group-Object SourceDsaCN)) {
        [pscustomobject]@{ Socio = $g.Name; Fallos = @($g.Group | Where-Object { $_.LastSyncResult -ne 0 }).Count; Total = $g.Count }
    }
}

function Get-SaludVM {
    if (-not (Test-SaludServicio 'vmms')) { return }
    @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_ComputerSystem -ErrorAction Stop | Where-Object { $_.Name -match '^[0-9A-Fa-f]{8}-' }) |
        ForEach-Object { [pscustomobject]@{ Id = [string]$_.Name; Nombre = [string]$_.ElementName; Corre = ([int]$_.EnabledState -eq 2) } }
}

function Get-SaludCarpetas {
    @(Get-CimInstance Win32_Share -ErrorAction Stop | Where-Object { $_.Type -eq 0 -and $_.Name -notin 'SYSVOL', 'NETLOGON' }) |
        ForEach-Object { [pscustomobject]@{ Nombre = [string]$_.Name; Ruta = [string]$_.Path; Existe = [bool](Test-Path -LiteralPath $_.Path) } }
}
# endregion Sistema salud

# Asks for a web page and returns its code. It connects to the given address and says the name of the site (Host and SNI), so it tests THIS
# server even if the name goes through a load balancer. The certificate is not judged: only whether the page answers.
function Invoke-SaludWeb {
    param([string]$Esquema, [string]$Conectar, [int]$Puerto, [string]$Nombre, [string]$Ruta = '/', [int]$Seg = 20)
    $r = @{ Codigo = 0; Cuerpo = ''; Error = '' }
    $c = $null
    try {
        $c = if ($Conectar -like '*:*') { New-Object Net.Sockets.TcpClient ([Net.Sockets.AddressFamily]::InterNetworkV6) } else { New-Object Net.Sockets.TcpClient }
        $a = $c.BeginConnect($Conectar, $Puerto, $null, $null)
        if (-not $a.AsyncWaitHandle.WaitOne($Seg * 1000, $false)) { throw 'it does not accept the connection' }
        $c.EndConnect($a)
        $s = $c.GetStream(); $s.ReadTimeout = $Seg * 1000; $s.WriteTimeout = $Seg * 1000
        if ($Esquema -eq 'https') {
            $s = New-Object Net.Security.SslStream($s, $false, ([Net.Security.RemoteCertificateValidationCallback] { $true }))
            # TLS 1.0, 1.1 and 1.2 (192 + 768 + 3072): an old application must not look broken.
            try { $s.AuthenticateAsClient($Nombre, $null, [Security.Authentication.SslProtocols]4032, $false) } catch { throw "TLS: $($_.Exception.GetBaseException().Message)" }
        }
        $puertoTxt = if (($Esquema -eq 'http' -and $Puerto -eq 80) -or ($Esquema -eq 'https' -and $Puerto -eq 443)) { '' } else { ":$Puerto" }
        $b = [Text.Encoding]::ASCII.GetBytes("GET $Ruta HTTP/1.1`r`nHost: $Nombre$puertoTxt`r`nUser-Agent: PatchGuard`r`nAccept: */*`r`nConnection: close`r`n`r`n")
        $s.Write($b, 0, $b.Length); $s.Flush()
        $ms = New-Object IO.MemoryStream; $buf = New-Object byte[] 16384; $fin = (Get-Date).AddSeconds($Seg)
        try { while ($ms.Length -lt 512KB -and (Get-Date) -lt $fin -and ($n = $s.Read($buf, 0, $buf.Length)) -gt 0) { $ms.Write($buf, 0, $n) } } catch { if (-not $ms.Length) { throw 'it does not answer in time' } }
        $t = [Text.Encoding]::UTF8.GetString($ms.ToArray())
        if ($t -notmatch '^HTTP/\d(?:\.\d)? (\d{3})') { throw 'the answer is not a web page' }
        $r.Codigo = [int]$Matches[1]
        $i = $t.IndexOf("`r`n`r`n")
        if ($i -ge 0) {
            $cab = $t.Substring(0, $i); $r.Cuerpo = $t.Substring($i + 4)
            if ($cab -match '(?im)^Transfer-Encoding:\s*chunked') { $r.Cuerpo = [regex]::Replace($r.Cuerpo, '(?m)(^|\r\n)[0-9A-Fa-f]{1,8}(;[^\r\n]*)?\r\n', '') }
        }
    }
    catch { $r.Error = [string]$_.Exception.GetBaseException().Message }
    finally { if ($c) { $c.Close() } }
    $r
}

# True if the time given to the checks is over: what is already done is kept and the group is marked as incomplete.
function Test-SaludTarde { if ($script:SaludFin -and (Get-Date) -gt $script:SaludFin) { $script:SaludCorte = $true; $true } else { $false } }

function Get-SaludIIS {
    $n = 0
    foreach ($s in @(Get-SaludSitios | Where-Object { $_ })) {
        foreach ($e in ($s.Enlaces -split ',(?=[a-z.]+/)')) {
            if ($e -notmatch '^(https?)/(\[[^\]]*\]|[^:]*):(\d+):(.*)$') { continue }
            $esq = $Matches[1]; $ip = $Matches[2].Trim('[', ']'); $pto = [int]$Matches[3]; $nom = $Matches[4].Trim()
            if ($nom -like '*`**') { continue }
            $con = if ($ip -in '', '*', '0.0.0.0', '::') { '127.0.0.1' } else { $ip }
            if (-not $nom) { $nom = if ($con -eq '127.0.0.1') { 'localhost' } else { $con } }
            foreach ($ru in $(if (@($s.Rutas).Count) { $s.Rutas } else { '/' })) {
                if (++$n -gt 40 -or (Test-SaludTarde)) { return }
                $ruta = ([string]$ru).TrimEnd('/') + '/'
                $w = Invoke-SaludWeb $esq $con $pto $nom ([Uri]::EscapeUriString($ruta))
                New-Salud 'web' "$($s.Nombre)|$esq|$ip|$pto|$nom|$ruta" "site $($s.Nombre), ${esq}://${nom}:$pto$ruta" ($w.Codigo -gt 0 -and $w.Codigo -lt 500) $(if ($w.Codigo) { "HTTP $($w.Codigo)" } else { $w.Error })
            }
        }
    }
}

function Get-SaludSQL {
    param([bool]$Cluster)
    foreach ($i in @(Get-SaludInstancias | Where-Object { $_ })) {
        if (-not $i.Corre) { New-Salud 'sql' $i.Nombre "SQL $($i.Nombre)" $false 'stopped' -Normal -Leve:$Cluster; continue }
        try {
            $bases = @(Get-SaludBases $i.Conexion)
            New-Salud 'sql' $i.Nombre "SQL $($i.Nombre)" $true 'connects' -Leve:$Cluster
            foreach ($b in $bases) { New-Salud 'sqldb' "$($i.Nombre)|$($b.Nombre)" "SQL $($i.Nombre), database $($b.Nombre)" ($b.Estado -eq 'ONLINE') $b.Estado -Normal:($b.Estado -in 'OFFLINE', 'RESTORING') -Leve:$Cluster }
        }
        catch {
            $num = 0; $x = $_.Exception.GetBaseException(); if ($x.PSObject.Properties['Number']) { $num = [int]$x.Number }
            # 18456 and the like: the instance is alive, but it does not let SYSTEM in.
            if ($num -in 18456, 18452, 4060, 916) { New-Salud 'sql' $i.Nombre "SQL $($i.Nombre)" $true 'answers (SYSTEM has no login: its databases are not checked)' -Leve:$Cluster }
            else { New-Salud 'sql' $i.Nombre "SQL $($i.Nombre)" $false "does not answer: $($x.Message)" -Leve:$Cluster }
        }
    }
}

# Your own checks (checks.json): url, port, service, file or script.
function Get-SaludPropias {
    param($Pruebas)
    foreach ($p in @($Pruebas | Where-Object { $_ })) {
        if (Test-SaludTarde) { return }
        $ok = $false; $v = ''
        try {
            switch ([string]$p.Tipo) {
                'url' {
                    $u = [Uri][string]$p.Valor
                    $w = Invoke-SaludWeb $u.Scheme $u.Host $u.Port $u.Host $u.PathAndQuery 30
                    $ok = $w.Codigo -gt 0 -and $w.Codigo -lt 400; $v = if ($w.Codigo) { "HTTP $($w.Codigo)" } else { $w.Error }
                    if ($ok -and $p.Contiene -and $w.Cuerpo.IndexOf([string]$p.Contiene, [StringComparison]::OrdinalIgnoreCase) -lt 0) { $ok = $false; $v += ", without the text '$($p.Contiene)'" }
                }
                'port' {
                    $h, $n = if ([string]$p.Valor -match '^(.+):(\d+)$') { $Matches[1], $Matches[2] } else { '127.0.0.1', $p.Valor }
                    $c = New-Object Net.Sockets.TcpClient
                    try { $a = $c.BeginConnect($h, [int]$n, $null, $null); $ok = $a.AsyncWaitHandle.WaitOne(10000, $false) -and $c.Connected } finally { $c.Close() }
                    $v = if ($ok) { 'open' } else { 'closed' }
                }
                'service' { $ok = Test-SaludServicio ([string]$p.Valor); $v = if ($ok) { 'running' } else { 'not running' } }
                'file' { $ok = Test-Path -LiteralPath ([string]$p.Valor); $v = if ($ok) { 'exists' } else { 'not found' } }
                'script' {
                    if (-not (Test-Path -LiteralPath ([string]$p.Valor) -PathType Leaf)) { $v = 'the script is not on the server'; break }
                    $pr = Start-Process powershell.exe -ArgumentList ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $p.Valor) -PassThru -WindowStyle Hidden -ErrorAction Stop
                    [void]$pr.Handle
                    if ($pr.WaitForExit(120000)) { $ok = $pr.ExitCode -eq 0; $v = "exit code $($pr.ExitCode)" } else { try { $pr.Kill() } catch { }; $v = 'did not finish in 2 min' }
                }
            }
        }
        catch { $ok = $false; $v = [string]$_.Exception.GetBaseException().Message }
        New-Salud 'own' "$($p.Tipo)|$($p.Nombre)|$($p.Valor)" ([string]$p.Nombre) $ok $v
    }
}

# All the checks of this server. Errores: groups that could not be done (they are not taken as broken). LimiteSeg: does not start another group after it.
function Get-Salud {
    param($Pruebas, [int]$LimiteSeg = 0, [scriptblock]$Avance)
    $cl = Test-SaludServicio 'ClusSvc'
    $dc = Test-SaludDC
    $grupos = [ordered]@{
        own   = @('your own checks', { Get-SaludPropias $Pruebas })
        web   = @('web sites', { Get-SaludIIS })
        sql   = @('SQL Server', { Get-SaludSQL $cl })
        dc    = @('Active Directory', { if ($dc) { $d = Get-SaludDirectorio; foreach ($k in $d.Keys) { New-Salud 'dc' $k "Active Directory, $k" ([bool]$d[$k][0]) ([string]$d[$k][1]) } } })
        repl  = @('replication', { if ($dc) { foreach ($x in @(Get-SaludReplicas)) { New-Salud 'repl' $x.Socio "replication from $($x.Socio)" (-not $x.Fallos) $(if ($x.Fallos) { "$($x.Fallos) of $($x.Total) failing" } else { 'correct' }) -Leve } } })
        # In a cluster the machines and folders move to another node: they are not compared.
        vm    = @('virtual machines', { if (-not $cl) { foreach ($x in @(Get-SaludVM)) { New-Salud 'vm' $x.Id "virtual machine $($x.Nombre)" $x.Corre $(if ($x.Corre) { 'running' } else { 'off' }) -Normal } } })
        share = @('shared folders', { if (-not $cl) { foreach ($x in @(Get-SaludCarpetas)) { New-Salud 'share' $x.Nombre "shared folder $($x.Nombre)" $x.Existe $(if ($x.Existe) { 'available' } else { "its folder $($x.Ruta) does not exist" }) } } })
        port  = @('ports', { foreach ($x in @(Get-SaludEscuchas)) { New-Salud 'port' "$($x.Puerto)|$($x.Proceso)" "port $($x.Puerto) ($($x.Proceso))" $true 'open' -Leve:$cl } })
    }
    $lista = @(); $err = @(); $script:SaludCorte = $false
    $script:SaludFin = if ($LimiteSeg) { (Get-Date).AddSeconds($LimiteSeg) } else { $null }
    foreach ($g in $grupos.Keys) {
        if (Test-SaludTarde) { $err += $g; continue }
        if ($Avance) { & $Avance $grupos[$g][0] }
        try { $lista += @(& $grupos[$g][1] | Where-Object { $_ }); if ($script:SaludCorte) { $err += $g } } catch { $err += $g; if (Get-Command Write-Reg -ErrorAction SilentlyContinue) { Write-Reg "Checks: $($grupos[$g][0]) could not be read: $($_.Exception.Message)" } }
    }
    [pscustomobject]@{ Fecha = (Get-Date -Format s); Pruebas = @($lista); Errores = @($err) }
}

# Difference between two photos. Resultado: SAME, BROKEN (it worked and does not now), ALREADY (it already failed), FIXED or UNKNOWN (could not be read now).
function Compare-Salud {
    param($Antes, $Ahora)
    $idx = @{}; foreach ($x in @($Ahora.Pruebas | Where-Object { $_ })) { $idx[[string]$x.Id] = $x }
    $previos = @{}; foreach ($x in @($Antes.Pruebas | Where-Object { $_ })) { $previos[[string]$x.Id] = $true }
    foreach ($a in @($Antes.Pruebas | Where-Object { $_ })) {
        $b = $idx[[string]$a.Id]
        $v = if ($b) { [string]$b.Valor } else { 'not there' }
        $grupo = if ($a.Tipo -eq 'sqldb') { 'sql' } else { [string]$a.Tipo }
        $r = if (-not $b -and @($Ahora.Errores) -contains $grupo) { $v = 'could not be checked'; 'UNKNOWN' }
            elseif (-not $a.Ok) { if ($b -and $b.Ok) { 'FIXED' } elseif ($a.Normal) { 'SAME' } else { 'ALREADY' } }
            elseif ($b -and $b.Ok) {
                # A page that answered and now gives a 4xx error is not the same, even if the site is alive.
                if ($a.Tipo -eq 'web' -and $a.Valor -match 'HTTP [123]\d\d' -and $b.Valor -match 'HTTP 4\d\d') { 'BROKEN' } else { 'SAME' }
            }
            else {
                $r2 = 'BROKEN'
                if (-not $b -and $a.Tipo -eq 'sqldb' -and @($Ahora.Pruebas | Where-Object { $_.Tipo -eq 'sql' -and $_.Id -eq ('sql:' + ([string]$a.Id).Substring(6).Split('|')[0]) -and $_.Valor -like 'answers (SYSTEM*' }).Count) { $r2 = 'UNKNOWN'; $v = 'could not be checked' }
                # A program that chooses its port each time it starts: same program, another port.
                if ($a.Tipo -eq 'port') {
                    $p = ([string]$a.Id).Split('|')[-1]
                    if ($p -notin 'System', 'svchost') {
                        $otro = @($Ahora.Pruebas | Where-Object { $_.Tipo -eq 'port' -and ([string]$_.Id).Split('|')[-1] -eq $p -and -not $previos.ContainsKey([string]$_.Id) })
                        if ($otro.Count) { $r2 = 'SAME'; $v = 'now ' + (([string]$otro[0].Id).Split('|')[0] -replace '^port:', 'port ') }
                    }
                }
                $r2
            }
        [pscustomobject]@{ Tipo = [string]$a.Tipo; Nombre = [string]$a.Nombre; Antes = [string]$a.Valor; Ahora = $v; Resultado = $r; Leve = [bool]$a.Leve; Nota = '' }
    }
}
