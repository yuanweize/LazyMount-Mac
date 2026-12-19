import AppKit
import Combine
import LazyMountMac
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    let model = MenuModel()
    private var managerWindow: NSWindow?
    private var item: NSStatusItem?
    private var statusUpdates: AnyCancellable?
    private let panel = NSPopover()

    private var visibilityUpdates: AnyCancellable?

    private func installPanel() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.item = item
        item.isVisible = Startup.showsMenuBarIcon
        visibilityUpdates = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .map { _ in Startup.showsMenuBarIcon }
            .removeDuplicates()
            .sink { [weak self] visible in
                guard let self, let item = self.item else { return }
                if !visible && self.panel.isShown { self.panel.performClose(nil) }
                item.isVisible = visible
            }
        guard let button = item.button else { return }
        button.target = self
        button.action = #selector(togglePanel)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        panel.behavior = .transient
        panel.delegate = self
        statusUpdates = model.quick.$state.map { state in
            state.service == .unavailable || state.rows.contains(where: \.warning)
        }.removeDuplicates().sink { [weak button] warning in
            let title = warning ? String(localized: "LazyMount: storage needs attention") :
                String(localized: "LazyMount storage controls")
            let symbol = warning ? "externaldrive.badge.exclamationmark" : "externaldrive.connected.to.line.below"
            let icon = warning ? nil : Bundle.main.image(forResource: "MenuTemplate")
            button?.image = icon ?? NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            button?.image?.isTemplate = true
            button?.toolTip = title
            button?.setAccessibilityLabel(title)
        }
    }

    @objc private func togglePanel() {
        guard let button = item?.button else { return }
        if panel.isShown { panel.performClose(nil); return }
        panel.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if panel.contentViewController == nil {
            panel.contentViewController = NSHostingController(rootView: makeQuickView())
        }
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func popoverDidShow(_ notification: Notification) { model.visibility("quick", true) }
    func popoverDidClose(_ notification: Notification) { model.visibility("quick", false) }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showManager()
        return true
    }
    #if DEBUG
    private var inspectedPanel: NSWindow?
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
        NSApp.setActivationPolicy(UserDefaults.standard.bool(forKey: "showDock") ? .regular : .accessory)
        installPanel()
        if !CommandLine.arguments.contains("--interface-fixture") { Releases.shared.schedule() }
        #if DEBUG
        if CommandLine.arguments.contains("--interface-fixture") {
            if CommandLine.arguments.contains("--inspect-ui") {
                Task { await captureInterface() }
            } else {
                showManager()
            }
            return
        }
        #endif
        if CommandLine.arguments.contains("--open-manager") {
            showManager()
        } else if !Startup.showsMenuBarIcon && !Startup.launchedAtLogin {
            // Without a menu bar icon, opening the app is the way into management.
            showManager()
        } else if !UserDefaults.standard.bool(forKey: "offeredStorageSetup") {
            Task {
                let revision = await Task.detached(priority: .utility) {
                    try? NativeConfigurationStore().load().revision
                }.value
                if revision == NativeConfigurationStore.emptyRevision {
                    UserDefaults.standard.set(true, forKey: "offeredStorageSetup")
                    showManager()
                    model.presentsSetup = true
                }
            }
        }
    }

    func showManager() {
        if panel.isShown { panel.performClose(nil) }
        if managerWindow == nil {
            let hosting = NSHostingController(rootView: StorageManagerView(model: model))
            let window = NSWindow(contentViewController: hosting)
            window.delegate = self
            window.isOpaque = false
            window.backgroundColor = .clear
            window.title = String(localized: "Storage Manager")
            window.identifier = NSUserInterfaceItemIdentifier("org.lazymount.storage-manager")
            window.isReleasedWhenClosed = false
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            let chrome = NSToolbar(identifier: "org.lazymount.manager")
            chrome.showsBaselineSeparator = false
            window.toolbarStyle = .unified
            window.toolbar = chrome
            window.showsToolbarButton = false
            window.isMovableByWindowBackground = true
            window.setContentSize(NSSize(width: 1030, height: 660))
            window.contentMinSize = NSSize(width: 730, height: 505)
            window.setFrameAutosaveName("LazyMount Manager")
            window.tabbingMode = .disallowed
            window.center()
            managerWindow = window
        }
        managerWindow?.makeKeyAndOrderFront(nil)
        model.visibility("manager", true)
        if #available(macOS 14, *) { NSApp.activate() }
        else { NSApp.activate(ignoringOtherApps: true) }
    }

    func windowWillClose(_ notification: Notification) { model.visibility("manager", false) }
    func windowDidMiniaturize(_ notification: Notification) { model.visibility("manager", false) }
    func windowDidDeminiaturize(_ notification: Notification) { model.visibility("manager", true) }

    func applicationWillTerminate(_ notification: Notification) { model.stop() }

    func makeQuickView() -> QuickControl {
        QuickControl(model: model.quick,
                     refresh: model.refresh,
                     openManager: showManager,
                     openFinder: model.openInFinder,
                     perform: model.operate,
                     setAutomatic: model.setAutomatic,
                     quit: { NSApp.terminate(self) })
    }

    #if DEBUG
    private func captureInterface() async {
        guard let directory = ProcessInfo.processInfo.environment["LAZYMOUNT_UI_CAPTURE_DIR"] else { return }
        let target = URL(fileURLWithPath: directory)
        guard target.deletingLastPathComponent().path == "/private/tmp",
              target.lastPathComponent.hasPrefix("lazymount-ui.") else { return }
        try? await Task.sleep(for: .seconds(2))
        if CommandLine.arguments.contains("--inspect-lifecycle") {
            model.page = .recovery
            showManager()
            let original = managerWindow
            original?.close()
            let closed = original?.isVisible == false
            _ = applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
            let result = [
                "reopened": closed && original === managerWindow && original?.isVisible == true,
                "selectionRetained": model.page == .recovery,
                "menuAvailable": item?.isVisible == true && item?.button?.action == #selector(togglePanel),
                "dockShown": NSApp.activationPolicy() == .regular
            ]
            try? JSONEncoder().encode(result).write(to: target.appendingPathComponent("lifecycle.json"), options: .atomic)
            original?.close()
        }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            if CommandLine.arguments.contains("--inspect-settings") {
                let compact = CommandLine.arguments.contains("--inspect-compact")
                for page in ManagerPage.primarySettings {
                    model.page = page
                    await captureWindow(StorageManagerView(model: model).background(Color(nsColor: .windowBackgroundColor)),
                                        width: compact ? 730 : 900, height: compact ? 505 : 640, appearance: appearance,
                                        file: target.appendingPathComponent("\(page.rawValue)-\(name).png"))
                }
                continue
            }
            model.page = .overview
            await captureWindow(StorageManagerView(model: model).background(Color(nsColor: .windowBackgroundColor)),
                                width: 1030, height: 660,
                                appearance: appearance, file: target.appendingPathComponent("manager-\(name).png"))
            model.page = .topology
            await captureWindow(StorageManagerView(model: model).background(Color(nsColor: .windowBackgroundColor)),
                                width: 1030, height: 660,
                                appearance: appearance, file: target.appendingPathComponent("topology-\(name).png"))
            await captureWindow(makeQuickView().background(Color(nsColor: .windowBackgroundColor)),
                                width: 374, height: 311, appearance: appearance,
                                file: target.appendingPathComponent("quick-\(name).png"))
        }
        let sample = target.appendingPathComponent("sample.bin")
        if FileManager.default.fileExists(atPath: sample.path) {
            let run = ReadBenchmark()
            run.start(sample)
            while run.running { try? await Task.sleep(for: .milliseconds(50)) }
            await captureWindow(BenchmarkView(run: run).background(Color(nsColor: .windowBackgroundColor)),
                                width: 760, height: 530, appearance: .aqua,
                                file: target.appendingPathComponent("benchmark.png"))
            try? run.digest?.write(to: target.appendingPathComponent("digest.txt"), atomically: true, encoding: .utf8)
        }
        model.page = .overview
        if CommandLine.arguments.contains("--inspect-hover") {
            showInspectedPanel(in: target)
        } else {
            NSApp.terminate(nil)
        }
    }

    private func captureWindow<Content: View>(_ rootView: Content, width: CGFloat, height: CGFloat,
                                               appearance: NSAppearance.Name, file: URL) async {
        let controller = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: controller)
        window.title = "LazyMount UI inspection"
        window.appearance = NSAppearance(named: appearance)
        window.setContentSize(NSSize(width: width, height: height))
        window.orderFrontRegardless()
        defer { window.close() }
        try? await Task.sleep(for: .milliseconds(500))
        let view = controller.view
        view.layoutSubtreeIfNeeded()
        guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: image)
        try? image.representation(using: .png, properties: [:])?.write(to: file, options: .atomic)
    }

    private func showInspectedPanel(in directory: URL) {
        let trace = PanelGeometryTrace(url: directory.appendingPathComponent("panel-interaction.json"))
        let window = NSWindow(contentViewController: NSHostingController(
            rootView: makeQuickView()
                .background(Color(nsColor: .windowBackgroundColor))
                .onHover { trace.record($0 ? "pointer-entered" : "pointer-exited") }
                .onReceive(model.quick.$state) { _ in
                    Task { @MainActor in
                        trace.record("state-published")
                    }
                }
        ))
        window.title = "LazyMount Quick Control Inspection"
        window.styleMask = [.titled, .closable]
        window.center()
        trace.window = window
        inspectedPanel = window
        window.makeKeyAndOrderFront(nil)
        trace.record("window-opened")
        if #available(macOS 14, *) { NSApp.activate() }
        else { NSApp.activate(ignoringOtherApps: true) }
    }
    #endif
}

