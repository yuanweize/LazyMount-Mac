import LazyMountCore
import SwiftUI

struct QuickControl: View {
    @ObservedObject var model: QuickModel
    let refresh: () -> Void
    let openManager: () -> Void
    let openFinder: (MountID) -> Void
    let perform: (MountID, Mutation) -> Void
    let setAutomatic: (Bool) -> Void
    let quit: () -> Void

    @AppStorage("managerAppearance") private var appearance = "system"

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: MountID?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                BrandMark()
                VStack(alignment: .leading, spacing: 5) {
                    Text("LazyMount").font(LM.heading)
                    HStack(spacing: 5) {
                        Image(systemName: model.state.service.symbol)
                            .foregroundStyle(model.state.service.tint)
                            .frame(width: 14)
                            .accessibilityHidden(true)
                        Text(model.state.service.title)
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                }
                Spacer(minLength: 10)
                Button(action: refresh) {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 30, height: 30).background(.primary.opacity(0.065), in: Circle())
                }
                .buttonStyle(Lift())
                .help("Refresh status")
                .accessibilityLabel("Refresh status")
            }
            .padding(.horizontal, 16)
            .frame(height: 76)


            Divider()
            HStack {
                Image(systemName: "externaldrive").foregroundStyle(LM.sea)
                Text("Mounted")
                Text(model.state.rows.filter(\.mounted).count.formatted())
                    .monospacedDigit()
                Spacer()
                let warnings = model.state.rows.filter(\.warning).count
                if warnings > 0 {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                    Text("Needs attention")
                    Text(warnings.formatted())
                } else {
                    Image(systemName: "checkmark.circle").foregroundStyle(LM.sea)
                    Text("Read verified")
                    Text(model.state.rows.filter(\.canOpen).count.formatted())
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .lineLimit(1).minimumScaleFactor(0.85)
            .frame(height: 28)

            ScrollView {
                LazyVStack(spacing: 3) {
                    if model.state.rows.isEmpty {
                        Text("No storage profiles")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 55, alignment: .leading)
                            .padding(.horizontal, 16)
                    }
                    ForEach(orderedVolumes(), id: \.item.id) { row in
                        volume(row.item, depth: row.depth)
                    }
                }
            }
            .frame(height: 155)

            Divider()
            HStack(spacing: 12) {
                if let automatic = model.state.automatic, model.state.service == .active {
                    let recovering = model.state.rows.contains { $0.mutation != nil && $0.mutation != .normalUnmount }
                    Label {
                        if !automatic { Text("Maintenance paused") }
                        else if recovering { Text("Recovering") }
                        else { Text("Maintenance on") }
                    } icon: {
                        Image(systemName: automatic ? "checkmark.shield" : "pause.circle")
                            .foregroundStyle(automatic ? LM.sea : .orange)
                    }
                    .font(.caption)
                    .help(automatic ? "Automatic maintenance connects and recovers storage. Pausing keeps healthy connections mounted."
                          : "Automatic maintenance is paused. Healthy connections stay mounted.")
                    Group {
                        if automatic {
                            Button("Pause") { setAutomatic(false) }.accessibilityLabel("Pause automatic maintenance")
                        } else {
                            Button("Resume") { setAutomatic(true) }.accessibilityLabel("Resume automatic maintenance")
                        }
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                }
                Button("Storage Manager…", action: openManager)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(",", modifiers: .command)
                Spacer(minLength: 6)
                Button("Quit UI", action: quit)
                    .help("Quit the menu and windows. The background service keeps maintaining storage.")
            }
            .padding(.horizontal, 16)
            .lineLimit(1).minimumScaleFactor(0.85)
            .frame(height: 50)
        }
        .frame(width: 426, height: 311)
        .buttonStyle(.borderless)
        .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
        .background { WorkspaceBackdrop(popover: true) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("LazyMount storage controls")
    }

    private func volume(_ item: QuickVolume, depth: Int) -> some View {
        HStack(spacing: 8) {
            if depth > 0 {
                Image(systemName: "arrow.turn.down.right")
                    .imageScale(.small)
                    .foregroundStyle(.tertiary)
                    .frame(width: 13)
                    .accessibilityHidden(true)
            }
            DeviceGlyph(backend: item.backend, size: 33)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name).font(.callout.weight(.medium)).lineLimit(1)
                HStack(spacing: 5) {
                    Text(item.engine)
                    Text("·").accessibilityHidden(true)
                    if item.warning {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(item.health == .blocked ? Color.red : Color.orange)
                    }
                    Text(item.status)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            if let percent = item.usedPercent {
                ZStack {
                    Circle().stroke(item.backend.hue.opacity(0.18), lineWidth: 3)
                    Circle().trim(from: 0, to: CGFloat(percent) / 100)
                        .stroke(item.backend.hue, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }.frame(width: 16, height: 16).padding(.horizontal, 4)
                    .accessibilityElement().accessibilityLabel(Text("Used space"))
                    .accessibilityValue(Text(verbatim: "\(percent)%"))
                    .help(Text(verbatim: "\(percent)% ") + Text("used"))
            }
            if item.canOpen {
                Button { openFinder(item.id) } label: { Image(systemName: "folder") }
                    .help("Open in Finder").accessibilityLabel("Open in Finder")
            }
            // The coordinator gate the runtime enforces, plus service and profile state.
            let available = model.state.service == .active && item.enabled
            Menu {
                Button("Open in Finder") { openFinder(item.id) }
                    .disabled(!item.canOpen)
                Divider()
                if item.mounted {
                    Button("Disconnect") { perform(item.id, .normalUnmount) }
                        .disabled(!available || !item.permits(.normalUnmount))
                    Button("Reconnect") { perform(item.id, .normalRemount) }
                        .disabled(!available || !item.permits(.normalRemount))
                } else if item.absent {
                    Button("Connect") { perform(item.id, .mount) }
                        .disabled(!available || !item.permits(.mount))
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(width: 20, height: 20)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(model.state.service != .active && !item.canOpen || item.mutation != nil)
            .accessibilityLabel(Text("Actions for \(item.name)"))
        }
        .frame(height: 47)
        .padding(.horizontal, 16)
        .padding(.leading, CGFloat(min(depth, 3)) * 9)
        .contentShape(Rectangle())
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.primary.opacity(hovered == item.id ? 0.095 : 0.035))
                .padding(.horizontal, 7)
                .animation(reduceMotion ? nil : LM.motion, value: hovered == item.id)
        }
        .onHover { inside in
            if inside { hovered = item.id } else if hovered == item.id { hovered = nil }
        }
    }

    private func orderedVolumes() -> [(item: QuickVolume, depth: Int)] {
        let all = model.state.rows
        let ids = Set(all.map(\.id))
        var seen = Set<MountID>()
        var result = [(QuickVolume, Int)]()

        func append(_ row: QuickVolume, depth: Int) {
            guard seen.insert(row.id).inserted else { return }
            result.append((row, depth))
            for child in all where child.parents.contains(row.id) {
                append(child, depth: depth + 1)
            }
        }

        for row in all where row.parents.isDisjoint(with: ids) {
            append(row, depth: 0)
        }
        for row in all where !seen.contains(row.id) {
            append(row, depth: 0)
        }
        return result
    }
}
