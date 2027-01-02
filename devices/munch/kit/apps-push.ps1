# SPDX-License-Identifier: MIT
# Based on xiongnemo/hakios-alioth bcd1819, 6753306 and 82b96e5 (Windows IPA push, XNUP command line, package settings).

function New-AppsPush {
    param([string]$Root)

    $dir = Join-Path $Root 'apps'
    $files = @(Get-ChildItem -LiteralPath $dir -Filter '*.ipa' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -ieq '.ipa' } | Sort-Object Length, Name)
    $bytes = New-Object byte[] 16
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($bytes) } finally { $random.Dispose() }
    @{ Files = $files; Token = [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant() }
}

function Hide-KitBootSecrets([string]$Text) {
    $Text -replace '(?i)(?<!\S)(apps_token|wifi_mac|munch_id|dt_serial)=\S*', '$1=<hidden>' -replace ' {2,}', ' '
}

# settings.txt (made by assemble, changed later with settings.bat): boot-args put on the kernel's line at every start,
# KEY=VALUE separated by spaces or lines, # starts a comment; a key there replaces the package's own value of it, and
# the last of a key in the file counts. The launcher sets epoch and apps_token itself; storage and passcode modes are
# chosen by the launcher's own switches (DSU, keep-data), never here.
function Read-KitSettings([string]$Root) {
    $file = Join-Path $Root 'settings.txt'
    $out = [Collections.Generic.List[string]]::new()
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { return ,$out.ToArray() }
    foreach ($raw in [IO.File]::ReadAllLines($file, [Text.Encoding]::UTF8)) {
        $text = ($raw -replace '#.*$', '').Trim()
        foreach ($word in ($text -split '\s+' | Where-Object { $_ })) {
            if ($word -cnotmatch '^[A-Za-z0-9_.]+=[\x21-\x7e]*$') {
                Write-Host "settings.txt: '$word' is not KEY=VALUE (letters, digits and signs, no spaces): not used" -ForegroundColor Yellow
                continue
            }
            $key = ($word -split '=', 2)[0]
            if ($key -match '^(?:epoch|apps_token|apps_url|wifi_mac|munch_id|dsu_\w+|ufs(?:_\w+)?|root_apfs|var_store|var_hfs(?:_new)?|rd|munch_passcode)$') {
                Write-Host "settings.txt: $key is set by the launcher itself: not used" -ForegroundColor Yellow
                continue
            }
            for ($i = $out.Count - 1; $i -ge 0; $i--) { if (($out[$i] -split '=', 2)[0] -ceq $key) { $out.RemoveAt($i) } }
            $out.Add($word)
        }
    }
    return ,$out.ToArray()
}

# Local per-package synthetic Apple ID / NAC identity (never shared or committed): kept in ios-munch/identity.json
# and passed as munch_id=<uuid>:<40-hex> so munch_anisetted and munch_nacd share the same identity across RAM boots.
# Match derive_serial_number() in userland/src/munch_anisetted.mm so About (dt_serial) and login share one serial.
function Get-KitDerivedSerial([string]$DeviceId, [string]$HardwareHex) {
    $seed = "$($HardwareHex.ToLowerInvariant()):$($DeviceId.ToUpperInvariant()):nac-arm64-v1"
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($seed))
    } finally { $sha.Dispose() }
    $alpha = '0123456789ABCDEFGHJKMNPQRSTVWXYZ'
    $chars = New-Object char[] 10
    for ($i = 0; $i -lt 10; $i++) { $chars[$i] = $alpha[$digest[16 + $i] -band 31] }
    return -join $chars
}