#if DEBUG
@MainActor
private final class PanelGeometryTrace {
    struct Sample: Encodable {
        let event: String
        let boundsWidth: Double
        let boundsHeight: Double
        let originX: Double
        let originY: Double
    }

    weak var window: NSWindow?
    private var samples = [Sample]()
    let url: URL

    init(url: URL) { self.url = url }

    func record(_ event: String) {
        guard let window, let content = window.contentView else { return }
        samples.append(Sample(event: event,
                              boundsWidth: content.bounds.width,
                              boundsHeight: content.bounds.height,
                              originX: window.frame.minX,
                              originY: window.frame.minY))
        if samples.count > 128 { samples.removeFirst() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(samples) { try? data.write(to: url, options: .atomic) }
    }
}
#endif

// SceneBuilder cannot branch on availability. Keep the 13/14 fallback separate
// so later systems never restore an extra Settings window on login or upgrade.
@main
enum NativeMenuApp {
    @MainActor static func main() {
        if #available(macOS 15, *) { MenuApp.main() }
        else { LegacyMenuApp.main() }
    }
}

@available(macOS 15, *)
private struct MenuApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var app
    var body: some Scene {
        PreferencesScene(app: app).defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled)
    }
}

private struct LegacyMenuApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var app
    var body: some Scene { PreferencesScene(app: app) }
}

private struct PreferencesScene: Scene {
    let app: AppDelegate
    @AppStorage("managerAppearance") private var appearance = "system"
    var body: some Scene {
        Settings {
            AppearanceSamples(choice: $appearance)
            .padding(24).frame(width: 520).background { WorkspaceBackdrop() }
        }.commands {
            CommandGroup(replacing: .appSettings) {
                Button("General") {
                    app.model.page = .general
                    app.showManager()
                }.keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}
