# Installs Yeet on Windows: yeet.exe to $Prefix\bin and the Web UI to $Prefix\share\yeet\webui.
#
# By default it downloads the prebuilt release for this architecture, so no toolchain is needed
# (this is what `iwr .../install.ps1 -UseBasicParsing | iex` uses). Pass -Build to build from a
# source checkout with Swift instead. `yeet remote` serves the Web UI from $Prefix\share\yeet\webui.
#
# Usage: ./install.ps1 [-Build] [-NoWeb] [-Version vX.Y.Z]
#   -Build    Build from this source checkout with Swift 6 (requires swift; npm for the Web UI).
#   -NoWeb    Skip installing the Web UI.
#   -Version  Release tag to download (defaults to $env:YEET_VERSION, then the latest release).
# Env: YEET_PREFIX (default $HOME\.local), YEET_VERSION, YEET_REPO, YEET_NO_PATH_UPDATE=1.
param(
    [switch]$Build,
    [switch]$NoWeb,
    [string]$Version = $env:YEET_VERSION
)

$ErrorActionPreference = "Stop"

$Prefix = if ($env:YEET_PREFIX) { $env:YEET_PREFIX } elseif ($env:PREFIX) { $env:PREFIX } else { Join-Path $HOME ".local" }
$Repo = if ($env:YEET_REPO) { $env:YEET_REPO } else { "kyooni18/Yeet" }
$Root = $PSScriptRoot
$BinDir = Join-Path $Prefix "bin"

function Die([string]$Message) { throw "Yeet installer: $Message" }

# Windows cannot overwrite an .exe or .dll that is running (for example `yeet update` itself), but it can rename it:
# move the old file aside first, then move the new one in.
function Replace-File([string]$Source, [string]$Target) {
    if (Test-Path $Target) {
        $Old = "$Target.old"
        Remove-Item -Force $Old -ErrorAction SilentlyContinue
        if (Test-Path $Old) { $Old = "$Target.$([guid]::NewGuid().ToString('N')).old" }
        Move-Item -Force $Target $Old
    }
    Move-Item -Force $Source $Target
}

