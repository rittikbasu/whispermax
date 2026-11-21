import AppKit
import SwiftUI

struct YearStrip: View {
    @Environment(\.locale) private var locale
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    let summary: HistorySummary
    var matchingDays: [Date: Int]?
    var choose: ((HistorySummary.Day) -> Void)?
    @State private var hovered: Int?
    @State private var keyboard: Int?
    @FocusState private var focused: Bool

    private let square: CGFloat = 7
    private let pitch: CGFloat = 9.5
    @ScaledMetric(relativeTo: .caption2) private var monthSize: CGFloat = 10
    @ScaledMetric(relativeTo: .caption) private var tipSize: CGFloat = 11.5
    @ScaledMetric(relativeTo: .caption) private var tipWidth: CGFloat = 156

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Canvas { context, _ in
                var levels = Array(repeating: Path(), count: WindowStyle.levels.count)
                var future = Path()
                var todayOutline = Path()
                var selectedOutline = Path()
                for (index, day) in summary.days.enumerated() {
                    let rect = CGRect(x: 3 + CGFloat(index / 7) * pitch, y: 3 + CGFloat(index % 7) * pitch,
                                      width: square, height: square)
                    let matched = matchingDays?[day.date] != nil
                    if let level = matchingDays != nil ? (matched ? 4 : 0) : day.level {
                        levels[level].addRoundedRect(in: rect, cornerSize: CGSize(width: 2, height: 2))
                    } else {
                        future.addRoundedRect(in: rect.insetBy(dx: 0.25, dy: 0.25),
                                              cornerSize: CGSize(width: 1.75, height: 1.75))
                    }
                    if (day.isToday && matchingDays == nil) || index == hovered || (focused && index == keyboard) {
                        let outline = rect.insetBy(dx: -2, dy: -2)
                        let radius = CGSize(width: 3, height: 3)
                        if day.isToday { todayOutline.addRoundedRect(in: outline, cornerSize: radius) }
                        else { selectedOutline.addRoundedRect(in: outline, cornerSize: radius) }
                    }
                }
                for (path, color) in zip(levels, WindowStyle.levels) where !path.isEmpty {
                    context.fill(path, with: .color(color))
                }
                context.stroke(future, with: .color(contrast == .increased ? WindowStyle.placeholder : WindowStyle.future),
                               lineWidth: contrast == .increased ? 1 : 0.5)
                context.stroke(todayOutline, with: .color(WindowStyle.primary))
                context.stroke(selectedOutline, with: .color(WindowStyle.secondary))
            }
            .frame(width: 507, height: 70)
            .padding(-3)
            .contentShape(Rectangle())
            .overlay(alignment: .topLeading) {
                if let index = hovered ?? (focused ? keyboard : nil) {
                    let width = min(480, tipWidth)
                    Text(tip(for: summary.days[index]))
                        .font(.system(size: tipSize, design: .monospaced))
                        .foregroundStyle(WindowStyle.primary)
                        .frame(maxWidth: width)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(WindowStyle.raised, in: RoundedRectangle(cornerRadius: 6))
                        .offset(x: max(0, min(CGFloat(index / 7) * pitch - 22, 488 - width)),
                                y: CGFloat(index % 7) * pitch + square + 4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onContinuousHover { phase in
                guard enabled, choose != nil else { return }
                if case .active(let point) = phase { hovered = index(at: point) }
                else { hovered = nil }
            }
            .onTapGesture { point in
                if enabled, let index = index(at: point) { choose?(summary.days[index]) }
            }
            .focusable(enabled && choose != nil)
            .focused($focused)
            .onKeyPress(.leftArrow) { move(-7) }
            .onKeyPress(.rightArrow) { move(7) }
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(.downArrow) { move(1) }
            .onKeyPress(.return) {
                guard enabled, let keyboard, let choose else { return .ignored }
                choose(summary.days[keyboard])
                return .handled
            }

            ZStack(alignment: .topLeading) {
                ForEach(months, id: \.offset) { offset, day in
                    Text(day.date.formatted(.dateTime.month(.abbreviated)))
                        .fixedSize()
                        .offset(x: CGFloat(min(offset / 7, 50)) * pitch)
                }
            }
            .font(.system(size: monthSize, design: .monospaced))
            .foregroundStyle(WindowStyle.tertiary)
            .frame(height: ceil(monthSize * 1.3))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Year of dictation")
        .accessibilityValue(keyboard.map { tip(for: summary.days[$0]) }
                            ?? matchingDays.map { starts in
                                let count = summary.days.count { starts[$0.date] != nil }
                                return "\(count.formatted()) matching \(count == 1 ? "day" : "days")"
                            }
                            ?? "\(summary.words.formatted(.number.locale(locale))) words")
        .accessibilityHint("Use the arrow keys to select a day, then press Return to see it in History.")
        .accessibilityAdjustableAction { direction in
            _ = move(direction == .increment ? 1 : -1)
        }
        .accessibilityAction {
            if enabled, let keyboard { choose?(summary.days[keyboard]) }
        }
    }

    private var months: [(offset: Int, element: HistorySummary.Day)] {
        let calendar = Calendar.current
        return summary.days.enumerated().filter { offset, day in
            let number = calendar.component(.day, from: day.date)
            if number == 1 { return true }
            return offset == 0 && calendar.range(of: .day, in: .month, for: day.date)!.count - number >= 17
        }
    }

    private func move(_ distance: Int) -> KeyPress.Result {
        guard enabled, choose != nil else { return .ignored }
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
        let date = day.date.formatted(.dateTime.day().month(.abbreviated).locale(Locale(identifier: "en_GB")))
        if let matchingDays { return "\(matchingDays[day.date] == nil ? "No matches" : "Matches") · \(date)" }
        return "\(day.words.formatted(.number.locale(locale))) \(day.words == 1 ? "word" : "words") · \(date)"
    }
}