function Read-OrCreate-KitIdentity([string]$Root, [switch]$NoCreate) {
    $file = Join-Path $Root 'identity.json'
    $uuidRe = '^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$'
    $hexRe = '^[0-9A-Fa-f]{40}$'
    if (Test-Path -LiteralPath $file -PathType Leaf) {
        try {
            $obj = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
            $devId = [string]$obj.device_id
            $hwHex = ([string]$obj.hardware_hex).ToLowerInvariant()
            if ($devId -match $uuidRe -and $hwHex -match $hexRe) {
                return "munch_id=$($devId.ToUpperInvariant()):$hwHex"
            }
        } catch { }
        if ($NoCreate) { return $null }
    } elseif ($NoCreate) {
        return $null
    }
    $devId = [Guid]::NewGuid().ToString().ToUpperInvariant()
    $bytes = New-Object byte[] 20
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $hwHex = [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
    $json = "{`"device_id`":`"$devId`",`"hardware_hex`":`"$hwHex`"}`n"
    [IO.File]::WriteAllText($file, $json, [Text.UTF8Encoding]::new($false))
    return "munch_id=${devId}:$hwHex"
}

function Reset-KitIdentity([string]$Root) {
    $file = Join-Path $Root 'identity.json'
    $bak = Join-Path $Root 'identity.json.bak'
    if (Test-Path -LiteralPath $file -PathType Leaf) {
        Copy-Item -LiteralPath $file -Destination $bak -Force
        Remove-Item -LiteralPath $file -Force
        Write-Host 'Backed up previous identity.json to identity.json.bak.'
    }
    $null = Read-OrCreate-KitIdentity -Root $Root
    Write-Host 'Generated a fresh private identity.json (never share this file).' -ForegroundColor Green
}

function Update-KitPayload {
    param([byte[]]$Bytes, [string]$AppsToken, [switch]$Dsu, [int]$DataMode, [string[]]$BootSettings = @())

    if ($Bytes.Length -lt 32 -or $Bytes.Length -gt 63MB -or
        [BitConverter]::ToUInt32($Bytes, 0) -ne 0x50554e58 -or
        [BitConverter]::ToUInt32($Bytes, 4) -ne $Bytes.Length - 8) {
        throw 'Invalid XNUP payload.'
    }
    if ($AppsToken -and $AppsToken -cnotmatch '^[0-9a-f]{32}$') { throw 'Invalid apps session token.' }

    $out = New-Object IO.MemoryStream
    $seen = @{}
    $settings = ''
    $versionLength = 0
    try {
        $out.Write($Bytes, 0, 8)
        for ($at = 8; $at + 24 -le $Bytes.Length;) {
            $name = [Text.Encoding]::ASCII.GetString($Bytes, $at, 16).TrimEnd([char]0)
            if (!$name) { break }
            $len = [BitConverter]::ToUInt32($Bytes, $at + 16)
            $pad = [long]([Math]::Ceiling($len / 16.0) * 16)
            if ($seen.ContainsKey($name) -or $len -eq 0 -or $pad -gt $Bytes.Length - $at - 24 -or
                ($Dsu -and $name -notin @('kernel', 'ramdisk', 'cmdline', 'kernel.ver'))) {
                throw 'Invalid XNUP payload entries.'
            }
            $seen[$name] = $true
            if ($name -eq 'kernel.ver') { $versionLength = $len - 1 }
            if ($name -ne 'cmdline') {
                $out.Write($Bytes, $at, 24 + $pad)
            } else {
                if ($Bytes[$at + 23 + $len] -ne 0) { throw 'Invalid XNUP command line.' }
                $settings = [Text.Encoding]::ASCII.GetString($Bytes, $at + 24, $len - 1)
                if ($Dsu) {
                    if ($settings -match '(?:^|\s)(?:dsu_\w+|ufs(?:_\w+)?|root_apfs|var_store|var_hfs(?:_new)?|rd)=' -or
                        ($DataMode -and $settings -match '(?:^|\s)(?:munch_passcode|usb|usb_gadget|otg|usbmsc)=[1-9]')) {
                        throw 'The payload already selects a storage, USB or passcode mode incompatible with DSU.'
                    }
                    $epoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                    $settings = $settings -replace '(?<!\S)epoch=\d+(?=\s|$)', "epoch=$epoch"
                    if ($DataMode -eq 1) { $settings = 'dsu_data=1 dsu_newfs=1 ' + $settings }
                    if ($DataMode -eq 2) { $settings = 'dsu_data=2 ' + $settings }
                }
                $settings = ($settings -replace '(?<!\S)(?:apps_token|apps_url)=\S*', '').TrimEnd()
                foreach ($word in $BootSettings) {
                    # The kernel takes a key's first value: the package's own one goes, the setting's comes at the end.
                    $key = ($word -split '=', 2)[0]
                    if ($Dsu -and $DataMode -and $word -match '^(?:usb|usb_gadget|otg|usbmsc)=[1-9]') {
                        throw "settings.txt: $word cannot be used with DSU data."
                    }
                    $settings = ([regex]::Replace($settings, '(?<!\S)' + [regex]::Escape($key) + '=\S*', '') -replace '\s+', ' ').Trim()
                    $settings = "$settings $word".Trim()
                }
                if ($AppsToken) {
                    # The loader prints its fixed 607-byte boot_args copy. Keep the token in the
                    # extended /chosen line read by kern.bootargs, beyond that diagnostic copy.
                    $settings = $settings.PadRight([Math]::Max(607, $settings.Length + 1)) + "apps_token=$AppsToken"
                }
                $entry = [Text.Encoding]::ASCII.GetBytes($settings + [char]0)
                $out.Write($Bytes, $at, 16)
                $length = [BitConverter]::GetBytes([uint32]$entry.Length)
                $out.Write($length, 0, 4)
                $out.Write((New-Object byte[] 4), 0, 4)
                $out.Write($entry, 0, $entry.Length)
                for ($i = $entry.Length; $i % 16; $i++) { $out.WriteByte(0) }
            }
            $at += 24 + $pad
        }
        if (!$seen.kernel -or !$seen.ramdisk -or !$seen.cmdline -or
            $at -ne $Bytes.Length - 24 -or [BitConverter]::ToUInt32($Bytes, $at + 16) -ne 0 -or
            $out.Length + 24 -gt 63MB) {
            throw 'The boot needs a kernel, a small ramdisk and a command line.'
        }
        if ($Dsu -and $settings.Length -gt 703) { throw 'The boot arguments exceed the DSU handoff budget.' }
        if (($AppsToken -or $BootSettings.Count) -and 160 + $versionLength + $settings.Length -gt 1022) {
            throw 'The boot arguments exceed the loader handoff budget: remove some of settings.txt.'
        }
        if ($settings -match '(?<!\S)munch_cell=1(?=\s|$)') {
            # kern.bootargs shows user space the cellular profile after the line while there is room
            # (pexpert/gen/bootargs.c): the arguments user space reads have to fit in it.
            $shown = ($settings -replace '\s+', ' ').Trim()
            foreach ($word in @('munch_modem=7', 'munch_modem_sim=1', 'munch_commcenter=0', 'munch_modem_data=1',
                    'munch_modem_sms=1', 'munch_modem_voice=1', 'munch_modem_impl=2', 'baseband=1', 'airplane=1')) {
                $key = ($word -split '=', 2)[0]
                if ($shown -notmatch ('(?<!\S)' + [regex]::Escape($key) + '=')) { $shown += " $word" }
            }
            if (160 + $versionLength + $shown.Length -gt 1022) {
                throw 'munch_cell=1 needs room on the boot line for its profile: remove some of settings.txt.'
            }
        }

        $out.Write((New-Object byte[] 24), 0, 24)
        $payload = $out.ToArray()
        [BitConverter]::GetBytes([uint32]($payload.Length - 8)).CopyTo($payload, 4)
        @{ Bytes = $payload; CommandLine = $settings }
    } finally {
        $out.Dispose()
    }
}

function Send-AppsLine($Stream, [string]$Line) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($Line + "`n")
    $Stream.Write($bytes, 0, $bytes.Length)
}

