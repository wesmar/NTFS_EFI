<#
.SYNOPSIS
Builds the ARM64 (AArch64) EDK II static libraries this repository links
against, from a VisualUEFI checkout, into lib\arm64.

.DESCRIPTION
The x64 libraries in lib\x64 ship prebuilt: they come from VisualUEFI's own
EDK-II.sln, whose X64 assembly sources are NASM files and therefore need a NASM
installation. This script deliberately does not rebuild them - nothing here can
touch lib\x64.

The AArch64 side needs no NASM. Every architecture-specific source is either
plain C or an armasm64 .asm file shipped by EDK II, so the whole set is built
here directly with cl.exe, armasm64.exe and lib.exe. That keeps the ARM64
recipe inside this repository instead of forking VisualUEFI's solution.

Only the libraries the three tools actually link are built - OpensslLib and
BaseCryptLib are not among them.

.PARAMETER VisualUefiRoot
Path to a VisualUEFI checkout, an edk2 root, or the parent of either. Defaults
to the same search VisualUEFI-aware scripts in this repository use.

.EXAMPLE
.\lib\build-arm64-libs.ps1

.EXAMPLE
.\lib\build-arm64-libs.ps1 -VisualUefiRoot D:\src\VisualUEFI
#>

[CmdletBinding()]
param(
    [string]$VisualUefiRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot   = Split-Path $PSScriptRoot -Parent
$outputDir  = Join-Path $PSScriptRoot 'arm64'
$localSrc   = Join-Path $PSScriptRoot 'src\AArch64'
$objRoot    = Join-Path $repoRoot 'build\obj\edk2-arm64'

function Write-Step   ($m) { Write-Host "  $m" -ForegroundColor Gray }
function Write-Ok     ($m) { Write-Host "  $m" -ForegroundColor Green }
function Write-Header ($m) { Write-Host ''; Write-Host "--- $m ---" -ForegroundColor Cyan }

# ============================================================================
# 1. Locate the EDK II sources
# ============================================================================
function Find-EdkRoot {
    param([string]$RequestedRoot)

    $candidates = @()
    if ($RequestedRoot)              { $candidates += $RequestedRoot }
    if (${env:VISUAL_UEFI_ROOT})     { $candidates += ${env:VISUAL_UEFI_ROOT} }
    $candidates += 'C:\Projekty\VisualUEFI'

    # Also accept a VisualUEFI checkout beside any ancestor of this repository.
    $ancestor = [IO.DirectoryInfo]::new($repoRoot)
    while ($null -ne $ancestor) {
        $candidates += (Join-Path $ancestor.FullName 'VisualUEFI')
        $ancestor = $ancestor.Parent
    }

    $tried = [Collections.Generic.List[string]]::new()
    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        foreach ($path in @($candidate, (Join-Path $candidate 'edk2'))) {
            $full = [IO.Path]::GetFullPath($path)
            if ($tried.Contains($full)) { continue }
            [void]$tried.Add($full)
            # Identify an edk2 root by evidence: the AArch64 binding header and
            # the AArch64 assembly this build needs must both be present.
            if ((Test-Path -LiteralPath (Join-Path $full 'MdePkg\Include\AArch64\ProcessorBind.h')) -and
                (Test-Path -LiteralPath (Join-Path $full 'MdePkg\Library\BaseLib\AArch64\SwitchStack.asm'))) {
                return $full
            }
        }
    }
    throw ("Could not find an EDK II checkout with AArch64 sources. Tried:`n  " + ($tried -join "`n  "))
}

Write-Header 'Locating EDK II sources'
$edkRoot  = Find-EdkRoot -RequestedRoot $VisualUefiRoot
$edk2Dir  = Split-Path $edkRoot -Parent          # the VisualUEFI root
$glueDir  = Join-Path $edk2Dir 'EDK-II\GlueLib'
$vshacks  = Join-Path $edk2Dir 'EDK-II\BaseLib\vshacks.h'

foreach ($required in @($glueDir, $vshacks)) {
    if (-not (Test-Path -LiteralPath $required)) {
        throw "Required VisualUEFI file is missing: $required"
    }
}
Write-Step "edk2:    $edkRoot"
Write-Step "vshacks: $vshacks"

