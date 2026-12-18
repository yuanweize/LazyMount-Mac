import AppKit
import LazyMountCore
import LazyMountMac
import ServiceManagement
import SwiftUI

struct SetupView: View {
    @ObservedObject var model: MenuModel
    let addConnection: (LegacyStorageReview?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var review: LegacyMigrationPlan?
    @State private var revision: String?
    @State private var message: LocalizedStringKey?
    @State private var working = false
    @State private var approvalNeeded = false

    private let agent = SMAppService.agent(plistName: "org.lazymount.native.bundled.plist")
    private var serviceReady: Bool { model.service == .observing || model.service == .active }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Set Up Storage").font(LM.title)
                    Text("Bring an existing setup or add your first connection.").foregroundStyle(.white.opacity(0.9)).frame(maxWidth: 245, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18).foregroundStyle(.white)
            .background { Prism().overlay(LinearGradient(colors: [.black.opacity(0.35), .clear],
                                                          startPoint: .center, endPoint: .trailing)) }
            .clipShape(RoundedRectangle(cornerRadius: LM.radius))
            if serviceReady {
                if let review {
                    if review.hasLegacyConfiguration || !review.installations.isEmpty || !review.added.isEmpty || !review.pending.isEmpty {
                        Label("Previous LazyMount setup found", systemImage: "externaldrive.badge.timemachine")
                            .font(.headline)
                        if review.added.isEmpty && review.pending.isEmpty && review.issues.isEmpty {
                            Label("No profiles left to import", systemImage: "checkmark.circle").foregroundStyle(LM.sea)
                        } else {
                            Text("LazyMount can import saved profiles without disconnecting your storage.")
                                .foregroundStyle(.secondary)
                            LabeledContent("Profiles ready to import", value: review.added.count.formatted())
                        }
                        if !review.issues.isEmpty {
                            Text("Some settings need review before they can be activated.").foregroundStyle(.secondary)
                        }
                        if review.canImport {
                            Button("Import Saved Profiles", action: importProfiles)
                                .buttonStyle(.borderedProminent).disabled(working)
                        }
                        if !review.pending.isEmpty {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 5) {
                                    ForEach(Array(review.pending.enumerated()), id: \.offset) { _, item in
                                        Button {
                                            addConnection(item)
                                            dismiss()
                                        } label: { Label(item.name, systemImage: "square.and.pencil") }
                                        .buttonStyle(.borderless)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.frame(maxHeight: 100)
                        }
                    } else if model.service == .observing && review.issues.isEmpty {
                        Text("Enable storage management on a new installation. Automatic mounting stays paused.")
                            .foregroundStyle(.secondary)
                        Button("Enable Native Storage Management", action: activate).disabled(working)
                    }
                    Button("Add a Connection…") {
                        addConnection(nil)
                        dismiss()
                    }.keyboardShortcut(.defaultAction)
                } else if working {
                    ProgressView("Checking for earlier installations").controlSize(.small)
                } else {
                    Button("Check for Earlier Installations", action: scan)
                }
            } else {
                Text("Enable the background service to save and observe storage connections.")
                    .foregroundStyle(.secondary)
                if approvalNeeded {
                    Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
                } else {
                    Button("Enable Background Service", action: enable).disabled(working || model.service == .connecting)
                }
            }
            if let message { Label(message, systemImage: "info.circle") }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).controlSize(.large)
            }
        }
        .padding(24)
        .frame(width: 540, alignment: .leading)
        .background { WorkspaceBackdrop() }
        .tint(LM.tint)
        .onAppear { if serviceReady { scan() } }
        .onChange(of: model.service) { _ in if serviceReady && review == nil { scan() } }
    }

    private func enable() {
        guard model.service == .unavailable else { return }
        guard !RuntimeControls.hasInstalledAgent else {
            message = "Start the existing background service in General."
            return
        }
        working = true
        message = nil
        defer { working = false; model.refresh() }
        do {
            try NativeConfigurationStore().prepareStateDirectory()
            guard agent.status != .enabled else {
                message = "The service is enabled. Check Diagnostics if it does not respond."
                return
            }
            if agent.status != .requiresApproval { try agent.register() }
            approvalNeeded = agent.status == .requiresApproval
        } catch {
            message = "macOS could not register the background service. Move LazyMount to Applications and retry."
        }
    }

    private func scan() {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            do {
                let (configuration, revision) = try await model.configurationSnapshot()
                review = try await Task.detached(priority: .utility) {
                    try LegacyMigration.discover(current: configuration)
                }.value
                self.revision = revision
            } catch { message = "The earlier setup could not be read safely." }
        }
    }

    private func activate() {
        guard let revision, !working else { return }
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                try await model.activateFreshInstallation(expectedRevision: revision)
            } catch {
                review = nil
                message = "Could not enable management. Check the service mode and any previous installation."
            }
        }
    }

    private func importProfiles() {
        guard let review, let revision, !review.added.isEmpty, !working else { return }
        working = true
        Task {
            defer { working = false }
            do {
                let receiptConfirmed = try await model.importLegacy(review, expectedRevision: revision)
                message = receiptConfirmed
                    ? "Profiles imported. Existing mounts are still managed by their current service."
                    : "Profiles imported. LazyMount could not save the import receipt."
                self.review = nil
            } catch {
                message = "The saved setup changed or contains a conflict. Review it again before importing."
                self.review = nil
            }
        }
    }
}
