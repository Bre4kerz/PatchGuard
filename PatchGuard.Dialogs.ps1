<#
    PatchGuard - Actions and dialogs of the window. Loaded by PatchGuard.App.psm1 (it is not run by itself).
    Nothing is installed, rebooted, rolled back or deleted without a dialog that says what is going to happen.
#>

#region Dialog box ---------------------------------------------------------------------------

# Botones: @{ Texto; Accion; Principal; Nombre; Activo; Ayuda }. Firme: Escape does not close it.
function Show-PGDialogo {
    param([string]$Titulo, $Cuerpo, $Botones, [double]$Ancho = 760, [switch]$Firme, [hashtable]$Mas = @{})
    $c = $script:C
    $c.CajaTitulo.Text = $Titulo; $c.Caja.Width = $Ancho; $c.CajaCuerpo.Children.Clear(); $c.CajaBotones.Children.Clear()
    foreach ($x in @($Cuerpo)) { if ($x) { [void]$c.CajaCuerpo.Children.Add($x) } }
    $fin = New-Object Windows.Controls.Border; $fin.Height = 12; [void]$c.CajaCuerpo.Children.Add($fin)
    $script:S.Dlg = $Mas; $script:S.Dlg.Firme = [bool]$Firme; $script:S.Dlg.Botones = @{}
    foreach ($b in @($Botones)) {
        $x = New-PGBoton $b.Texto $b.Accion -Principal:([bool]$b.Principal) -Ayuda ([string]$b.Ayuda)
        if ($b.ContainsKey('Activo')) { $x.IsEnabled = [bool]$b.Activo }
        if ($b.Nombre) { $script:S.Dlg.Botones[$b.Nombre] = $x }
        [void]$c.CajaBotones.Children.Add($x)
    }
    $c.Velo.Visibility = 'Visible'; $c.CajaRodillo.ScrollToTop()
    # The focus starts in the first button (Cancel or Close), never in the one that does something.
    if ($c.CajaBotones.Children.Count) { [void]$script:W.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Input, [Action] { if ($script:S.Dlg) { if ($script:S.Dlg.Foco) { [void]$script:S.Dlg.Foco.Focus() } else { [void]$script:C.CajaBotones.Children[0].Focus() } } }) }
}

function Close-PGDialogo {
    param([switch]$Cancelado)
    $d = $script:S.Dlg; if (-not $d) { return }
    $script:S.Dlg = $null; $script:C.Velo.Visibility = 'Collapsed'; $script:C.CajaCuerpo.Children.Clear()
    # Back to the window: if the search box kept the focus, the keys of the buttons would be typed in it.
    [void]$script:W.Focus()
    # A dialog that was checking something in the background: it is not needed any more.
    if ($d.Prepara -and $script:S.Op -and $script:S.Op.Callada) { $script:S.Control.Parar = $true }
    if ($d.Pregunta -and -not $d.Contestada) { $script:S.Control["R$($d.Pregunta)"] = '' }
    if ($script:S.Pendientes -and $script:S.Pendientes.Count) { $p = $script:S.Pendientes[0]; $script:S.Pendientes = @($script:S.Pendientes | Select-Object -Skip 1); Show-PGPregunta $p }
}

function Show-PGMensaje { param([string]$Titulo, $Texto) Show-PGDialogo -Titulo $Titulo -Cuerpo @(New-PGParrafo $Texto) -Ancho 560 -Botones @(@{ Texto = 'OK'; Principal = $true; Accion = { Close-PGDialogo } }) }

# A question of the engine in the middle of an operation (e.g. a server that did not come back).
function Show-PGPregunta {
    param($E)
    if ($script:S.Dlg) { $script:S.Pendientes = @($script:S.Pendientes | Where-Object { $_ }) + $E; return }
    $b = foreach ($x in @($E.Botones)) { @{ Texto = $x.Texto; Principal = [bool]$x.Principal; Nombre = $x.Clave; Accion = { param($s, $e) $d = $script:S.Dlg; $k = @($d.Botones.Keys | Where-Object { $d.Botones[$_] -eq $s })[0]; $d.Contestada = $true; $script:S.Control["R$($d.Pregunta)"] = $k; Close-PGDialogo } } }
    Show-PGDialogo -Titulo $E.Titulo -Cuerpo @(New-PGParrafo $E.Texto) -Ancho 620 -Firme -Mas @{ Pregunta = $E.Id } -Botones @($b)
    try { $script:W.Activate() | Out-Null } catch { }
}

#endregion

#region Actions of the buttons -----------------------------------------------------------------

