<p align="center"><img src="docs/images/icon.png" width="104" alt=""></p>
<h1 align="center">LazyMount</h1>
<p align="center"><strong>先连接 NAS，再挂载镜像。断开云盘前，先看上传是否完成。</strong><br>
在 macOS 菜单栏统一管理 SMB 共享、APFS 磁盘镜像和 Rclone 云盘。</p>

<p align="center">
  <a href="https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.1.1"><img src="https://img.shields.io/badge/macOS_13%2B-v4.1.1-117D78?logo=apple" alt="LazyMount 4.1.1 for macOS 13 and later"></a>
  <a href="https://github.com/yuanweize/LazyMount-Mac/actions/workflows/native-swift.yml"><img src="https://github.com/yuanweize/LazyMount-Mac/actions/workflows/native-swift.yml/badge.svg?branch=main" alt="Native Swift CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-48648C" alt="MIT license"></a>
</p>
<p align="center">
  <strong>下载 4.1.1</strong>　<a href="https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.1.1/LazyMount-4.1.1-arm64.zip"><strong>Apple silicon</strong></a>　·　<a href="https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.1.1/LazyMount-4.1.1-x86_64.zip"><strong>Intel</strong></a>　·　<a href="https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.1.1/SHA256SUMS">SHA256SUMS</a>
</p>
<p align="center"><a href="README.md">English</a> · <a href="#快速开始">安装</a> · <a href="docs/guide.zh-CN.md#迁移与升级">升级</a> · <a href="docs/guide.zh-CN.md">使用指南</a> · <a href="docs/engineering/native-runtime.md">技术架构</a> · <a href="CONTRIBUTING.md">参与贡献</a></p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/zh-manager-dark.png">
  <img src="docs/images/zh-manager-light.png" width="100%" alt="存储管理器展示三个卷的容量和读取状态，Team Cloud 的琥珀色问号表示写回队列未知。">
</picture>
<p align="center"><sub>存储管理器 · 示例连接　·　<a href="docs/images/zh-manager-light.png">浅色</a>　·　<a href="docs/images/zh-manager-dark.png">深色</a></sub></p>

## 目录还在，NAS 连上了吗？

从外面回到工作室，唤醒 Mac，照片库的挂载目录还在。此时打开磁盘镜像，怎么确定底下连着的还是原来那台 NAS？

登录时自动连接一次共享，只能解决开机时的问题。LazyMount 记得**哪个卷依赖哪块存储**。网络或磁盘发生变化时，它会重新核对挂载来源和读取状态，再决定接下来可以做什么。

<img align="right" width="342" src="docs/images/zh-quick-dark.png" alt="菜单栏中，Media Archive 缩进显示在 Project Share 下方，Team Cloud 独立显示">

### 打开 Finder 前，先看一眼菜单栏

**Project Share** 最先连接。LazyMount 核对 SMB 来源、文件系统身份和读取结果。遇到短暂的网络故障，会在限定次数内自动重试。

**Media Archive** 等待共享就绪。挂载镜像时还会核对镜像路径、底层设备和 APFS 卷 UUID。

**Team Cloud** 可以独立恢复。4.1 会将可读但无法核实上传队列的云盘标记为降级。打开“传输”即可查看队列、上传和错误。

在“恢复”中查看最近错误、重试时间和依赖卷状态。“刷新”检查所有连接，“重试”请求挂载离线卷，“重新连接”请求按正常流程重新挂载。“安全”可以单独检查当前版本后台进程的钥匙串访问权限。

<br clear="right">

### 沿箭头挂载，逆着箭头断开

<p align="center"><a href="docs/images/zh-topology-dark.png"><img width="780" src="docs/images/zh-topology-dark.png" alt="存储拓扑从 Project Share 指向 Media Archive，Team Cloud 不依赖它们"></a></p>

准备关闭 NAS 时，先暂停自动挂载、关闭照片库，再断开 **Media Archive**。只要镜像仍在使用共享，LazyMount 就会阻止断开 **Project Share**。独立的云盘可以继续在线。

