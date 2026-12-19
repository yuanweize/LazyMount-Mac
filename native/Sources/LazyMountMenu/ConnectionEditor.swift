import AppKit
import LazyMountCore
import LazyMountMac
import Network
import SwiftUI

struct ConnectionDraft: Identifiable {
    enum Mode { case adding, editing(MountID), duplicating(MountID) }

    let id = UUID()
    let mode: Mode
    let configuration: NativeConfiguration
    let revision: String
    let mountID: MountID
    let originalSpec: MountSpec?
    let originalProfile: StorageProfile?
    var backend: Backend = .smb
    var name = ""
    var mountPath = ""
    var enabled = true
    var autoMount = true
    var checkInterval = "60"
    var recoveryInterval = "3600"
    var dependencies = Set<MountID>()
    var host = ""
    var smbPort = "445"
    var share = ""
    var smbAccount = ""
    var imagePath = ""
    var volumeUUID = ""
    var rcloneEngine: StorageEngine = .rcloneNFS
    var rcloneExecutable = ""
    var rcloneRemote = ""
    var rcloneConfiguration = ""
    var rcloneCache = ""
    var rcloneArguments = ""
    var rcloneProvider = "rclone"
    var rcloneRCAccount = ""
    var rcloneRCPort = ""
    var rcloneSource = ""
    /// Typed by the user; never stored in the configuration.
    var smbPassword = ""
    /// A LazyMount Keychain item created for this save, after a login test.
    var newCredential: CredentialReference?

    init(mode: Mode, configuration: NativeConfiguration, revision: String) throws {
        self.mode = mode
        self.configuration = configuration
        self.revision = revision
        let sourceID: MountID?
        let duplicate: Bool
        switch mode {
        case .adding:
            sourceID = nil
            duplicate = false
            mountID = MountID(UUID().uuidString.lowercased())
        case .editing(let id):
            sourceID = id
            duplicate = false
            mountID = id
        case .duplicating(let id):
            sourceID = id
            duplicate = true
            mountID = MountID(UUID().uuidString.lowercased())
        }
        let spec = configuration.mounts.first { $0.id == sourceID }
        let profile = sourceID.flatMap { configuration.profile(for: $0) }
        originalSpec = spec
        originalProfile = profile

        guard let sourceID else {
            // Generated control settings: the worker creates the matching
            // Keychain secret on first start, so users never prepare one.
            rcloneRCAccount = "lazymount-" + mountID.rawValue.prefix(8)
            let used = Set((configuration.rcloneEndpoints ?? [:]).values.map(\.port))
            rcloneRCPort = String((49_200...60_999).lazy.map { _ in UInt16.random(in: 49_200...60_999) }
                .first { !used.contains($0) } ?? 49_731)
            return
        }
        guard let spec, let profile else { throw EditorError.serviceUnavailable }
        backend = spec.backend
        name = duplicate ? profile.displayName + " Copy" : profile.displayName
        mountPath = duplicate ? "" : spec.mountPoint
        dependencies = spec.dependencies
        enabled = duplicate ? false : profile.enabled
        autoMount = duplicate ? false : profile.autoMount
        checkInterval = String(profile.checkIntervalSeconds)
        recoveryInterval = String(profile.recoveryIntervalSeconds)
        if let smb = profile.smb {
            host = smb.host
            smbPort = String(smb.port)
            share = smb.share
            smbAccount = smb.account
        }
        if spec.backend == .apfsImage {
            imagePath = duplicate ? "" : spec.expectedSource ?? ""
            volumeUUID = duplicate ? "" : spec.expectedUUID?.uuidString ?? ""
        }
        if let rclone = profile.rclone {
            rcloneEngine = profile.engine
            rcloneExecutable = rclone.executable
            rcloneRemote = rclone.remote
            rcloneConfiguration = rclone.configPath
            rcloneCache = rclone.cachePath
            rcloneArguments = rclone.arguments.joined(separator: "\n")
            rcloneProvider = profile.provider.rawValue
            rcloneSource = duplicate ? "" : spec.expectedSource ?? ""
            if !duplicate, let endpoint = configuration.rcloneEndpoints?[sourceID.rawValue] {
                rcloneRCPort = String(endpoint.port)
                rcloneRCAccount = endpoint.keychainAccount
            }
        }
    }

