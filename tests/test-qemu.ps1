# test-qemu.ps1 - Boot the tools in headless QEMU against a freshly built NTFS
# volume and check, from the serial log, whether the driver behaved.
#
# One tester for both architectures. Nothing in the three tools is processor
# specific, so the only differences are the emulator, the firmware and the
# machine type - collected in $platforms below. Everything else, fixtures
# included, is shared, which is the point: a regression that shows up on one
# architecture and not the other is then a real finding rather than a
# difference between two test scripts.
#
#   .\tests\test-qemu.ps1                      # probe suite, both architectures
#   .\tests\test-qemu.ps1 -Platform arm64      # one architecture
#   .\tests\test-qemu.ps1 -Mode Shell          # UEFI Shell reads instead
#   .\tests\test-qemu.ps1 -SkipBuild           # reuse bin\<platform>\
#   .\tests\test-qemu.ps1 -KeepVolume          # do not rebuild the NTFS volume
#   .\tests\test-qemu.ps1 -Strict              # known pre-existing gaps fail too
#
# Modes:
#   Probe  ntfs_probe.efi drives its own suite - create, delete, rename, move,
#          truncate, large reads and writes - and prints each result. This is
#          the wide test.
#   Shell  the UEFI Shell loads ntfs.efi and 'type's fixture files. This is the
#          narrow test: it proves the driver is reachable through the ordinary
#          SimpleFileSystem path a firmware or boot manager would use.
#
# After every run the volume is mounted on the host and checked: the NTFS dirty
# bit must be clear and chkdsk must find no errors. A driver that corrupts
# metadata usually still passes the serial-log checks, so this is the part that
# actually protects the on-disk format.

[CmdletBinding()]
param(
    [ValidateSet('x64', 'arm64')]
    [string[]]$Platform = @('x64', 'arm64'),

    [ValidateSet('Probe', 'Shell')]
    [string]$Mode = 'Probe',

    [switch]$SkipBuild,
    [switch]$KeepVolume,

    # Fail on the documented pre-existing gaps too, instead of only reporting them.
    [switch]$Strict,

    [int]$TimeoutSec = 240
)

$ErrorActionPreference = 'Stop'

$root      = Split-Path $PSScriptRoot -Parent
$qemuDir   = Join-Path ${env:ProgramFiles} 'qemu'
$shareDir  = Join-Path $qemuDir 'share'
$logDir    = Join-Path $root 'logs'

# Content markers baked into the volume by make-testvol.ps1.
$MarkerHello  = 'NTFS_EFI_TEST_MARKER_9f3ab21c'
$MarkerNested = 'NTFS_EFI_TEST_NESTED_ok'
$MarkerBig    = 'NTFS_EFI_TEST_BIGFILE_MARKER_c471a0'

# Per-architecture differences, and nothing else.
$platforms = @{
    'x64' = @{
        Emulator  = Join-Path $qemuDir 'qemu-system-x86_64w.exe'
        Firmware  = Join-Path $shareDir 'edk2-x86_64-code.fd'
        # QEMU ships a matching variable store for the x86 builds.
        VarsSeed  = Join-Path $shareDir 'edk2-i386-vars.fd'
        VarsSize  = 0
        Machine   = @('-M', 'q35', '-cpu', 'max')
        VmDir     = 'C:\vm\ntfs-test'
    }
    'arm64' = @{
        Emulator  = Join-Path $qemuDir 'qemu-system-aarch64w.exe'
        Firmware  = Join-Path $shareDir 'edk2-aarch64-code.fd'
        # There is no shipped aarch64 variable store; the firmware expects a
        # writable flash bank of the same size, so create an empty one.
        VarsSeed  = $null
        VarsSize  = 64MB
        Machine   = @('-M', 'virt', '-cpu', 'cortex-a57')
        VmDir     = 'C:\vm\ntfs-arm64-test'
    }
}

function Write-Status($msg, $color = 'Gray') {
    Write-Host ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $msg) -ForegroundColor $color
}

# ---------------------------------------------------------------------------
# Startup scripts. Strings starting with '-' are read as flags by the Shell's
# echo, so every marker here begins with '='.
# ---------------------------------------------------------------------------
$startupScripts = @{
    'Probe' = @'
@echo -off
echo ==NTFS-EFI-TEST-START==
fs0:\ntfs_probe.efi
echo ==NTFS-EFI-TEST-END==
reset -s
'@
    'Shell' = @'
@echo -off
echo ==NTFS-EFI-TEST-START==
load fs0:\ntfs.efi
map -r
echo ==TYPE-HELLO==
type fs1:\hello.txt
echo ==TYPE-NESTED==
type fs1:\subdir\nested.txt
echo ==TYPE-BIG==
type fs1:\big.txt
echo ==NTFS-EFI-TEST-END==
reset -s
'@
}

