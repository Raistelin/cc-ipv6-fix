<#
.SYNOPSIS
    Ask GCUService to start publishing live telemetry, then print what arrives.

.DESCRIPTION
    The ControlCenter UI requests sampling by publishing {"Action":"System_ON"}
    to System/Control. This script does the same thing from the command line, so
    you can verify the hardware pipeline without touching the UI.

.PARAMETER Seconds
    How long to collect after the request. Default 12.

.EXAMPLE
    .\request-telemetry.ps1
#>

[CmdletBinding()]
param(
    [int]$Seconds = 12
)

$ErrorActionPreference = 'Continue'
$Port = 13688

function Write-Step { param($m) Write-Host "`n=== $m ===" -ForegroundColor Cyan }
function Write-Ok   { param($m) Write-Host "  [OK] $m" -ForegroundColor Green }
function Write-Err  { param($m) Write-Host "  [X]  $m" -ForegroundColor Red }

function ConvertTo-MqttLength {
    param([int]$Length)
    $out = New-Object System.Collections.Generic.List[byte]
    do {
        $d = $Length % 128
        $Length = [math]::Floor($Length / 128)
        if ($Length -gt 0) { $d = $d -bor 0x80 }
        $out.Add([byte]$d)
    } while ($Length -gt 0)
    return ,$out.ToArray()
}

function ConvertTo-MqttString {
    param([string]$Text)
    $b = [Text.Encoding]::UTF8.GetBytes($Text)
    $out = New-Object System.Collections.Generic.List[byte]
    $out.Add([byte]([math]::Floor($b.Length / 256)))
    $out.Add([byte]($b.Length % 256))
    foreach ($x in $b) { $out.Add($x) }
    return ,$out.ToArray()
}

function New-MqttPacket {
    param([byte]$Header, [byte[]]$Body)
    $p = New-Object System.Collections.Generic.List[byte]
    $p.Add($Header)
    foreach ($l in (ConvertTo-MqttLength $Body.Length)) { $p.Add($l) }
    foreach ($x in $Body) { $p.Add($x) }
    return ,$p.ToArray()
}

Write-Step 'Connect to broker'
try {
    $tcp = New-Object Net.Sockets.TcpClient
    $tcp.Connect('127.0.0.1', $Port)
    $stream = $tcp.GetStream()
    $stream.ReadTimeout = 5000
}
catch {
    Write-Err "Cannot reach 127.0.0.1:$Port - is GCUBridge running?"
    exit 1
}

$body = New-Object System.Collections.Generic.List[byte]
foreach ($x in (ConvertTo-MqttString 'MQTT')) { $body.Add($x) }
$body.Add(4); $body.Add(0xC2); $body.Add(0); $body.Add(60)
foreach ($x in (ConvertTo-MqttString 'MyTray_9')) { $body.Add($x) }
foreach ($x in (ConvertTo-MqttString 'MyTray_User_9')) { $body.Add($x) }
foreach ($x in (ConvertTo-MqttString 'MyTray_Pwd888881772688_9')) { $body.Add($x) }

$pkt = New-MqttPacket -Header 0x10 -Body $body.ToArray()
$stream.Write($pkt, 0, $pkt.Length); $stream.Flush()
$buf = New-Object byte[] 4
$n = $stream.Read($buf, 0, 4)
if ($n -lt 4) { Write-Err 'Broker closed the connection'; $tcp.Close(); exit 1 }
Write-Ok ('CONNACK ' + (($buf[0..3] | ForEach-Object { '{0:X2}' -f $_ }) -join ' '))

Write-Step 'Subscribe #'
$sb = New-Object System.Collections.Generic.List[byte]
$sb.Add(0); $sb.Add(3)
foreach ($x in (ConvertTo-MqttString '#')) { $sb.Add($x) }
$sb.Add(0)
$sp = New-MqttPacket -Header 0x82 -Body $sb.ToArray()
$stream.Write($sp, 0, $sp.Length); $stream.Flush()
Start-Sleep -Milliseconds 600

Write-Step 'Request telemetry'
foreach ($pair in @(
    @('System/Control', '{"Action":"System_ON"}'),
    @('Fan/Control',    '{"Action":"Fan_ON"}')
)) {
    $pb = New-Object System.Collections.Generic.List[byte]
    foreach ($x in (ConvertTo-MqttString $pair[0])) { $pb.Add($x) }
    foreach ($x in [Text.Encoding]::UTF8.GetBytes($pair[1])) { $pb.Add($x) }
    $pp = New-MqttPacket -Header 0x30 -Body $pb.ToArray()
    $stream.Write($pp, 0, $pp.Length); $stream.Flush()
    Write-Ok "published $($pair[0]) = $($pair[1])"
    Start-Sleep -Milliseconds 300
}

Write-Step "Collect $Seconds seconds"
$latest = @{}
$count = @{}
$deadline = (Get-Date).AddSeconds($Seconds)

while ((Get-Date) -lt $deadline) {
    try {
        $hdr = New-Object byte[] 1
        if ($stream.Read($hdr, 0, 1) -lt 1) { break }
        $mult = 1; $len = 0
        do {
            $b = New-Object byte[] 1
            if ($stream.Read($b, 0, 1) -lt 1) { throw 'closed' }
            $len += ($b[0] -band 0x7F) * $mult
            $mult *= 128
        } while (($b[0] -band 0x80) -ne 0)

        $payload = New-Object byte[] $len
        $read = 0
        while ($read -lt $len) {
            $r = $stream.Read($payload, $read, $len - $read)
            if ($r -le 0) { break }
            $read += $r
        }

        if (($hdr[0] -band 0xF0) -eq 0x30) {
            $tl = ($payload[0] * 256) + $payload[1]
            $topic = [Text.Encoding]::UTF8.GetString($payload, 2, $tl)
            $msg = [Text.Encoding]::UTF8.GetString($payload, 2 + $tl, $len - 2 - $tl)
            $latest[$topic] = $msg
            if ($count.ContainsKey($topic)) { $count[$topic]++ } else { $count[$topic] = 1 }
        }
    }
    catch { break }
}
$tcp.Close()

Write-Step 'Result'
if ($latest.Count -eq 0) {
    Write-Err 'Nothing received. GCUService may not be running.'
    exit 1
}

foreach ($k in ($latest.Keys | Sort-Object)) {
    $s = $latest[$k]
    if ($s.Length -gt 150) { $s = $s.Substring(0, 150) + '...' }
    Write-Host ("  {0,-28} x{1,-3} {2}" -f $k, $count[$k], $s) -ForegroundColor DarkGray
}

Write-Host ''
if ($latest.ContainsKey('System/CpuInfo')) {
    Write-Ok 'Live telemetry confirmed.'
} else {
    Write-Err 'System/CpuInfo never arrived - sampling did not start.'
}