function Invoke-PGAccion {
    param([string]$Que)
    $d = $script:S.Datos; if (-not $d) { return }
    $plan = $d.Plan
    # The keys work too: the same limits as the buttons.
    $boton = @($script:C.Herramientas.Children | Where-Object { $_ -is [Windows.Controls.Button] -and $_.Tag -eq $Que })[0]
    if ($boton -and -not $boton.IsEnabled) { if ($script:S.Op -and $Que -ne 'parar') { Show-PGMensaje 'Wait for it to finish' "$($script:S.Op.Titulo) is still running." } elseif (-not $plan) { Set-PGAviso '' 'There is no plan yet.' 'Analyze first: it creates it.' @(, @('Analyze', 'analizar', $true)) }; return }
    switch ($Que) {
        'parar' { if ($script:S.Op) { $script:S.Control.Parar = $true; Write-PGApunte 'WARN' 'You pressed Stop'; Update-PGLinea } }
        'analizar' {
            $ab = @(Get-PGPorVerificar -Todos)
            $go = { Close-PGDialogo; [void](Start-PGOp 'analizar' @{} 'Analyzing' { param($r, $e) if ($e) { return }; $x = @($r | Where-Object { $_ -and $_.PSObject.Properties['Servidores'] })[-1]; if ($x.Plan -and $x.SinAprobar) { Show-PGDlgAnillos -Reglas } elseif (-not $x.Plan) { Set-PGAviso 'green' 'Analysis finished.' "$($x.Servidores) servers read. There is nothing that PatchGuard can install." } } -Exclusiva) }
            if ($ab.Count) { Show-PGDialogo -Titulo 'Analyze again?' -Ancho 600 -Cuerpo @(New-PGParrafo "Not finished yet: $(Format-PGAppLista @($ab | ForEach-Object { $_.Servidor }) 6). They are not lost: Verify and Reboot still include them, and the rings you chose are kept for the servers that are still behind.") -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Analyze'; Principal = $true; Accion = $go }) } else { & $go }
        }
        'anillos' { Show-PGDlgAnillos }
        'oferta' {
            $s = @(Get-PGFilasInstalables -Plan $plan | ForEach-Object { $_.Servidor } | Select-Object -Unique)
            if (-not $s.Count) { Show-PGMensaje 'Nobody to ask' 'No server of the plan is approved yet. Approve them in Rings.'; return }
            $script:S.Ofertas = @{}
            [void](Start-PGOp 'oferta' @{ Plan = $plan; Servidores = $s } 'Checking what each server offers' { param($r, $e) if ($e) { return }; $n = @($script:S.Ofertas.Keys | Where-Object { @($script:S.Ofertas[$_].Codigos | Where-Object { $_ -match 'NOT OFFERED' }).Count -or $script:S.Ofertas[$_].Estado -ne 'OK' } | Sort-Object); Set-PGIrA 'Packages'; Set-PGSub 'What each server offers'; if ($n.Count) { Set-PGAviso 'amber' "$(Format-PGAppLista $n 5) would not get everything from its own source." 'Install from this machine, or approve those KBs in WSUS.' } else { Set-PGAviso 'green' 'Every server is offered its patches.' '' } } -Exclusiva)
        }
        'descargar' { [void](Start-PGOp 'descargar' @{ Plan = $plan } 'Downloading packages' { param($r, $e) if ($e) { return }; $x = @($r | Where-Object { $_ -and $_.PSObject.Properties['Bloqueado'] })[-1]
            if ($x.Bloqueado) { Show-PGDialogo -Titulo 'This machine cannot reach the Microsoft Update Catalog' -Cuerpo @((New-PGParrafo $x.Motivo), (New-PGParrafo "The network (firewall, web filter or proxy) is cutting it. You can:"), (New-PGTexto "1. Allow once: www.catalog.update.microsoft.com (443), download.windowsupdate.com (80) and dl.delivery.mp.microsoft.com (80)." '32,4,18,2'), (New-PGTexto '2. Install from Windows Update or WSUS: each server downloads its own.' '32,4,18,2'), (New-PGTexto '3. Download the files on another machine (the page has the links) and use Import a file.' '32,4,18,2')) -Botones @(@{ Texto = 'Close'; Accion = { Close-PGDialogo } }, @{ Texto = 'Open the page with the links'; Principal = $true; Accion = { Close-PGDialogo; Open-PGRuta (Join-Path (Join-Path $script:S.Raiz 'Packages') 'Manual_download.html') } }) }
            elseif ($x.Ok) { Set-PGAviso 'green' 'The packages are ready.' '' } else { Set-PGAviso 'amber' 'Some packages were not downloaded.' 'The reason is in Activity.' } }) }
        'instalar' { Show-PGDlgInstalar }
        'manual' { Show-PGDlgManual }
        'continuar' { Show-PGDlgContinuar }
        'verificar' { Start-PGVerificar }
        'revisar' { Show-PGDlgRevisar }
        'reiniciar' { Show-PGDlgReiniciar }
        'programar' { Show-PGDlgReiniciar -Modo 'fecha' }
        'rollback' { Show-PGDlgRollback }
        'diferir' { Show-PGDlgDiferir }
        'restaurarwu' { Show-PGDlgRestaurarWU }
        'inventario' { [void](Start-PGOp 'inventario' @{} 'Reading the inventory' { param($r, $e) if ($e) { return }; $x = @($r | Where-Object { $_ -and $_.PSObject.Properties['SinAcceso'] })[-1]; Set-PGAviso 'green' "$($x.Servidores) servers read." $(if ($x.SinAcceso) { "$($x.SinAcceso) without access: Check access says why." } else { '' }) }) }
        'leeruno' { $n = $script:S.Sel.Inventory; $s = Get-PGSrv $n; [void](Start-PGOp 'leeruno' @{ Servidor = $n; DNS = $(if ($s) { $s.DNS }) } "Reading $n" { param($r, $e) if ($e) { return }; $x = @($r | Where-Object { $_ -and $_.PSObject.Properties['Acceso'] })[-1]; if (-not $x.Acceso) { Set-PGAviso 'amber' "$($x.Servidor) could not be read." $x.Error } }) }
        'agregar' { Show-PGDlgAgregar }
        'excluir' { Show-PGDlgExcluir }
        'acceso' { Set-PGIrA 'Requirements'; Invoke-PGAccion 'requisitos' }
        'fuentes' { [void](Start-PGOp 'fuentes' @{ Forzar = $false } 'Updating the vulnerabilities' { param($r, $e) if (-not $e) { Set-PGAviso 'green' 'The vulnerabilities are up to date.' $(if (@($r)[-1].Comparado) { 'The saved inventory was compared with them.' } else { '' }) } }) }
        'fuentesforzar' { [void](Start-PGOp 'fuentes' @{ Forzar = $true } 'Downloading everything again' { param($r, $e) if (-not $e) { Set-PGAviso 'green' 'Everything was downloaded again.' '' } }) }
        'vigilancia' { Open-PGRuta (Join-Path $script:S.Raiz 'vigilancia.json') }
        'importar' { Import-PGArchivo }
        'carpetapaquetes' { Open-PGRuta (Join-Path $script:S.Raiz 'Packages') }
        'carpetareportes' { Open-PGRuta (Join-Path $script:S.Raiz 'Reports') }
        { $_ -in 'reporte', 'reportetodo' } { [void](Start-PGOp 'reporte' @{ Todo = ($Que -eq 'reportetodo') } 'Generating the report' { param($r, $e) if ($e) { return }; $h = [string]@($r | Where-Object { $_ -and $_.PSObject.Properties['Html'] })[-1].Html; $script:S.Sel.Reportes = $h; Set-PGTabla 'Reportes' @(Get-PGAppReportes) ''; Update-PGBotones; Show-PGDetalle; Set-PGAviso 'green' 'The report is ready.' '' @(, @('Open', 'abrirreporte', $true)) }) }
        'abrirreporte' { if ($script:S.Sel.Reportes) { Open-PGRuta $script:S.Sel.Reportes } }
        'correo' { Show-PGDlgCorreo }
        'borrarreporte' { Show-PGDlgBorrar }
        'requisitos' { [void](Start-PGOp 'requisitos' @{ Dominio = $true } 'Checking this machine and the servers' { }) }
        'requisitoslocal' { [void](Start-PGOp 'requisitos' @{} 'Checking this machine' { }) }
        'requisitosuno' { Show-PGDlgUno }
        'reparar' { Show-PGDlgReparar }
        'arreglar' { Show-PGDlgArreglar }
        'politica' { Show-PGDlgPolitica }
        'abrirya' { Show-PGDlgAbrirYa }
        'cerrarfirewall' { Show-PGDlgCerrarFw }
        'ajustes' { Show-PGDlgAjustes }
        'exportar' { Export-PGTablaCsv }
    }
}
function Set-PGSub { param([string]$Nombre) foreach ($r in $script:C.DetPestanas.Children) { if ($r.Tag -eq $Nombre) { $r.IsChecked = $true } } }
function Start-PGVerificar { param([string[]]$Servidores) [void](Start-PGOp 'verificar' @{ Plan = $script:S.Datos.Plan; Servidores = $Servidores } 'Verifying' { param($r, $e) if ($e) { return }; if (@(Get-PGServiciosCaidos).Count) { Show-PGDlgRevisar } } -Exclusiva) }

#endregion

#region Rings --------------------------------------------------------------------------------

function Show-PGDlgAnillos {
    param([switch]$Reglas)
    $d = $script:S.Datos; $l = @(Get-PGAppAnillos -Plan $d.Plan -Config $d.Config -Reglas:$Reglas)
    if (-not $l.Count) { Show-PGMensaje 'Nothing to approve' 'The plan has nothing that PatchGuard can install.'; return }
    $script:S.An = @{}; $ops = @('No ring') + @(1..[math]::Max(4, [int](@($l | Where-Object { $_.Anillo -match '^\d+$' } | ForEach-Object { [int]$_.Anillo }) + 0 | Measure-Object -Maximum).Maximum) | ForEach-Object { "Ring $_" })
    $filas = foreach ($x in $l) {
        if ($x.Manual) { , @('', @('b', $x.Servidor), $(if ($x.Rol) { $x.Rol } else { '' }), @('m', $x.Parches), 'Manual', @('d', $x.Porque)) }
        else {
            $m = New-PGMarca $null $x.Aprobado '18,0,0,0'; $m.IsEnabled = -not $x.Hecho
            $o = if ($x.Anillo -eq 'DEFERRED') { @('Set aside') + $ops } else { $ops }
            $k = New-PGLista $o $(if ($x.Anillo -match '^\d+$') { "Ring $($x.Anillo)" } elseif ($x.Anillo -eq 'DEFERRED') { 'Set aside' } else { 'No ring' }); $k.Margin = '16,2,4,2'; $k.IsEnabled = -not $x.Hecho
            $m.Tag = $x.Servidor; $k.Tag = $x.Servidor
            $script:S.An[$x.Servidor] = @{ Marca = $m; Lista = $k; Hecho = $x.Hecho }
            # Without a ring it cannot be approved.
            $k.Add_SelectionChanged({ param($s, $e) $a = $script:S.An[[string]$s.Tag]; if ($s.SelectedItem -eq 'No ring') { $a.Marca.IsChecked = $false }; Update-PGCuentaAnillos })
            $m.Add_Click({ param($s, $e) $a = $script:S.An[[string]$s.Tag]; if ($s.IsChecked -and $a.Lista.SelectedItem -eq 'No ring') { $a.Lista.SelectedItem = 'Ring 1' }; Update-PGCuentaAnillos })
            , @($m, @('b', $x.Servidor), $x.Rol, @('m', $x.Parches), $k, $(if ($x.Hecho) { , @('d', 'Already installed with this plan') } else { , @($(if ($x.Porque -match 'wrong|rolled') { 'amber' } else { 'd' }), $x.Porque) }))
        }
    }
    $t = New-PGRodillo (New-PGRejilla @(76, '1*', '1.1*', '1.5*', 138, '2.2*') @('Approve', 'Server', 'Role', 'Patches', 'Ring', 'Why') $filas) 430
    Show-PGDialogo -Titulo $(if ($Reglas) { 'Proposed rings' } else { 'Rings and approval' }) -Ancho 980 -Mas @{ Cuenta = $null } -Cuerpo @((New-PGParrafo @('Ring 1 gets the patch first. The next ring does not open until the one before is verified. ', @('d', 'Approving does not install anything.')) '18,12,18,10'), $t) -Botones @(
        @{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }
        @{ Texto = 'Use the rules'; Ayuda = 'Pilots first, then servers without a role, and the web servers last. The rules are in Settings'; Accion = { Close-PGDialogo; Show-PGDlgAnillos -Reglas } }
        @{ Texto = 'Approve'; Nombre = 'si'; Principal = $true; Accion = {
                if (-not (Enter-PGExclusivo)) { return }
                $c = @{}; foreach ($k in $script:S.An.Keys) { $a = $script:S.An[$k]; if (-not $a.Hecho) { $r = [string]$a.Lista.SelectedItem; $c[$k] = @{ Anillo = $(if ($r -eq 'No ring') { 'NO RING' } elseif ($r -eq 'Set aside') { 'DEFERRED' } else { $r -replace '\D' }); Aprobado = [bool]$a.Marca.IsChecked } } }
                Set-PGAppAnillos -Plan $script:S.Datos.Plan -Cambios $c; Close-PGDialogo; $script:S.Aviso = $null; Set-PGIrA 'Patching'; Update-PGDatos } })
    Update-PGCuentaAnillos
}
function Update-PGCuentaAnillos { if (-not $script:S.Dlg -or -not $script:S.Dlg.Botones.si) { return }; $n = @($script:S.An.Values | Where-Object { $_.Marca.IsChecked -and -not $_.Hecho }).Count; $script:S.Dlg.Botones.si.Content = if ($n) { "Approve $n server$(if ($n -ne 1) { 's' })" } else { 'Save without approving' } }

#endregion

#region Install --------------------------------------------------------------------------------

# Where the patches come from. Returns the two options.
function New-PGOrigen {
    param($Filas)
    $mb = 0; foreach ($n in @(Get-PGPaquetesNecesarios $Filas)) { $p = Find-PGPaquete -Raiz $script:S.Raiz -Build $n.Build -KBs $n.KBs; if ($p) { $mb += $p.MB } else { $mb = -1; break } }
    $pk = $script:S.Datos.Config.Instalacion.Origen -eq 'Packages'
    $script:S.Dlg0 = @{ Este = (New-PGOpcion @('This machine ', @('d', $(if ($mb -lt 0) { 'sent over the network; what is missing is downloaded first' } else { 'sent over the network, the packages are ready' }))) $pk 'org'); Suyo = (New-PGOpcion @('Windows Update or WSUS ', @('d', "each server downloads its own$(if (@($Filas | Where-Object { $_.Componente -like 'SQL *' }).Count) { '. SQL always goes from this machine' })")) (-not $pk) 'org') }
    @((New-PGSub 'Take the patches from'), $script:S.Dlg0.Este, $script:S.Dlg0.Suyo)
}
function Get-PGOrigenElegido { if ($script:S.Dlg0.Este.IsChecked) { 'Packages' } elseif ($script:S.Datos.Config.Instalacion.Origen -eq 'MicrosoftUpdate') { 'MicrosoftUpdate' } else { 'Server' } }

# Servers of the plan that can be installed now: not the ones already installed, waiting for a reboot or being installed.
function Get-PGPorInstalar {
    param([string]$Anillo)
    $nombre = Split-Path $script:S.Datos.Plan -Leaf
    foreach ($g in @(Get-PGFilasInstalables -Plan $script:S.Datos.Plan -Anillo $Anillo | Group-Object Servidor)) {
        $u = Get-PGUltimoRegistro $g.Name
        if ($u -and ($u.Estado -in 'LAUNCHED', 'NO RESULT', 'REBOOT', 'PRE-REBOOT', 'REBOOT PENDING', 'FAILED REBOOT', 'INSTALLED', 'SERVICES DOWN', 'SERVICES UNKNOWN', 'ROLLBACK DONE' -or ($u.Estado -in 'VERIFIED', 'ROLLED BACK' -and $u.Plan -eq $nombre))) { continue }
        [pscustomobject]@{ Servidor = $g.Name; DNS = $g.Group[0].DNS; Rol = [string]$g.Group[0].Rol; Anillo = [string]$g.Group[0].Anillo; KB = (@($g.Group | ForEach-Object { $_.KB } | Where-Object { $_ } | Select-Object -Unique) -join ', '); Filas = @($g.Group); SQL = [bool]@($g.Group | Where-Object { $_.Componente -like 'SQL *' }).Count }
    }
}

# Table of the dialog with the check of what works now, done while you read it.
function New-PGTablaInstalar {
    param($Lista, [switch]$ConRol, [bool]$Marcados = $true)
    $script:S.In = @{}
    $f = foreach ($x in $Lista) {
        $m = New-PGMarca $null $Marcados '18,0,0,0'; $m.Tag = $x.Servidor; $m.Add_Click({ Update-PGCuentaInstalar })
        $t = New-PGTexto (, @('d', $(if ($Marcados) { 'Checking...' } else { 'Not checked yet' }))) '16,4,4,4'
        $script:S.In[$x.Servidor] = @{ Marca = $m; Texto = $t; X = $x; Malas = @(); Visto = $false }
        $c = @($m, @('b', $x.Servidor)); if ($ConRol) { $c += $(if ($x.Anillo -eq 'MANUAL') { $x.Rol } else { "$($x.Rol) (ring $($x.Anillo))".Trim() }) }; $c += , @('m', $x.KB); $c += $t; , $c
    }
    New-PGRodillo (New-PGRejilla $(if ($ConRol) { @(76, '1*', '1.5*', '1.7*', '2.2*') } else { @(76, '1*', '2*', '2.4*') }) $(if ($ConRol) { @('Install', 'Server', 'Role', 'Patches', 'What works now') } else { @('Install', 'Server', 'Patches', 'What works now') }) @($f)) 300
}
$script:AlPrevia = { param($E) $x = $script:S.In[[string]$E.Servidor]; if (-not $x) { return }; $x.Visto = $true; $x.Malas = @($E.Malas); if (@($E.Malas).Count) { Set-PGTexto $x.Texto (, @('amber', "$($E.Total - @($E.Malas).Count) of $($E.Total). $(@($E.Malas) -join '; ')")) } else { Set-PGTexto $x.Texto "$($E.Total) checks, all correct" }; Update-PGCuentaInstalar }

function Start-PGPrevias {
    param([string[]]$Servidores)
    if (-not $Servidores.Count) { return }
    foreach ($s in $Servidores) { if (-not $script:S.In[$s].Visto) { Set-PGTexto $script:S.In[$s].Texto (, @('d', 'Checking...')) } }
    if (-not (Get-PGValidacionConfig $script:S.Datos.Config).Salud) { foreach ($s in $Servidores) { $script:S.In[$s].Visto = $true; Set-PGTexto $script:S.In[$s].Texto (, @('d', 'Checks are off in Settings')) }; Update-PGCuentaInstalar; return }
    $script:S.Dlg.Prepara = $true
    $ok = Start-PGOp 'previas' @{ Plan = $script:S.Datos.Plan; Servidores = $Servidores } 'Checking what works now' {
        param($r, $e)
        if ($script:S.Dlg) { $script:S.Dlg.Prepara = $false }
        foreach ($k in $script:S.In.Keys) { $x = $script:S.In[$k]; if ($x.Marca.IsChecked -and -not $x.Visto) { $x.Visto = $true; Set-PGTexto $x.Texto (, @('d', "It could not be checked before. The installation does its own checks")) } }
        Update-PGCuentaInstalar
    } -Exclusiva -Callada
    if (-not $ok) { $script:S.Dlg = $script:S.Dlg }
}

function Update-PGCuentaInstalar {
    $d = $script:S.Dlg; if (-not $d -or -not $d.Botones.si) { return }
    $van = @($script:S.In.Values | Where-Object { $_.Marca.IsChecked }); $n = $van.Count
    $mal = @($van | Where-Object { @($_.Malas).Count } | ForEach-Object { $_.X.Servidor } | Sort-Object)
    $falta = @($van | Where-Object { -not $_.Visto } | ForEach-Object { $_.X.Servidor })
    # In the manual ones they are checked as you choose them.
    if ($falta.Count -and -not $script:S.Op) { Start-PGPrevias $falta }
    $ocupado = [bool]$script:S.Op
    $b = $d.Botones.si; $b.Content = if ($ocupado -and $n) { 'Checking what works now...' } else { "Install $n server$(if ($n -ne 1) { 's' })" }
    $b.IsEnabled = $n -gt 0 -and -not $ocupado -and -not $d.Bloqueo -and (-not $d.Respaldo -or $d.Respaldo.IsChecked)
    $d.Botones.simular.IsEnabled = $n -gt 0 -and -not $ocupado
    if ($d.Botones.fuera) { $d.Botones.fuera.Visibility = if ($mal.Count) { 'Visible' } else { 'Collapsed' }; $d.Botones.fuera.Content = "Leave $(if ($mal.Count -eq 1) { $mal[0] } else { "those $($mal.Count)" }) out" }
    if ($d.Nota) {
        $d.Nota.Visibility = if ($mal.Count) { 'Visible' } else { 'Collapsed' }
        if ($mal.Count) { Set-PGTexto $d.Nota @(@('b', "$(Format-PGAppLista $mal 4) already fail$(if ($mal.Count -eq 1) { 's' }) before installing. "), 'If you go on, it is written down and the patch is not blamed for it.') }
    }
    if ($d.Avisos) {
        $t = @(); $q = @($van | Where-Object { $_.X.SQL } | ForEach-Object { $_.X.Servidor }); if ($q.Count) { $t += "$(Format-PGAppLista $q): the SQL installer stops and starts ALL its instances, usually 10 to 40 minutes. Make sure there are no jobs, backups or users." }
        $dc = @($van | Where-Object { ($_.X.Rol -split ',\s*') -contains 'DC' }); if ($dc.Count -gt 1) { $t += "$($dc.Count) domain controllers: they are installed one at a time, and must be rebooted at different times." }
        $cl = @($van | Where-Object { ($_.X.Rol -split ',\s*') -contains 'Cluster' }); if ($cl.Count) { $t += 'PatchGuard does not move the roles of a cluster: drain the node first.' }
        $mv = @($van | Where-Object { $_.X.Anillo -ne 'MANUAL' } | ForEach-Object { $_.X.Servidor }); if ($mv.Count) { $t += "$(Format-PGAppLista $mv) move$(if ($mv.Count -eq 1) { 's' }) to manual in the plan." }
        $d.Avisos.Visibility = if ($t.Count) { 'Visible' } else { 'Collapsed' }; $d.Avisos.Text = $t -join "`n"
    }
}

function Show-PGDlgInstalar {
    param([string]$Anillo = '')
    $d = $script:S.Datos
    $todos = @(Get-PGPorInstalar | Where-Object { $_.Anillo -match '^\d+$|^DEFERRED$' })
    $an = @($todos | ForEach-Object { $_.Anillo } | Select-Object -Unique | Sort-Object { if ($_ -eq 'DEFERRED') { 99 } else { [int]$_ } })
    if (-not $an.Count) {
        $m = @(Get-PGPorInstalar 'MANUAL'); $sin = @(Get-PGAppAnillos -Plan $d.Plan -Config $d.Config | Where-Object { -not $_.Manual -and -not $_.Aprobado -and -not $_.Hecho })
        Show-PGDialogo -Titulo 'There is no ring to install' -Ancho 560 -Cuerpo @(New-PGParrafo $(if ($sin.Count) { "$(Format-PGAppLista @($sin | ForEach-Object { $_.Servidor }) 6) $(if ($sin.Count -eq 1) { 'is' } else { 'are' }) not approved." } elseif ($m.Count) { "Only the manual ones are left: $(Format-PGAppLista @($m | ForEach-Object { $_.Servidor }) 6)." } else { 'What was approved is already installed.' })) -Botones @(@(@{ Texto = 'Close'; Accion = { Close-PGDialogo } }) + @(if ($sin.Count) { @{ Texto = 'Rings'; Principal = $true; Accion = { Close-PGDialogo; Show-PGDlgAnillos } } } elseif ($m.Count) { @{ Texto = 'Install manual'; Principal = $true; Accion = { Close-PGDialogo; Show-PGDlgManual } } }))
        return
    }
    if (-not $Anillo -or $an -notcontains $Anillo) { $Anillo = $an[0] }
    $l = @($todos | Where-Object { $_.Anillo -eq $Anillo }); $nom = if ($Anillo -eq 'DEFERRED') { 'the ones set aside' } else { "ring $Anillo" }
    $blo = @(); if ($Anillo -match '^\d+$') { $blo = @(Get-PGBloqueoAnillo $d.Plan ([int]$Anillo) | Sort-Object -Unique) }
    $cu = @()
    if ($an.Count -gt 1) { $p = New-Object Windows.Controls.StackPanel; $p.Orientation = 'Horizontal'; $p.Margin = '18,12,18,6'; [void]$p.Children.Add((New-PGTexto (, @('b', 'Which one')) '0,0,16,0')); foreach ($a in $an) { $o = New-PGOpcion $(if ($a -eq 'DEFERRED') { 'Set aside' } else { "Ring $a" }) ($a -eq $Anillo) 'anillo' '0,0,20,0'; $o.Tag = $a; $o.Add_Click({ param($s, $e) $x = [string]$s.Tag; if ($script:S.Op) { $script:S.Tras2 = $x; Close-PGDialogo; Start-PGCuandoLibre { Show-PGDlgInstalar $script:S.Tras2 } } else { Close-PGDialogo; Show-PGDlgInstalar $x } }); [void]$p.Children.Add($o) }; $cu += $p }
    $cu += New-PGTablaInstalar $l
    $nota = New-PGParrafo '' '18,10,18,4'; $nota.Visibility = 'Collapsed'; $cu += $nota
    if ($blo.Count) { $cu += New-PGParrafo @(@('red', 'It is not its turn yet. '), "Still to be verified: $(Format-PGAppLista $blo 6).") '18,10,18,4' }
    $cu += New-PGOrigen @($l | ForEach-Object { $_.Filas })
    $cu += New-PGParrafo @(@('b', 'Before it starts'), " each server saves a restore point; without it nothing is installed.`n", @('d', 'It does not reboot any server. That is ordered later.')) '18,16,18,4'
    Show-PGDialogo -Titulo "Install $nom" -Cuerpo $cu -Ancho 820 -Mas @{ Previa = $script:AlPrevia; Nota = $nota; Bloqueo = [bool]$blo.Count; Anillo = $Anillo } -Botones @(
        @{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }
        @{ Texto = 'Simulate'; Nombre = 'simular'; Ayuda = 'Says what it would do, without doing it'; Accion = { Start-PGInstalar -Simular } }
        @{ Texto = 'Leave out'; Nombre = 'fuera'; Accion = { foreach ($x in $script:S.In.Values) { if (@($x.Malas).Count) { $x.Marca.IsChecked = $false } }; Update-PGCuentaInstalar } }
        @{ Texto = 'Install'; Nombre = 'si'; Principal = $true; Accion = { Start-PGInstalar } })
    if ($blo.Count) { foreach ($k in $script:S.In.Keys) { $script:S.In[$k].Visto = $true; Set-PGTexto $script:S.In[$k].Texto (, @('d', 'Checked when its turn comes')) } } else { Start-PGPrevias @($l | ForEach-Object { $_.Servidor }) }
    Update-PGCuentaInstalar
}

# If something is still being cut, waits for it without stopping the window.
function Start-PGCuandoLibre { param([scriptblock]$Que) $script:S.AlLibre = $Que; $script:S.CadaReloj = { if (-not $script:S.Op) { $script:S.CadaReloj = $null; & $script:S.AlLibre } } }

function Show-PGDlgManual {
    $d = $script:S.Datos
    $m = @(Get-PGPorInstalar 'MANUAL')
    $nombre = Split-Path $d.Plan -Leaf
    # Servers of other rings can also be installed here: they are moved to manual.
    $o = @(foreach ($x in @(Get-PGNoManualesInfo $d.Plan)) { $u = Get-PGUltimoRegistro $x.Servidor; if ($u -and $u.Plan -eq $nombre -and $u.Estado -notin 'FAILED', 'ABORTED', 'DID NOT START', 'NOT REACHED', 'INTERRUPTED') { continue }; $f = @($d.Filas | Where-Object { $_.Servidor -eq $x.Servidor -and $_.Accion -eq 'Install' }); [pscustomobject]@{ Servidor = $x.Servidor; DNS = $f[0].DNS; Rol = $x.Rol; Anillo = $x.Anillo; KB = (@($f | ForEach-Object { $_.KB } | Where-Object { $_ } | Select-Object -Unique) -join ', '); Filas = $f; SQL = [bool]@($f | Where-Object { $_.Componente -like 'SQL *' }).Count } })
    if (-not $m.Count -and -not $o.Count) { Show-PGMensaje 'Nothing to install by hand' 'There are no manual servers with patches left in this plan.'; return }
    $res = New-PGMarca @('I have a recent, reviewed backup of each one ', @('d', 'without it nothing is installed')) $false; $res.Add_Click({ Update-PGCuentaInstalar })
    $av = New-PGTexto (, @('amber', '')) '18,10,18,2'; $av.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, 'Amber'); $av.Visibility = 'Collapsed'
    $nota = New-PGParrafo '' '18,10,18,4'; $nota.Visibility = 'Collapsed'
    $cu = @((New-PGParrafo @('Choose the ones for today. ', @('d', 'Domain controllers, Exchange and cluster nodes are installed one at a time.')) '18,12,18,8'), (New-PGTablaInstalar @($m + $o) -ConRol -Marcados $false), $nota, $av) + @(New-PGOrigen @(@($m + $o) | ForEach-Object { $_.Filas })) + @((New-PGSub 'Before it starts'), $res, (New-PGParrafo (, @('d', 'A restore point is saved in each server. It does not reboot any of them.')) '18,6,18,4'))
    Show-PGDialogo -Titulo 'Install manual servers' -Cuerpo $cu -Ancho 900 -Mas @{ Previa = $script:AlPrevia; Nota = $nota; Avisos = $av; Respaldo = $res; Anillo = 'MANUAL' } -Botones @(
        @{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }
        @{ Texto = 'Simulate'; Nombre = 'simular'; Accion = { Start-PGInstalar -Simular } }
        @{ Texto = 'Install'; Nombre = 'si'; Principal = $true; Accion = { Start-PGInstalar } })
    Update-PGCuentaInstalar
}

