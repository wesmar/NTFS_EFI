# build.ps1 - Builds NTFS_EFI, EC, and ntfs_probe with MSVC (without EDK2 BaseTools).
# Outputs: bin\x64\{ntfs,EC,ntfs_probe}.efi and bin\arm64\{ntfs,EC,ntfs_probe}.efi
# The release archive is produced separately by pack-data.sh (data\NTFS_EFI.7z).
#
#   .\build.ps1                    # every tool, every architecture
#   .\build.ps1 -Platform x64      # one architecture only
#   .\build.ps1 -Diag              # diagnostic NTFS refusal codes (NTFS_DIAG_STATUS=1)
#   .\build.ps1 -SelfTest          # compile the EC scripted test path (EC_SELFTEST=1)
#
# -Diag is intended only for identifying which NTFS restriction rejected an
# operation. Each NTFS_REFUSE site returns a distinct status instead of the
# generic EFI_UNSUPPORTED status observed by the application. Without this
# switch, the diagnostic argument is removed by the preprocessor and leaves no
# trace in the production image.
#
# -SelfTest applies only to EC. It enables EC_SELFTEST so SelfTest.c is included
# in the image. Without this switch, the translation unit compiles to nothing;
# the production image contains neither the test code nor the activation-flag
# check.
#
# Architectures are built from the same sources - nothing in the three tools is
# processor specific. What differs is the EDK II libraries they link: lib\x64
# ships prebuilt, lib\arm64 is produced by lib\build-arm64-libs.ps1, which this
# script runs on demand.
param(
    [switch]$Diag,
    [switch]$SelfTest,
    [ValidateSet('x64', 'arm64')]
    [string[]]$Platform = @('x64', 'arm64')
)
$ErrorActionPreference = "Stop"

Write-Host "========================================================" -ForegroundColor Cyan
Write-Host " Building NTFS_EFI Release Artifacts (Pure C / MSVC)" -ForegroundColor Cyan
Write-Host "========================================================" -ForegroundColor Cyan

$config  = "Release"
$binDir  = Join-Path $PSScriptRoot "bin"
$libDir  = Join-Path $PSScriptRoot "lib"

# Every tool, and where each project leaves its image.
$targets = @(
    @{ Name = 'ntfs.efi';       Project = 'src\ntfs.vcxproj' }
    @{ Name = 'EC.efi';         Project = 'ec\EC.vcxproj' }
    @{ Name = 'ntfs_probe.efi'; Project = 'probe\ntfs_probe.vcxproj' }
)

# ============================================================================
# 1. Locate MSBuild and prove the requested architectures can actually be built
#
# Select on evidence, not on a version number: an installation is only usable
# if the compiler for the target architecture is really on disk. vswhere
# -products * also reports installations that ship no C++ compiler at all.
# ============================================================================
$vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path $vswhere)) {
    Write-Error "vswhere.exe was not found. Install Visual Studio with the MSBuild component."
}

# MSVC names the ARM64 cross compiler directory 'arm64' and the x64 one 'x64'.
$compilerDir = @{ 'x64' = 'x64'; 'arm64' = 'arm64' }

$msBuildPath = $null
$toolsetPath = $null
$instances = & $vswhere -all -products * -prerelease -format json | ConvertFrom-Json
foreach ($instance in ($instances | Sort-Object { [version]$_.installationVersion } -Descending)) {
    $candidateMsBuild = Join-Path $instance.installationPath "MSBuild\Current\Bin\MSBuild.exe"
    if (-not (Test-Path -LiteralPath $candidateMsBuild)) { continue }

    $msvcRoot = Join-Path $instance.installationPath "VC\Tools\MSVC"
    if (-not (Test-Path -LiteralPath $msvcRoot)) { continue }

    $candidateToolset = Get-ChildItem -LiteralPath $msvcRoot -Directory -ErrorAction SilentlyContinue |
        Sort-Object { [version]$_.Name } -Descending |
        Where-Object {
            $bin = Join-Path $_.FullName "bin\Hostx64"
            foreach ($p in $Platform) {
                if (-not (Test-Path -LiteralPath (Join-Path $bin "$($compilerDir[$p])\cl.exe"))) { return $false }
            }
            return $true
        } | Select-Object -First 1

    if ($candidateToolset) {
        $msBuildPath = $candidateMsBuild
        $toolsetPath = $candidateToolset.FullName
        break
    }
}

if (-not $msBuildPath) {
    Write-Error ("No Visual Studio installation provides cl.exe for: " + ($Platform -join ', ') +
                 ". Install the matching 'MSVC ... build tools' component (ARM64 is a separate one).")
}

Write-Host "[build] MSBuild : $msBuildPath" -ForegroundColor Green
Write-Host "[build] MSVC    : $toolsetPath" -ForegroundColor Green
Write-Host "[build] Targets : $($Platform -join ', ')" -ForegroundColor Green

