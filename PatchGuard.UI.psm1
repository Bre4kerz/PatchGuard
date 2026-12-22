#requires -Version 5.1
<#
    PatchGuard - 8-bit style console interface.
    Presentation only: does not touch servers or configuration.
    The code is ASCII; block and frame characters are built with [char] (all exist in code page CP437).
    Optional config (config.json):  "Interfaz": { "Estilo": "8bit" | "ascii", "Sonido": false, "Tema": "Green" | "Normal" }
#>

$script:Ancho = 72          # inner width of the menu frame
$script:AnchoRack = 34      # width of the server rack, to the right of the menu
$script:AnchoTotal = 110    # menu + 2 + rack. In a narrower window the rack is not drawn
$script:Ultimo = @{}        # last option chosen per menu

#region Glyphs and font --------------------------------------------------------------

function Get-PGGlifos {
    param([string]$Estilo = '8bit')
    if ($Estilo -eq 'ascii') {
        return @{ Bloque = '#'; Cursor = '>'; H = '='; V = '|'; TL = '+'; TR = '+'; BL = '+'; BR = '+'; ML = '+'; MR = '+'
                  Div = '-='; Flechas = 'UP/DOWN'; Marca = '*' }
    }
    @{ Bloque = [string][char]0x2588; Cursor = [string][char]0x25BA; H = [string][char]0x2550; V = [string][char]0x2551
       TL = [string][char]0x2554; TR = [string][char]0x2557; BL = [string][char]0x255A; BR = [string][char]0x255D
       ML = [string][char]0x2560; MR = [string][char]0x2563
       Div = ([string][char]0x2580 + [string][char]0x2584)
       Flechas = ([string][char]0x2191 + [string][char]0x2193); Marca = [string][char]0x25A0 }
}

# 5x5 letters for the logo.
$script:Fuente = @{
    P = '####.', '#...#', '####.', '#....', '#....'
    A = '.###.', '#...#', '#####', '#...#', '#...#'
    T = '#####', '..#..', '..#..', '..#..', '..#..'
    C = '.####', '#....', '#....', '#....', '.####'
    H = '#...#', '#...#', '#####', '#...#', '#...#'
    G = '.####', '#....', '#.###', '#...#', '.####'
    U = '#...#', '#...#', '#...#', '#...#', '.###.'
    R = '####.', '#...#', '####.', '#..#.', '#...#'
    D = '####.', '#...#', '#...#', '#...#', '####.'
}

# 3x5 letters for the small brand on top; with half blocks they take 3 lines (the big logo takes 5).
$script:FuenteMini = @{
    J = '..#', '..#', '..#', '#.#', '.#.'
    O = '###', '#.#', '#.#', '#.#', '###'
    S = '###', '#..', '###', '..#', '###'
    Y = '#.#', '#.#', '.#.', '.#.', '.#.'
}

# Returns 3 lines of text for the word, using half blocks (or # in ascii mode).
function Get-PGTextoMini {
    param([string]$Palabra, $G)
    $arriba = [string][char]0x2580; $abajo = [string][char]0x2584
    $lineas = @('', '', '')
    foreach ($c in $Palabra.ToCharArray()) {
        $glifo = $script:FuenteMini[[string]$c]
        for ($y = 0; $y -lt 3; $y++) {
            for ($x = 0; $x -lt 3; $x++) {
                $sup = ($glifo[$y * 2][$x] -eq '#')
                $inf = ($y * 2 + 1 -lt 5) -and ($glifo[$y * 2 + 1][$x] -eq '#')
                if ($sup -and $inf) { $ch = $G.Bloque } elseif ($sup) { $ch = $arriba } elseif ($inf) { $ch = $abajo } else { $ch = ' ' }
                $lineas[$y] += $ch
            }
            $lineas[$y] += ' '
        }
    }
    $lineas | ForEach-Object { $_.TrimEnd() }
}

function Get-PGInterfaz {
    param($Config)
    $estilo = '8bit'; $sonido = $false; $tema = 'Normal'
    if ($Config -and $Config.PSObject.Properties['Interfaz'] -and $Config.Interfaz) {
        if ($Config.Interfaz.PSObject.Properties['Estilo'] -and $Config.Interfaz.Estilo -in '8bit', 'ascii') { $estilo = [string]$Config.Interfaz.Estilo }
        if ($Config.Interfaz.PSObject.Properties['Sonido']) { $sonido = [bool]$Config.Interfaz.Sonido }
        if ($Config.Interfaz.PSObject.Properties['Tema'] -and $Config.Interfaz.Tema -in 'Green', 'Normal') { $tema = [string]$Config.Interfaz.Tema }
    }
    [pscustomobject]@{ Estilo = $estilo; Sonido = $sonido; Tema = $tema }
}