function Start-PGInstalar {
    param([switch]$Simular)
    $d = $script:S.Dlg; $van = @($script:S.In.Values | Where-Object { $_.Marca.IsChecked } | ForEach-Object { $_.X.Servidor } | Sort-Object); $org = Get-PGOrigenElegido
    # In a simulation nothing is written, not even the move to manual.
    $mov = @(if (-not $Simular -and $d.Anillo -eq 'MANUAL') { $script:S.In.Values | Where-Object { $_.Marca.IsChecked -and $_.X.Anillo -ne 'MANUAL' } | ForEach-Object { $_.X.Servidor } })
    if ($Simular -and $d.Anillo -eq 'MANUAL') { $van = @($script:S.In.Values | Where-Object { $_.Marca.IsChecked -and $_.X.Anillo -eq 'MANUAL' } | ForEach-Object { $_.X.Servidor }); if (-not $van.Count) { Show-PGMensaje 'Nothing to simulate' 'Those servers are still in their ring: they are only moved to manual when they are installed.'; return } }
    $tit = if ($Simular) { 'Simulating' } elseif ($d.Anillo -eq 'MANUAL') { "Installing $(Format-PGAppLista $van 3)" } elseif ($d.Anillo -eq 'DEFERRED') { 'Installing the ones set aside' } else { "Installing ring $($d.Anillo)" }
    $p = @{ Plan = $script:S.Datos.Plan; Anillo = $d.Anillo; Servidores = $van; Origen = $org; Simular = [bool]$Simular; Mover = $mov }
    Close-PGDialogo; Set-PGIrA 'Patching'
    $script:S.Desde = $script:S.Registro.Count
    if ($Simular) { [void](Start-PGOp 'instalar' $p $tit { param($r, $e) if ($e) { return }; $l = @($script:S.Registro | Select-Object -Skip $script:S.Desde | Where-Object { $_.Nivel -in 'INFO', 'WARN' -and $_.Texto -match 'SIMULATION|skipped|not started|missing' }); $f = New-Object Windows.Controls.StackPanel; foreach ($x in $l) { [void]$f.Children.Add((New-PGTexto $(if ($x.Nivel -eq 'WARN') { , @('amber', $x.Texto) } else { ($x.Texto -replace '^SIMULATION ' -replace ' -> ', ', then ' -replace '\(source: Packages\)', 'from this machine' -replace '\(source: \w+\)', 'from Windows Update or WSUS') }) '18,5')) }; Show-PGDialogo -Titulo 'This is what it would do' -Cuerpo @((New-PGParrafo (, @('d', 'Nothing was installed.')) '18,12,18,6'), (New-PGRodillo $f 380)) -Botones @(@{ Texto = 'Close'; Principal = $true; Accion = { Close-PGDialogo } }) } -Exclusiva) }
    else { if ($van.Count) { $script:S.Sel.Patching = $van[0]; $script:S.Sub.Patching = 'Installation'; $script:S.DetTab = ''; Show-PGDetalle }; $script:S.Van = $van; [void](Start-PGOp 'instalar' $p $tit { param($r, $e) if ($e) { return }; Show-PGResultado $script:S.Van } -Exclusiva) }
}

# After installing: what did not start has no record, so it is said here.
function Show-PGResultado {
    param([string[]]$Servidores)
    $no = @($script:S.Registro | Select-Object -Skip $script:S.Desde | Where-Object { $_.Nivel -eq 'WARN' -and $_.Texto -match '^([^:]+): (skipped|not started|FAILED (?!REBOOT)|DID NOT START|ABORTED)' } | ForEach-Object { $_.Texto -replace '^([^:]+): (FAILED|DID NOT START|ABORTED) ', '$1: ' } | Select-Object -Unique)
    if ($no.Count) { Show-PGDialogo -Titulo "$($no.Count) server$(if ($no.Count -ne 1) { 's were' } else { ' was' }) not installed" -Cuerpo @((New-PGRodillo $(& { $f = New-Object Windows.Controls.StackPanel; foreach ($x in $no) { [void]$f.Children.Add((New-PGParrafo $x '18,10,18,0')) }; $f }) 380)) -Botones $(if (@(Get-PGArreglables).Count) { @(@{ Texto = 'Close'; Accion = { Close-PGDialogo } }, @{ Texto = 'Fix and install'; Principal = $true; Accion = { Close-PGDialogo; Show-PGDlgArreglar } }) } else { , @{ Texto = 'Close'; Principal = $true; Accion = { Close-PGDialogo } } }) }
}

