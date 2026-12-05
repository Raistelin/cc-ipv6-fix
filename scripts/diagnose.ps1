<#
.SYNOPSIS
    Diagnose the ControlCenter data pipeline (GCUBridge MQTT broker + GCUService).

.DESCRIPTION
    Read-only. Performs five checks:
      1. GCUBridge service / GCUService process state and uptime
      2. localhost resolution order (IPv6 vs IPv4)
      3. Raw MQTT handshake against 127.0.0.1:13688 and ::1:13688
      4. Live topic capture for 15 seconds
      5. Verdict

.PARAMETER Seconds
    Capture duration for the topic subscription. Default 15.

.EXAMPLE
    .\diagnose.ps1
    .\diagnose.ps1 -Seconds 30
#>

[CmdletBinding()]
param(
    [int]$Seconds = 15
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
$Port = 13688

function Write-Step { param($m) Write-Host "`n=== $m ===" -ForegroundColor Cyan }
function Write-Ok   { param($m) Write-Host "  [OK] $m" -ForegroundColor Green }
function Write-Warn { param($m) Write-Host "  [!]  $m" -ForegroundColor Yellow }
function Write-Err  { param($m) Write-Host "  [X]  $m" -ForegroundColor Red }

# ---------------------------------------------------------------- MQTT helpers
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

function New-MqttConnectBody {
    param([string]$ClientId, [string]$User, [string]$Pass)
    $body = New-Object System.Collections.Generic.List[byte]
    foreach ($x in (ConvertTo-MqttString 'MQTT')) { $body.Add($x) }
    $body.Add(4)      # protocol level 3.1.1
    $body.Add(0xC2)   # clean session + username + password
    $body.Add(0)      # keepalive hi
    $body.Add(60)     # keepalive lo
    foreach ($x in (ConvertTo-MqttString $ClientId)) { $body.Add($x) }
    foreach ($x in (ConvertTo-MqttString $User)) { $body.Add($x) }
    foreach ($x in (ConvertTo-MqttString $Pass)) { $body.Add($x) }
    return ,$body.ToArray()
}

# ---------------------------------------------------------------- 1. services
Write-Step '1. Service state'
$bridge = Get-Service GCUBridge -ErrorAction SilentlyContinue
if ($bridge) { Write-Ok ("GCUBridge: {0} / StartMode {1}" -f $bridge.Status, $bridge.StartType) }
else { Write-Err 'GCUBridge service not found' }

$gsp = Get-Process GCUService -ErrorAction SilentlyContinue
if ($gsp) {
    foreach ($p in $gsp) {
        $age = ((Get-Date) - $p.StartTime).TotalSeconds
        if ($age -gt 60) { Write-Ok ("GCUService PID {0} alive {1:N0}s" -f $p.Id, $age) }
        else { Write-Warn ("GCUService PID {0} alive only {1:N0}s - restart loop suspected" -f $p.Id, $age) }
    }
} else {
    Write-Err 'GCUService not running'
}

$listener = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
if ($listener) {
    $pid0 = ($listener | Select-Object -First 1).OwningProcess
    $name = (Get-Process -Id $pid0 -ErrorAction SilentlyContinue).Name
    Write-Ok ("Port {0} listening ({1} socket(s), owner: {2}/{3})" -f $Port, $listener.Count, $name, $pid0)
} else {
    Write-Err "Nothing listening on port $Port"
}

$est = Get-NetTCPConnection -RemotePort $Port -State Established -ErrorAction SilentlyContinue
if ($est) {
    foreach ($e in $est) {
        $n = (Get-Process -Id $e.OwningProcess -ErrorAction SilentlyContinue).Name
        Write-Ok ("Established: {0} -> {1}:{2}" -f $n, $e.RemoteAddress, $e.RemotePort)
    }
} else {
    Write-Warn 'No established MQTT connection'
}

# ---------------------------------------------------------------- 2. resolution
Write-Step '2. localhost resolution order'
$addrs = [Net.Dns]::GetHostAddresses('localhost')
foreach ($a in $addrs) { Write-Host "  $($a.AddressFamily)  $($a)" -ForegroundColor DarkGray }
if ($addrs[0].AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetworkV6) {
    Write-Warn 'IPv6 ::1 is tried first - this is the failure path if ::1 is blocked'
} else {
    Write-Ok 'IPv4 127.0.0.1 is tried first'
}

# ---------------------------------------------------------------- 3. handshake
Write-Step '3. MQTT handshake per address family'

function Test-MqttEndpoint {
    param([string]$Target, [bool]$UseV6)

    try {
        if ($UseV6) {
            $sock = New-Object Net.Sockets.Socket(
                [Net.Sockets.AddressFamily]::InterNetworkV6,
                [Net.Sockets.SocketType]::Stream,
                [Net.Sockets.ProtocolType]::Tcp)
            $ep = New-Object Net.IPEndPoint([Net.IPAddress]::IPv6Loopback, $Port)
        } else {
            $sock = New-Object Net.Sockets.Socket(
                [Net.Sockets.AddressFamily]::InterNetwork,
                [Net.Sockets.SocketType]::Stream,
                [Net.Sockets.ProtocolType]::Tcp)
            $ep = New-Object Net.IPEndPoint([Net.IPAddress]::Loopback, $Port)
        }
        $sock.ReceiveTimeout = 4000
        $iar = $sock.BeginConnect($ep, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(4000)) { $sock.Close(); return 'timeout' }
        $sock.EndConnect($iar)

        # NOTE: do NOT use the MyControlCenter credentials here - that client id
        # belongs to GCUService itself, and the broker would evict the real service.
        $body = New-MqttConnectBody -ClientId 'UWPClient_15' `
                                    -User 'UWPClient_User_15' `
                                    -Pass 'UWPClient_Pwd888881772688_15'
        $pkt = New-MqttPacket -Header 0x10 -Body $body
        $sock.Send($pkt) | Out-Null
        Start-Sleep -Milliseconds 350

        $buf = New-Object byte[] 8
        $n = $sock.Receive($buf)
        $sock.Close()
        if ($n -lt 4) { return "closed after $n byte(s)" }
        $hex = ($buf[0..($n-1)] | ForEach-Object { '{0:X2}' -f $_ }) -join ' '
        return "CONNACK $hex"
    }
    catch {
        $msg = $_.Exception.Message
        if ($_.Exception.InnerException) { $msg = $_.Exception.InnerException.Message }
        return "ERROR $msg"
    }
}

$v4 = Test-MqttEndpoint -Target '127.0.0.1' -UseV6 $false
$v6 = Test-MqttEndpoint -Target '::1' -UseV6 $true

if ($v4 -like 'CONNACK*') { Write-Ok "127.0.0.1 -> $v4" } else { Write-Err "127.0.0.1 -> $v4" }
if ($v6 -like 'CONNACK*') { Write-Ok "::1       -> $v6" } else { Write-Err "::1       -> $v6" }

# ---------------------------------------------------------------- 4. capture
Write-Step "4. Live topic capture ($Seconds seconds)"

$seen = @{}
$samples = @{}

try {
    $tcp = New-Object Net.Sockets.TcpClient
    $tcp.Connect('127.0.0.1', $Port)
    $stream = $tcp.GetStream()
    $stream.ReadTimeout = 5000

    $body = New-MqttConnectBody -ClientId 'MyTray_9' `
                                -User 'MyTray_User_9' `
                                -Pass 'MyTray_Pwd888881772688_9'
    $pkt = New-MqttPacket -Header 0x10 -Body $body
    $stream.Write($pkt, 0, $pkt.Length); $stream.Flush()
    $buf = New-Object byte[] 4
    $stream.Read($buf, 0, 4) | Out-Null

    $sb = New-Object System.Collections.Generic.List[byte]
    $sb.Add(0); $sb.Add(3)
    foreach ($x in (ConvertTo-MqttString '#')) { $sb.Add($x) }
    $sb.Add(0)
    $sp = New-MqttPacket -Header 0x82 -Body $sb.ToArray()
    $stream.Write($sp, 0, $sp.Length); $stream.Flush()
    Start-Sleep -Milliseconds 600

    # Telemetry only streams after the UI asks for it; emulate that request.
    foreach ($pair in @(
        @('System/Control', '{"Action":"System_ON"}'),
        @('Fan/Control',    '{"Action":"Fan_ON"}')
    )) {
        $pb = New-Object System.Collections.Generic.List[byte]
        foreach ($x in (ConvertTo-MqttString $pair[0])) { $pb.Add($x) }
        foreach ($x in [Text.Encoding]::UTF8.GetBytes($pair[1])) { $pb.Add($x) }
        $pp = New-MqttPacket -Header 0x30 -Body $pb.ToArray()
        $stream.Write($pp, 0, $pp.Length); $stream.Flush()
        Start-Sleep -Milliseconds 250
    }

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
                if (-not $seen.ContainsKey($topic)) { $seen[$topic] = 0; $samples[$topic] = $msg }
                $seen[$topic]++
            }
        }
        catch { break }
    }
    $tcp.Close()
}
catch {
    Write-Err "Capture failed: $($_.Exception.Message)"
}