# ============================================================================
# 2. Locate the toolchain by evidence
#
# Never trust a version number: pick the toolset whose ARM64 cross directory
# actually contains cl.exe, armasm64.exe and lib.exe. vswhere -products *
# also reports installations with no C++ compiler at all.
# ============================================================================
Write-Header 'Locating the ARM64 cross toolchain'

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
if (-not (Test-Path -LiteralPath $vswhere)) {
    throw "vswhere.exe was not found. Install Visual Studio with the C++ ARM64 build tools."
}

$instances = & $vswhere -all -products * -prerelease -format json | ConvertFrom-Json
$toolset = $null
$hostDir = $null
foreach ($instance in ($instances | Sort-Object { [version]$_.installationVersion } -Descending)) {
    $msvcRoot = Join-Path $instance.installationPath 'VC\Tools\MSVC'
    if (-not (Test-Path -LiteralPath $msvcRoot)) { continue }

    $candidate = Get-ChildItem -LiteralPath $msvcRoot -Directory -ErrorAction SilentlyContinue |
        Sort-Object { [version]$_.Name } -Descending |
        Where-Object {
            # Prefer an x64 host; fall back to an x86 host on a 32-bit install.
            foreach ($h in @('Hostx64', 'Hostx86')) {
                $bin = Join-Path $_.FullName "bin\$h\arm64"
                if ((Test-Path -LiteralPath (Join-Path $bin 'cl.exe')) -and
                    (Test-Path -LiteralPath (Join-Path $bin 'armasm64.exe')) -and
                    (Test-Path -LiteralPath (Join-Path $bin 'lib.exe'))) { return $true }
            }
            return $false
        } | Select-Object -First 1

    if ($candidate) {
        $toolset = $candidate.FullName
        foreach ($h in @('Hostx64', 'Hostx86')) {
            if (Test-Path -LiteralPath (Join-Path $toolset "bin\$h\arm64\cl.exe")) { $hostDir = $h; break }
        }
        break
    }
}
if (-not $toolset) {
    throw "No MSVC toolset with an ARM64 cross compiler was found. Install the 'MSVC ... ARM64 build tools' component."
}

$targetBin = Join-Path $toolset "bin\$hostDir\arm64"
$hostBin   = Join-Path $toolset "bin\$hostDir\$($hostDir -replace '^Host','')"
$cl        = Join-Path $targetBin 'cl.exe'
$armasm    = Join-Path $targetBin 'armasm64.exe'
$libExe    = Join-Path $targetBin 'lib.exe'

Write-Step "toolset: $toolset"
Write-Step "target:  $targetBin"

# The cross compilers load host-architecture helper DLLs from the host bin
# directory, so it has to be on PATH alongside the target one.
$env:PATH    = "$targetBin;$hostBin;$env:PATH"
$env:INCLUDE = (Join-Path $toolset 'include')

