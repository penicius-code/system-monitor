<#
  install-deps.ps1 - installs what the system monitor needs to read the CPU sensors (temperature, package power,
  voltage). Everything else in the monitor works without it.
    1. PowerShell 7.4 or newer   the sensor library is loaded as a .NET 8 / 9 / 10 build
    2. PawnIO                    the signed driver LibreHardwareMonitor reads the CPU sensors through
    3. Sensor libraries          LibreHardwareMonitorLib and the four libraries it references, downloaded from
                                 nuget.org into .\lib. Each package is checked against the SHA256 listed below
                                 before anything is unpacked.
  Steps 1 and 2 use winget when it is there, else the official installers from GitHub. Anything already
  installed is skipped. Needs admin for steps 1 and 2; re-launches itself elevated.
  Run it through "Install Dependencies.bat".

    install-deps.ps1             install what is missing
    install-deps.ps1 -CheckOnly  only report what is installed, change nothing
    install-deps.ps1 -LibOnly    only step 3 (no admin needed, no installer is run)

  Undo: delete the lib folder; uninstall PawnIO and PowerShell 7 from Windows Settings > Apps.
#>
param([switch]$CheckOnly, [switch]$LibOnly)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is many times slower with the progress bar in 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$MinPwsh = [version]'7.4'
$LibDir = Join-Path $PSScriptRoot 'lib'

# Pinned packages from nuget.org. {arch} and {tfm} are filled in for this PC (see Get-Tfm).
# To move to a newer version: change Version, download the package once, check it, and put its SHA256 here.
$Packages = @(
    @{ Id = 'LibreHardwareMonitorLib'; Version = '0.9.6'; Licence = 'MPL-2.0'
       Sha256 = '60db5e0d9135f4658b385cae139d3b9eaeac0a8e867d322d20b5dbe4c4039197'
       Entry = 'runtimes/win-{arch}/lib/{tfm}/LibreHardwareMonitorLib.dll' }
    @{ Id = 'HidSharp'; Version = '2.6.4'; Licence = 'see LICENSE.txt in the package'
       Sha256 = 'cf55d4b4d7b42dc1d8496b7b592ba00d1ecd48a70bc07bd8dabd3e9976d108e7'
       Entry = 'lib/netstandard2.0/HidSharp.dll' }
    @{ Id = 'DiskInfoToolkit'; Version = '1.1.2'; Licence = 'MPL-2.0'
       Sha256 = 'a997f0b3701e20b2ab9296e07ee4f74f877e75015277fb6bd314ade1e2c4db13'
       Entry = 'lib/{tfm}/DiskInfoToolkit.dll' }
    @{ Id = 'RAMSPDToolkit-NDD'; Version = '1.4.2'; Licence = 'MPL-2.0'
       Sha256 = '57c893824a68c71538055f242586616d4205a671c300897c21b2a6f88270ce64'
       Entry = 'lib/{tfm}/RAMSPDToolkit-NDD.dll' }
    @{ Id = 'BlackSharp.Core'; Version = '1.0.7'; Licence = 'MPL-2.0'
       Sha256 = '4f713fe18ee7c85a7c49f28309adaa815714333326aa81fd4d4a81619ecaa0ab'
       Entry = 'lib/{tfm}/BlackSharp.Core.dll' }
)

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not $CheckOnly -and -not $LibOnly -and -not (Test-Admin)) {
    Write-Host 'Asking for admin rights (needed to install a driver and PowerShell for all users)...'
    try {
        Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', "`"$PSCommandPath`"")
    }
    catch { Write-Host 'Admin rights were not given. Nothing was installed.' -ForegroundColor Red }
    return
}

function Get-PwshVersion {
    $candidates = @("$env:ProgramFiles\PowerShell\7\pwsh.exe", "$env:ProgramFiles\PowerShell\7-preview\pwsh.exe")
    $onPath = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($onPath) { $candidates += $onPath.Source }
    $best = $null
    foreach ($exe in $candidates | Select-Object -Unique) {
        if (-not (Test-Path -LiteralPath $exe)) { continue }
        try {
            $v = [version]((& $exe -NoProfile -NoLogo -Command '$PSVersionTable.PSVersion.ToString()' 2>$null) -replace '-.*$', '')
            if (-not $best -or $v -gt $best) { $best = $v }
        } catch {}
    }
    $best
}

