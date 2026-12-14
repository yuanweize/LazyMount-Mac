# Third-party notices

LazyMount source is distributed under the [MIT license](LICENSE). The following dependencies retain their own terms.

| Component | Role and source |
| --- | --- |
| [AMSMB2](https://github.com/amosavian/AMSMB2/tree/8d8e19ebeaf71cca1f66b3689034b58ba333c44f) | Dynamic Swift SMB client, LGPL 2.1 family. See AMSMB2-LICENSE.txt in the app. |
| [libsmb2](https://github.com/sahlberg/libsmb2/tree/aedafb2c8742c83188e27841e270fdaad6035d41) | Nested C library used by the SMB client. See libsmb2-COPYING.txt, LICENCE-LGPL-2.1.txt and individual source headers. |
| [Swift System 1.9.1](https://github.com/apple/swift-system/tree/97add3185a407c9c2a8b5a09578c49bda2706dba) | SwiftPM resolves this dependency transitively. AMSMB2 selects SystemPackage on non-Darwin targets only. See the upstream license and [lockfile](native/Package.resolved). |
| [Rclone](https://github.com/rclone/rclone) | Optional external executable, MIT. Rclone and filesystem drivers are installed separately. |

The bundle includes notices under `Contents/Resources/ThirdParty`. The [Preview 1 source archive](https://github.com/yuanweize/LazyMount-Mac/releases/download/v4.0.0-preview.1/LazyMount-4.0.0-preview.1-SMB-sources.tar.gz) includes both pinned trees. The automatic GitHub source downloads contain the LazyMount repository only. Extract the SMB source archive to inspect or rebuild the library with SwiftPM on macOS. To use a modified compatible library, build the app from source against the local package with its nested dependency, replace the dynamic library in your own build and sign the resulting bundle with your own identity. Keep existing production credentials isolated. The library licenses permit modification and debugging of those changes under their terms.