# ============================================================================
# 3. The library set
#
# Source paths are relative to the edk2 root unless prefixed:
#   glue:  VisualUEFI's EDK-II\GlueLib     local: this repository's lib\src
# ============================================================================
$baseLib = 'MdePkg\Library\BaseLib'
$libraries = [ordered]@{

    # Architecture-neutral C plus the AArch64 pieces named by
    # BaseLib.inf [Sources.AARCH64]. The X86*/X64 files the x64 build uses have
    # no meaning here and are simply absent.
    'BaseLib' = @(
        "$baseLib\ARShiftU64.c"
        "$baseLib\BitField.c"
        "$baseLib\CheckSum.c"
        "$baseLib\Cpu.c"
        "$baseLib\CpuDeadLoop.c"
        "$baseLib\DivS64x64Remainder.c"
        "$baseLib\DivU64x32.c"
        "$baseLib\DivU64x32Remainder.c"
        "$baseLib\DivU64x64Remainder.c"
        "$baseLib\FilePaths.c"
        "$baseLib\GetPowerOfTwo32.c"
        "$baseLib\GetPowerOfTwo64.c"
        "$baseLib\HighBitSet32.c"
        "$baseLib\HighBitSet64.c"
        "$baseLib\LinkedList.c"
        "$baseLib\LowBitSet32.c"
        "$baseLib\LowBitSet64.c"
        "$baseLib\LRotU32.c"
        "$baseLib\LRotU64.c"
        "$baseLib\LShiftU64.c"
        "$baseLib\Math64.c"
        "$baseLib\ModU64x32.c"
        "$baseLib\MultS64x64.c"
        "$baseLib\MultU64x32.c"
        "$baseLib\MultU64x64.c"
        "$baseLib\RRotU32.c"
        "$baseLib\RRotU64.c"
        "$baseLib\RShiftU64.c"
        "$baseLib\SafeString.c"
        "$baseLib\String.c"
        "$baseLib\SwapBytes16.c"
        "$baseLib\SwapBytes32.c"
        "$baseLib\SwapBytes64.c"
        "$baseLib\Unaligned.c"
        "$baseLib\AArch64\InternalSwitchStack.c"
        "$baseLib\AArch64\ArmReadCntPctReg.asm"
        "$baseLib\AArch64\ArmReadIdAA64Isar0Reg.asm"
        "$baseLib\AArch64\CpuBreakpoint.asm"
        "$baseLib\AArch64\DisableInterrupts.asm"
        "$baseLib\AArch64\EnableInterrupts.asm"
        "$baseLib\AArch64\GetInterruptsState.asm"
        "$baseLib\AArch64\MemoryFence.asm"
        "$baseLib\AArch64\SpeculationBarrier.asm"
        "$baseLib\AArch64\SwitchStack.asm"
        # Upstream's SetJumpLongJump.asm cannot survive the preprocessor;
        # see the header of the local copy for the full explanation.
        'local:SetJumpLongJump.asm'
    )

    'BasePrintLib' = @(
        'MdePkg\Library\BasePrintLib\PrintLib.c'
        'MdePkg\Library\BasePrintLib\PrintLibInternal.c'
    )

    # AArch64 uses the generic Synchronization.c with an assembly back end,
    # where x64 uses the intrinsic-based SynchronizationMsc.c.
    'BaseSynchronizationLib' = @(
        'MdePkg\Library\BaseSynchronizationLib\Synchronization.c'
        'MdePkg\Library\BaseSynchronizationLib\AArch64\Synchronization.asm'
    )

    'BaseDebugPrintErrorLevelLib' = @(
        'MdePkg\Library\BaseDebugPrintErrorLevelLib\BaseDebugPrintErrorLevelLib.c'
    )

    'UefiLib' = @(
        'MdePkg\Library\UefiLib\Console.c'
        'MdePkg\Library\UefiLib\UefiDriverModel.c'
        'MdePkg\Library\UefiLib\UefiLib.c'
        'MdePkg\Library\UefiLib\UefiLibPrint.c'
        'MdePkg\Library\UefiLib\UefiNotTiano.c'
    )

    'UefiMemoryLib' = @(
        'MdePkg\Library\UefiMemoryLib\CompareMemWrapper.c'
        'MdePkg\Library\UefiMemoryLib\CopyMemWrapper.c'
        'MdePkg\Library\UefiMemoryLib\MemLib.c'
        'MdePkg\Library\UefiMemoryLib\MemLibGeneric.c'
        'MdePkg\Library\UefiMemoryLib\MemLibGuid.c'
        'MdePkg\Library\UefiMemoryLib\ScanMem16Wrapper.c'
        'MdePkg\Library\UefiMemoryLib\ScanMem32Wrapper.c'
        'MdePkg\Library\UefiMemoryLib\ScanMem64Wrapper.c'
        'MdePkg\Library\UefiMemoryLib\ScanMem8Wrapper.c'
        'MdePkg\Library\UefiMemoryLib\SetMem16Wrapper.c'
        'MdePkg\Library\UefiMemoryLib\SetMem32Wrapper.c'
        'MdePkg\Library\UefiMemoryLib\SetMem64Wrapper.c'
        'MdePkg\Library\UefiMemoryLib\SetMemWrapper.c'
        'MdePkg\Library\UefiMemoryLib\ZeroMemWrapper.c'
    )

    'UefiMemoryAllocationLib'     = @('MdePkg\Library\UefiMemoryAllocationLib\MemoryAllocationLib.c')
    'UefiBootServicesTableLib'    = @('MdePkg\Library\UefiBootServicesTableLib\UefiBootServicesTableLib.c')
    'UefiRuntimeServicesTableLib' = @('MdePkg\Library\UefiRuntimeServicesTableLib\UefiRuntimeServicesTableLib.c')
    'UefiApplicationEntryPoint'   = @('MdePkg\Library\UefiApplicationEntryPoint\ApplicationEntryPoint.c')
    'UefiFileHandleLib'           = @('MdePkg\Library\UefiFileHandleLib\UefiFileHandleLib.c')
    'UefiDevicePathLibDevicePathProtocol' = @('MdePkg\Library\UefiDevicePathLibDevicePathProtocol\UefiDevicePathLib.c')

    'UefiDebugLibConOut' = @(
        'MdePkg\Library\UefiDebugLibConOut\DebugLib.c'
        'MdePkg\Library\UefiDebugLibConOut\DebugLibConstructor.c'
    )

    'IntrinsicLib' = @(
        'CryptoPkg\Library\IntrinsicLib\MemoryIntrinsics.c'
        'CryptoPkg\Library\IntrinsicLib\CopyMem.c'
    )

    'UefiHiiLib' = @(
        'MdeModulePkg\Library\UefiHiiLib\HiiLanguage.c'
        'MdeModulePkg\Library\UefiHiiLib\HiiLib.c'
        'MdeModulePkg\Library\UefiHiiLib\HiiString.c'
    )

    'UefiHiiServicesLib' = @('MdeModulePkg\Library\UefiHiiServicesLib\UefiHiiServicesLib.c')
    'UefiSortLib'        = @('MdeModulePkg\Library\UefiSortLib\UefiSortLib.c')
    'UefiShellLib'       = @('ShellPkg\Library\UefiShellLib\UefiShellLib.c')

    # VisualUEFI's own glue: the PCD values and protocol GUIDs an EDK II module
    # would otherwise get from a generated AutoGen.c.
    'GlueLib' = @(
        'glue:initlib.c'
        'glue:guid.c'
        'glue:pcd.c'
    )
}

