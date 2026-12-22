#requires -Version 5.1
<#
    PatchGuard - Inventory and vulnerability assessment for domain servers.
    Phases 1 and 2: read-only. Does not install, reboot or change configuration.
#>

$script:Raiz       = $PSScriptRoot
$script:RutaModulo = $PSCommandPath
$script:Log        = $null

$script:NombreSO = @{
    '6003'  = 'Windows Server 2008'
    '7601'  = 'Windows Server 2008 R2'
    '9200'  = 'Windows Server 2012'
    '9600'  = 'Windows Server 2012 R2'
    '14393' = 'Windows Server 2016'
    '17763' = 'Windows Server 2019'
    '20348' = 'Windows Server 2022'
    '26100' = 'Windows Server 2025'
}
$script:AnioSQL = @{ 11 = '2012'; 12 = '2014'; 13 = '2016'; 14 = '2017'; 15 = '2019'; 16 = '2022'; 17 = '2025' }

#region Utilidades -----------------------------------------------------------------

# The window (PatchGuard.App.ps1) runs the operations in a background runspace and leaves two things there:
#   $global:PGSink     queue where the engine leaves what is happening (log lines, progress, state of each server)
#   $global:PGControl  shared table: Parar = the person pressed Stop
# Without them (console menus, -Automatic) everything is written on screen as always.
function Send-PGEvento {
    param([string]$Tipo, [hashtable]$Datos = @{})
    if (-not $global:PGSink) { return }
    $Datos.Tipo = $Tipo; $Datos.Hora = Get-Date
    $global:PGSink.Enqueue($Datos)
}
function Test-PGParar { [bool]($global:PGControl -and $global:PGControl.Parar) }

function Write-PGLog {
    param(
        [string]$Mensaje,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Nivel = 'INFO'
    )
    $linea = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Nivel, $Mensaje
    if ($script:Log) { for ($i = 1; $i -le 5; $i++) { try { Add-Content -Path $script:Log -Value $linea -Encoding UTF8 -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds (40 * $i) } } }
    if ($global:PGSink) { Send-PGEvento 'log' @{ Nivel = $Nivel; Texto = $Mensaje }; return }
    $color = @{ INFO = 'Gray'; WARN = 'Yellow'; ERROR = 'Red' }[$Nivel]
    Write-Host $linea -ForegroundColor $color
}

# Column names: the code works with internal names; everything the user sees (CSV files, tables, reports)
# goes through these two functions so it is shown in English. Import accepts both English and old Spanish headers.
$script:MapaColumnas = [ordered]@{
    Servidor = 'Server'; Componente = 'Component'; Instalado = 'Installed'; Objetivo = 'Target'; CVEsPendientes = 'PendingCVEs'; CVEsExplotados = 'ExploitedCVEs'
    Explotada = 'Exploited'; Expuesto = 'Exposed'; EsDC = 'IsDC'; ReinicioPendiente = 'RebootPending'; Fuente = 'Source'
    Estado = 'Status'; Puntaje = 'Score'; Prioridad = 'Priority'; Detalle = 'Detail'; Impacto = 'Impact'; Parche = 'Patch'
    Aprobar = 'Approve'; Anillo = 'Ring'; Rol = 'Role'; Accion = 'Action'; Motivo = 'Reason'; CVEsVigilados = 'WatchedCVEs'
    Inicio = 'Start'; Objetivos = 'Targets'; Origen = 'Origin'; Nombre = 'Name'; Instalacion = 'Install'
    Nota = 'Note'; Etiqueta = 'Label'; Grupo = 'Group'; Prueba = 'Check'; Solucion = 'Fix'; Reparar = 'Repair'; SO = 'OS'; UltimoArranque = 'LastBoot'; UltimoLogon = 'LastLogon'; NivelNET4 = 'NET4Level'; NivelNET35 = 'NET35Level'; ClusterNombre = 'ClusterName'; Instancia = 'Instance'; Edicion = 'Edition'; Productos = 'Products'; Fecha = 'Date'; Creado = 'Created'; Tamano = 'Size'; Algoritmo = 'Algorithm'; Archivo = 'File'; Mes = 'Month'; Titulo = 'Title'; Producto = 'Product'; Enviado = 'SentTo'
}
function ConvertTo-PGVista {
    param([Parameter(ValueFromPipeline)]$Fila)
    process {
        if ($null -eq $Fila) { return }
        $o = [ordered]@{}
        foreach ($p in $Fila.PSObject.Properties) { $n = if ($script:MapaColumnas.Contains($p.Name)) { $script:MapaColumnas[$p.Name] } else { $p.Name }; $o[$n] = $p.Value }
        [pscustomobject]$o
    }
}
function ConvertFrom-PGVista {
    param([Parameter(ValueFromPipeline)]$Fila)
    begin { $inv = @{}; foreach ($k in $script:MapaColumnas.Keys) { $inv[$script:MapaColumnas[$k]] = $k } }
    process {
        if ($null -eq $Fila) { return }
        $o = [ordered]@{}
        foreach ($p in $Fila.PSObject.Properties) { $n = if ($inv.ContainsKey($p.Name)) { $inv[$p.Name] } else { $p.Name }; $o[$n] = $p.Value }
        [pscustomobject]$o
    }
}
function Export-PGCsv {
    param([Parameter(Mandatory, Position = 0)][string]$Ruta, [Parameter(ValueFromPipeline)]$Fila)
    begin { $acum = New-Object System.Collections.ArrayList }
    process { if ($null -ne $Fila) { [void]$acum.Add($Fila) } }
    end {
        # The window reads these files while an operation writes them: a sharing failure is retried.
        for ($i = 1; ; $i++) {
            try { @($acum | ConvertTo-PGVista) | Export-Csv -LiteralPath $Ruta -NoTypeInformation -Encoding UTF8 -ErrorAction Stop; break }
            catch { if ($i -ge 8 -or $_.Exception.GetBaseException() -isnot [IO.IOException] -or $_.Exception.GetBaseException() -is [IO.DirectoryNotFoundException]) { throw }; Start-Sleep -Milliseconds (60 * $i) }
        }
    }
}
function Import-PGCsv {
    param([Parameter(Mandatory, Position = 0)][string]$Ruta)
    # Plans from earlier versions marked SQL rows as "SQL: install by hand": now PatchGuard installs them too.
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Ruta)
    $fs = [IO.File]::Open($full, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try { $txt = (New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)).ReadToEnd() } finally { $fs.Dispose() }
    @($txt | ConvertFrom-Csv | ConvertFrom-PGVista | ForEach-Object { if ($_.PSObject.Properties['Accion'] -and $_.Accion -eq 'SQL: install by hand') { $_.Accion = 'Install' }; $_ })
}

