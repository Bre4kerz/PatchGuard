#requires -Version 5.1
<#
    PatchGuard - Window. It only draws and asks: the tables and the operations come from PatchGuard.Datos.psm1 and the engine.
    Three PowerShell sessions: this one (the window), a worker that runs one operation at a time, and a reader for what is slow to read
    (files of the servers). The window never waits for them: a timer picks up what they leave in a queue.
#>
$ErrorActionPreference = 'Stop'
$script:Codigo = $PSScriptRoot
$script:S = @{}      # state of the window
$script:C = @{}      # controls by name
$script:Mono = 'Cascadia Mono, Consolas'

#region Start ------------------------------------------------------------------------------

# Can this machine open windows? Server Core and sessions without desktop cannot: they keep the console menus.
function Test-PGVentana {
    try {
        if ([Environment]::OSVersion.Platform -ne 'Win32NT' -or -not [Environment]::UserInteractive) { return $false }
        $t = [string](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue).InstallationType
        if ($t -like '*Core*') { return $false }
        if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { return $false }
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml -ErrorAction Stop
        $true
    }
    catch { $false }
}

function New-PGSesion {
    param([bool]$Trabajador)
    $rs = [runspacefactory]::CreateRunspace(); $rs.ApartmentState = 'MTA'; $rs.ThreadOptions = 'ReuseThread'; $rs.Open()
    # Without $( ): an empty queue would be unrolled into nothing.
    $cola = $null; if ($Trabajador) { $cola = $script:S.Cola }
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript({
        param($Codigo, $Raiz, $Cola, $Control, $Demo)
        $global:ErrorActionPreference = 'Stop'; $global:ProgressPreference = 'SilentlyContinue'
        foreach ($m in 'PatchGuard.psm1', 'PatchGuard.Install.psm1', 'PatchGuard.Requirements.psm1', 'PatchGuard.Datos.psm1') { Import-Module (Join-Path $Codigo $m) -DisableNameChecking -Global }
        if ($Demo) { . (Join-Path $Codigo 'PatchGuard.Demo.ps1'); Enable-PGDemo $Raiz }
        Initialize-PGApp $Raiz
        $global:PGSink = $Cola; $global:PGControl = $Control
    }).AddArgument($script:Codigo).AddArgument($script:S.Raiz).AddArgument($cola).AddArgument($script:S.Control).AddArgument($script:S.Demo)
    [pscustomobject]@{ Rs = $rs; Inicio = $ps; H = $ps.BeginInvoke(); Lista = $false }
}

function Start-PGApp {
    param([string]$Raiz, [switch]$Demo, [int]$Hilos = 10, [string]$Prueba = '')
    # The engine counts on errors stopping what it is doing; a module only inherits this from the session.
    $antes = $global:ErrorActionPreference; $global:ErrorActionPreference = 'Stop'
    $script:S = @{ Raiz = $Raiz; Demo = [bool]$Demo; Hilos = $Hilos; Tab = 'Patching'; Datos = $null; Op = $null; Dlg = $null; Aviso = $null; Vivos = @{}; Descargas = @{}; Ofertas = @{}; Previas = @{}; Tiempos = @{}
        Registro = New-Object Collections.ArrayList; Tablas = @{}; Sel = @{}; Sub = @{}; Filtro = 'all'; Lecturas = New-Object Collections.ArrayList; Leyendo = $null; Bitacoras = @{}; Puntos = @{}; Refrescar = $null; Reg = $null; Prueba = $Prueba
        Cola = (New-Object 'Collections.Concurrent.ConcurrentQueue[object]'); Control = [hashtable]::Synchronized(@{ Parar = $false; Cerrar = $false }) }
    $x = [IO.File]::ReadAllText((Join-Path $script:Codigo 'PatchGuard.App.xaml'))
    $script:W = [Windows.Markup.XamlReader]::Parse($x)
    foreach ($m in [regex]::Matches($x, 'x:Name="(\w+)"')) { $n = $m.Groups[1].Value; $o = $script:W.FindName($n); if ($o) { $script:C[$n] = $o } }
    $script:S.Obrero = New-PGSesion $true
    $script:S.Lector = New-PGSesion $false
    Set-PGTemaApp
    Initialize-PGVista
    $script:Reloj = New-Object Windows.Threading.DispatcherTimer; $script:Reloj.Interval = [timespan]::FromMilliseconds(180)
    $script:Reloj.Add_Tick({ try { Step-PGReloj } catch { Write-PGApunte 'ERROR' "Window: $($_.Exception.Message) [$($_.InvocationInfo.ScriptLineNumber)]" } })
    $script:Reloj.Start()
    $script:W.Dispatcher.Add_UnhandledException({ param($s, $e) $e.Handled = $true; Write-PGApunte 'ERROR' "Window: $($e.Exception.Message)" })
    $script:W.Add_PreviewKeyDown({ param($s, $e) try { Invoke-PGTecla $e } catch { Write-PGApunte 'ERROR' "Key: $($_.Exception.Message) [$($_.InvocationInfo.ScriptLineNumber)]" } })
    $script:W.Add_Closing({ param($s, $e) Stop-PGApp $e })
    Read-PGFondo 'datos' 'Get-PGAppDatos' @() { param($r) Set-PGDatos $r }
    $script:S.Temporal = -not $Demo -and $Raiz -match '(?i)^[A-Z]:\\Users\\TEMP(\.[^\\]+)*\\'
    $script:W.Focusable = $true; $script:W.Add_ContentRendered({ [void]$script:W.Focus() })
    if ($Prueba) { . $Prueba }
    [void]$script:W.ShowDialog()
    $script:Reloj.Stop()
    if ($script:S.Candado) { $script:S.Candado.Dispose() }
    $script:S.Control.Cerrar = $true; $global:ErrorActionPreference = $antes
}

# Windows minimizes the first window of a process that was started minimized (a shortcut, start /min).
function Show-PGAlFrente {
    if (-not $script:W.IsLoaded) { return }
    $script:S.Mostrada = $true
    if ($script:W.WindowState -eq [Windows.WindowState]::Minimized) { $script:W.WindowState = [Windows.WindowState]::Normal }
    [void]$script:W.Activate()
}

function Stop-PGApp {
    param($E)
    if ($script:S.Op -and -not $script:S.Salir) {
        $E.Cancel = $true
        $inst = $script:S.Op.Nombre -in 'instalar', 'continuar', 'rollback', 'reiniciar'
        Show-PGDialogo -Titulo 'Close PatchGuard?' -Cuerpo @(New-PGParrafo @("$($script:S.Op.Titulo) is still running. ", $(if ($inst) { 'What is already being installed or rebooted goes on in the servers. The rest is not started. When you open PatchGuard again, use Verify.' } else { 'It will be cut.' }))) -Botones @(
            @{ Texto = 'Close'; Accion = { $script:S.Salir = $true; $script:S.Control.Parar = $true; $script:S.Control.Cerrar = $true; $script:W.Close() } }
            @{ Texto = 'Keep it open'; Principal = $true; Accion = { Close-PGDialogo } })
    }
}

# Only one PatchGuard at a time can change things from this folder (they share Data\installation.csv).
function Enter-PGExclusivo {
    if ($script:S.Candado) { return $true }
    $f = Join-Path (Join-Path $script:S.Raiz 'Data') 'installing.lock'
    try {
        $script:S.Candado = [IO.File]::Open($f, 'Create', 'Write', 'Read')
        $b = [Text.Encoding]::ASCII.GetBytes("$env:USERNAME since $(Get-Date -Format 'yyyy-MM-dd HH:mm')"); $script:S.Candado.Write($b, 0, $b.Length); $script:S.Candado.Flush()
        $true
    }
    catch {
        $q = ''; try { $fs = [IO.File]::Open($f, 'Open', 'Read', 'ReadWrite'); $sr = New-Object IO.StreamReader $fs; $q = $sr.ReadToEnd(); $sr.Dispose() } catch { }
        Show-PGMensaje 'Another PatchGuard is open' "Another window of this same folder can install$(if ($q) { " ($q)" }). Close it first: two at the same time would mix their records."
        $false
    }
}

#endregion

#region Theme and small pieces ---------------------------------------------------------------

$script:Colores = @{
    Light = @{ Bg = '#fcfcfb'; Panel = '#efefed'; Line = '#dcdcd9'; Ink = '#1d1f1e'; Dim = '#5b605d'; Green = '#0a6b3d'; Btn = '#0a6b3d'; Red = '#ad241c'; Amber = '#855000'; Track = '#c9d3cc'; Sel = '#dfece4'; Hov = '#f3f3f1' }
    Dark  = @{ Bg = '#1a1c1b'; Panel = '#252827'; Line = '#353a37'; Ink = '#e7e9e7'; Dim = '#a6aca8'; Green = '#5fca90'; Btn = '#1c7446'; Red = '#ff9389'; Amber = '#efb152'; Track = '#46524b'; Sel = '#243b2e'; Hov = '#212423' }
}
# Setting Interfaz.Ventana: System (as Windows is), Light or Dark.
function Set-PGTemaApp {
    param([string]$Tema = '')
    if (-not $Tema) { try { $Tema = [string](Get-PGAppConfig).Interfaz.Ventana } catch { } }
    if ($Tema -notin 'Light', 'Dark') {
        $v = $null; try { $v = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction Stop).AppsUseLightTheme } catch { }
        $Tema = if ($v -eq 0) { 'Dark' } else { 'Light' }
    }
    foreach ($k in $script:Colores[$Tema].Keys) { $b = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($script:Colores[$Tema][$k])); $b.Freeze(); $script:W.Resources[$k] = $b.PSObject.BaseObject }
    $script:S.Tema = $Tema
}

# Text by pieces: 'plain', @('b','bold'), @('d','dim'), @('red','text'), @('m','monospace').
function Set-PGTexto {
    param($Bloque, $Piezas)
    # A single piece written as @('b', 'text') arrives unrolled: it is put together again.
    if ($Piezas -is [array] -and $Piezas.Count -eq 2 -and $Piezas[0] -is [string] -and $Piezas[0] -in 'b', 'd', 'm', 'red', 'amber', 'green') { $Piezas = , $Piezas }
    $Bloque.Inlines.Clear()
    foreach ($p in @($Piezas)) {
        if ($null -eq $p -or "$p" -eq '') { continue }
        $r = New-Object Windows.Documents.Run
        if ($p -is [array]) {
            $r.Text = [string]$p[1]
            switch ($p[0]) {
                'b' { $r.FontWeight = 'SemiBold' }
                'd' { $r.SetResourceReference([Windows.Documents.TextElement]::ForegroundProperty, 'Dim') }
                'm' { $r.FontFamily = $script:Mono; $r.FontSize = 12.5 }
                'red' { $r.FontWeight = 'SemiBold'; $r.SetResourceReference([Windows.Documents.TextElement]::ForegroundProperty, 'Red') }
                'amber' { $r.FontWeight = 'SemiBold'; $r.SetResourceReference([Windows.Documents.TextElement]::ForegroundProperty, 'Amber') }
                'green' { $r.FontWeight = 'SemiBold'; $r.SetResourceReference([Windows.Documents.TextElement]::ForegroundProperty, 'Green') }
            }
        }
        else { $r.Text = [string]$p }
        $Bloque.Inlines.Add($r)
    }
}
function New-PGTexto {
    param($Piezas, [string]$Margen = '0', [switch]$Corta, [double]$Tamano = 0)
    $t = New-Object Windows.Controls.TextBlock; $t.VerticalAlignment = 'Center'; $t.Margin = $Margen
    if ($Tamano) { $t.FontSize = $Tamano }
    if ($Corta) { $t.TextTrimming = 'CharacterEllipsis' } else { $t.TextWrapping = 'Wrap' }
    Set-PGTexto $t $Piezas; $t
}
# Paragraphs and subtitles of the dialogs.
function New-PGParrafo { param($Piezas, [string]$Margen = '18,12,18,4') $t = New-PGTexto $Piezas $Margen; $t.VerticalAlignment = 'Top'; $t }
function New-PGSub { param([string]$Texto, [string]$Margen = '18,16,18,4') New-PGTexto (, @('b', $Texto)) $Margen }
function New-PGRaya { $b = New-Object Windows.Controls.Border; $b.Height = 1; $b.SetResourceReference([Windows.Controls.Border]::BackgroundProperty, 'Line'); $b }

function New-PGBoton {
    param([string]$Texto, [scriptblock]$Accion, [switch]$Principal, [string]$Estilo = '', $Dato, [string]$Ayuda = '')
    $b = New-Object Windows.Controls.Button; $b.Content = $Texto; $b.Tag = $Dato
    $b.Style = $script:W.FindResource($(if ($Estilo) { $Estilo } elseif ($Principal) { 'Principal' } else { 'Secundario' }))
    if ($Ayuda) { $b.ToolTip = $Ayuda }
    if ($Accion) { $b.Add_Click($Accion) }
    $b
}
function New-PGMarca { param($Piezas, [bool]$Puesta, [string]$Margen = '18,8,18,8') $c = New-Object Windows.Controls.CheckBox; $c.IsChecked = $Puesta; $c.Margin = $Margen; if ($Piezas) { $c.Content = New-PGTexto $Piezas }; $c }
function New-PGOpcion { param($Piezas, [bool]$Puesta, [string]$Grupo, [string]$Margen = '18,8,18,8') $c = New-Object Windows.Controls.RadioButton; $c.Style = $script:W.FindResource('Opcion'); $c.GroupName = $Grupo; $c.IsChecked = $Puesta; $c.Margin = $Margen; $c.Content = New-PGTexto $Piezas; $c }
function New-PGCampo { param([string]$Texto = '', [double]$Ancho = 0) $c = New-Object Windows.Controls.TextBox; $c.Text = $Texto; if ($Ancho) { $c.Width = $Ancho; $c.HorizontalAlignment = 'Left' }; $c }
function New-PGLista { param($Valores, $Actual) $c = New-Object Windows.Controls.ComboBox; $c.HorizontalAlignment = 'Left'; foreach ($v in @($Valores)) { [void]$c.Items.Add($v) }; $c.SelectedItem = $Actual; if ($c.SelectedIndex -lt 0 -and $c.Items.Count) { $c.SelectedIndex = 0 }; $c }

