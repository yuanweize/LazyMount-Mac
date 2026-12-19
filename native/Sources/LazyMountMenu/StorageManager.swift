import AppKit
import LazyMountCore
import LazyMountMac
import ServiceManagement
import SwiftUI

enum ManagerPage: String, CaseIterable, Identifiable {
    case overview, storage, diskImages, topology, transfers, benchmark, activity, general, recovery, security, diagnostics, updates, about

    var id: String { rawValue }
    var section: ManagerPage {
        switch self {
        case .diskImages, .topology: .storage
        case .recovery, .security, .diagnostics, .updates, .about: .general
        default: self
        }
    }

    var navigationTitle: LocalizedStringKey { section == .general ? title : section.title }
    var tabs: [ManagerPage] {
        switch section {
        case .storage: [.storage, .diskImages, .topology]
        // Settings are explicit sidebar destinations. They intentionally do not
        // share the storage segmented control: six labels do not fit a compact
        // macOS window and hide the security/recovery context.
        case .general: []
        default: []
        }
    }
    static let primarySettings: [ManagerPage] = [.general, .recovery, .security, .about]
    var tabTitle: LocalizedStringKey { self == .storage ? "All volumes" : title }
    var title: LocalizedStringKey {
        switch self {
        case .overview: "Overview"
        case .storage: "Storage"
        case .diskImages: "Disk Images"
        case .topology: "Topology"
        case .transfers: "Transfers"
        case .benchmark: "Benchmark"
        case .activity: "Activity"
        case .general: "General"
        case .recovery: "Recovery"
        case .updates: "Updates"
        case .security: "Security"
        case .diagnostics: "Diagnostics"
        case .about: "About LazyMount"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "rectangle.grid.1x2"
        case .storage: "externaldrive"
        case .diskImages: "internaldrive"
        case .topology: "point.3.connected.trianglepath.dotted"
        case .transfers: "arrow.up.arrow.down"
        case .benchmark: "speedometer"
        case .activity: "clock.arrow.circlepath"
        case .general: "gearshape"
        case .recovery: "arrow.clockwise.heart"
        case .updates: "arrow.down.circle"
        case .security: "lock.shield"
        case .diagnostics: "stethoscope"
        case .about: "info.circle"
        }
    }
}

struct StorageManagerView: View {
    @ObservedObject var model: MenuModel
    @Environment(\.colorScheme) private var scheme
    private var railInk: Color { scheme == .dark ? Color(rgb: 0xe4e9ff) : Color(rgb: 0x192644) }
    @Namespace private var navigation
    @State private var compactRail = false
    @State private var hoveredPage: ManagerPage?
    @State private var hoveredVolume: MountID?
    @State private var selected: MountID?
    @State private var search = ""
    @State private var filter = "all"
    @State private var draft: ConnectionDraft?
    @State private var smbAuthorization: VolumeRow?
    @State private var unavailableKeys = Set<MountID>()
    @State private var setupChoice: SetupChoice?
    @State private var showImageCreation = false
    @State private var imageBacking: MountID?
    @State private var createdImage: (DiskImageCreationReceipt, MountID?)?
    @State private var showStorageAdvisor = false
    @State private var remove: VolumeRow?
    @State private var localError: String?
    @State private var showInspector = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var benchmark = ReadBenchmark()
    @AppStorage("managerAppearance") private var appearance = "system"

    private var imageRows: [VolumeRow] { model.rows.filter { $0.spec.backend == .apfsImage } }
    private var selectedRow: VolumeRow? {
        let rows = model.page == .diskImages ? imageRows : model.rows
        return rows.first { $0.id == selected } ?? rows.first
    }
    private var serviceAvailable: Bool { [.active, .observing].contains(model.service) }

