import AppKit
import SwiftUI

struct YearStrip: View {
    @Environment(\.locale) private var locale
    @Environment(\.colorSchemeContrast) private var contrast
    let summary: HistorySummary
    var choose: ((HistorySummary.Day) -> Void)?
    @State private var hovered: Int?
    @State private var keyboard: Int?
    @FocusState private var focused: Bool

    private let square: CGFloat = 7
    private let pitch: CGFloat = 9.5
    private let monthFont = Font.system(size: 10, design: .monospaced)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Canvas { context, _ in
                for (index, day) in summary.days.enumerated() {
                    let rect = CGRect(x: 3 + CGFloat(index / 7) * pitch, y: 3 + CGFloat(index % 7) * pitch,
                                      width: square, height: square)
                    let cell = Path(roundedRect: rect, cornerRadius: 2)
                    if let level = day.level {
                        context.fill(cell, with: .color(WindowStyle.levels[level]))
                    } else {
                        let outline = Path(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), cornerRadius: 1.75)
                        context.stroke(outline, with: .color(contrast == .increased ? WindowStyle.placeholder : WindowStyle.future),
                                       lineWidth: contrast == .increased ? 1 : 0.5)
                    }
                    if day.isToday || index == hovered || (focused && index == keyboard) {
                        let outline = Path(roundedRect: rect.insetBy(dx: -2, dy: -2), cornerRadius: 3)
                        context.stroke(outline, with: .color(day.isToday ? WindowStyle.primary : WindowStyle.secondary),
                                       lineWidth: 1)
                    }
                }
            }
            .frame(width: 507, height: 70)
            .padding(-3)
            .contentShape(Rectangle())
            .overlay(alignment: .topLeading) {
                if let index = hovered ?? (focused ? keyboard : nil) {
                    Text(tip(for: summary.days[index]))
                        .font(WindowStyle.time)
                        .foregroundStyle(WindowStyle.primary)
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(WindowStyle.raised, in: RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(WindowStyle.hairline) }
                        .offset(x: max(0, min(CGFloat(index / 7) * pitch - 22, 346)),
                                y: CGFloat(index % 7) * pitch - 28)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onContinuousHover { phase in
                guard choose != nil else { return }
                if case .active(let point) = phase { hovered = index(at: point) }
                else { hovered = nil }
            }
            .onTapGesture { point in
                if let index = index(at: point) { choose?(summary.days[index]) }
            }
            .focusable(choose != nil)
            .focused($focused)
            .onKeyPress(.leftArrow) { move(-7) }
            .onKeyPress(.rightArrow) { move(7) }
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(.downArrow) { move(1) }
            .onKeyPress(.return) {
                if let keyboard { choose?(summary.days[keyboard]) }
                return .handled
            }

            ZStack(alignment: .topLeading) {
                ForEach(months, id: \.offset) { offset, day in
                    Text(day.date.formatted(.dateTime.month(.abbreviated)))
                        .fixedSize()
                        .offset(x: CGFloat(min(offset / 7, 50)) * pitch)
                }
            }
            .font(monthFont)
            .foregroundStyle(WindowStyle.tertiary)
            .frame(height: 13)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Year of dictation")
        .accessibilityValue(keyboard.map { tip(for: summary.days[$0]) } ?? "\(summary.words.formatted(.number.locale(locale))) words")
        .accessibilityHint("Use the arrow keys to select a day, then press Return to see it in History.")
        .accessibilityAdjustableAction { direction in
            _ = move(direction == .increment ? 1 : -1)
        }
        .accessibilityAction {
            if let keyboard { choose?(summary.days[keyboard]) }
        }
    }

    private var months: [(offset: Int, element: HistorySummary.Day)] {
        summary.days.enumerated().filter { offset, day in
            let number = Calendar.current.component(.day, from: day.date)
            let daysInMonth = Calendar.current.range(of: .day, in: .month, for: day.date)!.count
            return number == 1 || (offset == 0 && daysInMonth - number >= 17)
        }
    }

    private func move(_ distance: Int) -> KeyPress.Result {
        let origin = keyboard ?? summary.days.firstIndex(where: \.isToday) ?? 0
        keyboard = min(max(origin + distance, 0), summary.days.count - 1)
        return .handled
    }

    private func index(at point: CGPoint) -> Int? {
        guard point.x >= 0, point.y >= 0, point.x < 501, point.y < 64,
              point.x.truncatingRemainder(dividingBy: pitch) < square,
              point.y.truncatingRemainder(dividingBy: pitch) < square else { return nil }
        return Int(point.x / pitch) * 7 + Int(point.y / pitch)
    }

    private func tip(for day: HistorySummary.Day) -> String {
        "\(day.words.formatted(.number.locale(locale))) \(day.words == 1 ? "word" : "words") · \(day.date.formatted(.dateTime.day().month(.abbreviated).locale(Locale(identifier: "en_GB"))))"
    }
}
