import AppKit
import SwiftUI

enum WindowStyle {
    static let background = gray(0x0A)
    static let backgroundNS = NSColor(srgbRed: 10 / 255.0, green: 10 / 255.0, blue: 10 / 255.0, alpha: 1)
    static let raised = gray(0x14)
    static let primary = gray(0xED)
    static let secondary = gray(0xA1)
    static let tertiary = gray(0x8A)
    static let placeholder = gray(0x5C)
    static let filled = gray(0xF2)
    static let future = gray(0x2C)
    static let futureDay = gray(0x11)
    static let futureDayContrast = gray(0x1C)
    static let actionHover = gray(0x24)
    static let levels = [0x16, 0x33, 0x5C, 0x9A, 0xED].map(gray)
    static let width: CGFloat = 508
    static let bodySize: CGFloat = 14
    static let body = Font.system(size: bodySize)
    static let small = Font.system(size: 12)
    @MainActor static let tab = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let row = RoundedRectangle(cornerRadius: 10)

    private static func gray(_ byte: Int) -> Color {
        let value = Double(byte) / 255
        return Color(.sRGB, red: value, green: value, blue: value)
    }
}

extension View {
    func windowScrollFade() -> some View {
        modifier(WindowScrollFade())
    }
}

private struct WindowScrollFade: ViewModifier {
    @State private var scrolled = false

    func body(content: Content) -> some View {
        content
            .scrollEdgeEffectHidden(true, for: .top)
            .onScrollGeometryChange(for: Bool.self, of: { $0.contentOffset.y + $0.contentInsets.top > 0.5 }) {
                _, value in scrolled = value
            }
            .overlay(alignment: .top) {
                if scrolled {
                    LinearGradient(colors: [WindowStyle.background, WindowStyle.background.opacity(0)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 30)
                        .overlay(alignment: .top) {
                            WindowStyle.background.frame(height: 100).offset(y: -100)
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}