    var body: some View {
        HStack(spacing: 0) {
            GeometryReader { proxy in
                sidebar(short: proxy.size.height < 630)
            }.frame(width: compactRail ? 97 : 216)
            VStack(spacing: 0) {
                managerToolbar
                if !model.page.tabs.isEmpty {
                    Picker(model.page.navigationTitle, selection: $model.page) {
                        ForEach(model.page.tabs) { tab in Text(tab.tabTitle).tag(tab) }
                    }
                    .labelsHidden().pickerStyle(.segmented).controlSize(.large)
                    .frame(maxWidth: 520).padding(.horizontal, LM.inset).padding(.bottom, 16)
                }
                if let notice = localError ?? model.operationNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                        Text(notice).font(.callout).textSelection(.enabled)
                        Spacer()
                        Button {
                            localError = nil
                            model.dismissNotice()
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Dismiss message")
                    }
                    .padding(12)
                    Divider()
                }
                pageView.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background { WorkspaceBackdrop() }
        .ignoresSafeArea(.container, edges: .top)
        .tint(scheme == .dark ? Color(rgb: 0x86d9ed) : Color(rgb: 0x146891))
        .transaction { if reduceMotion { $0.animation = nil } }
        .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
        .task(id: model.revision) {
            unavailableKeys.removeAll()
            guard let revision = model.revision, let config = model.configuration else { return }
            for spec in config.mounts where spec.backend == .smb && config.profile(for: spec.id)?.enabled == true {
                let access = await CredentialAvailability.backgroundAccess(spec.id, revision: revision)
                guard !Task.isCancelled, revision == model.revision else { return }
                if !access.isVerified { unavailableKeys.insert(spec.id) }
            }
        }
        .task(id: model.page) {
            if model.page == .activity { search = ""; filter = "all" }
            if model.page == .diskImages && !imageRows.contains(where: { $0.id == selected }) {
                selected = imageRows.first?.id
            }
        }
        .sheet(item: $draft) { item in
            ConnectionEditor(model: model, draft: item) { id, createImage in
                selected = id
                if createImage {
                    imageBacking = id
                    // Present after the editor sheet has closed.
                    DispatchQueue.main.async { showImageCreation = true }
                }
            }
        }
        .sheet(item: $smbAuthorization) { row in
            SMBAuthorizationView(model: model, row: row)
        }
        .sheet(isPresented: $model.presentsSetup, onDismiss: completeSetupChoice) {
            SetupView(model: model) { setupChoice = $0.map(SetupChoice.legacy) ?? .connection }
        }
        .sheet(isPresented: $showImageCreation, onDismiss: openCreatedImage) {
            CreateDiskImageView(model: model, initialBacking: imageBacking) { createdImage = ($0, $1) }
        }
        .sheet(isPresented: $showStorageAdvisor) {
            StorageAdvisorView(model: model) { id in
                selected = id
                showInspector = true
                model.page = .storage
            }
        }
        .confirmationDialog("Remove Connection?", isPresented: Binding(
            get: { remove != nil }, set: { if !$0 { remove = nil } }
        ), titleVisibility: .visible) {
            Button("Remove Configuration", role: .destructive) {
                if let item = remove { removeProfile(item) }
                remove = nil
            }
        } message: {
            Text("This removes the saved connection. Files on the server are preserved.")
        }
    }

    private func sidebar(short: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                BrandMark()
                if !compactRail {
                    Text("LazyMount").font(.system(size: 19, weight: .bold, design: .rounded)).tracking(-0.4).foregroundStyle(railInk)
                }
            }
            .padding(.leading, compactRail ? 17 : 11)
            .padding(.top, 45).padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    navigationLink(.overview, short: short)
                    navigationLink(.storage, short: short)
                    navigationLink(.transfers, short: short)
                    sectionLabel("Tools")
                    ForEach([ManagerPage.benchmark, .activity]) { navigationLink($0, short: short) }
                    sectionLabel("Settings")
                    ForEach(ManagerPage.primarySettings) { navigationLink($0, short: short) }
                }.padding(.horizontal, 9).padding(.vertical, 3)
            }.scrollIndicators(.hidden)
            HStack(spacing: 8) {
                Image(systemName: model.service.symbol).foregroundStyle(model.service.tint)
                if !compactRail {
                    Text(model.service.title).foregroundStyle(railInk).font(.callout.weight(.medium)).lineLimit(2)
                }
            }.frame(maxWidth: .infinity, alignment: compactRail ? .center : .leading)
                .padding(11).background(.primary.opacity(0.045),in: RoundedRectangle(cornerRadius: 13))
                .padding(9).help(model.service.title)
        }
        .frame(width: compactRail ? 77 : 206)
        .railMaterial()
        .padding(.vertical, 9).padding(.leading, 9)
    }

    @ViewBuilder private func sectionLabel(_ key: LocalizedStringKey) -> some View {
        if compactRail { Divider().padding(.vertical, 7) }
        else {
            Text(key).textCase(.uppercase).tracking(0.85)
                .font(.system(size: 10, weight: .semibold)).foregroundStyle(railInk.opacity(0.75))
                .padding(.leading, 12).padding(.top, 9).padding(.bottom, 3)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var managerToolbar: some View {
        HStack(spacing: 10) {
            if !compactRail {
                railButton
            } else {
                railButton.padding(.leading, 7)
            }
            Text(model.page.navigationTitle).font(LM.title).accessibilityAddTraits(.isHeader)
            Spacer()
            if model.page == .storage {
                Button { openEditor(.adding) } label: {
                    Label("Add Connection", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(!serviceAvailable)
            }
            if model.page == .diskImages {
                Button { openEditor(.adding, kind: .apfsImage) } label: {
                    Label("Import Disk Image…", systemImage: "plus")
                }.controlSize(.large).disabled(!serviceAvailable)
                if model.service == .active {
                    Button("Create Image…") { imageBacking = nil; showImageCreation = true }
                }
            }
            HStack(spacing: 16) {
                if model.page.section == .storage {
                    Button {
                        showInspector.toggle()
                    } label: {
                        Label("Inspector", systemImage: "sidebar.right").labelStyle(.iconOnly)
                    }
                    .help(showInspector ? "Hide inspector" : "Show inspector")
                }
                Button(action: model.refresh) {
                    Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .help("Refresh status").keyboardShortcut("r",modifiers:.command)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 15, weight: .medium))
            .padding(.horizontal, 15).frame(height: 36).floatingControls()
        }
        .padding(.horizontal, LM.inset)
        .frame(minHeight: 76)
    }

    private var railButton: some View {
        Button {
            withAnimation(reduceMotion ? nil : LM.motion) { compactRail.toggle() }
        } label: {
            Image(systemName: "sidebar.left").font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary).frame(width: 28,height: 32).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Toggle sidebar").help("Toggle sidebar")
            .keyboardShortcut("s", modifiers:[.control,.command])
    }

    private func navigationLink(_ page: ManagerPage, short: Bool) -> some View {
        let active = page.section == .general ? model.page == page : model.page.section == page
        return Button {
            withAnimation(reduceMotion ? nil : LM.motion) { model.page = page }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: page.symbol)
                    .font(.system(size: 15, weight: active ? .semibold : .medium))
                    .symbolVariant(active ? .fill : .none)
                    .foregroundStyle(active ? Color.accentColor : railInk.opacity(0.78))
                    .frame(width: 21)
                if !compactRail {
                    Text(page.navigationTitle).foregroundStyle(railInk).font(.system(size: 13, weight: active ? .semibold : .medium))
                        .lineLimit(1).minimumScaleFactor(0.9)
                }
            }
            .foregroundStyle(railInk)
            .padding(.horizontal, compactRail ? 0 : 11)
            .frame(maxWidth: .infinity, minHeight: short ? 27 : 32, alignment: compactRail ? .center : .leading)
            .background {
                if active {
                    RoundedRectangle(cornerRadius: 11)
                        .fill(Color.accentColor.opacity(scheme == .dark ? 0.23 : 0.14))
                        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.055)))
                        .matchedGeometryEffect(id: "selection", in: navigation)
                } else if hoveredPage == page {
                    RoundedRectangle(cornerRadius: 11).fill(.primary.opacity(0.07))
                }
            }.contentShape(Rectangle())
        }
        .buttonStyle(Lift())
        .onHover { inside in
            if inside { hoveredPage = page } else if hoveredPage == page { hoveredPage = nil }
        }
        .help(page.navigationTitle).accessibilityLabel(Text(page.navigationTitle))
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder private var pageView: some View {
        switch model.page {
        case .overview: overview
        case .storage, .diskImages: splitContent(content: storage)
        case .topology: splitContent(content: topology)
        case .transfers: transfers
        case .benchmark: BenchmarkView(run: benchmark)
        case .activity: activity
        case .general: general
        case .recovery: recovery
        case .updates: settings { UpdatePanel() }
        case .security: security
        case .diagnostics: diagnostics
        case .about: about
        }
    }

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Fleet(rows: model.rows, service: model.service)
                if !unavailableKeys.isEmpty {
                    HStack {
                        Label("Background SMB access needs Keychain permission", systemImage: "lock")
                        Spacer()
                        Button("Security") { model.page = .security }
                    }.surface(14)
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Storage status").font(.system(size: 19, weight: .semibold, design: .rounded))
                        Spacer()
                        Button { showStorageAdvisor = true } label: {
                            Label("Storage Advisor…", systemImage: "sparkles")
                        }.buttonStyle(.borderless).font(.callout.weight(.semibold))
                    }
                    if model.rows.isEmpty {
                        Text("Add a share, disk image, or cloud remote to see it here.")
                            .foregroundStyle(.secondary)
                        Button("Set Up Storage…") { model.presentsSetup = true }.buttonStyle(.borderedProminent)
                    }
                    ForEach(model.rows) { row in
                        Button {
                            selected = row.id
                            showInspector = true
                            model.page = .storage
                        } label: {
                            overviewRow(row)
                        }.buttonStyle(Lift())
                    }
                }
            }
            .padding(.horizontal, LM.inset).padding(.bottom, LM.inset)
            .frame(maxWidth: 960, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func overviewRow(_ row: VolumeRow) -> some View {
        HStack(spacing: 13) {
            DeviceGlyph(backend: row.spec.backend)
            VStack(alignment: .leading, spacing: 7) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text(row.name).font(LM.heading).fixedSize()
                        Text(row.engine).font(.callout).foregroundStyle(.secondary).fixedSize()
                        Spacer(minLength: 8)
                        StatusLabel(row: row).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.name).font(.headline).lineLimit(2)
                        StatusLabel(row: row)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                CapacityStrip(row: row)
                if model.page == .storage || model.page == .diskImages {
                    let path = model.page == .storage ? row.spec.mountPoint : row.spec.expectedSource ?? ""
                    Text(path).font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(path)
                }
            }
            if model.page == .overview {
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            } else {
                Color.clear.frame(width: 26, height: 24)
            }
        }
        .surface(16, selected: hoveredVolume == row.id || (showInspector && selectedRow?.id == row.id && model.page != .overview))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hoveredVolume = row.id } else if hoveredVolume == row.id { hoveredVolume = nil }
        }
    }

    private func splitContent<Content: View>(content: Content) -> some View {
        GeometryReader { proxy in
            if showInspector, let row = selectedRow {
                if proxy.size.width < 620 || (model.page == .topology && proxy.size.width < 735) {
                    VSplitView {
                        content.frame(maxWidth: .infinity, minHeight: 178, maxHeight: .infinity)
                        inspector(row).frame(minHeight: 130, idealHeight: 185, maxHeight: 260)
                    }
                } else {
                    HSplitView {
                        content.frame(minWidth: 370, maxWidth: .infinity, maxHeight: .infinity)
                        inspector(row).frame(minWidth: 245, idealWidth: 270, maxWidth: 315)
                    }
                }
            } else {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func inspector(_ row: VolumeRow) -> some View {
        ScrollView {
            VolumeInspector(model: model, row: row)
                .padding(18)
                .overlay(alignment: .topTrailing) {
                    Button { showInspector = false } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("Hide inspector").padding(14)
                }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: LM.radius))
        .padding([.bottom, .trailing], 12)
    }

    private var storage: some View {
        let images = model.page == .diskImages
        let rows = images ? imageRows : model.rows
        return Group {
            if rows.isEmpty {
                empty(images ? "No saved disk images" : "No configured volumes", symbol: images ? "internaldrive" : "externaldrive")
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(rows) { row in
                            Button {
                                selected = row.id
                                showInspector = true
                            } label: { overviewRow(row) }
                            .buttonStyle(Lift())
                            .overlay(alignment: .trailing) {
                                Menu { connectionActions(row) } label: {
                                    Label("Connection Actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                                }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                .accessibilityLabel("Connection actions").disabled(!serviceAvailable)
                                .padding(.trailing, 16)
                            }
                            .contextMenu { connectionActions(row) }
                            .accessibilityAddTraits(selectedRow?.id == row.id && showInspector ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, LM.inset).padding(.bottom, LM.inset)
                }
            }
        }
    }

    @ViewBuilder private func connectionActions(_ row: VolumeRow) -> some View {
        Button("Edit…") { openEditor(.editing(row.id)) }
        Button("Duplicate…") { openEditor(.duplicating(row.id)) }
        Button(row.enabled ? "Disable" : "Enable") {
            Task { await toggleProfile(row) }
        }
        Divider()
        Button("Remove…", role: .destructive) { remove = row }
    }

    @ViewBuilder private var topology: some View {
        if model.rows.isEmpty {
            empty("No configured volumes", symbol: "network")
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Label("Backing storage → dependent volume", systemImage: "point.3.connected.trianglepath.dotted")
                    .foregroundStyle(.secondary).padding(.horizontal, LM.inset)
                TopologyMap(rows: model.rows, selected: selectedRow?.id) { id in
                    selected = id
                    showInspector = true
                }
                if !showInspector, let row = selectedRow {
                    HStack {
                        Text(row.name).font(.headline).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        Text(row.engine)
                        Spacer()
                        StatusLabel(row: row)
                    }.surface().padding([.horizontal, .bottom], LM.inset)
                }
            }
        }
    }

    private var transfers: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label("Cloud write-back", systemImage: "icloud.and.arrow.up").font(LM.heading)
                let cloud = model.rows.filter { $0.spec.backend == .rclone }
                if cloud.isEmpty {
                    Text("No Rclone volumes configured").foregroundStyle(.secondary)
                }
                ForEach(cloud) { row in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            DeviceGlyph(backend: .rclone)
                            Text(row.name).font(LM.heading)
                            Spacer()
                            StatusLabel(row: row)
                        }
                        CapacityStrip(row: row).padding(.vertical, 9)
                        Divider()
                        LabeledContent("Pending writes") {
                            Text(activityText(row.snapshot?.observation.dirtyWrites))
                        }
                        if let transfers = row.snapshot?.observation.transfers {
                            LabeledContent("Local cache size",
                                           value: ByteCountFormatter.string(fromByteCount: Int64(clamping: transfers.cacheBytes),
                                                                            countStyle: .file))
                            QueueBars(snapshot: transfers)
                            if transfers.errors > 0 {
                                LabeledContent("Upload errors", value: transfers.errors.formatted())
                            }
                            if transfers.cacheFull {
                                Label("Cache is full", systemImage: "externaldrive.badge.exclamationmark")
                                    .foregroundStyle(.orange)
                            }
                        } else {
                            HStack(spacing: 12) {
                                Image(systemName: "lock.fill").foregroundStyle(.secondary)
                                VStack(alignment: .leading,spacing: 3) {
                                    Text(model.service == .observing && row.presence == .mounted ?
                                         "External mount · No queue access" : "Authenticated transfer telemetry unavailable")
                                        .fontWeight(.medium)
                                    Text("Queue and upload rates are unknown.").font(.callout).foregroundStyle(.secondary)
                                }
                            }.frame(maxWidth:.infinity,alignment:.leading).padding(14)
                                .background(.secondary.opacity(0.075), in:RoundedRectangle(cornerRadius: 12))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).surface(20)
                }
            }
            .padding(.horizontal, LM.inset).padding(.bottom, LM.inset)
            .frame(maxWidth: 850, alignment: .leading)
        }
    }

    private var activity: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search activity", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search activity")
                Picker("Volume", selection: $filter) {
                    Text("All volumes").tag("all")
                    ForEach(model.rows) { Text($0.name).tag($0.id.rawValue) }
                }
                .labelsHidden()
            }
            .padding(12)
            Divider()
            let visible = model.activity.filter {
                (filter == "all" || $0.mount?.rawValue == filter) &&
                    (search.isEmpty || $0.message.localizedCaseInsensitiveContains(search))
            }
            if visible.isEmpty {
                empty("No matching events", symbol: "clock")
            } else {
                List(visible) { event in
                    HStack {
                    Image(systemName: "clock").foregroundStyle(LM.sea)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(event.message).textSelection(.enabled)
                        HStack {
                            Text(event.timestamp, format: .dateTime.month().day().hour().minute().second())
                            if let name = model.rows.first(where: { $0.id == event.mount })?.name { Text(name) }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 7)
                    }
                }.scrollContentBackground(.hidden)
            }
        }
    }

    private struct SettingPair: LabeledContentStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                configuration.label.foregroundStyle(.secondary)
                Spacer(minLength: 0)
                configuration.content.multilineTextAlignment(.trailing)
            }.frame(maxWidth: .infinity)
        }
    }

    private func settings<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LM.gap) { content() }
                .labeledContentStyle(SettingPair())
                .controlSize(.large)
                .padding(.horizontal, LM.inset).padding(.bottom, LM.inset)
                .frame(maxWidth: 780)
        }
    }

    private var general: some View {
        settings {
            GroupCard(title: "Appearance", symbol: "circle.lefthalf.filled") {
                AppearanceSamples(choice: $appearance)
                GeneralPreferences()
            }
            GroupCard(title: "Startup and visibility", symbol: "power") {
                StartupPreferences(model: model)
            }
            GroupCard(title: "Background service", symbol: "bolt.horizontal") {
                LabeledContent("Status") { Text(model.service.title) }
                if model.service == .observing {
                    Label("Management stays with the current owner.", systemImage: "eye")
                        .foregroundStyle(.secondary)
                } else if let automatic = model.automatic {
                    Toggle("Automatic maintenance", isOn: Binding(
                        // An explicit closure avoids an @isolated(any) partial-application
                        // thunk that crashes IRGen in Swift 6.3.
                        get: { automatic }, set: { model.setAutomatic($0) }
                    ))
                    .toggleStyle(.switch).disabled(model.service != .active)
                    Text("Pausing keeps healthy connections mounted and stops automatic connecting and recovery for all storage. Each connection's own auto-connect setting still applies after you resume. A connection you disconnect manually stays disconnected until you connect it.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent("Storage profiles", value: model.rows.count.formatted())
                RuntimeControls(model: model)
            }
            GroupCard(title: "Configuration", symbol: "slider.horizontal.3") {
                ViewThatFits(in: .horizontal) {
                    HStack { configurationActions }
                    VStack(alignment: .leading) { configurationActions }
                }
            }
            GroupCard(title: "Support", symbol: "lifepreserver") {
                HStack {
                    Button("Diagnostics") { model.page = .diagnostics }
                    Button("Updates") { model.page = .updates }
                }
            }
        }
    }

    @ViewBuilder private var configurationActions: some View {
        Button("Set Up Storage…") { model.presentsSetup = true }.buttonStyle(.borderedProminent)
        Button("Import Configuration…", action: model.importConfiguration).disabled(!serviceAvailable)
        Button("Export Configuration…", action: model.exportConfiguration).disabled(!serviceAvailable)
    }

    private var recovery: some View {
        settings {
            GroupCard(title: "Recovery", symbol: "arrow.clockwise") {
                Toggle("Automatic maintenance", isOn: Binding(
                    get: { model.automatic == true }, set: { model.setAutomatic($0) }
                )).disabled(model.service != .active)
                HStack {
                    Button("Refresh", action: model.refresh)
                    Button("Show Activity") { model.page = .activity }
                }
            }
            ForEach(model.rows.sorted { $0.waitingForCredential && !$1.waitingForCredential }) { row in
                recoveryDetails(row)
            }
            ForEach(model.rows.filter { $0.spec.backend == .apfsImage }) { row in
                GroupCard(title: "Disk Images", symbol: "internaldrive") {
                    LabeledContent(row.name) { StatusLabel(row: row) }
                    Text(verbatim: row.spec.expectedSource ?? "–").font(.caption).textSelection(.enabled)
                    if let pin = row.spec.expectedUUID {
                        Text(verbatim: pin.uuidString).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    if row.spec.readOnly != true && row.spec.expectedUUID != nil {
                        let force = row.spec.authorizedRecovery?.forceDetach == true
                        let repair = row.spec.authorizedRecovery?.repair == true
                        Toggle("Allow forced detach if normal eject fails", isOn: Binding(
                            get: { force }, set: { model.authorize(row.spec, force: $0, repair: repair) }
                        )).disabled(model.service != .active || row.mutation != nil)
                        Toggle("Allow offline First Aid for confirmed errors", isOn: Binding(
                            get: { repair }, set: { model.authorize(row.spec, force: force, repair: $0) }
                        )).disabled(model.service != .active || row.mutation != nil)
                    }
                    if let event = model.activity.first(where: { $0.mount == row.id && $0.automatic == true }) {
                        LabeledContent(event.timestamp.formatted()) {
                            if event.message == "operationVerified" { Label("Recovery", systemImage: "checkmark.circle") }
                            else { Text(verbatim: event.message) }
                        }
                        if let cause = event.cause { Text(verbatim: cause.rawValue).foregroundStyle(.secondary) }
                    }
                }
            }
        }
    }

    private func recoveryError(_ code: String) -> Text {
        switch code {
        case "keychainAuthorizationRequired": Text("Keychain approval required")
        case "authenticationUnavailable": Text("Waiting for credentials")
        case "permissionDenied": Text("Access denied")
        case "workerTimedOut": Text("Check timed out")
        case "transportUnavailable": Text("Connection failed")
        case "identityChanged", "identityUnverified": Text("Identity mismatch")
        default: Text(verbatim: code)
        }
    }

    private func recoveryDetails(_ row: VolumeRow) -> some View {
        GroupCard(title: row.protocolName, symbol: "externaldrive") {
            LabeledContent(row.name) { StatusLabel(row: row) }
            ForEach(model.rows.filter { row.spec.dependencies.contains($0.id) }) { parent in
                LabeledContent {
                    StatusLabel(row: parent)
                } label: {
                    Label(parent.name, systemImage: "arrow.turn.down.right")
                }
                .foregroundStyle(.secondary)
            }
            if let info = row.recovery {
                if let date = info.lastConnected {
                    LabeledContent("Last connected", value: date.formatted())
                }
                if let error = info.lastError, let date = info.failedAt {
                    LabeledContent("Last error") {
                        VStack(alignment: .trailing) {
                            recoveryError(error).help(Text(verbatim: error)).textSelection(.enabled)
                            Text(date.formatted()).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let next = info.state?.nextRetry, next > Date() {
                    LabeledContent("Next retry", value: next.formatted(date: .abbreviated, time: .standard))
                }
            }
            if row.spec.backend == .apfsImage {
                if row.health != .healthy {
                    HStack {
                        if row.presence == .absent {
                            Button("Retry") { model.operate(row.id, .mount) }
                                .disabled(model.service != .active || !row.permits(.mount))
                        } else if row.presence == .mounted {
                            Button("Reconnect") { model.operate(row.id, .normalRemount) }
                                .disabled(model.service != .active || !row.permits(.normalRemount))
                        }
                    }
                }
            } else {
                Divider()
                ConnectionTools(model: model, row: row).id(row.id)
            }
        }
    }

    private var security: some View {
        settings {
            GroupCard(title: "Background authorization", symbol: "checkmark.shield") {
                LabeledContent("Background service") { Text(model.service.title) }
                Text("Keychain access and network volume access are separate permissions.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
                FilesAndFoldersButton()
            }
            GroupCard(title: "Credentials", symbol: "key") {
                Text("Keychain checks run the same worker as the background service. A passed Keychain check does not prove the server accepts the login; use Test Connection in Recovery for that.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                LabeledContent("SMB authentication") { Text("macOS Keychain") }
                ForEach(model.rows.filter { $0.spec.backend == .smb }) { row in
                    LabeledContent(row.name) { StatusLabel(row: row) }
                    if let revision = model.revision, let smb = model.configuration?.profile(for: row.id)?.smb {
                        BackgroundAccess(row: row, revision: revision, managed: smb.credential != nil) { result in
                            if result.isVerified { unavailableKeys.remove(row.id) } else { unavailableKeys.insert(row.id) }
                        }.id(revision + row.id.rawValue)
                        if model.service == .observing && row.presence == .mounted && smb.credential == nil {
                            Button("Authorize Background Access…") { smbAuthorization = row }
                        }
                    }
                }
                ForEach(model.rows.filter { $0.spec.backend == .rclone }) { row in
                    LabeledContent(row.name) {
                        if row.snapshot?.observation.transfers != nil && !row.stale { Label("Queue authenticated", systemImage: "checkmark.shield").foregroundStyle(LM.sea) }
                        else { Text("Queue not verified") }
                    }
                    if let revision = model.revision, model.configuration?.rcloneEndpoints?[row.id.rawValue] != nil {
                        BackgroundAccess(row: row, revision: revision, managed: true) { result in
                            if result.isVerified && row.snapshot?.observation.transfers == nil { model.refresh() }
                        }.id(revision + row.id.rawValue)
                    }
                }
            }
            GroupCard(title: "Mount safety", symbol: "checkmark.shield") {
                LabeledContent("Mounted volumes") { Text("Identity checked by the service") }
                LabeledContent("Disconnect") { Text("Normal unmount") }
                Button("Recovery") { model.page = .recovery }
            }
        }
    }

    private var diagnostics: some View {
        settings {
            ResourcePanel()
            GroupCard(title: "Storage service", symbol: "waveform.path.ecg") {
                LabeledContent("Status") { Text(model.service.title) }
                ForEach(model.rows) { row in
                    LabeledContent(row.name) { StatusLabel(row: row) }
                }
            }
            GroupCard(title: "Reports", symbol: "doc.text") {
                Button("Export Redacted Diagnostics…", action: model.exportDiagnostics)
                Button("Show Activity") { model.page = .activity }
            }
        }
    }

    private var about: some View {
        ViewThatFits(in: .vertical) {
            aboutCard.fixedSize(horizontal: false, vertical: true)
            ScrollView { aboutCard.frame(maxWidth: .infinity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Prism().opacity(0.33) }.clipShape(RoundedRectangle(cornerRadius: 24)).padding([.horizontal,.bottom], LM.inset)
    }

    private var aboutCard: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)
            Text("LazyMount").font(.largeTitle.weight(.semibold))
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            if let version {
                let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
                Text(verbatim: version + " (" + build + ")").foregroundStyle(.secondary)
            }
            Label(model.service.title, systemImage: model.service.symbol).foregroundStyle(.secondary)
            Text("A native storage connection manager for macOS.")
                .multilineTextAlignment(.center)
            Text(verbatim: "SMB · APFS disk images · Rclone drives  /  © yuanweize · MIT")
                .foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack { projectLinks; supportLinks }
                VStack {
                    HStack { projectLinks }
                    HStack { supportLinks }
                }
                VStack { projectLinks; supportLinks }
            }
            Button("Diagnostics") { model.page = .diagnostics }
        }
        .multilineTextAlignment(.center)
        .surface(24)
    }

    @ViewBuilder private var projectLinks: some View {
        Link("GitHub", destination: Releases.home)
        Link("Documentation", destination: Releases.home.appendingPathComponent("tree/main/docs"))
        Link("Release Notes", destination: Releases.home.appendingPathComponent("releases"))
    }

    @ViewBuilder private var supportLinks: some View {
        Link("License", destination: Releases.home.appendingPathComponent("blob/main/LICENSE"))
        Link("Issues", destination: Releases.home.appendingPathComponent("issues"))
    }

    private func empty(_ title: LocalizedStringKey, symbol: String) -> some View {
        VStack(spacing: 10) {
            Emblem(name: symbol, color: LM.tint, size: 60)
            Text(title).font(LM.heading).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private enum SetupChoice {
        case connection, legacy(LegacyStorageReview)
    }

    private func completeSetupChoice() {
        switch setupChoice {
        case .connection: openEditor(.adding)
        case .legacy(let review): openEditor(.adding, kind: review.backend, review: review)
        case nil: break
        }
        setupChoice = nil
    }

    private func openCreatedImage() {
        guard let (receipt, backing) = createdImage else { return }
        createdImage = nil
        Task {
            do {
                let (config, revision) = try await model.configurationSnapshot()
                var connection = try ConnectionDraft(mode: .adding, configuration: config, revision: revision)
                connection.backend = .apfsImage
                connection.name = URL(fileURLWithPath: receipt.destination).deletingPathExtension().lastPathComponent
                connection.imagePath = receipt.destination
                connection.volumeUUID = receipt.volumeUUID.uuidString
                // Ready to save: a unique mount path and automatic connection
                // after its backing share, which the service orders itself.
                let base = connection.name.replacingOccurrences(of: "/", with: "-")
                let used = Set(config.mounts.map(\.mountPoint))
                connection.mountPath = (["/Volumes/\(base)"] + (2...9).map { "/Volumes/\(base) \($0)" })
                    .first { !used.contains($0) && !FileManager.default.fileExists(atPath: $0) } ?? ""
                connection.autoMount = true
                if let backing { connection.dependencies.insert(backing) }
                draft = connection
            } catch { localError = EditorError.display(error) }
        }
    }

    private func openEditor(_ mode: ConnectionDraft.Mode, kind: Backend? = nil, review: LegacyStorageReview? = nil) {
        Task {
            do {
                let (config, revision) = try await model.configurationSnapshot()
                var connection = try ConnectionDraft(mode: mode, configuration: config, revision: revision)
                if let kind { connection.backend = kind }
                if let review {
                    connection.name = review.name
                    connection.mountPath = review.mountPoint
                    connection.imagePath = review.imagePath ?? ""
                    connection.autoMount = false
                    connection.enabled = false
                    if let image = review.imagePath, let parent = config.mounts
                        .filter({ $0.backend == .smb && image.hasPrefix($0.mountPoint + "/") })
                        .max(by: { $0.mountPoint.count < $1.mountPoint.count }) {
                        connection.dependencies.insert(parent.id)
                    }
                    if let remote = review.rclone {
                        connection.rcloneEngine = .rcloneFUSE
                        connection.rcloneExecutable = remote.executable
                        connection.rcloneConfiguration = remote.configPath
                        connection.rcloneCache = remote.cachePath
                        connection.rcloneArguments = remote.arguments.joined(separator: "\n")
                        connection.rcloneRemote = remote.remote
                    }
                }
                draft = connection
            } catch { localError = EditorError.display(error) }
        }
    }

    private func toggleProfile(_ row: VolumeRow) async {
        do {
            let (config, revision) = try await model.configurationSnapshot()
            guard let profile = config.profile(for: row.id) else { throw EditorError.serviceUnavailable }
            let updated = try config.replacing(mount: row.spec, profile: profile.withEnabled(!profile.enabled),
                                               rcloneEndpoint: config.rcloneEndpoints?[row.id.rawValue])
            try await model.commit(updated, expectedRevision: revision)
        } catch { localError = EditorError.display(error) }
    }

    private func removeProfile(_ row: VolumeRow) {
        Task {
            do {
                let (config, revision) = try await model.configurationSnapshot()
                let updated = try config.removing(id: row.id)
                try await model.commit(updated, expectedRevision: revision)
            } catch { localError = EditorError.display(error) }
        }
    }
}

private struct FilesAndFoldersButton: View {
    var body: some View {
        Button("Files and Folders…") {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

private struct BackgroundAccess: View {
    let row: VolumeRow
    let revision: String
    let managed: Bool
    let onCheck: (CredentialAvailability.BackgroundAccessStatus) -> Void
    @State private var accessible: CredentialAvailability.BackgroundAccessStatus?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(row.name).font(.headline)
                Spacer()
                if working { ProgressView().controlSize(.small) }
                else if accessible == .verified {
                    Label("Keychain access verified", systemImage: "checkmark.shield").foregroundStyle(LM.sea)
                } else if accessible == .keychainAuthorizationRequired {
                    Label("Keychain approval required", systemImage: "lock").foregroundStyle(.orange)
                } else if accessible == .credentialUnavailable {
                    Label("Saved credential unavailable", systemImage: "key.slash").foregroundStyle(.orange)
                } else if accessible == .unavailable {
                    Label("Background access could not be verified", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            if accessible == .keychainAuthorizationRequired && managed {
                Text("Allow the saved LazyMount item in Keychain to restore unattended access.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Restore Keychain Access…") { Task { await check(true) } }.disabled(working)
            } else if accessible == .credentialUnavailable {
                Text(row.spec.backend == .smb
                     ? "The saved password is unavailable. You can enter it for LazyMount instead."
                     : "Check the Rclone control credential in Keychain.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Button("Check again") { Task { await check(false) } }.disabled(working)
        }.task { await check(false) }
    }
    private func check(_ interactive: Bool) async {
        guard !working else { return }
        working = true
        let result = await CredentialAvailability.backgroundAccess(row.id, revision: revision, authorize: interactive)
        accessible = result
        onCheck(result)
        working = false
    }
}

struct StatusLabel: View {
    let row: VolumeRow

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: row.symbol).foregroundStyle(row.tint).frame(width: 14)
                .accessibilityHidden(true)
            Text(row.status)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(row.tint.opacity(0.11), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

private func activityText(_ state: Activity?) -> LocalizedStringKey {
    switch state {
    case .idle: "None reported"
    case .active: "Active"
    default: "Unknown"
    }
}

private struct VolumeInspector: View {
    @ObservedObject var model: MenuModel
    let row: VolumeRow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DeviceGlyph(backend: row.spec.backend)
            Text(row.name).font(LM.heading).lineLimit(2)
            StatusLabel(row: row)
            if let path = row.finderURL {
                Button {
                    NSWorkspace.shared.open(path)
                } label: {
                    Label("Open in Finder", systemImage: "folder")
                }
            }
            if model.service == .active, row.mutation == nil, row.enabled {
                let dependent = model.rows.first { $0.spec.dependencies.contains(row.id) && $0.presence != .absent }
                if let dependent {
                    Label(dependent.name, systemImage: "link")
                    Text("Disconnect the dependent volume first.").font(.caption)
                }
                HStack(spacing: 8) {
                    if row.presence == .mounted {
                        Button("Disconnect") { model.operate(row.id, .normalUnmount) }
                            .disabled(!row.permits(.normalUnmount))
                        Button("Reconnect") { model.operate(row.id, .normalRemount) }
                            .disabled(!row.permits(.normalRemount))
                    } else if row.presence == .absent {
                        Button("Connect") { model.operate(row.id, .mount) }
                            .disabled(!row.permits(.mount))
                    }
                }
                .controlSize(.small)
                .padding(.top, 6)
            }
            Divider()
            Group {
                field("Protocol") { Text(row.protocolName) }
                field("Engine") { Text(row.engine) }
                field("Mount path") {
                    Text(row.spec.mountPoint).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                field("Connection") {
                    switch row.presence {
                    case .mounted: Text("Mounted")
                    case .absent: Text("Offline")
                    case .unreadable, .occupied: Text("Mount point blocked")
                    case .unknown: Text("Unknown")
                    }
                }
                field("Identity") { Text(row.identityVerified ? "Verified" : "Not verified") }
                field("Read") {
                    switch row.snapshot?.observation.probe {
                    case .passed: Text("Verified")
                    case .failed: Text("Failed")
                    default: Text("Not verified")
                    }
                }
                if row.spec.backend == .rclone {
                    field("Upload queue") { Text(activityText(row.snapshot?.observation.dirtyWrites)) }
                }
                if row.spec.backend == .apfsImage && row.spec.readOnly != true {
                    if row.health == .blocked || row.health == .degraded {
                        if let failure = row.snapshot?.observation.failure, failure != .none {
                            Text(verbatim: failure.rawValue).monospaced()
                        }
                        Text("Stop writes. Check the share and backup before offline verification.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                } else {
                    Text("Directory checks do not test writes or durability.").font(.caption).foregroundStyle(.secondary)
                }
                field("Open handles") { Text(activityText(row.snapshot?.observation.handles)) }
            }
            Group {
                field("Last checked") {
                    if let checked = row.snapshot?.observedAt {
                        Text(checked, format: .dateTime.hour().minute().second())
                            .monospacedDigit()
                    } else { Text("Unknown") }
                }
                field("Operation") {
                    if row.mutation != nil { Text(row.status) } else { Text("None") }
                }
                if row.snapshot?.observation.failure == .permission {
                    FilesAndFoldersButton()
                }
                if row.health != .healthy {
                    Button("Check again", action: model.refresh)
                }
                if !row.spec.dependencies.isEmpty {
                    field("Depends on") {
                        Text(row.spec.dependencies.sorted().map { id in
                            model.rows.first { $0.id == id }?.name ?? id.rawValue
                        }.joined(separator: ", "))
                    }
                }
            }
            Divider()
            if let capacity = row.snapshot?.observation.capacity {
                let total = ByteCountFormatter.string(fromByteCount: Int64(clamping: capacity.totalBytes), countStyle: .file)
                let available = ByteCountFormatter.string(fromByteCount: Int64(clamping: capacity.availableBytes), countStyle: .file)
                field("Volume capacity") { Text(total) }
                field("Volume available") { Text(available) }
            } else {
                field("Volume capacity") { Text("Unknown") }
            }

        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func field<Content: View>(_ label: LocalizedStringKey, @ViewBuilder value: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            value().font(.callout).multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}
