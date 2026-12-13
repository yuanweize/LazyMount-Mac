import LazyMountCore
import SwiftUI

struct TopologyMap: View {
    let rows: [VolumeRow]
    let selected: MountID?
    let select: (MountID) -> Void
    private let stride: CGFloat = 135

    // Place each mount once, after all its parents, including shared backing volumes.
    private var levels: [[VolumeRow]] {
        var rest = rows
        var placed: Set<MountID> = []
        var result: [[VolumeRow]] = []
        while !rest.isEmpty {
            let ready = rest.filter { $0.spec.dependencies.isSubset(of: placed) }
            if ready.isEmpty { result.append(rest); break }
            result.append(ready)
            placed.formUnion(ready.map(\.id))
            rest.removeAll { placed.contains($0.id) }
        }
        return result
    }

    var body: some View {
        let columns = levels
        let count = max(1, columns.count)
        let height = CGFloat(columns.map(\.count).max() ?? 1) * stride
        GeometryReader { proxy in
            let width = max(222, (proxy.size.width - 52) / CGFloat(count))
            let layout = positions(columns, width: width)
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        for row in rows {
                            guard let target = layout[row.id] else { continue }
                            for dependency in row.spec.dependencies {
                                guard let source = layout[dependency] else { continue }
                                let end = CGPoint(x: target.x - width / 2 + 20, y: target.y)
                                var path = Path()
                                path.move(to: CGPoint(x: source.x + width / 2 - 20, y: source.y))
                                path.addCurve(to: end, control1: CGPoint(x: source.x + width/2 + 6, y: source.y),
                                              control2: CGPoint(x: target.x - width/2 - 6, y: end.y))
                                path.move(to: CGPoint(x: end.x - 6, y: end.y - 5))
                                path.addLine(to: end)
                                path.addLine(to: CGPoint(x: end.x - 6, y: end.y + 5))
                                let active = row.id == selected || dependency == selected
                                let start = CGPoint(x: source.x + width / 2 - 20, y: source.y)
                                let edge = GraphicsContext.Shading.linearGradient(
                                    Gradient(colors: [LM.sea, row.spec.backend.hue]), startPoint: start, endPoint: end)
                                context.stroke(path, with: active ? edge : .color(.secondary), lineWidth: active ? 3 : 1.5)
                                context.fill(Path(ellipseIn: CGRect(x: start.x-4, y: start.y-4, width: 8, height: 8)),
                                             with: .color(active ? LM.sea : .secondary))
                            }
                        }
                    }.accessibilityHidden(true)
                    ForEach(rows) { row in
                        Button { select(row.id) } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                HStack {
                                    DeviceGlyph(backend: row.spec.backend, size: 33)
                                    Text(row.protocolName).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                    Spacer()
                                    Image(systemName: row.symbol).foregroundStyle(row.tint)
                                }
                                Text(row.name).font(.headline).lineLimit(1).truncationMode(.middle)
                                Text(row.engine).font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(width: width - 68, height: 82, alignment: .leading)
                            .surface(14, selected: row.id == selected)
                        }
                        .buttonStyle(Lift())
                        .accessibilityValue(Text(row.status))
                        .accessibilityAddTraits(row.id == selected ? .isSelected : [])
                        .position(layout[row.id] ?? .zero)
                    }
                }
                .frame(width: width * CGFloat(count), height: height)
                .padding(.horizontal, 18).padding(.vertical, 4)
                .frame(minHeight: max(0, proxy.size.height - 12))
            }
            .background {
                Canvas { context, size in
                    var grid = Path()
                    for x in Swift.stride(from: 9.0, to: size.width, by: 18) {
                        for y in Swift.stride(from: 9.0, to: size.height, by: 18) {
                            grid.addEllipse(in: CGRect(x: x, y: y, width: 1.7, height: 1.7))
                        }
                    }
                    context.fill(grid, with: .color(.secondary.opacity(0.27)))
                }.accessibilityHidden(true)
            }
        }
    }

    private func positions(_ columns: [[VolumeRow]], width: CGFloat) -> [MountID: CGPoint] {
        var positions: [MountID: CGPoint] = [:]
        let tallest = columns.map(\.count).max() ?? 1
        for (x, column) in columns.enumerated() {
            for (y, row) in column.enumerated() {
                positions[row.id] = CGPoint(x: (CGFloat(x) + 0.5) * width,
                    y: (CGFloat(y) + 0.5 + CGFloat(tallest - column.count) / 2) * stride)
            }
        }
        return positions
    }
}
