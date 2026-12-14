# LazyMount distribution record

## 4.0.0 · Build 19

[Release](https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.0.0) · [Notes](../releases/4.0.0.md) · [Build manifest](build-19.json) · [SHA256SUMS](https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.0.0/SHA256SUMS) · [Tag CI](https://github.com/yuanweize/LazyMount-Mac/actions/runs/49331518596)

Published 2026-12-14 as GitHub Latest. The public Latest URL resolved to v4.0.0. Preview 1 remains a prerelease. Use the build number to distinguish the two apps. Both report bundle short version 4.0.0.

| Stage | Evidence |
| --- | --- |
| Source | [90311ce](https://github.com/yuanweize/LazyMount-Mac/commit/90311ce) passed [branch CI](https://github.com/yuanweize/LazyMount-Mac/actions/runs/49329629981). Tag [26b9cc0](https://github.com/yuanweize/LazyMount-Mac/tree/v4.0.0) adds documentation, community files and screenshots. The Swift sources and resources match Build 18. The [version file](../../native/scripts/version.sh) drives bundle and archive versions. The workflow checks the tag and bundle and selects exact filenames. |
| Apple Swift 6.3.3 | Both native macOS 26 runners passed 74 Swift and 11 Python tests each. Eight environment-dependent Swift tests skipped per runner. Both passed packaged IPC and journal restart. Apple silicon also passed isolated Rclone status and interrupted write replay. The manual disposable APFS job was skipped. |
| Package | Both ZIPs and the arm64 SMB source archive came from the same tag run. Compared ZIP sidecars, verified six Mach-O files per architecture and strict deep ad hoc signatures, checked licenses and nine language tables, matched 225 SMB source entries to the pinned trees and ran the extracted arm64 service against temporary state. |
| Publication | Downloaded all four assets anonymously. Every byte matched the staged files. The downloaded SHA256SUMS verified both archives and the SMB sources. Checked the public repository, both rendered READMEs, anchor targets and all nine image files. The SwiftUI captures use a private 2× rendering fixture with fictional connections. |
| Existing installation | Build 17 retained its fixed signature. Configuration, signing pin and runtime digests matched baseline. The original runtime remained the single owner with the same three lock files. No installer or migration was run. |

Public packages have no Developer ID signature or Apple notarization. The macOS 13 deployment target is distinct from the systems used in CI. See [remaining verification](#remaining-gates) for the hardware and lifecycle coverage. The earlier footprint samples below describe Build 17 only.

## 4.0 Preview 1 · Build 18

### Distribution · 2026-12-14

[Release](https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.0.0-preview.1) · [Release notes](../releases/4.0.0-preview.1.md) · [Branch checks](https://github.com/yuanweize/LazyMount-Mac/actions/runs/49321623435) · [Workflow](../../.github/workflows/native-swift.yml)

Public Build 18 is a separate build from the installed Build 17. The public bundle version is 4.0.0 (18). Use the ZIP and SHA256SUMS from the same release. Earlier ZIP hashes refer to superseded development packages and have been removed from the public historical record. A new build can change signatures and archive metadata even when filenames stay constant.

The release process uses one successful native workflow for both ZIPs and the arm64 runner’s corresponding SMB source archive. Check the CI sidecars, unpack each ZIP, inspect each Mach-O architecture, verify deep strict signatures, confirm both pinned source trees and license texts, check the packaged catalog and exercise the extracted arm64 service in a temporary state directory. Do not install either app to test IPC. The manual disposable APFS job is outside the push matrix.

### Published and verified · 2026-12-14

[Tag CI 49324348220](https://github.com/yuanweize/LazyMount-Mac/actions/runs/49324348220) built [64de9a9](https://github.com/yuanweize/LazyMount-Mac/tree/v4.0.0-preview.1) on Apple Swift 6.3.3. Both native runners passed 74 Swift tests, skipped eight environment-dependent cases, passed 11 Python tests and verified the packaged service restart. The arm64 job also passed protected Rclone status and interrupted write replay. The manual APFS job was skipped.

The [Build 18 manifest](build-18.json) records the tag assets, hashes and checks. Both ZIPs passed their sidecar hashes, architecture and ad hoc signature checks for all six binaries per app, strict bundle verification, license and localization checks. The extracted arm64 service passed isolated IPC and journal restart. All 225 SMB source entries matched the pinned trees. All four GitHub assets were downloaded anonymously and matched the staged files byte for byte. The downloaded [SHA256SUMS](https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.0.0-preview.1/SHA256SUMS) verified both ZIPs and the source archive. No branch artifacts were published.

The installed Build 17 configuration, signing pin and runtime digests matched their pre-release baseline. The same service retained the ownership locks. No production app replacement or migration took place.

### Code and interface

- The [failed Swift 6.3.3 run](https://github.com/yuanweize/LazyMount-Mac/actions/runs/49118441046) and [follow-up run](https://github.com/yuanweize/LazyMount-Mac/actions/runs/49180471816) cover both architectures. See the [engineering history](native-implementation-handoff.md) for the explicit closure, shared safety checks and subsequent fixes.
- Seven [menu safety regressions](../../native/Tests/LazyMountMenuTests/SafetyGateTests.swift) passed locally. The development suite ran 82 Swift tests with 74 passes and eight environment-dependent skips. Eleven Python tests passed. Skipped tests confer no storage acceptance.
- The catalog contains 358 entries including 14 invariant strings. Each of eight translated locales covers 344 entries. Compiler extraction checks the key set. The release check verifies placeholders and all nine packaged language tables. The isolated SwiftUI fixture rendered light and dark overviews, topology and quick controls for all nine languages. Public examples use fictional data. Independent linguistic review remains pending.

## Installed baseline · Build 17 · 2026-12-13

[Historical measurements and fixture evidence](build-17.json) · [Build 16 handoff](legacy-rclone-handoff.md)

The existing fixed-signature arm64 upgrade retained configuration and signing pin digests, mounted device identities and the Rclone process. Three reads were verified. An 8 MiB probe through SMB, APFS and Rclone matched a direct remote read. The cache went from dirty to clean and the authenticated queue returned to idle. The Build 16 migration is complete. Never repeat the handoff on an active installation.

| Window | Runtime physical footprint, bytes | CPU, % of one core | Local status calls | p95, ms |
| ---: | ---: | ---: | ---: | ---: |
| 180.05 s | 5,390,984 | 0.0011 | 86 | 6.392 |
| 120.06 s | 5,456,520 | 0.0007 | 58 | 1.189 |
| 90.05 s | 5,472,904 | 0.0007 | 45 | 0.699 |

One host during status polling. Memory is physical footprint, distinct from RSS. GUI and Rclone measurements are separate. Worker sampling at two-second intervals can miss short-lived processes. The samples do not measure sustained I/O, battery impact or Build 18 performance.

## Remaining gates

Public packages are ad hoc signed. Developer ID, notarization, clean installation and removal, real reboot, physical outage, extended soak and Intel desktop and storage acceptance remain open. Keep independent backups and the installed signing identity. No production outage or forced unmount is part of this release procedure.

The private baseline through cb12faf remains archived separately from the public native snapshot. Keep original sessions, diagnostics, migration records, identifiable screenshots, historical archive hashes and rollback copies private.
