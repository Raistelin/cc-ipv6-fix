<#
.SYNOPSIS
    Patch GCUService.exe: replace hard-coded "localhost" with "127.0.0.1".

.DESCRIPTION
    GCUService connects to the MQTT broker on "localhost". On Windows, localhost
    resolves to IPv6 ::1 first. Certain TUN/proxy services reject connections on
    the IPv6 loopback address, so the connect fails, the service exits, and
    GCUBridge restarts it in an endless 5-8 second loop.

    "localhost" and "127.0.0.1" have the same length (9 ASCII chars / 18 bytes
    in UTF-16), so the replacement is a safe in-place edit inside the .NET #US
    string heap. No metadata offsets change.

.PARAMETER ExePath
    Full path to GCUService.exe. Auto-detected when omitted.

.PARAMETER Restore
    Restore the original file from backup.

.PARAMETER DryRun
    Report what would change without writing anything.

.EXAMPLE
    .\patch-gcuservice.ps1
    .\patch-gcuservice.ps1 -DryRun
    .\patch-gcuservice.ps1 -Restore
#>

[CmdletBinding()]
param(
    [string]$ExePath,
    [switch]$Restore,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$Host.UI.RawUI.WindowTitle = 'GCUService localhost patch'

function Write-Step { param($m) Write-Host "`n[*] $m" -ForegroundColor Cyan }
function Write-Ok   { param($m) Write-Host "    [OK] $m" -ForegroundColor Green }
function Write-Warn { param($m) Write-Host "    [!]  $m" -ForegroundColor Yellow }
function Write-Err  { param($m) Write-Host "    [X]  $m" -ForegroundColor Red }

# ---------------------------------------------------------------- admin check
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Err 'Administrator rights required. Re-run this script as Administrator.'
    exit 1
}

# ---------------------------------------------------------------- locate exe
function Find-GCUService {
    $candidates = @(
        'C:\Program Files\OEM\机械革命电竞控制台\UniwillService\MyControlCenter\GCUService.exe',
        'C:\Program Files\OEM\机械革命电竞控制台\UniwillService\GCUService.exe'
    )
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return $c } }

    $roots = @(
        'C:\Program Files\OEM',
        'C:\Program Files (x86)\OEM',
        'C:\Program Files'
    )
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        $hit = Get-ChildItem -LiteralPath $r -Filter 'GCUService.exe' -Recurse -ErrorAction SilentlyContinue |
               Sort-Object Length -Descending | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return $null
}

if (-not $ExePath) { $ExePath = Find-GCUService }
if (-not $ExePath -or -not (Test-Path -LiteralPath $ExePath)) {
    Write-Err 'GCUService.exe not found. Pass -ExePath explicitly.'
    exit 1
}

Write-Step "Target file"
Write-Host "    $ExePath"
Write-Host ("    Size: {0:N0} bytes" -f (Get-Item -LiteralPath $ExePath).Length)

$bak = "$ExePath.bak_localhost"

# ---------------------------------------------------------------- restore mode
if ($Restore) {
    Write-Step 'Restore original file'
    if (-not (Test-Path -LiteralPath $bak)) {
        Write-Err "Backup not found: $bak"
        exit 1
    }
    Stop-Service GCUBridge -Force -ErrorAction SilentlyContinue
    Get-Process GCUService -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    Copy-Item -LiteralPath $bak -Destination $ExePath -Force
    Write-Ok 'Original restored'
    Start-Service GCUBridge -ErrorAction SilentlyContinue
    Write-Ok 'GCUBridge started'
    exit 0
}

# ---------------------------------------------------------------- scan
Write-Step 'Scan UTF-16LE occurrences of "localhost"'
$bytes = [IO.File]::ReadAllBytes($ExePath)
$pattern = [Text.Encoding]::Unicode.GetBytes('localhost')    # 18 bytes
$replace = [Text.Encoding]::Unicode.GetBytes('127.0.0.1')    # 18 bytes