# The library build that matches the .NET inside the installed PowerShell 7: 7.4 = .NET 8, 7.5 = .NET 9, 7.6+ = .NET 10
function Get-Tfm([version]$pwsh) {
    if (-not $pwsh -or $pwsh -lt $MinPwsh) { return $null }
    if ($pwsh -ge [version]'7.6') { 'net10.0' } elseif ($pwsh -ge [version]'7.5') { 'net9.0' } else { 'net8.0' }
}

function Get-Arch {
    switch ($env:PROCESSOR_ARCHITECTURE) { 'ARM64' { 'arm64' } 'x86' { 'x86' } default { 'x64' } }
}

function Test-PawnIO {
    $svc = Get-Service -Name PawnIO -ErrorAction SilentlyContinue
    $key = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO' -ErrorAction SilentlyContinue
    if ($svc -or $key) { if ($key.DisplayVersion) { $key.DisplayVersion } else { 'installed' } }
}

# Names of the library files that are missing from .\lib
function Get-MissingLibs {
    foreach ($p in $Packages) {
        $name = Split-Path $p.Entry -Leaf
        if (-not (Test-Path -LiteralPath (Join-Path $LibDir $name))) { $name }
    }
}

function Invoke-Winget([string]$id) {
    $wg = Get-Command winget.exe -ErrorAction SilentlyContinue
    if (-not $wg) { Write-Host '  winget not available, using the direct download.'; return $false }
    Write-Host "  winget install $id ..."
    $wgArgs = @('install', '--id', $id, '--exact', '--source', 'winget', '--silent',
        '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    if ($id -eq 'Microsoft.PowerShell') { $wgArgs += '--scope', 'machine' }   # picks the MSI, installs for all users
    & $wg.Source @wgArgs | Out-Host
    # 0 = installed; -1978335189 = already installed and no newer version
    return ($LASTEXITCODE -eq 0 -or $LASTEXITCODE -eq -1978335189)
}

function Get-Download([string]$url, [string]$name) {
    $file = Join-Path $env:TEMP $name
    Write-Host "  downloading $url"
    Invoke-WebRequest -Uri $url -OutFile $file -UseBasicParsing
    Unblock-File -LiteralPath $file
    $file
}

function Install-Pwsh {
    if (Invoke-Winget 'Microsoft.PowerShell') { return }
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
    $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/PowerShell/PowerShell/releases/latest' -UseBasicParsing -Headers @{ 'User-Agent' = 'sysmon-installer' }
    $asset = $rel.assets | Where-Object name -like "PowerShell-*-win-$arch.msi" | Select-Object -First 1
    if (-not $asset) { throw "no PowerShell MSI for $arch in release $($rel.tag_name)" }
    $msi = Get-Download $asset.browser_download_url $asset.name
    Write-Host "  installing $($asset.name) ..."
    $p = Start-Process msiexec.exe -ArgumentList @('/i', "`"$msi`"", '/qn', '/norestart', 'ADD_PATH=1') -Wait -PassThru
    if ($p.ExitCode -notin 0, 3010) { throw "PowerShell MSI failed with exit code $($p.ExitCode)" }
}

function Install-PawnIO {
    if (Invoke-Winget 'namazso.PawnIO') { return }
    $exe = Get-Download 'https://github.com/namazso/PawnIO.Setup/releases/latest/download/PawnIO_setup.exe' 'PawnIO_setup.exe'
    Write-Host '  installing PawnIO ...'
    $p = Start-Process $exe -ArgumentList '-install', '-silent' -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "PawnIO setup failed with exit code $($p.ExitCode)" }
}

# Downloads each pinned package, checks its SHA256 and unpacks the one DLL it is needed for into .\lib.
# All packages are checked first: a mismatch stops the step before a single file is written.
function Install-Libs([string]$tfm) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $arch = Get-Arch
    $ready = @()
    foreach ($p in $Packages) {
        $id = $p.Id.ToLowerInvariant()
        $url = "https://api.nuget.org/v3-flatcontainer/$id/$($p.Version)/$id.$($p.Version).nupkg"
        $file = Get-Download $url "sysmon-$id.$($p.Version).nupkg"
        # computed with .NET directly: Get-FileHash can be missing when Windows PowerShell is started from a
        # PowerShell 7 window (it inherits that one's module path)
        $sha = [Security.Cryptography.SHA256]::Create()
        $stream = [IO.File]::OpenRead($file)
        try { $hash = -join ($sha.ComputeHash($stream) | ForEach-Object { $_.ToString('x2') }) }
        finally { $stream.Dispose(); $sha.Dispose() }
        if ($hash -ne $p.Sha256) {
            Remove-Item -LiteralPath $file -Force
            throw "$($p.Id) $($p.Version): SHA256 is $hash, expected $($p.Sha256). Nothing was unpacked."
        }
        $ready += @{ File = $file; Entry = $p.Entry.Replace('{arch}', $arch).Replace('{tfm}', $tfm); Id = $p.Id }
    }
    if (-not (Test-Path -LiteralPath $LibDir)) { $null = New-Item -ItemType Directory -Path $LibDir }
    foreach ($r in $ready) {
        $zip = [IO.Compression.ZipFile]::OpenRead($r.File)
        try {
            $entry = $zip.Entries | Where-Object FullName -eq $r.Entry | Select-Object -First 1
            if (-not $entry) { throw "$($r.Id): $($r.Entry) is not in the package" }
            $target = Join-Path $LibDir $entry.Name
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
            Write-Host "  lib\$($entry.Name)"
        }
        finally { $zip.Dispose() }
        Remove-Item -LiteralPath $r.File -Force
    }
}

Write-Host ''
Write-Host 'System monitor - dependencies for the CPU sensors' -ForegroundColor Cyan
Write-Host ''
$failed = 0

# 1. PowerShell 7.4+
$pv = Get-PwshVersion
if ($pv -and $pv -ge $MinPwsh) { Write-Host "[ok]   PowerShell $pv" -ForegroundColor Green }
elseif ($CheckOnly -or $LibOnly) { Write-Host "[need] PowerShell $MinPwsh or newer (found: $(if ($pv) { $pv } else { 'none' }))" -ForegroundColor Yellow }
else {
    Write-Host "[..]   PowerShell $MinPwsh+ (found: $(if ($pv) { $pv } else { 'none' }))"
    try {
        Install-Pwsh
        $pv = Get-PwshVersion
        if ($pv -and $pv -ge $MinPwsh) { Write-Host "[ok]   PowerShell $pv installed" -ForegroundColor Green }
        else { throw "still not found after install (found: $pv)" }
    }
    catch { Write-Host "[fail] PowerShell: $($_.Exception.Message)" -ForegroundColor Red; $failed++ }
}

# 2. PawnIO driver
$pw = Test-PawnIO
if ($pw) { Write-Host "[ok]   PawnIO driver $pw" -ForegroundColor Green }
elseif ($CheckOnly -or $LibOnly) { Write-Host '[need] PawnIO driver' -ForegroundColor Yellow }
else {
    Write-Host '[..]   PawnIO driver'
    try {
        Install-PawnIO
        $pw = Test-PawnIO
        if ($pw) { Write-Host "[ok]   PawnIO driver $pw installed" -ForegroundColor Green } else { throw 'still not found after install' }
    }
    catch { Write-Host "[fail] PawnIO: $($_.Exception.Message)" -ForegroundColor Red; $failed++ }
}

# 3. Sensor libraries in .\lib
$missing = @(Get-MissingLibs)
$tfm = Get-Tfm $pv
if (-not $missing.Count) { Write-Host "[ok]   Sensor libraries in lib\ ($($Packages.Count) files)" -ForegroundColor Green }
elseif ($CheckOnly) { Write-Host "[need] Sensor libraries in lib\ (missing: $($missing -join ', '))" -ForegroundColor Yellow }
elseif (-not $tfm) { Write-Host "[fail] Sensor libraries: they need PowerShell $MinPwsh or newer, which is not installed" -ForegroundColor Red; $failed++ }
else {
    Write-Host "[..]   Sensor libraries ($tfm build) from nuget.org"
    try {
        Install-Libs $tfm
        $missing = @(Get-MissingLibs)
        if ($missing.Count) { throw "still missing: $($missing -join ', ')" }
        Write-Host '[ok]   Sensor libraries unpacked into lib\' -ForegroundColor Green
    }
    catch { Write-Host "[fail] Sensor libraries: $($_.Exception.Message)" -ForegroundColor Red; $failed++ }
    finally { Remove-Item (Join-Path $env:TEMP 'sysmon-*.nupkg') -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
if ($CheckOnly) { Write-Host 'Check only: nothing was changed.' }
elseif ($failed) {
    Write-Host 'Something failed (see above). The monitor still runs, just without the CPU sensors.' -ForegroundColor Red
    Write-Host 'Manual installs: https://aka.ms/powershell-release?tag=stable  and  https://pawnio.eu/'
}
else {
    Write-Host 'Done. Start the monitor with "Start System Monitor.bat" and click Yes on the admin prompt.' -ForegroundColor Green
    Write-Host 'If the CPU temperature still shows n/a, restart the PC once (new driver).'
}
