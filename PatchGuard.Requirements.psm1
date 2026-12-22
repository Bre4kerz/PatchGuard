#requires -Version 5.1
<#
    PatchGuard - Requirements check: permissions, folders, internet connections and access to the servers.
    Read-only, except the optional repair (-Reparar): it proposes fixes and only applies them if REPAIR is typed. Never reboots.
    Uses Write-PGAvance, Get-PGBarraDescarga and Format-PGReloj from PatchGuard.psm1.
#>
$script:RutaReq = Join-Path $PSScriptRoot 'PatchGuard.Requirements.psm1'
$script:RutaCoreReq = Join-Path $PSScriptRoot 'PatchGuard.psm1'

function New-PGReq {
    param([string]$Grupo, [string]$Prueba, [string]$Estado, [string]$Detalle, [string]$Solucion = '', [string]$Reparar = '')
    [pscustomobject]@{ Grupo = $Grupo; Prueba = $Prueba; Estado = $Estado; Detalle = $Detalle; Solucion = $Solucion; Reparar = $Reparar }
}

# Queries a URL and says whether it is reachable (any HTTP answer counts as a connection). Shows a clock while waiting.
function Test-PGUrl {
    param([string]$Nombre, [string]$Url, $Config, [int]$Seg = 15)
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $proxyTxt = 'no proxy'
    if ($Config -and $Config.Proxy) {
        $px = New-Object System.Net.WebProxy([string]$Config.Proxy); $px.UseDefaultCredentials = $true
        $handler.Proxy = $px; $handler.UseProxy = $true; $proxyTxt = "proxy $($Config.Proxy)"
    }
    else {
        try {
            $px = [System.Net.WebRequest]::GetSystemWebProxy(); $px.Credentials = [System.Net.CredentialCache]::DefaultCredentials
            $handler.Proxy = $px
            $d = $px.GetProxy([uri]$Url)
            if ($d -and $d.AbsoluteUri -ne ([uri]$Url).AbsoluteUri) { $proxyTxt = "system proxy $($d.Authority)" }
        } catch { }
    }
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($Seg)
    $ini = Get-Date; $tick = 0
    $solProxy = 'Check the proxy (Proxy field in config.json) or ask the firewall team to allow that site over HTTPS (443).'
    try {
        $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $Url)
        [void]$req.Headers.TryAddWithoutValidation('User-Agent', 'PatchGuard/1.0')
        $t = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
        while (-not $t.IsCompleted) {
            $tick++
            Write-PGAvance ('   Checking {0} [{1}] {2}  (max wait {3} s; {4})' -f $Nombre, '|/-\'[$tick % 4], (Format-PGReloj ((Get-Date) - $ini)), $Seg, $proxyTxt)
            Start-Sleep -Milliseconds 300
        }
        Write-PGAvance -Fin
        if ($t.IsFaulted -or $t.IsCanceled) {
            $ex = $t.Exception
            while ($ex -and $ex.InnerException) { $ex = $ex.InnerException }
            $msg = if ($t.IsCanceled -or $ex -is [System.Threading.Tasks.TaskCanceledException]) { "no answer in $Seg s ($proxyTxt)" } elseif ($ex) { $ex.Message } else { 'the connection failed' }
            return New-PGReq 'This machine' $Nombre 'FAILED' $msg $solProxy
        }
        $resp = $t.Result
        $ms = [int]((Get-Date) - $ini).TotalMilliseconds
        $cod = [int]$resp.StatusCode
        $resp.Dispose()
        if ($cod -eq 407) { return New-PGReq 'This machine' $Nombre 'FAILED' "the proxy asks for authentication (HTTP 407; $proxyTxt)" 'Configure the proxy or use an account with internet access.' }
        if ($cod -eq 403) { return New-PGReq 'This machine' $Nombre 'WARN' "the web filter blocks it (HTTP 403; $proxyTxt)" 'Ask for that site to be allowed in the proxy or firewall.' }
        if ($cod -ge 200 -and $cod -lt 400) { return New-PGReq 'This machine' $Nombre 'OK' "answers HTTP $cod in $ms ms ($proxyTxt)" }
        New-PGReq 'This machine' $Nombre 'WARN' "reachable, but answers HTTP $cod ($proxyTxt)" 'If downloads fail, try again later.'
    }
    catch { Write-PGAvance -Fin; New-PGReq 'This machine' $Nombre 'FAILED' $_.Exception.Message $solProxy }
    finally { $client.Dispose() }
}

function Get-PGConexionesComprobar {
    param($Config)
    $cat = 'https://www.catalog.update.microsoft.com'
    try { if ($Config.Instalacion.Paquetes.CatalogoUrl) { $cat = [string]$Config.Instalacion.Paquetes.CatalogoUrl } } catch { }
    $lista = @(
        @{ Nombre = 'Microsoft bulletins (MSRC)'; Url = 'https://api.msrc.microsoft.com/cvrf/v3.0/updates' }
        @{ Nombre = 'CISA KEV catalog'; Url = 'https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json' }
        @{ Nombre = 'Microsoft Update Catalog'; Url = $cat }
        @{ Nombre = 'Package download (download.windowsupdate.com)'; Url = 'http://download.windowsupdate.com/' }
        @{ Nombre = 'Package download (dl.delivery.mp.microsoft.com)'; Url = 'http://dl.delivery.mp.microsoft.com/' }
    )
    try { if ($Config.Requisitos -and $Config.Requisitos.Conexiones) { $lista = @($Config.Requisitos.Conexiones | ForEach-Object { @{ Nombre = [string]$_.Nombre; Url = [string]$_.Url } }) } } catch { }
    $lista
}

