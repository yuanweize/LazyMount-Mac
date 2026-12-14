<p align="center"><img src="docs/images/icon.png" width="100" alt=""></p>
<h1 align="center">LazyMount</h1>
<p align="center"><strong>Mount in dependency order. Check pending writes before you disconnect.</strong><br>
A native macOS menu bar app for SMB shares, APFS disk images and Rclone drives.</p>
<p align="center">
  <a href="https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.0.0-preview.1"><img alt="4.0 Preview 1" src="https://img.shields.io/badge/4.0-Preview%201-147D79"></a>
  <a href="https://github.com/yuanweize/LazyMount-Mac/actions/workflows/native-swift.yml"><img alt="Native Swift CI" src="https://github.com/yuanweize/LazyMount-Mac/actions/workflows/native-swift.yml/badge.svg?branch=main"></a>
  <a href="LICENSE"><img alt="MIT" src="https://img.shields.io/badge/license-MIT-44576B"></a>
</p>
<p align="center"><a href="README_CN.md">简体中文</a> · <a href="https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.0.0-preview.1">Download</a> · <a href="docs/index.md">User guide</a> · <a href="docs/engineering/native-runtime.md">Architecture</a> · <a href="CONTRIBUTING.md">Contribute</a></p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/manager-dark.png">
  <img src="docs/images/manager-light.png" alt="All three drives passed their read checks. Team Cloud still has an amber question mark for its unknown write queue." width="100%">
</picture>

## When one drive lives on another

Your media library sits inside an APFS disk image on a NAS. After your Mac wakes up, the old mount folder may still exist while the NAS is unreachable. Opening the image by path alone could target the wrong storage.

LazyMount verifies **Project Share** before attaching **Media Archive**. When you disconnect, it checks the reverse order and keeps the share attached while the image depends on it. A separate drive like **Team Cloud** can recover independently.

| <img src="docs/images/quick-dark.png" width="345" alt="Menu panel with a nested volume and its parent"> | <img src="docs/images/topology-dark.png" width="610" alt="Topology connects Project Share to Media Archive, with Team Cloud on its own branch"> |
| --- | --- |
| **At your desk** · Check a read, open Finder or inspect available actions. | **Before maintenance** · Follow the arrow from the backing share to the image. Close files and disconnect the image first. |

These are real SwiftUI views captured with fictional connections. [Light](docs/images/manager-light.png) · [Dark](docs/images/manager-dark.png)

### What gets checked

| When you… | LazyMount checks… |
| --- | --- |
| Return to the office | SMB source and filesystem identity, then read access. NetFS uses scoped Keychain credentials. Verify background access separately. |
| Open a sparsebundle | The backing path, physical store and APFS UUID. Writable images need exclusive access on verified local APFS or configured native SMB storage. |
| Finish a cloud upload | Rclone process and VFS identity, queued writes, active uploads and errors. **Readable · Queue unknown** means keep the cache intact and investigate in Transfers. Verify important files at the remote. |
| Lose a connection | Network and disk events trigger checks. Temporary transport failures get bounded retries. Identity mismatches, busy volumes and unresolved writes block unsafe actions. |

## Try 4.0 Preview 1

[Apple silicon · arm64](https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.0.0-preview.1/LazyMount-4.0.0-preview.1-arm64.zip)　·　[Intel · x86_64](https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.0.0-preview.1/LazyMount-4.0.0-preview.1-x86_64.zip)　·　[SHA256SUMS](https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.0.0-preview.1/SHA256SUMS)

**Build 18 is an ad hoc signed developer preview without Developer ID or notarization.** macOS may block launch. Keep Gatekeeper enabled and use a [trusted local build](native/README.md) if needed. **Already running LazyMount?** Keep your signed app and follow the [upgrade guide](docs/index.md#migrate-or-upgrade). Never install a public ZIP over an active service.

1. On a fresh account, download one ZIP and compare `shasum -a 256 LazyMount-*.zip` with the matching entry in SHA256SUMS. Unpack the app into `~/Applications`.
2. Open **Storage Manager → Settings → General → Set Up Storage**. Enable the background service, approve it in Login Items if asked and start in observation mode.
3. Add a share and check its identity before adding a dependent image. Confirm there is no other storage manager controlling these volumes. Native management starts paused. Review connections before resuming automation.

**Compatibility** · macOS 13 deployment target. DiskImages2 and filesystem support vary by system. Rclone needs a separate executable, a configured remote and any driver required by your mount mode. Writable APFS images on Rclone are blocked. Hosted Intel CI covers build and isolated tests. Intel desktop and storage acceptance is pending.

**Languages** · English, 简体中文, 繁體中文, Čeština, Deutsch, Español, Français, 日本語, 한국어. [Help review translations](CONTRIBUTING.md).

## A small service behind the menu

SwiftUI and the CLI talk to one per-user Swift runtime over a local socket. It records intent in a journal and delegates blocking filesystem calls to workers. Quitting the menu leaves the service running. After an interruption, the runtime checks the actual mount before resolving an operation.

| Installed Build 17 · Apple silicon | Observed range across three 90–180 second windows |
| --- | --- |
| Runtime physical footprint | 5.14–5.22 MiB |
| Runtime CPU, one core | 0.0007–0.0011% |
| Local status request, p95 per window | 0.699–6.392 ms |

These [short status-polling samples](docs/engineering/build-17.json) exclude the GUI, workers and Rclone from runtime cost. They describe one earlier installation. [Build 18 verification and remaining tests](docs/engineering/native-release-checkpoint.md) are tracked separately.

## Explore the project

- **Using LazyMount** · [Setup and removal](docs/index.md) · [Troubleshooting](docs/index.md#faq) · [Compatibility](docs/engineering/native-runtime.md#configuration-and-support)
- **Developing** · [Build and test](native/README.md) · [Architecture and decisions](docs/engineering/native-runtime.md) · [Engineering history](docs/engineering/native-implementation-handoff.md) · [Contribute](CONTRIBUTING.md)
- **Releases** · [Changelog](CHANGELOG.md) · [Security](SECURITY.md) · [MIT](LICENSE) · [Third-party licenses and sources](THIRD_PARTY.md)
