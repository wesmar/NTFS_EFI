# EfiNtfs & EFI Commander — September 2026

Native NTFS read+write driver for UEFI and a dual-panel pre-boot file manager,
built for x64 and ARM64 from identical sources.
Everything below is measured from this build, not carried over from the previous release.

<details>
<summary><b>What changed in this release</b></summary>

This release adds a second architecture and fixes a driver bug that made the
UEFI Shell hang on any NTFS volume.

**ARM64 (AArch64) builds.** All three tools now build for ARM64 alongside x64,
from identical sources — there is no processor-specific code in the driver, the
file manager or the probe. What differs is the EDK II library set, and both are
committed: `lib/x64` and `lib/arm64`, 19 libraries each. `build.ps1` produces
both architectures in one pass and cleans up after itself.

**Shell access no longer hangs.** `ls` or `type` on an NTFS volume used to hang
the UEFI Shell forever, on x64 as much as on ARM64, while the driver itself was
demonstrably fine. The cause was the root directory reporting its name as `\`
instead of the empty string the UEFI specification requires, together with
`..` on the root resolving back to the root. EDK2's `FileHandleGetFileName`
walks up the tree until the name is empty or opening `..` fails, so neither
condition ever arrived and the Shell looped. Reading a path below the root now
works, which also retires a long-standing note that `subdir\nested.txt` could
not be confirmed.

**The repository is self-contained.** The MdePkg header subset, the EDK II
libraries and the `vshacks.h` declarations all live here, so a clone plus
MSBuild is the whole requirement — verified by renaming the EDK II checkout out
of the way and rebuilding both architectures to byte-identical images. Seven
libraries nothing linked, OpenSSL among them, were dropped: `lib/x64` went from
3.99 MB to 436 KB.

**Reproducible across machines, not just across rebuilds.** The projects gained
`/experimental:deterministic` and `/pathmap` next to the existing `/Brepro`.
Before that, the same sources built under a different directory produced a
different binary.

**One test script for both architectures.** `tests/test-qemu.ps1` provisions its
own NTFS volume, ESP and firmware variable store, runs either the probe suite or
Shell reads, and finishes by mounting the volume on Windows to confirm the NTFS
dirty bit is clear and `chkdsk` finds nothing.

</details>

## Build

| | |
|---|---|
| Date | 2026-09-07 |
| Architectures | x64, ARM64 (AArch64) |
| Warning flags | `/W4 /WX` |
| Deterministic build | `/Brepro /experimental:deterministic` |
| EDK II libraries | x64: 19 (426.2 KiB), ARM64: 19 (393.1 KiB) |
| Vendored MdePkg headers | 59 |

## Images

| File | Machine | Size | SHA-256 |
|---|---|---|---|
| `x64/ntfs.efi` | x64 | 93,696 B | `5a3b41935e5e2ce3c2e0503a6bbc912bf6c97d0c4052053f13edd3b7f8f577d4` |
| `x64/EC.efi` | x64 | 163,840 B | `bd9857d81ee41a6bb20f9c0bdcbcd20bee292994fea30c9025e528e30eb521e7` |
| `x64/ntfs_probe.efi` | x64 | 49,664 B | `1ea6478054b27a91159579779d30ec88df87c5a3881d04a27b8fea4f949597b7` |
| `arm64/ntfs.efi` | arm64 | 87,040 B | `74b940cd784f1065b8d8cb28ab7801860f53f633f40fd85e78a79ef4c2da3aae` |
| `arm64/EC.efi` | arm64 | 154,112 B | `f67a8729e70576aa5882a24de9385b9dd5ef2ce1c3786134ca730fb873028499` |
| `arm64/ntfs_probe.efi` | arm64 | 47,104 B | `e3e7d0d0090ce6be3d5fc18cabaab065fc52e28e1ebafb5c5703c047de6d0973` |

## Validation

- Both architectures build clean with `/W4 /WX`.
- QEMU probe suite (create, delete, rename, move, truncate, large reads and writes): **x64 PASS, arm64 PASS**.
- QEMU UEFI Shell reads through `EFI_SIMPLE_FILE_SYSTEM_PROTOCOL`: **x64 PASS, arm64 PASS**.
- Every run ends with the volume mounted on Windows: NTFS dirty bit clear, `chkdsk` reports no errors.
- The PE machine type of all six images is verified before packaging.

## Changes in this release

- Build for ARM64 as well as x64, and let the UEFI Shell walk an NTFS volume

## Download

Download [`NTFS_EFI.7z`](https://github.com/wesmar/NTFS_EFI/releases/download/latest/NTFS_EFI.7z) and extract it.
No archive password. Pick the `x64/` or `arm64/` directory matching your firmware.