# ============================================================================
# 4. Compiler flags
#
# These mirror VisualUEFI's edk2.props, minus the x86-only ones. /pathmap keeps
# the output independent of where the checkouts live, so the archives stay
# reproducible across machines - the same reason /Brepro is here.
# ============================================================================
$clFlags = @(
    '/nologo', '/c'
    '/W4', '/WX'
    '/O1'              # MinSpace, as EDK II builds these
    '/Oi', '/Ob2'
    '/GS-', '/Gy', '/GF', '/GR-'
    '/Zl'              # emit no default-library records: this is freestanding
    '/Gs32768'         # no stack probes; there is no __chkstk here
    '/experimental:deterministic'
    '/Brepro'
    '/DMDEPKG_NDEBUG'
    "/FI$vshacks"
    "/I$(Join-Path $edkRoot 'MdePkg\Include')"
    "/I$(Join-Path $edkRoot 'MdePkg\Include\AArch64')"
    "/I$(Join-Path $edkRoot 'MdeModulePkg\Include')"
    "/I$(Join-Path $edkRoot 'ShellPkg\Include')"
    "/I$(Join-Path $edkRoot 'CryptoPkg\Include')"
    "/I$(Join-Path $edkRoot 'UefiCpuPkg\Include')"
    "/pathmap:$edk2Dir=Z:\VisualUEFI;$repoRoot=Z:\NTFS_EFI"
)

# IntrinsicLib exists to define memset/memcpy/memcmp for a freestanding image.
# On AArch64 the compiler treats all three as intrinsics, so defining them is
# error C2169 unless intrinsic expansion is off for this one translation unit.
# The x64 build never hits this: there the same sources compile with /Oi.
$libraryExtraFlags = @{
    'IntrinsicLib' = @('/Oi-')
}