function Show-PGDlgContinuar {
    $c = @(Get-PGPorContinuar $script:S.Datos.Plan); if (-not $c.Count) { Show-PGMensaje 'Nothing to continue' 'No server is waiting for its next patch.'; return }
    $man = @($c | Where-Object { $_.Anillo -eq 'MANUAL' } | ForEach-Object { $_.Servidor })
    $cu = @((New-PGParrafo 'They already rebooted after the first patch. Now the rest of the plan is installed on them.'), (New-PGRejilla @('1*', '1*', '3*') @('Server', 'Ring', 'What is left') @($c | ForEach-Object { , @(@('b', $_.Servidor), $(if ($_.Anillo -eq 'MANUAL') { 'Manual' } else { $_.Anillo }), $_.Detalle) })))
    $res = $null; if ($man.Count) { $res = New-PGMarca "I have a recent, reviewed backup of $(Format-PGAppLista $man)" $false '18,14,18,4'; $res.Add_Click({ $script:S.Dlg.Botones.si.IsEnabled = [bool]$script:S.Dlg.Respaldo.IsChecked }); $cu += $res }
    Show-PGDialogo -Titulo 'Install the next patch' -Cuerpo $cu -Mas @{ Respaldo = $res } -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = "Continue with $($c.Count) server$(if ($c.Count -ne 1) { 's' })"; Nombre = 'si'; Principal = $true; Activo = (-not $man.Count); Accion = { Close-PGDialogo; $script:S.Desde = $script:S.Registro.Count; [void](Start-PGOp 'continuar' @{ Plan = $script:S.Datos.Plan } 'Installing the next patch' { param($r, $e) if (-not $e) { Show-PGResultado @() } } -Exclusiva) } })
}

#endregion

#region Verify, accept, roll back, set aside -------------------------------------------------------

function Show-PGDlgRevisar {
    param([int]$N = 0)
    $c = @(Get-PGServiciosCaidos | Sort-Object Servidor); if (-not $c.Count) { Show-PGMensaje 'Nothing to review' 'Every patched server does what it did before.'; return }
    $x = $c[$N % $c.Count]; $script:S.Rev = @{ X = $x; N = $N }
    $h = $script:S.Datos.Salud[$x.Servidor]; $cu = @(New-PGParrafo "$($x.Detalle)" '18,12,18,8')
    if ($h) {
        $p = @(Get-PGAppPruebas $h); $mal = @($p | Where-Object { $_.Color -in 'red', 'amber' }); $ig = $p.Count - $mal.Count
        $cu += New-PGRejilla @('2*', '1.1*', '2*', '1*') @('Check', 'Before', 'After', 'Result') @($mal | ForEach-Object { , @(@('b', $_.Prueba), $_.Antes, $_.Ahora, @($_.Color, $_.Resultado)) })
        $cu += New-PGParrafo (, @('d', "The other $ig checks are the same as before.")) '18,10,18,2'
    }
    $cu += New-PGParrafo 'Fix it in the server and check again. If it is normal, accept it. If the patch broke it, roll it back.' '18,8,18,2'
    $b = @(@{ Texto = 'Close'; Accion = { Close-PGDialogo } })
    if ($c.Count -gt 1) { $b += @{ Texto = "Next ($($c.Count))"; Accion = { $n = $script:S.Rev.N + 1; Close-PGDialogo; Show-PGDlgRevisar $n } } }
    $b += @{ Texto = 'Accept as it is'; Accion = { $s = $script:S.Rev.X.Servidor; Close-PGDialogo; [void](Start-PGOp 'aceptar' @{ Servidores = @($s) } "Accepting $s" { } -Exclusiva) } }, @{ Texto = 'Roll back'; Accion = { $s = $script:S.Rev.X.Servidor; Close-PGDialogo; Show-PGDlgRollback $s } }, @{ Texto = 'Check again'; Principal = $true; Accion = { $s = $script:S.Rev.X.Servidor; Close-PGDialogo; Start-PGVerificar @($s) } }
    Show-PGDialogo -Titulo "$($x.Servidor) was patched, but something changed" -Cuerpo $cu -Botones $b
}

function Show-PGDlgRollback {
    param([string]$Elegido = '')
    $c = @(Get-PGRollbackInfo | Sort-Object Servidor)
    if (-not $c.Count) { Show-PGMensaje 'Nothing to roll back' 'PatchGuard has not installed anything from this folder that can be uninstalled.'; return }
    $script:S.Rb = @{}
    $f = foreach ($x in $c) { $m = New-PGMarca $null ($x.Servidor -eq $Elegido) '18,0,0,0'; $m.Tag = $x.Servidor; $m.IsEnabled = $false; $m.Add_Click({ Update-PGCuentaRollback }); $t = New-PGTexto (, @('d', 'Reading its restore point...')) '16,4,4,4'; $script:S.Rb[$x.Servidor] = @{ Marca = $m; Texto = $t; Ok = $false; Elegido = ($x.Servidor -eq $Elegido) }; , @($m, @('b', $x.Servidor), (Format-PGAppFecha $x.Inicio -Hora), $t) }
    $en = New-PGMarca 'I understand that those servers become vulnerable again to what the patches fixed' $false '18,14,18,4'; $en.Add_Click({ Update-PGCuentaRollback })
    Show-PGDialogo -Titulo 'Roll back' -Ancho 860 -Mas @{ Entiendo = $en; Prepara = $true } -Cuerpo @((New-PGParrafo 'Uninstalls only what PatchGuard added after the restore point of each server. If a server does not start, this does not help: use the backup or the checkpoint of the machine.' '18,12,18,10'), (New-PGRodillo (New-PGRejilla @(76, '1*', '1.1*', '3.4*') @('Roll back', 'Server', 'Installed', 'Goes back to') @($f)) 320), $en, (New-PGParrafo (, @('d', 'SQL Server updates are not rolled back. It does not reboot: that is ordered later.')) '18,4,18,2')) -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Roll back'; Nombre = 'si'; Principal = $true; Activo = $false; Accion = { $v = @($script:S.Rb.Keys | Where-Object { $script:S.Rb[$_].Marca.IsChecked } | Sort-Object); Close-PGDialogo; Set-PGIrA 'Patching'; $script:S.Sel.Patching = $v[0]; Show-PGDetalle; [void](Start-PGOp 'rollback' @{ Servidores = $v } "Rolling back $(Format-PGAppLista $v 3)" { } -Exclusiva) } })
    [void](Start-PGOp 'puntos' @{ Servidores = @($c | ForEach-Object { $_.Servidor }) } 'Reading the restore points' {
        param($r, $e)
        if ($script:S.Dlg) { $script:S.Dlg.Prepara = $false }
        foreach ($p in @($r | Where-Object { $_ -and $_.PSObject.Properties['Hay'] })) { $x = $script:S.Rb[[string]$p.Servidor]; if (-not $x) { continue }; if ($p.Hay) { $x.Ok = $true; $x.Marca.IsEnabled = $true; Set-PGTexto $x.Texto @("Build $($p.Build), uninstalling $(if (@($p.Agregados).Count) { @($p.Agregados | ForEach-Object { if ($_ -match '(KB\d+)') { $Matches[1] } else { ([string]$_).Split('~')[0] + ' ' + ([string]$_).Split('~')[-1] } }) -join ', ' } else { 'what is worked out on the server' })") } else { $x.Marca.IsChecked = $false; Set-PGTexto $x.Texto (, @('d', $p.Motivo)) } }
        Update-PGCuentaRollback } -Callada)
}
function Update-PGCuentaRollback { $d = $script:S.Dlg; if (-not $d -or -not $d.Entiendo) { return }; $n = @($script:S.Rb.Values | Where-Object { $_.Marca.IsChecked -and $_.Ok }).Count; $d.Botones.si.IsEnabled = $n -and $d.Entiendo.IsChecked; $d.Botones.si.Content = if ($n) { "Roll back $n server$(if ($n -ne 1) { 's' })" } else { 'Roll back' } }

function Show-PGDlgDiferir {
    $p = $script:S.Datos.Plan; if (-not $p) { return }
    $f = @(Get-PGFallidos $p); $a = @(Get-PGDiferidos $p)
    if (-not $f.Count -and -not $a.Count) { Show-PGMensaje 'No failed servers' 'This is for a server that failed and does not let the next ring open. There is none now.'; return }
    $script:S.Df = @{}; $l = @()
    foreach ($x in $f) { $m = New-PGMarca $null $true '18,0,0,0'; $m.Tag = 'fuera'; $script:S.Df[$x.Servidor] = $m; $l += , @($m, @('b', $x.Servidor), "Ring $($x.Anillo)", @('red', 'Failed'), $x.Detalle) }
    foreach ($x in $a) { $m = New-PGMarca $null $false '18,0,0,0'; $m.Tag = 'vuelve'; $script:S.Df[$x.Servidor] = $m; $l += , @($m, @('b', $x.Servidor), "Was in ring $($x.Anillo)", 'Set aside', $x.Detalle) }
    Show-PGDialogo -Titulo 'Set servers aside' -Ancho 900 -Cuerpo @((New-PGParrafo 'A server set aside stays approved but no longer blocks the next ring. You can install it later with Install ring, or put it back.' '18,12,18,10'), (New-PGRodillo (New-PGRejilla @(56, '1*', '1.1*', '0.9*', '4*') @('', 'Server', 'Ring', 'State', 'What happened') $l) 340)) -Botones @(
        @{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }
        @{ Texto = 'Put back in its ring'; Activo = [bool]$a.Count; Accion = { Set-PGDiferidos 'vuelve' } }
        @{ Texto = 'Set aside'; Principal = $true; Activo = [bool]$f.Count; Accion = { Set-PGDiferidos 'fuera' } })
}
function Set-PGDiferidos { param([string]$Que) $v = @($script:S.Df.Keys | Where-Object { $script:S.Df[$_].Tag -eq $Que -and $script:S.Df[$_].IsChecked }); if (-not $v.Count) { return }; if (-not (Enter-PGExclusivo)) { return }; [void](Set-PGDiferido -Plan $script:S.Datos.Plan -Servidores $v -Restaurar:($Que -eq 'vuelve')); Close-PGDialogo; $script:S.Aviso = $null; Update-PGDatos }

function Show-PGDlgRestaurarWU {
    $s = Get-PGSrv $script:S.Sel.Patching
    $t = New-PGCampo $(if ($s) { $s.DNS } else { '' }) 420; $t.Margin = '18,6,18,6'
    Show-PGDialogo -Titulo 'Restore Windows Update' -Ancho 620 -Mas @{ Campo = $t } -Cuerpo @((New-PGParrafo 'PatchGuard pauses the automatic updates of a server while it installs and gives them back when it verifies it. If one was left paused, this puts them as they were.'), (New-PGSub 'Server'), $t) -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Restore'; Principal = $true; Accion = { $n = $script:S.Dlg.Campo.Text.Trim(); if (-not (Test-PGDNSValido $n)) { return }; Close-PGDialogo; [void](Start-PGOp 'restaurarwu' @{ DNS = $n } "Restoring Windows Update on $n" { param($r, $e) if (-not $e) { Set-PGAviso 'green' 'Done.' 'If it was paused by PatchGuard, its updates are as they were before.' } } -Exclusiva) } })
}

#endregion

#region Reboot ------------------------------------------------------------------------------------