function Get-LocalIPv4Subnets {
    $defaultIf = (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1).InterfaceIndex
    $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' -and $_.AddressState -eq 'Preferred' })
    if (!$ips.Count) {
        $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' })
    }
    $sorted = @($ips | Sort-Object @{ Expression = { if ($null -ne $defaultIf -and $_.InterfaceIndex -eq $defaultIf) { 0 } else { 1 } } }, InterfaceIndex)
    $seen = @{}
    $out = [Collections.Generic.List[object]]::new()
    foreach ($entry in $sorted) {
        $ip = [string]$entry.IPAddress
        $dot = $ip.LastIndexOf('.')
        if ($dot -le 0) { continue }
        $prefix = $ip.Substring(0, $dot + 1)
        if ($seen.ContainsKey($prefix)) { continue }
        $seen[$prefix] = $true
        $out.Add([pscustomobject]@{
            IP        = $ip
            Prefix    = $prefix
            Broadcast = "${prefix}255"
        })
    }
    return @($out)
}

function Get-LocalArpNeighbors($Subnets) {
    $out = [Collections.Generic.List[string]]::new()
    try {
        $neighbors = Get-NetNeighbor -AddressFamily IPv4 -State Reachable,Stale,Delay,Probe -ErrorAction Stop
        foreach ($n in $neighbors) {
            $ip = $n.IPAddress
            if (!$ip -or $ip -eq '255.255.255.255' -or $ip.EndsWith('.255')) { continue }
            foreach ($s in $Subnets) {
                if ($ip.StartsWith($s.Prefix) -and $ip -ne $s.IP -and !$out.Contains($ip)) {
                    $out.Add($ip)
                }
            }
        }
    } catch { }
    return @($out)
}