# This machine: PowerShell version, permissions, domain, folders, space, files and connections.
function Test-PGRequisitosLocal {
    param($Config, [string]$Raiz, [switch]$SinInternet)
    $g = 'This machine'
    $r = New-Object System.Collections.ArrayList
    $add = { param($p, $e, $d, $s, $rep) [void]$r.Add((New-PGReq $g $p $e $d $s $rep)) }

    $v = $PSVersionTable.PSVersion
    if ($v -ge [version]'5.1') { & $add 'PowerShell' 'OK' "version $v" '' } else { & $add 'PowerShell' 'FAILED' "version $v" 'PatchGuard needs PowerShell 5.1 or later.' }

    try {
        $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { & $add 'Running as administrator' 'OK' "$env:USERDOMAIN\$env:USERNAME" '' }
        else { & $add 'Running as administrator' 'FAILED' "$env:USERDOMAIN\$env:USERNAME is not an administrator" 'Open PowerShell with "Run as administrator".' }
    }
    catch { & $add 'Running as administrator' 'WARN' 'could not be checked' '' }

    # Outside a domain (e.g. a Hyper-V host) PatchGuard still works: the servers come from servers.txt. It is a warning, not a failure.
    $enDominio = $false
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        if ($cs.PartOfDomain) {
            $enDominio = $true
            $rol = if ($cs.DomainRole -ge 4) { 'is a domain controller' } else { 'domain member' }
            & $add 'Machine in a domain' 'OK' "$($cs.Domain) ($rol)" ''
        }
        else { & $add 'Machine in a domain' 'WARN' 'does not belong to a domain: standalone mode' 'It works: servers are read from servers.txt. Remote access uses THIS account: use a local administrator with the same user and password on the servers (or a domain account).' }
    }
    catch { & $add 'Machine in a domain' 'WARN' "could not be read ($($_.Exception.Message))" '' }

    if (-not $enDominio) {
        $lista = Join-Path $Raiz 'servers.txt'
        $n = if (Test-Path -LiteralPath $lista) { @(Get-Content -LiteralPath $lista | ForEach-Object { ($_ -replace '#.*$', '').Trim() } | Where-Object { $_ }).Count } else { 0 }
        if ($n) { & $add 'Active Directory (not needed here)' 'OK' "standalone mode: $n servers in servers.txt" '' }
        else { & $add 'Active Directory (not needed here)' 'WARN' 'standalone mode: servers.txt does not exist yet' 'It is asked for (and saved) when you run the analysis, or create servers.txt next to the scripts: one server per line (name, IP or DNS name).' }
    }
    elseif (Get-Module -ListAvailable -Name ActiveDirectory) {
        try {
            Import-Module ActiveDirectory -ErrorAction Stop
            $c = @(Get-ADComputer -Filter * -ResultSetSize 1 -ErrorAction Stop)
            & $add 'Active Directory (module and query)' 'OK' 'the ActiveDirectory module answers' ''
        }
        catch { & $add 'Active Directory (module and query)' 'FAILED' $_.Exception.Message 'Run from a machine with access to a domain controller and a domain account (or use servers.txt).' }
    }
    else { & $add 'Active Directory (module and query)' 'FAILED' 'the ActiveDirectory module is missing' 'Install RSAT: Install-WindowsFeature RSAT-AD-PowerShell' 'ModuloAD' }

    foreach ($d in 'Data', 'Plans', 'Packages', 'Logs', 'Reports') {
        $dir = Join-Path $Raiz $d
        try {
            if (-not (Test-Path -LiteralPath $dir)) { New-Item $dir -ItemType Directory -Force -ErrorAction Stop | Out-Null }
            $tmp = Join-Path $dir ('.pg_prueba_{0}.tmp' -f [guid]::NewGuid().ToString('N'))
            Set-Content -LiteralPath $tmp -Value 'x' -ErrorAction Stop
            Remove-Item -LiteralPath $tmp -Force -ErrorAction Stop
            & $add "Folder $d (write)" 'OK' $dir ''
        }
        catch { & $add "Folder $d (write)" 'FAILED' $_.Exception.Message 'Give this account write permission on the PatchGuard folder.' }
    }

    try {
        $min = 10
        try { if ($Config.Instalacion.EspacioMinimoGB) { $min = [int]$Config.Instalacion.EspacioMinimoGB } } catch { }
        $dirP = Join-Path $Raiz 'Packages'
        $unidad = [IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $dirP -ErrorAction Stop).ProviderPath)
        $gb = [math]::Round((New-Object IO.DriveInfo($unidad)).AvailableFreeSpace / 1GB, 1)
        if ($gb -lt 2) { & $add 'Free space for packages' 'FAILED' "$gb GB free on $unidad" 'Free up space: a cumulative update weighs from hundreds of MB to over 1 GB.' }
        elseif ($gb -lt $min) { & $add 'Free space for packages' 'WARN' "$gb GB free on $unidad (recommended minimum $min GB)" 'Free up space before downloading many packages.' }
        else { & $add 'Free space for packages' 'OK' "$gb GB free on $unidad" '' }
    }
    catch { & $add 'Free space for packages' 'WARN' 'could not be measured' '' }

    try {
        $pq = @(Get-ChildItem -LiteralPath (Join-Path $Raiz 'Packages') -Recurse -File -Include *.msu, *.cab -ErrorAction Stop)
        & $add 'Packages already downloaded' 'OK' ('{0} file(s), {1:N0} MB' -f $pq.Count, (($pq | Measure-Object Length -Sum).Sum / 1MB)) ''
    }
    catch { & $add 'Packages already downloaded' 'OK' '0 files' '' }

    foreach ($a in 'config.json', 'prerequisitos.json', 'vigilancia.json', 'baseline.json', 'soporte.json') {
        $ruta = Join-Path $Raiz $a
        if (-not (Test-Path -LiteralPath $ruta)) { & $add "File $a" 'FAILED' 'does not exist' "Copy $a from the original zip into the PatchGuard folder."; continue }
        try { $null = Get-Content -LiteralPath $ruta -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop; & $add "File $a" 'OK' 'valid JSON' '' }
        catch { & $add "File $a" 'FAILED' "invalid JSON: $($_.Exception.Message)" 'Fix the file (an extra comma or quote).' }
    }

    try {
        if (([Net.ServicePointManager]::SecurityProtocol -band [Net.SecurityProtocolType]::Tls12) -ne 0) { & $add 'TLS 1.2 enabled' 'OK' 'active' '' }
        else { & $add 'TLS 1.2 enabled' 'WARN' 'not active by default (PatchGuard turns it on when connecting)' 'If the connection fails, enable TLS 1.2 in .NET (SchUseStrongCrypto).' 'TLS12' }
    }
    catch { & $add 'TLS 1.2 enabled' 'WARN' 'could not be checked' '' }

    if (-not $SinInternet) {
        foreach ($c in @(Get-PGConexionesComprobar $Config)) { [void]$r.Add((Test-PGUrl -Nombre $c.Nombre -Url $c.Url -Config $Config)) }
    }
    @($r)
}