# Window theme: black background and green text (highlights are already yellow, cyan and red). Undone with Restore-PGTema.
function Set-PGTema {
    param($Interfaz)
    if (-not $Interfaz -or $Interfaz.Tema -ne 'Green') { return }
    try {
        $raw = $Host.UI.RawUI
        if (-not $script:TemaOriginal) { $script:TemaOriginal = @{ Fondo = $raw.BackgroundColor; Texto = $raw.ForegroundColor } }
        $raw.BackgroundColor = 'Black'
        $raw.ForegroundColor = 'Green'
        Clear-Host
    }
    catch { }
    Expand-PGVentana
}

# Makes the window wide enough for the menu and the rack, if the screen allows it (it never makes it smaller).
function Expand-PGVentana {
    try {
        if (-not (Test-PGInteractivo)) { return }
        $raw = $Host.UI.RawUI
        $v = $raw.WindowSize; $max = $raw.MaxPhysicalWindowSize
        $w = [math]::Min([math]::Max($v.Width, $script:AnchoTotal + 2), $max.Width); $h = [math]::Min([math]::Max($v.Height, 30), $max.Height)
        if ($w -le $v.Width -and $h -le $v.Height) { return }
        $w = [math]::Max($w, $v.Width); $h = [math]::Max($h, $v.Height)
        $b = $raw.BufferSize
        if ($b.Width -lt $w -or $b.Height -lt $h) { $raw.BufferSize = New-Object System.Management.Automation.Host.Size ([math]::Max($b.Width, $w)), ([math]::Max($b.Height, $h)) }
        $raw.WindowSize = New-Object System.Management.Automation.Host.Size $w, $h
    }
    catch { }
}

