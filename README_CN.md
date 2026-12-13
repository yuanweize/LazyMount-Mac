<p align="center"><img src="docs/images/icon.png" width="104" alt=""></p>
<h1 align="center">LazyMount</h1>
<p align="center">在 macOS 菜单栏管理网络共享、磁盘镜像和云盘。</p>
<p align="center"><a href="README.md">English</a> · <a href="https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.0.0-preview.1">下载 4.0 预览版</a> · <a href="native/README.md">构建与测试</a> · <a href="CHANGELOG.md">更新记录</a></p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/manager-dark.png">
  <img src="docs/images/manager-light.png" alt="管理窗口展示三个示例卷的读取结果、可用容量和写回状态">
</picture>

## 看清每个卷的状态和依赖

如果 APFS 镜像放在 NAS 上，断开共享前需要先安全卸载镜像。LazyMount 会先检查底层共享，阻止不安全的断开操作。退出菜单栏界面后，原生后台服务仍会运行。

| <img src="docs/images/quick-dark.png" width="340" alt="菜单栏快捷操作"> | <img src="docs/images/topology-dark.png" width="580" alt="共享与镜像之间的依赖关系"> |
| --- | --- |
| **快捷面板** · 检查读取状态，在 Finder 中打开卷。 | **存储拓扑** · 查看镜像依赖的共享和独立云盘。 |

截图来自使用虚构连接的真实 SwiftUI 界面。透明材质会随桌面背景和辅助功能设置变化。

- **SMB** 通过 NetFS 挂载，使用钥匙串凭据。后台认证单独验证。
- **APFS** 核对镜像路径、底层设备和卷 UUID。可写镜像需要独占访问，只支持符合要求的本地 APFS 或 SMB 存储。
- **Rclone** 复用独立安装的程序。读取成功时仍要检查队列和远端写回。
- **诊断与测速** 可查看被阻止的操作，选择文件后进行读取测试和摘要计算。

## 安装与升级

**Build 17 是开发者预览版。** 公开安装包使用临时签名，未经 Apple 公证，macOS 可能阻止打开。可使用自己的可信签名从源码构建。最低部署目标为 macOS 13，各项功能取决于系统能力。

1. 在[发行页](https://github.com/yuanweize/LazyMount-Mac/releases/tag/v4.0.0-preview.1)下载 arm64 或 x86_64 压缩包和 SHA256SUMS，执行 `shasum -a 256 LazyMount-*.zip` 并核对对应条目。
2. 新用户将应用放入 `~/Applications`，打开设置中的通用与存储设置向导。启用后台服务后先观察，确认没有其他管理程序，再按需启用原生管理。首次激活默认暂停，请核对连接后手动恢复。
3. 已接管的机器必须保持原签名、配置和唯一服务，使用[升级流程](native/README.md)。不要覆盖安装公开 ZIP 或重新接管。旧版用户先离线检查迁移清单，保留回滚副本。
4. 卸载前暂停自动挂载、关闭使用卷的程序、确认写回结束，先断开子卷再断开共享。仅退出界面不会停止服务。详见[使用与卸载指南](docs/index.md)。

[实测与限制](docs/engineering/native-release-checkpoint.md) · [架构决策](docs/engineering/native-runtime.md) · [工程历史](docs/engineering/native-implementation-handoff.md) · [安全报告](SECURITY.md) · [贡献指南](CONTRIBUTING.md) · [MIT](LICENSE) · [第三方声明](THIRD_PARTY.md)
