<p align="center"><img src="docs/images/icon.png" width="104" alt=""></p>
<h1 align="center">LazyMount</h1>
<p align="center"><strong>Your NAS first. Your disk image next. Your uploads checked before you disconnect.</strong><br>
A native macOS menu bar app for SMB shares, APFS disk images and Rclone drives.</p>

<p align="center">
  <a href="https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.1.1"><img src="https://img.shields.io/badge/macOS_13%2B-v4.1.1-117D78?logo=apple" alt="LazyMount 4.1.1 for macOS 13 and later"></a>
  <a href="https://github.com/yuanweize/LazyMount-Mac/actions/workflows/native-swift.yml"><img src="https://github.com/yuanweize/LazyMount-Mac/actions/workflows/native-swift.yml/badge.svg?branch=main" alt="Native Swift CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-48648C" alt="MIT license"></a>
</p>
<p align="center">
  <strong>Download 4.1.1</strong>　<a href="https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.1.1/LazyMount-4.1.1-arm64.zip"><strong>Apple silicon</strong></a>　·　<a href="https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.1.1/LazyMount-4.1.1-x86_64.zip"><strong>Intel</strong></a>　·　<a href="https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.1.1/SHA256SUMS">SHA256SUMS</a>
</p>
<p align="center"><a href="README_CN.md">简体中文</a> · <a href="#get-started">Install</a> · <a href="docs/index.md#migrate-or-upgrade">Upgrade</a> · <a href="docs/index.md">Guide</a> · <a href="docs/engineering/native-runtime.md">Architecture</a> · <a href="CONTRIBUTING.md">Contribute</a></p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/manager-dark.png">
  <img src="docs/images/manager-light.png" width="100%" alt="Storage Manager shows capacity and verified reads for three volumes. Team Cloud has an amber warning for its unknown write queue.">
</picture>
<p align="center"><sub>Storage Manager with example connections　·　<a href="docs/images/manager-light.png">Light</a>　·　<a href="docs/images/manager-dark.png">Dark</a></sub></p>

## When a folder comes back before the NAS

You open your Mac after a train ride. The folder where you mounted your studio NAS is still there. Is it the same share? Can you open the photo library inside its disk image?

A login item can reopen a share. LazyMount remembers **which volume depends on which**, checks what actually mounted and reacts when the network or disks change.

<img align="right" width="342" src="docs/images/quick-dark.png" alt="Menu bar panel with Media Archive nested under Project Share and Team Cloud on its own row">

### A glance before you open Finder

**Project Share** comes first. LazyMount checks the SMB source, filesystem identity and read access. A temporary connection failure gets a limited number of retries.

**Media Archive** waits for its share. LazyMount checks the backing path, physical store and APFS volume UUID before making the image available.

**Team Cloud** can recover independently. LazyMount 4.1 marks a readable drive with an unknown queue as degraded. Open **Transfers** to see what is still waiting.

In [Build 29](docs/releases/4.1.0.md), open **Recovery** for the last recorded error, the next scheduled attempt and the status of each dependency. **Refresh** checks all connections. **Retry** requests a mount for an absent volume. **Reconnect** requests a normal remount through the same safety checks as the command line. **Security** checks this build’s worker access to Keychain separately from the live service and network connection.

<br clear="right">

### Follow the arrow to connect. Reverse it to disconnect.

<p align="center"><a href="docs/images/topology-dark.png"><img width="780" src="docs/images/topology-dark.png" alt="Topology shows Project Share backing Media Archive, with an independent Team Cloud drive"></a></p>

Before shutting down the NAS, pause automation and close the library. Disconnect **Media Archive** first. LazyMount blocks removal of **Project Share** while a dependent volume remains attached. The cloud drive can stay online.

| Storage | What LazyMount checks | What you control |
| --- | --- | --- |
| **SMB** · NetFS | Share identity, read access and scoped Keychain credentials | Verify background access separately from Finder. |
| **APFS** · DiskImages2 | Image location, backing filesystem, volume identity and available space | Use verified local APFS or a configured native SMB share. Give writable images one writer. |
| **Rclone** · external | Process and VFS identity, queued writes, uploads and errors | Keep the original cache. Verify important files directly at the remote. |

> **Readable · Queue unknown** means files can be opened while pending writes remain unconfirmed. LazyMount withholds the disconnect action. Leave the cache intact and check [Transfers and recovery](docs/index.md#faq).

## Get started

**Already running LazyMount?** Keep your signing identity and existing service. [Follow the upgrade guide](docs/index.md#migrate-or-upgrade) before replacing anything. Never install a public ZIP over an Active installation.

1. **Choose your Mac.** Download the [4.1.1 ZIP and checksums](https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.1.1). Run `shasum -a 256 LazyMount-4.1.1-*.zip` and compare the full digest for your filename.
2. **Start in Observe mode.** On a fresh account, unpack into `~/Applications`. Open **Storage Manager → Settings → General → Set Up Storage**. Enable the background service and approve it in Login Items if prompted.
3. **Add one connection.** Verify the share before adding an image. Confirm you have a backup and no competing manager. In [4.1](docs/releases/4.1.0.md), new activations maintain enabled automatic connections by default. Pause maintenance to keep monitoring without starting new recovery operations.

**macOS 13 deployment target** · Both ZIPs are ad hoc signed without Developer ID or Apple notarization. Gatekeeper may block launch. Keep it enabled and use a [trusted local build](native/README.md) if needed. DiskImages2 and driver support vary by Mac. Rclone requires a separate executable and configured remote. Check [compatibility](docs/engineering/native-runtime.md#configuration-and-support) for filesystem and Intel coverage.

**Nine languages** · English, 简体中文, 繁體中文, Čeština, Deutsch, Español, Français, 日本語, 한국어

## Develop on a LAN NAS

One LAN setup passed Git status and object-connectivity checks for **56/56 repositories** after moving to an SMB-backed APFS image. A follow-up verified a 32 MiB write-and-readback; staging and clone still took materially longer than on SSD. Keep caches and database files local, and verify recovery separately. [Measured results and practical setup](docs/engineering/lan-development-volume.md).

## One Swift service behind the menu

Quit the menu and your mounts stay managed. SwiftUI and `lazymountctl` share one per-user service over a local socket. It records operations before starting them, hands blocking work to short-lived workers and checks the actual volume after an interruption. Unrelated drives can keep working while an uncertain operation waits for review.

**5.14–5.22 MiB** of runtime physical memory during three short status-polling samples on one Apple silicon Mac. These [Build 17 measurements](docs/engineering/native-release-checkpoint.md#installed-baseline--build-17--2026-12-13) exclude the UI, workers and Rclone. They describe the background service under light use.

[Architecture diagram and decisions](docs/engineering/native-runtime.md#architecture) · [Build from source](native/README.md) · [Engineering history](docs/engineering/native-implementation-handoff.md) · [Release verification](docs/engineering/native-release-checkpoint.md)

## Help improve LazyMount

Found a setup that needs a closer look? [Open an issue](https://github.com/yuanweize/LazyMount-Mac/issues/new/choose) with the macOS version, CPU and a fictional example of the mount order. A [translation review](CONTRIBUTING.md#review-a-translation) or a clearer setup step is welcome too. Please keep credentials, personal paths and real storage screenshots private.

[User guide](docs/index.md) · [FAQ](docs/index.md#faq) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT](LICENSE) · [Third-party licenses and sources](THIRD_PARTY.md)