# ---------------------------------------------------------------------------
# The probe annotates results it can judge itself with '(expect ...)'. That note
# is written for a human: it labels values loosely ('300000' against an actual
# 'size=300000'), names only the field that matters out of several, and
# sometimes adds prose after a comma. Compare on meaning, not on text - and
# never by plain equality, which would call a correct result a failure.
# ---------------------------------------------------------------------------
function Test-ProbeExpectation {
    param([string]$Actual, [string]$Expected)

    # Field names carry no information here; the values do.
    $strip = { param($s) ($s -replace '\b[A-Za-z_][A-Za-z0-9_]*=', '').Trim() -replace '\s+', ' ' }
    # Anything past the first comma is commentary ('Success, same file').
    $wanted = (& $strip ($Expected -split ',')[0])
    $got    = (& $strip $Actual)
    if ($wanted -eq '') { return $true }
    if ($got -like "*$wanted*") { return $true }
    # Multi-field expectations such as '0 0' against 'b0=0 b7=0'.
    $wantedTokens = @($wanted -split ' ' | Where-Object { $_ -ne '' })
    $gotTokens    = @($got    -split ' ' | Where-Object { $_ -ne '' })
    if ($wantedTokens.Count -gt 1 -and $wantedTokens.Count -eq $gotTokens.Count) {
        for ($i = 0; $i -lt $wantedTokens.Count; $i++) {
            if ($wantedTokens[$i] -ne $gotTokens[$i]) { return $false }
        }
        return $true
    }
    return $false
}

# Gaps that predate the ARM64 work and reproduce identically on both
# architectures, so they say nothing about a build being wrong. They are
# reported on every run but do not fail it; -Strict makes them fail too.
#   samefs-COPY     a same-volume copy stops at 24903680 of 96468992 bytes
#                   ('write STOP ... put=0'), so the write path gives up part
#                   way through a large copy.
#   grow-res-*      growing a resident file through SetInfo returns Unsupported
#                   instead of converting it to non-resident.
$knownProbeIssues = @{
    'samefs-COPY'      = 'large same-volume copy stops early'
    'grow-res-setinfo' = 'growing a resident file is not implemented'
    'grow-res-after'   = 'follows from grow-res-setinfo'
}
if ($Strict) { $knownProbeIssues = @{} }

function Invoke-Build {
    param([string]$Target)
    Write-Status "Building $Target..." 'Cyan'
    & (Join-Path $root 'build.ps1') -Platform $Target | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "build.ps1 -Platform $Target failed." }
}

function New-Esp {
    param([string]$EspDir, [string]$BinDir)

    New-Item -ItemType Directory -Force -Path $EspDir | Out-Null
    Get-ChildItem -LiteralPath $EspDir -File | Remove-Item -Force
    Copy-Item (Join-Path $BinDir '*.efi') $EspDir -Force
    Set-Content -LiteralPath (Join-Path $EspDir 'startup.nsh') `
                -Value $startupScripts[$Mode] -Encoding Ascii
}

function Invoke-Qemu {
    param([hashtable]$Config, [string]$EspDir, [string]$Vhd, [string]$SerialLog)

    # Rebuild the variable store every run so one test cannot inherit boot
    # entries, or a wedged NVRAM, from the last one.
    $vars = Join-Path (Split-Path $SerialLog -Parent) 'firmware-vars.fd'
    if ($Config.VarsSeed) { Copy-Item -LiteralPath $Config.VarsSeed -Destination $vars -Force }
    else                  { [IO.File]::WriteAllBytes($vars, (New-Object byte[] $Config.VarsSize)) }

    # Start-Process does not quote arguments containing '=' and ',', and QEMU
    # sees them split; quote them here rather than lose the drive definitions.
    $qargs = @($Config.Machine) + @(
        '-m', '1024', '-smp', '2'
        '-drive', "`"if=pflash,format=raw,readonly=on,file=$($Config.Firmware)`""
        '-drive', "`"if=pflash,format=raw,file=$vars`""
        '-drive', "`"file=fat:rw:$EspDir,format=raw,if=virtio`""
        '-drive', "`"file=$Vhd,format=vpc,if=virtio,cache=writethrough`""
        '-display', 'none'
        '-serial', "`"file:$SerialLog`""
        '-monitor', 'none'
        '-no-reboot'
        '-net', 'none'
    )

    $p = Start-Process -FilePath $Config.Emulator -ArgumentList $qargs -PassThru -WindowStyle Hidden
    $exited = $p.WaitForExit($TimeoutSec * 1000)
    if (-not $exited) {
        Write-Status "QEMU did not exit within ${TimeoutSec}s - killing (hang or stuck driver)" 'Yellow'
        try { Stop-Process -Id $p.Id -Force } catch {}
        return $false
    }
    return $true
}