function Show-PGDlgReiniciar {
    param([string]$Modo = 'ahora', $Extra = @())
    $d = $script:S.Datos
    $p = @(Get-PGReinicioPendiente $d.Plan -Todos | ForEach-Object { [pscustomobject]@{ Servidor = $_.Servidor; DNS = $_.DNS; Porque = 'Patch installed'; Puesto = $true } })
    # Servers where Windows itself says that it waits for a reboot, even if PatchGuard did not install anything.
    foreach ($s in @(if ($d.Analisis) { $d.Analisis.Servidores | Where-Object { $_.Reinicio } })) { if (@($p | ForEach-Object { $_.Servidor }) -notcontains $s.Nombre -and -not @($d.Registros | Where-Object { $_.Servidor -eq $s.Nombre -and [datetime]$_.Inicio -gt [datetime]$d.Analisis.Inventario }).Count) { $p += [pscustomobject]@{ Servidor = $s.Nombre; DNS = $s.DNS; Porque = 'Windows asks for it'; Puesto = $false } } }
    $yo = $d.Maquina
    if (-not $script:S.Demo -and (Test-PGReinicioLocal) -and -not @($p | Where-Object { Test-PGEsEstaMaquina $_.Servidor $_.DNS }).Count) { $p += [pscustomobject]@{ Servidor = $yo; DNS = $yo; Porque = 'Windows asks for it'; Puesto = $false } }
    foreach ($x in @($Extra)) { if ($x -and @($p | ForEach-Object { $_.Servidor }) -notcontains $x.Servidor) { $p += $x } }
    $prog = @($d.Reinicios); $script:S.Rs = @{ Modo = $Modo; Filas = @{}; Orden = $null; Extra = @($Extra | Where-Object { $_ }); Prog = @{} }
    $o1 = New-PGOpcion @('Now ', @('d', 'users get a 30-second warning')) ($Modo -eq 'ahora') 'cuando' '18,12,18,6'; $o1.Tag = 'ahora'
    $o2 = New-PGOpcion @('On a date ', @('d', 'creates a task in each server, with its local time')) ($Modo -eq 'fecha') 'cuando' '18,6,18,6'; $o2.Tag = 'fecha'
    $o3 = New-PGOpcion @('Cancel a scheduled reboot ', @('d', $(if ($prog.Count) { "$($prog.Count) scheduled" } else { 'none scheduled' }))) ($Modo -eq 'cancelar') 'cuando' '18,6,18,10'; $o3.Tag = 'cancelar'; $o3.IsEnabled = [bool]$prog.Count
    foreach ($o in $o1, $o2, $o3) { $o.Add_Click({ param($s, $e) $m = [string]$s.Tag; $x = $script:S.Rs.Extra; if ($m -ne $script:S.Rs.Modo) { $script:S.Tras2 = @{ M = $m; X = $x }; Close-PGDialogo; Start-PGCuandoLibre { Show-PGDlgReiniciar $script:S.Tras2.M $script:S.Tras2.X } } }) }
    $cu = @($o1, $o2, $o3)
    if ($Modo -eq 'cancelar') {
        $f = foreach ($x in $prog) { $m = New-PGMarca $null $true '18,0,0,0'; $script:S.Rs.Prog[[string]$x.Servidor] = @{ Marca = $m; X = $x }; , @($m, @('b', $x.Servidor), $x.Fecha) }
        $cu += New-PGRejilla @(76, '1*', '2*') @('Cancel', 'Server', 'Scheduled for') @($f)
        Show-PGDialogo -Titulo 'Reboot' -Cuerpo $cu -Botones @(@{ Texto = 'Close'; Accion = { Close-PGDialogo } }, @{ Texto = 'Cancel those reboots'; Principal = $true; Accion = { $v = @($script:S.Rs.Prog.Values | Where-Object { $_.Marca.IsChecked } | ForEach-Object { [pscustomobject]@{ Servidor = $_.X.Servidor; DNS = $_.X.DNS } }); if (-not $v.Count) { return }; Close-PGDialogo; [void](Start-PGOp 'cancelarreinicio' @{ Destinos = $v } 'Cancelling reboots' { param($r, $e) if (-not $e) { Show-PGProgramados $r 'cancelled' } } -Exclusiva) } }); return
    }
    $f = foreach ($x in $p) { $m = New-PGMarca $null $x.Puesto '18,0,0,0'; $m.Add_Click({ Update-PGReinicio }); $t = New-PGTexto (, @('d', $(if ($Modo -eq 'ahora') { 'Checking...' } else { '' }))) '16,4,4,4'; $pr = @($prog | Where-Object { $_.Servidor -eq $x.Servidor })[-1]; $script:S.Rs.Filas[$x.Servidor] = @{ Marca = $m; X = $x; Texto = $t }; , @($m, @('b', $x.Servidor), "$($x.Porque)$(if ($pr) { ", scheduled for $($pr.Fecha)" })", $t) }
    if ($p.Count) { $cu += New-PGRodillo (New-PGRejilla @(76, '1*', '1.6*', '2.6*') @('Reboot', 'Server', 'Why', $(if ($Modo -eq 'ahora') { 'When its turn comes' } else { 'Date and time' })) @($f)) 250 } else { $cu += New-PGParrafo 'No server is waiting for a reboot. You can add one by its name.' }
    $fila = New-Object Windows.Controls.StackPanel; $fila.Orientation = 'Horizontal'; $fila.Margin = '18,10,18,4'; $campo = New-PGCampo '' 260; [void]$fila.Children.Add($campo)
    [void]$fila.Children.Add((New-PGBoton 'Add this server' { $n = $script:S.Dlg.Campo.Text.Trim(); if (-not (Test-PGDNSValido $n)) { return }; $s = Get-PGSrv ($n.Split('.')[0].ToUpper()); $x = [pscustomobject]@{ Servidor = $(if ($s) { $s.Nombre } elseif ($n -match '^\d{1,3}(\.\d{1,3}){3}$') { $n } else { $n.Split('.')[0].ToUpper() }); DNS = $(if ($s) { $s.DNS } else { $n }); Porque = 'Added by you'; Puesto = $true }; $script:S.Tras2 = @{ M = $script:S.Rs.Modo; X = @($script:S.Rs.Extra) + $x }; Close-PGDialogo; Start-PGCuandoLibre { Show-PGDlgReiniciar $script:S.Tras2.M $script:S.Tras2.X } })); $cu += $fila
    $mas = @{ Campo = $campo; Prepara = ($Modo -eq 'ahora') }
    if ($Modo -eq 'fecha') {
        $man = (Get-Date).Date.AddHours(22); if ((Get-Date) -gt $man.AddMinutes(-15)) { $man = $man.AddDays(1) }
        $mas.Fecha = New-PGCampo $man.ToString('yyyy-MM-dd HH:mm') 170; $mas.Fecha.Add_TextChanged({ Update-PGReinicio }); $mas.Entre = New-PGCampo '30' 60; $mas.Entre.Add_TextChanged({ Update-PGReinicio })
        $cu += New-PGRejilla @(300, '*') $null @(@('When (yyyy-MM-dd HH:mm)', $mas.Fecha), @('Minutes between domain controllers or cluster nodes', $mas.Entre)) '2,6,0,0' 36
        $mas.Nota = New-PGParrafo '' '18,8,18,2'; $cu += $mas.Nota
        $cu += New-PGParrafo (, @('d', 'There is a 2-minute warning on the screen. If something is being installed at that time, the server is not rebooted. Verify when they are back.')) '18,4,18,2'
        $bt = @{ Texto = 'Schedule'; Nombre = 'si'; Principal = $true; Accion = { $v = $script:S.Rs.Plan; if (-not $v) { return }; Close-PGDialogo; [void](Start-PGOp 'programar' @{ Destinos = $v } 'Scheduling reboots' { param($r, $e) if (-not $e) { Show-PGProgramados $r 'scheduled' } } -Exclusiva) } }
    }
    else {
        $mas.Respaldo = New-PGMarca '' $false '18,10,18,6'; $mas.Respaldo.Visibility = 'Collapsed'; $mas.Respaldo.Add_Click({ Update-PGReinicio }); $cu += $mas.Respaldo
        $mas.Verificar = New-PGMarca @('Verify each one when it is back ', @('d', 'compares the build, the services and the checks')) $true '18,6,18,6'; $cu += $mas.Verificar
        $cu += New-PGParrafo (, @('d', "Each step waits for the previous servers to be back. If one is not back in $($d.Config.Instalacion.EsperaRegresoMin) minutes, it stops and asks you.")) '18,6,18,2'
        $bt = @{ Texto = 'Reboot'; Nombre = 'si'; Principal = $true; Activo = $false; Accion = { Start-PGReinicio } }
    }
    Show-PGDialogo -Titulo 'Reboot' -Cuerpo $cu -Ancho 860 -Mas $mas -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, $bt)
    if ($Modo -eq 'ahora' -and $p.Count) {
        $rol = @{}; foreach ($s in @(if ($d.Analisis) { $d.Analisis.Servidores })) { $rol[[string]$s.Nombre] = $s.Roles }; foreach ($x in $d.Filas) { if ($x.Rol) { $rol[[string]$x.Servidor] = $x.Rol } }
        [void](Start-PGOp 'orden' @{ Destinos = @($p | ForEach-Object { [pscustomobject]@{ Servidor = $_.Servidor; DNS = $_.DNS } }); Roles = $rol } 'Checking the servers to reboot' { param($r, $e) if ($script:S.Dlg) { $script:S.Dlg.Prepara = $false }; if ($e) { Write-PGApunte 'ERROR' $e } else { $script:S.Rs.Orden = @($r | Where-Object { $_ -and $_.PSObject.Properties['Grupo'] }) }; Update-PGReinicio } -Callada)
    }
    Update-PGReinicio
}