    var title: LocalizedStringKey {
        switch mode {
        case .adding: "Add Connection"
        case .editing: "Edit Connection"
        case .duplicating: "Duplicate Connection"
        }
    }

    var dependents: [MountSpec] {
        configuration.mounts.filter { $0.id != mountID && $0.backend == .smb }
    }

    func checkedConfiguration() throws -> NativeConfiguration {
        let cleanedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedName.isEmpty, mountPath.hasPrefix("/"),
              let check = Int(checkInterval), (5...86400).contains(check),
              let recovery = Int(recoveryInterval), (0...604800).contains(recovery) else {
            throw EditorError.invalidFields("Enter a name, an absolute mount path and valid monitoring intervals.")
        }
        let source: String
        let pin: UUID?
        let engine: StorageEngine
        let provider: StorageProvider
        let composition: VolumeComposition
        let smb: SMBProfile?
        let rclone: RcloneProfile?
        let endpoint: RcloneEndpoint?
        switch backend {
        case .smb:
            guard let port = UInt16(smbPort), port > 0 else {
                throw EditorError.invalidFields("Enter an SMB port between 1 and 65535.")
            }
            let originalSMB = originalProfile?.smb
            let sameIdentity = originalSMB?.host.caseInsensitiveCompare(host) == .orderedSame &&
                originalSMB?.port == port && originalSMB?.share == share && originalSMB?.account == smbAccount
            let profile = SMBProfile(host: host, port: port, share: share, account: smbAccount,
                                     credential: newCredential ?? (sameIdentity ? originalSMB?.credential : nil))
            guard !smbAccount.isEmpty, !share.isEmpty, !share.contains("/"),
                  let url = profile.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw EditorError.invalidFields("Enter a server, one share name and a Keychain account.")
            }
            components.user = smbAccount
            guard let canonical = components.string, canonical.hasPrefix("smb:") else {
                throw EditorError.invalidFields("The server address or account is invalid.")
            }
            if originalProfile?.smb == profile, let originalSource = originalSpec?.expectedSource {
                source = originalSource
            } else {
                source = String(canonical.dropFirst(4))
            }
            pin = nil
            engine = .netFS
            provider = .smb
            composition = .network
            smb = profile
            rclone = nil
            endpoint = nil
        case .apfsImage:
            guard imagePath.hasPrefix("/"), let uuid = UUID(uuidString: volumeUUID) else {
                throw EditorError.invalidFields("Choose an existing disk image and enter its volume UUID.")
            }
            source = imagePath
            pin = uuid
            engine = .diskImages2
            provider = .local
            composition = imagePath.hasSuffix(".sparsebundle") ? .apfsSparsebundle : .localDiskImage
            smb = nil
            rclone = nil
            endpoint = nil
        case .rclone:
            let args = rcloneArguments.split(whereSeparator: \.isNewline).map(String.init)
            var expected = rcloneSource.trimmingCharacters(in: .whitespaces)
            if expected.isEmpty, rcloneEngine == .rcloneFUSE {
                let volume = args.firstIndex(of: "--volname").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
                expected = "fuse-t:/" + (volume ?? cleanedName)
            }
            guard RcloneArguments.valid(args), !expected.isEmpty else {
                throw EditorError.invalidFields("Enter the expected mount source and supported Rclone arguments.")
            }
            if let port = UInt16(rcloneRCPort), port > 1024, !rcloneRCAccount.isEmpty {
                endpoint = RcloneEndpoint(port: port, vfs: rcloneRemote, keychainAccount: rcloneRCAccount)
            } else if enabled {
                throw EditorError.invalidFields("An enabled Rclone volume requires a protected RC port and Keychain account.")
            } else {
                endpoint = nil
            }
            source = expected
            pin = nil
            engine = rcloneEngine
            provider = StorageProvider(rawValue: rcloneProvider)
            composition = originalProfile?.composition ?? .network
            smb = nil
            rclone = RcloneProfile(executable: rcloneExecutable, remote: rcloneRemote,
                                   configPath: rcloneConfiguration, cachePath: rcloneCache,
                                   arguments: args, reachabilityHint: originalProfile?.rclone?.reachabilityHint)
        }
        let spec = MountSpec(id: mountID, backend: backend, mountPoint: mountPath,
                             expectedSource: source, expectedUUID: pin,
                             dependencies: backend == .apfsImage ? dependencies : [], readOnly: originalSpec?.readOnly)
        let profile = StorageProfile(displayName: cleanedName, enabled: enabled, autoMount: autoMount,
                                     checkIntervalSeconds: check, recoveryIntervalSeconds: recovery,
                                     engine: engine, provider: provider, composition: composition,
                                     smb: smb, rclone: rclone)
        do {
            return try configuration.replacing(mount: spec, profile: profile, rcloneEndpoint: endpoint)
        } catch let error as SettingsError {
            throw error
        } catch {
            throw EditorError.invalidFields("Check the unique mount path, connection identity and backing dependencies.")
        }
    }
}

