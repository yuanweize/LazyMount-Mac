# LazyMount distribution record

## 4.1.1 · Build 30 · released and deployed · 2026-12-19

[v4.1.1](https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.1.1) at `ec8038a`. Both tag runners passed after replacing method-reference Bool bindings, which crashed Swift 6.3 IRGen. Downloaded assets matched SHA256SUMS. After a foreground `authorize-upgrade`, `check-upgrade` and `upgrade`, `~/Applications/LazyMount.app` runs the locally signed 4.1.1 Build 30. All three volumes are healthy. MacNUE passed a write/read/delete check, and its authenticated queue drained to zero. The ad hoc `/Applications` copy, rollback bundles and old local builds were moved to the Trash. Config, journal, cache and credentials are unchanged. Physical reboot and sleep/wake remain unverified.

## 4.1.0 · Build 30 · local arm64 candidate · 2026-12-19

**Development complete, tests passed, not deployed.** The installed Build 21 dedicated agent remains the sole owner. SMB `Mac` and `SMB_APFS` are mounted and healthy. MacNUE (Rclone) is absent, `requiresAction`, with no rclone process. Its remote lists normally with the user's Rclone configuration. The only failure is the Build 21 worker's Keychain access to the RC control item. Its probe returns `unsupported` and its mount returns `authenticationUnavailable`.

- Duplicate install: `/Applications/LazyMount.app` (Build 29) is the ad hoc signed public download. `~/Applications/LazyMount.app` (Build 21) is the service copy with the local certificate. Keychain grants made through the `/Applications` worker never applied to the service. The UI now resolves `WorkerProcess.service` from the installed LaunchAgent for credential checks, grants and item creation. It also shows a duplicate-copy warning.
- Upgrade preflight: an absent Rclone with `failure=none`, `dirtyWrites=idle`, `handles=idle` and no live rclone for its remote or cache may now hand off to the candidate. Any live rclone, unknown write state or failure still blocks. With the menu quit, `install-runtime.py check-upgrade` passed against the Build 29 candidate. Installed service unchanged.
- Signing limit: the local certificate has no Team ID, so Keychain partitions pin each worker cdhash. The Build 29 worker in `.build/preview` (backup `.build/verification/build29-candidate`) reads both items without interaction. The Build 30 worker in `.build/preview-arm64` returns `keychainAuthorizationRequired` for both until `authorize-upgrade` runs in the foreground. Avoiding repeated approvals in public releases requires Developer ID signing.
- Verification: 104 Swift tests (8 environment skips, 0 failures), 18 Python tests, release localization gate (463 entries in 9 languages). Live SMB2 login classification against the server: wrong password and unknown account → `authenticationFailed`, unroutable host → `networkUnreachable`, saved credential with an untrusted worker → `keychainApprovalRequired`. Successful login with the saved password not yet observed, because it needs a trusted worker.
- Production upgrade: not executed. The attempt was blocked pending explicit user approval. Sleep/wake, reboot and login-item behavior after reboot remain unverified.

## 4.1.0 · Build 29 · distribution and installation