# Small table: columns by width (number, '*' or 'auto'); each cell, pieces of text or a control.
function New-PGRejilla {
    param($Anchos, $Titulos, $Filas, [string]$Margen = '0', [double]$Alto = 29, [switch]$Plana)
    $g = New-Object Windows.Controls.Grid; $g.Margin = $Margen
    foreach ($a in @($Anchos)) { $c = New-Object Windows.Controls.ColumnDefinition; $c.Width = if ("$a" -match '^([\d.]*)\*$') { New-Object Windows.GridLength ($(if ($Matches[1]) { [double]$Matches[1] } else { 1 })), 'Star' } elseif ($a -eq 'auto') { [Windows.GridLength]::Auto } else { New-Object Windows.GridLength ([double]$a) }; $g.ColumnDefinitions.Add($c) }
    $n = 0
    if ($Titulos) {
        $r = New-Object Windows.Controls.RowDefinition; $r.Height = 33; $g.RowDefinitions.Add($r)
        $b = New-Object Windows.Controls.Border; $b.Style = $script:W.FindResource('Raya'); [Windows.Controls.Grid]::SetColumnSpan($b, @($Anchos).Count); [void]$g.Children.Add($b)
        for ($k = 0; $k -lt @($Titulos).Count; $k++) { $t = New-PGTexto (, @('d', $Titulos[$k])) '16,0,4,0' -Corta; [Windows.Controls.Grid]::SetColumn($t, $k); [void]$g.Children.Add($t) }
        $n = 1
    }
    foreach ($f in @($Filas)) {
        if ($null -eq $f) { continue }
        $r = New-Object Windows.Controls.RowDefinition; $r.MinHeight = $Alto; $r.Height = 'Auto'; $g.RowDefinitions.Add($r)
        $cel = @($f)
        for ($k = 0; $k -lt $cel.Count; $k++) {
            $x = $cel[$k]
            if ($null -eq $x) { continue }
            if ($x -isnot [Windows.UIElement]) { $x = New-PGTexto $x $(if ($Plana) { '16,3,4,3' } else { '16,4,4,4' }) }
            elseif ($x.Margin.Left -eq 0) { $x.Margin = '16,2,4,2' }
            [Windows.Controls.Grid]::SetRow($x, $n); [Windows.Controls.Grid]::SetColumn($x, $k); [void]$g.Children.Add($x)
        }
        $n++
    }
    $g
}

function New-PGRodillo { param($Dentro, [double]$Max = 0) $s = New-Object Windows.Controls.ScrollViewer; $s.VerticalScrollBarVisibility = 'Auto'; $s.Focusable = $false; if ($Max) { $s.MaxHeight = $Max }; $s.Content = $Dentro; $s }

#endregion

#region Tables -------------------------------------------------------------------------------

# Column of a table. Tipo: estado (mark and text, or progress bar), m (monospace), b (bold), enlace.
function New-PGColumna {
    param([string]$Titulo, [string]$Campo, [string]$Ancho, [string]$Tipo = '', [string]$Color = '', [string]$Orden = '')
    $col = { param($C) "<DataTrigger Binding=`"{Binding $C}`" Value=`"red`"><Setter Property=`"Foreground`" Value=`"{DynamicResource Red}`"/><Setter Property=`"FontWeight`" Value=`"SemiBold`"/></DataTrigger><DataTrigger Binding=`"{Binding $C}`" Value=`"amber`"><Setter Property=`"Foreground`" Value=`"{DynamicResource Amber}`"/><Setter Property=`"FontWeight`" Value=`"SemiBold`"/></DataTrigger><DataTrigger Binding=`"{Binding $C}`" Value=`"dim`"><Setter Property=`"Foreground`" Value=`"{DynamicResource Dim}`"/></DataTrigger>" }
    $estilo = if ($Color) { "<TextBlock.Style><Style TargetType=`"TextBlock`"><Setter Property=`"Foreground`" Value=`"{DynamicResource Ink}`"/><Style.Triggers>$(& $col $Color)</Style.Triggers></Style></TextBlock.Style>" } else { '' }
    $fuente = if ($Tipo -match 'm') { 'FontFamily="Cascadia Mono, Consolas" FontSize="12.5"' } else { '' }
    $peso = if ($Tipo -match 'b') { 'FontWeight="SemiBold"' } else { '' }
    $celda = if ($Tipo -eq 'estado') {
        $e = "<TextBlock.Style><Style TargetType=`"TextBlock`"><Setter Property=`"Foreground`" Value=`"{DynamicResource Ink}`"/><Style.Triggers>$(& $col 'Color')</Style.Triggers></Style></TextBlock.Style>"
        "<Grid Margin=`"16,0,14,0`"><DockPanel x:Name=`"p`" Visibility=`"Collapsed`"><TextBlock Text=`"~`" Width=`"16`" FontFamily=`"Cascadia Mono, Consolas`" FontSize=`"12.5`"/><TextBlock DockPanel.Dock=`"Right`" Text=`"{Binding PctTxt}`" Width=`"38`" TextAlignment=`"Right`" FontFamily=`"Cascadia Mono, Consolas`" FontSize=`"12.5`" FontWeight=`"SemiBold`" Foreground=`"{DynamicResource Green}`"/><ProgressBar Height=`"8`" Value=`"{Binding Pct, Mode=OneWay}`"/></DockPanel><StackPanel x:Name=`"t`" Orientation=`"Horizontal`"><TextBlock Text=`"{Binding Marca}`" VerticalAlignment=`"Center`" Width=`"16`" FontFamily=`"Cascadia Mono, Consolas`" FontSize=`"12.5`">$e</TextBlock><TextBlock Text=`"{Binding Texto}`">$e</TextBlock></StackPanel></Grid><DataTemplate.Triggers><DataTrigger Binding=`"{Binding Trabaja}`" Value=`"1`"><Setter TargetName=`"p`" Property=`"Visibility`" Value=`"Visible`"/><Setter TargetName=`"t`" Property=`"Visibility`" Value=`"Collapsed`"/></DataTrigger></DataTemplate.Triggers>"
    }
    elseif ($Tipo -eq 'enlaces') { '<StackPanel Orientation="Horizontal" Margin="16,0,0,0"><Button Style="{DynamicResource Enlace}" Content="HTML" Tag="Html"/><Button Style="{DynamicResource Enlace}" Content="CSV" Tag="Csv"/></StackPanel>' }
    elseif ($Tipo -eq 'enlace') { "<StackPanel Orientation=`"Horizontal`" Margin=`"16,0,0,0`"><Button Style=`"{DynamicResource Enlace}`" Content=`"{Binding $Campo}`" Tag=`"Ruta`"/></StackPanel>" }
    else { "<TextBlock Text=`"{Binding $Campo}`" Margin=`"16,0,4,0`" TextTrimming=`"CharacterEllipsis`" $fuente $peso>$estilo</TextBlock>" }
    [Windows.Markup.XamlReader]::Parse("<DataGridTemplateColumn xmlns=`"http://schemas.microsoft.com/winfx/2006/xaml/presentation`" xmlns:x=`"http://schemas.microsoft.com/winfx/2006/xaml`" Header=`"$Titulo`" Width=`"$Ancho`" SortMemberPath=`"$(if ($Orden) { $Orden } else { $Campo })`" CanUserSort=`"True`"><DataGridTemplateColumn.CellTemplate><DataTemplate>$celda</DataTemplate></DataGridTemplateColumn.CellTemplate></DataGridTemplateColumn>")
}

$script:Columnas = @{
    Patching = @(@('State', 'Texto', '1.5*', 'estado', '', 'SOrden'), @('Server', 'Servidor', '1.0*', 'b'), @('Role', 'Rol', '1.1*'), @('Windows', 'Windows', '1.15*', 'm'), @('Target', 'Objetivo', '0.95*', 'm'), @('Behind', 'Atraso', '0.9*'), @('.NET', 'Net', '1.05*', 'm', 'NetColor'), @('SQL', 'Sql', '1.15*', 'm', 'SqlColor'), @('Exploited', 'Explotadas', '0.8*', 'm', 'ExpColor'), @('Checks', 'Pruebas', '1.0*'))
    Inventory = @(@('State', 'Texto', '1.35*', 'estado', '', 'SOrden'), @('Server', 'Servidor', '0.9*', 'b'), @('System', 'Sistema', '1.15*'), @('Build', 'Build', '1.05*', 'm'), @('Roles', 'Rol', '1.4*'), @('.NET', 'Net', '1.0*', '', 'NetColor'), @('SQL', 'Sql', '1.0*', '', 'SqlColor'), @('Last boot', 'Arranque', '0.9*', '', '', 'ArranqueOrden'), @('Reboot', 'Reinicio', '0.75*', '', 'ReinicioColor'), @('Access', 'Acceso', '1.3*', '', 'AccesoColor'))
    Explotadas = @(@('CVE', 'CVE', '1.3*', 'm', 'CveColor'), @('CVSS', 'CVSS', '0.6*'), @('What it is', 'Que', '2.7*'), @('CISA list', 'Kev', '0.8*'), @('Fixed by', 'KB', '1.8*', 'm'), @('Open on', 'Donde', '1.9*'))
    Vigiladas = @(@('CVE', 'CVE', '1.3*', 'mb'), @('Priority', 'Prioridad', '0.85*', '', '', 'Orden'), @('Component', 'Componente', '2.4*'), @('Roles', 'Rol', '1.1*'), @('Apply', 'Aplica', '0.65*'), @('Pending', 'Falta', '0.7*', '', 'FaltaColor'), @('Review', 'Duda', '0.65*'), @('Result', 'Resultado', '1.5*', '', 'Color'))
    Packages = @(@('State', 'Texto', '1.4*', 'estado'), @('KB', 'KB', '1.0*', 'mb'), @('For', 'Para', '2.1*'), @('Servers', 'Servidores', '2.6*'), @('Size', 'MB', '0.9*', 'm'), @('SHA256', 'SHA', '1.0*', 'm'))
    Reportes = @(@('Date', 'Fecha', '1.5*', 'b', '', 'FechaOrden'), @('Servers', 'Total', '0.8*'), @('Exposed', 'Exp', '0.8*', '', 'ExpColor'), @('Behind', 'Atras', '0.8*'), @('To finish', 'Fin', '0.8*', '', 'FinColor'), @('Up to date', 'Ok', '0.9*'), @('No support', 'Sin', '0.9*'), @('No access', 'NoAcc', '0.9*'), @('Files', 'Html', '1.2*', 'enlaces'), @('Sent to', 'Enviado', '1.7*', '', 'EnviadoColor'))
    Archivos = @(@('File', 'Archivo', '1.5*', 'b'), @('Date', 'Fecha', '1.0*'), @('What it has', 'Que', '3.2*'), @('Open', 'Abrir', '0.9*', 'enlace'))
    Local = @(@('State', 'Texto', '1.2*', 'estado', '', 'Orden'), @('Check', 'Prueba', '2.4*', 'b'), @('Detail', 'Detalle', '5*'))
    Servidores = @(@('State', 'Texto', '1.2*', 'estado', '', 'Orden'), @('Server', 'Servidor', '1.0*', 'b'), @('Name', 'Nombre', '0.9*', '', 'NombreColor'), @('Port 445', 'P445', '0.8*', '', 'P445Color'), @('Registry', 'Reg', '1.2*', '', 'RegColor'), @('Writes in C$', 'C', '0.95*', '', 'CColor'), @('Tasks', 'Tareas', '0.8*', '', 'TareasColor'), @('Space', 'Espacio', '0.8*'), @('How to fix it', 'Arreglo', '3.0*'))
}
$script:Claves = @{ Patching = 'Servidor'; Inventory = 'Servidor'; Explotadas = 'CVE'; Vigiladas = 'CVE'; Packages = 'KB'; Reportes = 'Html'; Archivos = 'Archivo'; Local = 'Prueba'; Servidores = 'Servidor' }
$script:Numericas = 'Pct', 'SOrden', 'GOrden', 'Orden'

# Puts the rows in a table, keeping the chosen row, the order and what was being searched.
function Set-PGTabla {
    param([string]$Nombre, $Filas, [string]$Orden = '')
    $g = $script:C["T_$Nombre"]; $filas = @($Filas | Where-Object { $_ })
    $campos = New-Object Collections.ArrayList
    foreach ($c in $script:Columnas[$Nombre]) { foreach ($k in 1, 4, 5) { if ($c.Count -gt $k -and $c[$k] -and -not $campos.Contains($c[$k])) { [void]$campos.Add($c[$k]) } } }
    # An empty table also needs the columns that the order, the filters and the groups use.
    foreach ($k in @('Marca', 'Texto', 'Color', 'Trabaja', 'Pct', 'PctTxt', 'Est', 'Grupo', 'GNota', 'Servidor') + @([regex]::Matches($Orden, '\[(\w+)\]') | ForEach-Object { $_.Groups[1].Value })) { if (-not $campos.Contains($k)) { [void]$campos.Add($k) } }
    if ($filas.Count) { foreach ($p in $filas[0].PSObject.Properties) { if (-not $campos.Contains($p.Name)) { [void]$campos.Add($p.Name) } } }
    $dt = New-Object Data.DataTable $Nombre
    foreach ($k in $campos) { [void]$dt.Columns.Add($k, $(if ($script:Numericas -contains $k) { [int] } else { [string] })) }
    [void]$dt.Columns.Add('Busca', [string])
    foreach ($f in $filas) {
        $r = $dt.NewRow(); $b = @()
        foreach ($p in $f.PSObject.Properties) { if ($dt.Columns.Contains($p.Name) -and $null -ne $p.Value) { $r[$p.Name] = if ($script:Numericas -contains $p.Name) { [int]$p.Value } else { [string]$p.Value }; if ($p.Name -notmatch 'Color|Orden|Pct|Marca|Trabaja|Html|Csv|Ruta|Archivo$') { $b += [string]$p.Value } } }
        $r['Busca'] = ($b -join ' ').ToLower(); [void]$dt.Rows.Add($r)
    }
    $clave = $script:Claves[$Nombre]; $antes = $script:S.Sel[$Nombre]
    $ord = $script:S["Orden_$Nombre"]; if (-not $ord) { $ord = $Orden }
    $dv = $dt.DefaultView; $dv.Sort = $ord
    $script:S.Tablas[$Nombre] = $dt
    $rod = $null; if ($g.Items.Count) { $rod = Get-PGRodilloDe $g }
    $pos = if ($rod) { $rod.VerticalOffset } else { 0 }
    $script:S.Llenando = $true
    try {
        if ($Nombre -eq 'Patching') { $v = [Windows.Data.BindingListCollectionView]::new($dv); $v.GroupDescriptions.Add((New-Object Windows.Data.PropertyGroupDescription 'Grupo')); $g.ItemsSource = $v } else { $g.ItemsSource = $dv }
        Set-PGFiltro $Nombre
        $i = -1
        if ($antes) { $k = 0; foreach ($x in $g.Items) { if ($x[$clave] -eq $antes) { $i = $k; break }; $k++ } }
        if ($i -lt 0 -and $g.Items.Count) { $i = 0 }
        $g.SelectedIndex = $i
    }
    finally { $script:S.Llenando = $false }
    $script:S.Sel[$Nombre] = if ($g.SelectedItem) { [string]$g.SelectedItem[$clave] } else { $null }
    if ($pos -gt 0) { $g.UpdateLayout(); $rod = Get-PGRodilloDe $g; if ($rod) { $rod.ScrollToVerticalOffset($pos) } }
}
function Get-PGRodilloDe { param($O) for ($i = 0; $i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($O); $i++) { $h = [Windows.Media.VisualTreeHelper]::GetChild($O, $i); if ($h -is [Windows.Controls.ScrollViewer]) { return $h }; $r = Get-PGRodilloDe $h; if ($r) { return $r } }; $null }

function Set-PGFiltro {
    param([string]$Nombre)
    $dt = $script:S.Tablas[$Nombre]; if (-not $dt) { return }
    $c = @(); $q = ([string]$script:C.Buscar.Text).Trim().ToLower()
    if ($q) { $c += "Busca LIKE '%$(($q -replace "'", "''") -replace '([\[\]*%])', '[$1]')%'" }
    if ($Nombre -eq 'Inventory' -and $script:S.Filtro -ne 'all') { $c += "Est IN ('$(($script:Filtros | Where-Object { $_[0] -eq $script:S.Filtro })[2] -join "','")')" }
    $f = $c -join ' AND '
    if ($dt.DefaultView.RowFilter -ne $f) { $dt.DefaultView.RowFilter = $f }
}

function Get-PGElegida { param([string]$Nombre) $g = $script:C["T_$Nombre"]; if ($g.SelectedItem) { $g.SelectedItem } else { $null } }

$script:Filtros = @(@('all', 'All', @()), @('exposed', 'Exposed', @('exposed')), @('working', 'Installing', @('installing', 'copying', 'rebooting', 'noanswer')), @('finish', 'To finish', @('reboot', 'verify', 'continue', 'services', 'failed')), @('outdated', 'Outdated', @('outdated', 'rolledback')), @('ok', 'Up to date', @('ok', 'verified')), @('unsupported', 'No support', @('unsupported')), @('noaccess', 'No access', @('noaccess', 'review')))

#endregion

#region Layout: tabs, toolbar, keys ------------------------------------------------------------

$script:Pestanas = 'Patching', 'Inventory', 'Vulnerabilities', 'Packages', 'Reports', 'Requirements'
# text, key, action, help. '-' = separator.
$script:Barras = @{
    Patching = @(@('Analyze', '1', 'analizar', 'Updates the vulnerabilities, reads the servers, writes the report and creates the plan'), @('Rings', '2', 'anillos', 'Which servers go first, and which ones are approved'), @('Check offer', '3', 'oferta', 'Asks each server if it is offered its patches. It does not install'), @('Download', '4', 'descargar', 'Brings the packages of the plan to this machine. It does not install'), '-',
        @('Install ring', '5', 'instalar'), @('Install manual', '6', 'manual', 'DC, SQL, Hyper-V and clusters, with a backup'), @('Verify', '7', 'verificar', 'After the reboot: build, services and checks'), '-', @('Reboot', 'T', 'reiniciar', 'Now, on a date, or cancel a scheduled one'), @('Roll back', 'R', 'rollback', 'Uninstalls what PatchGuard installed'), @('Set aside', 'D', 'diferir', 'Servers that failed, so the next ring can go on'), @('Restore Windows Update', '9', 'restaurarwu', 'If a server was left with its updates paused'))
    Inventory = @(@('Read inventory', 'I', 'inventario'), @('Read only this server', '', 'leeruno'), '-', @('Add server', '', 'agregar', 'One that is not in Active Directory'), @('Exclude', '', 'excluir', 'PatchGuard stops looking at it'), '-', @('Check access', 'C', 'acceso'), @('Export CSV', '', 'exportar'))
    Vulnerabilities = @(@('Update from Microsoft and CISA', 'U', 'fuentes'), @('Download again', '', 'fuentesforzar', 'Even what was already downloaded'), '-', @('Edit watch list', '', 'vigilancia', 'Opens vigilancia.json'), @('Export CSV', '', 'exportar'))
    Packages = @(@('Download', '4', 'descargar'), @('Stop', '', 'parar'), '-', @('Check offer', '3', 'oferta'), @('Import a file', '', 'importar', 'A .msu, .cab or .exe that you downloaded on another machine'), @('Open folder', '', 'carpetapaquetes'))
    Reports = @(@('Generate report', '3', 'reporte', 'With the last inventory'), @('Update, read and generate', 'A', 'reportetodo'), '-', @('Open', '', 'abrirreporte'), @('Open folder', '', 'carpetareportes'), @('Send by email', '', 'correo'), @('Delete', '', 'borrarreporte'))
    Requirements = @(@('Check', 'C', 'requisitos', 'This machine and all the servers'), @('Check only this machine', '', 'requisitoslocal'), @('Check a server', '', 'requisitosuno'), '-', @('Repair', '', 'reparar'), @('Open by policy', '', 'politica', 'For the servers with port 445 closed that cannot be opened from here'), @('Open now', '', 'abrirya', 'Opens port 445 without waiting: Remote Desktop, the antivirus console or the Hyper-V host'), @('Close firewall', '', 'cerrarfirewall', 'Leaves the firewall of the servers as it was before PatchGuard opened it'), @('Edit settings', '', 'ajustes'), @('Export CSV', '', 'exportar'))
}

function Initialize-PGVista {
    foreach ($t in $script:Pestanas) {
        $r = New-Object Windows.Controls.RadioButton; $r.Content = $t; $r.Tag = $t; $r.GroupName = 'pestanas'; $r.Style = $script:W.FindResource('Pestana')
        $r.Add_Checked({ param($s, $e) Set-PGPestana ([string]$s.Tag) }); [void]$script:C.Pestanas.Children.Add($r)
    }
    foreach ($n in $script:Columnas.Keys) {
        $g = $script:C["T_$n"]; $g.Tag = $n
        foreach ($c in $script:Columnas[$n]) { $a = @($c) + @('', '', '', ''); $g.Columns.Add((New-PGColumna $a[0] $a[1] $a[2] $a[3] $a[4] $a[5])) }
        $g.Add_SelectionChanged({ param($s, $e) if (-not $script:S.Llenando -and $s.SelectedItem) { $script:S.Sel[$s.Tag] = [string]$s.SelectedItem[$script:Claves[$s.Tag]]; Set-PGFoco $s.Tag; Show-PGDetalle } })
        $g.Add_Sorting({ param($s, $e) $e.Handled = $true; Set-PGOrden $s $e.Column })
        $g.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler] { param($s, $e) if ($e.OriginalSource -is [Windows.Controls.Button]) { Open-PGEnlace $e.OriginalSource } })
        $g.Add_MouseDoubleClick({ param($s, $e) if ($s.SelectedItem -and $s.Tag -eq 'Reportes') { Invoke-PGAccion 'abrirreporte' } })
    }
    foreach ($f in $script:Filtros) {
        $r = New-Object Windows.Controls.RadioButton; $r.Tag = $f[0]; $r.GroupName = 'filtros'; $r.Style = $script:W.FindResource('Filtro'); $r.IsChecked = $f[0] -eq 'all'
        $r.Add_Checked({ param($s, $e) $script:S.Filtro = [string]$s.Tag; Set-PGFiltro 'Inventory' }); [void]$script:C.Filtros.Children.Add($r)
    }
    [void]$script:C.Origen.Children.Add((New-PGTexto (, @('b', 'Servers take their patches from'))))
    $a = New-PGOpcion @('This machine ', @('d', 'sent over the network, no internet needed')) $false 'origen' '28,0,0,0'; $a.Tag = 'Packages'
    $b = New-PGOpcion @('Windows Update or WSUS ', @('d', 'each server downloads its own')) $false 'origen' '28,0,0,0'; $b.Tag = 'Server'
    foreach ($o in $a, $b) { $o.Add_Click({ param($s, $e) Set-PGAppConfig @{ 'Instalacion.Origen' = [string]$s.Tag }; Update-PGDatos }); [void]$script:C.Origen.Children.Add($o) }
    $script:C.Buscar.Add_TextChanged({ foreach ($n in $script:Columnas.Keys) { Set-PGFiltro $n } })
    $script:C.LineaReloj.Text = ''
    try { $script:W.Icon = New-PGIcono } catch { }
    if ($script:S.Demo) { $script:W.Title = 'PatchGuard (demo: invented servers)' }
    $script:C.Pestanas.Children[0].IsChecked = $true
}