# Real probes against a server. Each returns @{ Ok = $true/$false; Detalle = '...' }. They can be replaced in tests.
function Get-PGSondasReales {
    @{
        Dns      = { param($dns) try { $ip = @([Net.Dns]::GetHostAddresses($dns))[0]; @{ Ok = $true; Detalle = $ip.IPAddressToString } } catch { @{ Ok = $false; Detalle = $_.Exception.Message } } }
        Tcp      = { param($dns, $puerto, $ms)
            $c = New-Object Net.Sockets.TcpClient
            try { $x = $c.BeginConnect($dns, $puerto, $null, $null); if ($x.AsyncWaitHandle.WaitOne($ms, $false) -and $c.Connected) { @{ Ok = $true; Detalle = "port $puerto open" } } else { @{ Ok = $false; Detalle = "port $puerto closed or filtered" } } }
            catch { @{ Ok = $false; Detalle = $_.Exception.Message } } finally { $c.Close() } }
        # Only when 445 is closed: is it on, and when did it last sign in to Active Directory?
        Vida     = { param($dns, $nombre)
            $v = @{ Ping = $false; Vecino = $false; Ultimo = $null }
            try { $v.Ping = [bool](Test-Connection -ComputerName $dns -Count 1 -Quiet -ErrorAction Stop) } catch { }
            # In the same network, a machine that is on answers ARP even if its firewall closes everything.
            try { $ip = @([Net.Dns]::GetHostAddresses($dns) | ForEach-Object { $_.IPAddressToString }); $v.Vecino = [bool]@(Get-NetNeighbor -IPAddress $ip -ErrorAction Stop | Where-Object { [string]$_.State -eq 'Reachable' }).Count } catch { }
            try { $r = ([adsisearcher]"(&(objectCategory=computer)(sAMAccountName=$nombre`$))").FindOne(); if ($r -and $r.Properties['lastlogontimestamp'].Count) { $v.Ultimo = [datetime]::FromFileTime([long]$r.Properties['lastlogontimestamp'][0]) } } catch { }
            $v }
        Registro = { param($dns)
            try {
                $k = [Microsoft.Win32.RegistryKey]::OpenRemoteBaseKey('LocalMachine', $dns)
                try { $b = $k.OpenSubKey('SOFTWARE\Microsoft\Windows NT\CurrentVersion').GetValue('CurrentBuildNumber'); @{ Ok = $true; Detalle = "build $b" } } finally { $k.Close() }
            } catch { @{ Ok = $false; Detalle = $_.Exception.Message } } }
        Escritura = { param($dns)
            $ruta = "\\$dns\C`$\ProgramData\.pg_prueba_$([guid]::NewGuid().ToString('N')).tmp"
            try { Set-Content -LiteralPath $ruta -Value 'x' -ErrorAction Stop; Remove-Item -LiteralPath $ruta -Force -ErrorAction Stop; @{ Ok = $true; Detalle = 'can write to C$' } }
            catch { @{ Ok = $false; Detalle = $_.Exception.Message } } }
        Disco    = { param($dns)
            try { $d = Get-WmiObject -Class Win32_LogicalDisk -ComputerName $dns -Filter "DeviceID='C:'" -ErrorAction Stop; @{ Ok = $true; Detalle = '{0:N1} GB free on C:' -f ($d.FreeSpace / 1GB); GB = [math]::Round($d.FreeSpace / 1GB, 1) } }
            catch { @{ Ok = $false; Detalle = $_.Exception.Message } } }
        Tareas   = { param($dns)
            try {
                $s = New-Object -ComObject Schedule.Service; $s.Connect($dns)
                # If the firewall blocks it, Connect still works through an old way that cannot create the task: there the folders do not exist.
                try { $null = $s.GetFolder('\Microsoft'); @{ Ok = $true; Detalle = 'can create scheduled tasks' } }
                catch { if ($_.Exception.GetBaseException().HResult -eq -2147024891) { throw }; @{ Ok = $false; Detalle = 'blocked by the firewall of the server'; Firewall = $true } }
            } catch { @{ Ok = $false; Detalle = $_.Exception.Message } } }
    }
}

