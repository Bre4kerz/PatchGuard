#requires -Version 5.1
<#
    PatchGuard - Runs ON the server as SYSTEM, from the reboot task that YOU created (option T: at a date and time, or NOW).
    It reboots only if nothing is being installed at that moment. If something is, it does NOT reboot (or waits up to -EsperaMin
    minutes, 0 by default) and writes the reason in reboot.log, which PatchGuard shows when verifying (option 7).
#>
param([int]$EsperaMin = 0, [int]$AvisoSeg = 120)
$ErrorActionPreference = 'Stop'
$log = Join-Path $PSScriptRoot 'reboot.log'
function Write-Reg { param([string]$M) try { ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $M) | Add-Content -LiteralPath $log -Encoding UTF8 } catch { } }

$mutex = New-Object Threading.Mutex($false, 'Global\PatchGuard_Install')
$script:tengo = $false
# Why it cannot reboot now; empty if it can. If it can, it keeps the lock so that no installation starts during the warning.
function Get-Ocupado {
    if (-not $script:tengo) { try { $script:tengo = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $script:tengo = $true } }
    if (-not $script:tengo) { return 'PatchGuard is installing on this server' }
    $p = @(Get-Process -Name wusa, dism, ScenarioEngine, setup100, 'SQLServer*-KB*' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name -Unique)
    if ($p.Count) { return "an installer is running ($($p -join ', '))" }
    ''
}
# Photo of what works right before rebooting, to know afterwards if something broke with the reboot or before it. It never prevents the reboot.
function Save-FotoReinicio {
    try {
        $dir = Join-Path (Split-Path $PSScriptRoot -Parent) '_restore'
        $pt = Get-ChildItem -LiteralPath $dir -Filter 'restore_*.json' -File -ErrorAction Stop | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $pt -or $pt.LastWriteTime -lt (Get-Date).AddDays(-30)) { return }
        $j = Get-Content -LiteralPath $pt.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $j.PSObject.Properties['Salud'] -or -not $j.Salud) { return }
        . (Join-Path $PSScriptRoot 'Health-Local.ps1')
        $s = Get-Salud -Pruebas @($j.Propias | Where-Object { $_ }) -LimiteSeg 60
        $s | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $dir ($pt.Name -replace '^restore_', 'health_')) -Encoding UTF8
        Write-Reg "Checks before rebooting: $(@($s.Pruebas).Count) saved"
    }
    catch { Write-Reg "Checks before rebooting not done: $($_.Exception.Message)" }
}
function Invoke-Reinicio { & (Join-Path $env:windir 'System32\shutdown.exe') /r /t $AvisoSeg /c 'PatchGuard: reboot after patching' /d 'p:2:17'; $LASTEXITCODE }

$limite = (Get-Date).AddMinutes($EsperaMin)
while (($m = Get-Ocupado) -and (Get-Date) -lt $limite) { Start-Sleep -Seconds 20 }
if ($m) { Write-Reg "NOT REBOOTED: $m. Schedule the reboot again when it finishes"; exit 1 }
Save-FotoReinicio
$c = Invoke-Reinicio
Write-Reg "Reboot requested (shutdown returned $c)"
Start-Sleep -Seconds ($AvisoSeg + 10)