function New-PGIcono {
    $v = New-Object Windows.Media.DrawingVisual; $d = $v.RenderOpen()
    $d.PushTransform((New-Object Windows.Media.ScaleTransform 2.6667, 2.6667))
    $verde = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#0a6b3d'))
    $d.DrawGeometry($verde, $null, [Windows.Media.Geometry]::Parse('M12,1 L21,4.4 V11 C21,16.8 17.3,21.3 12,23.3 C6.7,21.3 3,16.8 3,11 V4.4 Z'))
    $d.DrawGeometry($null, (New-Object Windows.Media.Pen ([Windows.Media.Brushes]::White), 2.4), [Windows.Media.Geometry]::Parse('M7.8,11.8 L10.9,14.9 L16.4,8.9'))
    $d.Pop(); $d.Close()
    $b = New-Object Windows.Media.Imaging.RenderTargetBitmap 64, 64, 96, 96, ([Windows.Media.PixelFormats]::Pbgra32); $b.Render($v); $b.Freeze(); $b
}

function Set-PGPestana {
    param([string]$Nombre)
    $script:S.Tab = $Nombre
    foreach ($t in $script:Pestanas) { $script:C["V_$t"].Visibility = if ($t -eq $Nombre) { 'Visible' } else { 'Collapsed' } }
    $h = $script:C.Herramientas; $h.Children.Clear()
    foreach ($b in $script:Barras[$Nombre]) {
        if ($b -eq '-') { $l = New-Object Windows.Controls.Border; $l.Width = 1; $l.Height = 18; $l.Margin = '9,0'; $l.SetResourceReference([Windows.Controls.Border]::BackgroundProperty, 'Line'); [void]$h.Children.Add($l); continue }
        $x = New-Object Windows.Controls.Button; $x.Style = $script:W.FindResource('Tool'); $x.Tag = $b[2]; $x.Content = New-PGTexto @($b[0], $(if ($b[1]) { , @('d', '  ') }), $(if ($b[1]) { , @('m', $b[1]) })); if ($b.Count -gt 3) { $x.ToolTip = $b[3] }
        if ($b[1]) { $x.Content = New-PGTexto @($b[0], '  ', @('m', $b[1])); $x.Content.Inlines.LastInline.SetResourceReference([Windows.Documents.TextElement]::ForegroundProperty, 'Dim') } else { $x.Content = $b[0] }
        $x.Add_Click({ param($s, $e) Invoke-PGAccion ([string]$s.Tag) }); [void]$h.Children.Add($x)
    }
    Update-PGBotones; Update-PGLinea; Show-PGDetalle
}
function Set-PGIrA { param([string]$Nombre) $i = [array]::IndexOf($script:Pestanas, $Nombre); $script:C.Pestanas.Children[$i].IsChecked = $true }

function Set-PGOrden {
    param($Tabla, $Columna)
    $n = $Tabla.Tag; $dir = if ($Columna.SortDirection -eq 'Ascending') { 'Descending' } else { 'Ascending' }
    foreach ($c in $Tabla.Columns) { $c.SortDirection = $null }
    $Columna.SortDirection = $dir
    $o = "[$($Columna.SortMemberPath)] $(if ($dir -eq 'Ascending') { 'ASC' } else { 'DESC' })"
    if ($n -eq 'Patching') { $o = "[GOrden] ASC, $o" }
    $script:S["Orden_$n"] = $o; $script:S.Tablas[$n].DefaultView.Sort = $o
}