# Windows consoles have "QuickEdit": a click in the window starts a text selection and the program FREEZES (it stops
# writing) until Enter or Esc is pressed. It is turned off while PatchGuard runs and restored on exit.
function Disable-PGQuickEdit {
    try {
        if ([Environment]::OSVersion.Platform -ne 'Win32NT') { return }
        if ([Console]::IsInputRedirected) { return }
        if (-not ('PGConsoleMode' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PGConsoleMode {
    [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool GetConsoleMode(IntPtr h, out uint m);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetConsoleMode(IntPtr h, uint m);
}
'@
        }
        $h = [PGConsoleMode]::GetStdHandle(-10)
        $m = [uint32]0
        if (-not [PGConsoleMode]::GetConsoleMode($h, [ref]$m)) { return }
        if (-not ($m -band 64)) { return }
        # 64 = ENABLE_QUICK_EDIT_MODE (cleared); 128 = ENABLE_EXTENDED_FLAGS (needed for the change to apply).
        $nuevo = [uint32](($m -band 4294967231) -bor 128)
        if ([PGConsoleMode]::SetConsoleMode($h, $nuevo)) { $script:QuickEditOriginal = $m }
    }
    catch { }
}

function Restore-PGQuickEdit {
    if ($null -eq $script:QuickEditOriginal) { return }
    try {
        $h = [PGConsoleMode]::GetStdHandle(-10)
        [void][PGConsoleMode]::SetConsoleMode($h, [uint32]$script:QuickEditOriginal)
    }
    catch { }
    $script:QuickEditOriginal = $null
}

# Restores the window colors (if they were changed) and clears the screen to repaint it.
function Restore-PGTema {
    Restore-PGQuickEdit
    if (-not $script:TemaOriginal) { return }
    try {
        $raw = $Host.UI.RawUI
        $raw.BackgroundColor = $script:TemaOriginal.Fondo
        $raw.ForegroundColor = $script:TemaOriginal.Texto
        Clear-Host
    }
    catch { }
    $script:TemaOriginal = $null
}

#endregion

#region Input and console -------------------------------------------------------------

function Test-PGInteractivo {
    try { ($Host.Name -eq 'ConsoleHost') -and (-not [Console]::IsInputRedirected) -and (-not [Console]::IsOutputRedirected) } catch { $false }
}

# Waits for a key; meanwhile calls $Tick every ~350 ms (for the blinking).
function Get-PGTecla {
    param([scriptblock]$Tick)
    $raw = $Host.UI.RawUI
    while (-not $raw.KeyAvailable) {
        if ($Tick) { & $Tick }
        Start-Sleep -Milliseconds 350
    }
    $raw.ReadKey([System.Management.Automation.Host.ReadKeyOptions]'NoEcho,IncludeKeyDown')
}

function Set-PGCursor {
    param([int]$X, [int]$Y)
    try { [Console]::SetCursorPosition($X, $Y) } catch { }
}

function Get-PGFila { try { [Console]::CursorTop } catch { 0 } }

function Set-PGCursorVisible {
    param([bool]$Visible)
    try { [Console]::CursorVisible = $Visible } catch { }
}

function Invoke-PGSonido {
    param($Interfaz, [int]$Hz = 880, [int]$Ms = 25)
    if ($Interfaz -and $Interfaz.Sonido) { try { [Console]::Beep($Hz, $Ms) } catch { } }
}

#endregion

#region Screens ---------------------------------------------------------------------

# Writes pieces of one line: text, color, text, color... Returns nothing; -Fin ends the line.
function Write-PGTrozos {
    param([object[]]$Trozos, [switch]$Fin)
    for ($i = 0; $i -lt $Trozos.Count; $i += 2) { if ("$($Trozos[$i])".Length) { Write-Host ([string]$Trozos[$i]) -NoNewline -ForegroundColor $Trozos[$i + 1] } }
    if ($Fin) { Write-Host '' }
}

# How each state is drawn in the rack: group of the counters, color, LED and whether it blinks.
function Get-PGLed {
    param([string]$Estado)
    switch ($Estado) {
        'VERIFIED' { @{ Grupo = 'UP TO DATE'; Color = 'Green'; Led = '*'; Parpadea = $false } }
        'OK'       { @{ Grupo = 'UP TO DATE'; Color = 'Green'; Led = '*'; Parpadea = $false } }
        'REVIEW'   { @{ Grupo = 'REVIEW';   Color = 'Gray';   Led = '?'; Parpadea = $false } }
        'NO ACCESS' { @{ Grupo = 'REVIEW';  Color = 'Gray';   Led = '?'; Parpadea = $false } }
        'NO PATCH' { @{ Grupo = 'REVIEW';   Color = 'Gray';   Led = '#'; Parpadea = $false } }
        'REBOOT'   { @{ Grupo = 'REBOOT';   Color = 'Yellow'; Led = '!'; Parpadea = $true } }
        'FAILED'   { @{ Grupo = 'FAILED';   Color = 'Red';    Led = 'X'; Parpadea = $true } }
        'SERVICES' { @{ Grupo = 'FAILED';   Color = 'Red';    Led = 'X'; Parpadea = $true } }
        'WORKING'  { @{ Grupo = 'PENDING';  Color = 'White';  Led = '~'; Parpadea = $true } }
        'ROLLBACK' { @{ Grupo = 'PENDING';  Color = 'Magenta'; Led = '<'; Parpadea = $false } }
        default    { @{ Grupo = 'PENDING';  Color = 'Cyan';   Led = '-'; Parpadea = $false } }
    }
}

# Counters to the right of the logo: 5 lines, each one as pieces (text, color).
function Get-PGContadores {
    param($Tablero)
    $srv = @($Tablero.Servidores); $n = $srv.Count
    foreach ($g in @('UP TO DATE', 'Green'), @('PENDING', 'Cyan'), @('REBOOT', 'Yellow'), @('FAILED', 'Red'), @('REVIEW', 'Gray')) {
        $c = @($srv | Where-Object { (Get-PGLed $_.Estado).Grupo -eq $g[0] }).Count
        $cuenta = "$c/$n"
        $largo = $script:AnchoRack - 14 - $cuenta.Length
        # A counter that is not zero always shows at least one mark, and it is only full when it is all of them.
        $k = if (-not $c) { 0 } elseif ($c -eq $n) { $largo } else { [math]::Min($largo - 1, [math]::Max(1, [int][math]::Floor($largo * $c / $n))) }
        , @(($g[0].PadRight(11)), 'Gray', '[', $g[1], ('#' * $k), $g[1], ('-' * ($largo - $k)), 'DarkGray', '] ', $g[1], $cuenta, $g[1])
    }
}

# Lines of the rack (as pieces) for that many rows. First what needs attention; what does not fit is counted in the last line.
function Get-PGRack {
    param($Tablero, [int]$Filas)
    $orden = @{ FAILED = 0; SERVICES = 0; REBOOT = 1; WORKING = 2; VERIFY = 3; CONTINUE = 3; PENDING = 4; ROLLBACK = 5; 'NO ACCESS' = 6; REVIEW = 6; 'NO PATCH' = 6; VERIFIED = 7; OK = 7 }
    $srv = @($Tablero.Servidores); $dentro = $script:AnchoRack - 2
    $cab = $Filas - 1
    if ($srv.Count -gt $cab) { $srv = @($srv | Sort-Object { $orden[[string]$_.Estado] }, Nombre) }
    for ($i = 0; $i -lt $cab; $i++) {
        if ($i -lt $srv.Count) {
            $l = Get-PGLed $srv[$i].Estado
            $n = [string]$srv[$i].Nombre; if ($n.Length -gt 12) { $n = $n.Substring(0, 11) + '~' }
            [pscustomobject]@{ Parpadea = $l.Parpadea; Color = $l.Color; Led = $l.Led; Estado = ([string]$srv[$i].Estado -replace '^NO ACCESS$', 'NO DATA').PadRight($dentro - 24); Antes = @('|', 'Gray', '[::::]', 'DarkGray', (' ' + $n.PadRight(13)), 'White') }
        }
        elseif ($i -eq 0) { [pscustomobject]@{ Parpadea = $false; Led = ''; Estado = ''; Antes = @('|', 'Gray', '[    ]', 'DarkGray', ' no analysis yet: SCAN, 4'.PadRight($dentro - 6), 'Gray', '|', 'Gray') } }
        else { [pscustomobject]@{ Parpadea = $false; Led = ''; Estado = ''; Antes = @('|', 'Gray', '[    ] ------'.PadRight($dentro), 'DarkGray', '|', 'Gray') } }
    }
    $pie = if ($srv.Count -gt $cab) { " +$($srv.Count - $cab) more: INSTALL, 8" } elseif ($Tablero.Analisis) { " last analysis: $($Tablero.Analisis)" } elseif ($srv.Count) { " last plan: $($srv.Count) server(s)" } else { '' }
    [pscustomobject]@{ Parpadea = $false; Led = ''; Estado = ''; Antes = @('|', 'Gray', '[____]', 'DarkGray', $pie.PadRight($dentro - 6), 'Gray', '|', 'Gray') }
}

function Write-PGFilaRack {
    param($Fila, [bool]$Encendido)
    Write-Host '  ' -NoNewline
    Write-PGTrozos $Fila.Antes
    if ($Fila.Led) {
        $led = if ($Fila.Parpadea -and -not $Encendido) { ' ' } else { $Fila.Led }
        Write-PGTrozos @("($led) ", $Fila.Color, $Fila.Estado, $Fila.Color, '|', 'Gray')
    }
}

# The PATCHGUARD logo. In a wide window the counters of the last plan go to its right.
function Show-PGLogo {
    param([string]$Subtitulo = '', $G, $Tablero)
    $texto = 'PATCHGUARD'
    $colores = 'Cyan', 'Cyan', 'Green', 'Green', 'DarkGreen'
    $anchoLogo = $texto.Length * 6 - 1
    $total = $script:Ancho + 2
    $linea = if ($Tablero) { $script:AnchoTotal } else { $total }
    $sangria = ' ' * [math]::Max(0, [int](($total - $anchoLogo) / 2))
    $div = ($G.Div * [math]::Ceiling($linea / $G.Div.Length)).Substring(0, $linea)
    $cont = @(if ($Tablero) { Get-PGContadores $Tablero })
    Write-Host $div -ForegroundColor DarkCyan

    for ($r = 0; $r -lt 5; $r++) {
        $l = ''
        foreach ($c in $texto.ToCharArray()) {
            $fila = $script:Fuente[[string]$c][$r]
            foreach ($p in $fila.ToCharArray()) { if ($p -eq '#') { $l += $G.Bloque } else { $l += ' ' } }
            $l += ' '
        }
        Write-Host ($sangria + $l.TrimEnd()).PadRight($total) -NoNewline -ForegroundColor $colores[$r]
        if ($r -lt $cont.Count) { Write-Host '  ' -NoNewline; Write-PGTrozos $cont[$r] }
        Write-Host ''
    }

    # Signature, aligned to the right edge of the logo.
    $firma = 'By Bre4ker - v1.1.1'
    Write-Host (($sangria + (' ' * ($anchoLogo - $firma.Length))) + $firma) -ForegroundColor Magenta

    if ($Subtitulo) {
        $s = "$($G.Marca) $($G.Marca) $($G.Marca)   $Subtitulo   $($G.Marca) $($G.Marca) $($G.Marca)"
        $pad = ' ' * [math]::Max(0, [int](($total - $s.Length) / 2))
        Write-Host ($pad + $s) -ForegroundColor Yellow
    }
    Write-Host $div -ForegroundColor DarkCyan
}

# Domain of the machine where PatchGuard runs (not the user's). Calculated only once.
function Get-PGDominio {
    if ($script:Dominio) { return $script:Dominio }
    $d = ''
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        if ($cs.PartOfDomain -and $cs.Domain) { $d = [string]$cs.Domain }
    } catch { }
    if (-not $d) { try { $d = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().DomainName } catch { } }
    if ($d -eq '(none)') { $d = '' }
    if (-not $d) { $d = [string]$env:USERDNSDOMAIN }
    if (-not $d) { $d = 'NO DOMAIN' }
    $script:Dominio = $d
    $d
}

function Show-PGBarraEstado {
    param([string]$Cliente, $G, $Tablero)
    $max = if ($Tablero) { $script:AnchoTotal } else { $script:Ancho + 2 }
    $campos = [ordered]@{
        User = $(if ($env:USERNAME) { $env:USERNAME } else { 'user' })
        Domain = (Get-PGDominio)
        Plan = $(if ($Tablero -and $Tablero.Plan) { [string]$Tablero.Plan } else { '' })
        Host  = $(if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [Environment]::MachineName })
    }
    $fecha = '{0:dd/MM HH:mm}' -f (Get-Date)
    $armar = { param($conFecha) $x = " USER $($campos.User)  |  DOMAIN $($campos.Domain)  |  HOST $($campos.Host)$(if ($campos.Plan) { "  |  PLAN $($campos.Plan)" }) "; if ($conFecha) { $x += "  $fecha " }; $x }
    $t = & $armar $true
    if ($t.Length -gt $max) { $t = & $armar $false }
    # If it still does not fit, the longest field is trimmed (with ~) until it does.
    while ($t.Length -gt $max) {
        $k = ($campos.Keys | Sort-Object { $campos[$_].Length } -Descending | Select-Object -First 1)
        if ($campos[$k].Length -le 4) { $t = $t.Substring(0, $max); break }
        $campos[$k] = $campos[$k].TrimEnd('~'); $campos[$k] = $campos[$k].Substring(0, $campos[$k].Length - 1) + '~'
        $t = & $armar $false
    }
    Write-Host $t.PadRight($max) -ForegroundColor White -BackgroundColor DarkBlue
}