# ============================================================================
# 2. Make sure the EDK II libraries for each architecture are present
# ============================================================================
# Union of what the three projects link. Missing one of these is a link error
# thousands of lines later, so say it here instead.
$requiredLibs = @(
    'BaseDebugPrintErrorLevelLib', 'BaseLib', 'BasePrintLib', 'BaseSynchronizationLib',
    'GlueLib', 'IntrinsicLib', 'UefiApplicationEntryPoint', 'UefiBootServicesTableLib',
    'UefiDebugLibConOut', 'UefiDevicePathLibDevicePathProtocol', 'UefiFileHandleLib',
    'UefiHiiLib', 'UefiHiiServicesLib', 'UefiLib', 'UefiMemoryAllocationLib',
    'UefiMemoryLib', 'UefiRuntimeServicesTableLib', 'UefiShellLib', 'UefiSortLib'
)

foreach ($p in $Platform) {
    $platformLibDir = Join-Path $libDir $p
    $missing = @($requiredLibs | Where-Object {
        -not (Test-Path -LiteralPath (Join-Path $platformLibDir "$_.lib"))
    })

    if ($missing.Count -eq 0) { continue }

    if ($p -eq 'arm64') {
        # These are generated, not shipped - build them rather than fail.
        Write-Host "[build] lib\arm64 is incomplete; building the ARM64 EDK II libraries" -ForegroundColor Yellow
        & (Join-Path $libDir 'build-arm64-libs.ps1')
        if ($LASTEXITCODE -ne 0) { Write-Error "Building the ARM64 EDK II libraries failed." }

        $missing = @($requiredLibs | Where-Object {
            -not (Test-Path -LiteralPath (Join-Path $platformLibDir "$_.lib"))
        })
    }

    if ($missing.Count -gt 0) {
        Write-Error ("lib\$p is missing: " + (($missing | ForEach-Object { "$_.lib" }) -join ', '))
    }
}

# ============================================================================
# 3. Build
# ============================================================================
$diagArg     = if ($Diag)     { '/p:NtfsDiag=1' }  else { '/p:NtfsDiag=0' }
$selfTestArg = if ($SelfTest) { '/p:EcSelfTest=1' } else { '/p:EcSelfTest=0' }
if ($Diag)     { Write-Host "[build] WARNING : NTFS diagnostic refusal codes are enabled; this is not a production image." -ForegroundColor Yellow }
if ($SelfTest) { Write-Host "[build] WARNING : the EC scripted self-test path is compiled into EC.efi." -ForegroundColor Yellow }

$produced = [ordered]@{}

foreach ($p in $Platform) {
    $outDir = Join-Path $binDir $p
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null

    foreach ($target in $targets) {
        Write-Host "[build] Target  : $($target.Name) ($config|$p)" -ForegroundColor Yellow
        $project = Join-Path $PSScriptRoot $target.Project

        & $msBuildPath $project /p:Configuration=$config /p:Platform=$p `
            $diagArg $selfTestArg /t:Rebuild /m /nologo /v:m
        if ($LASTEXITCODE -ne 0) { Write-Error "$($target.Project) failed with exit code $LASTEXITCODE." }

        # Every project writes into bin\<platform>\<config>\; the artifact
        # belongs one level up, next to its siblings.
        $staged = Join-Path $outDir "$config\$($target.Name)"
        if (-not (Test-Path -LiteralPath $staged)) {
            Write-Error "$($target.Name) was not produced at $staged."
        }
        $final = Join-Path $outDir $target.Name
        Copy-Item -LiteralPath $staged -Destination $final -Force
        $produced["$p/$($target.Name)"] = $final
    }
}

# ============================================================================
# 4. Remove intermediates, including anything left by the pre-split layout
# ============================================================================
$scratch = @(
    (Join-Path $PSScriptRoot 'build')
    (Join-Path $PSScriptRoot 'bin\Release')      # single-architecture layout
    (Join-Path $PSScriptRoot 'ec\x64')           # EC's old per-project output
    (Join-Path $PSScriptRoot 'ec\build')
    (Join-Path $PSScriptRoot '.vs')
)
foreach ($p in $Platform) { $scratch += (Join-Path $binDir "$p\$config") }

foreach ($path in $scratch) {
    if (Test-Path -LiteralPath $path) {
        Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ============================================================================
# 5. Report
# ============================================================================
Write-Host ""
Write-Host "========================================================" -ForegroundColor Cyan
Write-Host " Build completed successfully." -ForegroundColor Green
foreach ($key in $produced.Keys) {
    $item = Get-Item -LiteralPath $produced[$key]
    $hash = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.Substring(0, 16)
    Write-Host ("  {0,-24} {1,8:N0} B  sha256:{2}..." -f $key, $item.Length, $hash) -ForegroundColor White
}
Write-Host " Release archive: ./pack-data.sh  ->  data\NTFS_EFI.7z" -ForegroundColor White
Write-Host "========================================================" -ForegroundColor Cyan
