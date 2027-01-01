# SPDX-License-Identifier: MIT
# Install one or more .ipa files onto running iOS (munch) over USB or Wi-Fi.
param(
    [ValidateSet('Auto', 'USB', 'WiFi')][string]$Transport = 'Auto',
    [string[]]$Files = @(),
    [string]$Phone = ''
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'apps-push.ps1')

function Select-IpaFiles {
    $picked = [Collections.Generic.List[string]]::new()
    $appsDir = Join-Path $PSScriptRoot 'apps'
    $bundled = @(if (Test-Path -LiteralPath $appsDir -PathType Container) {
        Get-ChildItem -LiteralPath $appsDir -Filter '*.ipa' -File | Sort-Object Name
    })
    Write-Host ''
    Write-Host ' Install IPA to running iOS (USB or Wi-Fi)'
    Write-Host ''
    Write-Host '   1  Pick .ipa file(s) with file browser dialog'
    Write-Host '   2  Type or drag-and-drop path to an .ipa file'
    if ($bundled.Count -gt 0) {
        Write-Host "   3  Install from apps\ folder ($($bundled.Count) file(s))"
    }
    Write-Host '   0  Cancel'
    Write-Host ''
    $choice = Read-Host 'Choose [1]'
    if (!$choice) { $choice = '1' }
    if ($choice -eq '0') { return @() }
    if ($choice -eq '1') {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            $dlg = [Windows.Forms.OpenFileDialog]::new()
            $dlg.Title = 'Select IPA file(s) to install'
            $dlg.Filter = 'iOS App Archive (*.ipa)|*.ipa|All files (*.*)|*.*'
            $dlg.Multiselect = $true
            if (Test-Path -LiteralPath $appsDir -PathType Container) { $dlg.InitialDirectory = $appsDir }
            if ($dlg.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) {
                foreach ($f in $dlg.FileNames) { $picked.Add($f) }
            }
        } catch {
            Write-Host 'File dialog unavailable; enter path manually.' -ForegroundColor Yellow
            $raw = (Read-Host 'Path to .ipa').Trim().Trim('"')
            if ($raw) { $picked.Add($raw) }
        }
    } elseif ($choice -eq '2') {
        $raw = (Read-Host 'Path to .ipa').Trim().Trim('"')
        if ($raw) { $picked.Add($raw) }
    } elseif ($choice -eq '3' -and $bundled.Count -gt 0) {
        Write-Host ''
        for ($i = 0; $i -lt $bundled.Count; $i++) {
            Write-Host ("   {0}  {1} ({2:N1} MiB)" -f ($i + 1), $bundled[$i].Name, ($bundled[$i].Length / 1MB))
        }
        Write-Host '   A  All files above'
        $sel = (Read-Host 'Pick number or A [A]').Trim()
        if (!$sel -or $sel -match '^[Aa]$') {
            foreach ($b in $bundled) { $picked.Add($b.FullName) }
        } elseif ($sel -match '^\d+$') {
            $idx = [int]$sel - 1
            if ($idx -ge 0 -and $idx -lt $bundled.Count) { $picked.Add($bundled[$idx].FullName) }
        }
    }
    $valid = @(foreach ($p in $picked) {
        if (Test-Path -LiteralPath $p -PathType Leaf) { (Resolve-Path -LiteralPath $p).Path }
        else { Write-Host "Not found: $p" -ForegroundColor Yellow }
    })
    return $valid
}

function Send-IpaUsb([string]$Token, [string[]]$Paths) {
    $py = Get-Command python -ErrorAction SilentlyContinue
    if (!$py) { $py = Get-Command py -ErrorAction SilentlyContinue }
    $usbScript = Join-Path $PSScriptRoot 'usbmux-winusb.py'
    if ($py -and (Test-Path -LiteralPath $usbScript -PathType Leaf)) {
        Write-Host 'Trying USB install via usbmux-winusb.py...'
        & $py.Source $usbScript --push-ipa $Token @Paths
        if ($LASTEXITCODE -eq 0) { return $true }
        Write-Host 'USB relay unavailable or failed.' -ForegroundColor Yellow
    }
    $idev = Join-Path $PSScriptRoot 'bin\ideviceinstaller.exe'
    if (!(Test-Path -LiteralPath $idev -PathType Leaf)) {
        $cmd = Get-Command ideviceinstaller -ErrorAction SilentlyContinue
        $idev = if ($cmd) { $cmd.Source } else { '' }
    }
    if ($idev) {
        $okAll = $true
        foreach ($p in $Paths) {
            Write-Host "Installing $(Split-Path -Leaf $p) via ideviceinstaller..."
            & $idev -i $p
            if ($LASTEXITCODE -ne 0) { $okAll = $false }
        }
        return $okAll
    }
    return $false
}

