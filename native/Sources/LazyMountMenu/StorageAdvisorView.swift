import LazyMountCore
import LazyMountMac
import SwiftUI

struct StorageAdvisorView: View {
    @ObservedObject var model: MenuModel
    let inspect: (MountID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var workload = StorageAdvisor.Workload.files
    @State private var capabilities: EngineCapabilityRegistry?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Heading(title: "Storage Advisor", symbol: "sparkle.magnifyingglass")
            Picker("Primary use", selection: $workload) {
                ForEach(StorageAdvisor.Workload.allCases) { Text(title($0)).tag($0) }
            }
            if capabilities == nil {
                Text("Setup options use the storage evidence currently available.").foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(StorageAdvisor.choices(for: workload, evidence: evidence)) { result in
                        HStack(spacing: 14) {
                            DeviceGlyph(backend: backend(result.option), size: 40)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(optionTitle(result.option)).font(.headline)
                                    Spacer()
                                    if result.verifiedRead, let row = verifiedRow(result.option) {
                                        Button {
                                            inspect(row.id)
                                            dismiss()
                                        } label: {
                                            Label(row.name, systemImage: "arrow.up.right.circle")
                                                .lineLimit(1).truncationMode(.middle)
                                        }.buttonStyle(.borderless).help("Read verified")
                                    } else if !result.canSetUp {
                                        Text("Setup requirements unmet").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Text(details(result.option)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }.surface(14)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).controlSize(.large)
            }
        }
        .padding(22)
        .frame(width: 565, height: 470)
        .background { WorkspaceBackdrop() }
        .tint(LM.tint)
        .task { capabilities = try? await EngineCapabilityRegistry.inspect() }
    }

    private func verifiedRow(_ option: StorageAdvisor.Option) -> VolumeRow? {
        guard let engine = option.engine else { return nil }
        let profiles = model.configuration?.profiles ?? [:]
        return model.rows.first { row in
            row.finderURL != nil && profiles[row.id.rawValue]?.engine == engine &&
                (option != .imageOverSMB || row.spec.dependencies.contains { profiles[$0.rawValue]?.engine == .netFS })
        }
    }

    private var evidence: StorageAdvisor.Evidence {
        let profiles = model.configuration?.profiles ?? [:]
        let read = model.rows.filter { $0.finderURL != nil }
        return StorageAdvisor.Evidence(
            verifiedReadEngines: Set(read.compactMap { profiles[$0.id.rawValue]?.engine }),
            existingFUSEProfile: profiles.values.contains { $0.engine == .rcloneFUSE },
            verifiedImageOverSMBRead: read.contains(where: { row in
                row.spec.backend == .apfsImage &&
                    row.spec.dependencies.contains(where: { profiles[$0.rawValue]?.engine == .netFS })
            }),
            diskImages2Available: capabilities?.diskImages2Available == true,
            rcloneNFSAvailable: capabilities?.rclone.contains { $0.supports(.rcloneNFS) } == true
        )
    }

    private func title(_ item: StorageAdvisor.Workload) -> LocalizedStringKey {
        switch item {
        case .files: "Shared files"
        case .mediaArchive: "Media and archives"
        case .applicationAPFS: "An app that needs APFS"
        case .developmentData: "Databases, VMs, and build folders"
        case .cloud: "Cloud files"
        }
    }

    private func backend(_ option: StorageAdvisor.Option) -> Backend {
        switch option {
        case .localAPFS, .imageOverSMB: .apfsImage
        case .directSMB: .smb
        case .rcloneNFS, .rcloneFUSE: .rclone
        }
    }

    private func optionTitle(_ option: StorageAdvisor.Option) -> LocalizedStringKey {
        switch option {
        case .localAPFS: "Local APFS"
        case .directSMB: "Direct SMB"
        case .imageOverSMB: "APFS image on SMB"
        case .rcloneNFS: "Rclone NFS"
        case .rcloneFUSE: "Existing Rclone FUSE"
        }
    }

    private func details(_ option: StorageAdvisor.Option) -> LocalizedStringKey {
        switch option {
        case .localAPFS: "Use local storage for work that needs low latency, filesystem locking, or frequent small writes."
        case .directSMB: "Connect directly to a NAS share. Application support and file operations depend on the server."
        case .imageOverSMB: "Use an APFS volume backed by a verified SMB share. This requires exclusive writable attachment and adds network latency."
        case .rcloneNFS: "Use a named cloud remote through Rclone without installing a FUSE driver. Verify uploads at the remote."
        case .rcloneFUSE: "Keep an existing working FUSE mount. Its behavior depends on the loaded library, remote, and write-back cache."
        }
    }
}
