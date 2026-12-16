#requires -Version 5.1
<#
.SYNOPSIS
    Microsoft Update Catalog diagnostic: searches a KB, shows the package PatchGuard would pick and its links.
    It downloads nothing unless you use -Download.
.EXAMPLE
    .\Test-Catalog.ps1 -KB KB5143582 -Build 17763
    .\Test-Catalog.ps1 -KB KB5143582 -Build 17763 -Download
#>
param(
    [Parameter(Mandatory)][string]$KB,
    [Parameter(Mandatory)][string]$Build,
    [switch]$Download
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PatchGuard.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'PatchGuard.Packages.psm1') -Force
$cfg = Initialize-PGSesion -Ruta $PSScriptRoot

Write-Host "1) Searching $KB in the Catalog..." -ForegroundColor Cyan
$busq = @(Get-PGCatalogoBusqueda -KB $KB -Config $cfg)
Write-Host "   Results: $($busq.Count)"
$busq | ConvertTo-PGVista | Select-Object Title, Products, Date, Size | Format-Table -AutoSize -Wrap | Out-String -Width 220 | Write-Host
if (-not $busq.Count) { Write-Host 'Could not read any result (no access or the page changed). Send this message.' -ForegroundColor Red; exit 1 }

Write-Host "2) Package chosen for Windows build $Build..." -ForegroundColor Cyan
$sel = Select-PGCatalogoPaquete -Resultados $busq -Build $Build -KB $KB
if (-not $sel) { Write-Host '   None matches that build (x64). Check the table above.' -ForegroundColor Red; exit 1 }
$sel | ConvertTo-PGVista | Format-List Id, Title, Products, Date, Size | Out-String | Write-Host

Write-Host '3) Download links...' -ForegroundColor Cyan
$enl = @(Get-PGCatalogoEnlaces -Id $sel.Id -Config $cfg)
$enl | ConvertTo-PGVista | Format-List File, Url, Algorithm, Digest | Out-String | Write-Host
if (-not $enl.Count) { Write-Host 'The Catalog returned no links (did the page change?). Send this message.' -ForegroundColor Red; exit 1 }

if ($Download) {
    Write-Host '4) Downloading with PatchGuard...' -ForegroundColor Cyan
    $r = @(Sync-PGPaquetes -Raiz $PSScriptRoot -Necesarios @([pscustomobject]@{ Build = $Build; KBs = @($KB); Etiqueta = $KB }) -Config $cfg)
    $r | Format-List | Out-String | Write-Host
}
else { Write-Host 'Done. Add -Download to download the package into Packages\.' -ForegroundColor Green }