struct ConnectionEditor: View {
    @ObservedObject var model: MenuModel
    @Environment(\.dismiss) private var dismiss
    @State var draft: ConnectionDraft
    /// Called after a successful save: the saved ID and whether the user asked
    /// to continue with an APFS disk image on this share.
    var onSaved: ((MountID, Bool) -> Void)? = nil
    @State private var connectAfterSave = true
    @State private var createImageNext = false
    @State private var step = Step.profile
    @State private var advanced = false
    @State private var busy = false
    @State private var testState: TestState = .idle
    @State private var imageScanMessage: LocalizedStringKey?
    @State private var validation: String?
    @State private var catalog: RcloneProviderCatalog?
    @State private var schemaUnavailable = false
    @State private var installations: [RcloneInstallation]?
    @State private var dependencyMessage: LocalizedStringKey?
    @State private var dependencyInstall: Task<Void, Never>?
    @State private var dependencyProgress: Double?
    @State private var showProviderFields = false
    @State private var providerVariant: String?

    private enum Step: Int, CaseIterable {
        case profile, endpoint, volume, review

        var title: LocalizedStringKey {
            switch self {
            case .profile: "Profile"
            case .endpoint: "Connection"
            case .volume: "Mount and Policy"
            case .review: "Review"
            }
        }
    }

    private enum TestState {
        case idle, running, reachable, authenticated, rejected(LocalizedStringKey), failed
        var isRunning: Bool { if case .running = self { true } else { false } }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                DeviceGlyph(backend: draft.backend, size: 40)
                Text(draft.title).font(LM.title).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("\(step.rawValue + 1) of \(Step.allCases.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(18)
            HStack(spacing: 5) {
                ForEach(Step.allCases, id: \.rawValue) { stage in
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 4) {
                            if stage.rawValue < step.rawValue {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(draft.backend.hue)
                            }
                            Text(stage.title).font(.caption.weight(stage == step ? .bold : .medium))
                                .foregroundStyle(stage == step ? .primary : .secondary)
                        }
                        Capsule().fill(stage.rawValue <= step.rawValue ? draft.backend.hue : Color.secondary.opacity(0.15))
                            .frame(height: 3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(stage == step ? .isSelected : [])
                }
            }.padding(.horizontal, 18)
            if step == .profile {
                profilePage
            } else {
                Form {
                    switch step {
                    case .profile: EmptyView()
                    case .endpoint: endpointPage
                    case .volume: mountPage
                    case .review: reviewPage
                    }
                }
                .formStyle(.grouped).scrollContentBackground(.hidden)
            }
            if let validation {
                Text(validation).foregroundStyle(.red).padding(.horizontal, 18).padding(.bottom, 8)
            }
            Divider()
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if step != .profile {
                    Button("Back") {
                        if let previous = Step(rawValue: step.rawValue - 1) { step = previous }
                        validation = nil
                    }
                }
                if step == .review {
                    Button("Save Connection", action: save)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Continue", action: advance)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .disabled(busy).controlSize(.large)
            .padding(16)
        }
        .frame(width: 560, height: step == .profile ? 448 : 515)
        .background { WorkspaceBackdrop() }
        .tint(LM.tint)
        .onChange(of: draft.name) { _ in
            if step == .profile { validation = nil }
        }
        .onChange(of: draft.host) { _ in testState = .idle }
        .onChange(of: draft.smbPassword) { _ in testState = .idle }
        .onChange(of: draft.smbAccount) { _ in testState = .idle }
        .onChange(of: draft.share) { _ in testState = .idle }
        .onChange(of: draft.smbPort) { _ in testState = .idle }
        .onChange(of: draft.rcloneProvider) { _ in providerVariant = nil }
        .onDisappear { dependencyInstall?.cancel() }
        .task(id: draft.backend) {
            if draft.backend == .rclone, installations == nil { await detectRclone() }
        }
        .task(id: draft.rcloneExecutable) {
            let path = draft.rcloneExecutable
            catalog = nil
            schemaUnavailable = false
            guard draft.backend == .rclone, !path.isEmpty else { schemaUnavailable = true; return }
            do {
                try await Task.sleep(for: .milliseconds(300))
                let result = try await RcloneProviderCatalog.discover(executable: path)
                guard !Task.isCancelled else { return }
                catalog = result
            } catch { if !Task.isCancelled { schemaUnavailable = true } }
        }
    }