function Open-PGEnlace {
    param($Boton)
    $f = $Boton.DataContext; $r = try { [string]$f[[string]$Boton.Tag] } catch { '' }
    if ($r -and (Test-Path -LiteralPath $r)) { Open-PGRuta $r } elseif ($r -or $Boton.Tag -eq 'Csv') { Set-PGAviso 'amber' 'That file is not there any more.' '' }
}
function Open-PGRuta { param([string]$Ruta) if ($script:S.Prueba) { $script:S.Abierto = $Ruta; return }; try { if ($Ruta -like '*.json') { Start-Process notepad.exe -ArgumentList "`"$Ruta`"" } else { Start-Process -FilePath $Ruta } } catch { Show-PGMensaje 'It could not be opened' "$Ruta`n$($_.Exception.Message)" } }

function Invoke-PGTecla {
    param($E)
    $k = [string]$E.Key
    if ($script:S.Dlg) { if ($k -eq 'Escape' -and -not $script:S.Dlg.Firme) { $E.Handled = $true; Close-PGDialogo -Cancelado }; return }
    $mod = [int][Windows.Input.Keyboard]::Modifiers   # by number: compared with the name, 'None' is never equal
    if ($k -eq 'F' -and $mod -eq 2) { $E.Handled = $true; [void]$script:C.Buscar.Focus(); $script:C.Buscar.SelectAll(); return }
    if ($k -eq 'F5') { $E.Handled = $true; Update-PGDatos; return }
    if ([Windows.Input.Keyboard]::FocusedElement -is [Windows.Controls.TextBox]) { if ($k -eq 'Escape') { $script:C.Buscar.Text = ''; [void]$script:W.Focus() }; return }
    if ($mod) { return }
    $t = $k -replace '^(D|NumPad)(\d)$', '$2'
    foreach ($b in $script:Barras[$script:S.Tab]) { if ($b -ne '-' -and $b[1] -and $b[1] -eq $t) { $E.Handled = $true; Invoke-PGAccion $b[2]; return } }
}

# Which buttons make sense now. The reason goes in the help of the button.
function Update-PGBotones {
    $d = $script:S.Datos; $op = [bool]$script:S.Op
    foreach ($b in $script:C.Herramientas.Children) {
        if ($b -isnot [Windows.Controls.Button]) { continue }
        $a = [string]$b.Tag; $si = $true
        if ($a -eq 'parar') { $si = $op } elseif ($a -notin 'exportar', 'vigilancia', 'carpetapaquetes', 'carpetareportes', 'abrirreporte', 'borrarreporte', 'ajustes', 'excluir', 'agregar', 'importar') { $si = -not $op }
        if (-not $d) { $si = $false }
        elseif ($a -in 'anillos', 'oferta', 'descargar', 'instalar', 'manual', 'diferir' -and -not $d.Plan) { $si = $false }
        elseif ($a -in 'leeruno', 'excluir' -and -not $script:S.Sel.Inventory) { $si = $false }
        elseif ($a -in 'abrirreporte', 'correo', 'borrarreporte' -and -not $script:S.Sel.Reportes) { $si = $false }
        elseif ($a -eq 'reparar' -and $si) { $si = [bool]@(Get-PGReparables).Count }
        elseif ($a -in 'politica', 'abrirya' -and $si) { $si = [bool]@(Get-PGCerrados445).Count }
        elseif ($a -eq 'cerrarfirewall' -and $si) { $si = [bool](@(Get-PGFirewallAbiertos).Count -or (Get-PGGpo)) }
        $b.IsEnabled = $si
    }
}

#endregion

#region Data -> screen -------------------------------------------------------------------------

function Update-PGDatos { Read-PGFondo 'datos' 'Get-PGAppDatos' @() { param($r) Set-PGDatos $r } }

function Set-PGDatos {
    param($D)
    if (-not $D) { return }
    $script:S.Datos = $D
    # What is being read or installed right now is not lost when the tables are filled again.
    $fp = @(Get-PGAppPatching $D); foreach ($f in $fp) { $f | Add-Member -NotePropertyName ExpColor -NotePropertyValue 'red' }
    Set-PGTabla 'Patching' $fp '[GOrden] ASC, [SOrden] ASC, [Servidor] ASC'
    $fi = @(Get-PGAppInventario $D); foreach ($f in $fi) { $f | Add-Member -NotePropertyName ReinicioColor -NotePropertyValue 'amber' }
    Set-PGTabla 'Inventory' $fi '[SOrden] ASC, [Servidor] ASC'
    $fe = @(Get-PGAppExplotadas $D); foreach ($f in $fe) { $f | Add-Member -NotePropertyName CveColor -NotePropertyValue 'red' }
    Set-PGTabla 'Explotadas' $fe ''
    $script:S.Vigiladas = @(Get-PGAppVigilancia $D); Set-PGTabla 'Vigiladas' $script:S.Vigiladas ''
    Set-PGTabla 'Packages' @(Get-PGAppPaquetes $D) ''
    Set-PGTabla 'Reportes' @(Get-PGAppReportes) ''
    Set-PGTabla 'Archivos' @(Get-PGAppArchivos $D) ''
    $q = Get-PGAppRequisitos; $script:S.Requisitos = $q
    Set-PGTabla 'Local' $q.Local ''; Set-PGTabla 'Servidores' $q.Servidores ''
    foreach ($k in @($script:S.Vivos.Keys)) { Set-PGFilaViva $script:S.Vivos[$k] }

    $nE = @($fe).Count
    Set-PGTexto $script:C.H_Explotadas @(@('b', 'Being exploited'), '  ', @('d', $(if (-not $D.Analisis) { 'analyze first' } elseif ($nE) { 'open on your servers' } elseif (-not $D.Analisis.HayMsrc) { 'not known: the bulletins are not downloaded' } else { 'none open on the servers that were read' })))
    Set-PGTexto $script:C.H_Vigiladas @(@('b', 'Watch list'), '  ', @('d', "$(@($script:S.Vigiladas).Count) vulnerabilities you follow by role"))
    Set-PGTexto $script:C.H_Reportes @(@('b', 'Status reports'), '  ', @('d', [string]$D.Config.Cliente))
    Set-PGTexto $script:C.H_Archivos @(@('b', 'Other files'), '  ', @('d', 'the latest of each kind'))
    Set-PGTexto $script:C.H_Local @(@('b', 'This machine'), '  ', @('d', $D.Maquina))
    $mal = @($q.Servidores | Where-Object { $_.Orden -lt 2 }).Count
    Set-PGTexto $script:C.H_Servidores @(@('b', 'Servers'), '  ', @('d', $(if (@($q.Servidores).Count) { "$(@($q.Servidores).Count) checked, $(if ($mal) { "$mal with problems" } else { 'all correct' })" } else { 'not checked yet' })))
    $vacio = { param($N, $T, $Txt) $a = $script:C["A_$N"]; $a.Text = $Txt; $hay = $script:S.Tablas[$T].Rows.Count -gt 0; $a.Visibility = if ($hay) { 'Collapsed' } else { 'Visible' }; $script:C["T_$T"].Visibility = if ($hay) { 'Visible' } else { 'Hidden' } }
    & $vacio 'Patching' 'Patching' "There is nothing here yet.`nAnalyze reads your servers, compares them with the Microsoft and CISA data and creates the plan. It does not install anything."
    & $vacio 'Inventory' 'Inventory' "No server has been read yet.`nUse Read inventory. Outside a domain, add the servers first."
    & $vacio 'Packages' 'Packages' "There is no plan, so no package is needed."
    & $vacio 'Reports' 'Reportes' "No reports yet."
    & $vacio 'Requirements' 'Local' "Nothing has been checked yet.`nUse Check to see if this machine and the servers have what PatchGuard needs."
    & $vacio 'Servidores' 'Servidores' $(if ($script:S.Tablas.Local.Rows.Count) { 'Only this machine was checked. Use Check to include the servers.' } else { '' })
    foreach ($o in $script:C.Origen.Children) { if ($o -is [Windows.Controls.RadioButton]) { $o.IsChecked = ($o.Tag -eq 'Packages') -eq ($D.Config.Instalacion.Origen -eq 'Packages') } }
    Update-PGContadores; Update-PGPie; Update-PGBotones; Update-PGLinea; Show-PGDetalle
    if ($script:S.Temporal -and -not $script:S.Op) { $script:S.Temporal = $false; Show-PGDlgMudar }
}

function Update-PGContadores {
    $dt = $script:S.Tablas.Inventory; if (-not $dt) { return }
    foreach ($r in $script:C.Filtros.Children) {
        $f = @($script:Filtros | Where-Object { $_[0] -eq $r.Tag })[0]
        $n = if ($r.Tag -eq 'all') { $dt.Rows.Count } else { @($dt.Rows | Where-Object { $f[2] -contains $_['Est'] }).Count }
        $c = if (-not $n) { 'd' } else { @{ exposed = 'red'; working = 'green'; finish = 'amber'; unsupported = 'amber' }[[string]$r.Tag] }; if (-not $c) { $c = 'd' }
        $r.Content = New-PGTexto @("$($f[1])  ", @($c, "$n"))
    }
}

function Update-PGPie {
    $d = $script:S.Datos; $p = $script:C.Pie; $p.Children.Clear()
    $x = @()
    if ($d.Analisis) { $n = @($d.Analisis.Servidores).Count; $e = @($script:S.Tablas.Inventory.Rows | Where-Object { $_['Est'] -eq 'exposed' }).Count; $x += "$n server$(if ($n -ne 1) { 's' }), $(if ($e) { "$e exposed" } else { 'none exposed' })" }
    $x += if ($d.Dominio) { "$($d.Dominio) from $($d.Maquina)" } else { "$($d.Maquina), without a domain" }
    if ($d.Analisis) { $x += "Read $((Format-PGAppFecha $d.Analisis.Inventario -Hora) -creplace '^T', 't' -creplace '^Y', 'y')"; if ($d.Analisis.MesDatos) { $x += "Bulletins up to $(([datetime]$d.Analisis.MesDatos).ToString('MMMM yyyy', [Globalization.CultureInfo]::GetCultureInfo('en-US')))" } }
    foreach ($t in $x) { [void]$p.Children.Add((New-PGTexto (, @('d', $t)) '0,0,26,0')) }
}

# Row of a server that is being worked on: bar and percentage, in the two tables.
function Set-PGFilaViva {
    param($V)
    $cod = switch ($V.Estado) { 'IN PROGRESS' { 'installing' } 'COPYING' { 'copying' } 'REBOOTING' { 'rebooting' } 'REBOOT' { 'reboot' } 'PRE-REBOOT' { 'reboot' } 'OK' { 'verify' } 'BACK' { 'verify' } 'NOT BACK' { 'failed' } default { 'failed' } }
    $e = Get-PGAppEstado $cod
    foreach ($n in 'Patching', 'Inventory') {
        $dt = $script:S.Tablas[$n]; if (-not $dt) { continue }
        foreach ($r in $dt.Rows) {
            if ($r['Servidor'] -ne $V.Servidor) { continue }
            $p = $cod -in 'installing', 'copying' -and $null -ne $V.Pct
            $txt = if ($cod -eq 'rebooting') { [string]$V.Mensaje } elseif ($cod -eq 'installing' -and -not $p) { 'Preparing' } else { $e.Texto }
            if ($V.Rollback -and $cod -eq 'installing') { $txt = 'Rolling back' }
            $nuevo = @{ Est = $cod; Marca = $e.Marca; Texto = $txt; Color = $e.Color; Trabaja = $(if ($p) { '1' } else { '' }); Pct = [int]$V.Pct; PctTxt = "$([int]$V.Pct)%" }
            foreach ($k in $nuevo.Keys) { if ("$($r[$k])" -ne "$($nuevo[$k])") { $r[$k] = $nuevo[$k] } }
        }
    }
}

#endregion

#region The line that says what comes next --------------------------------------------------------

function Set-PGAviso { param([string]$Color, [string]$Fuerte, [string]$Texto, $Botones) $script:S.Aviso = @{ Color = $Color; Fuerte = $Fuerte; Texto = $Texto; Botones = @($Botones | Where-Object { $_ }) }; Update-PGLinea }

# Servers whose last installation did not start because of something that PatchGuard can fix by itself.
function Get-PGArreglables {
    foreach ($f in @($script:S.Tablas.Patching.Rows | Where-Object { $_['Est'] -eq 'failed' })) {
        $q = if ($f['Nota'] -like '*firewall of the server blocks*' -or $f['Nota'] -like '*schtasks /Create*/ST is earlier*') { 'Firewall' } elseif ($f['Nota'] -like 'Not enough space*') { 'Espacio' } else { continue }
        $r = Get-PGReg $f['Servidor']; [pscustomobject]@{ Servidor = [string]$f['Servidor']; DNS = $(if ($r -and $r.DNS) { [string]$r.DNS } else { [string]$f['DNS'] }); Que = $q; Origen = $(if ($r) { [string]$r.Origen } else { '' }) }
    }
}

function Get-PGSiguiente {
    $d = $script:S.Datos
    if (-not $d) { return @{ Fuerte = 'Opening...'; Texto = ''; Botones = @() } }
    $f = @($script:S.Tablas.Patching.Rows)
    $de = { param($E) @($f | Where-Object { $_['Est'] -in $E } | ForEach-Object { $_['Servidor'] }) }
    $s = { param($L, $Uno, $Varios) if (@($L).Count -eq 1) { $Uno } else { $Varios } }
    if (-not $d.Analisis -and -not $f.Count) { return @{ Fuerte = 'Start with an analysis.'; Texto = 'It reads the servers and says what is missing. It does not change anything on them.'; Botones = @(, @('Analyze', 'analizar', $true)) } }
    $x = & $de @('services'); if ($x.Count) { return @{ Fuerte = "$(Format-PGAppLista $x 3) $(& $s $x 'has' 'have') something that no longer works."; Texto = 'The patch is in, but a service or a check changed.'; Botones = @(, @('Review', 'revisar', $true)) } }
    $x = & $de @('reboot'); if ($x.Count) { $pr = @($d.Reinicios | Where-Object { $x -contains $_.Servidor }); return @{ Fuerte = "$(Format-PGAppLista $x 3) need$(& $s $x 's' '') a reboot."; Texto = $(if ($pr.Count -eq $x.Count) { "Scheduled for $(@($pr | ForEach-Object { $_.Fecha } | Sort-Object)[0])$(if (@($pr | ForEach-Object { $_.Fecha } | Select-Object -Unique).Count -gt 1) { ' and later' }) (time of the server)." } elseif (-not @($x | Where-Object { $u = Get-PGReg $_; -not $u -or $u.Origen -ne 'Rollback' }).Count) { 'The roll back ends with it.' } else { 'The patch does not protect until then, and the next ring waits.' }); Botones = @(@('Reboot now', 'reiniciar', $true), @('Schedule', 'programar', $false)) } }
    $x = & $de @('noanswer'); if ($x.Count) { return @{ Fuerte = "$(Format-PGAppLista $x 3) $(& $s $x 'was' 'were') still installing the last time."; Texto = 'Verify asks how it ended.'; Botones = @(, @('Verify', 'verificar', $true)) } }
    $x = & $de @('continue'); if ($x.Count) { return @{ Fuerte = "$(Format-PGAppLista $x 3) $(& $s $x 'is' 'are') ready for the next patch."; Texto = 'The first one needed a reboot before going on.'; Botones = @(, @('Continue', 'continuar', $true)) } }
    $x = & $de @('verify'); if ($x.Count) { return @{ Fuerte = "$(Format-PGAppLista $x 3) can be verified."; Texto = 'Compares the build, the services and the checks with those from before.'; Botones = @(, @('Verify', 'verificar', $true)) } }
    $x = @(Get-PGArreglables); if ($x.Count) { $nx = @($x | ForEach-Object { $_.Servidor }); return @{ Fuerte = "$(Format-PGAppLista $nx 3) could not be installed."; Texto = "$(if (@($x | Where-Object { $_.Que -eq 'Firewall' }).Count) { 'The firewall is closed' })$(if (@($x | Select-Object -ExpandProperty Que -Unique).Count -gt 1) { ' or ' })$(if (@($x | Where-Object { $_.Que -eq 'Espacio' }).Count) { 'There is not enough space' }). PatchGuard can fix it." -creplace ' or There', ' or there'; Botones = @(@('Fix and install', 'arreglar', $true), @('Set aside', 'diferir', $false)) } }
    $x = & $de @('failed'); if ($x.Count) { return @{ Fuerte = "$(Format-PGAppLista $x 3) failed."; Texto = 'The reason is in its detail. Install it again, or set it aside so the next ring can go on.'; Botones = @(@('Install again', 'instalar', $true), @('Set aside', 'diferir', $false)) } }
    $p = @($f | Where-Object { $_['Anillo'] -and $_['Est'] -notin 'verified', 'ok', 'rolledback' })
    $x = @($p | Where-Object { $_['Anillo'] -notin 'MANUAL', 'DEFERRED', 'OPEN' -and -not $_['Aprobado'] })
    if ($x.Count) { return @{ Fuerte = "$($x.Count) server$(if ($x.Count -ne 1) { 's' }) $(if ($x.Count -eq 1) { 'has' } else { 'have' }) no approval."; Texto = 'Choose who goes first. PatchGuard proposes the rings by risk.'; Botones = @(, @('Rings', 'anillos', $true)) } }
    $x = @($p | Where-Object { $_['Anillo'] -match '^\d+$' } | Sort-Object { [int]$_['Anillo'] })
    if ($x.Count) { $a = $x[0]['Anillo']; $k = @($x | Where-Object { $_['Anillo'] -eq $a }).Count; return @{ Fuerte = "Ring $a is ready."; Texto = "$k approved server$(if ($k -ne 1) { 's' }). It does not reboot them."; Botones = @(, @("Install ring $a", 'instalar', $true)) } }
    $x = @($p | Where-Object { $_['Anillo'] -eq 'MANUAL' })
    if ($x.Count) { return @{ Fuerte = "Only the manual ones are left: $(Format-PGAppLista @($x | ForEach-Object { $_['Servidor'] }) 4)."; Texto = 'They need a recent, reviewed backup.'; Botones = @(, @('Install manual', 'manual', $true)) } }
    $x = @($p | Where-Object { $_['Anillo'] -eq 'DEFERRED' }); if ($x.Count) { return @{ Fuerte = "Only the ones set aside are left: $(Format-PGAppLista @($x | ForEach-Object { $_['Servidor'] }) 4)."; Texto = ''; Botones = @(, @('Install them', 'instalar', $true)) } }
    $x = & $de @('exposed', 'outdated'); if ($x.Count) { return @{ Fuerte = "$($x.Count) server$(if ($x.Count -ne 1) { 's' }) behind and no plan for them."; Texto = 'Analyze again to create it.'; Botones = @(, @('Analyze', 'analizar', $true)) } }
    $y = & $de @('unsupported', 'noaccess', 'review')
    @{ Fuerte = 'Nothing to install.'; Texto = $(if ($y.Count) { "$(Format-PGAppLista $y 4) $(& $s $y 'is' 'are') without support, without access or to review." } else { 'Every server is up to date.' }); Botones = @() }
}

function Update-PGLinea {
    $c = $script:C; $o = $script:S.Op
    if ($o) {
        Set-PGTexto $c.LineaTexto @(@('b', "$($o.Titulo). "), @('d', $(if ($o.Linea) { $o.Linea } elseif ($o.Paso) { $o.Paso } else { 'Starting...' })))
        $c.LineaReloj.Text = Format-PGReloj ((Get-Date) - $o.Inicio)
        $c.LineaBarra.Visibility = 'Visible'; $ind = $null -eq $o.Pct
        if ($c.LineaBarra.IsIndeterminate -ne $ind) { $c.LineaBarra.IsIndeterminate = $ind }
        if (-not $ind) { $c.LineaBarra.Value = $o.Pct }
        if ($script:S.LineaDe -ne 'op') { $script:S.LineaDe = 'op'; $c.LineaBotones.Children.Clear(); [void]$c.LineaBotones.Children.Add((New-PGBoton 'Stop' { Invoke-PGAccion 'parar' } -Ayuda $(if ($o.Nombre -in 'instalar', 'continuar', 'rollback') { 'No more servers are started and the window stops waiting. What is already being installed goes on in the servers' } elseif ($o.Nombre -eq 'reiniciar') { 'No more servers are rebooted' } else { 'Cuts it' }))) }
        if ($script:S.Control.Parar) { $c.LineaBotones.Children[0].IsEnabled = $false; $c.LineaBotones.Children[0].Content = 'Stopping...' }
        return
    }
    $script:S.LineaDe = ''; $c.LineaBarra.IsIndeterminate = $false; $c.LineaBarra.Visibility = 'Collapsed'; $c.LineaReloj.Text = ''; $c.LineaBotones.Children.Clear()
    $a = $script:S.Aviso
    if ($a) {
        Set-PGTexto $c.LineaTexto @(@($(if ($a.Color) { $a.Color } else { 'b' }), "$($a.Fuerte) "), $a.Texto)
        foreach ($b in $a.Botones) { [void]$c.LineaBotones.Children.Add((New-PGBoton $b[0] { param($s, $e) $script:S.Aviso = $null; Invoke-PGAccion ([string]$s.Tag) } -Principal:([bool]$b[2]) -Dato $b[1])) }
        [void]$c.LineaBotones.Children.Add((New-PGBoton 'OK' { $script:S.Aviso = $null; Update-PGLinea })); return
    }
    $x = switch ($script:S.Tab) {
        'Vulnerabilities' { Get-PGLineaVuln } 'Packages' { Get-PGLineaPaq } 'Reports' { @{ Fuerte = ''; Texto = $(if ($script:S.Sel.Reportes) { 'Double click opens a report in the browser.' } else { 'A report says how the servers are, with the KBs to install and what was done.' }) } } 'Requirements' { Get-PGLineaReq } default { Get-PGSiguiente } }
    Set-PGTexto $c.LineaTexto @($(if ($x.Fuerte) { , @('b', "$($x.Fuerte) ") }), $x.Texto)
    foreach ($b in @($x.Botones | Where-Object { $_ })) { [void]$c.LineaBotones.Children.Add((New-PGBoton $b[0] { param($s, $e) Invoke-PGAccion ([string]$s.Tag) } -Principal:([bool]$b[2]) -Dato $b[1])) }
}
function Get-PGLineaVuln {
    $d = $script:S.Datos; if (-not $d) { return @{ Fuerte = ''; Texto = '' } }
    if (-not $d.Analisis) { return @{ Fuerte = 'The servers have not been compared yet.'; Texto = 'Analyze reads them and says which vulnerabilities are open.'; Botones = @(, @('Analyze', 'analizar', $true)) } }
    if ($d.Analisis.MesDatos -and [datetime]$d.Analisis.MesDatos -lt (Get-PGMesEsperado)) { return @{ Fuerte = 'The data is old.'; Texto = "There is a newer monthly patch than the bulletins that are loaded."; Botones = @(, @('Update', 'fuentes', $true)) } }
    $e = @($d.Analisis.Explotadas); $s = @($e | ForEach-Object { $_.Servidores } | Select-Object -Unique).Count
    if ($e.Count) { @{ Fuerte = "$($e.Count) vulnerabilit$(if ($e.Count -eq 1) { 'y is' } else { 'ies are' }) being exploited and $(if ($e.Count -eq 1) { 'is' } else { 'are' }) open on $s server$(if ($s -ne 1) { 's' })."; Texto = 'Installing the plan closes what has a patch.' } } else { @{ Fuerte = 'None of the vulnerabilities being exploited is open'; Texto = 'on the servers that were read.' } }
}
function Get-PGLineaPaq {
    $dt = $script:S.Tablas.Packages; if (-not $dt -or -not $script:S.Datos.Plan) { return @{ Fuerte = ''; Texto = 'The packages of the plan are shown here.' } }
    $n = @($dt.Rows | Where-Object { $_['Texto'] -eq 'Missing' }).Count; $t = @($dt.Rows | Where-Object { $_['Texto'] -ne 'Not needed now' }).Count
    if ($n) { @{ Fuerte = "$n of $t packages $(if ($n -eq 1) { 'is' } else { 'are' }) missing."; Texto = $(if ($script:S.Datos.Config.Instalacion.Origen -eq 'Packages') { 'Without it, the server that needs it is skipped.' } else { 'They are only needed to send them from this machine (SQL always needs it).' }); Botones = @(, @('Download', 'descargar', $true)) } } elseif ($t) { @{ Fuerte = "The $t packages of the plan are ready."; Texto = '' } } else { @{ Fuerte = ''; Texto = 'The plan needs no local packages.' } }
}
# What Repair fixes from here, and the servers with port 445 closed (a group policy can open it in the ones of the domain).
function Get-PGReparables { @($script:S.Requisitos.Crudo | Where-Object { $_.Reparar -and $_.Reparar -ne 'Politica' -and $_.Estado -ne 'OK' }) }
function Get-PGCerrados445 { @($script:S.Requisitos.Crudo | Where-Object { $_.Prueba -eq 'SMB 445' -and $_.Estado -ne 'OK' -and $_.Reparar -in 'Acceso', 'Politica' }) }
function Get-PGLineaReq {
    $q = $script:S.Requisitos; if (-not $q -or -not $q.Fecha) { return @{ Fuerte = 'Nothing has been checked yet.'; Texto = 'It takes about a minute and changes nothing.'; Botones = @(, @('Check', 'requisitos', $true)) } }
    $mal = @($q.Servidores | Where-Object { $_.Texto -eq 'Failed' } | ForEach-Object { $_.Servidor }); $rep = @($q.Servidores | Where-Object { $_.Reparable -and "$($_.Repara)" -ne 'Politica' } | ForEach-Object { $_.Servidor }); $gpo = Get-PGGpo; $pol = @($q.Servidores | Where-Object { "$($_.Repara)" -eq 'Politica' -and -not ($gpo -and $gpo.Servidores -contains $_.Servidor) } | ForEach-Object { $_.Servidor }); $loc = @($q.Local | Where-Object { $_.Texto -eq 'Failed' })
    $f = @(); if ($loc.Count) { $f += "This machine: $($loc[0].Prueba.ToLower())" }; if ($mal.Count) { $f += "$(Format-PGAppLista $mal 3) cannot be patched yet" }
    if ($rep.Count) { return @{ Fuerte = "$(if ($f.Count) { "$($f -join '. '). " })$(Format-PGAppLista $rep 3) $(if ($rep.Count -eq 1) { 'has' } else { 'have' }) something that PatchGuard can fix."; Texto = "It is: $(@($q.Servidores | Where-Object { $_.Reparable } | ForEach-Object { "$($_.Repara)" -split ',' } | Where-Object { $_ -ne 'Politica' } | Select-Object -Unique | ForEach-Object { @{ RegistroRemoto = 'the Remote Registry service'; Firewall = 'the firewall'; Espacio = 'the free space'; Acceso = 'port 445' }[$_] }) -join ', ')."; Botones = @(, @("Repair $(if ($rep.Count -eq 1) { $rep[0] } else { "$($rep.Count) servers" })", 'reparar', $true)) } }
    if ($pol.Count) { return @{ Fuerte = "$(if ($f.Count) { "$($f -join '. '). " })Port 445 is closed on $(Format-PGAppLista $pol 3)."; Texto = 'A group policy opens it by itself in up to two hours. Open now does not wait.'; Botones = @(@('Open by policy', 'politica', $true), @('Open now', 'abrirya')) } }
    if ($f.Count) { return @{ Fuerte = "$($f -join '. ')."; Texto = 'Its row says how to fix it.' } }
    $esp = @($q.Servidores | Where-Object { "$($_.Repara)" -eq 'Politica' } | ForEach-Object { $_.Servidor })
    if ($esp.Count) { return @{ Fuerte = "$(Format-PGAppLista $esp 3) $(if ($esp.Count -eq 1) { 'is' } else { 'are' }) still closed."; Texto = 'The group policy takes up to two hours. PatchGuard looks every minute and says it here.'; Botones = @(@('Open now', 'abrirya', $true), @('Check', 'requisitos')) } }
    @{ Fuerte = 'Everything PatchGuard needs is there.'; Texto = "Checked $((Format-PGAppFecha $q.Fecha -Hora) -creplace '^T', 't' -creplace '^Y', 'y')." }
}

#endregion

#region Detail (bottom part) ------------------------------------------------------------------------

$script:SubPestanas = @{ Patching = @('Installation', 'Checks', 'Restore point', 'History', 'Activity'); Inventory = @('Details', 'Vulnerabilities', 'Checks', 'History'); Vulnerabilities = @('Vulnerability', 'Sources'); Packages = @('Download', 'What each server offers', 'Activity'); Reports = @('Changes', 'Email'); Requirements = @('Detail', 'Settings') }

function Set-PGFoco { param([string]$Tabla) if ($Tabla -in 'Explotadas', 'Vigiladas', 'Local', 'Servidores') { $script:S.UltimaTabla = $Tabla } }

# Columns of the detail separated by a line. Each one: @{ Ancho; Dentro }.
function Set-PGColumnas {
    param($Columnas)
    $g = $script:C.Detalle; $g.Children.Clear(); $g.ColumnDefinitions.Clear(); $k = 0
    foreach ($c in @($Columnas)) {
        $x = New-Object Windows.Controls.ColumnDefinition; $x.Width = New-Object Windows.GridLength ([double]$c.Ancho), 'Star'; $g.ColumnDefinitions.Add($x)
        $b = New-Object Windows.Controls.Border; if ($k) { $b.BorderThickness = '1,0,0,0'; $b.SetResourceReference([Windows.Controls.Border]::BorderBrushProperty, 'Line') }
        $b.Child = if ($c.Directo) { $c.Dentro } else { New-PGRodillo $c.Dentro }
        [Windows.Controls.Grid]::SetColumn($b, $k); [void]$g.Children.Add($b); $k++
    }
}
function New-PGPares { param($Pares, [double]$Ancho = 144) New-PGRejilla @($Ancho, '*') $null @($Pares | Where-Object { $_ } | ForEach-Object { , @((New-PGTexto (, @('d', $_[0])) '16,3,4,3'), $_[1]) }) '0,8,0,8' 24 -Plana }

function Show-PGDetalle {
    $s = $script:S; $c = $script:C; $t = $s.Tab
    if (-not $s.Datos) { return }
    $s.Reg = $null; $s.Grande = $null
    $sub = $s.Sub[$t]; if (-not $sub) { $sub = $script:SubPestanas[$t][0]; $s.Sub[$t] = $sub }
    if ($s.DetTab -ne $t) {
        $s.DetTab = $t; $c.DetPestanas.Children.Clear()
        foreach ($x in $script:SubPestanas[$t]) { $r = New-Object Windows.Controls.RadioButton; $r.Content = $x; $r.Tag = $x; $r.GroupName = 'detalle'; $r.Style = $script:W.FindResource('PestanaChica'); $r.IsChecked = $x -eq $sub; $r.Add_Checked({ param($a, $e) $script:S.Sub[$script:S.Tab] = [string]$a.Tag; Show-PGDetalle }); [void]$c.DetPestanas.Children.Add($r) }
    }
    $c.DetMeta.Text = ''; $c.DetTitulo.Text = ''
    try {
        switch ($t) {
            'Patching' { Show-PGDetServidor $s.Sel.Patching $sub }
            'Inventory' { Show-PGDetServidor $s.Sel.Inventory $sub }
            'Vulnerabilities' { Show-PGDetVuln $sub }
            'Packages' { Show-PGDetPaquete $sub }
            'Reports' { Show-PGDetReporte $sub }
            'Requirements' { Show-PGDetRequisitos $sub }
        }
    }
    catch { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo "This detail could not be shown: $($_.Exception.Message)") }); Write-PGApunte 'ERROR' "Detail: $($_.Exception.Message) [$($_.InvocationInfo.ScriptLineNumber)]" }
}

