import AppKit
import LazyMountIPC
import ServiceManagement
import SwiftUI

/// Login and visibility state. Each option is persisted on its own:
/// - the background service at login lives in launchd (enabled/disabled job) or
///   the bundled SMAppService agent registration,
/// - opening the UI at login is the SMAppService main-app registration,
/// - menu bar and Dock visibility are user defaults read by the app delegate.
/// None of them stops the running background service.
enum Startup {
    static let job = "org.lazymount.native"
    static let bundledPlist = "org.lazymount.native.bundled.plist"
    static let menuBarKey = "showMenuBarIcon"
    static let dockKey = "showDock"

    static var showsMenuBarIcon: Bool {
        UserDefaults.standard.object(forKey: menuBarKey) as? Bool ?? true
    }

    /// The installed copy that the dedicated LaunchAgent runs.
    static var serviceApp: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/LazyMount.app")
    }

    /// `notFound` is what ServiceManagement reports for a main app that was
    /// never registered. Registration still works, so only treat a failed
    /// attempt as a real problem.
    static func uiStatus() -> SMAppService.Status { SMAppService.mainApp.status }

    enum ServiceLogin: Equatable {
        case enabled, disabled, requiresApproval, notInstalled
    }

    static func serviceLoginState() -> ServiceLogin {
        if RuntimeControls.hasInstalledAgent {
            return dedicatedDisabled() ? .disabled : .enabled
        }
        switch SMAppService.agent(plistName: bundledPlist).status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .disabled
        default: return .notInstalled
        }
    }

    /// Reads launchd's persistent override for the dedicated job. Both the old
    /// (`=> true`) and current (`=> disabled`) output formats are accepted.
    static func dedicatedDisabled() -> Bool {
        guard let output = try? launchctl(["print-disabled", "gui/\(getuid())"]) else { return false }
        for line in output.split(separator: "\n") where line.contains("\"\(job)\"") {
            let value = line.split(separator: ">").last?.trimmingCharacters(in: .whitespaces) ?? ""
            return value == "true" || value == "disabled"
        }
        return false
    }

    /// Changes only whether launchd loads the dedicated job at login. A running
    /// service keeps running; a stopped one is not started here.
    static func setDedicatedAtLogin(_ enabled: Bool) throws {
        _ = try launchctl([enabled ? "enable" : "disable", "gui/\(getuid())/\(job)"])
    }

    static func dedicatedLoaded() -> Bool {
        (try? launchctl(["print", "gui/\(getuid())/\(job)"])) != nil
    }

    @discardableResult
    static func launchctl(_ arguments: [String]) throws -> String {
        let command = Process()
        let pipe = Pipe()
        command.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        command.arguments = arguments
        command.standardOutput = pipe
        command.standardError = FileHandle.nullDevice
        try command.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        command.waitUntilExit()
        guard command.terminationStatus == 0 else { throw POSIXError(.EIO) }
        return String(decoding: data, as: UTF8.self)
    }

    /// Whether this process runs from a different copy than the service.
    static var duplicateCopy: URL? {
        guard RuntimeControls.hasInstalledAgent else { return nil }
        let running = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let installed = serviceApp.resolvingSymlinksInPath().standardizedFileURL
        guard running.pathExtension == "app", running != installed,
              FileManager.default.fileExists(atPath: installed.path) else { return nil }
        return running
    }

    /// True when macOS launched the app as a login item.
    static var launchedAtLogin: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication,
              let property = event.paramDescriptor(forKeyword: keyAEPropData) else { return false }
        return property.enumCodeValue == keyAELaunchedAsLogInItem
    }
}

struct StartupPreferences: View {
    @ObservedObject var model: MenuModel
    @AppStorage(Startup.dockKey) private var dock = false
    @AppStorage(Startup.menuBarKey) private var menuBar = true
    @State private var ui = Startup.uiStatus()
    @State private var service = Startup.serviceLoginState()
    @State private var duplicate = Startup.duplicateCopy
    @State private var changing = false
    @State private var problem = ""
    @State private var repaired = ""
    @State private var confirmingBundledStop = false