function Find-AppsPhoneUdp([int]$TimeoutMs = 3500) {
    $subnets = @(Get-LocalIPv4Subnets)
    $localIps = @{}
    foreach ($s in $subnets) { $localIps[$s.IP] = $true }
    $found = [Collections.Generic.List[string]]::new()
    $clients = [Collections.Generic.List[object]]::new()
    $group = [Net.IPAddress]::Parse('239.255.72.75')
    $probe = [Text.Encoding]::ASCII.GetBytes("DISCOVER`n")
    try {
        # Bind one UDP client per active IPv4 subnet so multi-homed Windows hosts
        # (WSL, Hyper-V, VPN) send multicast DISCOVER out the real LAN/Wi-Fi NIC.
        foreach ($s in $subnets) {
            $udp = $null
            try {
                $ipAddr = [Net.IPAddress]::Parse($s.IP)
                $udp = [Net.Sockets.UdpClient]::new()
                $udp.ExclusiveAddressUse = $false
                $udp.Client.SetSocketOption([Net.Sockets.SocketOptionLevel]::Socket, [Net.Sockets.SocketOptionName]::ReuseAddress, $true)
                $udp.EnableBroadcast = $true
                $udp.Client.Bind([Net.IPEndPoint]::new($ipAddr, 0))
                try {
                    $mreq = [Net.Sockets.MulticastOption]::new($group, $ipAddr)
                    $udp.Client.SetSocketOption([Net.Sockets.SocketOptionLevel]::IP, [Net.Sockets.SocketOptionName]::AddMembership, $mreq)
                    $udp.Client.SetSocketOption([Net.Sockets.SocketOptionLevel]::IP, [Net.Sockets.SocketOptionName]::MulticastInterface, $ipAddr.GetAddressBytes())
                } catch { }
                $clients.Add(@{
                    Client = $udp
                    Targets = @(
                        [Net.IPEndPoint]::new($group, 48620),
                        [Net.IPEndPoint]::new([Net.IPAddress]::Parse($s.Broadcast), 48620)
                    )
                })
            } catch {
                if ($udp) { $udp.Close() }
            }
        }
        if (!$clients.Count) { return @() }
        $sendProbe = {
            foreach ($entry in $clients) {
                foreach ($ep in $entry.Targets) {
                    try { [void]$entry.Client.Send($probe, $probe.Length, $ep) } catch { }
                }
            }
        }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        & $sendProbe
        $resent = $false
        while ($sw.ElapsedMilliseconds -lt $TimeoutMs -and !$found.Count) {
            if (!$resent -and $sw.ElapsedMilliseconds -ge 1200) {
                & $sendProbe
                $resent = $true
            }
            foreach ($entry in $clients) {
                if ($entry.Client.Client.Poll(25000, [Net.Sockets.SelectMode]::SelectRead)) {
                    $remote = [Net.IPEndPoint]::new([Net.IPAddress]::Any, 0)
                    try {
                        $data = $entry.Client.Receive([ref]$remote)
                        $msg = [Text.Encoding]::UTF8.GetString($data).Trim()
                        $sender = $remote.Address.ToString()
                        if ($msg -ceq 'hakios-apps 1' -and !$localIps.ContainsKey($sender) -and !$found.Contains($sender)) {
                            $found.Add($sender)
                            break
                        }
                    } catch { }
                }
            }
        }
    } catch { } finally {
        foreach ($entry in $clients) { $entry.Client.Close() }
    }
    return @($found)
}

function Find-AppsPhone($Hosts, [string]$Token, [Diagnostics.Stopwatch]$Clock, [int]$TimeoutMs) {
    $tries = [Collections.Generic.List[object]]::new()
    $phone = $null
    try {
        foreach ($address in $Hosts) {
            $client = [Net.Sockets.TcpClient]::new()
            try {
                $tries.Add(@{ Client = $client; Task = $client.ConnectAsync($address, 48620) })
            } catch {
                $client.Dispose()
            }
        }
        $remaining = $TimeoutMs - $Clock.ElapsedMilliseconds
        if (!$tries.Count -or $remaining -le 0) { return }
        try {
            $tasks = [Threading.Tasks.Task[]]@($tries | ForEach-Object { $_.Task })
            [void][Threading.Tasks.Task]::WaitAll($tasks, [int][Math]::Min(3000, $remaining))
        } catch { }

        foreach ($attempt in $tries) {
            $remaining = $TimeoutMs - $Clock.ElapsedMilliseconds
            if ($remaining -le 0) { break }
            if ($attempt.Task.Status -ne 'RanToCompletion') { continue }
            $client = $attempt.Client
            $reader = $null
            try {
                $client.ReceiveTimeout = [int][Math]::Min(1500, $remaining)
                $client.SendTimeout = $client.ReceiveTimeout
                $stream = $client.GetStream()
                $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8, $false, 4096, $true)
                if ($reader.ReadLine() -ne 'hakios-apps 1') { continue }
                $remaining = $TimeoutMs - $Clock.ElapsedMilliseconds
                if ($remaining -le 0) { break }
                $client.ReceiveTimeout = [int][Math]::Min(1500, $remaining)
                Send-AppsLine $stream "TOKEN $Token"
                if ($reader.ReadLine() -ne 'OK') { continue }
                $phone = @{ Client = $client; Stream = $stream; Reader = $reader }
                return $phone
            } catch {
                # Try the other addresses if this connection closed or timed out.
            } finally {
                if (!$phone -and $reader) { $reader.Dispose() }
            }
        }
    } finally {
        foreach ($attempt in $tries) {
            if (!$phone -or $attempt.Client -ne $phone.Client) { $attempt.Client.Dispose() }
        }
    }
}