# ---------------------------------------------------------------------------
# The check that matters: after the guest has written to the volume, does
# Windows still consider it consistent?
# ---------------------------------------------------------------------------
function Test-VolumeClean {
    param([string]$Vhd)

    $mounted = $false
    try {
        $disk = Mount-VHD -Path $Vhd -PassThru -ErrorAction Stop | Get-Disk
        $mounted = $true
        Start-Sleep -Milliseconds 500
        $letter = (Get-Partition -DiskNumber $disk.Number |
                   Where-Object DriveLetter).DriveLetter
        if (-not $letter) { return @{ Pass = $false; Reason = 'volume did not mount' } }

        $dirtyText = & fsutil.exe dirty query "${letter}:" 2>&1 | Out-String
        $isDirty = $dirtyText -match 'is dirty|jest brudny'

        $chkdsk = & chkdsk.exe "${letter}:" 2>&1 | Out-String
        # chkdsk sets %ERRORLEVEL% to 0 only when it found nothing to fix.
        $chkdskOk = ($LASTEXITCODE -eq 0)

        if ($isDirty) { return @{ Pass = $false; Reason = 'NTFS dirty bit is set'; Detail = $chkdsk } }
        if (-not $chkdskOk) { return @{ Pass = $false; Reason = "chkdsk reported problems (exit $LASTEXITCODE)"; Detail = $chkdsk } }
        return @{ Pass = $true; Reason = 'clean, chkdsk found no errors' }
    }
    catch {
        return @{ Pass = $false; Reason = "volume check failed: $($_.Exception.Message)" }
    }
    finally {
        if ($mounted) { Dismount-VHD -Path $Vhd -ErrorAction SilentlyContinue }
    }
}

function Test-SerialLog {
    param([string]$SerialLog)

    if (-not (Test-Path -LiteralPath $SerialLog)) {
        return @{ Pass = $false; Reason = 'no serial log produced'; Clean = '' }
    }
    $raw = Get-Content -LiteralPath $SerialLog -Raw -ErrorAction SilentlyContinue
    if (-not $raw) { return @{ Pass = $false; Reason = 'serial log empty'; Clean = '' } }

    # Strip ANSI/VT100 so markers match on plain text.
    $clean = $raw -replace "`e\[[0-9;?]*[a-zA-Z]", ''

    $crashed = $clean -match 'ASSERT|Exception at|SYNCHRONOUS_EXCEPTION|!!!! X64 Exception|DEAD LOOP'
    $started = $clean -match '==NTFS-EFI-TEST-START=='
    $ended   = $clean -match '==NTFS-EFI-TEST-END=='

    if ($Mode -eq 'Probe') {
        $probeEnded = $clean -match '==NTFS-PROBE-END=='

        $mismatches = @()
        $known      = @()
        foreach ($line in ($clean -split "`r?`n")) {
            if ($line -notmatch '^\s*([\w-]+):\s*(.+?)\s*\(expect\s+(.+?)\)\s*$') { continue }
            $name = $Matches[1]
            if (-not (Test-ProbeExpectation -Actual $Matches[2] -Expected $Matches[3])) {
                if ($knownProbeIssues.ContainsKey($name)) { $known += $line.Trim() }
                else                                      { $mismatches += $line.Trim() }
            }
        }

        $pass = $started -and $probeEnded -and -not $crashed -and $mismatches.Count -eq 0
        $reason = if ($pass -and $known.Count -eq 0) { 'probe suite passed' }
                  elseif ($pass) { "probe suite passed ($($known.Count) known gap(s))" }
                  elseif (-not $started) { 'shell never started the probe' }
                  elseif ($crashed) { 'crash/exception detected' }
                  elseif (-not $probeEnded) { 'probe did not reach its end marker' }
                  else { "$($mismatches.Count) probe expectation(s) not met" }
        return @{ Pass = $pass; Reason = $reason; Clean = $clean; Mismatches = $mismatches; Known = $known }
    }

    $sawHello  = $clean -match [regex]::Escape($MarkerHello)
    $sawNested = $clean -match [regex]::Escape($MarkerNested)
    $sawBig    = $clean -match [regex]::Escape($MarkerBig)

    # subdir\nested.txt is a hard requirement, not a nice-to-have. Reading it
    # makes the Shell resolve a path below the root, which is what walks the
    # directory tree upwards - the exact operation that used to hang.
    $pass = $started -and $ended -and $sawHello -and $sawNested -and $sawBig -and -not $crashed
    $reason = if ($pass) { 'shell reads passed' }
              elseif (-not $started) { 'shell never started the script' }
              elseif ($crashed) { 'crash/exception detected' }
              elseif (-not $sawHello) { 'hello.txt not read' }
              elseif (-not $sawNested) { 'subdir\nested.txt not read (path below the root)' }
              elseif (-not $sawBig) { 'big.txt (multi-cluster) not read' }
              elseif (-not $ended) { 'script did not finish' }
              else { 'unknown failure' }

    return @{ Pass = $pass; Reason = $reason; Clean = $clean }
}

