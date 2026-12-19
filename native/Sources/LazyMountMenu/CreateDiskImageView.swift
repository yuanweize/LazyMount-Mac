import AppKit
import LazyMountCore
import LazyMountIPC
import LazyMountMac
import SwiftUI

struct CreateDiskImageView: View {
    @ObservedObject var model: MenuModel
    var initialBacking: MountID? = nil
    let openImport: (DiskImageCreationReceipt, MountID?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var capacities = "10"
    @State private var backing: MountID?
    @State private var folder: URL?
    @State private var working = false
    @State private var message: LocalizedStringKey?

    private var shares: [VolumeRow] {
        model.rows.filter { $0.spec.backend == .smb && $0.presence == .mounted && $0.identityVerified }
    }

    private var destination: URL? {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, !label.contains("/"), !label.hasPrefix("-") else { return nil }
        return folder?.appendingPathComponent(label + ".sparsebundle", isDirectory: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Heading(title: "Create APFS Disk Image", symbol: "internaldrive.badge.plus")
            Form {
                TextField("Volume name", text: $name)
                TextField("Capacity in GiB", text: $capacities)
                Picker("Backing storage", selection: $backing) {
                    Text("Local APFS").tag(MountID?.none)
                    ForEach(shares) { Text($0.name).tag(Optional($0.id)) }
                }
                if let initialBacking, !shares.contains(where: { $0.id == initialBacking }) {
                    let share = model.rows.first { $0.id == initialBacking }
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Waiting for \(share?.name ?? "") to connect and pass its identity check…")
                    }.foregroundStyle(.secondary)
                }
                Text("Only SMB shares that LazyMount mounted and verified can hold a writable image.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let backing, let available = shares.first(where: { $0.id == backing })?.snapshot?.observation.capacity?.availableBytes {
                    LabeledContent("Available on share", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: available),
                                                                                         countStyle: .file))
                }
                LabeledContent("Save location") {
                    if let destination {
                        Text(destination.path).lineLimit(1).truncationMode(.middle).help(destination.path)
                    }
                    Button("Choose…", action: selectDestination)
                }
                Text("A sparsebundle grows as you write to it. Its maximum size does not reserve space on your backing drive.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let message { Label(message, systemImage: "info.circle") }
            }
            .formStyle(.grouped).scrollContentBackground(.hidden)
            Divider()
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if working { ProgressView("Creating and verifying image").controlSize(.small) }
                Button("Create Image", action: create).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              destination == nil || UInt64(capacities) == nil || working)
            }
            .disabled(working).controlSize(.large)
        }.padding(22).frame(width: 560, height: 440)
        .background { WorkspaceBackdrop() }
        .tint(LM.tint)
        .interactiveDismissDisabled(working)
        .onChange(of: backing) { _ in folder = nil }
        .onAppear { adoptInitialBacking() }
        .onChange(of: shares.map(\.id)) { _ in adoptInitialBacking() }
    }

    /// Preselect the share from the setup flow once it is mounted, and
    /// default the image into the share's root.
    private func adoptInitialBacking() {
        guard let initialBacking, backing == nil, let share = shares.first(where: { $0.id == initialBacking }) else { return }
        backing = initialBacking
        DispatchQueue.main.async { folder = URL(fileURLWithPath: share.spec.mountPoint, isDirectory: true) }
    }

    private func selectDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if let backing, let share = shares.first(where: { $0.id == backing }) {
            panel.directoryURL = URL(fileURLWithPath: share.spec.mountPoint, isDirectory: true)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folder = url.resolvingSymlinksInPath()
    }

    private func create() {
        guard let destination, let count = UInt64(capacities),
              (1...8192).contains(count) else {
            message = "Choose a capacity from 1 to 8192 GiB and a save location."
            return
        }
        let selectedBacking = backing
        let plan = DiskImageCreationPlan(destination: destination.path, volumeName: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                         capacityBytes: count * (1 << 30), smbBacking: selectedBacking)
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                switch try await model.createDiskImage(plan) {
                case .completed(let receipt):
                    openImport(receipt, selectedBacking)
                    dismiss()
                case .creating:
                    message = "Creation is still running. Check Diagnostics before retrying."
                case .failed(let reason):
                    switch reason {
                    case "capacityExceeded": message = "The backing storage does not have enough available space."
                    case "dependencyChanged": message = "The destination does not match the selected backing storage."
                    case "operationRecoveryRequired": message = "The image outcome could not be verified. Check Diagnostics before retrying."
                    default: message = "The image could not be created at this location."
                    }
                }
            } catch {
                message = "The service could not confirm creation. Check Diagnostics before retrying."
            }
        }
    }
}
