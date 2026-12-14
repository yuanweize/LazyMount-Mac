<p align="center"><img src="docs/images/icon.png" width="100" alt=""></p>
<h1 align="center">LazyMount</h1>
<p align="center"><strong>在 macOS 菜单栏按依赖顺序挂载存储，断开前检查写回状态。</strong><br>
原生 Swift 应用，管理 SMB 共享、APFS 镜像与 Rclone 云盘。</p>
<p align="center">
  <a href="https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.0.0-preview.1"><img alt="4.0 Preview 1" src="https://img.shields.io/badge/4.0-Preview%201-147D79"></a>
  <a href="https://github.com/yuanweize/LazyMount-Mac/actions/workflows/native-swift.yml"><img alt="Native Swift CI" src="https://github.com/yuanweize/LazyMount-Mac/actions/workflows/native-swift.yml/badge.svg?branch=main"></a>
  <a href="LICENSE"><img alt="MIT" src="https://img.shields.io/badge/license-MIT-44576B"></a>
</p>
<p align="center"><a href="README.md">English</a> · <a href="https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.0.0-preview.1">下载与版本说明</a> · <a href="docs/index.md">使用指南</a> · <a href="docs/engineering/native-runtime.md">架构</a> · <a href="CONTRIBUTING.md">参与贡献</a></p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/zh-manager-dark.png">
  <img src="docs/images/zh-manager-light.png" alt="三个卷均已验证读取，Team Cloud 的写回队列仍显示琥珀色问号。" width="100%">
</picture>

## 当一个卷依赖另一个卷

假设你的媒体库放在 NAS 上的 APFS 镜像里。Mac 唤醒后，原来的挂载目录可能还在，共享却没有恢复。只看目录是否存在，无法确定打开的是原来那块存储。

LazyMount 先核对 **Project Share**，再挂载其中的 **Media Archive**。断开时顺序相反。只要镜像还依赖共享，LazyMount 就会阻止断开共享。独立的 **Team Cloud** 可以单独恢复。

| <img src="docs/images/zh-quick-dark.png" width="345" alt="菜单栏快捷面板中，镜像缩进显示在共享下方"> | <img src="docs/images/zh-topology-dark.png" width="610" alt="拓扑箭头从 Project Share 指向 Media Archive，Team Cloud 独立显示"> |
| --- | --- |
| **日常使用** · 确认能否读取，在 Finder 打开卷，查看可用操作。 | **停机维护** · 沿箭头检查依赖，关闭占用文件的程序，先断开镜像，再断开共享。 |

截图取自实际 SwiftUI 界面，连接和容量均为演示数据。[浅色界面](docs/images/zh-manager-light.png) · [深色界面](docs/images/zh-manager-dark.png)

### 自动挂载前后，LazyMount 会检查什么？

| 使用场景 | 检查与处理 |
| --- | --- |
| 回到办公室 | 通过 NetFS 连接 SMB，核对共享来源、文件系统身份和读取结果。钥匙串凭据按连接匹配，后台访问需单独验证。 |
| 打开稀疏磁盘镜像 | 核对镜像路径、底层设备和 APFS 卷 UUID。可写镜像仅支持已核实的本地 APFS 或配置了依赖的原生 SMB 共享，且必须独占访问。 |
| 云盘刚写完文件 | 核对 Rclone 进程和 VFS，查看排队写入、上传和错误。看到**可读取 · 队列未知**时，请保留缓存，到“传输”页排查。重要文件应到远端回读核实。 |
| 网络中断后恢复 | 监听网络和磁盘事件，对暂时的连接失败进行有限次重试。身份不符、卷被占用或写回未确认时，阻止不安全的操作。 |

## 试用 4.0 预览版 1

[Apple silicon · arm64](https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.0.0-preview.1/LazyMount-4.0.0-preview.1-arm64.zip)　·　[Intel · x86_64](https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.0.0-preview.1/LazyMount-4.0.0-preview.1-x86_64.zip)　·　[SHA256SUMS](https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.0.0-preview.1/SHA256SUMS)

**Build 18 使用 ad hoc 临时签名，没有 Developer ID 签名和 Apple 公证。** macOS 可能阻止打开。请保留 Gatekeeper，必要时使用自己的可信签名[从源码构建](native/README.md)。**已启用原生管理的用户请保留原签名和唯一后台服务，切勿用公开 ZIP 覆盖安装或重新迁移。** 参阅[升级说明](docs/index.md#migrate-or-upgrade)。

1. 使用全新账户，下载对应架构的 ZIP 和 SHA256SUMS。运行 `shasum -a 256 LazyMount-*.zip`，按文件名核对完整摘要，再解压到 `~/Applications`。
2. 打开“存储管理 → 设置 → 通用”中的存储设置向导。启用后台服务，按提示在系统登录项中批准，先进入观察模式。
3. 添加共享并核对身份，再添加依赖它的镜像。确认没有其他程序管理这些卷后，才启用原生存储管理。首次激活默认暂停，逐项确认后再恢复自动挂载。

**兼容性** · 最低部署目标为 macOS 13。磁盘镜像及文件系统能力取决于系统环境。Rclone 需单独安装并配置远端，部分挂载方式还需要驱动。禁止将可写 APFS 镜像放在 Rclone 上。Intel 的桌面和真实存储验收仍待完成。

**界面语言** · 简体中文、繁體中文、English、Čeština、Deutsch、Español、Français、日本語、한국어。欢迎[参与翻译校对](CONTRIBUTING.md)。

## 菜单退出后，后台如何运行？

SwiftUI 界面和命令行通过本地套接字连接到同一个用户级 Swift 服务。服务记录操作意图，把可能阻塞的文件系统调用交给独立工作进程。退出菜单不会停止后台服务。操作中断后，服务会重新核实卷的实际状态。

| Apple 芯片实机 · 已安装的 Build 17 | 三次 90 至 180 秒采样的范围 |
| --- | --- |
| 后台服务物理内存占用 | 5.14–5.22 MiB |
| 后台服务单核 CPU 占用 | 0.0007–0.0011% |
| 本地状态请求延迟，各窗口 P95 | 0.699–6.392 毫秒 |

[原始采样数据](docs/engineering/build-17.json)来自一台 Mac 短时轮询状态的记录。后台服务的统计不含界面、工作进程及 Rclone。公开 Build 18 的[验证记录与待验收项目](docs/engineering/native-release-checkpoint.md)单独列出。

## 继续了解

- **使用** · [安装与卸载](docs/index.md) · [常见问题](docs/index.md#faq) · [兼容性](docs/engineering/native-runtime.md#configuration-and-support)
- **开发** · [构建与测试](native/README.md) · [架构决策](docs/engineering/native-runtime.md) · [工程历史](docs/engineering/native-implementation-handoff.md) · [参与贡献](CONTRIBUTING.md)
- **发行** · [更新记录](CHANGELOG.md) · [安全报告](SECURITY.md) · [MIT](LICENSE) · [第三方许可与源码](THIRD_PARTY.md)