# Port 445 closed: what else answers decides how it can be opened, or whether the server is still there.
function Get-PGCaso445 {
    param([string]$Nombre, [string]$DNS, [bool]$P135, [string]$Detalle, [int]$TimeoutMs, $Sondas)
    $sin = @{ Detalle = $Detalle; Solucion = 'Open TCP 445 to the server (Windows or network firewall).'; Reparar = '' }
    if (-not $Sondas.Vida) { return $sin }
    $rm = [bool](& $Sondas.Tcp $DNS 5985 $TimeoutMs).Ok; $rdp = [bool](& $Sondas.Tcp $DNS 3389 $TimeoutMs).Ok
    $v = & $Sondas.Vida $DNS $Nombre
    $oye = @(if ($rm) { 'WinRM' }; if ($P135) { 'RPC' }; if ($rdp) { 'Remote Desktop' }; if ($v.Ping) { 'ping' })
    $ult = if ($v.Ultimo) { "last sign-in to the domain: $(([datetime]$v.Ultimo).ToString('yyyy-MM-dd'))" } else { '' }
    $dominio = [bool]$v.Ultimo
    if ($rm -or $P135) { return @{ Detalle = "$Detalle; it answers $($oye -join ', ')"; Solucion = "Repair opens it through $(if ($rm) { 'WinRM' } else { 'WMI' }), only for this machine."; Reparar = 'Acceso' } }
    if ($oye.Count -or $v.Vecino) {
        $d = "$Detalle; $(if ($oye.Count) { "it answers $($oye -join ', ')" } else { 'it is on, but it answers nothing' })"
        if ($dominio) { return @{ Detalle = $d; Solucion = 'It is on. Open by policy opens it with a group policy, only for this machine.'; Reparar = 'Politica' } }
        return @{ Detalle = $d; Solucion = 'It is on. Open TCP 445 on its firewall, only for this machine.'; Reparar = '' }
    }
    $d = "nothing answers$(if ($ult) { "; $ult" })"
    # Windows updates that date every 9 to 14 days: 45 days without it is not a delay.
    if ($dominio -and ((Get-Date) - [datetime]$v.Ultimo).TotalDays -gt 45) { return @{ Detalle = $d; Solucion = "Off or retired: $ult. If it no longer exists, use Exclude in Inventory."; Reparar = '' } }
    if ($dominio) { return @{ Detalle = $d; Solucion = "Check that it is on ($ult). If it is, use Open by policy."; Reparar = 'Politica' } }
    @{ Detalle = $d; Solucion = 'It is off, or a firewall closes everything. Check that it is on.'; Reparar = '' }
}

