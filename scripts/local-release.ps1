<#
.SYNOPSIS
    Local Windows build & GitHub Release uploader for Murmur (no GitHub Actions required).

.EXAMPLE
    # Build Windows Desktop installers + CLI (dry run)
    .\scripts\local-release.ps1 -Tag v0.1.0

    # Build and upload to GitHub Release v0.1.0 (merges with existing Linux/macOS/Android assets)
    .\scripts\local-release.ps1 -Tag v0.1.0 -Upload
#>
[CmdletBinding()]
param(
    [string]$Tag = "",
    [string]$Repo = "",
    [string]$Targets = "desktop,cli",
    [string]$OutDir = "",
    [switch]$Upload,
    [switch]$NoMerge,
    [switch]$Draft,
    [switch]$Publish,
    [switch]$SkipBuild,
    [switch]$Clean
)

$ErrorActionPreference = "Stop"
$Root = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
Set-Location $Root

if (-not $OutDir) {
    $OutDir = Join-Path $Root "release-out"
}

if (-not $Tag) {
    $gitTag = (& git describe --tags --exact-match 2>$null)
    if ($LASTEXITCODE -eq 0 -and $gitTag) {
        $Tag = $gitTag.Trim()
    } else {
        $verLine = Select-String -Path (Join-Path $Root "Cargo.toml") -Pattern '^version = "([^"]+)"' | Select-Object -First 1
        $Tag = if ($verLine) { "v$($verLine.Matches[0].Groups[1].Value)" } else { "v0.1.0" }
    }
}

if (-not $Repo) {
    $origin = (& git remote get-url origin 2>$null)
    if ($origin -match 'github\.com[:/]([^/]+/[^/.]+)(\.git)?$') {
        $Repo = $Matches[1]
    }
}

$arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "aarch64" } else { "x86_64" }
$RustTarget = "$arch-pc-windows-msvc"

Write-Host "==> Murmur Local Windows Release Builder" -ForegroundColor Cyan
Write-Host "    Target:  $RustTarget"
Write-Host "    Tag:     $Tag"
Write-Host "    Repo:    $Repo"
Write-Host "    Targets: $Targets"
Write-Host "    OutDir:  $OutDir"

