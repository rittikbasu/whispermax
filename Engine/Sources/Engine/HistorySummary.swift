import Foundation

public struct HistorySummary {
    public struct Day: Identifiable {
        public let date: Date
        public let words: Int
        public let level: Int?
        public let isToday: Bool

        public var id: Date { date }
    }

    public enum Period: Equatable {
        case empty
        case today
        case firstWeek(Int)
        case since(Date)
        case pastYear
    }

    public let days: [Day]
    public let period: Period
    public let words: Int
    public let savedMinutes: Double
    public let speakingPace: Int?
    public let busiestDay: Date?
    public let longestRun: Int?
    public let today: Date
    private let locale: Locale
    private let historyStart: Date?

    public init(
        totals: [String: DailyTotal], now: Date, calendar localCalendar: Calendar = .current,
        locale: Locale = .current
    ) {
        self.locale = locale
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = localCalendar.timeZone
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        let today = calendar.startOfDay(for: now)
        self.today = today
        let keyFormat = Date.VerbatimFormatStyle(
            format: "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits)",
            locale: Locale(identifier: "en_US_POSIX"), timeZone: calendar.timeZone, calendar: calendar
        )
        let yearAgo = calendar.date(byAdding: .year, value: -1, to: today)!
        let active = totals.compactMap { key, total -> (Date, DailyTotal)? in
            guard total.words > 0,
                  let date = try? Date(key, strategy: keyFormat.parseStrategy),
                  date <= today else { return nil }
            return (date, total)
        }.sorted { $0.0 < $1.0 }
        let firstDay = active.first?.0 ?? today
        let useDays = calendar.dateComponents([.day], from: firstDay, to: today).day! + 1
        let trailing = firstDay <= yearAgo
        if active.isEmpty {
            period = .empty
        } else if trailing {
            period = .pastYear
        } else if useDays == 1 {
            period = .today
        } else if useDays <= 7 {
            period = .firstWeek(useDays)
        } else {
            period = .since(firstDay)
        }

        let currentMonday = calendar.dateInterval(of: .weekOfYear, for: today)!.start
        let start = trailing ? calendar.date(byAdding: .weekOfYear, value: -52, to: currentMonday)!
            : calendar.dateInterval(of: .weekOfYear, for: firstDay)!.start
        let counts = Dictionary(uniqueKeysWithValues: active.map { ($0.0, $0.1.words) })
        let distribution = active.map { $0.1.words }.sorted()
        let thresholds = distribution.isEmpty ? [] : [0.25, 0.6, 0.85].map {
            distribution[Int((Double(distribution.count - 1) * $0).rounded())]
        }
        days = (0..<(53 * 7)).map { offset in
            let date = calendar.date(byAdding: .day, value: offset, to: start)!
            let words = counts[date, default: 0]
            let level = words == 0 ? 0 : thresholds.isEmpty || words == distribution[distribution.count / 2] ? 2
                : 1 + thresholds.filter { words > $0 }.count
            return Day(date: date, words: words, level: date > today ? nil : level, isToday: date == today)
        }

        historyStart = trailing ? calendar.date(byAdding: .day, value: 1, to: yearAgo) : nil
        let periodDays = trailing ? active.filter { $0.0 > yearAgo } : active
        let wordCount = periodDays.reduce(0) { $0 + $1.1.words }
        let seconds = periodDays.reduce(0) { $0 + $1.1.seconds }
        words = wordCount
        savedMinutes = max(0, Double(wordCount) / 45 - seconds / 60)
        speakingPace = useDays > 7 && seconds >= 1 ? Int((Double(wordCount) * 60 / seconds).rounded()) : nil
        busiestDay = useDays > 7 ? periodDays.max { $0.1.words < $1.1.words }?.0 : nil
        var longest = 0
        var run = 0
        var previous: Date?
        for (date, _) in periodDays {
            run = previous.flatMap { calendar.date(byAdding: .day, value: 1, to: $0) } == date ? run + 1 : 1
            longest = max(longest, run)
            previous = date
        }
        longestRun = useDays > 7 && longest > 1 ? longest : nil
    }

    public var sentence: (emphasis: String, continuation: String)? {
        let count = words.formatted(.number.locale(locale)) + (words == 1 ? " word" : " words")
        switch period {
        case .empty:
            return nil
        case .today:
            return (count, " so far today.")
        case .firstWeek(let days):
            return (count, " in your first \(Self.spelledOut(days)) days.")
        case .since(let firstDay):
            return (count, " since \(firstDay.formatted(.dateTime.month(.wide).locale(Locale(identifier: "en_US"))))." + savedSentence)
        case .pastYear:
            return (count, " in the past year." + savedSentence)
        }
    }

    public var savedTime: String? {
        guard savedMinutes >= 10 else { return nil }
        let hours = Int((savedMinutes / 60).rounded())
        return savedMinutes < 60 ? "\(Int(savedMinutes.rounded(.down))) minutes" : "\(hours.formatted(.number.locale(locale))) \(hours == 1 ? "hour" : "hours")"
    }

    private var savedSentence: String {
        savedTime.map { " About \($0) of typing saved." } ?? ""
    }

    public var wordCaption: String {
        switch period {
        case .pastYear: "words in the past year"
        case .today: "words so far today"
        default: "words dictated"
        }
    }

    public func facts(in entries: [TranscriptEntry]) -> [String] {
        guard let busiestDay else { return [] }
        let date = busiestDay.formatted(.dateTime.day().month(.wide).locale(Locale(identifier: "en_GB")))
        var facts = ["Busiest day \(date)"]
        if let longestRun { facts.append("Longest run \(longestRun) days") }

        var counts: [String: Int] = [:]
        for entry in entries.prefix(while: { entry in historyStart.map { entry.createdAt >= $0 } ?? true })
        where entry.outcome != .notLanded {
            if let name = entry.insertionTargetName { counts[name, default: 0] += 1 }
        }
        if let app = counts.min(by: { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }), app.value > 1 {
            facts.append("Mostly in \(app.key)")
        }
        return facts
    }

    private static func spelledOut(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .spellOut
        return formatter.string(from: value as NSNumber)!
    }
}