function Send-IpaWifi([string]$Token, [string[]]$Paths, [string]$PhoneOverride) {
    $ipFile = Join-Path $PSScriptRoot 'phone-ip.txt'
    $last = ''
    if (Test-Path -LiteralPath $ipFile -PathType Leaf) {
        $last = "$(Get-Content -LiteralPath $ipFile -TotalCount 1)".Trim()
        if ($last -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { $last = '' }
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $found = $null
    if ($PhoneOverride) {
        Write-Host "Connecting to $PhoneOverride over Wi-Fi..."
        $found = Find-AppsPhone @($PhoneOverride) $Token $clock 5000
    } else {
        $subnets = @(Get-LocalIPv4Subnets)
        if (!$subnets.Count) {
            Write-Host 'No local IPv4 network found. Connect PC and phone to the same Wi-Fi.' -ForegroundColor Yellow
            return $false
        }
        if ($last) {
            foreach ($s in $subnets) {
                if ($last.StartsWith($s.Prefix)) {
                    Write-Host "Trying last phone IP $last..."
                    $clock.Restart()
                    $found = Find-AppsPhone @($last) $Token $clock 3000
                    break
                }
            }
        }
        if (!$found) {
            Write-Host 'Searching for phone via UDP multicast...'
            $udpHosts = @(Find-AppsPhoneUdp 3500)
            if ($udpHosts.Count) {
                $clock.Restart()
                $found = Find-AppsPhone $udpHosts $Token $clock 3000
            }
        }
        if (!$found) {
            $arpHosts = @(Get-LocalArpNeighbors $subnets)
            if ($arpHosts.Count) {
                Write-Host "Checking $($arpHosts.Count) active LAN neighbors..."
                $clock.Restart()
                $found = Find-AppsPhone $arpHosts $Token $clock 2500
            }
        }
        if (!$found) {
            foreach ($s in $subnets) {
                $p = $s.Prefix
                Write-Host "Scanning ${p}0/24..."
                $hosts = @(1..254 | ForEach-Object { "$p$_" } | Where-Object { $_ -ne $s.IP })
                $clock.Restart()
                for ($i = 0; $i -lt $hosts.Count -and !$found -and $clock.ElapsedMilliseconds -lt 6000; $i += 32) {
                    $end = [Math]::Min($hosts.Count - 1, $i + 31)
                    $found = Find-AppsPhone $hosts[$i..$end] $Token $clock 6000
                }
                if ($found) { break }
            }
        }
    }
    if (!$found) {
        Write-Host 'Could not reach the phone over Wi-Fi. Check session-token.txt and Wi-Fi.' -ForegroundColor Yellow
        return $false
    }
    try {
        $seen = $found.Client.Client.RemoteEndPoint.Address.ToString()
        if ($seen -ne $last) { Set-Content -LiteralPath $ipFile -Value $seen -Encoding ascii }
        Write-Host "Connected to phone at $seen"
        $found.Client.ReceiveTimeout = 300000
        $found.Client.SendTimeout = 300000
        $installed = 0
        foreach ($path in $Paths) {
            $info = Get-Item -LiteralPath $path
            $inputFile = [IO.File]::OpenRead($info.FullName)
            try {
                Write-Host ("  Installing {0} ({1:N1} MiB)..." -f $info.Name, ($inputFile.Length / 1MB))
                Send-AppsLine $found.Stream "FILE $($inputFile.Length) $($info.Name)"
                $inputFile.CopyTo($found.Stream)
                do {
                    $line = $found.Reader.ReadLine()
                    if ($null -eq $line) { throw 'The phone disconnected before reporting the result.' }
                    if ($line.StartsWith('| ')) { Write-Host ('    ' + $line.Substring(2)) }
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
        Send-AppsLine $found.Stream 'END'
        Write-Host "Wi-Fi: installed $installed of $($Paths.Count) IPA files."
        return ($installed -eq $Paths.Count)
    } finally {
        try { $found.Reader.Dispose() } finally { $found.Client.Dispose() }
    }
}

$tokenFile = Join-Path $PSScriptRoot 'session-token.txt'
if (!(Test-Path -LiteralPath $tokenFile -PathType Leaf)) {
    Write-Host 'No session-token.txt: boot iOS with start.bat first.' -ForegroundColor Yellow
    exit 1
}
$token = (Get-Content -LiteralPath $tokenFile -TotalCount 1).Trim()
if ($token -cnotmatch '^[0-9a-f]{32}$') {
    Write-Host 'session-token.txt is not a valid session token.' -ForegroundColor Yellow
    exit 1
}

if (!$Files.Count) {
    $Files = @(Select-IpaFiles)
}
if (!$Files.Count) {
    Write-Host 'No IPA selected. Cancelled.'
    exit 0
}

if ($PSBoundParameters.ContainsKey('Transport')) {
    $mode = $Transport
} else {
    Write-Host ''
    Write-Host '   1  Auto (try USB first, fallback to Wi-Fi)'
    Write-Host '   2  USB only (requires Apple USB driver + libimobiledevice)'
    Write-Host '   3  Wi-Fi only'
    $t = Read-Host 'Connection [1]'
    $mode = switch ($t) { '2' { 'USB' } '3' { 'WiFi' } default { 'Auto' } }
}

$ok = $false
if ($mode -eq 'USB' -or $mode -eq 'Auto') {
    $ok = Send-IpaUsb -Token $token -Paths $Files
    if (!$ok -and $mode -eq 'Auto') {
        Write-Host 'Falling back to Wi-Fi...'
        $ok = Send-IpaWifi -Token $token -Paths $Files -PhoneOverride $Phone
    }
} else {
    $ok = Send-IpaWifi -Token $token -Paths $Files -PhoneOverride $Phone
}
exit ($(if ($ok) { 0 } else { 1 }))
