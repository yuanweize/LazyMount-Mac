import LazyMountCore
import SwiftUI

enum LM {
    static let sea = Color(rgb: 0x248e86)
    static let sky = Color(rgb: 0x4888c0)
    static let iris = Color(rgb: 0x8477bc)
    static let tint = Color(rgb: 0x227eac)
    static let radius: CGFloat = 19
    static let gap: CGFloat = 14
    static let inset: CGFloat = 26
    static let title = Font.system(size: 25, weight: .bold, design: .rounded)
    static let heading = Font.system(size: 16, weight: .semibold, design: .rounded)
    static let motion = Animation.easeOut(duration: 0.16)
    static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}

extension Backend {
    var hue: Color {
        switch self { case .smb: LM.sea; case .apfsImage: LM.iris; case .rclone: LM.sky }
    }
    var glyph: String {
        switch self { case .smb: "server.rack"; case .apfsImage: "internaldrive"; case .rclone: "icloud" }
    }
}

private struct Surface: ViewModifier {
    @Environment(\.colorScheme) var scheme
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.accessibilityReduceTransparency) var solid
    let inset: CGFloat
    let selected: Bool
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: LM.radius, style: .continuous)
        let opaque = solid || contrast == .increased
        let paper = scheme == .dark ? Color(rgb: 0x303942) : Color.white
        content.padding(inset)
            .background {
                shape.fill(paper.opacity(opaque ? 1 : 0.68))
                    .shadow(color: .black.opacity(opaque ? 0 : 0.055), radius: 6, y: 3)
                    .overlay(shape.strokeBorder(
                        LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.13 : 0.85), .clear],
                                       startPoint: .top, endPoint: .bottom)))
                    .allowsHitTesting(false)
            }
            .overlay(shape.fill(selected ? LM.tint.opacity(0.07) : .clear).allowsHitTesting(false))
            .overlay(shape.strokeBorder(selected ? LM.tint : Color.primary.opacity(contrast == .increased ? 0.42 : 0.065),
                                        lineWidth: selected ? 1.5 : 1))
            .contentShape(shape)
    }
}

extension View {
    func surface(_ inset: CGFloat = 16, selected: Bool = false) -> some View {
        modifier(Surface(inset: inset, selected: selected))
    }

    func floatingControls() -> some View {
        modifier(FloatingMaterial(shape: Capsule()))
    }
}

struct FloatingMaterial<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    let shape: S

    func body(content: Content) -> some View {
        if solid || contrast == .increased {
            content.background(Color(nsColor: .controlBackgroundColor), in: shape)
                .overlay(shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.55 : 0.18))
                    .allowsHitTesting(false))
        } else if #available(macOS 26, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.10)).allowsHitTesting(false))
        }
    }
}

struct Emblem: View {
    let name: String
    var color = LM.sea
    var size: CGFloat = 38
    var body: some View {
        Image(systemName: name).font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(.white).frame(width: size, height: size)
            .background(LinearGradient(colors: [color, color.mixWithInk], startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: size * 0.29, style: .continuous))
            .accessibilityHidden(true)
    }
}

extension Color {
    var mixWithInk: Color { Color(nsColor: NSColor(self).blended(withFraction: 0.33, of: .black) ?? NSColor(self)) }
}

struct Heading: View {
    let title: LocalizedStringKey
    let symbol: String
    var color = LM.sea
    var body: some View {
        HStack(spacing: 12) {
            Emblem(name: symbol, color: color)
            Text(title).font(LM.title).accessibilityAddTraits(.isHeader)
        }
    }
}

struct GroupCard<Content: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: LM.gap) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.tint).frame(width: 30, height: 30)
                    .background(LM.sea.opacity(0.12), in: Circle()).accessibilityHidden(true)
                Text(title).font(LM.heading).accessibilityAddTraits(.isHeader)
            }.padding(.bottom, 2)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface(20)
    }
}

struct Meter: View {
    let fraction: Double
    let tint: Color
    @Environment(\.accessibilityReduceMotion) var reduce
    var body: some View {
        GeometryReader { proxy in
            Capsule().fill(tint.opacity(0.15))
                .overlay(alignment: .leading) {
                    Capsule().fill(LinearGradient(colors: [tint.mixWithInk,tint], startPoint: .leading, endPoint: .trailing))
                        .frame(width: proxy.size.width * min(1, max(0, fraction)))
                }
        }.frame(height: 6).animation(reduce ? nil : LM.motion, value: fraction).accessibilityHidden(true)
    }
}

