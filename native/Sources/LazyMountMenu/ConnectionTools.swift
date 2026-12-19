import LazyMountCore
import LazyMountMac
import SwiftUI

/// One result per layer, so a working Keychain read is never shown as a
/// working connection. Every result comes from a real check in the worker the
/// background service uses, or from the service's own mount observation.
enum LayerResult: Equatable {
    case notChecked, running, passed, failed(LocalizedStringKey), skipped(LocalizedStringKey)

    static func == (lhs: LayerResult, rhs: LayerResult) -> Bool {
        switch (lhs, rhs) {
        case (.notChecked, .notChecked), (.running, .running), (.passed, .passed): true
        case (.failed, .failed), (.skipped, .skipped): true
        default: false
        }
    }
}

struct ConnectionTools: View {
    @ObservedObject var model: MenuModel
    let row: VolumeRow
    @State private var network = LayerResult.notChecked
    @State private var remote = LayerResult.notChecked
    @State private var keychain = LayerResult.notChecked
    @State private var keychainStatus: CredentialAvailability.BackgroundAccessStatus?
    @State private var smbResult: SMBAuthenticationResult?
    @State private var rcloneResult: RcloneRemoteResult?
    @State private var working = false
    @State private var note: LocalizedStringKey?
    @State private var updating = false

    private var smb: SMBProfile? { model.configuration?.profile(for: row.id)?.smb }
    private var rclone: RcloneProfile? { model.configuration?.profile(for: row.id)?.rclone }
    private var canMutate: Bool { model.service == .active }