if ($Clean -and (Test-Path $OutDir)) {
    Remove-Item -Recurse -Force $OutDir
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$BuiltDir = Join-Path ([System.IO.Path]::GetTempPath()) ("murmur-built-" + [guid]::NewGuid().ToString("N"))
$StageDir = Join-Path ([System.IO.Path]::GetTempPath()) ("murmur-stage-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $BuiltDir, $StageDir | Out-Null

try {
    $targetList = $Targets.Split(",") | ForEach-Object { $_.Trim().ToLower() } | Where-Object { $_ }

    if (-not $SkipBuild) {
        foreach ($t in $targetList) {
            switch ($t) {
                "desktop" {
                    Write-Host "==> Building Desktop UI..." -ForegroundColor Cyan
                    Push-Location (Join-Path $Root "apps/desktop/ui")
                    try {
                        if (-not (Test-Path "node_modules")) { npm ci }
                        npm run build
                    } finally { Pop-Location }

                    Write-Host "==> Building Tauri v2 Windows Installers (MSI + NSIS)..." -ForegroundColor Cyan
                    Push-Location (Join-Path $Root "apps/desktop/src-tauri")
                    try {
                        npx --yes "@tauri-apps/cli@2" build --target $RustTarget --bundles msi,nsis
                    } finally { Pop-Location }

                    $bundleDir = Join-Path $Root "target/$RustTarget/release/bundle"
                    $files = Get-ChildItem -Path $bundleDir -Recurse -File -Include *.msi, *.exe
                    if (-not $files) { throw "No .msi or .exe installers found under $bundleDir" }
                    foreach ($f in $files) {
                        Copy-Item $f.FullName -Destination $BuiltDir -Force
                        Copy-Item $f.FullName -Destination $OutDir -Force
                        Write-Host "[OK] Packaged $($f.Name)" -ForegroundColor Green
                    }
                }
                "cli" {
                    Write-Host "==> Building standalone murmur CLI ($RustTarget)..." -ForegroundColor Cyan
                    cargo build --release --target $RustTarget -p murmur-cli
                    $exe = Join-Path $Root "target/$RustTarget/release/murmur.exe"
                    if (-not (Test-Path $exe)) { throw "murmur.exe not found at $exe" }
                    $zipName = "murmur-cli-$RustTarget.zip"
                    $zipPath = Join-Path $BuiltDir $zipName
                    Compress-Archive -Path $exe -DestinationPath $zipPath -Force
                    Copy-Item $zipPath -Destination (Join-Path $OutDir $zipName) -Force
                    Write-Host "[OK] Packaged $zipName" -ForegroundColor Green
                }
                default {
                    throw "Unsupported Windows target: $t (supported: desktop, cli)"
                }
            }
        }
    } else {
        Get-ChildItem -Path $OutDir -File | Where-Object { $_.Name -ne "SHA256SUMS.txt" } | ForEach-Object {
            Copy-Item $_.FullName -Destination $BuiltDir -Force
        }
    }

    $releaseExists = $false
    if ($Upload) {
        if (-not $Repo) { throw "Could not detect GitHub repo; pass -Repo owner/repo" }
        & gh release view $Tag --repo $Repo *> $null
        if ($LASTEXITCODE -eq 0) { $releaseExists = $true }
    }

    if ($Upload -and (-not $NoMerge) -and $releaseExists) {
        Write-Host "==> Merging existing assets from GitHub Release $Tag..." -ForegroundColor Cyan
        $existingDir = Join-Path ([System.IO.Path]::GetTempPath()) ("murmur-existing-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path $existingDir | Out-Null
        try {
            & gh release download $Tag --repo $Repo --dir $existingDir 2>$null
            if ($LASTEXITCODE -eq 0) {
                Get-ChildItem -Path $existingDir -File | Where-Object { $_.Name -ne "SHA256SUMS.txt" } | ForEach-Object {
                    Copy-Item $_.FullName -Destination $StageDir -Force
                }
            }
        } finally {
            Remove-Item -Recurse -Force $existingDir -ErrorAction SilentlyContinue
        }
    }

    Get-ChildItem -Path $BuiltDir -File | ForEach-Object {
        Copy-Item $_.FullName -Destination $StageDir -Force
    }

    function Has-Asset([string[]]$Patterns) {
        foreach ($p in $Patterns) {
            if (Get-ChildItem -Path $StageDir -Filter $p -File -ErrorAction SilentlyContinue) { return $true }
        }
        return $false
    }

    $linuxStatus   = if (Has-Asset @("*.deb", "*.AppImage", "murmur-cli-*linux*")) { "success" } else { "Pending (build on Linux)" }
    $macosStatus   = if (Has-Asset @("*.dmg", "murmur-cli-*apple-darwin*")) { "success" } else { "Pending (build on macOS)" }
    $windowsStatus = if (Has-Asset @("*.msi", "*.exe", "murmur-cli-*windows*")) { "success" } else { "Pending (build on Windows)" }
    $androidStatus = if (Has-Asset @("*.apk", "*.aab")) { "success" } else { "Pending (local Android build)" }
    $iosStatus     = if (Has-Asset @("*xcframework*.zip", "*xcarchive*.zip")) { "success" } else { "Pending (build on macOS)" }
    $extStatus     = if ((Has-Asset @("murmur-extension-chrome-*.zip")) -and (Has-Asset @("murmur-extension-firefox-*.zip"))) { "success" } else { "Pending (local build)" }

    $isPartial = (@($linuxStatus, $macosStatus, $windowsStatus, $androidStatus, $iosStatus, $extStatus) | Where-Object { $_ -ne "success" }).Count -gt 0
    $shouldDraft = (-not $Publish) -and ($Draft -or $isPartial)

    $notesFile = Join-Path $Root "release-notes.md"
    $pyArgs = @(
        (Join-Path $Root "scripts/generate-release-notes.py"),
        "--tag", $Tag,
        "--artifacts-dir", $StageDir,
        "--output", $notesFile,
        "--job-status", "Desktop — Linux (x86_64/ARM64)=$linuxStatus",
        "--job-status", "Desktop — macOS (Universal)=$macosStatus",
        "--job-status", "Desktop — Windows (x64/ARM64)=$windowsStatus",
        "--job-status", "Android (APK/AAB)=$androidStatus",
        "--job-status", "iOS / iPadOS (XCFramework/Archive)=$iosStatus",
        "--job-status", "Browser Extensions (Chrome/Firefox)=$extStatus"
    )
    if ($shouldDraft) { $pyArgs += "--is-draft" }

    Write-Host "==> Generating SHA256SUMS.txt and release notes..." -ForegroundColor Cyan
    python @pyArgs
    Copy-Item (Join-Path $StageDir "SHA256SUMS.txt") -Destination (Join-Path $OutDir "SHA256SUMS.txt") -Force

    if ($Upload) {
        $uploadFiles = @((Get-ChildItem -Path $BuiltDir -File).FullName) + (Join-Path $StageDir "SHA256SUMS.txt")
        if ($releaseExists) {
            Write-Host "==> Uploading assets to existing GitHub Release $Tag..." -ForegroundColor Cyan
            & gh release upload $Tag @uploadFiles --repo $Repo --clobber
            $editArgs = @("release", "edit", $Tag, "--repo", $Repo, "--title", "Murmur $Tag", "--notes-file", $notesFile)
            if ($Publish) { $editArgs += "--draft=false" } elseif ($Draft) { $editArgs += "--draft" }
            & gh @editArgs
        } else {
            Write-Host "==> Creating GitHub Release $Tag..." -ForegroundColor Cyan
            $allStage = @((Get-ChildItem -Path $StageDir -File).FullName)
            $createArgs = @("release", "create", $Tag) + $allStage + @("--repo", $Repo, "--title", "Murmur $Tag", "--notes-file", $notesFile)
            if ($shouldDraft) { $createArgs += "--draft" }
            & gh @createArgs
        }
        $url = & gh release view $Tag --repo $Repo --json url --jq .url
        Write-Host "[OK] GitHub Release updated: $url" -ForegroundColor Green
    } else {
        Write-Host "[OK] Dry-run build complete! Re-run with -Upload to push to GitHub Releases." -ForegroundColor Green
    }
} finally {
    Remove-Item -Recurse -Force $BuiltDir, $StageDir -ErrorAction SilentlyContinue
}
