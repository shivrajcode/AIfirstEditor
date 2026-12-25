import AppKit
import EditorCore
import SwiftUI

/// Every colour in the interface, for both appearances. The timeline draws with the AppKit versions.
enum Theme {
    static func dynamic(_ dark: UInt32, _ light: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        func c(_ v: UInt32) -> NSColor { NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: alpha) }
        return NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? c(dark) : c(light) }
    }
    static let nsWindow = dynamic(0x0D0D0D, 0xEDEDEB)
    static let nsPanel = dynamic(0x191919, 0xFAFAF9)
    static let nsRaised = dynamic(0x262626, 0xFFFFFF)
    static let nsLine = dynamic(0x2E2E2E, 0xDCDCD8)
    static let nsText = dynamic(0xF2F2F2, 0x1A1A1A)
    static let nsMuted = dynamic(0x9A9A9A, 0x666666)
    static let nsAccent = dynamic(0x2DD4BF, 0x0D9488)

    static let nsVideo = dynamic(0x23384F, 0xBBD3EE)
    static let nsVideoLine = dynamic(0x5B9BE6, 0x2F6FBF)
    static let nsCaption = dynamic(0x5B2FB0, 0xCDB8F5)
    static let nsText2 = dynamic(0xA8326B, 0xF5B8D3)
    static let nsAudio = dynamic(0x2F7D5B, 0xA9DDC3)

    static let window = Color(nsColor: nsWindow), panel = Color(nsColor: nsPanel), raised = Color(nsColor: nsRaised)
    static let line = Color(nsColor: nsLine), text = Color(nsColor: nsText), muted = Color(nsColor: nsMuted), accent = Color(nsColor: nsAccent)
    static let selected = Color(nsColor: dynamic(0x333333, 0xE2E2DE))
    /// The one high-contrast button on a screen.
    static let strong = Color(nsColor: dynamic(0xF2F2F2, 0x1A1A1A)), onStrong = Color(nsColor: dynamic(0x111111, 0xFFFFFF))
}

extension Color {
    init(_ c: RGBA) { self.init(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: c.a) }
}
extension RGBA {
    init(_ c: Color) {
        let n = NSColor(c).usingColorSpace(.sRGB) ?? .white
        self.init(n.redComponent, n.greenComponent, n.blueComponent, n.alphaComponent)
    }
}

/// Square icon button used in toolbars and the rail.
struct IconButton: View {
    var icon: String
    var help: String
    var on = false
    var size: CGFloat = 28
    var action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    init(_ icon: String, _ help: String, on: Bool = false, size: CGFloat = 28, action: @escaping () -> Void) {
        self.icon = icon; self.help = help; self.on = on; self.size = size; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size * 0.46))
                .foregroundStyle(on || hover ? Theme.text : Theme.muted)
                .frame(width: size, height: size)
                .background(on ? Theme.selected : hover && enabled ? Theme.raised : .clear, in: .rect(cornerRadius: 7))
                .contentShape(.rect)
        }
        .buttonStyle(.plain).opacity(enabled ? 1 : 0.35)
        .onHover { hover = $0 }.help(help).accessibilityLabel(help)
    }
}

/// Bordered pill used for secondary actions and suggestions.
struct PillStyle: ButtonStyle {
    var strong = false
    var wide = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.system(size: 12, weight: strong ? .semibold : .regular)).lineLimit(1)
            .foregroundStyle(strong ? Theme.onStrong : Theme.text)
            .frame(maxWidth: wide ? .infinity : nil)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(strong ? Theme.strong : Theme.raised, in: .rect(cornerRadius: 9))
            .overlay { if !strong { RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line) } }
            .opacity(!enabled ? 0.4 : c.isPressed ? 0.7 : 1).contentShape(.rect)
    }
}

struct SearchField: View {
    var prompt: String
    @Binding var text: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
            TextField(prompt, text: $text).textFieldStyle(.plain)
        }
        .font(.system(size: 12)).padding(.horizontal, 9).padding(.vertical, 6)
        .background(Theme.raised, in: .rect(cornerRadius: 8))
    }
}

/// Lays children out left to right, wrapping to new lines.
struct Flow: Layout {
    var spacing: CGFloat = 6
    var centered = false
    private func rows(_ width: CGFloat, _ subviews: Subviews) -> [(items: [(Int, CGSize)], w: CGFloat, h: CGFloat)] {
        var out: [(items: [(Int, CGSize)], w: CGFloat, h: CGFloat)] = []
        for i in subviews.indices {
            let s = subviews[i].sizeThatFits(.init(width: width, height: nil))
            if let l = out.last, l.w + spacing + s.width <= width {
                out[out.count - 1].items.append((i, s)); out[out.count - 1].w += spacing + s.width; out[out.count - 1].h = max(l.h, s.height)
            } else { out.append(([(i, s)], s.width, s.height)) }
        }
        return out
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let r = rows(proposal.width ?? 400, subviews)
        return CGSize(width: proposal.width ?? r.map(\.w).max() ?? 0, height: r.map(\.h).reduce(0, +) + spacing * CGFloat(max(0, r.count - 1)))
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = b.minY
        for r in rows(b.width, subviews) {
            var x = b.minX + (centered ? (b.width - r.w) / 2 : 0)
            for (i, s) in r.items { subviews[i].place(at: CGPoint(x: x, y: y), proposal: .init(s)); x += s.width + spacing }
            y += r.h + spacing
        }
    }
}

/// The app mark, drawn so it needs no bundled image.
struct Logo: View {
    var size: CGFloat = 22
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.22).fill(Color(.sRGB, red: 0.051, green: 0.58, blue: 0.533))
            .frame(width: size, height: size)
            .overlay { Text("A").font(.system(size: size * 0.55, weight: .semibold)).foregroundStyle(.white) }
            .accessibilityHidden(true)
    }
}