function Send-KitApps($Push, [int]$TimeoutSec = 600) {
    if (!$Push -or !$Push.Files.Count) { return }
    $phone = $null
    $installed = 0
    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $timeoutMs = $TimeoutSec * 1000
        Write-Host "Waiting up to $TimeoutSec seconds for iOS to join Wi-Fi. Leave this window open."
        while (!$phone -and $clock.ElapsedMilliseconds -lt $timeoutMs) {
            # Recheck active subnets so the PC can join Wi-Fi while the phone starts.
            $subnetsNow = @(Get-LocalIPv4Subnets)
            $udpHosts = @(Find-AppsPhoneUdp 3500)
            if ($udpHosts.Count) {
                $phone = Find-AppsPhone $udpHosts $Push.Token $clock $timeoutMs
            }
            if (!$phone) {
                $arpHosts = @(Get-LocalArpNeighbors $subnetsNow)
                if ($arpHosts.Count) {
                    $phone = Find-AppsPhone $arpHosts $Push.Token $clock $timeoutMs
                }
            }
            if (!$phone) {
                foreach ($subnet in $subnetsNow) {
                    $prefix = $subnet.Prefix
                    $hosts = @(1..254 | ForEach-Object { "$prefix$_" } | Where-Object { $_ -ne $subnet.IP })
                    for ($i = 0; $i -lt $hosts.Count -and !$phone -and $clock.ElapsedMilliseconds -lt $timeoutMs; $i += 32) {
                        $end = [Math]::Min($hosts.Count - 1, $i + 31)
                        $phone = Find-AppsPhone $hosts[$i..$end] $Push.Token $clock $timeoutMs
                    }
                    if ($phone) { break }
                }
            }
            $remaining = $timeoutMs - $clock.ElapsedMilliseconds
            if (!$phone -and $remaining -gt 0) { Start-Sleep -Milliseconds ([int][Math]::Min(10000, $remaining)) }
        }
        if (!$phone) {
            Write-Host 'Apps were skipped. Connect the PC and phone to the same Wi-Fi network and try the next boot.' -ForegroundColor Yellow
            return
        }

        Write-Host 'Munch found. Installing apps from the package...'
        $phone.Client.ReceiveTimeout = 300000
        $phone.Client.SendTimeout = 300000
        foreach ($file in $Push.Files) {
            $inputFile = [IO.File]::OpenRead($file.FullName)
            try {
                Write-Host ("  Installing {0} ({1:N1} MiB)..." -f $file.Name, ($inputFile.Length / 1MB))
                Send-AppsLine $phone.Stream "FILE $($inputFile.Length) $($file.Name)"
                $inputFile.CopyTo($phone.Stream)
                do {
                    $line = $phone.Reader.ReadLine()
                    if ($null -eq $line) { throw 'The phone disconnected before reporting the result.' }
                } until ($line -ceq 'DONE 1' -or $line -ceq 'DONE 0')
                if ($line -ceq 'DONE 1') {
                    $installed++
                    Write-Host '    Installed.' -ForegroundColor Green
                } else {
                    Write-Host '    Installation failed on the phone.' -ForegroundColor Yellow
                }
            } finally {
                $inputFile.Dispose()
            }
        }
        Send-AppsLine $phone.Stream 'END'
    } catch {
        Write-Host 'App transfer stopped. Check the Wi-Fi connection and that the IPAs are readable.' -ForegroundColor Yellow
    } finally {
        if ($phone) {
            try { $phone.Reader.Dispose() } finally { $phone.Client.Dispose() }
        }
    }
    Write-Host "Installed $installed of $($Push.Files.Count) IPA files."
}
