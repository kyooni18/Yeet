# Builds a Windows release archive of the Swift `yeet`: bin\yeet.exe with the Swift runtime DLLs beside it,
# plus the Remote web UI in share\yeet\webui. The Windows counterpart of Scripts/package-release.sh.
#   YEET_VERSION  release version (default: the source version)
#   YEET_WITHOUT_REMOTE=1  build without Yeet Remote and skip the web UI
#   YEET_SIGN_PFX / YEET_SIGN_PASSWORD  optional Authenticode signing of yeet.exe
$ErrorActionPreference = "Stop"

$Root = Split-Path -Parent $PSScriptRoot
$Out = if ($env:YEET_PACKAGE_OUT) { $env:YEET_PACKAGE_OUT } else { Join-Path $Root ".build\packages" }
$Version = if ($env:YEET_VERSION) { $env:YEET_VERSION } else {
    $Match = Select-String -Path (Join-Path $Root "Sources\YeetService\CLICommands.swift") -Pattern 'static let version = "([^"]+)"'
    if (-not $Match) { throw "Unable to determine the source version." }
    $Match.Matches[0].Groups[1].Value
}
$Version = $Version.TrimStart('v')

$Target = switch ($env:PROCESSOR_ARCHITECTURE) {
    "AMD64" { "x86_64-pc-windows-msvc" }
    "ARM64" { "aarch64-pc-windows-msvc" }
    default { throw "Unsupported host architecture $env:PROCESSOR_ARCHITECTURE" }
}
$Name = "yeet-$Version-$Target"
$Remote = -not $env:YEET_WITHOUT_REMOTE -or $env:YEET_WITHOUT_REMOTE -eq "0"
$Stage = Join-Path $Root ".build\package-stage\$Name"

Push-Location $Root
try {
    node Scripts\verify-release-version.mjs $Version
    if ($LASTEXITCODE -ne 0) { throw "Release versions are inconsistent." }

    # The VS STL may expect a newer Clang than the Swift toolchain ships; they are compatible.
    $Flags = @("-Xcc", "-D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH", "-Xcxx", "-D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH")
    swift build -c release --product yeet @Flags
    if ($LASTEXITCODE -ne 0) { throw "swift build failed." }
    $BinPath = (swift build -c release --show-bin-path @Flags | Out-String).Trim()
    $Built = Join-Path $BinPath "yeet.exe"

    if ($env:YEET_SIGN_PFX) {
        if (-not $env:YEET_SIGN_PASSWORD) { throw "YEET_SIGN_PASSWORD is required when YEET_SIGN_PFX is set." }
        $SignTool = if ($env:YEET_SIGNTOOL) { $env:YEET_SIGNTOOL } else { (Get-Command signtool.exe).Source }
        $Timestamp = if ($env:YEET_SIGN_TIMESTAMP_URL) { $env:YEET_SIGN_TIMESTAMP_URL } else { "http://timestamp.digicert.com" }
        & $SignTool sign /fd SHA256 /f $env:YEET_SIGN_PFX /p $env:YEET_SIGN_PASSWORD /tr $Timestamp /td SHA256 $Built
        if ($LASTEXITCODE -ne 0) { throw "Authenticode signing failed." }
    }

    if ($Remote) {
        Push-Location web
        try {
            bun install
            if ($LASTEXITCODE -ne 0) { throw "Web UI dependency install failed." }
            bun run build
            if ($LASTEXITCODE -ne 0) { throw "Web UI build failed." }
        } finally { Pop-Location }
    }

    if (Test-Path $Stage) { Remove-Item -Recurse -Force $Stage }
    $Bin = New-Item -ItemType Directory -Force (Join-Path $Stage "bin")
    New-Item -ItemType Directory -Force $Out | Out-Null
    Copy-Item $Built $Bin
    # Bundle the Swift runtime so the binary runs on machines without the toolchain.
    Get-ChildItem $BinPath -Filter *.dll | Copy-Item -Destination $Bin
    $Core = Get-Command swiftCore.dll -ErrorAction SilentlyContinue
    $Runtime = if ($Core) { Split-Path $Core.Source } else {
        Get-ChildItem "$env:LOCALAPPDATA\Programs\Swift\Runtimes" -Recurse -Filter swiftCore.dll | Select-Object -First 1 | Split-Path
    }
    if (-not $Runtime) { throw "Swift runtime DLLs not found." }
    Get-ChildItem $Runtime -Filter *.dll | Copy-Item -Destination $Bin
    if ($Remote) {
        New-Item -ItemType Directory -Force (Join-Path $Stage "share\yeet") | Out-Null
        Copy-Item -Recurse web\dist (Join-Path $Stage "share\yeet\webui")
    }
    if (-not $env:YEET_WITHOUT_SEARXNG -or $env:YEET_WITHOUT_SEARXNG -eq "0") {
        python -I Scripts\searxng\bundle.py (Join-Path $Stage "share\yeet\searxng")
        if ($LASTEXITCODE -ne 0) { throw "SearXNG bundle failed." }
    }
    Copy-Item README.md, CHANGELOG.md, LICENSE.txt, install.ps1 $Stage

    $Staged = Join-Path $Bin "yeet.exe"
    $Actual = (& $Staged --version | Out-String).Trim()
    if ($Actual -ne $Version) { throw "Staged yeet reports '$Actual', expected '$Version'." }
    $Smoke = Join-Path $Root ".build\release-smoke-config"
    $env:YEET_CONFIG_DIR = $Smoke
    try {
        & $Staged model get | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Staged yeet smoke test failed." }
    } finally {
        Remove-Item Env:YEET_CONFIG_DIR
        if (Test-Path $Smoke) { Remove-Item -Recurse -Force $Smoke }
    }

    $Archive = Join-Path $Out "$Name.zip"
    if (Test-Path $Archive) { Remove-Item -Force $Archive }
    Compress-Archive -Path $Stage -DestinationPath $Archive -CompressionLevel Optimal
    $Hash = (Get-FileHash $Archive -Algorithm SHA256).Hash.ToLowerInvariant()
    Set-Content -Encoding ascii -NoNewline -Path "$Archive.sha256" -Value "$Hash  $Name.zip`n"
    Write-Host "Created $Archive"
} finally { Pop-Location }
