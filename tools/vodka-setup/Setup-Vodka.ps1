<#
.SYNOPSIS
  Sets up VODKA for your own copy of the Xbox Series game and puts a launch icon on your Desktop.

.DESCRIPTION
  1. Checks your game folder (it must contain game_scarlett_master.exe) and reports the game build.
  2. Downloads the official VODKA portable release (vodka-win64.zip) from github.com/skuza-oss/vodka
     and verifies it against that release's SHA256SUMS.txt (or uses a zip you already downloaded).
  3. Extracts it to its own folder, outside your game folder. Game files are never changed.
  4. Installs the Direct3D 12 Agility SDK runtime with VODKA's own downloader (pinned SHA-256 digests).
  5. Optionally copies ViceHook.dll + ViceMenu.asi into VODKA's mods folder (from a zip you downloaded).
  6. Creates a Desktop shortcut that starts the VODKA launcher in your game folder, so it finds the game.

  Run it from PowerShell:
    powershell -ExecutionPolicy Bypass -File .\Setup-Vodka.ps1 -GameDir "D:\Games\GTA VI"
  Without -GameDir it opens a folder picker.

.PARAMETER GameDir
  Folder that contains game_scarlett_master.exe.
.PARAMETER InstallDir
  Where VODKA goes. Default: %USERPROFILE%\VODKA. Must not be inside the game folder.
.PARAMETER VodkaZip
  Use an already-downloaded vodka-win64.zip instead of downloading it.
