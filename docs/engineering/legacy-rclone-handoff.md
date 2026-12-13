# Legacy Rclone handoff

## Completed on the production Mac · Build 16

The private December 13 record supersedes the earlier blocked audit for this host. The old log inode and the historical RC queue remain unavailable. The generic preflight stayed blocked. This one-time cutover used independent live evidence.

1. An exclusive random 8 MiB copy through SMB, APFS and Rclone matched at each read and directly on the remote. An open descriptor tied the legacy process to that precise cached file. Its dirty bit cleared. All five remaining data files had paired clean metadata and matched full remote hashes.
2. Verified the orphan parent ran a one-shot command without a remount loop. Archived the old job and configuration, stopped the legacy manager and held the compatibility lock. Rechecked process and mount identity, stable cache entries, no dirty flags and no open clients across the write-back interval. Rechecked remote contents. Only the Rclone mount was normally unmounted. Both process and parent exited. Rechecked all five hashes and confirmed the underlying directory was empty, user-owned and protected against other writers. No forced unmount or signal to Rclone.
3. Retired Observe. The revision-checked handoff acquired both locks and adopted the existing SMB and APFS mounts while paused. Native mounted Rclone on the original path with its existing cache and protected loopback RC. Resumed automatic mounting. A new 8 MiB chain passed, including remote SHA-256, dirty-to-clean transition and authenticated queue activity returning to idle with zero errors. Removed test files only. The same Rclone process survived the final upgrade and service restart.

## Rollback boundary

The private snapshot is outside the checkout in protected local state. Preserve it and the matching signed app backups. Prefer restoring a compatible signed Native version. To return to v3, pause automation, close clients, verify idle uploads, clean cache and remote persistence, then normally detach Rclone through its owner. Wait for definitive exit, retire the Native job and verify all workers have exited and both locks are free. Only then restore the single matching legacy job from the snapshot after checking the mount state. Stop on uncertainty. A copied plist, the old Observe app or an empty mount directory alone cannot establish ownership.

[Current acceptance record](native-release-checkpoint.md)