function Update-PGReinicio {
    $d = $script:S.Dlg; $r = $script:S.Rs; if (-not $d -or -not $r -or -not $d.Botones.si) { return }
    $van = @($r.Filas.Values | Where-Object { $_.Marca.IsChecked } | ForEach-Object { $_.X })
    if ($r.Modo -eq 'fecha') {
        $r.Plan = $null; $c = Convert-PGFechaHora $d.Fecha.Text; $mm = 0; [void][int]::TryParse($d.Entre.Text.Trim(), [ref]$mm); $err = ''
        if (-not $c) { $err = 'The date is not understood. Example: 2026-12-22 23:30' } elseif ($c -le (Get-Date).AddMinutes(2)) { $err = 'It must be at least 2 minutes from now.' }
        $red = @($van | Where-Object { $n = $_.Servidor; $s = Get-PGSrv $n; $rol = if ($s) { $s.Roles } else { @($script:S.Datos.Filas | Where-Object { $_.Servidor -eq $n })[0].Rol }; @(([string]$rol) -split ',\s*' | Where-Object { $_ -in 'DC', 'Cluster' }).Count } | Sort-Object Servidor)
        if (-not $err -and $red.Count -gt 1 -and $mm -lt 10) { $err = 'Leave at least 10 minutes between domain controllers or cluster nodes.' }
        $k = 0; $pl = @(); foreach ($x in $van) { $h = $c; if (-not $err -and @($red | ForEach-Object { $_.Servidor }) -contains $x.Servidor) { $h = $c.AddMinutes($mm * [array]::IndexOf(@($red | ForEach-Object { $_.Servidor }), $x.Servidor)) }; $pl += [pscustomobject]@{ Servidor = $x.Servidor; DNS = $x.DNS; Cuando = $h } }
        foreach ($f in $r.Filas.Values) { $x = @($pl | Where-Object { $_.Servidor -eq $f.X.Servidor })[0]; Set-PGTexto $f.Texto $(if ($x -and -not $err) { $x.Cuando.ToString('dddd yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::GetCultureInfo('en-US')) } else { '' }) }
        Set-PGTexto $d.Nota $(if ($err) { , @('red', $err) } else { '' }); $d.Nota.Visibility = if ($err) { 'Visible' } else { 'Collapsed' }
        $n = $van.Count; $d.Botones.si.Content = if ($n) { "Schedule $n reboot$(if ($n -ne 1) { 's' })" } else { 'Schedule' }; $d.Botones.si.IsEnabled = $n -gt 0 -and -not $err; if (-not $err) { $r.Plan = $pl }
        return
    }
    if ($null -eq $r.Orden) { return }
    $nom = @($van | ForEach-Object { $_.Servidor }); $ord = @($r.Orden | Where-Object { $nom -contains $_.Servidor })
    $crit = @($ord | Where-Object { $_.Grupo -ne 'OUT' -and @($_.Criticos).Count } | ForEach-Object { $_.Servidor })
    if ($d.Respaldo) { $d.Respaldo.Visibility = if ($crit.Count) { 'Visible' } else { 'Collapsed' }; $d.Respaldo.Content = New-PGTexto @("I have a recent, reviewed backup of $(Format-PGAppLista $crit) ", @('d', 'without it they are left out')) }
    $con = -not $crit.Count -or $d.Respaldo.IsChecked; $paso = 0; $van2 = @()
    foreach ($f in $r.Filas.Values) { Set-PGTexto $f.Texto (, @('d', 'Not chosen')) }
    $jun = @($ord | Where-Object { $_.Grupo -eq 'ALL' }); if ($jun.Count) { $paso = 1; foreach ($x in $jun) { $van2 += $x; Set-PGTexto $r.Filas[$x.Servidor].Texto "Step 1, $(if ($jun.Count -gt 1) { 'together' } else { 'alone' })" } }
    foreach ($x in @($ord | Where-Object { $_.Grupo -in 'ONE', 'HOST', 'SELF' })) {
        if (-not $con -and @($x.Criticos).Count) { Set-PGTexto $r.Filas[$x.Servidor].Texto (, @('amber', 'Left out: needs the backup confirmation')); continue }
        $paso++; $van2 += $x
        Set-PGTexto $r.Filas[$x.Servidor].Texto "Step $paso, $(switch ($x.Grupo) { 'HOST' { 'alone. All its virtual machines stop' } 'SELF' { 'this machine, the last one. PatchGuard closes' } default { if ($x.Roles -contains 'DC') { 'alone, waits for Active Directory to answer' } elseif ($x.Roles -contains 'Cluster') { 'alone. PatchGuard does not move its roles: drain it before' } elseif ($x.Roles -contains 'Veeam') { 'alone. Check first that no backup is running' } else { 'alone, when the previous ones are back' } } })"
    }
    foreach ($x in @($ord | Where-Object { $_.Grupo -eq 'OUT' })) { Set-PGTexto $r.Filas[$x.Servidor].Texto (, @('amber', "Left out: $($x.Motivo)")) }
    $r.Van = $van2; $n = $van2.Count; $d.Botones.si.Content = if ($n) { "Reboot $n server$(if ($n -ne 1) { 's' })" } else { 'Reboot' }; $d.Botones.si.IsEnabled = $n -gt 0 -and -not $script:S.Op
}

function Start-PGReinicio {
    $v = @($script:S.Rs.Van); if (-not $v.Count) { return }; $ver = [bool]$script:S.Dlg.Verificar.IsChecked
    Close-PGDialogo; Set-PGIrA 'Patching'
    [void](Start-PGOp 'reiniciar' @{ Orden = $v; Verificar = $ver } "Rebooting $(Format-PGAppLista @($v | ForEach-Object { $_.Servidor }) 3)" {
        param($r, $e) if ($e) { return }; $x = @($r | Where-Object { $_ -and $_.PSObject.Properties['Bien'] })[-1]
        if ($x.Yo) { Show-PGMensaje 'This machine reboots in a moment' 'There is a 30-second warning (shutdown /a cancels it). When it is back, open PatchGuard again and use Verify.'; return }
        if (@($x.Mal).Count) { Show-PGMensaje "To check: $(Format-PGAppLista @($x.Mal | ForEach-Object { $_.Servidor }))" (@($x.Mal | ForEach-Object { "$($_.Servidor): $($_.Motivo)" }) -join "`n") }
        elseif (@(Get-PGServiciosCaidos).Count) { Show-PGDlgRevisar } else { Set-PGAviso 'green' "$(Format-PGAppLista @($x.Bien) 5) $(if (@($x.Bien).Count -eq 1) { 'is' } else { 'are' }) back." '' }
    } -Exclusiva)
}
function Show-PGProgramados { param($R, [string]$Que) $l = @($R | Where-Object { $_ -and $_.PSObject.Properties['Ok'] }); $m = @($l | Where-Object { -not $_.Ok }); if ($m.Count) { Show-PGMensaje "$($m.Count) could not be $Que" (@($m | ForEach-Object { "$($_.Servidor): $($_.Detalle)" }) -join "`n") } else { Set-PGAviso 'green' "$($l.Count) reboot$(if ($l.Count -ne 1) { 's' }) $Que." '' } }

#endregion

#region Inventory, packages, reports, requirements, settings -------------------------------------------

function Show-PGDlgAgregar {
    $t = New-PGCampo '' 480; $t.Margin = '18,8,18,6'; $n = New-PGParrafo '' '18,4,18,2'
    Show-PGDialogo -Titulo 'Add a server' -Ancho 620 -Mas @{ Campo = $t; Nota = $n; Foco = $t } -Cuerpo @((New-PGParrafo 'Name, IP address or DNS name. Several, separated by commas. The account that runs PatchGuard must be administrator of them.'), $t, $n) -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Add and read'; Principal = $true; Accion = {
                $l = @($script:S.Dlg.Campo.Text -split '[,;\s]+' | Where-Object { $_ }); $m = @($l | Where-Object { -not (Test-PGDNSValido $_) }); if (-not $l.Count) { return }; if ($m.Count) { Set-PGTexto $script:S.Dlg.Nota (, @('red', "Not a valid name: $($m -join ', ')")); return }
                $c = Get-PGAppConfig; $cam = @{ Agregar = @(@($c.Agregar | Where-Object { $_ }) + $l | Select-Object -Unique) }; $q = @($l | ForEach-Object { if ($_ -match '^[\d.]+$') { $_ } else { $_.Split('.')[0] } }); if (@($c.Excluir | Where-Object { $q -contains $_ }).Count) { $cam.Excluir = @($c.Excluir | Where-Object { $_ -and $q -notcontains $_ }) }
                Set-PGAppConfig $cam; Close-PGDialogo
                if ($l.Count -eq 1) { [void](Start-PGOp 'leeruno' @{ Servidor = $(if ($l[0] -match '^[\d.]+$') { $l[0] } else { $l[0].Split('.')[0].ToUpper() }); DNS = $l[0] } "Reading $($l[0])" { param($r, $e) if ($e) { return }; $x = @($r | Where-Object { $_ -and $_.PSObject.Properties['Acceso'] })[-1]; if (-not $x.Acceso) { Set-PGAviso 'amber' "$($x.Servidor) was added, but it could not be read." $x.Error } else { $script:S.Sel.Inventory = $x.Servidor; Set-PGAviso 'green' "$($x.Servidor) was added." 'The next analysis includes it.' } }) } else { Invoke-PGAccion 'inventario' } } })
}
function Show-PGDlgExcluir {
    $n = $script:S.Sel.Inventory
    $u = Get-PGUltimoRegistro $n; $ab = $u -and @(Get-PGPorVerificar -Todos | Where-Object { $_.Servidor -eq $n }).Count
    Show-PGDialogo -Titulo "Exclude ${n}?" -Ancho 600 -Cuerpo @((New-PGParrafo 'PatchGuard stops reading it, reporting it and patching it. Nothing changes in the server. To bring it back: Requirements, Edit settings.'), $(if ($ab) { New-PGParrafo (, @('amber', "It has something unfinished ($($u.Estado.ToLower())). Finish it first.")) })) -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Exclude'; Principal = $true; Accion = { $c = Get-PGAppConfig; $n = $script:S.Sel.Inventory; Set-PGAppConfig @{ Excluir = @(@($c.Excluir | Where-Object { $_ }) + $n | Select-Object -Unique); Agregar = @($c.Agregar | Where-Object { $_ -and $_.Split('.')[0] -ne $n -and $_ -ne $n }) }; $script:S.Sel.Inventory = $null; Close-PGDialogo; Update-PGDatos } })
}

function Import-PGArchivo {
    $a = @()
    if ($script:S.Prueba) { $a = @($script:S.Importar) } else { $o = New-Object Microsoft.Win32.OpenFileDialog; $o.Multiselect = $true; $o.Title = 'Packages (.msu, .cab or .exe)'; $o.Filter = 'Packages|*.msu;*.cab;*.exe'; if ($o.ShowDialog($script:W)) { $a = @($o.FileNames) } }
    if (-not $a.Count) { return }
    $bien = @(); $mal = @()
    foreach ($f in $a) {
        $k = if ((Split-Path $f -Leaf) -match '(?i)kb(\d{6,8})') { "KB$($Matches[1])" } else { '' }
        if (-not $k) { $mal += "$(Split-Path $f -Leaf): its name has no KB number"; continue }
        $r = @($script:S.Tablas.Packages.Rows | Where-Object { ($_['KB'] -split '/') -contains $k -and $_['Servidores'] })
        $dirs = @(if ($r.Count) { $r | ForEach-Object { Join-Path (Join-Path $script:S.Raiz 'Packages') $_['Build'] } } else { Join-Path $script:S.Raiz 'Packages' })
        foreach ($d in ($dirs | Select-Object -Unique)) { try { New-Item $d -ItemType Directory -Force | Out-Null; $script:C.LineaTexto.Text = "Copying $(Split-Path $f -Leaf)..."; $script:W.Dispatcher.Invoke([Windows.Threading.DispatcherPriority]::Render, [Action] { }); Copy-Item -LiteralPath $f $d -Force -ErrorAction Stop; $bien += $k } catch { $mal += "$(Split-Path $f -Leaf): $($_.Exception.Message)" } }
    }
    Update-PGDatos
    if ($mal.Count) { Show-PGMensaje 'Not everything was imported' ($mal -join "`n") } else { Set-PGAviso 'green' "$(Format-PGAppLista @($bien | Select-Object -Unique)) imported." '' }
}

function Show-PGDlgCorreo {
    $c = $script:S.Datos.Config.Correo; $f = Get-PGElegida 'Reportes'
    if (-not $c -or -not $c.Servidor -or -not $c.De) { Show-PGDialogo -Titulo 'The email is not set up' -Ancho 560 -Cuerpo @(New-PGParrafo 'The server and the sender are missing.') -Botones @(@{ Texto = 'Close'; Accion = { Close-PGDialogo } }, @{ Texto = 'Edit settings'; Principal = $true; Accion = { Close-PGDialogo; Show-PGDlgAjustes } }); return }
    $t = New-PGCampo (@($c.Para) -join ', ') 560; $t.Margin = '18,6,18,6'
    Show-PGDialogo -Titulo 'Send the report by email' -Ancho 660 -Mas @{ Campo = $t; Html = [string]$f['Html'] } -Cuerpo @((New-PGPares @(@('Report', $f['Fecha']), @('From', $c.De), @('Server', "$($c.Servidor), port $($c.Puerto)"))), (New-PGSub 'To'), $t, (New-PGParrafo (, @('d', 'A short summary, with the HTML and the CSV attached.')) '18,4,18,2')) -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Send'; Principal = $true; Accion = { $p = @($script:S.Dlg.Campo.Text -split '[,;\s]+' | Where-Object { $_ -match '^[^@\s]+@[^@\s]+$' }); if (-not $p.Count) { return }; $h = $script:S.Dlg.Html; Close-PGDialogo; [void](Start-PGOp 'correo' @{ Html = $h; Para = $p } 'Sending the report' { param($r, $e) if (-not $e) { Set-PGAviso 'green' "Sent to $(@($r | Where-Object { $_ -and $_.PSObject.Properties['Para'] })[-1].Para)." '' } }) } })
}
function Show-PGDlgBorrar { $f = Get-PGElegida 'Reportes'; if (-not $f) { return }; Show-PGDialogo -Titulo 'Delete this report?' -Ancho 560 -Mas @{ Html = [string]$f['Html'] } -Cuerpo @(New-PGParrafo "The report of $(([string]$f['Fecha']) -creplace '^T', 't' -creplace '^Y', 'y') and its CSV are deleted from this machine. It cannot be undone.") -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Delete'; Principal = $true; Accion = { $h = $script:S.Dlg.Html; Close-PGDialogo; foreach ($x in $h, [IO.Path]::ChangeExtension($h, '.csv')) { if (Test-Path -LiteralPath $x) { Remove-Item -LiteralPath $x -Force } }; $script:S.Sel.Reportes = $null; Update-PGDatos } }) }

function Show-PGDlgUno {
    $t = New-PGCampo '' 420; $t.Margin = '18,8,18,6'
    Show-PGDialogo -Titulo 'Check a server' -Ancho 600 -Mas @{ Campo = $t; Foco = $t } -Cuerpo @((New-PGParrafo 'Name, IP address or DNS name. It does not change anything in it, and it does not need to be in the inventory.'), $t) -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Check'; Principal = $true; Accion = { $n = $script:S.Dlg.Campo.Text.Trim(); if (-not (Test-PGDNSValido $n)) { return }; $s = Get-PGSrv ($n.Split('.')[0].ToUpper()); Close-PGDialogo; [void](Start-PGOp 'requisitos' @{ Servidores = @([pscustomobject]@{ Nombre = $(if ($n -match '^[\d.]+$') { $n } else { $n.Split('.')[0].ToUpper() }); DNS = $(if ($s) { $s.DNS } else { $n }); Anillo = '' }) } "Checking $n" { }) } })
}
$script:TxFirewall = "Opens its Windows firewall for remote scheduled tasks, only for this machine. Close firewall (Requirements) leaves it as it was."
$script:TxAcceso = 'Opens its port 445 through WinRM or WMI, and remote scheduled tasks if they are closed, only for this machine. Close firewall leaves it as it was.'
$script:TxEspacio = 'Empties its Windows Update download cache. Windows downloads again what it needs. Nothing else is deleted.'

# What stopped the installation is fixed and the installation starts again, in one click.
function Show-PGDlgArreglar {
    $q = @(Get-PGArreglables); if (-not $q.Count) { Show-PGMensaje 'Nothing to fix' 'What failed cannot be fixed from here: its detail says why.'; return }
    $an = @{}; foreach ($x in $script:S.Datos.Filas) { if ($x.Accion -eq 'Install') { $an[[string]$x.Servidor] = [string]$x.Anillo } }
    $man = @($q | Where-Object { $an[$_.Servidor] -eq 'MANUAL' } | ForEach-Object { $_.Servidor })
    $cu = @((New-PGRejilla @('1*', '4*') @('Server', 'What it does') @($q | ForEach-Object { , @(@('b', $_.Servidor), $(if ($_.Que -eq 'Firewall') { $script:TxFirewall } else { $script:TxEspacio })) })), (New-PGParrafo 'Then it installs again the ones that are ready. It does not reboot any of them.' '18,12,18,4'))
    $res = $null; if ($man.Count) { $res = New-PGMarca "I have a recent, reviewed backup of $(Format-PGAppLista $man)" $false '18,10,18,4'; $res.Add_Click({ $script:S.Dlg.Botones.si.IsEnabled = [bool]$script:S.Dlg.Respaldo.IsChecked }); $cu += $res }
    $script:S.Ar = @{ Q = $q; An = $an }
    Show-PGDialogo -Titulo 'Fix and install' -Cuerpo $cu -Ancho 760 -Mas @{ Respaldo = $res } -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Only fix'; Accion = { $script:S.Ar.Solo = $true; Start-PGArreglar } }, @{ Texto = 'Fix and install'; Nombre = 'si'; Principal = $true; Activo = (-not $man.Count); Accion = { $script:S.Ar.Solo = $false; Start-PGArreglar } })
}
function Start-PGArreglar {
    Close-PGDialogo; $script:S.Desde = $script:S.Registro.Count
    [void](Start-PGOp 'arreglar' @{ Items = $script:S.Ar.Q } "Fixing $(Format-PGAppLista @($script:S.Ar.Q | ForEach-Object { $_.Servidor }) 3)" {
        param($r, $e) if ($e) { return }
        $r = @($r | Where-Object { $_ -and $_.PSObject.Properties['Detalle'] }); $si = @($r | Where-Object { $_.Ok } | ForEach-Object { $_.Servidor }); $no = @($r | Where-Object { -not $_.Ok })
        $script:S.Ar.No = $no
        if ($script:S.Ar.Solo -or -not $si.Count) { if ($no.Count) { Show-PGNoArreglado } else { Set-PGAviso 'green' "$(Format-PGAppLista $si 3) $(if ($si.Count -eq 1) { 'is' } else { 'are' }) ready." 'Install again when you want.' @(, @('Install manual', 'manual', $true)) }; return }
        # One installation per ring and source: each one goes with what was chosen for it.
        $script:S.Ar.Cola = New-Object Collections.Queue
        foreach ($g in @($script:S.Ar.Q | Where-Object { $si -contains $_.Servidor } | Group-Object { "$($script:S.Ar.An[$_.Servidor])|$($_.Origen)" })) { $script:S.Ar.Cola.Enqueue(@{ Anillo = $script:S.Ar.An[$g.Group[0].Servidor]; Origen = $g.Group[0].Origen; Van = @($g.Group | ForEach-Object { $_.Servidor }) }) }
        $script:S.Ar.Todos = $si; Start-PGCuandoLibre { Start-PGArregloSiguiente }
    } -Exclusiva)
}
function Start-PGArregloSiguiente {
    if (-not $script:S.Ar.Cola.Count) { Show-PGResultado $script:S.Ar.Todos; return }
    $x = $script:S.Ar.Cola.Dequeue()
    [void](Start-PGOp 'instalar' @{ Plan = $script:S.Datos.Plan; Anillo = $x.Anillo; Servidores = $x.Van; Origen = $x.Origen; Simular = $false; Mover = @() } "Installing $(Format-PGAppLista $x.Van 3)" { param($r, $e) if ($e) { return }; Start-PGCuandoLibre { Start-PGArregloSiguiente } } -Exclusiva)
}
function Show-PGNoArreglado { $no = $script:S.Ar.No; Show-PGDialogo -Titulo "$(Format-PGAppLista @($no | ForEach-Object { $_.Servidor }) 3) could not be fixed" -Cuerpo @($no | ForEach-Object { New-PGParrafo @(@('b', "$($_.Servidor)  "), $_.Detalle) '18,10,18,0' }) -Botones @(@{ Texto = 'Close'; Principal = $true; Accion = { Close-PGDialogo } }) }

# Servers that answer nothing PatchGuard can use: they open the port by themselves, when they read the group policy.
function Show-PGDlgPolitica {
    $q = @(Get-PGCerrados445); if (-not $q.Count) { Show-PGMensaje 'Nothing to open' 'No server of the domain has port 445 closed.'; return }
    $gp = Get-PGGpo; $script:S.Pol = @(); $filas = @(foreach ($x in $q) {
        $m = New-PGMarca $null (-not ($gp -and $gp.Servidores -contains $x.Grupo)) '0'; $m.VerticalAlignment = 'Center'
        $s = Get-PGSrv $x.Grupo; $script:S.Pol += @{ Marca = $m; Servidor = [string]$x.Grupo; DNS = $(if ($s -and $s.DNS) { [string]$s.DNS } else { [string]$x.Grupo }) }
        $m.Add_Click({ $script:S.Dlg.Botones.si.IsEnabled = [bool]@($script:S.Pol | Where-Object { $_.Marca.IsChecked }).Count })
        , @($m, @('b', $x.Grupo), $(if ($gp -and $gp.Servidores -contains $x.Grupo) { 'It already has the policy' } else { ([string]$x.Detalle -replace '^port 445 closed or filtered; ', '') -creplace '^([a-z])', { $_.Value.ToUpper() } }))
    })
    $cu = @((New-PGParrafo @('Creates the group policy ', @('b', 'PatchGuard access'), ' in the domain. It opens port 445 and remote scheduled tasks, only from this machine and only on the servers you check.')), (New-PGRodillo (New-PGRejilla @(44, '1*', '3*') @('', 'Server', 'What was found') $filas) 330),
        (New-PGParrafo 'Each server picks it up by itself in up to two hours, without rebooting. PatchGuard looks every minute and tells you which ones opened. A server that is off picks it up when it starts.'), (New-PGParrafo (, @('d', 'It needs a Domain Admin account. If this machine does not have the Group Policy tools, they are installed (no reboot). Close firewall deletes the policy.'))))
    Show-PGDialogo -Titulo 'Open port 445 by group policy' -Cuerpo $cu -Ancho 760 -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Create policy'; Nombre = 'si'; Principal = $true; Activo = [bool]@($script:S.Pol | Where-Object { $_.Marca.IsChecked }).Count; Accion = {
        $d = @($script:S.Pol | Where-Object { $_.Marca.IsChecked } | ForEach-Object { [pscustomobject]@{ Servidor = $_.Servidor; DNS = $_.DNS } }); Close-PGDialogo
        [void](Start-PGOp 'politica' @{ Destinos = $d } 'Creating the group policy' { param($r, $e) if ($e) { return }
            $o = @($r | Where-Object { $_ -and $_.PSObject.Properties['Van'] })[0]; if (-not $o) { return }
            Set-PGAviso 'green' "The group policy is ready for $(Format-PGAppLista @($o.Van) 3)." "It takes up to two hours. PatchGuard looks every minute and says it here.$(if (@($o.No).Count) { " Not in the domain: $(Format-PGAppLista @($o.No) 3)." })" @(, @('Open now', 'abrirya', $true)) } -Exclusiva) } })
}

