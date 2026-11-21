import AppKit
import SwiftUI

enum WindowStyle {
    static let background = gray(0x0A)
    static let backgroundNS = NSColor(srgbRed: 10 / 255.0, green: 10 / 255.0, blue: 10 / 255.0, alpha: 1)
    static let raised = gray(0x14)
    static let hairline = gray(0x1A)
    static let primary = gray(0xED)
    static let secondary = gray(0xA1)
    static let tertiary = gray(0x8A)
    static let placeholder = gray(0x5C)
    static let filled = gray(0xF2)
    static let future = gray(0x2C)
    static let levels = [0x16, 0x33, 0x5C, 0x9A, 0xED].map(gray)
    static let width: CGFloat = 508
    static let bodySize: CGFloat = 14
    static let bodyLineHeight: CGFloat = 21
    static let body = Font.system(size: bodySize)
    static let small = Font.system(size: 12)
    static let time = Font.system(size: 11.5, design: .monospaced)
    @MainActor static let tab = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let figure = Font.system(size: 21, weight: .medium).monospacedDigit()
    static let row = RoundedRectangle(cornerRadius: 10)

    private static func gray(_ byte: Int) -> Color {
        let value = Double(byte) / 255
        return Color(.sRGB, red: value, green: value, blue: value)
    }
}