# ============================================================================
# 5. Build
# ============================================================================
Write-Header 'Building ARM64 libraries'

New-Item -ItemType Directory -Force -Path $outputDir, $objRoot | Out-Null

function Resolve-Source {
    param([string]$Spec)
    if     ($Spec.StartsWith('local:')) { return Join-Path $localSrc $Spec.Substring(6) }
    elseif ($Spec.StartsWith('glue:'))  { return Join-Path $glueDir  $Spec.Substring(5) }
    else                                { return Join-Path $edkRoot   $Spec }
}

# EDK II assembles its MSFT AArch64 .asm through the C preprocessor, which is
# how the '//' comments in some of them disappear. That same pass silently
# destroys any multi-line macro, because the ';' separators it leaves behind
# start a comment in armasm64 syntax - so refuse to assemble a file where that
# happened rather than emit a half-written function.
function Assert-NoCollapsedMacro {
    param([string]$Path, [string]$Origin)

    $lineNumber = 0
    foreach ($line in (Get-Content -LiteralPath $Path)) {
        $lineNumber++
        $code = $line.Trim()
        if ($code -eq '' -or $code.StartsWith(';')) { continue }
        $semicolon = $code.IndexOf(';')
        if ($semicolon -lt 0) { continue }
        # Anything after a ';' that still looks like an instruction means the
        # preprocessor folded a macro onto this line.
        if ($code.Substring($semicolon + 1) -match '\S+\s+\S') {
            throw ("Preprocessing collapsed a macro in $Origin (line $lineNumber of the " +
                   "preprocessed file):`n    $code`n" +
                   "armasm64 would treat everything after the first ';' as a comment and " +
                   "assemble a truncated function. Add a macro-free copy under lib\src\AArch64 instead.")
        }
    }
}

# cl.exe has /Brepro and lib.exe has /Brepro, but armasm64 has no equivalent and
# stamps every object with the current time - which alone would make the two
# libraries containing assembly differ on each build. The field is the 4 bytes
# at offset 4 of the COFF header, so clear it and the whole set stays
# reproducible.
function Clear-CoffTimestamp {
    param([string]$Path)

    $bytes = [IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 8) { throw "Not a COFF object: $Path" }
    # Guard against the anonymous/bigobj layout, where offset 4 means something
    # else entirely.
    if ($bytes[0] -eq 0x00 -and $bytes[1] -eq 0x00 -and $bytes[2] -eq 0xFF -and $bytes[3] -eq 0xFF) {
        throw "Unexpected bigobj layout, refusing to patch a timestamp blindly: $Path"
    }
    0..3 | ForEach-Object { $bytes[4 + $_] = 0 }
    [IO.File]::WriteAllBytes($Path, $bytes)
}

