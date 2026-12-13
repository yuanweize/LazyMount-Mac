import LazyMountCore
import LazyMountIPC
import LazyMountMac
import SwiftUI

struct SMBAuthorizationView: View {
    @ObservedObject var model: MenuModel
    let row: VolumeRow
    @Environment(\.dismiss) private var dismiss
    @State private var enteredPassword = ""
    @State private var showPasswordEntry = false
    @State private var verifying = false
    @State private var verified = false
    @State private var message: LocalizedStringKey?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Heading(title: "Authorize Background SMB Access", symbol: "lock.shield")
            Text(row.name).font(.headline)
            Text("LazyMount checks a separate read-only session before saving access for the background service. Your existing Keychain entry remains untouched.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if showPasswordEntry {
                SecureField("SMB password", text: $enteredPassword)
                    .textContentType(.password)
            }
            if verifying {
                ProgressView("Waiting for authorization and verification").controlSize(.small)
            }
            if let message {
                Label(message, systemImage: verified ? "checkmark.circle" : "info.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button(verified ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if !verified && showPasswordEntry {
                    Button("Verify Password") {
                        let input = enteredPassword
                        enteredPassword = ""
                        verify(input)
                    }.keyboardShortcut(.defaultAction).disabled(enteredPassword.isEmpty || verifying)
                } else if !verified {
                    Button("Enter Password…") { showPasswordEntry = true }.disabled(verifying)
                    Button("Use Saved Password") { verify(nil) }.keyboardShortcut(.defaultAction).disabled(verifying)
                }
            }.disabled(verifying).controlSize(.large)
        }
        .padding(24)
        .frame(width: 520, alignment: .leading)
        .background { WorkspaceBackdrop() }
        .tint(LM.tint)
        .interactiveDismissDisabled(verifying)
    }

    private func verify(_ input: String?) {
        verifying = true
        message = nil
        Task {
            defer { verifying = false }
            var candidate: CredentialReference?
            var requestAttempted = false
            do {
                let (configuration, revision) = try await model.configurationSnapshot()
                guard let profile = configuration.profile(for: row.id)?.smb else { throw EditorError.serviceUnavailable }
                let reference = try await SMBCredentialProvisioning.prepare(for: profile, password: input)
                candidate = reference
                requestAttempted = true
                guard let operation = try await model.beginSMBCredentialVerification(row.id, revision: revision,
                                                                                     reference: reference) else {
                    await SMBCredentialProvisioning.forgetUncommitted(reference)
                    message = "Credential verification is unavailable. Check the service mode and current configuration."
                    return
                }
                switch try await model.awaitSMBCredentialVerification(operation) {
                case .saved:
                    verified = true
                    message = "Background authentication verified. The read-only test mount was removed."
                case .failed(let reason):
                    if reason != "operationRecoveryRequired" { await SMBCredentialProvisioning.forgetUncommitted(reference) }
                    switch reason {
                    case "authenticationUnavailable":
                        message = "macOS or the server declined background authentication. Check the account and password."
                    case "permissionDenied":
                        message = "macOS denied access to the test mount. See Diagnostics before retrying."
                    case "transportUnavailable":
                        message = "The SMB server could not be reached. Check the connection and try again."
                    case "operationRecoveryRequired":
                        message = "The service could not confirm the end of the test. Check Diagnostics before retrying."
                    default:
                        message = "LazyMount could not save verified access. Check that the original share is online and retry."
                    }
                case .verifying:
                    message = "The background test is still running. Check Diagnostics before retrying."
                }
            } catch {
                if !requestAttempted, let candidate { await SMBCredentialProvisioning.forgetUncommitted(candidate) }
                if requestAttempted { message = "The background test could not be confirmed. Refresh the service before retrying." }
                else if input == nil { message = "The saved password is unavailable. You can enter it for LazyMount instead." }
                else { message = "macOS did not allow LazyMount to store this credential." }
            }
        }
    }
}
