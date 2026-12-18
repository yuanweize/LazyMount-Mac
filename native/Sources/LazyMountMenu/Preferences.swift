import AppKit
import LazyMountCore
import LazyMountIPC
import LazyMountMac
import ServiceManagement
import SwiftUI

struct GeneralPreferences: View {
    @AppStorage("showDock") private var dock = false
    @State private var login = SMAppService.mainApp.status
    @State private var changing = false
    @State private var problem = ""
    @AppStorage("languagePreference") private var language = ""
    var body: some View {
        Toggle("Show Dock icon", isOn: $dock).onChange(of: dock) {
            NSApp.setActivationPolicy($0 ? .regular : .accessory)
        }
        Toggle(isOn: Binding(get: { login == .enabled }, set: { enabled in
            guard !changing else { return }
            changing = true
            Task {
                defer { changing = false }
                do {
                    if enabled { try SMAppService.mainApp.register() }
                    else { try await SMAppService.mainApp.unregister() }
                    problem = ""
                } catch { problem = error.localizedDescription }
                login = SMAppService.mainApp.status
            }
        })) {
            HStack {
                Text("Open UI at login")
                if login == .notFound { Text("Service unavailable").foregroundStyle(.orange) }
                if login == .requiresApproval { Text("Action required").foregroundStyle(.orange) }
            }
        }
        .disabled(changing || login == .requiresApproval || login == .notFound)
        .onAppear { login = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            login = SMAppService.mainApp.status
        }
        if login == .requiresApproval {
            Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
        }
        Text("Opening the menu at login does not control background mounting.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if !problem.isEmpty { Text(verbatim: problem).foregroundStyle(.orange) }
        Picker("Language after relaunch", selection: $language) {
            Text("System").tag("")
            ForEach(["en","zh-Hans","zh-Hant","cs","de","fr","es","ja","ko"], id: \.self) { id in
                Text(verbatim: Locale(identifier: id).localizedString(forIdentifier: id) ?? id).tag(id)
            }
        }.onChange(of: language) { id in
            if id.isEmpty { UserDefaults.standard.removeObject(forKey: "AppleLanguages") }
            else { UserDefaults.standard.set([id], forKey: "AppleLanguages") }
        }
    }
}

struct RuntimeControls: View {
    @ObservedObject var model: MenuModel
    @State private var busy = false
    @State private var confirmingStop = false
    @State private var approval = false
    @State private var errorText = ""
    private var running: Bool { model.service == .active || model.service == .observing }

    var body: some View {
        HStack {
            Button {
                if running { confirmingStop = true }
                else { change(start: true) }
            } label: {
                if running { Text("Stop background service") } else { Text("Start background service") }
            }.disabled(busy || model.service == .connecting || (!running && approval))
            Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
        }
        .onAppear { refreshApproval() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshApproval()
        }
        .confirmationDialog("Stop background service", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop background service", role: .destructive) { change(start: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Automatic connections and recovery will stop until you restart the service.")
        }
        if approval { Text("Action required").foregroundStyle(.orange) }
        if !errorText.isEmpty { Text(verbatim: errorText).foregroundStyle(.orange) }
    }

    static var installedAgent: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/org.lazymount.native.plist")
    }

    static var hasInstalledAgent: Bool {
        var info = stat()
        return lstat(installedAgent.path, &info) == 0 || errno != ENOENT
    }

    private func refreshApproval() {
        approval = SMAppService.agent(plistName: "org.lazymount.native.bundled.plist").status == .requiresApproval
    }

    static func safeToStop(_ status: RuntimeStatus, rows: [VolumeRow]) -> Bool {
        guard status.activeOperations.isEmpty else { return false }
        return status.mounts.allSatisfy { snapshot in
            let observation = snapshot.observation
            guard observation.dirtyWrites == .idle else { return false }
            if let queue = observation.transfers {
                return queue.queued == 0 && queue.uploads == 0 && queue.errors == 0 && !queue.cacheFull
            }
            guard observation.presence != .absent else { return true }
            guard let row = rows.first(where: { $0.id == snapshot.id }) else { return false }
            return row.spec.backend != .rclone
        }
    }

    private func change(start: Bool) {
        busy = true
        errorText = ""
        Task {
            defer { busy = false; refreshApproval(); model.refresh() }
            do {
                if !start {
                    guard let status = try await RuntimeClient().request(.status).status,
                          Self.safeToStop(status, rows: model.rows)
                    else { throw POSIXError(.EBUSY) }
                }
                let plist = Self.installedAgent
                let bundled = SMAppService.agent(plistName: "org.lazymount.native.bundled.plist")
                if Self.hasInstalledAgent {
                    guard bundled.status != .enabled && bundled.status != .requiresApproval else { throw POSIXError(.EBUSY) }
                    try await Task.detached { try Self.manageAgent(plist, start: start) }.value
                } else if start {
                    guard bundled.status == .notRegistered else { throw POSIXError(.EBUSY) }
                    try bundled.register()
                } else if bundled.status == .enabled { try await bundled.unregister() }
                else { throw POSIXError(.ENOENT) }
            } catch { errorText = error.localizedDescription }
        }
    }

    nonisolated private static func manageAgent(_ file: URL, start: Bool) throws {
        var info = stat()
        let job = "org.lazymount.native"
        let domain = "gui/\(getuid())"
        let executable = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/LazyMount.app/Contents/MacOS/lazymount-runtime")
        guard lstat(file.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0,
              let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any],
              plist["Label"] as? String == job, let args = plist["ProgramArguments"] as? [String],
              args.first == executable.path, plist["Program"] == nil else { throw POSIXError(.EPERM) }
        func launch(_ arguments: [String]) throws {
            let command = Process()
            command.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            command.arguments = arguments
            try command.run()
            command.waitUntilExit()
            guard command.terminationStatus == 0 else { throw POSIXError(.EIO) }
        }
        let target = domain + "/" + job
        if start {
            try launch(["enable", target])
            do { try launch(["bootstrap", domain, file.path]) }
            catch { try launch(["kickstart", target]) }
        } else {
            try launch(["disable", target])
            do { try launch(["bootout", target]) }
            catch { try? launch(["enable", target]); throw error }
        }
    }
}
