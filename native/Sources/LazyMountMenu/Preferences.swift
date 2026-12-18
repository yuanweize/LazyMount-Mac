import AppKit
import LazyMountIPC
import LazyMountMac
import ServiceManagement
import SwiftUI

struct GeneralPreferences: View {
    @AppStorage("showDock") private var dock = false
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var problem = ""
    @AppStorage("languagePreference") private var language = ""
    var body: some View {
        Toggle("Show Dock icon", isOn: $dock).onChange(of: dock) {
            NSApp.setActivationPolicy($0 ? .regular : .accessory)
        }
        Toggle("Open UI at login", isOn: Binding(get: { login }, set: { enabled in
            Task {
                do {
                    if enabled { try SMAppService.mainApp.register() }
                    else { try await SMAppService.mainApp.unregister() }
                    problem = ""
                } catch { problem = error.localizedDescription }
                login = SMAppService.mainApp.status == .enabled
                if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        }))
        Text("This controls the menu UI only. The background mounting service has its own lifecycle below.")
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
    @State private var errorText = ""
    private var running: Bool { model.service == .active || model.service == .observing }

    var body: some View {
        HStack {
            Button { change(start: !running) } label: {
                if running { Text("Stop background service") } else { Text("Start background service") }
            }.disabled(busy || model.service == .connecting)
            Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
        }
        if !errorText.isEmpty { Text(verbatim: errorText).foregroundStyle(.orange) }
    }

    private func change(start: Bool) {
        busy = true
        errorText = ""
        Task {
            defer { busy = false; model.refresh() }
            do {
                if !start {
                    guard let status = try await RuntimeClient().request(.status).status,
                          status.activeOperations.isEmpty,
                          status.mounts.allSatisfy({ $0.observation.dirtyWrites == .idle })
                    else { throw POSIXError(.EBUSY) }
                }
                let plist = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/LaunchAgents/org.lazymount.native.plist")
                let bundled = SMAppService.agent(plistName: "org.lazymount.native.bundled.plist")
                if FileManager.default.fileExists(atPath: plist.path) {
                    guard bundled.status != .enabled else { throw POSIXError(.EBUSY) }
                    try await Task.detached { try Self.manageAgent(plist, start: start) }.value
                } else if start {
                    try bundled.register()
                    if bundled.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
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