# One server: DNS, ports 445 and 135, remote registry, write to C$, space and scheduled tasks.
function Test-PGRequisitosServidor {
    param($Servidor, [int]$TimeoutMs = 1500, [double]$MinGB = 10, $Sondas)
    if (-not $Sondas) { $Sondas = Get-PGSondasReales }
    $nombre = [string]$Servidor.Nombre
    $dns = if ($Servidor.DNS) { [string]$Servidor.DNS } else { $nombre }
    $r = New-Object System.Collections.ArrayList
    $add = { param($p, $e, $d, $s, $rep) [void]$r.Add((New-PGReq $nombre $p $e $d $s $rep)) }
    $omitir = { param($p, $porque) [void]$r.Add((New-PGReq $nombre $p 'FAILED' "skipped: $porque" '')) }

    $x = & $Sondas.Dns $dns
    if ($x.Ok) { & $add 'DNS' 'OK' $x.Detalle '' } else { & $add 'DNS' 'FAILED' $x.Detalle "Check that $dns resolves from this machine (DNS or misspelled name)." }
    $dnsOk = [bool]$x.Ok
    $p445 = $false; $p135 = $false
    if ($dnsOk) {
        $x = & $Sondas.Tcp $dns 445 $TimeoutMs
        $p445 = [bool]$x.Ok
        $r445 = $x; $x = & $Sondas.Tcp $dns 135 $TimeoutMs
        $p135 = [bool]$x.Ok
        if ($p445) { & $add 'SMB 445' 'OK' $r445.Detalle '' } else { $c = Get-PGCaso445 $nombre $dns $p135 $r445.Detalle $TimeoutMs $Sondas; & $add 'SMB 445' 'FAILED' $c.Detalle $c.Solucion $c.Reparar }
        if ($x.Ok) { & $add 'RPC 135' 'OK' $x.Detalle '' } else { & $add 'RPC 135' 'FAILED' $x.Detalle 'Open TCP 135 and the dynamic RPC ports (rules "Remote Scheduled Tasks Management / WMI").' }
    }
    else { & $omitir 'SMB 445' 'the name does not resolve'; & $omitir 'RPC 135' 'the name does not resolve' }

    if ($p445) {
        $x = & $Sondas.Registro $dns
        if ($x.Ok) { & $add 'Remote registry' 'OK' $x.Detalle '' } else { & $add 'Remote registry' 'FAILED' $x.Detalle 'Start the "Remote Registry" service (RemoteRegistry) and use an administrator account of the server.' 'RegistroRemoto' }
        $x = & $Sondas.Escritura $dns
        if ($x.Ok) { & $add 'Write to C$' 'OK' $x.Detalle '' } else { & $add 'Write to C$' 'FAILED' $x.Detalle "This account signs in but is not an administrator there. Check on the server that Domain Admins is in its local Administrators group." }
    }
    else { & $omitir 'Remote registry' 'no SMB 445'; & $omitir 'Write to C$' 'no SMB 445' }

    if ($p135) {
        $x = & $Sondas.Disco $dns
        if ($x.Ok) {
            $est = if ($x.GB -ne $null -and [double]$x.GB -lt $MinGB) { 'WARN' } else { 'OK' }
            $sol = if ($est -eq 'WARN') { "Less than $MinGB GB free. Repair empties the Windows Update cache." } else { '' }
            & $add 'Space on C:' $est $x.Detalle $sol $(if ($est -eq 'WARN') { 'Espacio' })
        }
        else { & $add 'Space on C:' 'WARN' $x.Detalle 'Could not be read through WMI; PatchGuard checks it again when installing.' }
        $x = & $Sondas.Tareas $dns
        if ($x.Ok) { & $add 'Remote scheduled tasks' 'OK' $x.Detalle '' } else { & $add 'Remote scheduled tasks' 'FAILED' $x.Detalle $(if ($x.Firewall) { 'Repair opens it, only for this machine. By hand: the firewall rules "Remote Scheduled Tasks Management" of the server.' } else { 'Without this the installation cannot be launched: check RPC and administrator permissions.' }) $(if ($x.Firewall) { 'Firewall' }) }
    }
    else { & $omitir 'Space on C:' 'no RPC 135'; & $omitir 'Remote scheduled tasks' 'no RPC 135' }
    @($r)
}

# Unique servers of a plan (Server and DNS). -Filas: already chosen rows; otherwise all rows of the CSV.
function Get-PGServidoresDePlan {
    param([string]$Plan, $Filas)
    $f = if ($Filas) { @($Filas) } else { @(Import-PGCsv $Plan) }
    @($f | Group-Object Servidor | ForEach-Object { [pscustomobject]@{ Nombre = $_.Name; DNS = [string]$_.Group[0].DNS; Anillo = [string]$_.Group[0].Anillo } })
}

function Write-PGReqLinea {
    param($R)
    $m, $c = switch ($R.Estado) { 'OK' { '[ OK ]', 'Green' } 'WARN' { '[ !! ]', 'Yellow' } default { '[FAIL]', 'Red' } }
    Write-Host ('  {0} {1,-40} {2}' -f $m, $R.Prueba, $R.Detalle) -ForegroundColor $c
    if ($R.Estado -ne 'OK' -and $R.Solucion) { Write-Host ('         -> {0}' -f $R.Solucion) -ForegroundColor DarkGray }
}

