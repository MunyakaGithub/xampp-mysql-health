#Requires -Version 5.1
<#
.SYNOPSIS
    Installs the XAMPP MySQL health check / repair tool into an XAMPP directory.

.DESCRIPTION
    Copies mysql-health.ps1, mysql-health.bat and the README into the XAMPP
    directory (default C:\xampp) and optionally schedules a weekly check.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -XamppDir D:\xampp -Schedule
#>
[CmdletBinding()]
param(
    [string]$XamppDir = 'C:\xampp',
    [switch]$Schedule
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

if (-not (Test-Path -LiteralPath (Join-Path $XamppDir 'mysql\bin\mysqld.exe'))) {
    Write-Host "Not an XAMPP directory (no mysql\bin\mysqld.exe): $XamppDir" -ForegroundColor Red
    exit 1
}

foreach ($f in @('mysql-health.ps1', 'mysql-health.bat')) {
    $src = Join-Path $here $f
    if (-not (Test-Path -LiteralPath $src)) {
        Write-Host "Missing source file: $src" -ForegroundColor Red
        exit 1
    }
    Copy-Item -LiteralPath $src -Destination (Join-Path $XamppDir $f) -Force
    Write-Host "Installed $f -> $XamppDir" -ForegroundColor Green
}
Copy-Item -LiteralPath (Join-Path $here 'README.md') `
          -Destination (Join-Path $XamppDir 'mysql-health-README.txt') -Force
Write-Host "Installed README -> $XamppDir\mysql-health-README.txt" -ForegroundColor Green

if ($Schedule) {
    $ps  = (Get-Command powershell.exe).Source
    $cmd = "`"$ps`" -NoProfile -ExecutionPolicy Bypass -File `"$XamppDir\mysql-health.ps1`" -Fix"
    try {
        schtasks /Create /TN "XAMPP MySQL Health" /SC WEEKLY /D SUN /ST 09:00 /TR $cmd /F | Out-Null
        Write-Host 'Scheduled weekly check: "XAMPP MySQL Health" (Sundays 09:00)' -ForegroundColor Green
    } catch {
        Write-Host "Could not create scheduled task (needs an elevated prompt): $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

Write-Host ''
Write-Host 'Check only :' -ForegroundColor Cyan
Write-Host "  powershell -NoProfile -ExecutionPolicy Bypass -File $XamppDir\mysql-health.ps1"
Write-Host 'Check + fix:' -ForegroundColor Cyan
Write-Host "  powershell -NoProfile -ExecutionPolicy Bypass -File $XamppDir\mysql-health.ps1 -Fix"
Write-Host "Or double-click $XamppDir\mysql-health.bat" -ForegroundColor Cyan