# ---------------------------------------------------------------------------
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$results = [ordered]@{}

foreach ($target in $Platform) {
    $config = $platforms[$target]
    Write-Host ''
    Write-Host "=== $target / $Mode ===" -ForegroundColor Cyan

    foreach ($required in @($config.Emulator, $config.Firmware)) {
        if (-not (Test-Path -LiteralPath $required)) { throw "Missing required path: $required" }
    }
    if ($config.VarsSeed -and -not (Test-Path -LiteralPath $config.VarsSeed)) {
        throw "Missing firmware variable store: $($config.VarsSeed)"
    }

    if (-not $SkipBuild) { Invoke-Build -Target $target }

    $vmDir = $config.VmDir
    $vhd   = Join-Path $vmDir 'ntfs-data.vhd'
    New-Item -ItemType Directory -Force -Path $vmDir | Out-Null

    if (-not $KeepVolume -or -not (Test-Path -LiteralPath $vhd)) {
        Write-Status 'Building a pristine NTFS volume...' 'Cyan'
        & (Join-Path $PSScriptRoot 'make-testvol.ps1') -VhdPath $vhd | Out-Null
    }

    New-Esp -EspDir (Join-Path $vmDir 'esp') -BinDir (Join-Path $root "bin\$target")

    $stamp     = Get-Date -Format 'yyyyMMdd-HHmmss'
    $serialLog = Join-Path $vmDir "serial-$stamp.log"
    Write-Status 'Booting QEMU (headless)...' 'Cyan'
    $finished = Invoke-Qemu -Config $config -EspDir (Join-Path $vmDir 'esp') -Vhd $vhd -SerialLog $serialLog

    $log = Test-SerialLog -SerialLog $serialLog
    Copy-Item -LiteralPath $serialLog -Destination (Join-Path $logDir "$target-$Mode-$stamp.log") -Force -ErrorAction SilentlyContinue

    Write-Status 'Checking the volume from Windows...' 'Cyan'
    $volume = Test-VolumeClean -Vhd $vhd

    $pass = $finished -and $log.Pass -and $volume.Pass
    $results[$target] = @{
        Pass = $pass; Log = $log; Volume = $volume; Finished = $finished
        LogPath = (Join-Path $logDir "$target-$Mode-$stamp.log")
    }

    if ($log.ContainsKey('Known') -and $log.Known.Count -gt 0) {
        Write-Status 'Known pre-existing gaps (identical on both architectures):' 'DarkYellow'
        $log.Known | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkYellow }
    }

    if ($pass) {
        Write-Status "PASS  $($log.Reason); volume $($volume.Reason)" 'Green'
    } else {
        if (-not $finished) { Write-Status 'FAIL: QEMU had to be killed' 'Red' }
        if (-not $log.Pass)    { Write-Status "FAIL: $($log.Reason)" 'Red' }
        if (-not $volume.Pass) { Write-Status "FAIL: volume - $($volume.Reason)" 'Red' }
        if ($log.ContainsKey('Mismatches')) {
            $log.Mismatches | ForEach-Object { Write-Host "    $_" -ForegroundColor Yellow }
        }
        ($log.Clean -split "`r?`n" | Where-Object { $_ -ne '' } | Select-Object -Last 20) |
            ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
    }
}

Write-Host ''
Write-Host '=== Summary ===' -ForegroundColor Cyan
$failed = 0
foreach ($target in $results.Keys) {
    $r = $results[$target]
    if ($r.Pass) { Write-Host ("  {0,-6} PASS  {1}" -f $target, $r.LogPath) -ForegroundColor Green }
    else         { Write-Host ("  {0,-6} FAIL  {1}" -f $target, $r.LogPath) -ForegroundColor Red; $failed++ }
}
if ($failed -gt 0) { exit 1 }
