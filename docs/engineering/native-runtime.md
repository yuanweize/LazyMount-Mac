# LazyMount Native Runtime

[Install and upgrade](../index.md) · [Compatibility](#configuration-and-support) · [Decisions and history](native-implementation-handoff.md) · [Release evidence](native-release-checkpoint.md)

## Architecture

```mermaid
flowchart LR
  UI["SwiftUI / AppKit"] --> IPC["Local Unix socket"]
  CLI["lazymountctl"] --> IPC
  IPC --> R["LaunchAgent · StorageRuntime"]
  E["Disk Arbitration · NWPathMonitor · NSWorkspace"] --> R
  R --> C["Coordinator · dependency DAG"]
  R --> J["Private configuration and journal"]
  C --> W["On-demand I/O worker"]
  W --> S["NetFS · DiskImages2 · Rclone"]
```

The runtime owns configuration, observations and operation intent. The UI and CLI are clients. The menu retains its fixed geometry during state changes. The worker performs blocking filesystem and credential calls outside the runtime. In Observe mode the runtime accepts configuration and diagnostics requests and rejects storage mutation requests.

### ADR · Socket and ownership

A per-user LaunchAgent and Unix Domain Socket support a single local runtime for the app and CLI. The socket directory must be canonical, owned by the login account and mode 0700. The socket is 0600. Both peers validate the user ID. Messages carry a protocol version and bounded frame. This trusts processes of the same macOS account. The interface does not listen on TCP.

The writer acquires the legacy service's actual `service.lock` and an additional native ownership lock. The worker must inherit the kernel lock and present its current runtime proof. New workers acquire resource locks in stable ID order across a mount's transitive ancestors, descendants and the target. An installed observation job may coexist with the legacy writer. The active runtime also requires the legacy lock to be free. [Apple LaunchAgent documentation](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html)

### ADR · Reconciliation and recovery

A dependency DAG admits at most two nonoverlapping operation scopes. The scheduler evaluates upstream storage first and rejects removal of a backing mount until every descendant is safely absent. Each read sample has a per-mount generation. A fresh observation or completed operation invalidates an older sample. On disk events the monitor compares the cached inventory, coalesces bursts, and probes the changed targets. A bounded worker pool and periodic reconciliation catch missed notifications.

Runtime acceptance and the worker journal share one operation ID. The worker rechecks configuration revision, resource locks, filesystem identity, disk mapping, and required child or parent state. Worker timeout and exit are separate. A read-only child can be asked to terminate after a deadline. An in-flight mutation keeps its inherited lock until the worker and any lock-holding disk command have exited.

Recovery takes the same resource locks and checks the journal's resulting mount state. It resolves a matching interrupted attach after a live identity and read verification, or an interrupted unmount after safe absence. It cannot certify an ambiguous partial attachment or dirty Rclone cache. Those operations remain blocked, while unrelated scopes can proceed. Transport failures get bounded exponential retry with jitter and a circuit cooldown. Busy, dirty, identity, permission, corruption and unknown failures await new verified evidence or an explicit operation. A failed manual disconnect does not suppress automount.

### ADR · Action availability

Both SwiftUI surfaces derive available mutations from the coordinator’s `checkSafety` result for the published observations. Pending operations reserve their dependency scopes. Invalid topology clears available actions. The menu model rechecks eligibility on dispatch. A displayed action can become stale between rendering and execution. The runtime remains responsible for accepting the request and the worker verifies live state before a change. A successful read with an unknown Rclone queue keeps the Finder action separate from permission to detach.

### ADR · Production credential and durability boundaries

SMB profiles can use an existing Internet Password via an exact host, port, share and account match or a separately provisioned Generic Password reference. System NetAuth is allowed to reuse its existing Internet Password when the worker cannot obtain the item under its own ACL. The background worker never displays Keychain prompts. Retaining a reference is distinct from proving authentication during a production NetFS remount. [Apple Keychain implementation note](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains)

NetFS identity, read access, write, sync, and remote durability require separate evidence. DiskImages2 attaches offline and mounts only the expected APFS UUID with the expected physical store and backing path. The default ownership policy remains in effect. There is no automatic modifying repair or forced detach.

Rclone binds RC to numeric loopback and authenticates with a Keychain secret. The on-disk password file contains a hash. The service verifies kernel process identity, the listening PID, the authenticated `core/pid` response and the selected VFS. Queue, uploads, error count and cache size become visible in the manager when attributable. Remote persistence requires readback from the backing remote. [Rclone Remote Control reference](https://rclone.org/rc/)

## Configuration and support

`~/Library/Application Support/LazyMount Native/config.json` is a private schema-v2 file. Mount IDs and their dependency edges are stable. A profile identifies its provider, engine, user-facing name, automatic policy and credential reference. SMB stores connection identity. APFS stores the backing image path and volume UUID. Rclone stores a named remote, approved arguments, configuration/cache paths and the RC account. Use the Connections editor. Config writes validate the whole topology, compare the SHA-256 revision and atomically replace the file. The runtime prepares the replacement coordinator, backend and monitor before writing the new revision.

| Engine / provider | Runtime support | Verification boundary |
| --- | --- | --- |
| SMB via NetFS | Connection editor and mount lifecycle | Isolated Samba and installed mounted SMB tested. Build 16 checked a separate authenticated read-only session. Production outage recovery remains untested. |
| APFS via DiskImages2 | Attach, mount, normal eject and reconnect | Production write and sync during a mounted session. Disposable production-adapter remount and full sync verified. |
| Rclone FUSE / FUSE-T | Existing named remote and protected RC lifecycle | Managed FUSE-T path verified with an attributed queue and direct remote readback. Other drivers need separate checks. |
| Rclone NFS | Existing named remote and protected RC lifecycle | v1.72.1 fixture completed normal attach, a verified 4 KiB upload, normal unmount and process exit. This fixture is separate from the managed FUSE-T installation. |
| WebDAV, SFTP, S3 and cloud backends through Rclone | Inspectable Provider definitions and profiles for existing configured remotes | 65 catalog entries loaded from v1.72.1. Each remote still needs its own authentication, compatibility and persistence test. |
| Built-in native NFS or WebDAV provider | Unsupported in this build | No native mount implementation or acceptance evidence. |

APFS-on-Rclone and unverified network backing combinations are rejected. The existing SMB backing relationship is pinned. An empty queue or successful fsync alone does not establish remote power-loss durability.

| Disk image backing | Admission |
| --- | --- |
| Local APFS | Supported when the backing path resolves to the verified local APFS filesystem. |
| Native SMB | Supported with an explicit configured SMB dependency and matching SMB source and filesystem ID. |
| Native NFS, WebDAV, Rclone VFS and object storage | Blocked for writable images. These combinations need independent durability and exclusive-access evidence before admission. |

Disk Images in Storage Manager shows configured images and their inspector. The import form can identify the UUID of an existing DiskImages2 attachment through the read-only worker. An offline import accepts a known UUID and resolves the identity again before a later attach. Capacity reported by a mounted virtual disk describes that volume. The backing SMB share's available space is shown separately on its own volume. A writable image requires exclusive coordination among all clients using the backing share.

### Shared Rclone

The Connection Editor and CLI inspect standard install directories, PATH, the selected path and prior LazyMount locations. A profile stores a stable path such as the Homebrew symlink. Before a new process starts, the worker resolves that entry and checks the executable identity, Darwin architecture, required mount command and protected RC flags. It separately records the started process's resolved executable and birth time. Runtime RC checks and real mount verification still run.

A compatible existing installation is reused. The direct installer offers the system command directory when writable and the user command directory as an explicit choice. Verified archives are staged on the destination filesystem. The installer uses a fixed v1.72.1 release, an atomic no-replace link, and a final fsync. Both architecture archive hashes are pinned from the official SHA-256 manifest after verification of the full OpenPGP signer fingerprint `FBF737ECE9F8AB18604BD2AC93935E02FF3B54FA`. Intel ZIP signature and hash were checked. Running the Intel binary requires an Intel Mac or Rosetta. Shared dependency updates remain under their existing owner. The installer leaves occupied paths untouched, and obtaining administrator authorization for a system installation is pending. [Rclone install](https://rclone.org/install/) · [Release signing](https://rclone.org/release_signing/)

The local capability registry reports FUSE receipts, macOS FSKit eligibility, and compiled Rclone commands separately. Before retirement the legacy process launched Rclone `mount`, mapped the FUSE-T 1.0.49 library, and appeared in the kernel table as NFS. This attributes the mount to FUSE-T without assuming a new combination of Rclone and FSKit works.

## Migration and rollback

**Scope** · The following steps apply only to a previously unmanaged legacy installation during maintenance. An Active installation uses the [same-identity upgrade](../../native/README.md#upgrade-an-active-dedicated-agent). Never use a second writer to probe an existing cache.

1. Build the candidate, verify its archive and run the tests in the [native guide](../../native/README.md).
2. Run `stage-migration.py --install-operational-config`. It parses supported legacy settings without sourcing Shell, compares exact live Rclone launch arguments, verifies production mount identity and reuses the single protected rollback snapshot. It rejects conflicting revisions and preserves existing passwords and mount locations.
3. Run `audit-legacy-rclone.py`. Check the live process and parent, effective cache directory, file descriptors, paired cache entries and persisted dirty flags. A second Rclone process using the same remote and cache is unsafe. Do not start it to estimate the old queue.
4. Production cutover requires a controlled maintenance window with clients closed, an attributable cache and transfer state, and a verified normal unmount. Confirm the old Bash supervisor cannot remount the path. Do not signal legacy Rclone before these checks. Rclone only promises replay when restarting with the same cache and flags. Native `nfsmount` v1.72.1 can force unmount on process shutdown, so use normal unmount first and wait for its external-unmount handler. [Rclone mount guidance](https://rclone.org/commands/rclone_mount/) · [v1.72.1 NFS shutdown](https://github.com/rclone/rclone/blob/v1.72.1/cmd/nfsmount/nfsmount.go)
5. Validate SMB unattended credential reuse and the recovery plan before replacing the sole writer. Adopt the mounted SMB and APFS only after validating their identity and proving the legacy services have stopped. Recheck all three locations, then execute temporary write tests and post-remount SHA-256. A failure before active acceptance calls for restoring the original LaunchAgent and files from the verified snapshot after the native writer and its workers have definitively exited.
6. Archive the precise legacy installation file inventory only after production verification and rollback acceptance. Preserve configuration, Keychain entries, caches and disk images.

Build 16 completed the [production handoff](legacy-rclone-handoff.md) on the acceptance host. The installer supports revision-checked handoff and same-identity Active upgrades. See [installed status and acceptance](native-release-checkpoint.md). The earlier authentication failure below was resolved here by restoring access to the existing scoped Keychain item through **Settings → Security → Restore Keychain Access**. No password re-entry was needed. The service remains noninteractive.

The fresh-session diagnostic asks NetFS for a separate, read-only session with authentication UI suppressed. The worker holds the same native production lock as the Active runtime. It compares the original SMB and dependent mount rows before and after the diagnostic, and only normally unmounts a new matching read-only mount with its own filesystem ID. A marker prevents native activation if a previous attempt left the mount outcome uncertain. The historical Build 6 launchd check on the production share returned `authenticationUnavailable`. The current SMB and APFS mounts remained online.

For pre-activation credential setup, open **Security → Authorize Background Access** beside an online SMB share. Choose **Use Saved Password** and allow the foreground Keychain request for this read, if prompted. The existing item and its ACL stay intact. If the item cannot be reused, **Enter Password** creates a credential scoped to this server, port, share and account. A separate background Worker verifies a fresh read-only NetFS session and its normal teardown before the Runtime commits the credential reference. The synthetic version of this flow verified a credential created by one Worker and read by another in a per-user LaunchAgent context. Build 16 verified production access with two successive signed worker builds before activation. [Apple Keychain access controls](https://developer.apple.com/documentation/security/access-control-lists)

**Settings → General → Set Up Storage** reviews earlier installations without connecting to their servers. The importer recognizes inline v1, external v2, v3 partial installations and early v4 observer configurations. An import records a private manifest and rollback baseline, then commits through the same configuration revision check used by Connections. Imported profiles start disabled. Unverified APFS UUIDs and Rclone mount identities stay in a review draft. [Legacy Rclone handoff evidence](legacy-rclone-handoff.md)

When the Native Runtime holds Active authority, **Storage → Disk Images → Create Image** creates an APFS sparsebundle on supported backing storage. The Worker verifies actual capacity, stages on the destination filesystem, associates the APFS UUID, normally ejects the staged image, and publishes with exclusive rename. The prepared intent remains available for diagnosis after an uncertain result. The local physical APFS path was exercised through the real Worker. On the tested Samba server, NetFS refused exclusive rename with ENOTSUP. The worker now requires an encrypted second session and matching directory IDs, then uses [libsmb2 no-replace rename](https://github.com/sahlberg/libsmb2/blob/aedafb2c8742c83188e27841e270fdaad6035d41/lib/libsmb2.c#L2408). Missing credentials or unsupported semantics stop creation. It never streams bundle files into a visible final directory. After a lost reply only an identical request on the same revision, backing, parent, stage and image may reconcile detached or publishing state. The worker rechecks the UUID offline and ejects normally. Ambiguous earlier phases and identity changes remain blocked for inspection. Run `python3 native/scripts/test-samba-apfs.py --interruptions` on a disposable loopback Samba fixture. This does not certify other NAS implementations.

Build 8 introduced **Set Up Storage → Enable Native Storage Management** for a fresh installation. The bundled no-argument service checks prior files, jobs, processes and migration records, provisions its own compatibility lock, acquires both writer locks and starts paused. Subsequent automatic restoration requires a matching activation revision and fresh authority checks. Explicit `--observe` prevents activation and restoration. Keep the existing observation job until a separate migration handoff has been verified.

### Troubleshooting

| Runtime state | Check |
| --- | --- |
| Mounted, read unverified | Compare the expected filesystem identity and the latest observation in Diagnostics. A stalled probe leaves disk ownership and mount state intact. |
| Busy or pending writes | Close consumers normally. Wait for attributed Rclone uploads and queued writes to reach zero, and verify cache errors and live handles before issuing Disconnect. |
| Unresolved operation | Inspect the prior operation and current identity. The runtime keeps the affected dependency scope blocked until its journal and the observed postcondition agree. |
| Permission or authentication unavailable | Check that the host, port, share and account match the system credential metadata and that the mount helper is authorized. Use Diagnostics to export a redacted report. |