.PARAMETER VodkaSha256
  Expected SHA-256 for -VodkaZip (from the release's SHA256SUMS.txt). Required with -VodkaZip.
.PARAMETER Runtimes
  Components for scripts\get-runtimes.ps1. Default: D3D12 (required). Others: DLSS, Streamline, MFG, FSR,
  XeSS, SDL3, DLSSRR, DLSSINT8. You can also install them later on the launcher's Runtimes page.
.PARAMETER ViceHookZip
  Optional ViceHook-<version>-windows-x64.zip from github.com/0x000NULL/vicehook/releases.
.PARAMETER ViceHookSha256
  Expected SHA-256 for -ViceHookZip (from its .sha256 file). Required with -ViceHookZip.
.PARAMETER ShortcutName
  Desktop icon name. Default: "GTA VI (VODKA)".
#>
[CmdletBinding()]
param(
    [string]$GameDir,
    [string]$InstallDir = (Join-Path $env:USERPROFILE 'VODKA'),
    [string]$VodkaZip,
    [string]$VodkaSha256,
    [string[]]$Runtimes = @('D3D12'),
    [string]$ViceHookZip,
    [string]$ViceHookSha256,
    [string]$ShortcutName = 'GTA VI (VODKA)'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is many times slower with the progress bar
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$GameExe = 'game_scarlett_master.exe'
$Release = 'https://github.com/skuza-oss/vodka/releases/latest/download'
$ViceHookBuildStamp = 1794606036          # PE timestamp of build 1.0.2.1, the build ViceHook and First-person FOV support

function Step($text) { Write-Host "`n==> $text" -ForegroundColor Cyan }
function Ok($text)   { Write-Host "    $text" -ForegroundColor Green }
function Warn($text) { Write-Host "    $text" -ForegroundColor Yellow }
function Fail($text) { Write-Host "`nSTOPPED: $text" -ForegroundColor Red; exit 1 }

function Get-Sha256($path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLowerInvariant() }

function Get-PeTimestamp($path) {
    $fs = [IO.File]::OpenRead($path)
    try {
        $br = New-Object IO.BinaryReader($fs)
        if ($br.ReadUInt16() -ne 0x5A4D) { return $null }          # 'MZ'
        $fs.Position = 0x3C; $pe = $br.ReadInt32()
        $fs.Position = $pe
        if ($br.ReadUInt32() -ne 0x00004550) { return $null }      # 'PE\0\0'
        $fs.Position = $pe + 8
        return $br.ReadUInt32()
    } finally { $fs.Dispose() }
}

function Test-Inside($child, $parent) {
    $c = [IO.Path]::GetFullPath($child).TrimEnd('\') + '\'
    $p = [IO.Path]::GetFullPath($parent).TrimEnd('\') + '\'
    return $c.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)
}

# --- 0. Basics -------------------------------------------------------------------------------------
if (-not [Environment]::Is64BitOperatingSystem) { Fail 'VODKA needs 64-bit Windows 10 or 11.' }

# --- 1. Game folder --------------------------------------------------------------------------------
Step 'Game folder'
if (-not $GameDir) {
    Add-Type -AssemblyName System.Windows.Forms
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = "Select the folder that contains $GameExe"
    if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { Fail 'No game folder selected.' }
    $GameDir = $dlg.SelectedPath
}
$GameDir = [IO.Path]::GetFullPath($GameDir)
$gamePath = Join-Path $GameDir $GameExe
if (-not (Test-Path -LiteralPath $gamePath -PathType Leaf)) {
    $found = Get-ChildItem -LiteralPath $GameDir -Filter $GameExe -Recurse -Depth 3 -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $found) { Fail "$GameExe is not in $GameDir (or 3 folders below it)." }
    $GameDir = $found.DirectoryName; $gamePath = $found.FullName
    Warn "Found the game one level down: using $GameDir"
}
Ok "Game: $gamePath"
$stamp = Get-PeTimestamp $gamePath
if ($stamp -eq $ViceHookBuildStamp) { Ok 'Build 1.0.2.1 (supported by ViceHook and First-person FOV).' }
elseif ($stamp) { Warn "Build stamp $stamp is not 1.0.2.1 ($ViceHookBuildStamp): VODKA may still run it; ViceHook and First-person FOV need 1.0.2.1." }

# --- 2. VODKA release ------------------------------------------------------------------------------
Step 'VODKA release'
$InstallDir = [IO.Path]::GetFullPath($InstallDir)
if (Test-Inside $InstallDir $GameDir) { Fail "Install VODKA outside the game folder (InstallDir is inside $GameDir)." }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('vodka-setup-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    if ($VodkaZip) {
        if (-not $VodkaSha256) { Fail '-VodkaZip needs -VodkaSha256 (the vodka-win64.zip line of the release SHA256SUMS.txt).' }
        $zip = [IO.Path]::GetFullPath($VodkaZip); $expected = $VodkaSha256.Trim().ToLowerInvariant()
    } else {
        $zip = Join-Path $tmp 'vodka-win64.zip'
        $sums = Join-Path $tmp 'SHA256SUMS.txt'
        Write-Host '    Downloading vodka-win64.zip and SHA256SUMS.txt from the latest GitHub release...'
        Invoke-WebRequest -UseBasicParsing -Uri "$Release/SHA256SUMS.txt" -OutFile $sums
        Invoke-WebRequest -UseBasicParsing -Uri "$Release/vodka-win64.zip" -OutFile $zip
        $line = Get-Content -LiteralPath $sums | Where-Object { $_ -match '^\s*([0-9a-fA-F]{64})\s+\*?vodka-win64\.zip\s*$' } | Select-Object -First 1
        if (-not $line) { Fail 'SHA256SUMS.txt has no line for vodka-win64.zip.' }
        $expected = ([regex]::Match($line, '[0-9a-fA-F]{64}')).Value.ToLowerInvariant()
    }
    $actual = Get-Sha256 $zip
    if ($actual -ne $expected) { Fail "vodka-win64.zip checksum mismatch.`n  expected $expected`n  got      $actual`nNothing was installed." }
    Ok "Checksum verified: $actual"

    $extract = Join-Path $tmp 'x'
    Expand-Archive -LiteralPath $zip -DestinationPath $extract -Force
    $launcher = Get-ChildItem -LiteralPath $extract -Filter 'vodka-launcher.exe' -Recurse -Depth 2 -File | Select-Object -First 1
    if (-not $launcher) { Fail 'The zip has no vodka-launcher.exe.' }
    $src = $launcher.DirectoryName
    if (-not (Test-Path -LiteralPath (Join-Path $src 'vodka.exe'))) { Fail 'The zip has no vodka.exe beside the launcher.' }
    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    Copy-Item -Path (Join-Path $src '*') -Destination $InstallDir -Recurse -Force
    Ok "Installed to $InstallDir"
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
$launcherExe = Join-Path $InstallDir 'vodka-launcher.exe'

# --- 3. Runtimes -----------------------------------------------------------------------------------
Step "Runtimes ($($Runtimes -join ', '))"
$getRuntimes = Join-Path $InstallDir 'scripts\get-runtimes.ps1'
if (Test-Path -LiteralPath $getRuntimes) {
    try {
        # In-process so the -Components array binds as an array (powershell -File would pass one string).
        & $getRuntimes -Destination $InstallDir -Components $Runtimes
        Ok 'Runtimes installed and verified.'
    } catch {
        Warn "The runtime downloader stopped: $($_.Exception.Message)"
        Warn 'Install them on the launcher''s Runtimes page instead.'
    }
} else {
    Warn 'scripts\get-runtimes.ps1 is not in this release: install the runtimes on the launcher''s Runtimes page.'
}

# --- 4. ViceHook (optional) ------------------------------------------------------------------------
if ($ViceHookZip) {
    Step 'ViceHook + ViceMenu'
    if (-not $ViceHookSha256) { Fail '-ViceHookZip needs -ViceHookSha256 (from the release''s .sha256 file).' }
    $vh = [IO.Path]::GetFullPath($ViceHookZip)
    $actual = Get-Sha256 $vh
    $expected = ([regex]::Match($ViceHookSha256, '[0-9a-fA-F]{64}')).Value.ToLowerInvariant()
    if ($actual -ne $expected) { Fail "ViceHook zip checksum mismatch.`n  expected $expected`n  got      $actual" }
    Ok "Checksum verified: $actual"
    $vtmp = Join-Path ([IO.Path]::GetTempPath()) ('vicehook-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        Expand-Archive -LiteralPath $vh -DestinationPath $vtmp -Force
        $mods = Join-Path $InstallDir 'mods'
        New-Item -ItemType Directory -Force -Path $mods | Out-Null
        foreach ($name in 'ViceHook.dll', 'ViceMenu.asi') {
            $f = Get-ChildItem -LiteralPath $vtmp -Filter $name -Recurse -Depth 3 -File | Select-Object -First 1
            if (-not $f) { Fail "$name is not in the ViceHook zip." }
            Copy-Item -LiteralPath $f.FullName -Destination $mods -Force
            Ok "$name -> $mods"
        }
    } finally {
        Remove-Item -LiteralPath $vtmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --- 5. Desktop shortcut ---------------------------------------------------------------------------
Step 'Desktop shortcut'
$desktop = [Environment]::GetFolderPath('Desktop')   # follows OneDrive Desktop redirection
if (-not $desktop) { $desktop = Join-Path $env:USERPROFILE 'Desktop' }
New-Item -ItemType Directory -Force -Path $desktop | Out-Null
$lnkPath = Join-Path $desktop "$ShortcutName.lnk"
$shell = New-Object -ComObject WScript.Shell
$lnk = $shell.CreateShortcut($lnkPath)
$lnk.TargetPath = $launcherExe
$lnk.WorkingDirectory = $GameDir                     # the launcher looks for the game in its start folder first
$lnk.IconLocation = "$launcherExe,0"
$lnk.Description = 'Start the VODKA launcher for your game copy'
$lnk.Save()
Ok "Created $lnkPath"

Write-Host "`nDone. Double-click '$ShortcutName' on your Desktop, then:" -ForegroundColor Green
Write-Host '  1. Play: check the game folder shows your folder (pick it once if not; the launcher remembers it).'
Write-Host '  2. Runtimes: install anything still marked as recommended (DLSS/FSR as you like).'
Write-Host '  3. PC Setup: Apply all recommended (pagefile, GPU scheduling, shader cache).'
Write-Host '  4. Play.'
if ($ViceHookZip) { Write-Host '  In game, press F4 (or RB + d-pad right) for ViceMenu.' }
Write-Host 'Back up your saves before trying cheats.' -ForegroundColor Yellow