[Release](https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.1.0) · [Release notes](../releases/4.1.0.md) · [Manifest](build-29.json) · [Branch workflow](https://github.com/yuanweize/LazyMount-Mac/actions/runs/50320424916) · [Tag workflow](https://github.com/yuanweize/LazyMount-Mac/actions/runs/50320982421)

Published 2026-12-18 at 15:10 UTC. GitHub Latest and its public redirect resolved to v4.1.0 at commit `5b03765`. Both tag runners passed 91 Swift tests with eight conditional skips, 18 Python tests and packaged IPC. Apple silicon also passed isolated Rclone status and replay with zero queued after restart. The manual APFS job was skipped.

Both tag artifacts matched their GitHub digests. Both ZIPs passed sidecars, version checks, architecture and strict ad hoc signature checks for six binaries each, bundle verification, license and installer comparison and nine-language catalog checks. The extracted arm64 Runtime passed all 14 isolated IPC checks. All 225 SMB source entries matched the pinned trees. Anonymous downloads of all four assets matched the staging files byte for byte. The downloaded SHA256SUMS verified both ZIPs and the source archive.

The requested public distribution uses the two native tag builds and matching SMB sources. Keep the locally signed ZIP private. The public release does not lift the deployment hold on the existing dedicated agent. The local acceptance results below apply to the pinned build. Physical login, sleep/wake, production recovery and the live upgrade remain open. The isolated Linux guest reboot results below are from earlier builds.

The system security log at the earlier failed Rclone request records an ACL partition mismatch for the exact installed worker code hash, followed by authorization denial in the worker. The replacement worker passes both credential probes. The installed version only implements foreground authorization for SMB. Preserve the running owner and all cache data until the existing Rclone mount can report an authenticated idle queue and the installer passes. SMB session timeout remains a separate issue.

## 4.1.0 · Build 29 · local arm64 candidate · 2026-12-18

**Hold deployment.** Source through `12ab9bc`. The final local ZIP SHA-256 is `d463c28e84cac0df22436c45054cb7f4a183579194fa3379475206e584c46b2f`. Local signing only. The installed 4.1.0 Build 21 dedicated LaunchAgent retained its original PID throughout. At the final check it was active with automatic maintenance on, the menu closed, all three volumes absent, zero pending operations and manual holds for SMB and Rclone. No production bootout, forced detach, repair, TCC reset, cache edit, additional authorization or secondary writer.

### Target observations

- Menu, Runtime and worker designated requirements matched their corresponding binaries across Builds 21, 27, 28 and 29. The worker code hash changed from 21 to 27 and again to 28. Builds 28 and 29 shared that worker hash. The existing grant was sufficient for new Build 29 processes to read both configured items without interaction in the current login. Build 21 read SMB and reported the Rclone probe as unsupported.
- Service/account matches and ACL metadata were inspected without exporting secrets. The owner query succeeded but did not establish a named owner. Both item records included the installed worker path. The SMB partition list contained both tested worker hashes. The Rclone control item included the candidate hash and lacked the installed hash. This is a plausible contributor to the installed mount failure. The old worker returns a generic authentication error and other causes remain possible.
- One ordinary Rclone request returned `authenticationUnavailable`. No Rclone process or authenticated live queue was available. The final `install-runtime.py check-upgrade` exited 1 with the offline Rclone message. Empty local VFS metadata cannot substitute for authenticated telemetry.
- SMB port reachability and a successful Keychain read preceded a NetAuth session wait. The installed Runtime recorded one manual and three automatic `workerTimedOut` results, reconciled the reservations and stopped retrying. No server login or TCC denial was established. The dependent APFS image remained offline.

### Isolated acceptance evidence

| Check | Result and boundary |
| --- | --- |
| Swift | 99 discovered, 97 passed, 2 skipped in the combined run. The two skipped tests passed separately with the dedicated Samba and protected Rclone fixtures. Local APFS remount, synthetic SMB item, catalog and NFS round trip passed. An initial binary copy failed on an execute-only system Rclone. The rerun used the verified pinned v1.72.1 archive without changing system permissions. |
| Storage | Loopback Samba with interruptions and restart produced three autonomous recoveries with verified readback in 7.79, 8.07 and 6.93 seconds. Post-remount 4096-byte SHA-256 was `f965b526538d757ca2d6114af6517c57cbcb3650b71d8cfb92046a04ef2f566b`. Separate WebDAV replay recovered one dirty entry in 8.035 seconds with matching bytes and zero queued. |
| Lifecycle | 14 signed IPC checks passed, including duplicate rejection and a manually relaunched private observer after abrupt termination retaining pause and revision. 18 Python tests passed, including preflight and receipt failure recovery. |
| Package | Strict deep signature, SHA-256 sidecar, embedded installer equality and signed temporary file swap 21 → 29 → 21 passed. All 28 original files matched and the rollback receipt was consumed. No live service was switched. |
| UI | Isolated Debug bundle used packaged resources. English, Simplified Chinese and German light/dark settings were captured at 900 × 640. At 730 × 505 German About links initially clipped, then wrapped on retest. Window reopening retained the page. A disposable defaults domain retained the Dock and language choices across launch and menu access remained available with the Dock hidden. No real login registration was changed. Compiler and bundle checks covered 405 entries across nine languages, including 15 invariant keys. |

Open acceptance includes unattended login after reboot, repeat-prompt behavior across sessions, dedicated-to-bundled migration, actual launchd crash restart, sleep/wake, interface changes, production SMB/APFS and Rclone recovery, a live upgrade and rollback, independent translation review and both distribution architectures. See the [engineering handoff](native-implementation-handoff.md).

## 4.1.0 · Build 28 · candidate · 2026-12-18

**Deployment blocked safely.** Build 28 changes the candidate's authorization result from the ambiguous `authenticationUnavailable` to `keychainAuthorizationRequired` when the signed candidate worker cannot read the existing managed SMB item without user interaction. The installed Build 21 worker still has a separate current path; this result does not prove a mount or server login. `install-runtime.py upgrade` initially stopped at its preflight with the matching user-action message before any bootout or replacement. After the owner explicitly approved the foreground `authorize-upgrade` action, the Build 28 worker's subsequent noninteractive SMB credential check returned `{"production":{}}`. The same authorization flow then stopped at `Candidate could not verify the Rclone queue`, because the Rclone volume is absent/offline. The installed Build 21 bundle remained in place and the `org.lazymount.native` LaunchAgent remained running (PID 1193).

The local arm64 Build 28 app and package passed deep strict signature verification. The full local Swift suite executed 95 tests with 0 failures and 8 explicitly conditional skips; the skipped environment integrations are not acceptance evidence. The 16 Python migration and upgrade tests passed, including the new approval-versus-missing-credential preflight messages. The settings navigation regression confirms General, Recovery, Security and About are sidebar destinations rather than one six-item segmented control.

All three configured volumes were absent/offline in the active runtime status at collection time. The only approved state change was the foreground Keychain authorization for the candidate SMB worker. No candidate installation, service restart, TCC reset, physical mount, actual sleep/wake, network fault injection or production recovery was performed. To proceed, establish and verify the Rclone queue in a backed-up, idle target context, re-run the full noninteractive preflight, then test the actual SMB and Rclone paths before any service replacement.

## 4.1.0 · Build 27 · candidate · 2026-12-15

**Deployment pending.** The installer previously rejected a rollback from one 4.1.0 candidate to another because both reported the same release. It now compares numeric build numbers for rollback, preserving the public update version, signature, agent and queue checks. The new regression test reproduced the failure before the change. All 16 Python tests then passed.

The [Build 26 CI run](https://github.com/yuanweize/LazyMount-Mac/actions/runs/49516016577) passed both architecture jobs. Both downloads passed digest, package, signature, executable and installer checks. The optional APFS job was skipped. The local Build 27 package reused those unchanged Swift sources from the **local** Build 26 build. The installed signing requirement matched the extracted package. Runtime, Worker, control, observer and SMB library bytes matched the local predecessor. In a temporary directory, signed bundle copies completed 21 → 27 → 21. All 28 restored files matched and the test receipt was consumed. The harness excluded the running production menu and service from this file swap.

The active Build 21 and candidate still lack confirmed unattended SMB access. Confirm network volume authorization, Keychain access and the live write queue before deployment. Repeat isolated network tests with the candidate. The file swap does not establish production restart, UI or rollback acceptance.

## 4.1.0 · Build 26 · candidate · 2026-12-15

**Deployment pending.** The installed Build 21 owner retained the original attachment. Two processes verified the bound volume, synchronized a fresh 1 MiB payload, exercised directory creation, rename, modes, symbolic links, extended attributes, locks, Git and SQLite WAL, and verified the same digest before cleanup. The earlier requested remount also preserved data. Neither establishes unattended access or server durability.

| Scope | Result |
| --- | --- |
| Build 24, isolated Linux guest | Four distinct boot IDs. Three guest reboots after stopping Samba and syncing ext4. Native events and the Runtime restored both mounts in 27.821, 29.395 and 33.827 s from the trigger. No test-side remount. |
| Build 25, isolated Samba | One client disconnect and two container restarts recovered in 16.423, 9.934 and 6.076 s. The same 4096 bytes survived every cycle. The ordinary release refusal and mounted EINVAL were injected. |
| Build 26, local APFS | Run `LAZYMOUNT_PRODUCTION_APFS_TEST=1 LAZYMOUNT_FIXTURE_FORCE=1 swift test --package-path native --filter testProductionWorkerLineageAndLocalAPFSRemount`. The disposable bound image passed a real forced detach and Runtime remount after simulated EINVAL and ordinary eject refusal. The test checked the automatic operation, bound UUID, health and SHA-256. Production permissions were unchanged. |
| Build 26, isolated Samba | Failed before fault injection. DiskImages2 received EINTR opening both image metadata files directly after network volume approval watchdog expirations for the same process. The journal stayed prepared. Retry after foreground authorization. |
| Build 26, local suite | 91 passed, 2 conditional skips, 0 failures. Protected Rclone status passed separately. The remaining Samba failure is above. Rclone NFS uploaded 4096 bytes. WebDAV replay cleared one queued write in 8.170 s. All 15 Python tests, IPC and nine-language checks passed. |

[CI for 5f7792a](https://github.com/yuanweize/LazyMount-Mac/actions/runs/49512803942) passed both architecture jobs. The optional APFS job was skipped. Downloaded artifacts passed outer digest, inner checksum, build identity, six binary architecture checks, deep signature verification and installer comparison. The arm64 artifact included the SMB source archive. These are candidate checksums only.

| File | SHA-256 |
| --- | --- |
| arm64 ZIP | `931dadb48f092e645b165507378daf7a9fba042e5bb0ce826f8d74c861b438a0` |
| x86_64 ZIP | `552ddff84eb699075c31922471c5481051f53c4610f5e706f74f570ac02cb498` |
| SMB sources | `6073381fa61b8eb4ca6f4f41ca78aefa9dbaccbf9a8f35d41edd6644cc832c2d` |

Before release, confirm network volume access in the actual background context, unattended access for the current and replacement workers, and an authenticated idle queue. Repeat isolated Samba and Linux reboot acceptance with the shipping code. Validate installation, rollback and UI with one owner. Host sleep and reboot, abrupt power loss and modifying First Aid remain unverified.

## 4.1.0 · Build 24 · candidate · 2026-12-15

Build 24 fixes the managed Active agent rejecting the explicit foreground `authorize-upgrade` command. The regression case reproduced the refusal before the fix. All 15 Python tests passed after it. The agent, signature, background access and idle checks remain in place. The local arm64 ZIP passed signature continuity, installer byte comparison, extraction and IPC checks. The native suite passed 90 tests with three conditional skips. The synthetic Keychain item and protected Rclone checks passed separately.

The Samba fixture also ran against a disposable Linux VM with persistent ext4 storage. Four different boot IDs confirmed three guest OS restarts. With injected inventory notifications, the Runtime restored both mounts three times and retained the Build 23 payload digest. The fixture now uses the same NativeEvents source as RuntimeMain during outages and only accepts automatic completion records. Production background authorization is still pending.

## 4.1.0 · Build 23 · 2026-12-15

[Branch CI](https://github.com/yuanweize/LazyMount-Mac/actions/runs/49506326859) passed on arm64 and x86_64 at 107a342.

[Release notes](../releases/4.1.0.md) · [Recovery handoff](native-implementation-handoff.md#recovery-acceptance--2026-12-15)

- Local Apple silicon validation passed 90 of 93 Swift cases with three conditional skips. The three fixtures passed separately with isolated Samba, a protected Rclone endpoint and a synthetic Keychain item. All 14 Python tests passed. Packaged IPC included paused restart, revision checks and rejection of unauthorized mutations. Nine languages passed compiler extraction with 386 entries including 15 invariants.
- The [Samba fixture](../../native/Tests/LazyMountMacTests/DiskImageSambaTests.swift) used a real detached image with synthetic blocked journals and a simulated mounted EINVAL with one simulated ordinary release refusal. Runtime startup and retry completed a real attach, normal eject and remount. One client drop and two Samba container restarts each produced automatic operations on both mounts and verified reads. Final 4096-byte SHA-256 `f965b526538d757ca2d6114af6517c57cbcb3650b71d8cfb92046a04ef2f566b`. Runtime test elapsed 72.153 s. The harness supplied inventory events. Rclone v1.72.1 replayed a queued 4096-byte WebDAV write in 8.172 s.
- The installed intermediate Build 21 settled an interrupted journal and passed a requested remount and workspace checks. Background Keychain access failed on this installation even though the previous worker retained access. The [installer](../../native/scripts/install-runtime.py) now rejects this condition before stopping the owner. Production acceptance, unattended authentication, UI update and rollback, physical host restart, actual sleep, force and modifying repair remain open. No tag or public binaries for this candidate.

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

## 4.0.1 · Build 20 · local candidate · 2026-12-15

**Production acceptance blocked.** Built from the working tree based on 73625bd. The installed Build 19 still reported all mounts healthy alongside an unresolved ordinary unmount. Its read checks did not cover failed directory creation. Preserve the journal and single owner. The [installer idle check](../../native/scripts/install-runtime.py) excludes this state. No install, publication, service restart or live outage test.

| Check | Local evidence |
| --- | --- |
| Native suite | 85 passed, 3 skipped, 0 failed across 88 tests. Enabled disposable APFS creation and worker, pinned Rclone and catalog. The Samba and Rclone status skips passed in separate runs. The synthetic login Keychain fixture remains untested. Python suite passed 11 of 11. |
| Real share | A separate DiskImages2 fixture passed two rounds across ordinary detach and reattach. Directory creation, rename, chmod, symlink, xattr, flock, fsync, Git, SQLite and readback matched. The fixture was removed. The affected volume remains unverified. |
| Fault injection | The [isolated Samba fixture](../../native/scripts/test-samba-apfs.py) passed three publication interruption checks, simulated wake, mounted client disconnection, confirmed loss of both mounts, fixture-driven NetFS reconnection and UUID-pinned reattachment. After another ordinary remount the 4096-byte SHA-256 matched. Three successive runs passed. Protected Rclone status and interrupted WebDAV replay passed with the queue returning to zero. |
| Release build | Local arm64 ZIP SHA-256 `be0b44690c43cfcbf4ff43f3f3bdcf8ae8584db4c165c3df54ade16e738b326d`. Sidecar, extracted 4.0.1 (20), deep strict signature and six signing identities matched expectations. Nine language tables passed with 361 keys, 14 invariant and 347 translated per additional locale. Packaged observe-only IPC and journal restart passed on temporary state. |

Outstanding gates include offline consistency and workload checks, an idle production upgrade with ownership and UI verification, physical sleep/wake on an isolated host, autonomous reconnection under fault, longer soak and public distribution checks. Test evidence is local to this candidate. See the [implementation handoff](native-implementation-handoff.md) for recovery boundaries.
