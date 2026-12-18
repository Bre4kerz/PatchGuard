#requires -Version 5.1
<#
    PatchGuard - 8-bit style console interface.
    Presentation only: does not touch servers or configuration.
    The code is ASCII; block and frame characters are built with [char] (all exist in code page CP437).
    Optional config (config.json):  "Interfaz": { "Estilo": "8bit" | "ascii", "Sonido": false, "Tema": "Green" | "Normal" }
#>

$script:Ancho = 72          # inner width of the frame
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

function Show-PGLogo {
    param([string]$Subtitulo = '', $G)
    $texto = 'PATCHGUARD'
    $colores = 'Cyan', 'Cyan', 'Green', 'Green', 'DarkGreen'
    $anchoLogo = $texto.Length * 6 - 1
    $total = $script:Ancho + 2
    $sangria = ' ' * [math]::Max(0, [int](($total - $anchoLogo) / 2))
    $div = ($G.Div * [math]::Ceiling($total / $G.Div.Length)).Substring(0, $total)
    Write-Host $div -ForegroundColor DarkCyan

    for ($r = 0; $r -lt 5; $r++) {
        $l = ''
        foreach ($c in $texto.ToCharArray()) {
            $fila = $script:Fuente[[string]$c][$r]
            foreach ($p in $fila.ToCharArray()) { if ($p -eq '#') { $l += $G.Bloque } else { $l += ' ' } }
            $l += ' '
        }
        Write-Host ($sangria + $l.TrimEnd()) -ForegroundColor $colores[$r]
    }

    # Signature, aligned to the right edge of the logo.
    $firma = 'By Bre4ker - v1.0.1'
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
    param([string]$Cliente, $G)
    $max = $script:Ancho + 2
    $campos = [ordered]@{
        User = $(if ($env:USERNAME) { $env:USERNAME } else { 'player' })
        Domain = (Get-PGDominio)
        Host  = $(if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [Environment]::MachineName })
    }
    $fecha = '{0:dd/MM HH:mm}' -f (Get-Date)
    $armar = { param($conFecha) $x = " 1UP: $($campos.User)   LEVEL: $($campos.Domain)   HOST: $($campos.Host) "; if ($conFecha) { $x += "  $fecha " }; $x }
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

function Write-PGBorde {
    param([string]$Tipo, [string]$Titulo = '', $G)
    switch ($Tipo) {
        'Arriba' { $i = $G.TL; $f = $G.TR }
        'Medio'  { $i = $G.ML; $f = $G.MR }
        default  { $i = $G.BL; $f = $G.BR }
    }
    $relleno = $script:Ancho
    if ($Titulo) {
        $rot = "[ $Titulo ]"
        $izq = 2
        $der = [math]::Max(0, $relleno - $izq - $rot.Length)
        Write-Host $i -NoNewline -ForegroundColor Cyan
        Write-Host ($G.H * $izq) -NoNewline -ForegroundColor Cyan
        Write-Host $rot -NoNewline -ForegroundColor Yellow
        Write-Host (($G.H * $der) + $f) -ForegroundColor Cyan
    }
    else { Write-Host ($i + ($G.H * $relleno) + $f) -ForegroundColor Cyan }
}

function Write-PGFilaMenu {
    param($Opcion, [bool]$Seleccionada, [bool]$Encendido, $G)
    $cur = if ($Seleccionada -and $Encendido) { $G.Cursor } else { ' ' }
    $prefijo = " $cur [$($Opcion.Clave)] "
    $max = $script:Ancho - $prefijo.Length - 1
    $txt = [string]$Opcion.Texto
    if ($txt.Length -gt $max) { $txt = $txt.Substring(0, $max - 1) + '~' }
    $resto = ($txt + (' ' * ($max - $txt.Length))) + ' '
    Write-Host $G.V -NoNewline -ForegroundColor Cyan
    if ($Seleccionada) {
        Write-Host ($prefijo + $resto) -NoNewline -ForegroundColor Black -BackgroundColor Green
    }
    else {
        $colClave = if ($Opcion.Peligro) { 'Red' } else { 'Yellow' }
        Write-Host " $cur " -NoNewline -ForegroundColor Green
        Write-Host "[$($Opcion.Clave)]" -NoNewline -ForegroundColor $colClave
        Write-Host (' ' + $resto) -NoNewline -ForegroundColor Gray
    }
    Write-Host $G.V -ForegroundColor Cyan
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
        $Interfaz
    )
    if (-not $Interfaz) { $Interfaz = Get-PGInterfaz $null }
    $G = Get-PGGlifos $Interfaz.Estilo
    $Opciones = @($Opciones)
    $interactivo = Test-PGInteractivo
    $idx = 0
    if ($script:Ultimo.ContainsKey($Titulo)) { $idx = [math]::Min([int]$script:Ultimo[$Titulo], $Opciones.Count - 1) }

    $dibujar = {
        if ($interactivo) { Clear-Host } else { Write-Host '' }
        Show-PGLogo -Subtitulo $Subtitulo -G $G
        Show-PGBarraEstado -Cliente $Cliente -G $G
        Write-Host ''
        Write-PGBorde -Tipo Arriba -Titulo $Titulo -G $G
    }
    & $dibujar
    for ($i = 0; $i -lt $Opciones.Count; $i++) { Write-PGFilaMenu -Opcion $Opciones[$i] -Seleccionada ($interactivo -and $i -eq $idx) -Encendido $true -G $G }
    Write-PGBorde -Tipo Abajo -G $G
    if ($interactivo) { Write-Host (" $($G.Flechas) MOVE    ENTER = SELECT    NUMBER = SHORTCUT    ESC = EXIT") -ForegroundColor DarkGray }
    # The first option row is computed once everything is drawn: if the window scrolled while drawing (menu taller than the
    # window), a row saved earlier would be stale and the repaint would land one or more rows too low (duplicated options).
    $top = (Get-PGFila) - $Opciones.Count - 2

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
            Write-PGFilaMenu -Opcion $Opciones[$Cual] -Seleccionada $Sel -Encendido $estado.Encendido -G $G
        }
        $tick = { $estado.Encendido = -not $estado.Encendido; & $pintar $idx $true }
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
    finally { Set-PGCursor 0 ($top + $Opciones.Count + 3); Set-PGCursorVisible $true }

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