function Install-Bin([string]$Binary) {
    if (-not (Test-Path $Binary -PathType Leaf)) { Die "missing $Binary" }
    foreach ($Name in @("yeet")) {
        Get-Process -Name $Name -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Force $BinDir | Out-Null
    # Stage beside the destination, then replace, so a partial copy never shadows a working install.
    $Staging = Join-Path $BinDir "yeet.exe.new"
    Copy-Item -Force $Binary $Staging
    Replace-File $Staging (Join-Path $BinDir "yeet.exe")
    # Swift runtime DLLs shipped beside the binary (release bundles) must sit next to yeet.exe.
    Get-ChildItem -Path (Split-Path -Parent $Binary) -Filter *.dll -ErrorAction SilentlyContinue |
        ForEach-Object {
            $DllStaging = Join-Path $BinDir "$($_.Name).new"
            Copy-Item -Force $_.FullName $DllStaging
            Replace-File $DllStaging (Join-Path $BinDir $_.Name)
        }
    Write-Host "Installed $(Join-Path $BinDir 'yeet.exe')"
}

function Install-WebUI([string]$Dir) {
    if ($NoWeb) { return }
    if (-not (Test-Path (Join-Path $Dir "index.html") -PathType Leaf)) { return }
    $Share = Join-Path $Prefix "share\yeet"
    $Dest = Join-Path $Share "webui"
    if (Test-Path $Dest) { Remove-Item -Recurse -Force $Dest }
    New-Item -ItemType Directory -Force $Share | Out-Null
    Copy-Item -Recurse -Force $Dir $Dest
    Write-Host "Installed the Web UI to $Dest"
}

function Install-SearXNG([string]$Dir) {
    if (-not (Test-Path (Join-Path $Dir "yeet_search.py") -PathType Leaf)) { return }
    $Share = Join-Path $Prefix "share\yeet"
    $Dest = Join-Path $Share "searxng"
    if (Test-Path $Dest) { Remove-Item -Recurse -Force $Dest }
    New-Item -ItemType Directory -Force $Share | Out-Null
    Copy-Item -Recurse -Force $Dir $Dest
    Write-Host "Installed SearXNG to $Dest"
}

# A source build makes the SearXNG folder itself; Yeet still works (Exa only) if that is not possible.
function Build-SearXNG {
    $Python = Get-Command python -ErrorAction SilentlyContinue
    if (-not $Python) { Write-Warning "python not found; skipping the bundled SearXNG."; return }
    & $Python.Source -I (Join-Path $Root "Scripts\searxng\bundle.py") (Join-Path $Prefix "share\yeet\searxng")
    if ($LASTEXITCODE -ne 0) { Write-Warning "Could not build the bundled SearXNG; web search will use Exa only." }
}

function Update-UserPath {
    if ($env:YEET_NO_PATH_UPDATE -eq "1") { return }
    $UserPath = [Environment]::GetEnvironmentVariable("Path", "User")
    if ((";$UserPath;" -like "*;$BinDir;*") -or (";$UserPath;" -like "*;$BinDir\;*")) { return }
    $NewPath = if ($UserPath) { "$UserPath;$BinDir" } else { $BinDir }
    [Environment]::SetEnvironmentVariable("Path", $NewPath, "User")
    Write-Host "Added $BinDir to your user PATH. Open a new terminal to use 'yeet'."
}

if ($Build) {
    if (-not ($Root -and (Test-Path (Join-Path $Root "Package.swift")))) { Die "-Build must run from a Yeet source checkout" }
    if (-not (Get-Command swift -ErrorAction SilentlyContinue)) { Die "swift is required for -Build (install Swift 6 from swift.org)" }
    swift build --package-path $Root -c release --product yeet
    if ($LASTEXITCODE -ne 0) { Die "swift build failed" }
    $BinPath = (swift build --package-path $Root -c release --show-bin-path | Out-String).Trim()
    Install-Bin (Join-Path $BinPath "yeet.exe")
    if (-not $NoWeb -and (Test-Path (Join-Path $Root "web\package.json"))) {
        if (Get-Command npm -ErrorAction SilentlyContinue) {
            npm --prefix (Join-Path $Root "web") ci --silent
            if ($LASTEXITCODE -ne 0) { Die "Web UI dependency install failed" }
            npm --prefix (Join-Path $Root "web") run build --silent
            if ($LASTEXITCODE -ne 0) { Die "Web UI build failed" }
        }
        Install-WebUI (Join-Path $Root "web\dist")
    }
    Build-SearXNG
    Update-UserPath
    Write-Host "Done. Run: yeet --help"
    return
}

# Download mode: fetch the prebuilt release for this architecture.
$Arch = switch ($env:PROCESSOR_ARCHITECTURE) {
    "AMD64" { "x86_64" }
    "ARM64" { "aarch64" }
    default { Die "unsupported architecture: $env:PROCESSOR_ARCHITECTURE (use -Build from source)" }
}
$Triple = "$Arch-pc-windows-msvc"

if (-not $Version -or $Version -eq "latest") {
    # Resolve the latest tag without an API token via the /releases/latest redirect.
    $Response = Invoke-WebRequest -UseBasicParsing -Method Head -Uri "https://github.com/$Repo/releases/latest"
    $Effective = $Response.BaseResponse.ResponseUri.AbsoluteUri
    if (-not $Effective) { $Effective = $Response.BaseResponse.RequestMessage.RequestUri.AbsoluteUri }
    if ($Effective -notmatch "/tag/([^/]+)$") { Die "could not resolve the latest release (pass -Version, e.g. v0.2.3)" }
    $Version = $Matches[1]
}
if ($Version -notlike "v*") { $Version = "v$Version" }
$Number = $Version.TrimStart("v")

$Base = "yeet-$Number-$Triple"
$Asset = "$Base.zip"
$Url = "https://github.com/$Repo/releases/download/$Version/$Asset"
$Temp = Join-Path ([IO.Path]::GetTempPath()) "yeet-install-$PID"
try {
    New-Item -ItemType Directory -Force $Temp | Out-Null
    $Zip = Join-Path $Temp $Asset
    Write-Host "Downloading $Asset ($Version)..."
    try { Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $Zip }
    catch { Die "download failed: $Url (no Windows release for $Version? use -Build from source)" }

    Invoke-WebRequest -UseBasicParsing -Uri "$Url.sha256" -OutFile "$Zip.sha256"
    $Expected = ((Get-Content "$Zip.sha256" -Raw).Trim() -split "\s+")[0].ToLowerInvariant()
    $Actual = (Get-FileHash $Zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if (-not $Expected -or $Expected -ne $Actual) { Die "checksum mismatch for $Asset" }
    Write-Host "Checksum verified."

    Expand-Archive -Force $Zip -DestinationPath $Temp
    $Dir = Join-Path $Temp $Base
    Install-Bin (Join-Path $Dir "bin\yeet.exe")
    Install-WebUI (Join-Path $Dir "share\yeet\webui")
    Install-SearXNG (Join-Path $Dir "share\yeet\searxng")
} finally {
    if (Test-Path $Temp) { Remove-Item -Recurse -Force $Temp -ErrorAction SilentlyContinue }
}
Update-UserPath
Write-Host "Done. Run: yeet --help"
