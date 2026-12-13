<p align="center"><img src="docs/images/icon.png" width="104" alt=""></p>
<h1 align="center">LazyMount</h1>
<p align="center">Manage network shares, disk images and cloud drives from the macOS menu bar.</p>
<p align="center"><a href="README_CN.md">简体中文</a> · <a href="https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.0.0-preview.1">4.0 Preview 1</a> · <a href="docs/index.md">User guide</a> · <a href="native/README.md">Build & test</a> · <a href="CHANGELOG.md">Changelog</a></p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/manager-dark.png">
  <img src="docs/images/manager-light.png" alt="Storage Manager shows verified reads, free space and write-back visibility for three example volumes.">
</picture>

## One view of your storage

An APFS image on a NAS depends on the share staying mounted. LazyMount tracks that relationship, checks the backing share first and blocks an unsafe disconnect. The native background service keeps working when you quit the menu app.

| <img src="docs/images/quick-dark.png" width="340" alt="Menu bar panel with per-volume controls"> | <img src="docs/images/topology-dark.png" width="580" alt="Topology links a share to its dependent image"> |
| --- | --- |
| **Quick controls** · Check reads, reveal a volume in Finder and inspect available actions. | **Topology** · Trace a volume to its backing storage before making a change. |

The screenshots come from the SwiftUI views with synthetic connections. Window materials vary with the desktop and accessibility settings.

- **SMB** uses NetFS and Keychain references. Background authentication has a separate verification step.
- **APFS** checks the image path, physical store and volume UUID. Writable images need exclusive access and supported local or SMB backing.
- **Rclone** uses a separately installed binary. The Transfers view distinguishes a verified read from an unknown write-back queue.
- **Diagnostics** show activity and blocked operations. Benchmark reads a file you select and reports a digest.

## Try Preview 1

**Build 17 is a developer preview.** The ZIPs are ad hoc signed and unnotarized. macOS may block them. Build locally with your own trusted identity if needed. Never replace an active signed installation with a public ZIP.

1. Choose [Apple silicon](https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.0.0-preview.1/LazyMount-4.0.0-preview.1-arm64.zip) or [Intel](https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.0.0-preview.1/LazyMount-4.0.0-preview.1-x86_64.zip) and verify the [checksums](https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.0.0-preview.1/SHA256SUMS). The deployment target is macOS 13. Features depend on host capabilities.
2. On a fresh account, place LazyMount.app in `~/Applications`, open it and choose **Settings → General → Set Up Storage**. Start in observation mode.
3. Review the [setup, upgrade and removal guide](docs/index.md) before enabling automatic mounting. Earlier installations need a migration review.

[Release evidence](docs/engineering/native-release-checkpoint.md) · [Architecture & decisions](docs/engineering/native-runtime.md) · [Engineering history](docs/engineering/native-implementation-handoff.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT](LICENSE) · [Third-party notices](THIRD_PARTY.md)