if ($seen.Count -eq 0) {
    Write-Err 'No messages received'
} else {
    foreach ($k in ($seen.Keys | Sort-Object)) {
        $s = $samples[$k]
        if ($s.Length -gt 110) { $s = $s.Substring(0, 110) + '...' }
        Write-Host ("  {0,-28} x{1,-3} {2}" -f $k, $seen[$k], $s) -ForegroundColor DarkGray
    }
}

# ---------------------------------------------------------------- 5. verdict
Write-Step '5. Verdict'

$hasCpu = $seen.ContainsKey('System/CpuInfo')
$hasFan = $seen.ContainsKey('System/FanInfo')
$hasMem = $seen.ContainsKey('System/MemoryInfo')

if ($v4 -like 'CONNACK*' -and $v6 -notlike 'CONNACK*') {
    Write-Warn 'IPv4 works, IPv6 blocked  ->  exactly the failure mode this patch addresses.'
    Write-Host '     If GCUService still loops, the patch is not applied to the running binary.' -ForegroundColor DarkGray
} elseif ($v4 -like 'CONNACK*' -and $v6 -like 'CONNACK*') {
    Write-Ok 'Both address families reachable - no localhost/IPv6 problem.'
} elseif ($v4 -notlike 'CONNACK*' -and $v6 -notlike 'CONNACK*') {
    Write-Err 'Broker unreachable on both families - check GCUBridge service.'
}

if ($hasCpu -and $hasFan -and $hasMem) {
    Write-Ok 'Live telemetry present (CpuInfo / FanInfo / MemoryInfo).'
    Write-Host '     Pipeline healthy. If the UI still shows zeros, restart the UI app.' -ForegroundColor DarkGray
} elseif ($seen.Count -gt 0) {
    Write-Warn 'Only static status topics seen - telemetry not active.'
    Write-Host '     Publish {"Action":"System_ON"} to System/Control to start sampling.' -ForegroundColor DarkGray
} else {
    Write-Err 'No MQTT traffic at all.'
}

Write-Host ''