# Without waiting for the policy: you go in through Remote Desktop or the antivirus console, or PatchGuard goes in through the Hyper-V host.
function Show-PGDlgAbrirYa {
    $q = @(Get-PGCerrados445); if (-not $q.Count) { Show-PGMensaje 'Nothing to open' 'No server of the domain has port 445 closed.'; return }
    $script:S.Ya = @($q | ForEach-Object { $s = Get-PGSrv $_.Grupo; [pscustomobject]@{ Servidor = [string]$_.Grupo; DNS = $(if ($s -and $s.DNS) { [string]$s.DNS } else { [string]$_.Grupo }); RDP = ([string]$_.Detalle -like '*Remote Desktop*') } })
    try { $script:S.YaCmd = Get-PGComandoAbrir $script:S.Ya } catch { Show-PGMensaje 'It cannot be prepared' $_.Exception.Message; return }
    $script:S.YaHosts = @(Get-PGHostsHyperV)
    $filas = @(foreach ($x in $script:S.Ya) { $b = if ($x.RDP) { $y = New-PGBoton 'Remote Desktop' { param($o) Start-PGRdp ([string]$o.Tag) } -Dato $x.Servidor; $y.HorizontalAlignment = 'Left'; $y.Margin = '16,3,4,3'; $y } else { , @('d', 'It does not answer') }; , @(@('b', $x.Servidor), $b) })
    $c = New-PGCampo $script:S.YaCmd.Texto; $c.IsReadOnly = $true; $c.Margin = '18,4,18,4'; $n = New-PGParrafo '' '18,6,18,0'
    $cu = @((New-PGParrafo 'Run this command on each server, as administrator. It opens at once and does not reboot. With the console of an antivirus that runs commands, it can go to all of them together.'), $c, (New-PGRodillo (New-PGRejilla @('1*', '2*') @('Server', 'Go in and paste it') $filas -Alto 36) 300),
        (New-PGParrafo $(if ($script:S.YaHosts.Count) { "Through Hyper-V does it by itself on the ones that are virtual machines of $(Format-PGAppLista @($script:S.YaHosts | ForEach-Object { $_.Nombre }) 4)." } else { 'No Hyper-V host was found in the inventory.' })), $n)
    $bo = @(@{ Texto = 'Close'; Accion = { Close-PGDialogo } }, @{ Texto = 'Copy command'; Nombre = 'copiar'; Principal = (-not $script:S.YaHosts.Count); Accion = { if (Copy-PGComando) { Set-PGEspera -Agregar $script:S.Ya -Via $script:S.YaCmd.Via; $script:S.Espera = $null; $script:S.Dlg.Nota.Text = 'Copied. PatchGuard looks every minute and tells you which ones opened.' } } })
    if ($script:S.YaHosts.Count) { $bo += @{ Texto = 'Through Hyper-V'; Principal = $true; Accion = { Show-PGDlgHyperV } } }
    Show-PGDialogo -Titulo 'Open port 445 now' -Cuerpo $cu -Ancho 720 -Mas @{ Nota = $n } -Botones $bo
}
# The clipboard can be busy (a Remote Desktop session uses it too): the command stays on screen to copy it by hand.
function Copy-PGComando { try { [Windows.Clipboard]::SetDataObject([string]$script:S.YaCmd.Texto, $true); $true } catch { $script:S.Dlg.Nota.Text = 'The clipboard is busy. Select the command and copy it with Ctrl+C.'; $false } }
function Start-PGRdp {
    param([string]$Servidor)
    $x = @($script:S.Ya | Where-Object { $_.Servidor -eq $Servidor })[0]; if (-not $x -or -not (Test-PGDNSValido $x.DNS)) { return }
    $ok = Copy-PGComando; Set-PGEspera -Agregar @($x) -Via $script:S.YaCmd.Via; $script:S.Espera = $null
    if (-not $script:S.Demo) { try { Start-Process mstsc.exe "/v:$($x.DNS)" } catch { $script:S.Dlg.Nota.Text = "Remote Desktop did not open: $($_.Exception.Message)"; return } }
    if ($ok) { $script:S.Dlg.Nota.Text = "The command is copied. In ${Servidor}, paste it in a console opened as administrator." }
}
# Hosts of the inventory, this machine if it is one, and the one where this machine lives.
function Get-PGHostsHyperV {
    $h = @($script:S.Datos.Analisis.Servidores | Where-Object { $_ -and "$($_.Roles)" -match 'Hyper-V' -and -not $_.Error } | ForEach-Object { [pscustomobject]@{ Nombre = [string]$_.Nombre; DNS = [string]$_.DNS; Local = [bool](Test-PGEsEstaMaquina $_.Nombre $_.DNS) } })
    $f = [string](Get-PGHostFisico); if ($f -and @($h | ForEach-Object { $_.Nombre }) -notcontains $f) { $h += [pscustomobject]@{ Nombre = $f; DNS = $f; Local = $false } }
    $h
}
function Show-PGDlgHyperV {
    $u = New-PGCampo "$env:USERDOMAIN\$env:USERNAME" 320; $u.Margin = '18,2,18,4'; $p = New-Object Windows.Controls.PasswordBox; $p.Width = 320; $p.HorizontalAlignment = 'Left'; $p.Margin = '18,2,18,4'
    $p.Add_PasswordChanged({ $script:S.Dlg.Botones.si.IsEnabled = $script:S.Dlg.Clave.SecurePassword.Length -gt 0 })
    Show-PGDialogo -Titulo 'Open through Hyper-V' -Ancho 620 -Mas @{ Usuario = $u; Clave = $p; Foco = $p } -Cuerpo @((New-PGParrafo "It looks for $(Format-PGAppLista @($script:S.Ya | ForEach-Object { $_.Servidor }) 6) in $(Format-PGAppLista @($script:S.YaHosts | ForEach-Object { $_.Nombre }) 4) and opens port 445 from inside, only for this machine. It does not reboot."), (New-PGSub 'Account that is an administrator inside the virtual machines'), $u, (New-PGSub 'Password'), $p,
        (New-PGParrafo (, @('d', 'It is used once and it is not saved. The host and the virtual machine need Windows Server 2016 or later.')))) -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Open port 445'; Nombre = 'si'; Principal = $true; Activo = $false; Accion = {
        $us = $script:S.Dlg.Usuario.Text.Trim(); if (-not $us) { return }
        $c = New-Object pscredential ($us, $script:S.Dlg.Clave.SecurePassword.Copy()); $script:S.Dlg.Clave.Clear(); Close-PGDialogo
        [void](Start-PGOp 'hyperv' @{ Destinos = $script:S.Ya; Hosts = $script:S.YaHosts; Cred = $c } 'Opening port 445 through Hyper-V' { param($r, $e) if ($e) { return }
            $r = @($r | Where-Object { $_ -and $_.PSObject.Properties['Detalle'] }); $si = @($r | Where-Object { $_.Ok } | ForEach-Object { $_.Servidor }); $no = @($r | Where-Object { -not $_.Ok })
            if ($si.Count) { Set-PGAviso 'green' "$(Format-PGAppLista $si 3) opened port 445." 'Check what else is missing.' @(, @('Check', 'requisitos', $true)) }
            if ($no.Count) { $script:S.Ar = @{ No = $no }; Show-PGNoArreglado } } -Exclusiva) } })
}