struct CapacityStrip: View {
    let row: VolumeRow
    var body: some View {
        if let cap = row.snapshot?.observation.capacity, cap.totalBytes > 0, cap.availableBytes <= cap.totalBytes {
            let used = 1 - Double(cap.availableBytes) / Double(cap.totalBytes)
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text(LM.size(cap.availableBytes)).fontWeight(.semibold).foregroundStyle(.primary)
                        Text("available")
                        Text(verbatim: "·")
                        Text(LM.size(cap.totalBytes))
                        Text("total")
                        Spacer(minLength: 4)
                        Text(used, format: .percent.precision(.fractionLength(0)))
                        Text("used")
                    }
                    HStack(spacing: 4) {
                        Text(LM.size(cap.availableBytes)).fontWeight(.semibold).foregroundStyle(.primary)
                        Text("available")
                        Spacer(minLength: 0)
                        Text(used, format: .percent.precision(.fractionLength(0)))
                    }.lineLimit(1).minimumScaleFactor(0.82)
                }.font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Meter(fraction: used, tint: used > 0.9 ? .orange : row.spec.backend.hue)
            }.accessibilityElement(children: .combine)
        } else {
            Label("Capacity unavailable", systemImage: "minus.circle").font(.caption).foregroundStyle(.secondary)
        }
    }
}

// Mounted counts describe presence. Capacity remains per-volume, including dependent volumes.
struct Fleet: View {
    let rows: [VolumeRow]
    let service: ServiceAvailability
    var body: some View {
        let mounted = rows.filter { $0.presence == .mounted }.count
        let verified = rows.filter { $0.finderURL != nil }.count
        let attention = rows.filter { [.blocked, .degraded].contains($0.health) }.count
        VStack(alignment: .leading, spacing: 15) {
            Label(service.title, systemImage: service.symbol)
                .font(.system(size: 13, weight: .medium))
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(mounted.formatted()).font(.system(size: 49, weight: .bold, design: .rounded))
                Text(verbatim: "/ " + rows.count.formatted())
                    .font(.system(size: 26, weight: .medium, design: .rounded)).opacity(0.76)
                Text("Mounted").font(LM.heading)
            }.monospacedDigit().accessibilityElement(children: .combine)
            HStack(spacing: 7) {
                if attention > 0 {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.yellow)
                    Text(attention.formatted()).bold()
                    Text("Needs attention")
                } else {
                    Image(systemName: verified > 0 ? "checkmark.circle.fill" : "circle.dotted").foregroundStyle(.mint)
                    Text(verified.formatted()).bold()
                    Text("Read verified")
                }
            }.font(.callout).accessibilityElement(children: .combine)
        }
        .foregroundStyle(.white).shadow(color: .black.opacity(0.2), radius: 3, y: 1)
        .padding(.horizontal, 28).padding(.vertical, 21)
        .frame(maxWidth: .infinity, minHeight: 166, alignment: .leading)
        .background {
            Prism(layers: rows.map { $0.presence == .mounted ? $0.spec.backend.hue : .gray })
        }
        .clipShape(RoundedRectangle(cornerRadius: 24,style:.continuous))
        .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(.white.opacity(0.14)))
    }
}

struct AppearanceSamples: View {
    @Binding var choice: String
    var body: some View {
        HStack(spacing: 16) {
            tile("System", "system")
            tile("Light", "light")
            tile("Dark", "dark")
        }
    }

    private func sample(dark: Bool) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 5).fill(dark ? Color(rgb: 0x284552) : Color(rgb: 0xd0e9ed))
                .frame(width: 30)
            VStack(spacing: 4) {
                Prism().clipShape(RoundedRectangle(cornerRadius: 5))
                ForEach(0..<2) { _ in
                    Capsule().fill(dark ? .white.opacity(0.17) : .black.opacity(0.11)).frame(height: 5)
                }
            }
        }.padding(6).background(dark ? Color(rgb: 0x0d1b28) : Color(rgb: 0xf3f7fa))
    }

    private func tile(_ title: LocalizedStringKey, _ mode: String) -> some View {
        Button { choice = mode } label: {
            VStack(spacing: 7) {
                sample(dark: mode == "dark")
                    .overlay {
                        if mode == "system" {
                            sample(dark: true)
                                .mask(LinearGradient(stops:[.init(color:.clear,location:0.499),
                                                            .init(color:.black,location:0.5)],
                                                     startPoint:.leading,endPoint:.trailing))
                        }
                    }
                    .frame(height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    .padding(3)
                    .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(choice == mode ? LM.tint : .clear, lineWidth: 2))
                HStack(spacing: 5) {
                    if choice == mode { Image(systemName:"checkmark.circle.fill").foregroundStyle(.tint) }
                    Text(title).fontWeight(choice == mode ? .semibold : .regular)
                }
            }.contentShape(Rectangle())
        }.buttonStyle(Lift()).accessibilityLabel(Text(title))
        .accessibilityAddTraits(choice == mode ? .isSelected : [])
    }
}
