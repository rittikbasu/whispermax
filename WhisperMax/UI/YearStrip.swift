import SwiftUI

struct YearStrip<Headline: View>: View {
    @Environment(\.locale) private var locale
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    let summary: HistorySummary
    var matchingDays: [Date: Int]?
    var pointedDay: Date?
    let choose: (HistorySummary.Day) -> Void
    @ViewBuilder let headline: (HistorySummary.Day?) -> Headline
    @State private var hovered: Date?
    @State private var keyboard: Date?
    @FocusState private var focused: Bool

    private let square: CGFloat = 7
    private let pitch: CGFloat = 9.5
    @ScaledMetric(relativeTo: .caption2) private var monthSize: CGFloat = 10.5

    var body: some View {
        let selected = day(on: hovered ?? keyboard ?? pointedDay)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                grid(selected: selected?.date)
                ZStack(alignment: .topLeading) {
                    ForEach(months, id: \.offset) { offset, day in
                        Text(day.date.formatted(.dateTime.month(.abbreviated).locale(locale)))
                            .fixedSize()
                            .offset(x: CGFloat(min(offset / 7, 50)) * pitch)
                    }
                }
                .font(.system(size: monthSize))
                .foregroundStyle(WindowStyle.tertiary)
                .frame(height: ceil(monthSize * 1.3))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Year of dictation")
            .accessibilityValue(day(on: keyboard).map(spokenValue)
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
                if enabled, let day = day(on: keyboard) { choose(day) }
            }

            headline(selected)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func grid(selected: Date?) -> some View {
        Canvas { context, _ in
            let future = contrast == .increased ? WindowStyle.futureDayContrast : WindowStyle.futureDay
            var fills = Array(repeating: Path(), count: WindowStyle.levels.count + 1)
            var todayOutline = Path()
            var selectedOutline = Path()
            for (index, day) in summary.days.enumerated() {
                let rect = CGRect(x: CGFloat(index / 7) * pitch, y: CGFloat(index % 7) * pitch,
                                  width: square, height: square)
                let level = day.level.map { level in
                    matchingDays.map { $0[day.date] == nil ? 0 : 4 } ?? level
                } ?? WindowStyle.levels.count
                fills[level].addRoundedRect(in: rect, cornerSize: CGSize(width: 2, height: 2))
                if day.date == selected {
                    selectedOutline.addRoundedRect(in: rect.insetBy(dx: 0.75, dy: 0.75),
                                                   cornerSize: CGSize(width: 1.25, height: 1.25))
                } else if day.isToday {
                    todayOutline.addRoundedRect(in: rect.insetBy(dx: 0.5, dy: 0.5),
                                                cornerSize: CGSize(width: 1.5, height: 1.5))
                }
            }
            for (path, color) in zip(fills, WindowStyle.levels + [future]) where !path.isEmpty {
                context.fill(path, with: .color(color))
            }
            context.stroke(todayOutline, with: .color(.white), lineWidth: 1)
            context.stroke(selectedOutline, with: .color(.white), lineWidth: 1.5)
        }
        .frame(width: 501, height: 64)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            if enabled, case .active(let point) = phase { hovered = day(at: point)?.date }
            else { hovered = nil }
        }
        .onTapGesture { point in
            if enabled, let day = day(at: point) { choose(day) }
        }
        .focusable(enabled)
        .focusEffectDisabled()
        .focused($focused)
        .onChange(of: focused) {
            keyboard = focused ? keyboard ?? summary.days.first(where: \.isToday)?.date : nil
        }
        .onKeyPress(.leftArrow) { move(-7) }
        .onKeyPress(.rightArrow) { move(7) }
        .onKeyPress(.upArrow) { move(-1) }
        .onKeyPress(.downArrow) { move(1) }
        .onKeyPress(.return) {
            guard enabled, let day = day(on: hovered ?? keyboard) else { return .ignored }
            choose(day)
            return .handled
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
        guard enabled, let today = summary.days.firstIndex(where: \.isToday) else { return .ignored }
        let origin = summary.days.firstIndex { $0.date == keyboard } ?? today
        keyboard = summary.days[min(max(origin + distance, 0), today)].date
        hovered = nil
        return .handled
    }

    private func day(on date: Date?) -> HistorySummary.Day? {
        date.flatMap { date in summary.days.first { $0.date == date && $0.level != nil } }
    }

    private func day(at point: CGPoint) -> HistorySummary.Day? {
        guard point.x >= 0, point.y >= 0, point.x < 501, point.y < 64,
              point.x.truncatingRemainder(dividingBy: pitch) < square,
              point.y.truncatingRemainder(dividingBy: pitch) < square else { return nil }
        let day = summary.days[Int(point.x / pitch) * 7 + Int(point.y / pitch)]
        return day.level == nil ? nil : day
    }

    private func spokenValue(for day: HistorySummary.Day) -> String {
        let date = day.date.formatted(.dateTime.weekday(.wide).day().month(.wide).locale(locale))
        if let matchingDays { return "\(matchingDays[day.date] == nil ? "No matches" : "Matches"), \(date)" }
        return "\(day.words.formatted(.number.locale(locale))) \(day.words == 1 ? "word" : "words"), \(date)"
    }
}