# Top or bottom edge of the menu frame, without ending the line (the rack may go to its right).
function Write-PGBorde {
    param([string]$Titulo = '')
    if ($Titulo) {
        $rot = "[ $Titulo ]"
        Write-PGTrozos @('+--', 'Green', $rot, 'Yellow', (('-' * [math]::Max(0, $script:Ancho - 2 - $rot.Length)) + '+'), 'Green')
    }
    else { Write-PGTrozos @(('+' + ('-' * $script:Ancho) + '+'), 'Green') }
}

# One row of the menu, without ending the line. Without -Opcion, an empty row (the rack is taller than the menu).
function Write-PGFilaMenu {
    param($Opcion, [bool]$Seleccionada, [bool]$Encendido, $G)
    if (-not $Opcion) { Write-PGTrozos @(('|' + (' ' * $script:Ancho) + '|'), 'Green'); return }
    $cur = if ($Seleccionada -and $Encendido) { $G.Cursor } else { ' ' }
    $max = $script:Ancho - 9
    $txt = [string]$Opcion.Texto
    if ($txt.Length -gt $max) { $txt = $txt.Substring(0, $max - 1) + '~' }
    $resto = '   ' + $txt.PadRight($max) + ' '
    Write-Host '|' -NoNewline -ForegroundColor Green
    if ($Seleccionada) { Write-Host (" $cur  $($Opcion.Clave)" + $resto) -NoNewline -ForegroundColor Black -BackgroundColor Green }
    else { Write-PGTrozos @('    ', 'Gray', $Opcion.Clave, $(if ($Opcion.Peligro) { 'Red' } else { 'Yellow' }), $resto, 'Gray') }
    Write-Host '|' -NoNewline -ForegroundColor Green
}