function Get-PGSrv { param([string]$Nombre) @(if ($script:S.Datos.Analisis) { $script:S.Datos.Analisis.Servidores | Where-Object { $_.Nombre -eq $Nombre } })[0] }
# Ring of a server in the plan, as it is said on screen ('' if it is not in the plan).
function Get-PGAnilloPlan { param([string]$Nombre) $f = @($script:S.Datos.Filas | Where-Object { $_.Servidor -eq $Nombre -and $_.Accion -eq 'Install' })[0]; if (-not $f) { '' } elseif ($f.Anillo -match '^\d+$') { "Ring $($f.Anillo)" } elseif ($f.Anillo -eq 'MANUAL') { 'Manual' } elseif ($f.Anillo -eq 'DEFERRED') { 'Set aside' } else { '' } }
function Get-PGReg { param([string]$Nombre) @($script:S.Datos.Registros | Where-Object { $_.Servidor -eq $Nombre } | Sort-Object Inicio, Job)[-1] }

function Show-PGDetServidor {
    param([string]$Nombre, [string]$Sub)
    if ($Sub -eq 'Activity') { $script:C.DetTitulo.Text = 'PatchGuard'; Show-PGActividad; return }
    if (-not $Nombre) { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo 'Choose a server.') }); return }
    $s = Get-PGSrv $Nombre; $u = Get-PGReg $Nombre; $v = $script:S.Vivos[$Nombre]
    $script:C.DetTitulo.Text = $Nombre
    $script:C.DetMeta.Text = if ($s) { "$(if ($s.SO) { $s.SO } else { 'Unknown system' })$(if ($s.Arranque) { ", last boot $((Format-PGAppFecha $s.Arranque -Hora) -creplace '^T', 't' -creplace '^Y', 'y')" })" } else { '' }
    $salud = $script:S.Datos.Salud[$Nombre]
    switch ($Sub) {
        'Installation' {
            $izq = New-Object Windows.Controls.DockPanel; $izq.Margin = '16,10,16,6'
            $cab = New-Object Windows.Controls.DockPanel; [Windows.Controls.DockPanel]::SetDock($cab, 'Top')
            $pct = New-PGTexto '' '12,0,0,0'; $pct.FontFamily = $script:Mono; $pct.FontSize = 21; $pct.FontWeight = 'Bold'; $pct.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, 'Green'); [Windows.Controls.DockPanel]::SetDock($pct, 'Right'); [void]$cab.Children.Add($pct)
            $tit = New-PGTexto '' '0,2' -Tamano 14; [void]$cab.Children.Add($tit); [void]$izq.Children.Add($cab)
            $bar = New-Object Windows.Controls.ProgressBar; $bar.Height = 12; $bar.Margin = '0,6,0,8'; [Windows.Controls.DockPanel]::SetDock($bar, 'Top'); [void]$izq.Children.Add($bar)
            $caja = New-Object Windows.Controls.StackPanel; $rod = New-PGRodillo $caja; [void]$izq.Children.Add($rod)
            $script:S.Grande = @{ Servidor = $Nombre; Titulo = $tit; Pct = $pct; Barra = $bar; Caja = $caja; Rodillo = $rod; N = -1; Leido = [datetime]::MinValue }
            Update-PGGrande $v $u
            $der = if ($salud -and -not $v) { Get-PGTablaPruebas $salud } else {
                $fp = @($script:S.Datos.Filas | Where-Object { $_.Servidor -eq $Nombre -and $_.Accion -eq 'Install' })
                if ($fp.Count) { New-PGRejilla @('1.1*', '1.3*', '1.3*', '1.2*') @('Component', 'Installed', 'Target', 'KB') @($fp | ForEach-Object { , @($_.Componente, @('m', ($_.Instalado -replace '^10\.0\.')), @('m', ($_.Objetivo -replace '^10\.0\.')), @('m', $_.KB)) }) }
                elseif ($s -and @($s.Notas).Count) { New-PGParrafo (@($s.Notas) -join "`n") '16,12' } else { New-PGParrafo 'PatchGuard has nothing to install on it.' '16,12' } }
            Set-PGColumnas @(@{ Ancho = 1.36; Dentro = $izq; Directo = $true }, @{ Ancho = 1; Dentro = $der })
        }
        'Checks' {
            if ($salud) { Set-PGColumnas @(@{ Ancho = 1; Dentro = (Get-PGTablaPruebas $salud -Todas) }) }
            else {
                $p = $script:S.Previas[$Nombre]
                Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo $(if ($p) { "Before installing: $($p.Total) checks, $(if (@($p.Malas).Count) { "$(@($p.Malas).Count) already failing.`n$(@($p.Malas) -join "`n")" } else { 'all correct.' })" } else { "There is no before and after yet. PatchGuard notes what works before installing (sites, ports, SQL, shared folders, Active Directory, virtual machines and your own checks), and Verify compares it after the reboot.`nYour own checks go in checks.json." }) '16,12') })
            }
        }
        'Restore point' {
            $p = $script:S.Puntos[$Nombre]
            if (-not $p) {
                Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo 'Reading it from the server...' '16,12') })
                Read-PGFondo "punto$Nombre" 'Get-PGAppPunto' @($Nombre) { param($r) if ($r) { $script:S.Puntos[[string]$r.Servidor] = $r; if ($script:S.Sub[$script:S.Tab] -eq 'Restore point') { Show-PGDetalle } } }
            }
            elseif (-not $p.Hay) { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo $p.Motivo '16,12') }) }
            else {
                $iz = New-PGPares @(@('Created', $p.Creado), @('Build before', @(, @('m', $p.Build))), @('Saved', "$($p.Paquetes) packages, $($p.Servicios) services, $($p.Pruebas) checks"), @('Plan', $p.Plan))
                $de = New-Object Windows.Controls.StackPanel; [void]$de.Children.Add((New-PGParrafo (, @('b', 'A roll back uninstalls')) '16,12,16,2'))
                if (@($p.Agregados).Count) { foreach ($a in $p.Agregados) { [void]$de.Children.Add((New-PGTexto (, @('m', $a)) '16,3')) } } else { [void]$de.Children.Add((New-PGTexto 'Nothing was written down as added.' '16,3')) }
                [void]$de.Children.Add((New-PGTexto (, @('d', 'SQL Server updates are not rolled back: for SQL use the backup.')) '16,8'))
                Set-PGColumnas @(@{ Ancho = 1; Dentro = $iz }, @{ Ancho = 1.2; Dentro = $de })
            }
        }
        'History' {
            $h = @(Get-PGAppHistoria $Nombre)
            if ($h.Count) { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGRejilla @('1*', '2.4*', '1*', '3.6*') @('Date', 'Change', 'Result', 'Detail') @($h | ForEach-Object { , @($_.Fecha, $_.Cambio, @($(if ($_.Color -eq 'ink') { 'b' } else { $_.Color }), $_.Estado), $_.Detalle) })) }) }
            else { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo 'PatchGuard has not installed anything on it from this folder.' '16,12') }) }
        }
        'Details' {
            if (-not $s) { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo 'It has not been read yet.') }); return }
            $sop = Get-PGSoporte; $fin = if ($sop) { $sop.Windows.([string]$s.Build) }
            $iz = New-PGPares @(@('Full name', $s.DNS), @('System', "$($s.SO)$(if ($s.Build) { ", build $(Get-PGAppBuild (@($script:S.Datos.Tablero | Where-Object { $_.Nombre -eq $Nombre })[0]) $s)" })"), $(if ($fin) { , @('Support ends', ([datetime]$fin).ToString('MMM d, yyyy', [Globalization.CultureInfo]::GetCultureInfo('en-US'))) }), @('Last boot', (Format-PGAppFecha $s.Arranque -Hora)), $(if ($s.UltimoLogon) { , @('Last logon in AD', (Format-PGAppFecha $s.UltimoLogon)) }), @('Ring', $(if (Get-PGAnilloPlan $s.Nombre) { Get-PGAnilloPlan $s.Nombre } elseif ($s.Manual) { 'Manual, when it needs a patch' } else { 'None' })), $(if ($s.Error) { , @('Problem', @(, @('red', $s.Error))) }), $(if (@($s.Notas).Count) { , @('Notes', (@($s.Notas) -join "`n")) }))
            $f = @($s.Filas | Where-Object { $_.Instalado -or $_.Objetivo })
            $de = if ($f.Count) { New-PGRejilla @('1.4*', '1.2*', '1.2*', '1.3*', '0.8*') @('Component', 'Installed', 'Target', 'KB', 'CVEs') @($f | ForEach-Object { , @($_.Componente, @('m', ($_.Instalado -replace '^10\.0\.')), $(if ($_.Estado -eq 'OK') { , @('d', 'OK') } else { , @('m', ($_.Objetivo -replace '^10\.0\.')) }), $(if ($_.Estado -eq 'OK') { '' } else { , @('m', $_.KB) }), $(if ($_.CVEsPendientes) { "$($_.CVEsPendientes)" } else { '' })) }) } else { New-PGParrafo 'Its components could not be read.' '16,12' }
            Set-PGColumnas @(@{ Ancho = 1; Dentro = $iz }, @{ Ancho = 1.4; Dentro = $de })
        }
        'Vulnerabilities' {
            $x = @($script:S.Datos.Analisis.Explotadas | Where-Object { @($_.Servidores) -contains $Nombre }); $w = @($script:S.Datos.Analisis.Vigilancia | Where-Object { $_.Servidor -eq $Nombre -and $_.Estado -eq 'OUTDATED' })
            $filas = @($x | ForEach-Object { , @(@('red', $_.CVE), "$(if ($_.CVSS) { ([double]$_.CVSS).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) })", $_.Titulo, 'Being exploited', @('m', $_.KB)) })
            foreach ($y in $w) { if (@($x | ForEach-Object { $_.CVE }) -notcontains $y.CVE) { $c = @($script:S.Vigiladas | Where-Object { $_.CVE -eq $y.CVE })[0]; $filas += , @(@('b', $y.CVE), '', $c.Componente, 'In your watch list', @('m', $y.KB)) } }
            if ($filas.Count) { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGRejilla @('1.2*', '0.5*', '2.6*', '1.2*', '1.5*') @('CVE', 'CVSS', 'What it is', 'Why it is here', 'Fixed by') $filas) }) }
            else { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo $(if ($s -and $s.Build) { 'No exploited or watched vulnerability is open on it.' } else { 'It could not be read, so it is not known.' }) '16,12') }) }
        }
    }
}

