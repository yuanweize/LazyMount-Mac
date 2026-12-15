// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "LazyMountNative",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "LazyMountCore", targets: ["LazyMountCore"]),
        .library(name: "LazyMountMac", targets: ["LazyMountMac"]),
        .library(name: "LazyMountIPC", targets: ["LazyMountIPC"]),
        .executable(name: "lazymount-runtime", targets: ["LazyMountRuntime"]),
        .executable(name: "lazymountctl", targets: ["LazyMountCLI"]),
        .executable(name: "lazymount-menu", targets: ["LazyMountMenu"]),
        .executable(name: "lazymount-observe", targets: ["LazyMountObserver"]),
        .executable(name: "lazymount-io", targets: ["LazyMountIO"])
    ],
    dependencies: [
        // The pinned libsmb2 submodule issues FileRenameInformation with replacement disabled.
        .package(url: "https://github.com/amosavian/AMSMB2.git", revision: "8d8e19ebeaf71cca1f66b3689034b58ba333c44f")
    ],
    targets: [
        .target(name: "LazyMountCore"),
        .target(name: "LazyMountMac", dependencies: ["LazyMountCore", "AMSMB2"]),
        .executableTarget(name: "LazyMountObserver", dependencies: ["LazyMountMac"]),
        .target(name: "LazyMountIPC", dependencies: ["LazyMountCore", "LazyMountMac"]),
        .executableTarget(name: "LazyMountRuntime", dependencies: ["LazyMountIPC"]),
        .executableTarget(name: "LazyMountCLI", dependencies: ["LazyMountIPC", "LazyMountMac"]),
        .executableTarget(name: "LazyMountMenu", dependencies: ["LazyMountMac", "LazyMountIPC"]),
        .executableTarget(name: "LazyMountIO", dependencies: ["LazyMountMac"]),
        .testTarget(name: "LazyMountMenuTests", dependencies: ["LazyMountMenu"]),
        .testTarget(name: "LazyMountCoreTests", dependencies: ["LazyMountCore"]),
        .testTarget(name: "LazyMountMacTests", dependencies: ["LazyMountMac", "LazyMountRuntime", "LazyMountIPC"]),
        .testTarget(name: "LazyMountRuntimeTests", dependencies: ["LazyMountRuntime", "LazyMountMac", "LazyMountIPC"]),
        .testTarget(name: "LazyMountIPCTests", dependencies: ["LazyMountIPC"])
    ]
)