    var body: some View {
        if row.spec.backend != .apfsImage {
            VStack(alignment: .leading, spacing: 6) {
                layer("Network", network)
                layer(row.spec.backend == .smb ? "Server login" : "Remote login", remote)
                layer(row.spec.backend == .smb ? "Background password access" : "Background control access", keychain)
                LabeledContent {
                    StatusLabel(row: row)
                } label: { Text("Mount") }
                if let note { Label(note, systemImage: "info.circle").font(.caption).fixedSize(horizontal: false, vertical: true) }
                ViewThatFits(in: .horizontal) {
                    HStack { actions }
                    VStack(alignment: .leading) { actions }
                }
                .disabled(working)
            }
            .sheet(isPresented: $updating) {
                if let smb {
                    CredentialUpdateView(model: model, row: row, profile: smb) { saved in
                        if saved { Task { await test() ; await connectIfNeeded() } }
                    }
                }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Test Connection") { Task { await test() } }
        if row.spec.backend == .smb {
            Button("Update Credentials…") { updating = true }.disabled(smb == nil)
        }
        if row.presence == .mounted {
            Button("Reconnect") { model.operate(row.id, .normalRemount) }
                .disabled(!canMutate || !row.permits(.normalRemount))
        } else {
            Button("Connect") { model.operate(row.id, .mount) }
                .disabled(!canMutate || !row.permits(.mount))
        }
        Button("Repair Connection") { Task { await repair() } }.disabled(!canMutate)
        if working { ProgressView().controlSize(.small) }
    }

    private func layer(_ title: LocalizedStringKey, _ result: LayerResult) -> some View {
        LabeledContent {
            switch result {
            case .notChecked: Text("Not checked").foregroundStyle(.secondary)
            case .running: ProgressView().controlSize(.small)
            case .passed: Label("Passed", systemImage: "checkmark.circle").foregroundStyle(LM.sea)
            case .failed(let reason): Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            case .skipped(let reason): Text(reason).foregroundStyle(.secondary)
            }
        } label: { Text(title) }
    }

    @MainActor private func test() async {
        working = true
        note = nil
        defer { working = false }
        network = .running; remote = .running; keychain = .running
        if let revision = model.revision {
            let status = await CredentialAvailability.backgroundAccess(row.id, revision: revision)
            keychainStatus = status
            keychain = switch status {
            case .verified: .passed
            case .keychainAuthorizationRequired: .failed("Keychain approval required")
            case .credentialUnavailable: .failed("No saved credential")
            case .unavailable: .failed("Could not be checked")
            }
        } else { keychain = .skipped("Service unavailable") }
        if let smb {
            let result = await CredentialAvailability.smbAuthentication(smb)
            smbResult = result
            switch result {
            case .verified: network = .passed; remote = .passed
            case .networkUnreachable: network = .failed("Server unreachable"); remote = .skipped("Not reached")
            case .authenticationFailed: network = .passed; remote = .failed("Account or password rejected")
            case .accessDenied: network = .passed; remote = .failed("Account cannot open this share")
            case .shareNotFound: network = .passed; remote = .failed("Share not found")
            case .credentialMissing: network = .passed; remote = .skipped("No saved password")
            case .keychainApprovalRequired: network = .passed; remote = .skipped("Needs Keychain approval first")
            case .failed: network = .passed; remote = .failed("Login could not be completed")
            }
        } else if let rclone {
            let result = await RcloneRemoteCheck.run(rclone)
            rcloneResult = result
            switch result {
            case .verified: network = .passed; remote = .passed
            case .networkUnreachable: network = .failed("Remote unreachable"); remote = .skipped("Not reached")
            case .authenticationFailed: network = .passed; remote = .failed("Provider rejected the login")
            case .pathNotFound: network = .passed; remote = .failed("Remote path not found")
            case .configurationLocked:
                network = .skipped("Not checked"); remote = .failed("Rclone configuration is encrypted")
            case .executableUnavailable:
                network = .skipped("Not checked"); remote = .failed("Rclone executable unavailable")
            case .failed: network = .skipped("Not checked"); remote = .failed("Remote check failed")
            }
        }
    }

    /// Fix the first failing layer, in order. Never forces an unmount.
    @MainActor private func repair() async {
        await test()
        if network != .passed && network != .notChecked {
            note = "Check the network or server first. LazyMount retries automatically when it returns."
            return
        }
        if keychainStatus == .keychainAuthorizationRequired || smbResult == .keychainApprovalRequired,
           let revision = model.revision {
            working = true
            let granted = await CredentialAvailability.backgroundAccess(row.id, revision: revision, authorize: true)
            working = false
            if granted != .verified {
                note = "Keychain access was not granted. Use Update Credentials to save a new password."
                return
            }
            await test()
        }
        if row.spec.backend == .smb, smbResult == .authenticationFailed || smbResult == .credentialMissing ||
            keychainStatus == .credentialUnavailable {
            updating = true
            return
        }
        if remote != .passed {
            note = "The remote rejected access. Fix the account or remote configuration, then test again."
            return
        }
        await connectIfNeeded()
    }

    @MainActor private func connectIfNeeded() async {
        if row.presence == .mounted && row.health == .healthy {
            note = "No repair needed. The connection is healthy."
        } else if row.presence == .mounted, row.permits(.normalRemount) {
            model.operate(row.id, .normalRemount)
            note = "Reconnect requested. Watch the status above for the result."
        } else if row.permits(.mount) {
            model.operate(row.id, .mount)
            note = "Connect requested. Watch the status above for the result."
        } else {
            note = "The service cannot connect this storage right now. See Activity for details."
        }
    }
}

/// Saves a typed SMB password only after a real login with it succeeded. The
/// service's own worker creates the Keychain item, so the background service
/// can read it without another approval.
struct CredentialUpdateView: View {
    @ObservedObject var model: MenuModel
    let row: VolumeRow
    let profile: SMBProfile
    let completion: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var working = false
    @State private var message: LocalizedStringKey?
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Heading(title: "Update Credentials", symbol: "key")
            Text(verbatim: "\(profile.account)@\(profile.host)/\(profile.share)").font(.headline)
            Text("LazyMount tests the password with a separate login before saving it in your Keychain for the background service.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            SecureField("Password", text: $password).textContentType(.password).disabled(working || saved)
            if working { ProgressView("Testing login").controlSize(.small) }
            if let message {
                Label(message, systemImage: saved ? "checkmark.circle" : "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button(saved ? "Done" : "Cancel") { dismiss(); completion(saved) }.keyboardShortcut(.cancelAction)
                Spacer()
                if !saved {
                    Button("Test and Save", action: save).keyboardShortcut(.defaultAction)
                        .disabled(password.isEmpty || working)
                }
            }.controlSize(.large)
        }
        .padding(24).frame(width: 480, alignment: .leading)
        .background { WorkspaceBackdrop() }
        .tint(LM.tint)
        .interactiveDismissDisabled(working)
    }

    private func save() {
        let typed = password
        working = true
        message = nil
        Task {
            defer { working = false }
            let unsaved = SMBProfile(host: profile.host, port: profile.port, share: profile.share,
                                     account: profile.account, credential: nil)
            switch await CredentialAvailability.smbAuthentication(unsaved, password: typed) {
            case .verified: break
            case .networkUnreachable: message = "The server could not be reached. Nothing was saved."; return
            case .authenticationFailed: message = "The server rejected this account or password. Nothing was saved."; return
            case .accessDenied: message = "This account cannot open the share. Nothing was saved."; return
            case .shareNotFound: message = "The server has no share with this name. Nothing was saved."; return
            default: message = "The login test did not complete. Nothing was saved."; return
            }
            do {
                message = try await CredentialStore.save(typed, for: row.id, model: model)
                password = ""
                saved = true
            } catch {
                message = "macOS did not allow LazyMount to store this credential."
            }
        }
    }
}

enum CredentialStore {
    /// Creates a LazyMount-managed item with the service's worker and points
    /// the connection at it. A previous managed item is removed afterwards.
    @MainActor static func save(_ password: String, for id: MountID, model: MenuModel) async throws -> LocalizedStringKey {
        let (configuration, revision) = try await model.configurationSnapshot()
        guard let spec = configuration.mounts.first(where: { $0.id == id }),
              let profile = configuration.profile(for: id), let smb = profile.smb else { throw EditorError.serviceUnavailable }
        let reference = try await SMBCredentialProvisioning.prepare(for: smb, password: password)
        if model.service == .observing {
            // The observing service verifies with a fresh session and saves itself.
            guard let operation = try await model.beginSMBCredentialVerification(id, revision: revision, reference: reference)
            else {
                await SMBCredentialProvisioning.forgetUncommitted(reference)
                throw EditorError.serviceUnavailable
            }
            if case .saved = try await model.awaitSMBCredentialVerification(operation) {
                return "Password verified and saved for the background service."
            }
            await SMBCredentialProvisioning.forgetUncommitted(reference)
            throw EditorError.serviceUnavailable
        }
        guard let updated = profile.withSMBCredential(reference) else {
            await SMBCredentialProvisioning.forgetUncommitted(reference)
            throw EditorError.serviceUnavailable
        }
        do {
            let next = try configuration.replacing(mount: spec, profile: updated,
                                                   rcloneEndpoint: configuration.rcloneEndpoints?[id.rawValue])
            try await model.commit(next, expectedRevision: revision)
        } catch {
            await SMBCredentialProvisioning.forgetUncommitted(reference)
            throw error
        }
        if let previous = smb.credential, previous != reference {
            // Refused by the worker while any saved profile still uses it.
            await SMBCredentialProvisioning.forgetUncommitted(previous)
        }
        return "Password verified and saved for the background service."
    }
}