    private var profilePage: some View {
        VStack(alignment: .leading, spacing: 14) {
            LabeledContent("Name") {
                TextField("Name", text: $draft.name).labelsHidden().accessibilityLabel("Name").textFieldStyle(.roundedBorder)
                    .controlSize(.large)
            }.surface(14)
            switch draft.mode {
            case .adding:
                Text("Storage type").font(.headline)
                HStack(spacing: 12) {
                    ForEach([Backend.smb, .apfsImage, .rclone], id: \.self) { backend in
                        let chosen = draft.backend == backend
                        Button {
                            draft.backend = backend
                        } label: {
                            VStack(spacing: 10) {
                                DeviceGlyph(backend: backend, size: 49)
                                Text(backend == .rclone ? "Rclone" : kind(backend)).font(.body.weight(.medium))
                                    .lineLimit(2).multilineTextAlignment(.center).frame(height: 36)
                            }
                            .frame(maxWidth: .infinity).surface(14, selected: chosen)
                            .overlay(alignment: .topTrailing) {
                                if chosen {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(backend.hue).padding(9)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(Lift())
                        .help(Text(kind(backend)))
                        .accessibilityLabel(Text(kind(backend)))
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                    }
                }
            case .editing, .duplicating:
                HStack {
                    DeviceGlyph(backend: draft.backend)
                    LabeledContent("Storage type") { Text(kindName) }
                }.surface()
            }
        }.padding(18).frame(maxHeight: .infinity)
    }

    @ViewBuilder private var endpointPage: some View {
        switch draft.backend {
        case .smb:
            Section("SMB server") {
                TextField("Server", text: $draft.host, prompt: Text("mac.local"))
                TextField("Port", text: $draft.smbPort)
                TextField("Share", text: $draft.share)
                TextField("Account", text: $draft.smbAccount)
                SecureField("Password", text: $draft.smbPassword).textContentType(.password)
                Text(draft.originalProfile?.smb == nil
                     ? "LazyMount tests the login, then saves the password in your Keychain for the background service."
                     : "Leave empty to keep the saved password. A new password is tested before it replaces the old one.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Test Connection", action: testServer).disabled(testState.isRunning)
                    switch testState {
                    case .idle: EmptyView()
                    case .running: ProgressView().controlSize(.small)
                    case .reachable: Label("TCP connection verified", systemImage: "checkmark.circle")
                    case .authenticated: Label("Login verified", systemImage: "checkmark.circle")
                    case .rejected(let reason): Label(reason, systemImage: "exclamationmark.circle")
                    case .failed: Label("Server or port unreachable", systemImage: "exclamationmark.circle")
                    }
                }
            }
        case .apfsImage:
            Section("Existing disk image") {
                HStack {
                    TextField("Image path", text: $draft.imagePath)
                    Button("Choose…") { choosePath(for: \ConnectionDraft.imagePath, directory: false) }
                }
                TextField("Volume UUID", text: $draft.volumeUUID)
                Button("Identify Attached Image", action: identifyImage)
                    .disabled(draft.imagePath.isEmpty)
                if let imageScanMessage { Text(imageScanMessage).font(.caption).foregroundStyle(.secondary) }
                LabeledContent("Mount engine") { Text("DiskImages2") }
                ForEach(draft.dependents, id: \.id) { target in
                    let name = draft.configuration.profile(for: target.id)?.displayName ?? target.id.rawValue
                    Toggle(isOn: Binding(
                        get: { draft.dependencies.contains(target.id) },
                        set: { toggle in
                            if toggle { draft.dependencies.insert(target.id) }
                            else { draft.dependencies.remove(target.id) }
                        }
                    )) {
                        Text("Use \(name) as the backing mount")
                    }
                }
            }
        case .rclone:
            Section("Existing Rclone remote") {
                TextField("Remote and path", text: $draft.rcloneRemote, prompt: Text("remote:folder"))
                TextField("Rclone configuration", text: $draft.rcloneConfiguration)
                TextField("VFS cache path", text: $draft.rcloneCache)
                Picker("Mount engine", selection: $draft.rcloneEngine) {
                    Text("Rclone NFS").tag(StorageEngine.rcloneNFS)
                    Text("Rclone FUSE").tag(StorageEngine.rcloneFUSE)
                }
            }
            sharedRcloneSection
            providerSection
            Section {
                DisclosureGroup("Control endpoint (generated)") {
                    TextField("Loopback RC port", text: $draft.rcloneRCPort)
                    TextField("RC Keychain account", text: $draft.rcloneRCAccount)
                    TextField("Expected mount source", text: $draft.rcloneSource,
                              prompt: Text(draft.rcloneEngine == .rcloneFUSE ? "Automatic for FUSE-T" : "Required"))
                }
                Text("LazyMount creates the control password in your Keychain when the mount first starts. Remote credentials stay in your Rclone configuration.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var sharedRcloneSection: some View {
        Section("Shared Rclone") {
            if let installations {
                ForEach(installations) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Rclone \(item.version) · \(item.architecture)")
                            Text(item.executable)
                                .font(.caption).foregroundStyle(.secondary)
                                .truncationMode(.middle).lineLimit(1)
                        }
                        Spacer()
                        if draft.rcloneExecutable == item.entry || draft.rcloneExecutable == item.executable {
                            Label("Selected", systemImage: "checkmark").font(.caption)
                        } else {
                            Button("Use Rclone") { draft.rcloneExecutable = item.entry }
                                .disabled(!item.supports(draft.rcloneEngine))
                        }
                    }
                    LabeledContent("Installation source") { Text(Self.origin(item.origin)) }
                }
                if draft.rcloneEngine == .rcloneNFS && !installations.contains(where: { $0.supports(.rcloneNFS) }) {
                    Menu("Install Shared Rclone") {
                        Button("System command directory") { installRclone(at: .system) }
                        Button("My command directory") { installRclone(at: .user) }
                    }
                    .disabled(busy)
                    Text("Choose where to install the verified release. Existing installations are preserved.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                ProgressView("Checking shared installations").controlSize(.small)
            }
            HStack {
                TextField("Executable", text: $draft.rcloneExecutable)
                Button("Choose…") { choosePath(for: \ConnectionDraft.rcloneExecutable, directory: false) }
                Button("Check") { Task { await detectRclone() } }.disabled(busy)
            }
            if let dependencyMessage { Text(dependencyMessage).foregroundStyle(.secondary) }
            if dependencyInstall != nil {
                HStack {
                    if let dependencyProgress { ProgressView(value: dependencyProgress) }
                    else { ProgressView().controlSize(.small) }
                    Button("Cancel Installation") { dependencyInstall?.cancel() }
                }
                .accessibilityLabel("Shared Rclone installation")
            }
        }
    }

    private static func origin(_ source: RcloneInstallation.Origin) -> LocalizedStringKey {
        switch source {
        case .homebrew: "Homebrew"
        case .macPortsPrefix: "MacPorts layout"
        case .officialRelease: "Verified official release"
        case .legacyPrivate: "Previous LazyMount installation"
        case .userSelected: "User-selected executable"
        case .unknown: "Installation source unverified"
        }
    }

    private func detectRclone() async {
        let current = draft.rcloneExecutable
        let found = (try? await RcloneDependencies.discover(preferredPath: current.isEmpty ? nil : current)) ?? []
        guard !Task.isCancelled else { return }
        installations = found
        if draft.rcloneExecutable.isEmpty, let match = found.first(where: { $0.supports(draft.rcloneEngine) }) {
            draft.rcloneExecutable = match.entry
        }
    }

    private func identifyImage() {
        let path = draft.imagePath
        imageScanMessage = "Checking image identity…"
        Task {
            do {
                let identity = try await WorkerProcess().inspectAttachedImage(at: path)
                guard draft.imagePath == path else { return }
                if let identity, identity.backend == "DiskImages2" {
                    draft.volumeUUID = identity.uuid.uuidString
                    imageScanMessage = "DiskImages2 image identity verified."
                } else {
                    imageScanMessage = "No matching DiskImages2 attachment. Enter the known volume UUID to import offline."
                }
            } catch {
                guard draft.imagePath == path else { return }
                imageScanMessage = "The attached image could not be identified safely."
            }
        }
    }

    private func installRclone(at location: RcloneDependencies.InstallLocation) {
        busy = true
        dependencyMessage = "Installing shared Rclone…"
        dependencyProgress = nil
        dependencyInstall = Task {
            defer {
                busy = false
                dependencyInstall = nil
                dependencyProgress = nil
            }
            do {
                let installed = try await RcloneDependencies.installForNFS(at: location) { fraction in
                    Task { @MainActor in
                        if dependencyInstall != nil { dependencyProgress = fraction }
                    }
                }
                draft.rcloneExecutable = installed.entry
                dependencyMessage = installed.entry.contains("/.local/bin/")
                    ? "Rclone is available to LazyMount. Add ~/.local/bin to your Terminal PATH if needed."
                    : "Shared Rclone is ready."
                await detectRclone()
            } catch SharedDependencyError.destinationOccupied {
                dependencyMessage = "The destination already contains an executable. Select an existing compatible installation."
            } catch SharedDependencyError.checksumMismatch {
                dependencyMessage = "The Rclone download did not match the verified release checksum."
            } catch SharedDependencyError.unsafeDestination {
                dependencyMessage = "This directory is not writable by LazyMount. Choose your command directory or select a system installation."
            } catch where Task.isCancelled {
                dependencyMessage = "Shared Rclone installation cancelled."
            } catch {
                dependencyMessage = "Shared Rclone could not be installed. Check your connection and folder permissions."
            }
        }
    }

    private var mountPage: some View {
        Group {
            Section("Finder volume") {
                HStack {
                    TextField("Mount path", text: $draft.mountPath, prompt: Text("/Volumes/Storage"))
                    Button("Choose…") { choosePath(for: \ConnectionDraft.mountPath, directory: true) }
                }
                Toggle("Enable volume", isOn: $draft.enabled)
                Toggle("Mount automatically", isOn: $draft.autoMount)
                    .disabled(!draft.enabled)
            }
            Section("Monitoring") {
                TextField("Check interval in seconds", text: $draft.checkInterval)
                TextField("Recovery interval in seconds", text: $draft.recoveryInterval)
            }
            if draft.backend == .rclone {
                Section("Advanced") {
                    DisclosureGroup("Show provider and mount options", isExpanded: $advanced) {
                        Text("Mount arguments, one token per line")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $draft.rcloneArguments)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 65)
                            .accessibilityLabel("Rclone mount arguments")
                    }
                }
            }
        }
    }

    @ViewBuilder private var providerSection: some View {
        Section("Provider") {
            if let catalog {
                let definitions = catalog.definitions.filter { !$0.hidden }
                Picker("Remote type", selection: $draft.rcloneProvider) {
                    if !definitions.contains(where: { $0.id == draft.rcloneProvider }) {
                        Text("Configured Rclone remote").tag(draft.rcloneProvider)
                    }
                    ForEach(definitions) { definition in
                        Text(definition.displayName).tag(definition.id)
                    }
                }
                if let definition = catalog[StorageProvider(rawValue: draft.rcloneProvider)] {
                    DisclosureGroup("Provider options", isExpanded: $showProviderFields) {
                        Toggle("Include advanced options", isOn: $advanced)
                        if let variant = definition.fields(advanced: false).first(where: { $0.name == "provider" }),
                           !variant.choices.isEmpty {
                            Picker("Service variant", selection: $providerVariant) {
                                Text("Default").tag(String?.none)
                                ForEach(variant.choices, id: \.value) { choice in
                                    Text(choice.label).tag(Optional(choice.value))
                                }
                            }
                        }
                        ForEach(definition.fields(advanced: advanced, variant: providerVariant)) { field in
                            LabeledContent(field.label) {
                                Text(fieldDetail(field))
                                    .foregroundStyle(.secondary)
                            }
                            .help(field.help)
                        }
                    }
                }
            } else if schemaUnavailable {
                Text("Installed Rclone provider catalog unavailable").foregroundStyle(.secondary)
            } else {
                ProgressView("Reading Rclone providers").controlSize(.small)
            }
        }
    }

    private func fieldDetail(_ field: ProviderField) -> LocalizedStringKey {
        if field.kind == .secret { return "Credential in the original remote" }
        return field.isRequired ? "Required by provider" : "Optional"
    }

    private var reviewPage: some View {
        Section("Connection summary") {
            LabeledContent("Name", value: draft.name)
            LabeledContent("Storage type") { Text(kindName) }
            LabeledContent("Mount path", value: draft.mountPath)
            if draft.backend == .smb {
                LabeledContent("Share", value: draft.share)
                LabeledContent("Server", value: draft.host)
            }
            if draft.backend == .rclone {
                LabeledContent("Remote", value: draft.rcloneRemote)
            }
            if !draft.dependencies.isEmpty {
                ForEach(draft.dependencies.sorted(), id: \.self) { dependency in
                    LabeledContent("Backing volume", value: draft.configuration.profile(for: dependency)?.displayName ??
                                   dependency.rawValue)
                }
            }
            LabeledContent("Automatic mount") { Text(draft.autoMount && draft.enabled ? "On" : "Off") }
            if case .adding = draft.mode, draft.enabled {
                Toggle("Connect after saving", isOn: $connectAfterSave)
                if draft.backend == .smb {
                    Toggle("Create an APFS disk image on this share next", isOn: $createImageNext)
                        .disabled(!connectAfterSave)
                }
            }
        }
    }

    private var kindName: LocalizedStringKey { kind(draft.backend) }

    private func kind(_ backend: Backend) -> LocalizedStringKey {
        switch backend {
        case .smb: "SMB share"
        case .apfsImage: "APFS disk image"
        case .rclone: "Existing Rclone remote"
        }
    }

    private func advance() {
        validation = nil
        if step == .profile && draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            validation = "Enter a display name for this connection."
            return
        }
        if step == .volume {
            do { _ = try draft.checkedConfiguration() }
            catch {
                validation = EditorError.display(error)
                return
            }
        }
        if let next = Step(rawValue: step.rawValue + 1) { step = next }
    }

    private func save() {
        busy = true
        validation = nil
        Task {
            defer { busy = false }
            do {
                if draft.backend == .rclone, draft.enabled {
                    guard let installation = try? await RcloneDependencies.inspect(draft.rcloneExecutable),
                          installation.supports(draft.rcloneEngine) else {
                        throw EditorError.invalidFields("Choose a compatible Rclone executable for this mount engine.")
                    }
                    draft.rcloneExecutable = installation.entry
                }
                var replaced: CredentialReference?
                if draft.backend == .smb, !draft.smbPassword.isEmpty {
                    let candidate = try draft.checkedConfiguration()
                    guard let smb = candidate.profile(for: draft.mountID)?.smb else { throw EditorError.serviceUnavailable }
                    let unsaved = SMBProfile(host: smb.host, port: smb.port, share: smb.share, account: smb.account, credential: nil)
                    let login = await CredentialAvailability.smbAuthentication(unsaved, password: draft.smbPassword)
                    guard login == .verified else {
                        testState = .rejected(Self.loginMessage(login))
                        throw EditorError.invalidFields("The login test failed. Nothing was saved.")
                    }
                    replaced = draft.originalProfile?.smb?.credential
                    draft.newCredential = try await SMBCredentialProvisioning.prepare(for: unsaved, password: draft.smbPassword)
                }
                do {
                    try await model.commit(draft.checkedConfiguration(), expectedRevision: draft.revision)
                } catch {
                    if let created = draft.newCredential { await SMBCredentialProvisioning.forgetUncommitted(created) }
                    draft.newCredential = nil
                    throw error
                }
                draft.smbPassword = ""
                if let replaced, replaced != draft.newCredential { await SMBCredentialProvisioning.forgetUncommitted(replaced) }
                if draft.newCredential != nil, draft.enabled, case .editing = draft.mode {
                    // Credentials changed for an existing connection: clear a credential
                    // wait at once instead of waiting for the next retry window.
                    if let row = model.rows.first(where: { $0.id == draft.mountID }), row.presence != .mounted {
                        model.operate(draft.mountID, .mount)
                    }
                }
                if case .adding = draft.mode, draft.enabled, connectAfterSave {
                    // Save and mount: an explicit request, independent of whether
                    // automatic maintenance is paused.
                    if model.rows.first(where: { $0.id == draft.mountID })?.presence != .mounted {
                        model.operate(draft.mountID, .mount)
                    }
                }
                onSaved?(draft.mountID, draft.backend == .smb && connectAfterSave && createImageNext)
                dismiss()
            } catch { validation = EditorError.display(error) }
        }
    }

    private func choosePath(for key: WritableKeyPath<ConnectionDraft, String>, directory: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = directory
        panel.canChooseFiles = !directory
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            draft[keyPath: key] = url.resolvingSymlinksInPath().path
        }
    }