function Initialize-PGSesion {
    param([string]$Ruta = $script:Raiz)
    $script:Raiz = $Ruta
    foreach ($d in 'Data', 'Reports', 'Logs') {
        New-Item (Join-Path $Ruta $d) -ItemType Directory -Force | Out-Null
    }
    $script:Log = Join-Path $Ruta ('Logs\PatchGuard_{0:yyyyMMdd}.log' -f (Get-Date))
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Get-Content (Join-Path $Ruta 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Test-PGAdmin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# If the session is not elevated, offers to reopen PatchGuard through the Windows UAC prompt. Returns $true if the new window was opened.
function Request-PGElevacion {
    param([Parameter(Mandatory)][string]$Script, [string[]]$Argumentos = @(), [switch]$SinPreguntar, [switch]$Ventana)
    Write-Host 'This PowerShell window is not running as administrator.' -ForegroundColor Yellow
    Write-Host 'PatchGuard can reopen as administrator: Windows will show the UAC prompt. Use a domain administrator account (with rights on the servers).' -ForegroundColor Yellow
    if (-not $SinPreguntar) {
        $r = (Read-Host 'Reopen now as administrator? (Y = yes, Enter = no)').Trim()
        if ($r -notmatch '^(s|si|y|yes)$') { return $false }
    }
    try {
        $exe = (Get-Process -Id $PID).Path
        $lista = @('-NoProfile', '-ExecutionPolicy', 'Bypass') + @(if ($Ventana) { '-WindowStyle', 'Minimized' }) + @(if (-not $Ventana) { '-NoExit' }) + @('-File', ('"{0}"' -f $Script)) + @($Argumentos)
        # Not Start-Process -WindowStyle Minimized: Windows would also minimize the PatchGuard window.
        Start-Process -FilePath $exe -ArgumentList $lista -Verb RunAs -WorkingDirectory (Split-Path -Parent $Script) -ErrorAction Stop
        Write-Host 'A new window was opened as administrator. Continue there; this one can be closed.' -ForegroundColor Green
        $true
    }
    catch {
        Write-Host "Could not open as administrator: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host 'If you cancelled UAC, try again. Or open PowerShell with right-click > Run as administrator.' -ForegroundColor DarkGray
        $false
    }
}

function Test-PGPuerto {
    param([string]$Equipo, [int]$Puerto, [int]$TimeoutMs = 1500)
    $c = New-Object Net.Sockets.TcpClient
    try {
        $r = $c.BeginConnect($Equipo, $Puerto, $null, $null)
        if ($r.AsyncWaitHandle.WaitOne($TimeoutMs, $false) -and $c.Connected) { $true } else { $false }
    }
    catch { $false }
    finally { $c.Close() }
}

function ConvertTo-PGVersion {
    param($Texto)
    if (-not $Texto) { return $null }
    # Takes the first version in the text (2 to 4 numbers separated by dots). Does not join digits separated by other
    # characters: "2.0.50727.9077-4" es 2.0.50727.9077, no 2.0.50727.90774.
    $m = [regex]::Match([string]$Texto, '\d+(\.\d+){1,3}')
    if (-not $m.Success) { return $null }
    $v = $null
    if ([version]::TryParse($m.Value, [ref]$v)) { $v } else { $null }
}

function Get-PGVersionArchivo {
    param([string]$Ruta)
    if (-not (Test-Path -LiteralPath $Ruta)) { return $null }
    $v = (Get-Item -LiteralPath $Ruta).VersionInfo
    New-Object Version $v.FileMajorPart, $v.FileMinorPart, $v.FileBuildPart, $v.FilePrivatePart
}

function Get-PGValor {
    param($Hklm, [string]$Ruta, [string]$Nombre)
    $k = $Hklm.OpenSubKey($Ruta)
    if ($k) { try { $k.GetValue($Nombre) } finally { $k.Close() } }
}

function Test-PGClave {
    param($Hklm, [string]$Ruta)
    $k = $Hklm.OpenSubKey($Ruta)
    if ($k) { $k.Close(); $true } else { $false }
}

function Get-PGInicioServicio {
    param($Hklm, [string]$Nombre)
    $k = $Hklm.OpenSubKey("SYSTEM\CurrentControlSet\Services\$Nombre")
    if (-not $k) { return $null }
    try { [int]$k.GetValue('Start', 3) } finally { $k.Close() }
}

# The service exists and is not disabled (Start = 4).
function Test-PGServicio {
    param($Hklm, [string]$Nombre)
    $i = Get-PGInicioServicio $Hklm $Nombre
    ($null -ne $i) -and ($i -ne 4)
}

# Reads large JSON without the ConvertFrom-Json size limit of PowerShell 5.1.
function ConvertFrom-PGJson {
    param([string]$Ruta)
    Add-Type -AssemblyName System.Web.Extensions
    $s = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $s.MaxJsonLength = [int]::MaxValue
    $s.DeserializeObject([IO.File]::ReadAllText($Ruta))
}

function Get-PGCampo {
    param($Objeto, [string[]]$Ruta)
    $o = $Objeto
    foreach ($k in $Ruta) {
        if ($o -is [Collections.IDictionary] -and $o.ContainsKey($k)) { $o = $o[$k] } else { return $null }
    }
    $o
}

function ConvertTo-PGEtiquetaNet {
    param($Release)
    if (-not $Release) { return '' }
    $r = [int]$Release
    if     ($r -ge 533320) { '4.8.1' }
    elseif ($r -ge 528040) { '4.8' }
    elseif ($r -ge 461808) { '4.7.2' }
    elseif ($r -ge 461308) { '4.7.1' }
    elseif ($r -ge 460798) { '4.7' }
    elseif ($r -ge 394802) { '4.6.2' }
    else                   { 'older than 4.6.2' }
}

function Test-PGEtiquetaNet {
    param([string]$Producto, [string]$Etiqueta)
    if (-not $Etiqueta) { return $false }
    $Producto -match ('(?<![\d.])' + [regex]::Escape($Etiqueta) + '(?!\.?\d)')
}

#endregion

#region Phase 1: inventory -------------------------------------------------------

# True if this machine belongs to an Active Directory domain.
function Test-PGEnDominio {
    try { [bool](Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).PartOfDomain } catch { $false }
}

# Label of who runs the tool: "user @ domain" (domain = DNS domain if there is one, else the NetBIOS domain / machine name).
function Get-PGEtiqueta {
    $u = if ($env:USERNAME) { $env:USERNAME } else { [Environment]::UserName }
    $d = $env:USERDNSDOMAIN
    if (-not $d) { $d = $env:USERDOMAIN }
    if (-not $d) { $d = [Environment]::MachineName }
    if (-not $u) { $u = 'user' }
    ('{0} @ {1}' -f $u, $d.ToLower())
}

# Standalone mode (machine outside a domain, e.g. a Hyper-V host): the servers come from servers.txt, one per line
# (name, IP or DNS name; "#" starts a comment). If the file does not exist it is asked for and saved.
function Get-PGServidoresManuales {
    param($Config)
    $ruta = Join-Path $script:Raiz 'servers.txt'
    $lineas = @()
    if (Test-Path -LiteralPath $ruta) {
        $lineas = @(Get-Content -LiteralPath $ruta | ForEach-Object { ($_ -replace '#.*$', '').Trim() } | Where-Object { $_ })
    }
    # Added by hand in the window (config.json -> Agregar): with them there is no need to ask.
    if (-not $lineas.Count -and @($Config.Agregar | Where-Object { $_ }).Count) { return }
    if (-not $lineas.Count -and $global:PGSink) { throw 'This machine is not in a domain and there is no list of servers yet. Use "Add server" in the Inventory tab.' }
    if (-not $lineas.Count) {
        Write-Host ''
        Write-Host ' This machine is not in a domain (or Active Directory does not answer): servers are taken from servers.txt.' -ForegroundColor Yellow
        $t = (Read-Host ' Type the servers to inventory/patch separated by commas (name, IP or DNS name; Enter = none)').Trim()
        $lineas = @($t.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (-not $lineas.Count) { throw "No servers: write them in $ruta (one per line: name, IP or DNS name)." }
        $malos = @($lineas | Where-Object { $_ -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,252}$' -or $_ -match '\.\.' })
        foreach ($m in $malos) { Write-PGLog "'$m' is not a valid name, IP or DNS name (ignored)" 'WARN' }
        $lineas = @($lineas | Where-Object { $malos -notcontains $_ })
        if (-not $lineas.Count) { throw 'None of the names is valid.' }
        $cab = '# PatchGuard standalone mode: one server per line (name, IP or DNS name). Lines starting with # are ignored.'
        Set-Content -LiteralPath $ruta -Value (@($cab) + $lineas) -Encoding ASCII
        Write-PGLog "Saved $($lineas.Count) servers in $ruta"
    }
    $excluir = @($Config.Excluir)
    $vistos = @{}
    foreach ($l in $lineas) {
        if ($l -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,252}$' -or $l -match '\.\.') { Write-PGLog "servers.txt: '$l' is not a valid name, IP or DNS name (ignored)" 'WARN'; continue }
        $nombre = if ($l -match '^\d{1,3}(\.\d{1,3}){3}$') { $l } else { $l.Split('.')[0] }
        if ($vistos.ContainsKey($nombre) -or $excluir -contains $nombre) { continue }
        $vistos[$nombre] = $true
        [pscustomobject]@{ Nombre = $nombre; DNS = $l; SO_AD = $null; EsDC = $false; UltimoLogon = $null }
    }
}

function Get-PGServidores {
    param($Config)
    $lista = $null
    if (Test-PGEnDominio) {
        try { $lista = @(Get-PGServidoresAD $Config) }
        catch { Write-PGLog "Active Directory did not answer ($($_.Exception.Message)): using servers.txt" 'WARN' }
    }
    else { Write-PGLog 'This machine is not in a domain: standalone mode (servers.txt)' 'WARN' }
    if ($null -eq $lista) { $lista = @(Get-PGServidoresManuales $Config) }
    # Servers outside the domain that were added by hand (config.json -> Agregar).
    $ya = @{}; foreach ($s in $lista) { $ya[[string]$s.Nombre] = $true; $ya[[string]$s.DNS] = $true }
    foreach ($a in @($Config.Agregar | Where-Object { $_ })) {
        $n = if ($a -match '^\d{1,3}(\.\d{1,3}){3}$') { [string]$a } else { ([string]$a).Split('.')[0] }
        if ($a -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,252}$' -or $a -match '\.\.') { Write-PGLog "Agregar: '$a' is not a valid name, IP or DNS name (ignored)" 'WARN'; continue }
        if ($ya[$n] -or $ya[[string]$a] -or @($Config.Excluir) -contains $n) { continue }
        $ya[$n] = $true
        $lista += [pscustomobject]@{ Nombre = $n; DNS = [string]$a; SO_AD = $null; EsDC = $false; UltimoLogon = $null }
    }
    $lista
}

function Get-PGServidoresAD {
    param($Config)
    Import-Module ActiveDirectory -ErrorAction Stop
    $filtro = if ($Config.SoloServidores) { 'OperatingSystem -like "*Server*" -and Enabled -eq $true' } else { 'Enabled -eq $true' }
    $excluir = @($Config.Excluir)
    Get-ADComputer -Filter $filtro -Properties DNSHostName, OperatingSystem, PrimaryGroupID, LastLogonDate |
        Where-Object { $_.DNSHostName -and $excluir -notcontains $_.Name } |
        ForEach-Object {
            [pscustomobject]@{
                Nombre      = $_.Name
                DNS         = $_.DNSHostName
                SO_AD       = $_.OperatingSystem
                EsDC        = (516, 521 -contains $_.PrimaryGroupID)
                UltimoLogon = $_.LastLogonDate
            }
        }
}

function Get-PGInstanciasSQL {
    param($Hklm)
    $vistos = @{}
    foreach ($base in 'SOFTWARE\Microsoft\Microsoft SQL Server', 'SOFTWARE\WOW6432Node\Microsoft\Microsoft SQL Server') {
        $k = $Hklm.OpenSubKey("$base\Instance Names\SQL")
        if (-not $k) { continue }
        try {
            foreach ($inst in $k.GetValueNames()) {
                $id = $k.GetValue($inst)
                if ($vistos.ContainsKey($id)) { continue }
                $vistos[$id] = $true
                $pl = Get-PGValor $Hklm "$base\$id\Setup" 'PatchLevel'
                if (-not $pl) { continue }
                [pscustomobject]@{
                    Instancia = $inst
                    Id        = $id
                    Edicion   = Get-PGValor $Hklm "$base\$id\Setup" 'Edition'
                    Version   = ConvertTo-PGVersion $pl
                    Deshabilitada = ((Get-PGValor $Hklm "SYSTEM\CurrentControlSet\Services\$(if ($inst -eq 'MSSQLSERVER') { 'MSSQLSERVER' } else { "MSSQL`$$inst" })" 'Start') -eq 4)
                }
            }
        }
        finally { $k.Close() }
    }
}

# .NET level: the highest version among the main framework files.
function Get-PGNivelNet {
    param([string]$Unc, [string]$Carpeta, [string[]]$Archivos)
    $max = $null
    foreach ($a in $Archivos) {
        $v = Get-PGVersionArchivo "$Unc\Microsoft.NET\Framework64\$Carpeta\$a"
        if ($v -and (-not $max -or $v -gt $max)) { $max = $v }
    }
    $max
}

function Get-PGInventarioEquipo {
    param($Servidor, [int]$TimeoutMs = 1500)
    $n = $Servidor.DNS
    $inv = [ordered]@{
        Nombre = $Servidor.Nombre; DNS = $n; EsDC = $Servidor.EsDC; UltimoLogon = $Servidor.UltimoLogon
        Ping = $false; SMB = $false; WinRM = $false
        SO = ''; Build = ''; UBR = 0
        NET4 = ''; NivelNET4 = $null; NET35 = $false; NivelNET35 = $null
        IIS = $false; ASPNET = $false; HyperV = $false; SQL = @()
        ADFS = $false; Veeam = $false; SharePoint = $false; Exchange = $false; ExchangeVersion = $null
        RRAS = $false; DNSServer = $false; ISCSI = $false; OpenSSH = $false
        Cluster = $false; ClusterNombre = ''
        ReinicioPendiente = $false; UltimoArranque = $null; Error = ''
    }
    $inv.Ping  = [bool](Test-Connection -ComputerName $n -Count 1 -Quiet -ErrorAction SilentlyContinue)
    $inv.SMB   = Test-PGPuerto $n 445 $TimeoutMs
    $inv.WinRM = Test-PGPuerto $n 5985 $TimeoutMs
    if (-not $inv.SMB) {
        $inv.Error = 'No SMB access (port 445)'
        return [pscustomobject]$inv
    }

    $hklm = $null
    try {
        $hklm = [Microsoft.Win32.RegistryKey]::OpenRemoteBaseKey('LocalMachine', $n)
        # Server typed as an IP (servers.txt / standalone mode): read its real host name so the plan, the reports and the jobs use it.
        # DNS stays the IP, which is what is used to connect.
        if ($n -match '^\d{1,3}(\.\d{1,3}){3}$') {
            $hn = [string](Get-PGValor $hklm 'SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' 'ComputerName')
            if ($hn -match '^[A-Za-z0-9][A-Za-z0-9_-]{0,62}$') { $inv.Nombre = $hn.ToUpper() }
        }
        $cv  = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        $ndp = 'SOFTWARE\Microsoft\NET Framework Setup\NDP'
        $iis = 'SOFTWARE\Microsoft\InetStp\Components'

        $inv.SO     = Get-PGValor $hklm $cv 'ProductName'
        $inv.Build  = [string](Get-PGValor $hklm $cv 'CurrentBuild')
        $inv.UBR    = [int](Get-PGValor $hklm $cv 'UBR')
        $inv.NET4   = ConvertTo-PGEtiquetaNet (Get-PGValor $hklm "$ndp\v4\Full" 'Release')
        $inv.NET35  = ((Get-PGValor $hklm "$ndp\v3.5" 'Install') -eq 1)
        $inv.IIS    = Test-PGClave $hklm 'SYSTEM\CurrentControlSet\Services\W3SVC'
        $inv.ASPNET = ((Get-PGValor $hklm $iis 'ASPNET') -eq 1) -or ((Get-PGValor $hklm $iis 'ASPNET45') -eq 1)
        $inv.HyperV = Test-PGClave $hklm 'SYSTEM\CurrentControlSet\Services\vmms'
        $inv.ReinicioPendiente =
            (Test-PGClave $hklm 'SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
            (Test-PGClave $hklm 'SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
        $inv.SQL = @(Get-PGInstanciasSQL $hklm)
        # A domain controller typed by hand (servers.txt, or a name in option T) is recognized too.
        if ((Get-PGValor $hklm 'SYSTEM\CurrentControlSet\Control\ProductOptions' 'ProductType') -eq 'LanmanNT') { $inv.EsDC = $true }

        # Roles: detected by an installed, non-disabled service, or by the setup registry key.
        $inv.ADFS    = Test-PGServicio $hklm 'adfssrv'
        $inv.Veeam   = Test-PGServicio $hklm 'VeeamBackupSvc'
        $inv.RRAS    = Test-PGServicio $hklm 'RemoteAccess'
        $inv.DNSServer = Test-PGServicio $hklm 'DNS'
        $inv.OpenSSH = Test-PGServicio $hklm 'sshd'
        $inv.ISCSI   = (Test-PGServicio $hklm 'WinTarget') -or ((Get-PGInicioServicio $hklm 'MSiSCSI') -eq 2)
        $inv.SharePoint = Test-PGServicio $hklm 'SPTimerV4'
        # Failover cluster node (Hyper-V, SQL FCI / Always On, file server...): the service is only enabled on nodes that belong to a cluster.
        $inv.Cluster = Test-PGServicio $hklm 'ClusSvc'
        if ($inv.Cluster) { $inv.ClusterNombre = [string](Get-PGValor $hklm 'Cluster' 'ClusterName') }
        $exk = 'SOFTWARE\Microsoft\ExchangeServer\v15\Setup'
        if (Test-PGClave $hklm $exk) {
            $inv.Exchange = $true
            $v = @('MsiProductMajor', 'MsiProductMinor', 'MsiBuildMajor', 'MsiBuildMinor') | ForEach-Object { Get-PGValor $hklm $exk $_ }
            if (@($v | Where-Object { $null -ne $_ }).Count -eq 4) { $inv.ExchangeVersion = ConvertTo-PGVersion ($v -join '.') }
        }

        $win = Get-PGValor $hklm $cv 'SystemRoot'
        if (-not $win) { $win = 'C:\Windows' }
        $unc = '\\{0}\{1}${2}' -f $n, $win.Substring(0, 1), $win.Substring(2)
        if ($inv.NET4) {
            $inv.NivelNET4 = Get-PGNivelNet $unc 'v4.0.30319' 'System.Web.dll', 'System.dll', 'mscorlib.dll', 'clr.dll'
        }
        if ($inv.NET35) {
            $inv.NivelNET35 = Get-PGNivelNet $unc 'v2.0.50727' 'System.Web.dll', 'System.dll', 'mscorlib.dll', 'mscorwks.dll'
        }
    }
    catch { $inv.Error = $_.Exception.Message.Trim() }
    finally { if ($hklm) { $hklm.Close() } }

    try {
        $os = Get-WmiObject Win32_OperatingSystem -ComputerName $n -ErrorAction Stop
        $inv.UltimoArranque = $os.ConvertToDateTime($os.LastBootUpTime)
    }
    catch { }

    [pscustomobject]$inv
}

function Get-PGInventario {
    param($Servidores, [int]$Hilos = 10, [int]$TimeoutMs = 1500)
    $lista = @($Servidores)
    if (-not $lista.Count) { return }

    $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $iss.ImportPSModule(@($script:RutaModulo))
    $pool = [runspacefactory]::CreateRunspacePool(1, $Hilos, $iss, $Host)
    $pool.Open()

    $tareas = foreach ($s in $lista) {
        $ps = [powershell]::Create().AddCommand('Get-PGInventarioEquipo').AddParameter('Servidor', $s).AddParameter('TimeoutMs', $TimeoutMs)
        $ps.RunspacePool = $pool
        [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); Nombre = $s.Nombre }
    }

    $ini = Get-Date
    while ($true) {
        $listos = @($tareas | Where-Object { $_.Handle.IsCompleted }).Count
        Write-PGAvance ('   Inventory {0} {1} of {2} servers  {3}' -f (Get-PGBarraDescarga (100 * $listos / $lista.Count)), $listos, $lista.Count, (Format-PGReloj ((Get-Date) - $ini)))
        if ($listos -ge $lista.Count) { break }
        if (Test-PGParar) { Write-PGAvance -Fin; foreach ($t in $tareas) { try { [void]$t.PS.BeginStop($null, $null) } catch { } }; throw 'You stopped the inventory: nothing was saved' }
        Start-Sleep -Milliseconds 500
    }
    Write-PGAvance -Fin
    foreach ($t in $tareas) {
        try { $t.PS.EndInvoke($t.Handle) }
        catch {
            Write-PGLog "$($t.Nombre): $($_.Exception.Message)" 'ERROR'
            [pscustomobject]@{ Nombre = $t.Nombre; Build = ''; SQL = @(); Error = $_.Exception.Message }
        }
        finally { $t.PS.Dispose() }
    }
    $pool.Close()
    $pool.Dispose()
}

#endregion

#region Phase 2: vulnerability sources --------------------------------------

# Download settings (config.json -> Descarga). All optional.
function Get-PGDescargaConfig {
    param($Config)
    $d = @{ CacheHoras = 24; SinDatosSeg = 60; TotalMin = 15; Reintentos = 2 }
    if ($Config -and $Config.PSObject.Properties['Descarga'] -and $Config.Descarga) {
        foreach ($k in @($d.Keys)) {
            $p = $Config.Descarga.PSObject.Properties[$k]
            if ($p -and $null -ne $p.Value) { $d[$k] = [double]$p.Value }
        }
    }
    [pscustomobject]$d
}

# A complete JSON starts with { and ends with }. Used for the cache and to detect truncated downloads.
function Test-PGArchivoJson {
    param([string]$Ruta)
    if (-not (Test-Path -LiteralPath $Ruta)) { return $false }
    $fi = Get-Item -LiteralPath $Ruta
    if ($fi.Length -lt 1024) { return $false }
    $largo = [int][math]::Min(64, $fi.Length)
    $buf = New-Object byte[] $largo
    $fs = [IO.File]::OpenRead($fi.FullName)
    try {
        $n = $fs.Read($buf, 0, $largo)
        $ini = [Text.Encoding]::UTF8.GetString($buf, 0, $n).TrimStart([char]0xFEFF).TrimStart()
        [void]$fs.Seek(-$largo, [IO.SeekOrigin]::End)
        $n = $fs.Read($buf, 0, $largo)
        $fin = [Text.Encoding]::UTF8.GetString($buf, 0, $n).TrimEnd()
    }
    finally { $fs.Dispose() }
    $ini.StartsWith('{') -and $fin.EndsWith('}')
}

# Progress line redrawn on the same row (console) or printed every 3 s (redirected output).
function Write-PGAvance {
    param([string]$Texto, [switch]$Fin, [switch]$Forzar)
    if ($global:PGSink) {
        # Twice per second is enough for the window.
        if ($Fin) { Send-PGEvento 'avance' @{ Fin = $true; Texto = ''; Pct = $null }; $script:PGAvanceUltimo = $null; return }
        if ($script:PGAvanceUltimo -and ((Get-Date) - $script:PGAvanceUltimo).TotalMilliseconds -lt 450) { return }
        $script:PGAvanceUltimo = Get-Date
        $pct = if ($Texto -match '\[[#-]+\s*(\d{1,3})%\]') { [int]$Matches[1] } else { $null }
        Send-PGEvento 'avance' @{ Fin = $false; Pct = $pct; Texto = (($Texto -replace '\[[#-]+\s*\d{1,3}%\]' -replace '\s\[[|/\\-]\]' -replace '\s*Q = stop waiting\s*\|?' -replace '\s{2,}', '  ').Trim()) }
        return
    }
    $consola = $false
    try { $consola = -not [Console]::IsOutputRedirected } catch { }
    if ($consola) {
        $ancho = 100
        try { $ancho = [Math]::Max(40, [Console]::WindowWidth - 1) } catch { }
        if ($Fin) { if ($script:PGAvanceActivo) { Write-Host ("`r" + (' ' * $ancho) + "`r") -NoNewline; $script:PGAvanceActivo = $false }; return }
        if ($Texto.Length -gt $ancho) { $Texto = $Texto.Substring(0, $ancho - 1) + '~' }
        Write-Host ("`r" + $Texto.PadRight($ancho)) -NoNewline -ForegroundColor DarkGray
        $script:PGAvanceActivo = $true
    }
    else {
        if ($Fin) { return }
        if ($Forzar -or -not $script:PGAvanceUltimo -or ((Get-Date) - $script:PGAvanceUltimo).TotalSeconds -ge 3) {
            $script:PGAvanceUltimo = Get-Date
            Write-Host $Texto -ForegroundColor DarkGray
        }
    }
}

function Format-PGReloj {
    param([timespan]$T)
    '{0:00}:{1:00}' -f [int][math]::Floor($T.TotalMinutes), $T.Seconds
}

# Copies a large file (e.g. an .msu over SMB) showing MB, bar, time and speed.
# With -Reusar it is safe to run again after an interruption: it copies to <name>.part and renames it only when complete,
# skips the copy if the final file is already there (same size and date) and resumes a half-copied .part (rewinds 8 MB to be safe).
function Copy-PGConAvance {
    param([string]$Origen, [string]$Destino, [string]$Etiqueta = '', [switch]$Reusar)
    $itemO = Get-Item -LiteralPath $Origen
    $total = $itemO.Length
    $inicio = Get-Date
    $ult = Get-Date '2000-01-01'
    $final = $Destino
    $desde = 0L
    if ($Reusar) {
        if (Test-Path -LiteralPath $final) {
            $d = Get-Item -LiteralPath $final
            if ($d.Length -eq $total -and [math]::Abs(($d.LastWriteTimeUtc - $itemO.LastWriteTimeUtc).TotalSeconds) -le 2) {
                return [pscustomobject]@{ MB = [math]::Round($total / 1MB, 1); Seg = 0; Omitido = $true; DesdeMB = 0 }
            }
            Remove-Item -LiteralPath $final -Force
        }
        $Destino = $final + '.part'
        if (Test-Path -LiteralPath $Destino) {
            $l = (Get-Item -LiteralPath $Destino).Length
            if ($l -gt 16MB -and $l -lt $total) { $desde = [long]([math]::Floor(($l - 8MB) / 1MB) * 1MB) }
        }
    }
    $ent = $null; $sal = $null
    try {
        $ent = [IO.File]::OpenRead($Origen)
        if ($desde -gt 0) {
            $sal = [IO.File]::Open($Destino, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
            $sal.SetLength($desde)
            [void]$sal.Seek($desde, [IO.SeekOrigin]::Begin)
            [void]$ent.Seek($desde, [IO.SeekOrigin]::Begin)
        }
        else { $sal = [IO.File]::Create($Destino) }
        $buf = New-Object byte[] (1MB)
        $hecho = $desde
        while (($n = $ent.Read($buf, 0, $buf.Length)) -gt 0) {
            $sal.Write($buf, 0, $n)
            $hecho += $n
            if (Test-PGParar) { throw 'you stopped the copy (it continues from here next time)' }
            if (((Get-Date) - $ult).TotalSeconds -ge 1) {
                $ult = Get-Date
                if ($global:PGSink -and $Etiqueta) { Send-PGEvento 'servidor' @{ Servidor = $Etiqueta; Estado = 'COPYING'; Pct = [int](100 * $hecho / [math]::Max(1, $total)); Mensaje = ('Copying {0}, {1:N0} of {2:N0} MB' -f (Split-Path $Origen -Leaf), ($hecho / 1MB), ($total / 1MB)); Inicio = $inicio } }
                $seg = [math]::Max(1, ((Get-Date) - $inicio).TotalSeconds)
                Write-PGAvance ('   {0} copying {1} {2} {3:N0} of {4:N0} MB  {5}  {6:N1} MB/s' -f $Etiqueta, (Split-Path $Origen -Leaf | ForEach-Object { if ($_.Length -gt 28) { $_.Substring(0, 25) + '...' } else { $_ } }), (Get-PGBarraDescarga (100 * $hecho / [math]::Max(1, $total))), ($hecho / 1MB), ($total / 1MB), (Format-PGReloj ((Get-Date) - $inicio)), ((($hecho - $desde) / 1MB) / $seg))
            }
        }
    }
    finally {
        if ($sal) { $sal.Dispose() }
        if ($ent) { $ent.Dispose() }
        Write-PGAvance -Fin
    }
    if ((Get-Item -LiteralPath $Destino).Length -ne $total) { throw "The copy of $(Split-Path $Origen -Leaf) is incomplete" }
    if ($Reusar) {
        Move-Item -LiteralPath $Destino -Destination $final -Force
        [IO.File]::SetLastWriteTimeUtc($final, $itemO.LastWriteTimeUtc)
    }
    [pscustomobject]@{ MB = [math]::Round($total / 1MB, 1); Seg = [math]::Round(((Get-Date) - $inicio).TotalSeconds, 0); Omitido = $false; DesdeMB = [math]::Round($desde / 1MB, 0) }
}

# Waits for an async task showing a line with a clock; returns $false when the limit is reached.
function Wait-PGTarea {
    param($Tarea, [int]$Ms, [string]$Texto)
    $ini = Get-Date; $tick = 0
    while (-not $Tarea.Wait(250)) {
        $trans = ((Get-Date) - $ini).TotalMilliseconds
        if ($trans -ge $Ms) { Write-PGAvance -Fin; return $false }
        if ($trans -ge 1500) { $tick++; Write-PGAvance ('   {0} [{1}] {2}  (max wait {3} s)' -f $Texto, '|/-\'[$tick % 4], (Format-PGReloj ((Get-Date) - $ini)), [int]($Ms / 1000)) }
    }
    Write-PGAvance -Fin
    $true
}

function Get-PGBarraDescarga {
    param($Pct, [int]$Largo = 20)
    $n = [math]::Min([math]::Max([int]$Pct, 0), 100)
    $llenos = [int][math]::Floor($Largo * $n / 100)
    '[' + ('#' * $llenos) + ('-' * ($Largo - $llenos)) + ('{0,4}%' -f $n) + ']'
}

function Invoke-PGDescarga {
    param([string]$Url, [string]$Destino, [hashtable]$Encabezados = @{}, $Config, [string]$Etiqueta = '',
          [switch]$Binario, [int]$TotalMin = 0, [int]$SinDatosSeg = 0, [string]$DigestBase64 = '', [string]$Algoritmo = 'SHA1', [string]$Prefijo = '')
    $dc = Get-PGDescargaConfig $Config
    if ($TotalMin -gt 0) { $dc.TotalMin = $TotalMin }
    if ($SinDatosSeg -gt 0) { $dc.SinDatosSeg = $SinDatosSeg }
    $espera = [int]($dc.SinDatosSeg * 1000)
    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
    if ($Config -and $Config.Proxy) {
        $px = New-Object System.Net.WebProxy([string]$Config.Proxy)
        $px.UseDefaultCredentials = $true
        $handler.Proxy = $px; $handler.UseProxy = $true
    }
    else {
        $px = [System.Net.WebRequest]::GetSystemWebProxy()
        $px.Credentials = [System.Net.CredentialCache]::DefaultCredentials
        $handler.Proxy = $px
    }
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromMinutes([math]::Max(1, $dc.TotalMin))
    $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $Url)
    foreach ($k in $Encabezados.Keys) { [void]$req.Headers.TryAddWithoutValidation($k, [string]$Encabezados[$k]) }
    [void]$req.Headers.TryAddWithoutValidation('User-Agent', 'PatchGuard/1.0')
    $tmp = "$Destino.tmp"
    $inicio = Get-Date
    $fs = $null
    $linea = $false
    try {
        $t = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
        if (-not (Wait-PGTarea $t $espera "${Prefijo}${Etiqueta}: waiting for the server to respond")) { throw "No response from the server in $($dc.SinDatosSeg) s" }
        $resp = $t.Result
        if (-not $resp.IsSuccessStatusCode) { throw "HTTP $([int]$resp.StatusCode) $($resp.ReasonPhrase)" }
        $ts = $resp.Content.ReadAsStreamAsync()
        if (-not (Wait-PGTarea $ts $espera "${Prefijo}${Etiqueta}: opening the download")) { throw "No data in $($dc.SinDatosSeg) s" }
        $stream = $ts.Result
        $totalEsperado = 0L
        try { if ($resp.Content.Headers.ContentLength) { $totalEsperado = [long]$resp.Content.Headers.ContentLength } } catch { }
        $fs = [IO.File]::Create($tmp)
        $buf = New-Object byte[] 81920
        $total = 0L
        $ultimo = Get-Date
        $consola = $false
        try { $consola = -not [Console]::IsOutputRedirected } catch { }
        while ($true) {
            $r = $stream.ReadAsync($buf, 0, $buf.Length)
            if (-not (Wait-PGTarea $r $espera ('{0}{1}: no new data ({2:N0} MB received)' -f $Prefijo, $Etiqueta, ($total / 1MB)))) { throw ('No data for {0} s (received {1:N1} MB)' -f $dc.SinDatosSeg, ($total / 1MB)) }
            $n = $r.Result
            if ($n -le 0) { break }
            if (Test-PGParar) { throw 'You stopped the download' }
            $fs.Write($buf, 0, $n)
            $total += $n
            if (((Get-Date) - $inicio).TotalMinutes -gt $dc.TotalMin) { throw ('{0} min passed without finishing (received {1:N1} MB)' -f $dc.TotalMin, ($total / 1MB)) }
            if (((Get-Date) - $ultimo).TotalSeconds -ge $(if ($global:PGSink) { 1 } else { 3 })) {
                $ultimo = Get-Date
                $seg = [math]::Max(1, ((Get-Date) - $inicio).TotalSeconds)
                $vel = ('{0:N1} MB/s' -f (($total / 1MB) / $seg))
                if ($global:PGSink) { Send-PGEvento 'descarga' @{ Etiqueta = $Etiqueta; MB = ($total / 1MB); TotalMB = ($totalEsperado / 1MB); Pct = $(if ($totalEsperado -gt 0) { [int](100 * $total / $totalEsperado) }); Seg = $seg; Velocidad = $vel } }
                $txt = if ($totalEsperado -gt 0) { ('   {0}{1} {2} {3:N0} of {4:N0} MB  {5:00}:{6:00}  {7}' -f $Prefijo, $Etiqueta, (Get-PGBarraDescarga (100 * $total / $totalEsperado)), ($total / 1MB), ($totalEsperado / 1MB), [int][math]::Floor($seg / 60), [int]($seg % 60), $vel) }
                       else { ('   {0}{1}: {2:N1} MB received  {3:00}:{4:00}  {5}' -f $Prefijo, $Etiqueta, ($total / 1MB), [int][math]::Floor($seg / 60), [int]($seg % 60), $vel) }
                if ($global:PGSink) { Write-PGAvance $txt }
                elseif ($consola) { Write-Host ("`r" + $txt.PadRight(100)) -NoNewline -ForegroundColor DarkGray; $linea = $true }
                else { Write-Host $txt -ForegroundColor DarkGray }
            }
        }
        $fs.Dispose(); $fs = $null
        if ($Binario) {
            if ($totalEsperado -gt 0 -and (Get-Item -LiteralPath $tmp).Length -ne $totalEsperado) { throw 'The download is incomplete (size differs from the announced one)' }
            if ($DigestBase64) {
                $alg = if ($Algoritmo -match '(?i)sha-?256') { 'SHA256' } elseif ($Algoritmo -match '(?i)sha-?1') { 'SHA1' } else { '' }
                if ($alg) {
                    $h = (Get-FileHash -LiteralPath $tmp -Algorithm $alg).Hash
                    $esperado = ([BitConverter]::ToString([Convert]::FromBase64String($DigestBase64)) -replace '-', '')
                    if ($h -ne $esperado) { throw "The $alg hash does not match (damaged or altered file); discarded" }
                }
            }
        }
        elseif (-not (Test-PGArchivoJson $tmp)) { throw 'The download is incomplete or is not JSON' }
        Move-Item $tmp $Destino -Force
        [pscustomobject]@{ MB = [math]::Round($total / 1MB, 1); Seg = [math]::Round(((Get-Date) - $inicio).TotalSeconds, 0) }
    }
    finally {
        if ($linea) { Write-Host ("`r" + (' ' * 100) + "`r") -NoNewline }
        if ($fs) { $fs.Dispose() }
        $client.Dispose()
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Format-PGEdad {
    param([timespan]$Edad)
    if ($Edad.TotalHours -lt 1) { return ('{0:N0} min' -f $Edad.TotalMinutes) }
    if ($Edad.TotalHours -lt 48) { return ('{0:N0} h' -f $Edad.TotalHours) }
    '{0:N0} days' -f $Edad.TotalDays
}

# Downloads a file only when needed. Returns: Descargado | Conservado | Local | Falta
#  - If it already exists and is complete it is not downloaded again (unless -Forzar).
#  - Files marked -Refrescar (current month, previous month and KEV) are downloaded again after CacheHoras.
#  - If the download fails and a complete local copy exists, that copy is used.
function Sync-PGArchivo {
    param([string]$Etiqueta, [string]$Url, [string]$Ruta, [hashtable]$Encabezados = @{}, $Config, [switch]$Refrescar, [switch]$Forzar)
    if (Test-PGParar) { throw 'You stopped the download' }
    $dc = Get-PGDescargaConfig $Config
    $existe = Test-PGArchivoJson $Ruta
    if ($existe -and -not $Forzar) {
        $edad = (Get-Date) - (Get-Item -LiteralPath $Ruta).LastWriteTime
        if (-not $Refrescar -or $edad.TotalHours -lt $dc.CacheHoras) {
            Write-PGLog "$Etiqueta already downloaded ($(Format-PGEdad $edad) ago); not downloaded again"
            return 'Conservado'
        }
    }
    $msg = ''
    for ($i = 0; $i -le [int]$dc.Reintentos; $i++) {
        try {
            $r = Invoke-PGDescarga -Url $Url -Destino $Ruta -Encabezados $Encabezados -Config $Config -Etiqueta $Etiqueta
            Write-PGLog ("$Etiqueta downloaded ({0} MB, {1} s)" -f $r.MB, $r.Seg)
            return 'Descargado'
        }
        catch {
            $msg = $_.Exception.GetBaseException().Message
            if ($msg -match '^HTTP 4\d\d' -or (Test-PGParar)) { break }
            if ($i -lt [int]$dc.Reintentos) {
                Write-PGLog "$Etiqueta failed ($msg). Retry $($i + 1) of $([int]$dc.Reintentos)" 'WARN'
                Start-Sleep -Seconds (3 * ($i + 1))
            }
        }
    }
    if ($existe) {
        $edad = (Get-Date) - (Get-Item -LiteralPath $Ruta).LastWriteTime
        Write-PGLog "$Etiqueta could not be updated ($msg). Using the local copy from $(Format-PGEdad $edad) ago" 'WARN'
        return 'Local'
    }
    Write-PGLog "$Etiqueta not available: $msg" 'WARN'
    'Falta'
}

function Update-PGFuentes {
    param($Config, [switch]$Forzar)
    $datos = Join-Path $script:Raiz 'Data'
    $corrRuta = Join-Path $datos 'correcciones.xml'

    [void](Sync-PGArchivo -Etiqueta 'CISA KEV catalog' -Url 'https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json' `
        -Ruta (Join-Path $datos 'kev.json') -Config $Config -Refrescar -Forzar:$Forzar)

    $en = [Globalization.CultureInfo]::GetCultureInfo('en-US')
    $meses = [Math]::Max(1, [int]$Config.MesesMSRC)
    for ($m = 0; $m -lt $meses; $m++) {
        $f  = (Get-Date).AddMonths(-$m)
        $id = '{0}-{1}' -f $f.Year, $en.DateTimeFormat.GetAbbreviatedMonthName($f.Month)
        # The two most recent months can receive revisions; the others no longer change.
        [void](Sync-PGArchivo -Etiqueta "Microsoft bulletin $id" -Url "https://api.msrc.microsoft.com/cvrf/v3.0/cvrf/$id" `
            -Ruta (Join-Path $datos "msrc_$id.json") -Encabezados @{ Accept = 'application/json' } -Config $Config -Refrescar:($m -le 1) -Forzar:$Forzar)
    }

    # Fixes are recalculated only if a source (or this module) changed.
    $fuentes = @(Get-ChildItem $datos -Filter 'msrc_*.json' -ErrorAction SilentlyContinue)
    foreach ($x in 'kev.json') { if (Test-Path (Join-Path $datos $x)) { $fuentes += Get-Item (Join-Path $datos $x) } }
    foreach ($x in (Join-Path $script:Raiz 'vigilancia.json'), $script:RutaModulo) { if ($x -and (Test-Path $x)) { $fuentes += Get-Item $x } }
    $vigente = (Test-Path $corrRuta) -and -not $Forzar
    if ($vigente) {
        $t = (Get-Item $corrRuta).LastWriteTime
        $vigente = -not (@($fuentes | Where-Object { $_.LastWriteTime -gt $t }).Count)
    }
    if ($vigente) {
        Write-PGLog 'Fixes are already up to date with the sources; not recalculated'
        return
    }
    Write-PGLog 'Processing the downloaded bulletins...'
    $c = @(Get-PGCorreccionesDesdeArchivos)
    Write-PGLog "Saving $($c.Count) fixes..."
    $c | Export-Clixml $corrRuta
    Write-PGLog "$($c.Count) relevant fixes (Windows Server, .NET Framework, SQL Server and the watch list)"
}

# Rows (CVE, product, KB, fixed build) of ONE CVRF bulletin. The inner loop calls no functions or regex per row.
function Get-PGCorreccionesMes {
    param([string]$Ruta, [hashtable]$VigSet)
    $doc = ConvertFrom-PGJson $Ruta
    $mes = Get-PGCampo $doc 'DocumentTracking', 'Identification', 'ID', 'Value'
    $relevante = '^Windows Server|\.NET Framework|SQL Server'

    $nombre = @{}
    $relSet = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($p in @(Get-PGCampo $doc 'ProductTree', 'FullProductName')) {
        $id = [string]$p['ProductID']; $n = [string]$p['Value']
        $nombre[$id] = $n
        if ($n -match $relevante) { [void]$relSet.Add($id) }
    }

    $versiones = @{}
    $vistos = @{}
    $filas = New-Object System.Collections.Generic.List[object]
    foreach ($v in @(Get-PGCampo $doc 'Vulnerability')) {
        $cve = [string](Get-PGCampo $v 'CVE')
        $vigilado = $VigSet.ContainsKey($cve)
        $meta = $null

        foreach ($r in @(Get-PGCampo $v 'Remediations')) {
            if ($r -isnot [Collections.IDictionary]) { continue }
            if (-not $r.ContainsKey('Type') -or $r['Type'] -ne 2) { continue }
            if (-not $r.ContainsKey('FixedBuild') -or -not $r.ContainsKey('ProductID')) { continue }
            $fb = [string]$r['FixedBuild']
            if (-not $versiones.ContainsKey($fb)) { $versiones[$fb] = ConvertTo-PGVersion $fb }
            $build = $versiones[$fb]
            if (-not $build) { continue }
            $kb = $null

            # Only the relevant products of this fix (intersection in one .NET operation).
            # For a CVE on the watch list all products count.
            if ($vigilado) { $candidatos = @($r['ProductID'] | ForEach-Object { [string]$_ }) }
            else {
                $candidatos = [System.Collections.Generic.HashSet[string]]::new([string[]]@($r['ProductID']))
                $candidatos.IntersectWith($relSet)
                if ($candidatos.Count -eq 0) { continue }
            }

            foreach ($id in $candidatos) {
                $prod = $nombre[$id]
                if (-not $prod) { continue }

                if ($null -eq $kb) {
                    $kb = [string](Get-PGCampo $r 'Description', 'Value')
                    if ($kb -match '^\d+$') { $kb = "KB$kb" }
                }
                $llave = "$cve|$prod|$kb|$build"
                if ($vistos.ContainsKey($llave)) { continue }
                $vistos[$llave] = $true

                if ($null -eq $meta) {
                    $cvss = 0.0
                    foreach ($s in @(Get-PGCampo $v 'CVSSScoreSets')) {
                        $bs = [double](Get-PGCampo $s 'BaseScore')
                        if ($bs -gt $cvss) { $cvss = $bs }
                    }
                    $expl = $false
                    foreach ($t in @(Get-PGCampo $v 'Threats')) {
                        if ((Get-PGCampo $t 'Type') -eq 1 -and (Get-PGCampo $t 'Description', 'Value') -match 'Exploited:Yes') { $expl = $true }
                    }
                    $meta = @{ Titulo = [string](Get-PGCampo $v 'Title', 'Value'); CVSS = $cvss; Explotada = $expl }
                }
                $filas.Add([pscustomobject]@{
                    Mes = $mes; CVE = $cve; Titulo = $meta.Titulo; CVSS = $meta.CVSS
                    Explotada = $meta.Explotada; KEV = $false
                    Producto = $prod; KB = $kb; Build = $build
                })
            }
        }
    }
    $filas.ToArray()
}

# Merges the bulletins. Each month is processed only once: the result is saved in Data\cache_msrc_*.xml
# and is recalculated only if that bulletin, vigilancia.json or this module changes.
function Get-PGCorreccionesDesdeArchivos {
    $datos = Join-Path $script:Raiz 'Data'

    $kev = @{}
    $rutaKev = Join-Path $datos 'kev.json'
    if (Test-Path $rutaKev) {
        foreach ($v in @(Get-PGCampo (ConvertFrom-PGJson $rutaKev) 'vulnerabilities')) {
            $kev[[string]$v['cveID']] = $true
        }
        Write-PGLog "KEV catalog read: $($kev.Count) exploited CVEs"
    }

    $vigSet = @{}
    foreach ($w in @(Get-PGListaVigilancia)) { $vigSet[[string]$w.CVE] = $true }
    $baseSello = ''
    foreach ($x in (Join-Path $script:Raiz 'vigilancia.json'), $script:RutaModulo) {
        if ($x -and (Test-Path $x)) { $baseSello += '|' + (Get-Item $x).LastWriteTime.Ticks }
    }

    $archivos = @(Get-ChildItem $datos -Filter 'msrc_*.json' | Sort-Object Name)
    $vistos = @{}
    $n = 0
    foreach ($archivo in $archivos) {
        $n++
        $id = $archivo.BaseName -replace '^msrc_'
        $cache = Join-Path $datos ("cache_" + $archivo.BaseName + '.xml')
        $sello = "$($archivo.LastWriteTime.Ticks)|$($archivo.Length)$baseSello"
        $filas = $null
        if (Test-Path $cache) {
            try { $c = Import-Clixml $cache; if ($c.Sello -eq $sello) { $filas = @($c.Filas) } } catch { $filas = $null }
        }
        if ($null -ne $filas) {
            Write-PGLog ("Bulletin {0} ({1} of {2}): saved result, {3} fixes" -f $id, $n, $archivos.Count, $filas.Count)
        }
        else {
            Write-PGLog ("Processing bulletin {0} ({1} of {2}, {3:N1} MB). This can take a while..." -f $id, $n, $archivos.Count, ($archivo.Length / 1MB))
            $t0 = Get-Date
            $filas = @(Get-PGCorreccionesMes -Ruta $archivo.FullName -VigSet $vigSet)
            [pscustomobject]@{ Sello = $sello; Filas = $filas } | Export-Clixml $cache
            Write-PGLog ("Bulletin {0}: {1} fixes ({2:N0} s)" -f $id, $filas.Count, ((Get-Date) - $t0).TotalSeconds)
        }
        foreach ($f in $filas) {
            $llave = "$($f.CVE)|$($f.Producto)|$($f.KB)|$($f.Build)"
            if ($vistos.ContainsKey($llave)) { continue }
            $vistos[$llave] = $true
            $f.KEV = $kev.ContainsKey($f.CVE)
            $f
        }
    }
}

function Get-PGLineaBase {
    $ruta = Join-Path $script:Raiz 'baseline.json'
    if (Test-Path $ruta) { Get-Content $ruta -Raw -Encoding UTF8 | ConvertFrom-Json }
}

# End of support of each Windows Server and SQL Server version (soporte.json). Without the file there are no notices.
function Get-PGSoporte {
    $ruta = Join-Path $script:Raiz 'soporte.json'
    if (Test-Path $ruta) { Get-Content $ruta -Raw -Encoding UTF8 | ConvertFrom-Json }
}

# Month (first day) of the last Patch Tuesday that should already be published. One day of margin.
function Get-PGMesEsperado {
    param([datetime]$Hoy = (Get-Date))
    $m = New-Object datetime $Hoy.Year, $Hoy.Month, 1
    $martes = $m.AddDays((([int][DayOfWeek]::Tuesday - [int]$m.DayOfWeek + 7) % 7) + 7)
    if ($Hoy -ge $martes.AddDays(1)) { $m } else { $m.AddMonths(-1) }
}

# Month of the newest data available: the last MSRC bulletin processed or the local baseline. $null if there is no way to know.
function Get-PGMesDatos {
    param($Correcciones, $Base)
    $en = [Globalization.CultureInfo]::GetCultureInfo('en-US')
    $max = $null; $d = [datetime]::MinValue
    foreach ($x in @($Correcciones | ForEach-Object { [string]$_.Mes } | Select-Object -Unique)) {
        if ([datetime]::TryParseExact($x, 'yyyy-MMM', $en, 'None', [ref]$d) -and (-not $max -or $d -gt $max)) { $max = $d }
    }
    if ($Base -and $Base.Fecha -and [datetime]::TryParseExact([string]$Base.Fecha, 'yyyy-MM-dd', $en, 'None', [ref]$d)) {
        $d = New-Object datetime $d.Year, $d.Month, 1
        if (-not $max -or $d -gt $max) { $max = $d }
    }
    $max
}

#endregion

#region Evaluation ---------------------------------------------------------------

function New-PGResultado {
    param(
        $Equipo, [string]$Componente, $Instalado, $Filas,
        $MinBase, [string]$KBBase, [bool]$Expuesto
    )
    $Filas = @($Filas)
    $r = [ordered]@{
        Servidor = $Equipo.Nombre; Componente = $Componente
        Instalado = if ($Instalado) { [string]$Instalado } else { '' }
        Objetivo = ''; KB = ''; CVEsPendientes = 0; Explotada = $false; KEV = $false; CVSS = 0.0
        Expuesto = $Expuesto; EsDC = $Equipo.EsDC; ReinicioPendiente = $Equipo.ReinicioPendiente
        Fuente = ''; Estado = ''; Puntaje = 0; Prioridad = '-'; Detalle = ''; CVEsExplotados = ''
    }

    $objetivo = $null
    if ($Filas.Count) {
        $objetivo = ($Filas | ForEach-Object { $_.Build } | Sort-Object -Descending | Select-Object -First 1)
        $r.KB = (@($Filas | Where-Object { $_.Build -eq $objetivo } | ForEach-Object { $_.KB }) | Sort-Object -Unique) -join ', '
        $r.Fuente = 'MSRC'
    }
    # The local baseline wins if it asks for a higher build (old bulletin or incomplete download).
    if ($MinBase -and (-not $objetivo -or $MinBase -gt $objetivo)) {
        $objetivo = $MinBase
        $r.KB = $KBBase
        $r.Fuente = 'Local baseline'
    }
    if (-not $objetivo) {
        $r.Fuente = 'No data'
        $r.Estado = 'REVIEW'
    }
    else {
        $r.Objetivo = [string]$objetivo
        if ($Instalado) {
            $pend = @($Filas | Where-Object { $Instalado -lt $_.Build })
            $r.CVEsPendientes = @($pend | ForEach-Object { $_.CVE } | Sort-Object -Unique).Count
            $r.Explotada = [bool](@($pend | Where-Object { $_.Explotada }).Count)
            $r.KEV       = [bool](@($pend | Where-Object { $_.KEV }).Count)
            $r.CVEsExplotados = @($pend | Where-Object { $_.KEV -or $_.Explotada } | ForEach-Object { $_.CVE } | Sort-Object -Unique) -join '; '
            if ($pend.Count) { $r.CVSS = ($pend | Measure-Object CVSS -Maximum).Maximum }
            $r.Estado = if ($Instalado -lt $objetivo) { 'OUTDATED' } else { 'OK' }
        }
    }
    if (-not $Instalado -and -not $r.Estado) { $r.Estado = 'REVIEW' }

    if ($r.Estado -eq 'OUTDATED') {
        $p = 10
        if ($r.KEV -or $r.Explotada) { $p += 50 }
        if ($Expuesto) { $p += 25 }
        $p += [int]($r.CVSS * 2)
        if ($Equipo.EsDC) { $p += 10 }
        $r.Puntaje = $p
        $r.Prioridad = if ($p -ge 75) { 'Critical' } elseif ($p -ge 50) { 'High' } else { 'Medium' }
    }
    [pscustomobject]$r
}

# Evaluation plus two notices: products at (or near) their end of support, and data that is too old to say "OK".
function Get-PGEvaluacion {
    param($Inventario, $Correcciones, $Config, [datetime]$Hoy = (Get-Date))
    $sop = Get-PGSoporte
    $esu = @($Config.ESU | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $builds = @{}; foreach ($e in @($Inventario)) { $builds[[string]$e.Nombre] = [string]$e.Build }
    $datos = Get-PGMesDatos $Correcciones (Get-PGLineaBase)
    $viejo = $datos -and $datos -lt (Get-PGMesEsperado $Hoy)
    if ($viejo) { Write-PGLog ('The vulnerability data only reaches {0:yyyy-MM}: a later monthly patch is already published. What looks up to date is marked REVIEW. Update the sources (MSRC) or baseline.json' -f $datos) 'WARN' }
    $avisados = @{}
    foreach ($r in @(Get-PGEvaluacionBase $Inventario $Correcciones $Config)) {
        $nota = @()
        if ($viejo -and $r.Estado -eq 'OK') { $r.Estado = 'REVIEW'; $nota += ('Up to date only against data of {0:yyyy-MM}; there is a newer monthly patch' -f $datos) }
        $clave = ''; $fin = $null
        if ($r.Componente -eq 'Windows') { $clave = $builds[[string]$r.Servidor]; if ($sop) { $fin = $sop.Windows.$clave } }
        elseif ($r.Componente -match '^SQL (\d{4}) ') { $clave = "SQL$($Matches[1])"; if ($sop) { $fin = $sop.SQL.($Matches[1]) } }
        if ($fin -and $r.Estado -ne 'UNSUPPORTED' -and $esu -notcontains $clave) {
            $f = [datetime]::ParseExact([string]$fin, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
            $dias = [int]($f - $Hoy.Date).TotalDays
            if ($dias -lt 0) {
                $nota += "Out of support since ${fin}: new patches need paid Extended Security Updates (ESU). Replace, isolate, or add '$clave' to ESU in config.json"
                # What is still outdated keeps its state so that its last patches get installed.
                if ($r.Estado -ne 'OUTDATED') { $r.Estado = 'UNSUPPORTED'; $r.Prioridad = 'High'; $r.Puntaje = 70 }
            }
            elseif ($dias -le 180) { $nota += "End of support in $dias days ($fin)" }
            if ($nota.Count -and $dias -le 180 -and -not $avisados.ContainsKey($clave)) { $avisados[$clave] = @($fin, $dias, 0) }
            if ($avisados.ContainsKey($clave)) { $avisados[$clave][2]++ }
        }
        if ($nota.Count) { $r.Detalle = (@($r.Detalle) + $nota | Where-Object { $_ }) -join '. ' }
        $r
    }
    foreach ($k in $avisados.Keys) {
        $n = if ($k -like 'SQL*') { 'SQL Server ' + $k.Substring(3) } else { $script:NombreSO[$k] }
        $a = $avisados[$k]
        Write-PGLog ("END OF SUPPORT: $n $(if ($a[1] -lt 0) { "ended on $($a[0])" } else { "ends on $($a[0]) ($($a[1]) days left)" }). Affected: $($a[2])") 'WARN'
    }
}

function Get-PGEvaluacionBase {
    param($Inventario, $Correcciones, $Config)
    $base = Get-PGLineaBase
    $idx = @{}
    foreach ($c in @($Correcciones)) {
        if (-not $idx.ContainsKey($c.Producto)) { $idx[$c.Producto] = New-Object Collections.ArrayList }
        [void]$idx[$c.Producto].Add($c)
    }
    $productos = @($idx.Keys)

    foreach ($e in @($Inventario)) {
        if (-not $e.Build) {
            $r = New-PGResultado $e 'Machine' $null @() $null '' $false
            $r.Fuente = ''; $r.Estado = 'NO ACCESS'; $r.Detalle = $e.Error
            $r; continue
        }

        if ($e.Error) {
            $r = New-PGResultado $e 'Inventory' $null @() $null '' $false
            $r.Fuente = ''; $r.Estado = 'REVIEW'; $r.Detalle = "Incomplete inventory: $($e.Error)"
            $r
        }

        $so = $script:NombreSO[$e.Build]
        if ($e.Build -in '9200', '9600', '7601', '6003') {
            $r = New-PGResultado $e 'Windows' $null @() $null '' $e.IIS
            $r.Instalado = "$($e.Build).$($e.UBR)"; $r.Estado = 'UNSUPPORTED'; $r.Puntaje = 70; $r.Prioridad = 'High'
            $r.KB = 'No patches. Plan a replacement or isolate'
            $r; continue
        }
        if (-not $so) {
            $r = New-PGResultado $e 'Windows' $null @() $null '' $e.IIS
            $r.Instalado = "$($e.Build).$($e.UBR)"; $r.Detalle = "Unrecognized build: $($e.SO)"
            $r; continue
        }

        # Windows (includes IIS, HTTP.sys and the rest of the operating system)
        $instWin = New-Object Version 10, 0, ([int]$e.Build), $e.UBR
        $filas = @()
        foreach ($p in $so, "$so (Server Core installation)") { if ($idx.ContainsKey($p)) { $filas += $idx[$p] } }
        $bw = if ($base) { $base.Windows.($e.Build) }
        $minW = if ($bw) { New-Object Version 10, 0, ([int]$e.Build), ([int]$bw.UBR) }
        New-PGResultado $e 'Windows' $instWin $filas $minW $(if ($bw) { $bw.KB }) $e.IIS

        # .NET Framework 4.x y 3.5 (ASP.NET)
        $patronSO = '\.NET Framework.*\bon ' + [regex]::Escape($so) + '(?!,)'
        $bn = if ($base) { $base.DotNet.($e.Build) }
        foreach ($rama in '4', '3.5') {
            if ($rama -eq '4') {
                if (-not $e.NET4) { continue }
                $nivel = $e.NivelNET4; $etq = $e.NET4; $mayor = 4
                $claveBase = if ($etq -in '4.6.2', '4.7', '4.7.1', '4.7.2') { '4.7' } else { $etq }
            }
            else {
                if (-not $e.NET35) { continue }
                $nivel = $e.NivelNET35; $etq = '3.5'; $mayor = 2; $claveBase = '3.5'
            }
            $filas = @()
            foreach ($p in $productos) {
                if ($p -match $patronSO -and (Test-PGEtiquetaNet $p $etq)) {
                    $filas += @($idx[$p] | Where-Object { $_.Build.Major -eq $mayor })
                }
            }
            $b = if ($bn) { $bn.$claveBase }
            New-PGResultado $e ".NET $etq" $nivel $filas $(if ($b) { ConvertTo-PGVersion $b[0] }) $(if ($b) { $b[1] }) ($e.ASPNET -or $e.IIS)
        }

        # SQL Server, per instance
        foreach ($q in @($e.SQL)) {
            if (-not $q.Version) { continue }
            $mayor = $q.Version.Major
            $anio = $script:AnioSQL[$mayor]
            $umbral = [int]$Config.UmbralCU_SQL.("$mayor")
            if (-not $umbral) { $umbral = 4000 }
            $esCU = $q.Version.Build -ge $umbral
            $filas = @()
            if ($anio) {
                foreach ($p in $productos) {
                    if ($p -match "SQL Server $anio\b") {
                        $filas += @($idx[$p] | Where-Object { $_.Build.Major -eq $mayor -and (($_.Build.Build -ge $umbral) -eq $esCU) })
                    }
                }
            }
            $bs = if ($base) { $base.SQL.("$mayor") }
            $b = if ($bs) { if ($esCU) { $bs.CU } else { $bs.GDR } }
            $r = New-PGResultado $e "SQL $anio $($q.Instancia)" $q.Version $filas $(if ($b) { ConvertTo-PGVersion $b[0] }) $(if ($b) { $b[1] }) $false
            if (-not $anio -or $mayor -le 13) { $r.Estado = 'UNSUPPORTED'; $r.Prioridad = 'Medium' }
            # Its service is disabled: nobody uses it, and the SQL setup can fail because it cannot start it.
            elseif ($r.Estado -eq 'OUTDATED' -and $q.PSObject.Properties['Deshabilitada'] -and $q.Deshabilitada) { $r.Estado = 'REVIEW'; $r.Prioridad = 'Medium'; $r.Detalle = 'The service of this instance is disabled: it is not patched. Enable it to patch it, or uninstall it' }
            $r
        }
    }
}

#endregion

#region CVE watch list ------------------------------------------------------

function Get-PGRoles {
    param($Equipo)
    $r = @()
    if ($Equipo.EsDC) { $r += 'DC' }
    if ($Equipo.IIS) { $r += 'IIS' }
    if ($Equipo.ASPNET) { $r += 'ASP.NET' }
    if (@($Equipo.SQL | Where-Object { $_ }).Count) { $r += 'SQL' }
    if ($Equipo.HyperV) { $r += 'Hyper-V' }
    if ($Equipo.Cluster) { $r += 'Cluster' }
    if ($Equipo.Exchange) { $r += 'Exchange' }
    if ($Equipo.SharePoint) { $r += 'SharePoint' }
    if ($Equipo.ADFS) { $r += 'AD FS' }
    if ($Equipo.PSObject.Properties['Veeam'] -and $Equipo.Veeam) { $r += 'Veeam' }
    if ($Equipo.DNSServer) { $r += 'DNS' }
    if ($Equipo.RRAS) { $r += 'RRAS' }
    if ($Equipo.ISCSI) { $r += 'iSCSI' }
    if ($Equipo.OpenSSH) { $r += 'OpenSSH' }
    $r
}

function Get-PGListaVigilancia {
    $ruta = Join-Path $script:Raiz 'vigilancia.json'
    if (-not (Test-Path $ruta)) { return }
    $j = Get-Content $ruta -Raw -Encoding UTF8 | ConvertFrom-Json
    @($j)
}

# Crosses each CVE on the list with the servers that have the role it needs and works out the patch and target.
function Get-PGVigilancia {
    param($Inventario, $Correcciones, $Lista)
    $porCVE = @{}
    foreach ($c in @($Correcciones)) {
        if (-not $porCVE.ContainsKey($c.CVE)) { $porCVE[$c.CVE] = New-Object Collections.ArrayList }
        [void]$porCVE[$c.CVE].Add($c)
    }

    foreach ($w in @($Lista)) {
        $filasCVE = if ($porCVE.ContainsKey($w.CVE)) { @($porCVE[$w.CVE]) } else { @() }
        $requeridos = @($w.Roles | Where-Object { $_ })
        $builds = @($w.Builds | Where-Object { $_ } | ForEach-Object { [string]$_ })
        $cvssMsrc = 0.0
        if ($filasCVE.Count) { $cvssMsrc = ($filasCVE | Measure-Object CVSS -Maximum).Maximum }
        $cvss = if ($w.CVSS) { [double]$w.CVSS } else { $cvssMsrc }
        $kev = [bool](@($filasCVE | Where-Object { $_.KEV }).Count)
        $expl = [bool](@($filasCVE | Where-Object { $_.Explotada }).Count)

        foreach ($e in @($Inventario)) {
            if (-not $e.Build) { continue }
            $roles = @(Get-PGRoles $e)
            $aplica = ($requeridos -contains 'All') -or (@($requeridos | Where-Object { $roles -contains $_ }).Count -gt 0)
            if (-not $aplica) { continue }
            if ($builds.Count -and ($builds -notcontains [string]$e.Build)) { continue }

            $so = $script:NombreSO[[string]$e.Build]
            $sinMsrc = 'The CVE is not in the downloaded bulletins (raise MesesMSRC in config.json or check the ID)'
            $sinFila = 'MSRC lists no fix for this OS (not affected or no patch)'
            $res = @()

            if ($w.Tipo -eq 'Windows') {
                if ($e.Build -in '9200', '9600', '7601', '6003') { $res += @{ Comp = 'Windows'; Estado = 'UNSUPPORTED'; Detalle = 'No patches for this OS: isolate or replace' } }
                elseif (-not $filasCVE.Count) { $res += @{ Comp = 'Windows'; Estado = 'NO MSRC DATA'; Detalle = $sinMsrc } }
                elseif (-not $so) { $res += @{ Comp = 'Windows'; Estado = 'REVIEW'; Detalle = "Unrecognized build: $($e.SO)" } }
                else {
                    $f = @($filasCVE | Where-Object { $_.Producto -eq $so -or $_.Producto -eq "$so (Server Core installation)" })
                    if (-not $f.Count) { $res += @{ Comp = 'Windows'; Estado = 'NO MSRC ROW'; Detalle = $sinFila } }
                    else { $res += @{ Comp = 'Windows'; Filas = $f; Instalado = (New-Object Version 10, 0, ([int]$e.Build), ([int]$e.UBR)) } }
                }
            }
            elseif ($w.Tipo -eq 'DotNet') {
                if ($e.Build -in '9200', '9600', '7601', '6003') { $res += @{ Comp = '.NET'; Estado = 'UNSUPPORTED'; Detalle = 'No patches for this OS: isolate or replace' } }
                elseif (-not $filasCVE.Count) { $res += @{ Comp = '.NET'; Estado = 'NO MSRC DATA'; Detalle = $sinMsrc } }
                elseif (-not $so) { $res += @{ Comp = '.NET'; Estado = 'REVIEW'; Detalle = "Unrecognized build: $($e.SO)" } }
                else {
                    $patron = '\.NET Framework.*\bon ' + [regex]::Escape($so) + '(?!,)'
                    foreach ($rama in '4', '3.5') {
                        if ($rama -eq '4') { if (-not $e.NET4) { continue }; $nivel = $e.NivelNET4; $etq = $e.NET4; $mayor = 4 }
                        else { if (-not $e.NET35) { continue }; $nivel = $e.NivelNET35; $etq = '3.5'; $mayor = 2 }
                        $f = @($filasCVE | Where-Object { $_.Producto -match $patron -and (Test-PGEtiquetaNet $_.Producto $etq) -and $_.Build.Major -eq $mayor })
                        if (-not $f.Count) { $res += @{ Comp = ".NET $etq"; Estado = 'NO MSRC ROW'; Detalle = $sinFila } }
                        else { $res += @{ Comp = ".NET $etq"; Filas = $f; Instalado = $nivel } }
                    }
                }
            }
            else {
                # Exchange and SharePoint: patched by hand, only the target is shown here.
                $f = @($filasCVE | Where-Object { $_.Producto -match $w.Tipo })
                if (-not $filasCVE.Count) { $res += @{ Comp = $w.Tipo; Estado = 'NO MSRC DATA'; Detalle = $sinMsrc } }
                elseif (-not $f.Count) { $res += @{ Comp = $w.Tipo; Estado = 'NO MSRC ROW'; Detalle = $sinFila } }
                else {
                    $ver = if ($w.Tipo -eq 'Exchange') { $e.ExchangeVersion } else { $null }
                    $res += @{
                        Comp = $w.Tipo; Estado = 'REVIEW'; Instalado = $ver
                        Objetivo = (@($f | ForEach-Object { [string]$_.Build } | Sort-Object -Unique) -join '; ')
                        KB = (@($f | ForEach-Object { $_.KB } | Sort-Object -Unique) -join ', ')
                        Detalle = 'Patched by hand (PatchGuard does not install it). Compare against the fixed build for its version'
                    }
                }
            }

            foreach ($x in $res) {
                $filas = @($x.Filas)
                $obj = if ($filas.Count) { ($filas | ForEach-Object { $_.Build } | Sort-Object -Descending | Select-Object -First 1) }
                $kb = if ($x.KB) { $x.KB } elseif ($filas.Count) { (@($filas | Where-Object { $_.Build -eq $obj } | ForEach-Object { $_.KB }) | Sort-Object -Unique) -join ', ' } else { '' }
                $estado = $x.Estado
                if (-not $estado) { $estado = if ($x.Instalado -and $obj) { if ($x.Instalado -lt $obj) { 'OUTDATED' } else { 'OK' } } else { 'REVIEW' } }
                [pscustomobject][ordered]@{
                    CVE = $w.CVE; Prioridad = $w.Prioridad; Componente = $w.Componente; Impacto = $w.Impacto; CVSS = $cvss
                    Servidor = $e.Nombre; Roles = ($roles -join ', '); Parche = $x.Comp; Estado = $estado
                    Instalado = if ($x.Instalado) { [string]$x.Instalado } else { '' }
                    Objetivo = if ($x.Objetivo) { $x.Objetivo } elseif ($obj) { [string]$obj } else { '' }
                    KB = $kb; KEV = $kev; Explotada = ($expl -or $w.Prioridad -eq 'Maximum'); Detalle = $x.Detalle
                }
            }
        }
    }
}

function Show-PGVigilancia {
    param($Inventario, $Vigilancia, $Lista, $Config, $Evaluacion)
    $lista = @($Lista)
    if (-not $lista.Count) { Write-PGLog 'No vigilancia.json found: specific CVEs are not checked' 'WARN'; return }
    $inv = @($Inventario | Where-Object { $_.Build })
    $sinAcceso = @($Inventario).Count - $inv.Count
    $vig = @($Vigilancia)

    Write-Host ''
    Write-Host 'Active roles in the domain' -ForegroundColor Cyan
    $roles = foreach ($rol in 'DC', 'IIS', 'ASP.NET', 'SQL', 'Hyper-V', 'Cluster', 'Exchange', 'SharePoint', 'AD FS', 'Veeam', 'DNS', 'RRAS', 'iSCSI', 'OpenSSH') {
        $g = @($inv | Where-Object { @(Get-PGRoles $_) -contains $rol })
        [pscustomobject]@{ Role = $rol; Servers = $g.Count; Machines = (@($g | Select-Object -First 8 | ForEach-Object { $_.Nombre }) -join ', ') }
    }
    $roles | Format-Table -AutoSize -Wrap | Out-String -Width 200 | Write-Host
    if ($sinAcceso) { Write-PGLog "$sinAcceso servers without access: could not be assessed" 'WARN' }

    $orden = @{ 'Maximum' = 0; 'Critical' = 1; 'High' = 2 }
    $porCve = foreach ($w in $lista) {
        $f = @($vig | Where-Object { $_.CVE -eq $w.CVE })
        $falta = @($f | Where-Object { $_.Estado -eq 'OUTDATED' })
        $dudas = @($f | Where-Object { $_.Estado -notin 'OUTDATED', 'OK' })
        $o = if ($orden.ContainsKey([string]$w.Prioridad)) { $orden[[string]$w.Prioridad] } else { 3 }
        [pscustomobject]@{
            CVE = $w.CVE; Priority = $w.Prioridad; Component = $w.Componente; Roles = (@($w.Roles) -join '+')
            Apply = @($f | ForEach-Object { $_.Servidor } | Sort-Object -Unique).Count; Pending = @($falta | ForEach-Object { $_.Servidor } | Sort-Object -Unique).Count; Review = @($dudas | ForEach-Object { $_.Servidor } | Sort-Object -Unique).Count
            KB = (@($falta | ForEach-Object { $_.KB } | Where-Object { $_ } | Sort-Object -Unique) -join ', ')
            Result = if (-not $f.Count) { 'No servers with that role' } elseif ($falta.Count) { 'PATCH' } elseif (@($dudas | Where-Object { $_.Estado -ne 'NO MSRC DATA' }).Count) { 'REVIEW' } elseif ($dudas.Count) { 'NO MSRC DATA' } else { 'OK' }
            Orden = $o
        }
    }
    Write-Host 'Watched CVEs' -ForegroundColor Cyan
    $porCve | Sort-Object Orden, @{ Expression = 'Pending'; Descending = $true }, CVE |
        Format-Table CVE, Priority, Component, Roles, Apply, Pending, Review, KB, Result -AutoSize -Wrap | Out-String -Width 240 | Write-Host

    $porSrv = foreach ($g in @($vig | Where-Object { $_.Estado -eq 'OUTDATED' } | Group-Object Servidor)) {
        $parches = @($g.Group | ForEach-Object { $_.Parche } | Sort-Object -Unique)
        # The KB to install is the most recent cumulative in the plan: it already includes those of earlier months.
        $kbs = foreach ($p in $parches) {
            $x = @($Evaluacion | Where-Object { $_.Servidor -eq $g.Name -and $_.Componente -eq $p -and $_.KB }) | Select-Object -First 1
            if ($x) { $x.KB }
            else { @($g.Group | Where-Object { $_.Parche -eq $p } | Sort-Object { [version]$_.Objetivo } -Descending | Select-Object -First 1)[0].KB }
        }
        [pscustomobject]@{
            Server = $g.Name; Roles = $g.Group[0].Roles
            Patch = ($parches -join ', ')
            'KB to install' = (@($kbs | Where-Object { $_ } | Sort-Object -Unique) -join ', ')
            CVEs = (@($g.Group | ForEach-Object { $_.CVE } | Sort-Object -Unique) -join ', ')
        }
    }
    if ($porSrv) {
        Write-Host 'Servers with pending watched CVEs' -ForegroundColor Cyan
        $porSrv | Sort-Object Server | Format-Table -AutoSize -Wrap | Out-String -Width 240 | Write-Host
    }
    $manual = @($vig | Where-Object { $_.Parche -in 'Exchange', 'SharePoint' })
    if ($manual.Count) { Write-Host 'Exchange and SharePoint are patched by hand: PatchGuard only tells you which ones and the target build.' -ForegroundColor Yellow }

    $ruta = Join-Path $script:Raiz ('Reports\Watchlist_{0}_{1:yyyyMMdd_HHmm}.csv' -f $Config.Cliente, (Get-Date))
    $vig | Export-PGCsv $ruta
    Write-PGLog "CVE watch list: $ruta"
}

#endregion

#region Report ------------------------------------------------------------------

# Get-PGResumenReporte, Export-PGReporte...: in their own file, but part of this module.
. (Join-Path $PSScriptRoot 'PatchGuard.Report.ps1')

#endregion

Export-ModuleMember -Function Get-PGRoles, Get-PGListaVigilancia, Get-PGVigilancia, Show-PGVigilancia, Write-PGLog, Initialize-PGSesion, Test-PGAdmin, Request-PGElevacion, Get-PGServidores, Get-PGServidoresManuales, Test-PGEnDominio, Get-PGEtiqueta, Get-PGInventarioEquipo,
    Get-PGInventario, ConvertTo-PGVista, ConvertFrom-PGVista, Export-PGCsv, Import-PGCsv, Update-PGFuentes, Get-PGCorreccionesDesdeArchivos, Get-PGEvaluacion, Export-PGReporte, ConvertTo-PGVersion, Invoke-PGDescarga, Get-PGDescargaConfig, Get-PGBarraDescarga, Wait-PGTarea, Write-PGAvance, Format-PGReloj, Copy-PGConAvance,
    Send-PGEvento, Test-PGParar, Get-PGResumenReporte, Save-PGAnalisis, Send-PGReporte, Get-PGReporteHistorial, Get-PGReporteKB, Get-PGLineaBase, Get-PGSoporte, Get-PGMesDatos, Get-PGMesEsperado
