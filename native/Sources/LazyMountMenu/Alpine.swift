import SwiftUI
import LazyMountCore

extension Color {
    init(rgb value: UInt32) {
        self.init(red: Double(value >> 16) / 255, green: Double((value >> 8) & 255) / 255,
                  blue: Double(value & 255) / 255)
    }
}

/// Static vector artwork. A single draw pass, no animation timer or live blur.
struct Prism: View {
    var layers: [Color] = [Color(rgb: 0x41e7cc), Color(rgb: 0x69acff), Color(rgb: 0xb097ff)]

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let origin = CGPoint(x: w * 0.756, y: h * 0.51)
            let field = Path(CGRect(origin: .zero, size: size))
            context.fill(field, with: .linearGradient(Gradient(colors: [
                Color(rgb: 0x243b48), Color(rgb: 0x365966), Color(rgb: 0x33455f)
            ]), startPoint: .zero, endPoint: CGPoint(x: w, y: h)))
            context.fill(field, with: .radialGradient(Gradient(colors: [.mint.opacity(0.26), .clear]),
                center: origin, startRadius: 0, endRadius: w * 0.38))
            context.translateBy(x: origin.x, y: origin.y)
            let scale = min(w / 565, h / 182)
            context.scaleBy(x: scale, y: scale)
            for i in 0..<18 {
                let r = CGFloat(103 + i * 10)
                let ring = Path(ellipseIn: CGRect(x: -r, y: -r * 0.42, width: 2*r, height: 0.84*r))
                    .applying(CGAffineTransform(rotationAngle: -0.23))
                context.stroke(ring, with: .color(.white.opacity(0.16 - Double(i)*0.008)), lineWidth: 0.75)
            }
            for (x,y) in [(-116.0,39.0), (91,-52), (121,16), (-86,-31), (39,72)] {
                let dot = Path(ellipseIn: CGRect(x: x-1.6, y: y-1.6, width: 3.2, height: 3.2))
                context.fill(dot, with: .color(.white.opacity(0.78)))
            }
            let tile = Path(roundedRect: CGRect(x: -57, y: -57, width: 114, height: 114), cornerRadius: 20)
                .applying(CGAffineTransform(rotationAngle: .pi / 4))
                .applying(CGAffineTransform(scaleX: 1.18, y: 0.52))
            let colors = Array(layers.prefix(4))
            for i in colors.indices.reversed() {
                let hue = colors[i]
                let step: CGFloat = colors.count == 4 ? 19 : 26
                let y = (CGFloat(i) - CGFloat(colors.count-1)/2) * step - 5
                let face = tile.offsetBy(dx: 0, dy: y)
                for depth in stride(from: 10, through: 1, by: -1) {
                    let side = face.offsetBy(dx: 0, dy: CGFloat(depth))
                    context.fill(side, with: .linearGradient(Gradient(colors: [
                        hue, hue.mixWithInk, Color(rgb: 0x15254a), hue, hue.mixWithInk
                    ]), startPoint: CGPoint(x: -88,y: y), endPoint: CGPoint(x: 88,y: y)))
                }
                context.fill(face, with: .linearGradient(Gradient(colors: [
                    .white.opacity(0.84), hue, hue.mixWithInk, hue.opacity(0.5)
                ]), startPoint: CGPoint(x: -55,y: y-25), endPoint: CGPoint(x: 50,y: y+27)))
                context.stroke(face, with: .color(.white.opacity(0.78)), lineWidth: 1.1)
                let seam = face.offsetBy(dx: 0, dy: 10)
                context.stroke(seam, with: .color(hue.opacity(0.7)), lineWidth: 0.7)
                for n in 0..<3 {
                    let light = CGRect(x: 22 + CGFloat(n)*5, y: y+31-CGFloat(n)*2.2, width: 2.8, height: 2.8)
                    context.fill(Path(ellipseIn: light), with: .color(.white))
                }
            }
        }.accessibilityHidden(true).allowsHitTesting(false)
    }
}

/// One compositor-backed material for the entire workspace. The popover
/// already supplies one, so its content only adds the foreground tint.
private struct WindowMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .underWindowBackground
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

struct WorkspaceBackdrop: View {
    @Environment(\.colorScheme) var scheme
    @Environment(\.accessibilityReduceTransparency) var solid
    @Environment(\.colorSchemeContrast) var contrast
    var popover = false

    var body: some View {
        let night = scheme == .dark
        ZStack {
            if solid || contrast == .increased {
                Color(nsColor: .windowBackgroundColor)
            } else {
                if !popover {
                    WindowMaterial()
                    Color(rgb: night ? 0x151c24 : 0xf1f5f8).opacity(0.55)
                }
                LinearGradient(colors: [Color(rgb: night ? 0x4f9890 : 0x82ccc1).opacity(0.18), .clear],
                               startPoint: .topLeading, endPoint: .center)
                RadialGradient(colors: [Color(rgb: 0x879bd4).opacity(0.13), .clear],
                               center: .topTrailing, startRadius: 0, endRadius: popover ? 220 : 520)
            }
        }.ignoresSafeArea().allowsHitTesting(false)
    }
}

struct BrandMark: View {
    var body: some View {
        Image(nsImage: NSApp.applicationIconImage).resizable()
            .frame(width: 42, height: 42).accessibilityHidden(true)
    }
}

struct DeviceGlyph: View {
    let backend: Backend
    var size: CGFloat = 50
    var body: some View {
        let color = backend.hue
        ZStack {
            ForEach(0..<3) { index in
                let top = index == 2
                let tile = RoundedRectangle(cornerRadius: size*0.205, style:.continuous)
                tile.fill(LinearGradient(colors: top ? [color, color.mixWithInk] : [color.mixWithInk, color],
                                         startPoint:.topLeading, endPoint:.bottomTrailing))
                    .overlay(tile.strokeBorder(.white.opacity(top ? 0.48 : 0.24), lineWidth: 1))
                    .frame(width:size*0.89,height:size*0.70)
                    .offset(y:size*CGFloat(1-index)*0.135)
            }
            Image(systemName: backend.glyph).font(.system(size:size*0.414,weight:.semibold))
                .foregroundStyle(.white).offset(y: -size*0.139)
        }.frame(width:size,height:size)
        .shadow(color:color.opacity(0.22), radius: size*0.1,y:size*0.07)
        .accessibilityHidden(true)
    }
}

struct Lift: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) var reduce
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed && !reduce ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(reduce ? nil : .easeOut(duration:0.13), value: configuration.isPressed)
    }
}

extension View {
    @ViewBuilder func railMaterial() -> some View {
        let shape = RoundedRectangle(cornerRadius: 23, style: .continuous)
        if #available(macOS 26, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.regularMaterial, in: shape)
        }
    }
}