    private func testServer() {
        guard let port = UInt16(draft.smbPort), port > 0, !draft.host.isEmpty else {
            testState = .failed
            return
        }
        let requestedHost = draft.host
        let requestedPort = draft.smbPort
        testState = .running
        let password = draft.smbPassword
        let saved = draft.originalProfile?.smb
        let profile = SMBProfile(host: draft.host, port: port, share: draft.share, account: draft.smbAccount,
                                 credential: password.isEmpty && saved?.host == draft.host && saved?.port == port &&
                                    saved?.share == draft.share && saved?.account == draft.smbAccount ? saved?.credential : nil)
        Task {
            let reachable = await EndpointCheck.tcp(host: requestedHost, port: port)
            guard draft.host == requestedHost, draft.smbPort == requestedPort else { return }
            guard reachable else { testState = .failed; return }
            // Without a typed or saved password only TCP can be verified.
            guard !draft.share.isEmpty, !draft.smbAccount.isEmpty,
                  !password.isEmpty || profile.credential != nil else { testState = .reachable; return }
            let login = await CredentialAvailability.smbAuthentication(profile, password: password.isEmpty ? nil : password)
            guard draft.host == requestedHost, draft.smbPort == requestedPort else { return }
            testState = login == .verified ? .authenticated : .rejected(Self.loginMessage(login))
        }
    }