| 存储 | LazyMount 的检查 | 使用建议 |
| --- | --- | --- |
| **SMB** · NetFS | 共享身份、读取权限和对应的钥匙串凭据 | 即使 Finder 已连接，也要单独验证后台访问。 |
| **APFS** · DiskImages2 | 镜像位置、底层文件系统、卷身份与可用容量 | 可写镜像只允许放在已验证的本地 APFS 或已配置的原生 SMB 共享上，且必须独占访问。 |
| **Rclone** · 独立安装 | 进程与 VFS 身份、待写入文件、上传和错误 | 保留原缓存，重要文件应直接从远端回读核实。 |

> **可读取 · 队列未知**表示当前可以打开文件，但无法确认是否还有写入等待完成。此时 LazyMount 会禁止断开。请保留缓存，按[排查指南](docs/guide.zh-CN.md#日常使用与排查)检查传输状态。

## 快速开始

**已经在用 LazyMount？** 请保留原签名和唯一的后台服务，先阅读[迁移与升级](docs/guide.zh-CN.md#迁移与升级)。切勿用公开 ZIP 覆盖正在运行的 Active 安装。

1. **选择芯片版本。** 下载 [4.1.1 安装包与校验和](https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.1.1)。运行 `shasum -a 256 LazyMount-4.1.1-*.zip`，按文件名核对完整摘要。
2. **从观察模式开始。** 在全新账户中将应用解压到 `~/Applications`。打开“存储管理器 → 设置 → 通用”中的存储设置向导，启用后台服务，按系统提示批准登录项。
3. **从一个连接开始。** 先核实共享，再添加依赖它的镜像。确认有独立备份且没有其他程序接管这些卷。[4.1](docs/releases/4.1.0.md) 首次激活后默认维护已启用自动连接的卷。暂停维护后仍会监测状态，不再发起新的自动连接和恢复。

**最低部署目标为 macOS 13。** 两款 ZIP 均采用 ad hoc 签名，未经 Developer ID 签名和 Apple 公证。若系统阻止启动，请保留 Gatekeeper，使用可信源码[自行构建](native/README.md)。磁盘镜像与挂载驱动的能力取决于系统。Rclone 需要单独安装并配置远端。详见[兼容性与验证范围](docs/engineering/native-runtime.md#configuration-and-support)。

**九种界面语言** · 简体中文、繁體中文、English、Čeština、Deutsch、Español、Français、日本語、한국어

## 在内网 NAS 上开发

把工程迁移到 SMB 托管的 APFS 镜像后，**56/56** 个仓库通过 Git 状态与对象连通性检查。实盘复测通过 32 MiB 写入与回读；首次暂存和克隆仍明显慢于 SSD。编译缓存、数据库优先留本地，断联与备份另行验收。[完整实测与使用建议](docs/engineering/lan-development-volume.zh-CN.md)。

## 退出菜单栏，后台仍在管理存储

SwiftUI 界面和命令行工具 `lazymountctl` 通过本地套接字连接同一个用户级 Swift 服务。服务在执行前记录操作，把可能阻塞的读写交给按需启动的工作进程。操作中断后，服务会重新核实卷的实际状态。一个卷需要人工检查时，无关的卷仍可继续工作。

在一台 Apple 芯片 Mac 上，三次短时状态轮询期间，后台服务的物理内存占用为 **5.14–5.22 MiB**。[Build 17 实测记录](docs/engineering/native-release-checkpoint.md#installed-baseline--build-17--2026-12-13)仅反映轻负载下的服务开销，不含图形界面、工作进程和 Rclone。

[架构图与技术决策](docs/engineering/native-runtime.md#architecture) · [从源码构建](native/README.md) · [工程历史](docs/engineering/native-implementation-handoff.md) · [发行验证记录](docs/engineering/native-release-checkpoint.md)

## 参与 LazyMount

遇到特殊的挂载组合？欢迎[提交问题](https://github.com/yuanweize/LazyMount-Mac/issues/new/choose)，附上 macOS 版本、芯片型号和虚构的挂载顺序示例。也欢迎[校对翻译](CONTRIBUTING.md#review-a-translation)或改进安装说明。请勿公开真实卷截图、私人路径或凭据。

[使用指南](docs/guide.zh-CN.md) · [常见问题](docs/guide.zh-CN.md#日常使用与排查) · [更新记录](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md) · [安全报告](SECURITY.md) · [MIT](LICENSE) · [第三方许可与源码](THIRD_PARTY.md)
