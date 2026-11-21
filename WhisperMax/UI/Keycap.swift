import SwiftUI

struct Keycap: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let label: String
    let size: CGFloat
    var lit: Bool
    var muted: Bool

    init(_ label: String, size: CGFloat, lit: Bool = false, muted: Bool = false) {
        self.label = label
        self.size = size
        self.lit = lit
        self.muted = muted
    }

    var body: some View {
        Text(label)
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(lit ? WindowStyle.background : muted && contrast == .standard
                             ? WindowStyle.placeholder : WindowStyle.primary)
            .padding(.horizontal, size * 0.44)
            .padding(.vertical, size * 0.07)
            .background(lit ? WindowStyle.primary : WindowStyle.raised, in: RoundedRectangle(cornerRadius: size * 0.4))
    }
}
