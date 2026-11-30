import SwiftUI

struct Keycap: View {
    enum Style { case regular, demo, shortcut }

    @Environment(\.colorSchemeContrast) private var contrast
    let label: String
    let size: CGFloat
    var lit: Bool
    var muted: Bool
    var style: Style

    init(_ label: String, size: CGFloat, lit: Bool = false, muted: Bool = false, style: Style = .regular) {
        self.label = label
        self.size = size
        self.lit = lit
        self.muted = muted
        self.style = style
    }

    var body: some View {
        Text(label)
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(lit ? WindowStyle.background : ink)
            .padding(.horizontal, style == .demo ? 0 : size * 0.44)
            .padding(.vertical, style == .regular ? size * 0.07 : 0)
            .frame(minWidth: style == .shortcut ? size * 22 / 12 : nil)
            .frame(width: style == .demo ? 40 : nil, height: style == .demo ? 40 : style == .shortcut ? size * 20 / 12 : nil)
            .background(lit ? WindowStyle.filled : style == .regular ? WindowStyle.raised : Color(white: 26.0 / 255),
                        in: RoundedRectangle(cornerRadius: style == .demo ? 10 : size * 0.4))
    }

    private var ink: Color {
        if style == .demo { return WindowStyle.tertiary }
        return muted && contrast == .standard ? WindowStyle.placeholder : WindowStyle.primary
    }
}