function Get-PGTablaPruebas {
    param($Salud, [switch]$Todas)
    $p = @(Get-PGAppPruebas $Salud); $ig = @($p | Where-Object { $_.Resultado -in 'Same', 'Works now' }).Count
    $l = if ($Todas) { $p } else { @($p | Select-Object -First 40) }
    New-PGRejilla @('2.2*', '1.1*', '1.6*', '1*') @("$ig of $($p.Count) checks the same", 'Before', 'After', 'Result') @($l | ForEach-Object { , @($_.Prueba, $_.Antes, $_.Ahora, $(if ($_.Color -in 'red', 'amber') { , @($_.Color, $_.Resultado) } elseif ($_.Color -eq 'dim') { , @('d', $_.Resultado) } else { $_.Resultado })) })
}

# The big bar of the chosen server and what it is doing, line by line.
function Update-PGGrande {
    param($V, $U)
    $g = $script:S.Grande; if (-not $g) { return }
    $n = $g.Servidor
    if ($V -and $V.Estado -in 'IN PROGRESS', 'COPYING', 'REBOOTING') {
        $m = [string]$V.Mensaje; $a, $b = if ($m -match '^(.+?) \((DISM|wusa|Windows Update)\),? ?(.*)$') { $Matches[1], "$($Matches[2])$(if ($Matches[3]) { ", $($Matches[3])" })" } else { $m, '' }
        Set-PGTexto $g.Titulo @(@('b', $a), '   ', @('d', "$(if ($b) { "$b, " })$(Format-PGReloj ((Get-Date) - [datetime]$V.Inicio)) elapsed"))
        $ind = $null -eq $V.Pct; $g.Barra.Visibility = 'Visible'; if ($g.Barra.IsIndeterminate -ne $ind) { $g.Barra.IsIndeterminate = $ind }
        if ($ind) { $g.Pct.Text = '' } else { $g.Barra.Value = [int]$V.Pct; $g.Pct.Text = "$([int]$V.Pct)%" }
        if ($V.Job -and ((Get-Date) - $g.Leido).TotalSeconds -gt 3.5) { $g.Leido = Get-Date; $script:S.BitDe = $n; Read-PGFondo 'bitacora' 'Get-PGAppBitacora' @($n, [string]$V.DNS, [string]$V.Job) { param($r) if ($script:S.Grande -and $script:S.Grande.Servidor -eq $script:S.BitDe) { $script:S.Bitacoras[$script:S.BitDe] = @($r); Update-PGBitacora } } }
    }
    else {
        $g.Barra.IsIndeterminate = $false; $g.Barra.Visibility = 'Collapsed'; $g.Pct.Text = ''
        $f = @($script:S.Tablas.Patching.Rows | Where-Object { $_['Servidor'] -eq $n })[0]
        if ($U -and $f -and $f['Est'] -notin 'exposed', 'outdated', 'ok', 'unsupported', 'noaccess', 'review') { Set-PGTexto $g.Titulo @(@($(if ($f['Color'] -in 'red', 'amber') { $f['Color'] } else { 'b' }), "$($f['Texto'])  "), $U.Detalle) }
        else { Set-PGTexto $g.Titulo @(@('b', $(if ($f -and $f['Est'] -in 'exposed', 'outdated') { 'Not installed yet' } elseif ($f) { $f['Texto'] } else { '' }))) }
        if (-not $script:S.Bitacoras.ContainsKey($n) -and $U) { $script:S.Bitacoras[$n] = @(Get-PGAppBitacora -Servidor $n -Job $U.Job) }
    }
    Update-PGBitacora
}
function Update-PGBitacora {
    $g = $script:S.Grande; if (-not $g) { return }
    $l = @($script:S.Bitacoras[$g.Servidor] | Where-Object { $_ })
    if (-not $l.Count) { $l = @($script:S.Registro | Where-Object { $_.Texto -like "$($g.Servidor):*" } | Select-Object -Last 30 | ForEach-Object { [pscustomobject]@{ Hora = $_.Hora; Texto = $_.Texto.Substring($g.Servidor.Length + 2) } }) }
    if ($l.Count -eq $g.N) { return }
    $g.N = $l.Count; $g.Caja.Children.Clear()
    foreach ($x in @($l | Select-Object -Last 80)) { [void]$g.Caja.Children.Add((New-PGLinea $x.Hora $x.Texto '')) }
    $g.Rodillo.ScrollToEnd()
}
function New-PGLinea { param([string]$Hora, [string]$Texto, [string]$Nivel) $t = New-PGTexto @(@('d', $Hora.PadRight(10)), $(if ($Nivel -eq 'ERROR') { , @('red', $Texto) } elseif ($Nivel -eq 'WARN') { , @('amber', $Texto) } else { $Texto })) '0,2'; if ($Nivel -in 'ERROR', 'WARN') { Set-PGTexto $t @(@('d', $Hora.PadRight(10)), @($(if ($Nivel -eq 'ERROR') { 'red' } else { 'amber' }), $Texto)) } else { Set-PGTexto $t @(@('d', $Hora.PadRight(10)), $Texto) }; $t.FontFamily = $script:Mono; $t.FontSize = 12.5; foreach ($i in $t.Inlines) { $i.FontWeight = 'Normal' }; $t }