$built = [ordered]@{}
foreach ($libName in $libraries.Keys) {
    # Start from an empty directory: the C objects are collected by globbing it,
    # so anything left behind by an earlier run would be archived again.
    $objDir = Join-Path $objRoot $libName
    if (Test-Path -LiteralPath $objDir) { Remove-Item -LiteralPath $objDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $objDir | Out-Null

    $cSources   = @()
    $objects    = @()
    $asmSources = @()

    foreach ($spec in $libraries[$libName]) {
        $path = Resolve-Source $spec
        if (-not (Test-Path -LiteralPath $path)) { throw "Source not found: $path (from '$spec')" }
        if ([IO.Path]::GetExtension($path) -eq '.asm') { $asmSources += ,@($spec, $path) }
        else                                          { $cSources   += $path }
    }

    # Objects are named after the source, so two sources sharing a base name
    # would collide inside the library and one would be lost without a word.
    $clash = $cSources | Group-Object { [IO.Path]::GetFileNameWithoutExtension($_) } |
        Where-Object { $_.Count -gt 1 }
    if ($clash) {
        throw ("$libName has C sources sharing a base name: " +
               (($clash | ForEach-Object { $_.Name }) -join ', '))
    }

    # EDK II modules include their own private headers with quotes, and the
    # AArch64 sources sit one level below the module root - so both the
    # directory holding a source and its parent belong on the include path.
    $moduleIncludes = @()
    foreach ($path in ($cSources + ($asmSources | ForEach-Object { $_[1] }))) {
        $dir = Split-Path $path -Parent
        foreach ($candidate in @($dir, (Split-Path $dir -Parent))) {
            if ($candidate -and $moduleIncludes -notcontains $candidate) { $moduleIncludes += $candidate }
        }
    }
    $moduleFlags = @($moduleIncludes | ForEach-Object { "/I$_" })
    if ($libraryExtraFlags.ContainsKey($libName)) { $moduleFlags += $libraryExtraFlags[$libName] }

    # --- C sources: one cl.exe call per library ---------------------------
    if ($cSources.Count -gt 0) {
        $output = & $cl @clFlags @moduleFlags "/Fo$objDir\" @cSources 2>&1
        if ($LASTEXITCODE -ne 0) {
            $output | ForEach-Object { Write-Host "    $_" -ForegroundColor Red }
            throw "cl.exe failed for $libName."
        }
        $objects += (Get-ChildItem -LiteralPath $objDir -Filter '*.obj' | ForEach-Object { $_.FullName })
    }

    # --- Assembly sources -------------------------------------------------
    foreach ($entry in $asmSources) {
        $spec = $entry[0]
        $path = $entry[1]
        $name = [IO.Path]::GetFileNameWithoutExtension($path)
        # Keep assembly objects in their own namespace. BaseSynchronizationLib
        # has both a Synchronization.c and an AArch64\Synchronization.asm, and
        # a shared name means one silently overwrites the other.
        $obj  = Join-Path $objDir "$name.asm.obj"

        if ($spec.StartsWith('local:')) {
            # Written for armasm64 directly; it must not see the preprocessor.
            $toAssemble = $path
        } else {
            $toAssemble = Join-Path $objDir "$name.pp.asm"
            $ppFlags = @('/nologo', '/EP', '/TC', '/DMDEPKG_NDEBUG')
            # cl echoes the source name on stderr; only stdout is the output.
            $pp = & $cl @ppFlags $path 2>$null
            if ($LASTEXITCODE -ne 0) { throw "Preprocessing failed for $path." }
            Set-Content -LiteralPath $toAssemble -Value $pp -Encoding Ascii
            Assert-NoCollapsedMacro -Path $toAssemble -Origin $path
        }

        $asmFlags = @('-nologo', '-o', $obj)
        $output = & $armasm @asmFlags $toAssemble 2>&1
        if ($LASTEXITCODE -ne 0) {
            $output | ForEach-Object { Write-Host "    $_" -ForegroundColor Red }
            throw "armasm64.exe failed for $path."
        }
        Clear-CoffTimestamp -Path $obj
        $objects += $obj
    }

    # --- Archive ----------------------------------------------------------
    $libPath = Join-Path $outputDir "$libName.lib"
    $libFlags = @('/nologo', '/MACHINE:ARM64', '/Brepro', "/OUT:$libPath")
    $output = & $libExe @libFlags @objects 2>&1
    if ($LASTEXITCODE -ne 0) {
        $output | ForEach-Object { Write-Host "    $_" -ForegroundColor Red }
        throw "lib.exe failed for $libName."
    }

    $built[$libName] = (Get-Item -LiteralPath $libPath).Length
    Write-Ok ("{0,-38} {1,9:N0} B  ({2} obj)" -f "$libName.lib", $built[$libName], $objects.Count)
}

# ============================================================================
# 6. Clean up intermediates and report
# ============================================================================
Remove-Item -LiteralPath $objRoot -Recurse -Force -ErrorAction SilentlyContinue
$buildDir = Join-Path $repoRoot 'build'
if ((Test-Path -LiteralPath $buildDir) -and
    -not (Get-ChildItem -LiteralPath $buildDir -Recurse -File -ErrorAction SilentlyContinue)) {
    Remove-Item -LiteralPath $buildDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Header 'Done'
Write-Step ("{0} libraries in {1}" -f $built.Count, $outputDir)