    var body: some View {
        Toggle(isOn: Binding(get: { service == .enabled }, set: { setService($0) })) {
            HStack {
                Text("Start background service at login")
                if service == .requiresApproval { Text("Action required").foregroundStyle(.orange) }
                if service == .notInstalled { Text("Not installed").foregroundStyle(.secondary) }
            }
        }
        .disabled(changing || service == .notInstalled || service == .requiresApproval)
        Toggle(isOn: Binding(get: { ui == .enabled }, set: { setUI($0) })) {
            HStack {
                Text("Open LazyMount at login")
                if ui == .requiresApproval { Text("Action required").foregroundStyle(.orange) }
            }
        }
        .disabled(changing || ui == .requiresApproval)
        Toggle("Show menu bar icon", isOn: $menuBar)
        Toggle("Show Dock icon", isOn: $dock).onChange(of: dock) {
            NSApp.setActivationPolicy($0 ? .regular : .accessory)
        }
        Text("These options are independent. Closing windows, quitting the UI or hiding icons never stops background maintenance. Open LazyMount again from Applications to return here.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if let duplicate {
            Label {
                Text("This copy is not the one the background service runs. Keep a single copy to avoid repeated Keychain approvals.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: { Image(systemName: "square.on.square").foregroundStyle(.orange) }
            HStack {
                Button("Show This Copy") { NSWorkspace.shared.activateFileViewerSelecting([duplicate]) }
                Button("Show Service Copy") { NSWorkspace.shared.activateFileViewerSelecting([Startup.serviceApp]) }
            }
        }
        HStack {
            Button("Repair Login Items", action: repair).disabled(changing)
            Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
        }
        if !repaired.isEmpty { Text(verbatim: repaired).font(.caption).foregroundStyle(.secondary) }
        if !problem.isEmpty { Text(verbatim: problem).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
        EmptyView()
            .onAppear(perform: reload)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
            .confirmationDialog("Stop background service", isPresented: $confirmingBundledStop, titleVisibility: .visible) {
                Button("Stop background service", role: .destructive) { unregisterBundled() }
                Button("Cancel", role: .cancel) { reload() }
            } message: {
                Text("The bundled service only runs while it is registered. Turning off login start also stops automatic maintenance now.")
            }
    }

    private func reload() {
        ui = Startup.uiStatus()
        duplicate = Startup.duplicateCopy
        Task.detached {
            let state = Startup.serviceLoginState()
            await MainActor.run { service = state }
        }
    }

    private func setUI(_ enabled: Bool) {
        guard !changing else { return }
        changing = true
        problem = ""
        Task {
            defer { changing = false; reload() }
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
            } catch {
                problem = String(localized: "Login item change failed: \(error.localizedDescription)")
            }
        }
    }

    private func setService(_ enabled: Bool) {
        guard !changing else { return }
        problem = ""
        if RuntimeControls.hasInstalledAgent {
            changing = true
            Task {
                defer { changing = false; reload() }
                do { try await Task.detached { try Startup.setDedicatedAtLogin(enabled) }.value }
                catch { problem = String(localized: "Login start change failed: \(error.localizedDescription)") }
            }
            return
        }
        let agent = SMAppService.agent(plistName: Startup.bundledPlist)
        if enabled {
            do { try agent.register() }
            catch { problem = String(localized: "Login start change failed: \(error.localizedDescription)") }
            reload()
        } else {
            confirmingBundledStop = true
        }
    }

    private func unregisterBundled() {
        changing = true
        Task {
            defer { changing = false; reload(); model.refresh() }
            do {
                guard let status = try await RuntimeClient().request(.status).status,
                      RuntimeControls.safeToStop(status, rows: model.rows) else { throw POSIXError(.EBUSY) }
                try await SMAppService.agent(plistName: Startup.bundledPlist).unregister()
            } catch {
                problem = String(localized: "Wait until writes finish, then try again.")
            }
        }
    }

    /// Re-registers the UI login item and re-enables the dedicated job when it
    /// is wanted but missing. It never stops or replaces a running service.
    private func repair() {
        changing = true
        problem = ""
        repaired = ""
        Task {
            defer { changing = false; reload() }
            var notes: [String] = []
            let before = SMAppService.mainApp.status
            if before == .enabled || before == .notFound {
                try? await SMAppService.mainApp.unregister()
                do {
                    try SMAppService.mainApp.register()
                    notes.append(String(localized: "UI login item registered again."))
                } catch {
                    problem = String(localized: "Login item change failed: \(error.localizedDescription)")
                }
            }
            if RuntimeControls.hasInstalledAgent {
                let executable = Startup.serviceApp.appendingPathComponent("Contents/MacOS/lazymount-runtime")
                if !FileManager.default.isExecutableFile(atPath: executable.path) {
                    problem = String(localized: "The service copy in ~/Applications is missing. Reinstall LazyMount.")
                } else {
                    let loaded = await Task.detached { Startup.dedicatedLoaded() }.value
                    if !loaded {
                        notes.append(String(localized: "Background service is stopped. Use Start background service."))
                    }
                }
            } else if SMAppService.agent(plistName: Startup.bundledPlist).status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
            if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            repaired = notes.isEmpty ? String(localized: "No login item problems found.") : notes.joined(separator: " ")
        }
    }
}