# Everything PatchGuard is doing (what the console used to write).
function Show-PGActividad {
    $p = New-Object Windows.Controls.StackPanel; $p.Margin = '16,8'; $r = New-PGRodillo $p
    foreach ($x in @($script:S.Registro | Select-Object -Last 250)) { [void]$p.Children.Add((New-PGLinea $x.Hora $x.Texto $x.Nivel)) }
    if (-not $p.Children.Count) { [void]$p.Children.Add((New-PGTexto (, @('d', 'Nothing yet in this window. The full log is in Logs\.')))) }
    $script:S.Reg = @{ Caja = $p; Rodillo = $r }
    Set-PGColumnas @(@{ Ancho = 1; Dentro = $r; Directo = $true }); $r.UpdateLayout(); $r.ScrollToEnd()
}
function Write-PGApunte {
    param([string]$Nivel, [string]$Texto)
    foreach ($t in ($Texto -split '\r?\n')) {
        if (-not $t.Trim()) { continue }
        $x = [pscustomobject]@{ Hora = (Get-Date -Format 'HH:mm:ss'); Nivel = $Nivel; Texto = $t.TrimEnd() }
        [void]$script:S.Registro.Add($x); if ($script:S.Registro.Count -gt 3000) { $script:S.Registro.RemoveRange(0, 500) }
        if ($script:S.Reg) { $g = $script:S.Reg; $abajo = $g.Rodillo.VerticalOffset -ge $g.Rodillo.ScrollableHeight - 40; [void]$g.Caja.Children.Add((New-PGLinea $x.Hora $x.Texto $x.Nivel)); if ($abajo) { $g.Rodillo.ScrollToEnd() } }
    }
}

function Show-PGDetVuln {
    param([string]$Sub)
    $d = $script:S.Datos
    if ($Sub -eq 'Sources') {
        $f = $d.Fuentes; $m = if ($d.Analisis -and $d.Analisis.MesDatos) { ([datetime]$d.Analisis.MesDatos).ToString('MMMM yyyy', [Globalization.CultureInfo]::GetCultureInfo('en-US')) } else { '' }
        $script:C.DetTitulo.Text = 'Sources'
        Set-PGColumnas @(@{ Ancho = 1.2; Dentro = (New-PGRejilla @('1.4*', '1.1*', '1.2*') @('Source', 'Reaches', 'Downloaded') @(@('Microsoft bulletins', $m, $(if ($f.Msrc) { Format-PGAppFecha $f.Msrc -Hora } else { , @('amber', 'Not downloaded') })), @('CISA list (KEV)', '', $(if ($f.Kev) { Format-PGAppFecha $f.Kev -Hora } else { , @('amber', 'Not downloaded') })), @('baseline.json', $f.Base, 'By hand'))) }, @{ Ancho = 1; Dentro = (New-PGParrafo "Without internet, PatchGuard uses baseline.json: the minimum builds that you write there.`nThe bulletins only change in the two most recent months; the others are not downloaded again." '16,12') })
        return
    }
    $e = $script:S.UltimaTabla -ne 'Vigiladas' -and $script:S.Sel.Explotadas
    if ($e) {
        $x = @($d.Analisis.Explotadas | Where-Object { $_.CVE -eq $script:S.Sel.Explotadas })[0]; $script:C.DetTitulo.Text = $x.CVE
        $an = @($x.Servidores | ForEach-Object { Get-PGAnilloPlan $_ } | Where-Object { $_ } | Select-Object -Unique | ForEach-Object { $_.ToLower() })
        Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGPares @(@('What it is', $x.Titulo), @('Severity', "$(([double]$x.CVSS).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)) of 10$(if ($x.KEV) { ', in the CISA list of exploited vulnerabilities' } else { ', Microsoft says it is being exploited' })"), @('Open on', (@($x.Servidores) -join ', ')), @('What to do', $(if ($x.KB) { @('Install ', @('m', $x.KB), $(if ($an.Count) { " ($($an -join ', '))" })) } else { 'It has no patch in the plan: review it by hand' })))) })
    }
    elseif ($script:S.Sel.Vigiladas) {
        $x = @($script:S.Vigiladas | Where-Object { $_.CVE -eq $script:S.Sel.Vigiladas })[0]; $script:C.DetTitulo.Text = $x.CVE
        Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGPares @(@('Component', "$($x.Componente)$(if ($x.Impacto) { ", $($x.Impacto)" })"), @('Affects', "Servers with the role $($x.Rol)"), @('Your note', $x.Nota), $(if ($x.Donde) { , @('Open on', $x.Donde) }), $(if ($x.DudaDonde) { , @('To review', $x.DudaDonde) }), $(if ($x.KB) { , @('Fixed by', @(, @('m', $x.KB))) }))) })
    }
    else { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo 'Choose a vulnerability.') }) }
}

function Show-PGDetPaquete {
    param([string]$Sub)
    if ($Sub -eq 'Activity') { $script:C.DetTitulo.Text = 'PatchGuard'; Show-PGActividad; return }
    $f = Get-PGElegida 'Packages'
    if ($Sub -eq 'What each server offers') {
        $script:C.DetTitulo.Text = 'Offer'
        $o = @($script:S.Ofertas.Keys | Sort-Object | ForEach-Object { $x = $script:S.Ofertas[$_]; , @(@('b', $_), $(if (@($x.Codigos).Count) { @($x.Codigos) -join "`n" } else { "$($x.Estado) $($x.Mensaje)" })) })
        Set-PGColumnas @(@{ Ancho = 1; Dentro = $(if ($o.Count) { New-PGRejilla @('1*', '5*') @('Server', 'What Windows Update or WSUS answers') $o } else { New-PGParrafo 'Check offer asks each approved server if Windows Update or WSUS offers it its patches. It installs nothing.' '16,12' }) }); return
    }
    if (-not $f) { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo 'Choose a package.') }); return }
    $script:C.DetTitulo.Text = $f['KB']; $script:C.DetMeta.Text = "Packages\$($f['Build'])"
    $x = $script:S.Descargas[($f['KB'] -split '/')[0]]
    $p = New-Object Windows.Controls.StackPanel; $p.Margin = '16,12'
    if ($x -and $script:S.Op -and $script:S.Op.Nombre -in 'descargar', 'instalar' -and [int]$x.Pct -lt 100) {
        $q = $x.TotalMB - $x.MB; $vel = if ($x.Seg) { $x.MB / $x.Seg } else { 0 }
        [void]$p.Children.Add((New-PGTexto @(@('b', 'Downloading from the Microsoft Update Catalog'), '   ', @('green', "$([int]$x.Pct)%")) '0,0,0,8' -Tamano 14)); $b = New-Object Windows.Controls.ProgressBar; $b.Height = 12; $b.Value = [int]$x.Pct; [void]$p.Children.Add($b)
        [void]$p.Children.Add((New-PGTexto (, @('m', ("{0:N0} of {1:N0} MB, {2}{3}" -f $x.MB, $x.TotalMB, $x.Velocidad, $(if ($vel -gt 0 -and $q -gt 0) { ", {0:N0} s left" -f ($q / $vel) })))) '0,8'))
    }
    elseif ($f['Archivo']) { [void]$p.Children.Add((New-PGTexto (, @('b', 'It is on this machine')) '0,0,0,4' -Tamano 14)); [void]$p.Children.Add((New-PGTexto (, @('m', $f['Archivo'])) '0,3')); [void]$p.Children.Add((New-PGTexto (, @('d', 'Each server compares its SHA256 before running it.')) '0,3')) }
    else { [void]$p.Children.Add((New-PGTexto (, @('b', 'It is not on this machine')) '0,0,0,4' -Tamano 14)); [void]$p.Children.Add((New-PGTexto "Download brings it from the Microsoft Update Catalog. If this machine has no internet, download it on another one and use Import a file. Keep its original name: it must contain the KB number." '0,3')) }
    $lib = ''; try { $lib = '{0:N0} GB on this machine' -f ((New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($script:S.Raiz))).AvailableFreeSpace / 1GB) } catch { }
    Set-PGColumnas @(@{ Ancho = 1.36; Dentro = $p }, @{ Ancho = 1; Dentro = (New-PGPares @(@('For', $f['Para']), @('Servers', $f['Servidores']), @('Free space', $lib))) })
}

function Show-PGDetReporte {
    param([string]$Sub)
    $f = Get-PGElegida 'Reportes'
    if ($Sub -eq 'Email') {
        $c = $script:S.Datos.Config.Correo; $script:C.DetTitulo.Text = 'Email'
        Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGPares @(@('Server', $(if ($c.Servidor) { "$($c.Servidor), port $($c.Puerto)" } else { 'Not set' })), @('From', $c.De), @('To', (@($c.Para) -join ', ')), @('When', $(if ($c.Habilitado) { 'Every new report' } else { 'Only with Send by email' })), @('What', 'A short summary, with the HTML and the CSV attached'))) }); return
    }
    if (-not $f) { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo 'Choose a report.') }); return }
    $script:C.DetTitulo.Text = $f['Fecha']; $x = Get-PGAppCambios $f['Html']
    if (-not $x.Hay) { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo 'There is no earlier report to compare it with (the comparison starts with the reports of version 4).' '16,12') }); return }
    $iz = if (@($x.Filas).Count) { New-PGRejilla @('1*', '1.6*', '1.6*', '1.1*') @('Server', 'Before', 'In this one', 'By') @($x.Filas | ForEach-Object { , @(@('b', $_.Servidor), $_.Antes, $_.Ahora, $_.Quien) }) } else { New-PGParrafo 'Nothing changed.' '16,12' }
    Set-PGColumnas @(@{ Ancho = 1.6; Dentro = $iz }, @{ Ancho = 1; Dentro = (New-PGPares @(@('Compared with', (Format-PGAppFecha $x.Contra -Hora)), @('Changed', "$(@($x.Filas).Count)"), @('The same', "$($x.Iguales)"))) })
}