# Runs a block in the background showing a clock (never a frozen screen). Returns what the block emits.
function Invoke-PGConReloj {
    param([scriptblock]$Script, [object[]]$Argumentos = @(), [string]$Descripcion = 'working', [int]$LimiteSeg = 600, [switch]$Todo)
    $ini = Get-Date; $tick = 0
    $job = Start-Job -ScriptBlock $Script -ArgumentList $Argumentos
    try {
        while (-not (Wait-Job -Job $job -Timeout 1)) {
            $tick++
            Write-PGAvance ('   {0} [{1}] {2}  (max wait {3} s)' -f $Descripcion, '|/-\'[$tick % 4], (Format-PGReloj ((Get-Date) - $ini)), $LimiteSeg)
            if (Test-PGParar) { Stop-Job -Job $job; throw "Stopped by you: $Descripcion" }
            if (((Get-Date) - $ini).TotalSeconds -gt $LimiteSeg) { Stop-Job -Job $job; throw "Did not finish in $LimiteSeg s: $Descripcion" }
        }
        Write-PGAvance -Fin
        $r = @(Receive-Job -Job $job -ErrorAction Stop); if ($Todo) { $r } else { $r | Select-Object -Last 1 }
    }
    finally { Write-PGAvance -Fin; Remove-Job -Job $job -Force -ErrorAction SilentlyContinue }
}

# Repair actions (they can be replaced in tests). Each returns @{ Ok; Detalle } or throws an error.
function Get-PGAccionesReparacion {
    @{
        ModuloAD = {
            if (Get-Command Install-WindowsFeature -ErrorAction SilentlyContinue) {
                $x = Install-WindowsFeature -Name RSAT-AD-PowerShell -ErrorAction Stop
                if (-not $x.Success) { throw 'Windows could not complete the installation of RSAT-AD-PowerShell' }
                @{ Ok = $true; Detalle = 'ActiveDirectory module installed (it does not change the server role)' }
            }
            elseif (Get-Command Add-WindowsCapability -ErrorAction SilentlyContinue) {
                [void](Add-WindowsCapability -Online -Name 'Rsat.ActiveDirectory.DS-LDS.Tools~~~~0.0.1.0' -ErrorAction Stop)
                @{ Ok = $true; Detalle = 'Active Directory RSAT tools installed' }
            }
            else { throw 'this system does not allow installing RSAT from PowerShell' }
        }
        TLS12 = {
            foreach ($k in 'HKLM:\SOFTWARE\Microsoft\.NET Framework\v4.0.30319', 'HKLM:\SOFTWARE\Wow6432Node\Microsoft\.NET Framework\v4.0.30319') {
                if (-not (Test-Path -LiteralPath $k)) { [void](New-Item -Path $k -Force) }
                [void](New-ItemProperty -LiteralPath $k -Name 'SchUseStrongCrypto' -Value 1 -PropertyType DWord -Force)
                [void](New-ItemProperty -LiteralPath $k -Name 'SystemDefaultTlsVersions' -Value 1 -PropertyType DWord -Force)
            }
            @{ Ok = $true; Detalle = 'TLS 1.2 enabled in .NET; close and reopen PowerShell for it to apply' }
        }
        RegistroRemoto = {
            param($dns)
            $q = (& sc.exe "\\$dns" query RemoteRegistry 2>&1 | Out-String)
            if ($LASTEXITCODE -ne 0) { throw ('could not query the service: ' + ($q -replace '\s+', ' ').Trim()) }
            if ($q -match 'RUNNING') { throw 'the service was already running: the problem is account permissions or the firewall, not the service' }
            $c = (& sc.exe "\\$dns" config RemoteRegistry start= demand 2>&1 | Out-String)
            if ($LASTEXITCODE -ne 0) { throw ('could not enable the service: ' + ($c -replace '\s+', ' ').Trim()) }
            $o = (& sc.exe "\\$dns" start RemoteRegistry 2>&1 | Out-String)
            if ($LASTEXITCODE -ne 0 -and $o -notmatch '1056') { throw ('could not start the service: ' + ($o -replace '\s+', ' ').Trim()) }
            Start-Sleep -Seconds 2
            $q2 = (& sc.exe "\\$dns" query RemoteRegistry 2>&1 | Out-String)
            if ($q2 -notmatch 'RUNNING') { throw 'the service did not stay started' }
            @{ Ok = $true; Detalle = 'Remote Registry service started (manual startup)' }
        }
    }
}

# Proposes and applies what can be fixed from here. Returns $true if something changed.
function Invoke-PGReparaciones {
    param($Resultados, [object[]]$Servidores = @(), [switch]$SinPreguntar, $Acciones)
    if (-not $Acciones) { $Acciones = Get-PGAccionesReparacion }
    $items = @($Resultados | Where-Object { $_.Reparar -and $_.Reparar -ne 'Politica' -and $_.Estado -ne 'OK' } | Sort-Object Reparar, Grupo -Unique)
    if (-not $items.Count) { return $false }
    $desc = @{
        ModuloAD       = 'install the Active Directory module (RSAT-AD-PowerShell). It only adds tools: it does not turn the machine into a DC nor reboot.'
        TLS12          = 'enable TLS 1.2 by default in .NET (registry change on this machine, recommended by Microsoft).'
        RegistroRemoto = 'start the "Remote Registry" service and leave it on manual startup.'
        Firewall       = 'open the Windows firewall of the server for remote scheduled tasks, only for this machine.'
        Acceso         = 'open port 445 of the server through WinRM or WMI, only for this machine.'
        Espacio        = 'empty the Windows Update download cache of the server to free up space.'
    }
    Write-Host ''
    Write-Host ' CAN BE FIXED HERE:' -ForegroundColor Cyan
    $n = 0
    foreach ($i in $items) { $n++; Write-Host ('  {0}. [{1}] {2}' -f $n, $i.Grupo, $desc[$i.Reparar]) -ForegroundColor White }
    if (-not $SinPreguntar -and (Read-Host 'Type REPAIR to apply it (Enter = no)') -cne 'REPAIR') { return $false }
    $cambio = $false
    foreach ($i in $items) {
        $etq = '[{0}] {1}' -f $i.Grupo, $i.Reparar
        try {
            $dns = $i.Grupo
            $sv = @($Servidores | Where-Object { [string]$_.Nombre -eq $i.Grupo })[0]
            if ($sv -and $sv.DNS) { $dns = [string]$sv.DNS }
            $args2 = if ($i.Reparar -eq 'RegistroRemoto') { @($dns) } else { @() }
            $x = if ($i.Reparar -eq 'Acceso') { Open-PGAcceso $i.Grupo $dns } elseif ($i.Reparar -eq 'Firewall') { Set-PGFirewallTareas $i.Grupo $dns } elseif ($i.Reparar -eq 'Espacio') { Clear-PGEspacio $i.Grupo $dns } else { Invoke-PGConReloj -Script $Acciones[$i.Reparar] -Argumentos $args2 -Descripcion ("Repairing $etq") }
            if ($x -and $x.Ok) { Write-Host ('  [ OK ] {0}  {1}' -f $etq, $x.Detalle) -ForegroundColor Green; Write-PGLog "$($i.Grupo): repaired, $($x.Detalle)"; $cambio = $true }
            else { Write-Host ('  [FAIL] {0}  the action was not confirmed' -f $etq) -ForegroundColor Red }
        }
        catch { Write-Host ('  [FAIL] {0}  {1}' -f $etq, $_.Exception.Message) -ForegroundColor Red; Write-PGLog "$($i.Grupo): it could not be repaired. $($_.Exception.Message)" 'WARN' }
    }
    $cambio
}

# Orchestrates: this machine and, if given, the servers (in parallel, with progress). Saves a CSV in Logs\.
function Invoke-PGRequisitos {
    param($Config, [string]$Raiz, [object[]]$Servidores = @(), [switch]$SinInternet, [int]$Hilos = 10, $Sondas, [switch]$Reparar, [switch]$SinPreguntar, $Acciones)
    $todos = New-Object System.Collections.ArrayList
    $min = 10
    try { if ($Config.Instalacion.EspacioMinimoGB) { $min = [double]$Config.Instalacion.EspacioMinimoGB } } catch { }
    $tms = 1500
    try { if ($Config.TimeoutPuertoMs) { $tms = [int]$Config.TimeoutPuertoMs } } catch { }

    Write-Host ''
    Write-Host ' THIS MACHINE' -ForegroundColor Cyan
    foreach ($x in @(Test-PGRequisitosLocal -Config $Config -Raiz $Raiz -SinInternet:$SinInternet)) { [void]$todos.Add($x); Write-PGReqLinea $x }

    $lista = @($Servidores)
    if ($lista.Count) {
        Write-Host ''
        Write-Host (" SERVERS ({0})" -f $lista.Count) -ForegroundColor Cyan
        $res = New-Object System.Collections.ArrayList
        $ini = Get-Date
        if ($Sondas) {
            $i = 0
            foreach ($s in $lista) {
                $i++
                Write-PGAvance ('   Servers {0} {1} of {2}  {3}' -f (Get-PGBarraDescarga (100 * ($i - 1) / $lista.Count)), ($i - 1), $lista.Count, (Format-PGReloj ((Get-Date) - $ini)))
                foreach ($x in @(Test-PGRequisitosServidor -Servidor $s -TimeoutMs $tms -MinGB $min -Sondas $Sondas)) { [void]$res.Add($x) }
            }
            Write-PGAvance -Fin
        }
        else {
            $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
            $iss.ImportPSModule(@($script:RutaCoreReq, $script:RutaReq))
            $pool = [runspacefactory]::CreateRunspacePool(1, [math]::Max(1, $Hilos), $iss, $Host)
            $pool.Open()
            try {
                $tareas = foreach ($s in $lista) {
                    $ps = [powershell]::Create().AddScript({
                        param($core, $req, $srv, $ms, $gb)
                        if (-not (Get-Command Test-PGRequisitosServidor -ErrorAction SilentlyContinue)) { Import-Module $core -DisableNameChecking; Import-Module $req -DisableNameChecking }
                        Test-PGRequisitosServidor -Servidor $srv -TimeoutMs $ms -MinGB $gb
                    }).AddArgument($script:RutaCoreReq).AddArgument($script:RutaReq).AddArgument($s).AddArgument($tms).AddArgument($min)
                    $ps.RunspacePool = $pool
                    [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); Nombre = $s.Nombre }
                }
                while ($true) {
                    $listos = @($tareas | Where-Object { $_.Handle.IsCompleted }).Count
                    Write-PGAvance ('   Servers {0} {1} of {2}  {3}' -f (Get-PGBarraDescarga (100 * $listos / $lista.Count)), $listos, $lista.Count, (Format-PGReloj ((Get-Date) - $ini)))
                    if ($listos -ge $lista.Count) { break }
                    Start-Sleep -Milliseconds 500
                }
                Write-PGAvance -Fin
                foreach ($t in $tareas) {
                    try { foreach ($x in @($t.PS.EndInvoke($t.Handle))) { [void]$res.Add($x) } }
                    catch { [void]$res.Add((New-PGReq $t.Nombre 'Check' 'FAILED' $_.Exception.Message '')) }
                    finally { $t.PS.Dispose() }
                }
            }
            finally { $pool.Close(); $pool.Dispose() }
        }
        foreach ($x in $res) { [void]$todos.Add($x) }

        # Matrix: one row per server.
        $cols = 'DNS', 'SMB 445', 'RPC 135', 'Remote registry', 'Write to C$', 'Space on C:', 'Remote scheduled tasks'
        $tit = 'DNS', '445', '135', 'Reg', 'C$', 'Disk', 'Tasks'
        Write-Host ('  {0,-20}' -f 'Server') -NoNewline -ForegroundColor Gray
        foreach ($t in $tit) { Write-Host (' {0,-6}' -f $t) -NoNewline -ForegroundColor Gray }
        Write-Host ''
        foreach ($g in $res | Group-Object Grupo) {
            Write-Host ('  {0,-20}' -f $(if ($g.Name.Length -gt 20) { $g.Name.Substring(0, 19) + '~' } else { $g.Name })) -NoNewline
            foreach ($c in $cols) {
                $x = @($g.Group | Where-Object { $_.Prueba -eq $c })[0]
                $m, $col = if (-not $x) { '--', 'DarkGray' } else { switch ($x.Estado) { 'OK' { 'OK', 'Green' } 'WARN' { '!!', 'Yellow' } default { 'XX', 'Red' } } }
                Write-Host (' {0,-6}' -f $m) -NoNewline -ForegroundColor $col
            }
            Write-Host ''
        }
        $malos = @($res | Where-Object { $_.Estado -ne 'OK' })
        if ($malos.Count) {
            Write-Host ''
            Write-Host ' Details of what is not right:' -ForegroundColor Cyan
            foreach ($g in $malos | Group-Object Grupo) {
                Write-Host ("  {0}" -f $g.Name) -ForegroundColor White
                foreach ($x in $g.Group) { Write-PGReqLinea $x }
            }
        }
    }

    $fallos = @($todos | Where-Object { $_.Estado -eq 'FAILED' })
    $avisos = @($todos | Where-Object { $_.Estado -eq 'WARN' })
    $srvMalos = @($todos | Where-Object { $_.Grupo -ne 'This machine' -and $_.Estado -eq 'FAILED' } | Select-Object -ExpandProperty Grupo -Unique)
    Write-Host ''
    $resumen = ('SUMMARY: {0} checks, {1} with warnings, {2} failed' -f $todos.Count, $avisos.Count, $fallos.Count)
    if ($lista.Count) { $resumen += ('. Servers ready: {0} of {1}' -f ($lista.Count - $srvMalos.Count), $lista.Count) }
    $col = if ($fallos.Count) { 'Red' } elseif ($avisos.Count) { 'Yellow' } else { 'Green' }
    Write-Host (' ' + $resumen) -ForegroundColor $col
    if ($srvMalos.Count) { Write-Host (' Without full access (they cannot be installed until fixed): ' + ($srvMalos -join ', ')) -ForegroundColor Red }
    try {
        $dirLogs = Join-Path $Raiz 'Logs'
        if (-not (Test-Path -LiteralPath $dirLogs)) { New-Item $dirLogs -ItemType Directory -Force | Out-Null }
        $csv = Join-Path $dirLogs ('Requirements_{0:yyyyMMdd_HHmmss}.csv' -f (Get-Date))
        $todos | Export-PGCsv $csv
        Write-Host (" Details saved in: $csv") -ForegroundColor DarkGray
    }
    catch { }
    if ($Reparar -and (Invoke-PGReparaciones -Resultados $todos -Servidores $lista -SinPreguntar:$SinPreguntar -Acciones $Acciones)) {
        Write-Host ''
        Write-Host ' Checking again after repairing...' -ForegroundColor Cyan
        return @(Invoke-PGRequisitos -Config $Config -Raiz $Raiz -Servidores $lista -SinInternet -Hilos $Hilos -Sondas $Sondas)
    }
    @($todos)
}

Export-ModuleMember -Function Invoke-PGConReloj, Get-PGAccionesReparacion, Invoke-PGReparaciones, Test-PGUrl, Test-PGRequisitosLocal, Get-PGSondasReales, Test-PGRequisitosServidor, Get-PGServidoresDePlan, Invoke-PGRequisitos, Get-PGConexionesComprobar
