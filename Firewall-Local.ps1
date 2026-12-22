#requires -Version 5.1
<#
    PatchGuard - Runs ON the server as SYSTEM, once, from a temporary service that PatchGuard creates and deletes.
    It enables the Windows rules "Remote Scheduled Tasks Management" ONLY for the machine that runs PatchGuard (-Desde).
    With -Cerrar it leaves them as they were. It writes what it did in result.json, next to this script.
#>
param([string]$Desde = '', [switch]$Cerrar)
$ErrorActionPreference = 'Stop'
$antes = Join-Path $PSScriptRoot 'before.json'
$res = @{ Ok = $false; Detalle = '' }
try {
    $reglas = @(Get-NetFirewallRule -Group '@FirewallAPI.dll,-33252')
    if (-not $reglas.Count) { throw 'the rules do not exist on this server' }
    if ($Cerrar) {
        if (Test-Path -LiteralPath $antes) {
            foreach ($a in @(Get-Content -LiteralPath $antes -Raw -Encoding UTF8 | ConvertFrom-Json | ForEach-Object { $_ })) {
                Set-NetFirewallRule -Name $a.Name -Enabled ([string]$a.Enabled) -RemoteAddress @($a.RemoteAddress)
            }
            Remove-Item -LiteralPath $antes -Force
            $res = @{ Ok = $true; Detalle = 'the rules are as they were' }
        }
        else { $res = @{ Ok = $true; Detalle = 'PatchGuard had not changed the rules' } }
    }
    else {
        if ($Desde -notmatch '^[0-9A-Fa-f:.]+$') { throw "invalid address: '$Desde'" }
        $foto = @($reglas | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Enabled = [string]$_.Enabled; RemoteAddress = @(($_ | Get-NetFirewallAddressFilter).RemoteAddress) } })
        # Only the first photo counts: it is how the server was before PatchGuard.
        if (-not (Test-Path -LiteralPath $antes)) { ConvertTo-Json -InputObject $foto -Depth 4 | Set-Content -LiteralPath $antes -Encoding UTF8 }
        foreach ($f in $foto) {
            # A rule that somebody already had open is not closed to the others.
            $dir = if ($f.Enabled -ne 'True') { @($Desde) } elseif ($f.RemoteAddress -contains 'Any') { @('Any') } else { @(@($f.RemoteAddress) + $Desde | Select-Object -Unique) }
            Set-NetFirewallRule -Name $f.Name -Enabled True -RemoteAddress $dir
        }
        $res = @{ Ok = $true; Detalle = "$($foto.Count) rules open for $Desde" }
    }
}
catch { $res = @{ Ok = $false; Detalle = $_.Exception.Message } }
$t = Join-Path $PSScriptRoot 'result.tmp'
$res | ConvertTo-Json | Set-Content -LiteralPath $t -Encoding UTF8
Move-Item -LiteralPath $t (Join-Path $PSScriptRoot 'result.json') -Force
# If PatchGuard had also opened port 445, that rule goes last: the answer is read through that same port.
if ($Cerrar -and $res.Ok) { Start-Sleep -Seconds 20; Get-NetFirewallRule -Name 'PatchGuard_445' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue }
