import Darwin
import Foundation

/// Fresh activation is deliberately distinct from a migration handoff.
/// These checks cannot attest that a prior writer safely drained its data.
public enum FreshInstallationAuthority {
    public static func acquire() throws -> ProductionAuthority {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        try inspectFiles(home: home)
        try inspectJobsAndProcesses(home: home)
        let authority = try ProductionAuthority()
        try inspectFiles(home: home)
        try inspectJobsAndProcesses(home: home)
        return authority
    }

    // Explicit migration only. Archived configuration and the old journal may
    // remain in place. Neither an installed job nor a live script may remain.
    public static func acquireAfterRetirement() throws -> ProductionAuthority {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        try inspectRetirement(home: home)
        let authority = try ProductionAuthority()
        try inspectRetirement(home: home)
        return authority
    }

    public static func verifyRetiredProviders(_ configuration: NativeConfiguration) throws {
        for spec in configuration.mounts where spec.backend == .rclone {
            guard let tool = configuration.profile(for: spec.id)?.rclone else {
                throw ProductionBackendError.configurationChanged
            }
            try ManagedRclone.rejectUnmanaged(tool: tool)
        }
    }

    static func inspectRetirement(home: URL) throws {
        for label in ["com.example.mountmanager", "com.lazymount"] {
            var info = stat()
            let path = home.appendingPathComponent("Library/LaunchAgents/" + label + ".plist").path
            guard lstat(path, &info) != 0, errno == ENOENT else { throw ProductionBackendError.writerBusy }
        }
        try inspectJobsAndProcesses(home: home)
    }

    static func inspectFiles(home: URL) throws {
        for relative in [
            "Scripts/mount_manager.sh", "Scripts/mount_manager.local.sh", "Scripts/lazymount_runtime.py",
            "Library/LaunchAgents/com.example.mountmanager.plist", "Library/LaunchAgents/com.lazymount.plist"
        ] {
            var info = stat()
            let path = home.appendingPathComponent(relative).path
            if lstat(path, &info) == 0 { throw ProductionBackendError.writerBusy }
            guard errno == ENOENT else { throw ProductionBackendError.permissionDenied }
        }
        // An uninstalled script can leave an orphaned writer and its state.
        // Our own compatibility fence is the only expected entry on a clean host.
        let state = home.appendingPathComponent("Library/Application Support/LazyMount", isDirectory: true)
        var info = stat()
        guard lstat(state.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw ProductionBackendError.permissionDenied
        }
        let fd = try PrivateFiles.directory(state, create: false)
        defer { close(fd) }
        guard try FileManager.default.contentsOfDirectory(atPath: state.path).allSatisfy({ $0 == "service.lock" })
        else { throw ProductionBackendError.writerBusy }
    }

    private static func inspectJobsAndProcesses(home: URL) throws {
        let jobs = try ToolProcess.run("/bin/launchctl", ["list"])
        guard jobs.status == 0 else { throw ProductionBackendError.unsuccessful }
        let labels: Set<Substring> = ["com.lazymount", "com.example.mountmanager"]
        if String(decoding: jobs.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).contains(where: {
            $0.split(whereSeparator: \.isWhitespace).last.map(labels.contains) == true
        }) {
            throw ProductionBackendError.writerBusy
        }
        let processes = try ToolProcess.run("/bin/ps", ["-ww", "-axo", "uid=,args="])
        guard processes.status == 0 else { throw ProductionBackendError.unsuccessful }
        let paths = ["Scripts/mount_manager.sh", "Scripts/lazymount_runtime.py"].map { home.appendingPathComponent($0).path }
        let matches = String(decoding: processes.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).contains { line in
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            return fields.count == 2 && UInt32(fields[0]) == getuid() &&
                paths.contains(where: { fields[1].contains($0) })
        }
        if matches { throw ProductionBackendError.writerBusy }
    }
}