if ($pattern.Length -ne $replace.Length) {
    Write-Err 'Pattern length mismatch - aborting (would corrupt the file).'
    exit 1
}

$hits = New-Object System.Collections.Generic.List[int]
$i = 0
while ($i -le $bytes.Length - $pattern.Length) {
    $match = $true
    for ($j = 0; $j -lt $pattern.Length; $j++) {
        if ($bytes[$i + $j] -ne $pattern[$j]) { $match = $false; break }
    }
    if ($match) { $hits.Add($i); $i += $pattern.Length }
    else { $i++ }
}

if ($hits.Count -eq 0) {
    Write-Warn 'No "localhost" found.'
    Write-Host '    This file is either already patched, or its string heap is stored differently.' -ForegroundColor DarkGray
    exit 0
}

Write-Ok ("Found {0} occurrence(s) at offset(s): {1}" -f $hits.Count, ($hits -join ', '))
foreach ($h in $hits) {
    $prev = if ($h -gt 0) { '0x{0:X2}' -f $bytes[$h - 1] } else { 'n/a' }
    Write-Host ("    offset {0,9}  preceding byte = {1}" -f $h, $prev) -ForegroundColor DarkGray
}

if ($DryRun) {
    Write-Step 'Dry run - nothing was written'
    exit 0
}

# ---------------------------------------------------------------- backup
Write-Step 'Backup'
if (Test-Path -LiteralPath $bak) {
    Write-Warn "Backup already exists, keeping it: $bak"
} else {
    Copy-Item -LiteralPath $ExePath -Destination $bak -Force
    Write-Ok "Saved to $bak"
}

# ---------------------------------------------------------------- stop services
Write-Step 'Stop GCUBridge and GCUService'
Stop-Service GCUBridge -Force -ErrorAction SilentlyContinue
Get-Process GCUService -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 3
Write-Ok 'Stopped'

# ---------------------------------------------------------------- patch
Write-Step 'Apply patch'
foreach ($h in $hits) {
    for ($j = 0; $j -lt $replace.Length; $j++) { $bytes[$h + $j] = $replace[$j] }
}
[IO.File]::WriteAllBytes($ExePath, $bytes)
Write-Ok "$($hits.Count) occurrence(s) rewritten"

# ---------------------------------------------------------------- verify
Write-Step 'Verify'
$after = [IO.File]::ReadAllBytes($ExePath)
$u = [Text.Encoding]::Unicode.GetString($after)
$left = ([regex]::Matches($u, 'localhost')).Count
$added = ([regex]::Matches($u, '127\.0\.0\.1')).Count
Write-Host "    remaining 'localhost' : $left"
Write-Host "    '127.0.0.1' present    : $added"
if ($left -ne 0) {
    Write-Err 'Patch incomplete'
    exit 1
}

# ---------------------------------------------------------------- restart
Write-Step 'Restart GCUBridge'
Start-Service GCUBridge
Start-Sleep -Seconds 5
$svc = Get-Service GCUBridge
Write-Ok "GCUBridge: $($svc.Status)"

Write-Step 'Watch GCUService for 30 seconds'
$seen = @()
for ($k = 0; $k -lt 10; $k++) {
    $p = Get-Process GCUService -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($p) {
        $age = '{0:N0}s' -f ((Get-Date) - $p.StartTime).TotalSeconds
        $seen += $p.Id
        Write-Host "    PID $($p.Id)  alive $age"
    } else {
        Write-Host '    not running'
    }
    Start-Sleep -Seconds 3
}

$unique = ($seen | Select-Object -Unique).Count
Write-Host ''
if ($unique -le 1 -and $seen.Count -gt 0) {
    Write-Ok 'Stable - single process, no restart loop.'
    Write-Host '    Run scripts\diagnose.ps1 to confirm the data stream.' -ForegroundColor DarkGray
} else {
    Write-Warn "Process restarted $unique time(s) in 30s - patch may not be the whole story."
    Write-Host '    Run scripts\diagnose.ps1 for details.' -ForegroundColor DarkGray
}
