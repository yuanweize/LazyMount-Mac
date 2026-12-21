# Using LazyMount 4.1.1

[English overview](../README.md) · [简体中文](guide.zh-CN.md) · [Build guide](../native/README.md) · [Compatibility and recovery](engineering/native-runtime.md)

## Choose an installation path

[LazyMount 4.1.1](releases/4.1.1.md) ships as **Build 30**. The public ZIPs target macOS 13 or later. Test the required disk image and filesystem features on disposable storage first. Use a separate account or machine for evaluation. A release checksum cannot establish publisher identity.

| Starting point | Next step |
| --- | --- |
| No previous installation | [First launch](#first-launch) |
| Earlier shell installation or observer | [Offline review before migration](#migrate-or-upgrade) |
| Existing Active service | [Same-identity upgrade](../native/README.md#upgrade-an-active-dedicated-agent) for a dedicated agent. Keep the original bundle for rollback. |
| Retiring storage | [Drain writes and disconnect in order](#stop-or-remove) |

## First launch

1. Download your architecture's ZIP and SHA256SUMS from the [same release](https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.1.1). Run `shasum -a 256 LazyMount-*.zip` and compare the entire digest with the line for that filename. This checks file integrity. Both archives use ad hoc signing without Developer ID or Apple notarization. Keep Gatekeeper enabled. If macOS blocks launch, use a trusted local build.
2. On a clean account, unpack once into `~/Applications`. Keep the app there. Open it and choose **Storage Manager → Settings → General → Set Up Storage**. If an older installation appears, follow the migration section below.
3. Choose **Enable Background Service** and grant Login Items approval if prompted. Wait for the service to report its state. The bundled service uses macOS Service Management. Never register the separate developer LaunchAgent alongside it.
4. Review the paths and identity of each connection. During observation the service can inspect storage without taking management control. Only on a fresh machine with no competing writer, choose **Enable Native Storage Management**. Check which connections have automatic mounting enabled before activation. Maintenance starts automatically for those connections.

## Automatic maintenance in [4.1](releases/4.1.0.md)

New activations maintain enabled automatic connections. Existing pause and manual disconnect choices persist. Pause stops new automatic connections and recovery while monitoring continues. Quitting the UI leaves the service running.

After a network or wake event the service rechecks the SMB session and its image. A writable APFS volume must pass directory creation, exclusive file write, sync, reopen, readback and cleanup. Remote persistence remains unknown. A stale image can be ejected normally and attached again once the backing share is usable. The service rechecks the UUID. It waits for clients and backs off on transient failures.

Recovery settings offer two independent permissions for a specific image. Forced detach can lose outstanding writes. It applies only after normal eject fails on a confirmed unhealthy binding and safety checks pass. Offline repair can change data. Keep a recovery point before enabling it. An unsuccessful mount triggers an offline check. A timeout, live verification or capacity error cannot authorize repair. Neither option is required for routine reconnection.

Updates checks GitHub releases. A compatible dedicated installation can stage an archive or select its previous app. Public ad hoc ZIPs cannot replace an installation pinned to a signing certificate. Verify unattended access in Security for SMB and Rclone. Keep the existing app and cache if the candidate fails preflight.

## Read the status

| Signal | What to do |
| --- | --- |
| Mounted | Verify the expected source and read status before opening the volume. |
| Read verified | Use Finder. Check Transfers separately for cloud writes. |
| Readable · Queue unknown | Leave the mount and cache in place. Check the Rclone process and VFS in Transfers. |
| Busy or blocked | Close clients, check the dependency tree and wait for in-flight work. Investigate identity errors before retrying. |

## Connect and inspect

- **SMB** · Use the exact host, port, account and share associated with the credential. Check background access in Security. A foreground Finder connection alone cannot prove unattended reconnect.
- **APFS** · Add the backing share first. Select a verified image and check its volume UUID and dependency. Keep an independent backup and exclude other writers. Image creation requires Active mode and supported publication semantics. A virtual volume can have more space than its backing share.
- **Rclone** · Configure a named remote in Rclone first. Select a compatible executable and a dedicated cache for that mount. Keep the same cache and flags across recovery. Never start another process on that cache. Check Transfers before disconnecting.
- **Daily use** · Click the menu item for quick controls or open Storage Manager for details. Use Storage → Topology to see dependencies. For planned work pause automatic mounting, close clients, wait for writes and disconnect children before parents. Resume only after verification.

## Use a LAN volume for development

Mount the SMB share, then its dependent APFS image, and keep a single writer. After moving worktrees, verify their physical paths. Do not write to a fallback directory if the mount is absent. [Development-volume measurements, usage advice and a disposable smoke test](engineering/lan-development-volume.md).

## Migrate or upgrade

**Shell versions and early observers.** Inspect the old installation offline through Set Up Storage. Keep original files, credentials, launch jobs and cache for rollback. Imported profiles start disabled. Resolve unverified IDs separately. The [migration procedure](engineering/native-runtime.md#migration-and-rollback) requires exclusive ownership and a maintenance window. Importing settings cannot retire a running writer.

**From Preview 1.** Check the build number. The bundle version reads 4.0.0 in both releases. Build 18 and Build 19 share the Swift implementation and bundle identifier. Keep any working signed installation in place. A public package cannot carry your existing signing identity.

**Already Active.** Do not rerun migration. Preserve the existing signing identity. For the dedicated LaunchAgent, follow the [signed upgrade](../native/README.md#upgrade-an-active-dedicated-agent). For a bundled service, schedule maintenance before changing the app. LazyMount 4.0.0 has no automatic updater. Retain the previous bundle and verify identity, permissions and queue after replacement.

## Stop or remove

**Quit UI** closes the menu client. The service remains independent. To retire managed storage, pause automation, close open files, verify remote persistence and clean queues, then normally disconnect each child and finally its parent. Stop if a mount is busy, unknown or blocked.

For the bundled service, disable its background item in macOS Login Items after draining. Confirm the runtime and workers have exited before archiving the app. A disabled registration may remain in System Settings. For an explicit observation job use the [developer removal steps](../native/README.md#observation-only). The dedicated Active agent refuses unattended removal. Retire that job in a maintenance window with the original installer record and rollback copy. Never remove a running owner's files. Preserve Keychain items, configuration, journals, images and Rclone cache. Shared dependencies have their own lifecycle.

## FAQ

**Why is a mounted volume marked unverified?** The kernel reports an attachment. A matching identity and successful read are separately required. Check Diagnostics for a timeout or mismatch.

**Why is the queue unknown?** The protected endpoint, process or VFS could not be attributed. Leave writes and cache intact. An unknown queue cannot establish safe removal.

**Can I repair a sparsebundle automatically?** 4.0.0 leaves modifying repairs to the operator. See the separate opt-in policy above for 4.1. Stop writers, protect the backing copy and investigate offline.

**Why did an upgrade stop?** Check for an open menu app, a changed signing requirement, pending operations, errors or missing write-back evidence. Resolve the cause and retry with the original identity.

**What should I share in a bug report?** Include versions, mode, backend and redacted steps. Review every field first. See [security reporting](../SECURITY.md).