function Show-PGDlgCerrarFw {
    $q = @(Get-PGFirewallAbiertos); $gp = Get-PGGpo; if (-not $q.Count -and -not $gp) { Show-PGMensaje 'Nothing to close' 'PatchGuard has not opened the firewall of any server.'; return }
    Show-PGDialogo -Titulo 'Close the firewall again?' -Ancho 600 -Cuerpo (@(@($(if ($q.Count) { New-PGParrafo @('The rules go back to how they were in ', @('b', (Format-PGAppLista @($q | ForEach-Object { $_.Server }) 8)), '.') }), $(if ($gp) { New-PGParrafo @('The group policy ', @('b', $gp.Nombre), " is deleted: $(Format-PGAppLista @($gp.Servidores) 8).") }) ) | Where-Object { $_ }) + @((New-PGParrafo (, @('d', 'Do it when nothing is left to install or verify: PatchGuard needs them open for that.'))))) -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Close firewall'; Principal = $true; Accion = { Close-PGDialogo; [void](Start-PGOp 'cerrarfirewall' @{} 'Closing the firewall again' { param($r, $e) if ($e) { return }; $no = @($r | Where-Object { $_ -and $_.PSObject.Properties['Ok'] -and -not $_.Ok }); if ($no.Count) { $script:S.Ar = @{ No = $no }; Show-PGNoArreglado } else { Set-PGAviso 'green' $(if (@($r | Where-Object { $_ -and $_.PSObject.Properties['Servidor'] -and $_.Servidor -eq 'Group policy' }).Count) { 'The group policy was deleted.' } else { 'The firewall is as it was.' }) $(if (@($r | Where-Object { $_ -and $_.PSObject.Properties['Servidor'] -and $_.Servidor -eq 'Group policy' }).Count) { 'Its servers close the port by themselves in up to two hours.' } else { '' }) } } -Exclusiva) } })
}

# Opened from a temporary profile: Windows deletes this folder, with the plan and the records, when signing out.
function Show-PGDlgMudar {
    $d = 'C:\PatchGuard'; if (Test-Path -LiteralPath $d) { $d = "C:\PatchGuard_$(Get-Date -Format 'yyyyMMdd_HHmm')" }; $script:S.Destino = $d
    Show-PGDialogo -Titulo 'Windows will delete this folder' -Ancho 640 -Cuerpo @((New-PGParrafo 'Windows signed you in with a temporary profile and PatchGuard is inside it. When you sign out it is deleted, with the plan and the record of what was installed.'), (New-PGParrafo @('It can be copied to ', @('b', $d), ' and opened from there.'))) -Botones @(@{ Texto = 'Not now'; Accion = { Close-PGDialogo } }, @{ Texto = 'Copy and open it there'; Principal = $true; Accion = { Close-PGDialogo; [void](Start-PGOp 'mudar' @{ Destino = $script:S.Destino } "Copying PatchGuard to $($script:S.Destino)" { param($r, $e) if ($e) { return }
        Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-WindowStyle', 'Minimized', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f (Join-Path $script:S.Destino 'Start-PatchGuard.ps1'))) -WorkingDirectory $script:S.Destino; $script:S.Salir = $true; $script:W.Close() } -Exclusiva) } })
}

function Show-PGDlgReparar {
    $q = @(Get-PGReparables); if (-not $q.Count) { Show-PGMensaje 'Nothing to repair' 'What is failing cannot be fixed from here: its row says what to do.'; return }
    $tx = @{ ModuloAD = 'Installs the Active Directory module (RSAT). It only adds tools: it does not reboot and does not change the role of this machine.'; TLS12 = 'Turns on TLS 1.2 by default in .NET (a registry change on this machine, recommended by Microsoft).'; RegistroRemoto = 'Starts the Remote Registry service and leaves it on manual startup.'; Firewall = $script:TxFirewall; Acceso = $script:TxAcceso; Espacio = $script:TxEspacio }
    Show-PGDialogo -Titulo 'Repair' -Cuerpo @((New-PGParrafo 'This is what PatchGuard can fix from here:'), (New-PGRejilla @('1*', '4*') @('Where', 'What it does') @($q | ForEach-Object { , @(@('b', $_.Grupo), $tx[[string]$_.Reparar]) }))) -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Repair'; Principal = $true; Accion = { Close-PGDialogo; $script:S.Abre = @(Get-PGReparables | Where-Object { $_.Reparar -eq 'Acceso' } | ForEach-Object { [string]$_.Grupo }); [void](Start-PGOp 'reparar' @{} 'Repairing and checking again' { param($r, $e) if ($e -or -not $script:S.Abre.Count) { return }; $ab = @(Get-PGFirewallAbiertos | ForEach-Object { $_.Server }); $si = @($script:S.Abre | Where-Object { $ab -contains $_ }); if ($si.Count) { Set-PGAviso 'green' "PatchGuard can now reach $(Format-PGAppLista $si 3)." 'Analyze to see what they are missing.' @(, @('Analyze', 'analizar', $true)) } } -Exclusiva) } })
}

function Show-PGDlgAjustes {
    $c = Get-PGAppConfig; $i = $c.Instalacion; $l = { param($V) @($V | Where-Object { $_ }) -join ', ' }
    $def = @(
        @('Client name', 'Cliente', 'texto', $c.Cliente), @('Excluded servers', 'Excluir', 'lista', (& $l $c.Excluir)), @('Servers added by hand', 'Agregar', 'lista', (& $l $c.Agregar)), @('Proxy (empty: the one of Windows)', 'Proxy', 'texto', $c.Proxy), @('Months of bulletins', 'MesesMSRC', 'numero', $c.MesesMSRC, 1, 24), @('Paid support, ESU (e.g. 14393, SQL2016)', 'ESU', 'lista', (& $l $c.ESU)),
        '-Rings', @('Pilot servers in ring 1', 'Instalacion.Auto.CantidadPiloto', 'numero', $i.Auto.CantidadPiloto, 0, 50), @('Always pilots', 'Instalacion.Auto.Pilotos', 'lista', (& $l $i.Auto.Pilotos)), @('Never approved by the rules', 'Instalacion.Auto.Excluir', 'lista', (& $l $i.Auto.Excluir)), @('Ring of servers without a role', 'Instalacion.Auto.AnilloSinRol', 'anillo', $i.Auto.AnilloSinRol), @('Ring of the web servers', 'Instalacion.Auto.AnilloWeb', 'anillo', $i.Auto.AnilloWeb),
        '-Installation', @('Minimum free space (GB)', 'Instalacion.EspacioMinimoGB', 'numero', $i.EspacioMinimoGB, 1, 500), @('Wait for a server to come back (min)', 'Instalacion.EsperaRegresoMin', 'numero', $i.EsperaRegresoMin, 5, 240), @('Check what works before and after', 'Instalacion.Validacion.Salud', 'si', $i.Validacion.Salud), @('Wait for the services to start (min)', 'Instalacion.Validacion.EsperaMin', 'numero', $i.Validacion.EsperaMin, 0, 60),
        '-Email', @('Server', 'Correo.Servidor', 'texto', $c.Correo.Servidor), @('Port', 'Correo.Puerto', 'numero', $c.Correo.Puerto, 1, 65535), @('From', 'Correo.De', 'texto', $c.Correo.De), @('To', 'Correo.Para', 'lista', (& $l $c.Correo.Para)), @('Send every new report', 'Correo.Habilitado', 'si', $c.Correo.Habilitado),
        '-Window', @('Theme', 'Interfaz.Ventana', 'tema', $c.Interfaz.Ventana))
    $script:S.Aj = @{}; $cu = @(); $f = @()
    foreach ($x in $def) {
        if ($x -is [string]) { $cu += New-PGRejilla @(290, '*') $null $f '2,4,0,0' 38; $cu += New-PGSub $x.Substring(1); $f = @(); continue }
        $k = switch ($x[2]) { 'si' { New-PGMarca $null ([bool]$x[3]) '16,2' } 'tema' { New-PGLista @('Same as Windows', 'Light', 'Dark') $(if ($x[3] -in 'Light', 'Dark') { $x[3] } else { 'Same as Windows' }) } 'numero' { New-PGCampo ([string]$x[3]) 90 } 'anillo' { New-PGCampo ([string]$x[3]) 90 } default { New-PGCampo ([string]$x[3]) 400 } }
        $script:S.Aj[$x[1]] = @{ C = $k; T = $x[2]; N = $x[0]; Antes = $x[3]; Min = $x[4]; Max = $x[5] }; $f += , @($x[0], $k)
    }
    $cu += New-PGRejilla @(290, '*') $null $f '2,4,0,0' 38
    $n = New-PGParrafo '' '18,8,18,2'
    Show-PGDialogo -Titulo 'Settings' -Ancho 780 -Mas @{ Nota = $n } -Cuerpo (@($cu) + $n) -Botones @(@{ Texto = 'Cancel'; Accion = { Close-PGDialogo } }, @{ Texto = 'Open config.json'; Ayuda = 'For the settings that are not here'; Accion = { Close-PGDialogo; Open-PGRuta (Join-Path $script:S.Raiz 'config.json') } }, @{ Texto = 'Save'; Principal = $true; Accion = { Save-PGAjustes } })
}
function Save-PGAjustes {
    $cam = @{}
    foreach ($k in $script:S.Aj.Keys) {
        $x = $script:S.Aj[$k]; $v = $null; $err = ''
        switch ($x.T) {
            'si' { $v = [bool]$x.C.IsChecked; if ($v -eq [bool]$x.Antes) { $v = $null } }
            'tema' { $v = @{ 'Same as Windows' = 'System' }[[string]$x.C.SelectedItem]; if (-not $v) { $v = [string]$x.C.SelectedItem }; if ($v -eq $x.Antes) { $v = $null } }
            'numero' { $t = $x.C.Text.Trim(); if ($t -eq "$($x.Antes)") { continue }; $z = 0; if (-not [int]::TryParse($t, [ref]$z) -or $z -lt $x.Min -or $z -gt $x.Max) { $err = "$($x.N): a number between $($x.Min) and $($x.Max)" } else { $v = $z } }
            'anillo' { $t = $x.C.Text.Trim(); if ($t -eq "$($x.Antes)") { continue }; if ($t -notmatch '^[1-9]$') { $err = "$($x.N): a number between 1 and 9" } else { $v = $t } }
            'lista' { $t = $x.C.Text.Trim(); if ($t -eq "$($x.Antes)") { continue }; $v = @($t -split '[,;]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
            default { $t = $x.C.Text.Trim(); if ($t -eq "$($x.Antes)") { continue }; if ($k -eq 'Cliente' -and $t -notmatch '^[A-Za-z0-9 ._-]{1,60}$') { $err = 'Client name: letters, numbers, spaces, dots and hyphens (it is part of the file names)' } else { $v = $t } }
        }
        if ($err) { Set-PGTexto $script:S.Dlg.Nota (, @('red', $err)); $script:C.CajaRodillo.ScrollToEnd(); return }
        if ($null -ne $v) { $cam[$k] = $v }
    }
    Close-PGDialogo
    if ($cam.Count) { Set-PGAppConfig $cam; if ($cam.ContainsKey('Interfaz.Ventana')) { Set-PGTemaApp }; Set-PGAviso 'green' 'Settings saved.' 'The previous ones are in config.previous.json.'; Update-PGDatos }
}

function Export-PGTablaCsv {
    $n = @{ Inventory = 'Inventory'; Vulnerabilities = 'Vigiladas'; Requirements = 'Servidores' }[$script:S.Tab]; if (-not $n) { return }
    if ($script:S.Tab -eq 'Vulnerabilities' -and $script:S.UltimaTabla -eq 'Explotadas') { $n = 'Explotadas' }
    $f = foreach ($r in $script:C["T_$n"].Items) { $o = [ordered]@{}; foreach ($c in $script:Columnas[$n]) { $o[$c[0]] = [string]$r[$c[1]] }; [pscustomobject]$o }
    if (-not @($f).Count) { Set-PGAviso '' 'There is nothing to export.' ''; return }
    $a = Join-Path (Join-Path $script:S.Raiz 'Reports') ('{0}_{1}_{2:yyyyMMdd_HHmmss}.csv' -f @{ Inventory = 'Inventory'; Vigiladas = 'WatchedCVEs'; Explotadas = 'ExploitedCVEs'; Servidores = 'Access' }[$n], $script:S.Datos.Config.Cliente, (Get-Date))
    @($f) | Export-Csv -LiteralPath $a -NoTypeInformation -Encoding UTF8
    Set-PGAviso 'green' "Exported what is on the screen." (Split-Path $a -Leaf) @(, @('Open folder', 'carpetareportes', $false))
}

#endregion
