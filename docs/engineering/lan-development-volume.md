# A development volume on a LAN NAS

[简体中文](lan-development-volume.zh-CN.md) · [User guide](../index.md) · [Release verification](native-release-checkpoint.md)

**What this demonstrated:** on one Apple silicon Mac, an APFS disk image hosted on an SMB share was usable for everyday Git work over a local network. Initial staging and repository copies were slower than the internal SSD. A transient interruption was observed, so this is not a claim that a network volume behaves like an internal disk under failure.

```text
Mac → native SMB share on the LAN → one writable APFS disk image → development checkout
```

LazyMount manages the dependency order and can reconcile a connection after interruption. APFS supplies the filesystem seen by the applications. Neither substitutes for the network, the NAS, or a separately restorable backup.

## Observations

| Evidence | Result | Scope |
| --- | --- | --- |
| Real repositories, post-migration | **56/56** top-level repositories passed Git status and object-connectivity checks | Also spot-checked two linked worktrees and one SDK submodule. This was not an exhaustive byte comparison of the development tree. |
| A transient SMB interruption | The path became unavailable, then the share and its dependent volume became accessible again without a manual remount | Single observed incident; no instrumented recovery duration, server-side root cause, or in-flight write-survival test. |
| Follow-up path audit | Two linked worktrees still had old absolute pointers; the affected pairs were repaired and their status and HEAD were unchanged | A compatibility symlink alone does not repair registered Git worktrees. |
| Not covered by this case study | Physical sleep/wake, reboot/login, NAS restart under load, competing image writers and independent backup restore | Validate separately before depending on those cases. The Rclone queue and prior isolated recovery tests aren't results for this SMB-backed development volume. |

## Live recheck · 2026-12-21 · 4.1.1 Build 30

The installed Apple silicon service on macOS 27.0.1 was **Active**, automatic maintenance on, 3/3 healthy, no operations in flight. Disk-image metadata mapped the development directory to the attached APFS image, and Apple's SMB client identified its backing volume as SMB 3. This was the locally signed installation, not an exercise of a newly downloaded build.

- **Repository sweep:** 56/56 tracked status queries, 56/56 Git connectivity checks, 56/56 worktree list queries. Seven repositories had tracked changes; fifteen registered worktree paths no longer existed. No existing worktree was found on the other device during this pass. No code, index, worktree registration or existing project file was changed.
- **Journal, not an uptime statistic:** the retained same-volume sequence shows an automatic normal remount reporting `ordinaryReleaseFailed` (`invalidArgument`), then an automatic mount verified **43.217 seconds** later. The event interval is **not** outage duration and says nothing about writes in flight. The bounded journal retained transport errors, so Active/healthy now is not proof of continuous availability. No interruption was deliberately injected.
- **File check:** both filesystems passed exclusive create rejection and 32 MiB write, file fsync, rename and SHA-256 reopen/readback. This is a client-side round trip, not confirmed remote write-back under sudden power loss. LazyMount reported NAS/APFS client write/read evidence separately from unknown remote write-back.
- **Git fixture:** compared an identical 2,000-file synthetic workload on the SSD and mounted image, using the included script. Only the status and switch rows are medians. The same bytes were read back, and the disposable clone's HEAD and full Git fsck verified. Warm reads are cache-sensitive. No existing repository or GitHub network transport was benchmarked.

| Operation | Internal SSD | SMB-backed APFS |
| --- | ---: | ---: |
| 32 MiB write + file fsync + rename | 26.94 | 28.75 |
| 32 MiB warm read + SHA-256 | 15.08 | 12.33 |
| Initial staging, 2,000 files | 618.88 | 1,787.26 |
| Commit staged files | 34.94 | 37.65 |
| Stage 500 modified files | 209.92 | 635.04 |
| Status (5 runs, median) | 40.50 | 21.32 |
| Switch with ~500 changed files (4 runs, median) | 61.90 | 241.47 |
| Local clone, Git transport / no hard links | 167.17 | 674.94 |
| Full fsck of the disposable clone | 27.11 | 27.13 |

Times in milliseconds. In this repeat the first add was **2.9×** slower, the branch switch **3.9×** slower, and the clone **4.0×** slower on the NAS-backed image. These are sample ratios, not expected throughput. [Anonymized machine-readable results](lan-development-volume-2026-12-21.json).

## Earlier migration baseline: same 2,000 files, two disposable repositories

Single LAN setup, December 2026. Values are wall-clock times in the recorded run, rounded to milliseconds. Only rows marked “median” are sample medians. These are synthetic workload observations, not a cross-Mac or cross-NAS benchmark.

| Operation | Internal SSD | SMB-backed APFS |
| --- | ---: | ---: |
| Initial `git add`, 2,000 files | 636 ms | 5,542 ms |
| Commit staged files | 30 ms | 30 ms |
| Stage 500 modified files | 163 ms | 424 ms |
| Branch switch, median | 84 ms | 89 ms |
| Status, median | 16 ms | 8 ms |
| Diff, median | 44 ms | 44 ms |
| Log, median | 5 ms | 6 ms |
| Local clone | 406 ms | 2,911 ms |
| Git integrity check | 79 ms | 88 ms |

The first stage was about **8.7×** slower and local clone about **7.2×** slower on this setup. Treat millisecond-scale differences such as 8 versus 16 ms as cache and run-to-run effects, not evidence that NAS storage is intrinsically faster. In separate real checkouts with many files, initial scans ranged from about **0.38–9.34 s** across six samples, compared with **0.039–0.600 s** on the immediate repeat. They are cache-sensitive observations, not a controlled cold-cache test. The benchmark did not exercise GitHub transport.

## What to put on which disk

| Use the LAN development volume for | Prefer the internal SSD for |
| --- | --- |
| Source checkouts, ordinary editing and commits, large reference files and archives | Build trees, package caches, running databases, VM disks and workloads that churn tens of thousands of small files |
| A single writer with an independent, verified backup | Jobs that must survive a disconnected laptop or require stable low latency |

1. Keep a single owner of the writable image. If the mount is missing, **do not create a replacement checkout at the old mount path**. Check LazyMount's Recovery view and confirm both the backing share and APFS volume identity first.
2. After moving a checkout with linked worktrees, check `git worktree list --porcelain` and the real paths surfaced by `git rev-parse` before using `git worktree repair` on confirmed affected pairs. Keep uncommitted changes and ignored files in the migration plan.
3. Before planned network or NAS maintenance, stop writers first: editors, builds, Git operations and database or VM processes. Close the image before disconnecting its parent share. After an unexpected interruption, confirm the correct volume returned and verify application state before resuming.
4. Keep an independent backup that you have restored to a different location. Git object checks do not protect untracked work, local databases, pending writes or the mounted image itself.

## Repeat the attached-volume smoke test

Run this only while the intended image is mounted and the backup is current. The script creates disposable directories, writes a 32 MiB payload, calls file `fsync`, renames it and verifies a reopen/readback digest. It also checks exclusive creation and exercises Git on the two locations. It uses no remount, NAS restart, existing checkout or credentials.

```sh
python3 docs/engineering/development-volume-smoke.py \
  --local /private/tmp \
  --mounted "/Volumes/YourDevelopmentVolume"
```

The current script is a **repeatable follow-up protocol**, not the exact runner of the historical table. It compares a new attached-volume session and records warm readback; it does not prove a remote flush survived loss of power. Do not retry a failing or hung mounted-volume test until the storage identity and writer state are clear.