function Show-PGMenu {
    <#
        Returns the Clave of the chosen option.
        Options: array of @{ Clave = '1'; Texto = '...'; Peligro = $true/$false }
        With an interactive console: arrows + Enter, shortcut by number and Esc = option '0'.
        Without an interactive console: it is shown the same way and the number is requested.
    #>
    param(
        [string]$Titulo,
        [string]$Subtitulo = '',
        [string]$Cliente = '',
        [object[]]$Opciones,
        $Interfaz,
        # State of the servers of the last plan (Get-PGTablero) for the rack; without it, or in a narrow window, only the menu is drawn.
        $Tablero
    )
    if (-not $Interfaz) { $Interfaz = Get-PGInterfaz $null }
    $G = Get-PGGlifos $Interfaz.Estilo
    $Opciones = @($Opciones)
    $interactivo = Test-PGInteractivo
    $idx = 0
    if ($script:Ultimo.ContainsKey($Titulo)) { $idx = [math]::Min([int]$script:Ultimo[$Titulo], $Opciones.Count - 1) }

    $cabe = $false
    try { $cabe = $interactivo -and $Host.UI.RawUI.WindowSize.Width -gt $script:AnchoTotal } catch { }
    if (-not $cabe) { $Tablero = $null }
    # The rack is at least as tall as the menu; with few options it grows to show the servers (up to 14 rows).
    $filas = $Opciones.Count
    if ($Tablero) { $filas = [math]::Max($filas, [math]::Min(14, [math]::Max(4, @($Tablero.Servidores).Count + 1))) }
    $rack = @(if ($Tablero) { Get-PGRack $Tablero $filas })

    $fila = {
        param([int]$Cual, [bool]$Sel, [bool]$Encendido)
        Write-PGFilaMenu -Opcion $(if ($Cual -lt $Opciones.Count) { $Opciones[$Cual] }) -Seleccionada $Sel -Encendido $Encendido -G $G
        if ($Tablero) { Write-PGFilaRack $rack[$Cual] $Encendido }
        Write-Host ''
    }
    if ($interactivo) { Clear-Host } else { Write-Host '' }
    Show-PGLogo -Subtitulo $Subtitulo -G $G -Tablero $Tablero
    Show-PGBarraEstado -Cliente $Cliente -G $G -Tablero $Tablero
    Write-PGBorde -Titulo $Titulo
    if ($Tablero) { Write-PGTrozos @('  .==', 'Gray', '[ SERVER RACK ]', 'White', (('=' * ($script:AnchoRack - 19)) + '.'), 'Gray') }
    Write-Host ''
    for ($i = 0; $i -lt $filas; $i++) { & $fila $i ($interactivo -and $i -eq $idx) $true }
    Write-PGBorde
    if ($Tablero) { Write-PGTrozos @(("  '" + ('=' * ($script:AnchoRack - 2)) + "'"), 'Gray') }
    Write-Host ''
    if ($interactivo) { Write-Host ("  $($G.Flechas) move    ENTER select    KEY shortcut    ESC exit") -ForegroundColor DarkGray }
    # The first option row is computed once everything is drawn: if the window scrolled while drawing (menu taller than the
    # window), a row saved earlier would be stale and the repaint would land one or more rows too low (duplicated options).
    $top = (Get-PGFila) - $filas - 2

    if (-not $interactivo) {
        $r = Read-Host 'Option'
        return $r
    }

    $estado = @{ Encendido = $true }
    $elegida = $null
    Set-PGCursorVisible $false
    try {
        $pintar = {
            param([int]$Cual, [bool]$Sel)
            Set-PGCursor 0 ($top + $Cual)
            & $fila $Cual $Sel $estado.Encendido
        }
        $luces = @(for ($i = 0; $i -lt $rack.Count; $i++) { if ($rack[$i].Parpadea) { $i } })
        $tick = {
            $estado.Encendido = -not $estado.Encendido
            # Only the cursor and the LEDs that blink are repainted.
            foreach ($q in $luces) {
                Set-PGCursor ($script:Ancho + 4) ($top + $q)
                $x = $rack[$q]; Write-PGTrozos $x.Antes
                Write-PGTrozos @("($(if ($estado.Encendido) { $x.Led } else { ' ' })) ", $x.Color)
            }
            & $pintar $idx $true
        }
        & $pintar $idx $true
        while ($null -eq $elegida) {
            $k = Get-PGTecla -Tick $tick
            $nuevo = $idx
            switch ([int]$k.VirtualKeyCode) {
                38 { $nuevo = if ($idx -le 0) { $Opciones.Count - 1 } else { $idx - 1 } }
                40 { $nuevo = if ($idx -ge $Opciones.Count - 1) { 0 } else { $idx + 1 } }
                36 { $nuevo = 0 }
                35 { $nuevo = $Opciones.Count - 1 }
                13 { $elegida = $Opciones[$idx].Clave }
                27 { $cero = @($Opciones | Where-Object { $_.Clave -eq '0' }); if ($cero.Count) { $elegida = '0' } }
                default {
                    $c = [string]$k.Character
                    $hit = @($Opciones | Where-Object { $_.Clave -eq $c })
                    if ($c -and $hit.Count) { $nuevo = [array]::IndexOf($Opciones, $hit[0]); $elegida = $hit[0].Clave }
                }
            }
            if ($nuevo -ne $idx) {
                Invoke-PGSonido $Interfaz 660 20
                & $pintar $idx $false
                $idx = $nuevo; $estado.Encendido = $true
                & $pintar $idx $true
            }
        }
        $idx = [array]::IndexOf(@($Opciones | ForEach-Object { $_.Clave }), $elegida)
        if ($idx -lt 0) { $idx = 0 }
        $script:Ultimo[$Titulo] = $idx
        Invoke-PGSonido $Interfaz 990 60
    }
    finally { Set-PGCursor 0 ($top + $filas + 3); Set-PGCursorVisible $true }

    # Clean screen for the chosen action, with its title on top.
    $op = @($Opciones | Where-Object { $_.Clave -eq $elegida })[0]
    Clear-Host
    Write-Host (" $($G.Cursor) " + $Titulo + ' - ' + $op.Texto) -ForegroundColor Black -BackgroundColor Green
    Write-Host ''
    $elegida
}

