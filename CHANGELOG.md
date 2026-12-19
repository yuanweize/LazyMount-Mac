# Changelog

## 4.1.1 · Build 30 · 2026-12-19

[Release notes](docs/releases/4.1.1.md) · [Downloads](https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.1.1)

- Add independent login and visibility options with a login item repair action. Show Automatic maintenance with Pause and Resume.
- Test network, login, background Keychain access and mount state separately. Save SMB passwords only after a real login. Add Repair Connection.
- Bind credential checks and Keychain items to the copy the background service runs. Warn about duplicate copies.
- Accept an SMB password in the editor, generate Rclone control settings, connect after saving and continue to APFS image creation.

## 4.1.0 · Build 29 · 2026-12-18

[Release notes](docs/releases/4.1.0.md) · [Downloads](https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.1.0) · [Upgrade guide](docs/index.md#migrate-or-upgrade)

- Recheck APFS image identity and client writes after SMB recovery. Keep forced detach and offline repair opt-in per image.
- Move General, Recovery, Security and About into the sidebar. Configure UI login, Dock visibility and the background service independently.

- Show recovery history, retry deadlines, parent volume health and manual holds in Recovery and CLI status. Only a verified mount or remount can supply a connection time.
- Refresh the login approval state on return from System Settings. Keep the existing service owner, confirm a service stop and refuse one with unresolved write activity.
- Check saved credentials without prompting. Keep foreground authorization explicit. Report an offline Rclone mount separately from missing credentials and uncertain transfers.
- Add a noninteractive `check-upgrade` and restore the previous bundle on rollback receipt errors. The installed Build 21 remains in service. See the [verification record](docs/engineering/native-release-checkpoint.md).

## 4.1.0 · Build 28 · candidate

[Recovery and upgrade notes](docs/releases/4.1.0.md)

- Distinguish a missing/rejected SMB credential from a Keychain approval that the signed background worker still needs. Upgrade preflight now preserves the active owner and tells the user which repair path applies.
- Replace the six-item Settings segmented control with native sidebar destinations for General, Recovery, Security and About. Keep diagnostics and updates as contextual support actions.
- State explicitly that opening the UI at login is independent of the background mounting service.
- Candidate only: Build 21 remains installed. No background SMB mount, sleep/wake or production upgrade claim is added by this change.

## 4.1.0 · Build 24 · candidate

[Recovery and upgrade notes](docs/releases/4.1.0.md)

- Recover pinned but unusable APFS attachments after SMB reconnect and reconcile interrupted operations from live state.
- Check client writes, make escalation opt-in per image and retain pause across restarts.
- Add process diagnostics, login and service controls, release checks and signed update preflight. Degrade Rclone when its queue cannot be verified.

## 4.0.0 · Build 19 · 2026-12-14

[Release notes](docs/releases/4.0.0.md) · [Downloads](https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.0.0) · [Upgrade guide](docs/index.md#migrate-or-upgrade)

- The native Swift release manages SMB, APFS and Rclone from the menu bar, with a dependency map, write-back status and recovery after interrupted work.
- Keep the application code and service identity from Build 18. Use a shared version for the app and corresponding SMB sources. Verify the tag and bundle in CI and publish architecture-specific archives.
- Add English and Chinese setup guides, localized interface captures and an explicit upgrade path for existing signed installations.

## 4.0.0-preview.1 · Build 18 · 2026-12-14

- Ship a Swift menu app, background runtime, CLI and isolated I/O worker. Retire the shell writer and old installers. Retain offline import, historical fixtures and migration checks.
- Refine the floating sidebar, glass, popover, icons, contrast and motion. Add Czech, German, Spanish, French, Japanese and Korean alongside English and both Chinese variants. Show a separate amber indicator when reads succeed but the Rclone queue is unknown.
- Avoid a Swift 6.3.3 IRGen crash in the manager. Share operation checks between the menu, manager and coordinator. Reject overlapping work and discard permissions when topology is invalid.
- Check Swift compiler strings, all nine bundled languages and packaged service restarts on both native CI architectures.
- Tie status to configuration revisions, discard stale refreshes, drain configuration work on shutdown and reject upgrades while write-back is unresolved.
- Publish separate arm64 and x86_64 ad hoc builds with corresponding SMB source, license texts and SHA-256 checksums. See [preview limits](docs/engineering/native-release-checkpoint.md).

## Installed Build 17 · 2026-12-13

Same-identity local upgrade after the Build 16 handoff. [Measurements and fixture results](docs/engineering/build-17.json) belong to this checkpoint. Earlier local ZIP checksums are retired.

## Internal builds 9–16 · 2026-12-13

Added native storage views, setup, topology, file benchmark and event coalescing. Corrected SDK linkage and icon rendering. Restored unattended access to an existing credential, completed a single-host migration and exercised same-identity upgrades. [Engineering history](docs/engineering/native-implementation-handoff.md)

## Historical development notes

The following entries describe prior states and retired software. Use the current [guide](docs/index.md) for installation.

## v4.0.0 runtime candidate build 8 — 2026-12-12

- Fix the local macOS privacy denial when opening a fresh SMB credential test mount. Keep the durable marker in application state and use a private, exclusively created system temporary directory for the mount itself.
- Distinguish NetFS permission errors from authentication failures. A blocked local mountpoint no longer prompts the user to check their password.
- Check candidate Simplified Chinese coverage against Swift compiler-extracted interface keys.

## v4.0.0 runtime candidate build 7 — 2026-12-12

- Add native offline migration from v1–v4, a guided setup sheet and a bundled Observe service registration option.
- Add SMB authorization through the foreground worker, followed by unattended credential verification and a separate read-only NetFS session before configuration commit.
- Add journalled APFS sparsebundle creation to Active mode with an explicit backing selection, immutable UUID verification and exclusive publication.
- Add a deterministic Storage Advisor that ranks options using the workload and available filesystem evidence.
- Compile native localization resources from one String Catalog and verify candidate bundle resources in CI.
- Record attributable legacy Rclone handoff blockers. The v3 writer remained active until Build 16.

## v4.0.0 runtime candidate build 6 — 2026-12-12

- Discover shared Rclone installations, preserve stable executable entries and verify mount commands and protected RC flags before starting a managed process.
- Install a pinned official Rclone release into an explicitly chosen shared command directory without overwriting existing tools.
- Add Disk Images navigation, import and read-only UUID lookup for attached DiskImages2 images.
- Add a fresh read-only SMB credential diagnostic with an independent mountpoint and native writer exclusion. Production cutover remains blocked on authentication and legacy Rclone pending-write evidence.

## v4.0.0 runtime candidate — 2026-12-12

- Added the standalone launchd runtime, same-user Unix IPC, typed CLI and a resizable native storage manager.
- Added revision-checked configuration editing and migration from the actual legacy configuration. Catalog support distinguishes provider metadata from verified protocols.
- Added generation-fenced observations, bounded parallel operation scopes, durable intent reconciliation and transport backoff. The Rclone transfer view consumes authenticated queue telemetry.
- The installed Native job runs in Observe mode. The legacy writer remains active while production Rclone write state and SMB credential reuse are unresolved.

## v4.0.0 shadow candidate — 2026-12-12

- Added the native storage observer, a versioned private configuration, redacted state, an on-demand I/O helper and coordinator-owned operation reservations.
- Added real SMB and APFS identity and capacity inspection, a protected Rclone VFS queue adapter, and bounded workload validation on currently mounted volumes.
- Hardened the v3 checkout against automatic force unmount, wrong filesystem or source, unsafe local directories, concurrent state writes and unattended First Aid.
- Built an ad-hoc macOS package. Production cutover remains blocked on verification of the currently running legacy Rclone write queue.

## v3.0.2 — 2026-10-25

- Respect macOS's volume ownership policy when attaching APFS images. An explicit `owners` option in v3.0.1 caused `EACCES` at the root of an existing root-owned image, although its user-owned game directory remained writable. A controlled automatic DiskImages2 remount without that option restored default disabled ownership and passed root create/write/fsync/readback.
- Retain the DiskImages2 attachment strategy introduced in v3.0.1 where supported; older macOS uses the legacy backend only when the modern interface is unavailable.
- Document why a large sparsebundle can appear mounted while `diskutil image attach` continues enumerating band statistics. Do not interrupt this operation or run competing detach/repair operations.
- Align English/Chinese READMEs, troubleshooting guidance, architecture, and verification report with the v3 behavior. No user credentials or private configuration are committed.

## v3.0.1 — 2026-10-25

- Prefer native `diskutil image attach` (DiskImages2) on supported macOS after identifying the legacy `diskimages-helper` band `F_FULLSYNC` / ENOTSUP failure on the affected SMB-backed image.
- Verify the actual image UUID offline before filesystem checks; `diskutil verifyVolume` reported the volume and container clean and normal eject and write/fsync/readback succeeded without a modifying First Aid.
- Keep a safe legacy fallback on systems without the DiskImages2 interface, never automatically falling back to the old driver after a modern attachment failure.

## v3.0.0 — 2026-10-25

- Add per-user `install.sh` / `install.py` with old LaunchAgent migration, rollback, and preservation of existing local config.
- Replace directory/`df`-only APFS monitoring with exclusive random-file create/write/fsync/readback/cleanup and categorized errno reporting.
- Pin image identity using disk-image metadata, APFS physical stores, and volume UUID. Implement per-image locks, cooldown, safe normal eject, and backup/UUID-gated offline repair.
- Keep SMB and Rclone workers independent from APFS health failures. Add unit and disposable APFS integration tests.

See [archived validation](https://github.com/yuanweize/LazyMount-Mac/blob/8f27904/docs/validation-v3.md) for tested behavior and unverified scenarios. This project does not claim local-SSD reliability for network-backed sparsebundles.