    static func loginMessage(_ result: SMBAuthenticationResult) -> LocalizedStringKey {
        switch result {
        case .verified: "Login verified"
        case .networkUnreachable: "Server unreachable"
        case .authenticationFailed: "Account or password rejected"
        case .accessDenied: "Account cannot open this share"
        case .shareNotFound: "Share not found"
        case .credentialMissing: "No saved password"
        case .keychainApprovalRequired: "Keychain approval required"
        case .failed: "Login could not be completed"
        }
    }
}

private enum EndpointCheck {
    static func tcp(host: String, port: UInt16) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: port), host.utf8.count <= 255,
              !host.contains("/"), host.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else { return false }
        let queue = DispatchQueue(label: "org.lazymount.native.ui.endpoint")
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        return await withCheckedContinuation { continuation in
            let result = ResultSlot(connection: connection, continuation: continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: result.finish(true)
                case .failed, .cancelled: result.finish(false)
                default: break
                }
            }
            queue.asyncAfter(deadline: .now() + .seconds(4)) { result.finish(false) }
            connection.start(queue: queue)
        }
    }

    private final class ResultSlot: @unchecked Sendable {
        private let connection: NWConnection
        // Every completion executes serially on the connection's queue.
        private var continuation: CheckedContinuation<Bool, Never>?

        init(connection: NWConnection, continuation: CheckedContinuation<Bool, Never>) {
            self.connection = connection
            self.continuation = continuation
        }

        func finish(_ reachable: Bool) {
            guard let continuation else { return }
            self.continuation = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation.resume(returning: reachable)
        }
    }
}