# Pause after an action so the output can be read before the menu is repainted.
function Wait-PGContinuar {
    param($Interfaz)
    if (-not $Interfaz) { $Interfaz = Get-PGInterfaz $null }
    $G = Get-PGGlifos $Interfaz.Estilo
    if (Test-PGInteractivo) {
        Write-Host ''
        $fila = Get-PGFila
        $msg = " $($G.Cursor) PRESS ANY KEY TO CONTINUE"
        $estado = @{ Encendido = $true }
        $tick = {
            $estado.Encendido = -not $estado.Encendido
            Set-PGCursor 0 $fila
            Write-Host $msg.PadRight(60) -NoNewline -ForegroundColor $(if ($estado.Encendido) { 'Yellow' } else { 'DarkGray' })
        }
        & $tick
        Set-PGCursorVisible $false
        try { [void](Get-PGTecla -Tick $tick) } finally { Set-PGCursorVisible $true }
        Write-Host ''
    }
    elseif ($Host.Name -ne 'ConsoleHost') { [void](Read-Host 'Press Enter to continue') }
}

function Show-PGFin {
    param($Interfaz)
    if (-not $Interfaz) { $Interfaz = Get-PGInterfaz $null }
    $G = Get-PGGlifos $Interfaz.Estilo
    $div = ($G.Div * 37).Substring(0, $script:Ancho + 2)
    Write-Host ''
    Write-Host $div -ForegroundColor DarkCyan
    $t = 'GAME OVER'
    Write-Host ((' ' * [int](($script:Ancho + 2 - $t.Length) / 2)) + $t) -ForegroundColor Yellow
    $t = 'SEE YOU AT THE NEXT LEVEL'
    Write-Host ((' ' * [int](($script:Ancho + 2 - $t.Length) / 2)) + $t) -ForegroundColor Cyan
    Write-Host $div -ForegroundColor DarkCyan
    Write-Host ''
    Restore-PGQuickEdit
    if ($script:TemaOriginal) { Start-Sleep -Seconds 2; Restore-PGTema }
}

#endregion

Export-ModuleMember -Function Set-PGTema, Restore-PGTema, Disable-PGQuickEdit, Restore-PGQuickEdit, Get-PGInterfaz, Show-PGMenu, Wait-PGContinuar, Show-PGFin, Show-PGLogo