function Show-PGDetRequisitos {
    param([string]$Sub)
    $cfg = $script:S.Datos.Config
    if ($Sub -eq 'Detail') {
        if ($script:S.UltimaTabla -eq 'Servidores' -and $script:S.Sel.Servidores) {
            $n = $script:S.Sel.Servidores; $script:C.DetTitulo.Text = $n
            Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGRejilla @('1.2*', '0.7*', '2.4*', '3*') @('Check', 'State', 'Detail', 'How to fix it') @($script:S.Requisitos.Crudo | Where-Object { $_.Grupo -eq $n } | ForEach-Object { , @($_.Prueba, $(if ($_.Estado -eq 'OK') { 'Correct' } elseif ($_.Estado -eq 'WARN') { , @('amber', 'Warning') } else { , @('red', 'Failed') }), $_.Detalle, $_.Solucion) })) })
        }
        else { $x = @($script:S.Requisitos.Crudo | Where-Object { $_.Grupo -eq 'This machine' -and $_.Prueba -eq $script:S.Sel.Local })[0]; if ($x) { $script:C.DetTitulo.Text = 'This machine'; Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGPares @(@('Check', $x.Prueba), @('Result', $x.Detalle), $(if ($x.Solucion) { , @('How to fix it', $x.Solucion) }))) }) } else { Set-PGColumnas @(@{ Ancho = 1; Dentro = (New-PGParrafo 'Choose a check.') }) } }
        return
    }
    $script:C.DetTitulo.Text = 'Settings'; $script:C.DetMeta.Text = 'config.json'
    $i = $cfg.Instalacion; $na = { param($L, $V = 'None') if (@($L | Where-Object { $_ }).Count) { @($L) -join ', ' } else { $V } }
    $pr = 0; try { $pr = @((Get-Content -LiteralPath (Join-Path $script:S.Raiz 'checks.json') -Raw | ConvertFrom-Json).Checks | Where-Object { $_ }).Count } catch { }
    Set-PGColumnas @(
        @{ Ancho = 1; Dentro = (New-PGPares @(@('Client name', $cfg.Cliente), @('Excluded servers', (& $na $cfg.Excluir)), @('Added by hand', (& $na $cfg.Agregar)), @('Rings', "$($i.Auto.CantidadPiloto) pilots, web servers in ring $($i.Auto.AnilloWeb)"), @('Proxy', $(if ($cfg.Proxy) { $cfg.Proxy } else { 'The one of Windows' })))) }
        @{ Ancho = 1; Dentro = (New-PGPares @(@('Minimum space', "$($i.EspacioMinimoGB) GB"), @('Wait after reboot', "$($i.EsperaRegresoMin) min, then it asks"), @('Service checks', $(if ($i.Validacion.Salud) { "On, waits $($i.Validacion.EsperaMin) min" } else { 'Off' })), @('Your own checks', "$pr in checks.json"), @('Paid support (ESU)', (& $na $cfg.ESU)))) }
        @{ Ancho = 1; Dentro = (New-PGPares @(@('Email', $(if ($cfg.Correo.Servidor) { "$($cfg.Correo.Servidor), port $($cfg.Correo.Puerto)" } else { 'Not set' })), @('Send reports to', (& $na $cfg.Correo.Para 'Nobody')), @('Bulletins', "Last $($cfg.MesesMSRC) months"), @('Theme', $(switch ([string]$cfg.Interfaz.Ventana) { 'Light' { 'Light' } 'Dark' { 'Dark' } default { 'Same as Windows' } })))) })
}

#endregion

#region Background: worker, reader and timer ------------------------------------------------------------

# Something slow to read, without stopping the window. Of the same kind (Id) only the last request waits.
function Read-PGFondo {
    param([string]$Id, [string]$Funcion, $Argumentos, [scriptblock]$Al)
    foreach ($x in @($script:S.Lecturas | Where-Object { $_.Id -eq $Id })) { $script:S.Lecturas.Remove($x) }
    [void]$script:S.Lecturas.Add([pscustomobject]@{ Id = $Id; Funcion = $Funcion; Args = @($Argumentos); Al = $Al; PS = $null; H = $null })
}

function Step-PGLecturas {
    $l = $script:S.Lector
    if (-not $l.Lista) { if (-not $l.H.IsCompleted) { return }; $l.Lista = $true; try { [void]$l.Inicio.EndInvoke($l.H) } catch { Write-PGApunte 'ERROR' "The reader did not start: $($_.Exception.Message)" } }
    $a = $script:S.Leyendo
    if ($a) {
        if (-not $a.H.IsCompleted) { return }
        $script:S.Leyendo = $null; $r = $null
        try { $r = @($a.PS.EndInvoke($a.H)) } catch { Write-PGApunte 'WARN' "$($a.Funcion): $($_.Exception.GetBaseException().Message)" }
        $a.PS.Dispose()
        if ($null -ne $r) { if ($a.Id -eq 'bitacora') { & $a.Al $r } else { & $a.Al $r[0] } }
    }
    if ($script:S.Lecturas.Count) {
        $x = $script:S.Lecturas[0]; $script:S.Lecturas.RemoveAt(0)
        $x.PS = [powershell]::Create(); $x.PS.Runspace = $l.Rs; [void]$x.PS.AddCommand($x.Funcion); foreach ($g in $x.Args) { [void]$x.PS.AddArgument($g) }
        $x.H = $x.PS.BeginInvoke(); $script:S.Leyendo = $x
    }
}

# Starts an operation. AlTerminar receives the result (or $null) and the error text ('' if it went well).
function Start-PGOp {
    param([string]$Nombre, [hashtable]$P = @{}, [string]$Titulo, [scriptblock]$AlTerminar, [switch]$Exclusiva, [switch]$Callada)
    if ($script:S.Op) { Show-PGMensaje 'Wait for it to finish' "$($script:S.Op.Titulo) is still running. One thing at a time: that way two operations never touch the same server."; return $false }
    if ($Exclusiva -and -not (Enter-PGExclusivo)) { return $false }
    $script:S.Control.Parar = $false; $script:S.Aviso = $null; $script:S.LineaDe = ''; $P.Hilos = $script:S.Hilos
    $script:S.Op = @{ Nombre = $Nombre; Titulo = $Titulo; P = $P; Inicio = (Get-Date); Linea = ''; Paso = ''; Pct = $null; Al = $AlTerminar; PS = $null; H = $null; Callada = [bool]$Callada; Malos = @() }
    Write-PGApunte 'INFO' "$Titulo"
    # While it is checking, the empty table does not ask to press Check. Set-PGDatos writes the text again at the end.
    if ($Nombre -eq 'requisitos') { $script:S.YaAbrieron = @(); $script:C.A_Requirements.Text = 'Checking. The result appears here when it finishes.'; $script:C.A_Servidores.Text = '' }
    Update-PGBotones; Update-PGLinea
    $true
}

function Step-PGObrero {
    $o = $script:S.Obrero; $op = $script:S.Op
    if (-not $o.Lista) { if (-not $o.H.IsCompleted) { return }; $o.Lista = $true; try { [void]$o.Inicio.EndInvoke($o.H) } catch { Write-PGApunte 'ERROR' "The engine did not start: $($_.Exception.Message)"; Set-PGAviso 'red' 'The engine did not start.' $_.Exception.GetBaseException().Message } }
    if (-not $op) { return }
    if (-not $op.PS) {
        $op.PS = [powershell]::Create(); $op.PS.Runspace = $o.Rs
        [void]$op.PS.AddCommand('Invoke-PGAppOperacion').AddParameter('Nombre', $op.Nombre).AddParameter('P', $op.P)
        $op.H = $op.PS.BeginInvoke(); return
    }
    # What the engine writes on screen (tables, notices) goes to Activity.
    foreach ($i in @($op.PS.Streams.Information.ReadAll())) { $t = [string]$i.MessageData; if ($t.Trim()) { Write-PGApunte 'HOST' $t } }
    if (-not $op.H.IsCompleted) { return }
    if ($script:S.Cola.Count) { return }
    $r = $null; $err = ''
    try { $r = @($op.PS.EndInvoke($op.H)) } catch { $err = $_.Exception.GetBaseException().Message }
    $op.PS.Dispose(); $script:S.Op = $null; $script:S.LineaDe = ''
    $script:S.Vivos = @{}; $script:S.Descargas = @{}; $script:S.Puntos = @{}; $script:S.Bitacoras = @{}
    if ($err) { Write-PGApunte $(if ($err -match '^[Yy]ou stopped') { 'WARN' } else { 'ERROR' }) $err }
    $paro = $script:S.Control.Parar; $script:S.Control.Parar = $false
    if ($op.Callada) { if ($op.Al) { & $op.Al $r $err }; Update-PGBotones; Update-PGLinea; return }
    # The data first, then the notice: that way the line already knows how everything was left.
    $script:S.Tras = @{ Al = $op.Al; R = $r; Err = $err; Paro = $paro; Titulo = $op.Titulo }
    Read-PGFondo 'datos' 'Get-PGAppDatos' @() { param($x) Set-PGDatos $x; $t = $script:S.Tras; $script:S.Tras = $null; if ($t) { if ($t.Err) { if ($t.Paro -or $t.Err -match '^[Yy]ou stopped') { Set-PGAviso '' 'Stopped.' $t.Err } else { Set-PGAviso 'red' "$($t.Titulo): it could not be done." $t.Err } }; if ($t.Al) { & $t.Al $t.R $t.Err } } }
    Update-PGBotones; Update-PGLinea
}

# Every minute, while nothing else is running: did any of the servers that had to open port 445 open it?
function Step-PGEspera {
    if ($script:S.Op -or $script:S.Tras -or ($script:S.Espera -and (Get-Date) -lt $script:S.Espera)) { return }
    $script:S.Espera = (Get-Date).AddSeconds($(if ($script:S.Demo) { 5 } else { 60 }))
    if (-not @(Get-PGEspera | Where-Object { $_ }).Count) { return }
    Read-PGFondo 'espera' 'Test-PGEspera' @() { param($x)
        if (-not $x -or -not @($x.Abiertos).Count) { return }
        $script:S.YaAbrieron = @(@($script:S.YaAbrieron) + @($x.Abiertos) | Where-Object { $_ } | Select-Object -Unique)
        $l = Format-PGAppLista $script:S.YaAbrieron 3; Write-PGApunte 'INFO' "$l opened port 445"
        if ($script:S.Op) { return }
        Set-PGAviso 'green' "$l opened port 445." "$(if ($x.Quedan) { "$($x.Quedan) still waiting. " })Check what else is missing." @(, @('Check', 'requisitos', $true))
    }
}

function Step-PGReloj {
    if (-not $script:S.Mostrada) { Show-PGAlFrente }
    $e = $null; $n = 0; $viv = @{}; $av = $null
    while ($n -lt 400 -and $script:S.Cola.TryDequeue([ref]$e)) {
        $n++; $op = $script:S.Op
        switch ($e.Tipo) {
            'log' { Write-PGApunte $e.Nivel $e.Texto; if ($op) { $op.Ultimo = $e.Texto; if (-not $op.Linea) { $op.Paso = $e.Texto } } }
            'avance' { $av = $e }
            'paso' { if ($op) { $op.Paso = "Step $($e.N) of $($e.De): $($e.Texto)"; $op.Linea = ''; $op.Pct = $null; if ($e.De -eq 1) { $op.Paso = $e.Texto } } }
            'servidor' { $viv[[string]$e.Servidor] = $e }
            'descarga' { $script:S.Descargas[[string]$e.Etiqueta] = $e }
            'oferta' { $script:S.Ofertas[[string]$e.Servidor] = $e }
            'previa' { $script:S.Previas[[string]$e.Servidor] = $e; if ($script:S.Dlg -and $script:S.Dlg.Previa) { & $script:S.Dlg.Previa $e } }
            'estado' {
                # What was being copied either starts or fails: without this it stayed in "Copying".
                $x = if ($viv.ContainsKey([string]$e.Servidor)) { $viv[[string]$e.Servidor] } else { $script:S.Vivos[[string]$e.Servidor] }
                if ($op -and $op.Nombre -in 'instalar', 'continuar' -and $e.Estado -in 'LAUNCHED', 'FAILED', 'DID NOT START', 'ABORTED' -and (-not $x -or $x.Estado -eq 'COPYING')) {
                    $viv[[string]$e.Servidor] = @{ Servidor = [string]$e.Servidor; Estado = $(if ($e.Estado -eq 'LAUNCHED') { 'IN PROGRESS' } else { [string]$e.Estado }); Pct = $null; Mensaje = $(if ($e.Estado -eq 'LAUNCHED') { 'The task started' } else { [string]$e.Detalle }); Inicio = (Get-Date); DNS = ''; Job = '' }
                }
                if (-not $script:S.Refrescar) { $script:S.Refrescar = (Get-Date).AddSeconds([math]::Max(1, $script:S.Tablas.Patching.Rows.Count / 20)) }
            }
            'analisis' { }
            'pregunta' { Show-PGPregunta $e }
        }
    }
    $op = $script:S.Op
    if ($av -and $op) { if ($av.Fin) { $op.Linea = ''; $op.Pct = $null } else { $op.Linea = $av.Texto; $op.Pct = $av.Pct } }
    foreach ($k in $viv.Keys) { if ($op -and $op.Nombre -eq 'rollback') { $viv[$k].Rollback = $true }; $script:S.Vivos[$k] = $viv[$k]; Set-PGFilaViva $viv[$k] }
    if ($op -and $viv.Count) {
        # Together: how many have finished and the mean of the others.
        $t = @($script:S.Vivos.Values); $fin = @($t | Where-Object { $_.Estado -notin 'IN PROGRESS', 'COPYING', 'REBOOTING' }).Count
        $tot = [math]::Max($t.Count, $(if ($op.Nombre -eq 'instalar') { @($op.P.Servidores | Where-Object { $_ }).Count } else { 0 }))
        $op.Linea = "$fin of $tot finished"; $q = @(for ($i = $t.Count; $i -lt $tot; $i++) { 0 }) + @($t | ForEach-Object { if ($_.Estado -notin 'IN PROGRESS', 'COPYING', 'REBOOTING') { 100 } else { [int]$_.Pct } })
        $op.Pct = if ($op.Nombre -eq 'reiniciar') { [int](100 * $fin / $t.Count) } else { [int]($q | Measure-Object -Average).Average }
        Update-PGContadores
    }
    if ($script:S.Descargas.Count -and $op -and $script:S.Tablas.Packages) {
        foreach ($r in $script:S.Tablas.Packages.Rows) { $x = $script:S.Descargas[($r['KB'] -split '/')[0]]; if ($x -and $r['PctTxt'] -ne "$([int]$x.Pct)%") { $r['Trabaja'] = if ([int]$x.Pct -lt 100) { '1' } else { '' }; $r['Pct'] = [int]$x.Pct; $r['PctTxt'] = "$([int]$x.Pct)%"; $r['Texto'] = 'Ready'; $r['Marca'] = '*'; $r['Color'] = 'ink'; $r['MB'] = '{0:N0} MB' -f $x.TotalMB; if ($script:S.Tab -eq 'Packages' -and $script:S.Sub.Packages -ne 'Activity' -and $script:S.Sel.Packages -eq $r['KB']) { Show-PGDetalle } } }
    }
    if ($op) { Update-PGLinea; if ($script:S.Grande -and $script:S.Vivos[$script:S.Grande.Servidor]) { Update-PGGrande $script:S.Vivos[$script:S.Grande.Servidor] $null } }
    if ($script:S.Refrescar -and (Get-Date) -ge $script:S.Refrescar -and $op) { $script:S.Refrescar = $null; $script:S.Bitacoras = @{}; Update-PGDatos }
    Step-PGObrero; Step-PGLecturas; Step-PGEspera
    if ($script:S.CadaReloj) { & $script:S.CadaReloj }
}

#endregion

. (Join-Path $PSScriptRoot 'PatchGuard.Dialogs.ps1')

Export-ModuleMember -Function Test-PGVentana, Start-PGApp
