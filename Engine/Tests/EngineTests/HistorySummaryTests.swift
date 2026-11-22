import Engine
import Foundation
import Testing

private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    return calendar
}()

private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day))!
}

private func total(_ words: Int, _ seconds: Double = 0) -> DailyTotal {
    DailyTotal(words: words, seconds: seconds, dictations: 1)
}

@Test func showsRepresentableStatisticsWhenRecoveredCountsAreVeryLarge() {
    let summary = HistorySummary(
        totals: ["2026-03-01": total(.max, 1), "2026-03-10": total(1, 1)],
        now: date(2026, 3, 10), calendar: calendar
    )
    #expect(summary.words == .max && summary.speakingPace == nil)
}

@Test
func firstUseStartsWithMondayAndOutlinesFutureDays() {
    let now = date(2026, 3, 10)
    let empty = HistorySummary(totals: [:], now: now, calendar: calendar)
    #expect(empty.period == .empty)
    #expect(empty.sentence == nil)
    #expect(empty.days.count == 53 * 7)
    #expect(empty.days[0].date == date(2026, 3, 9))
    #expect(empty.days[1].isToday)
    #expect(empty.days[1].level == 0)
    #expect(empty.days[2].level == nil)

    let today = HistorySummary(totals: ["2026-03-10": total(38)], now: now, calendar: calendar)
    #expect(today.period == .today)
    #expect(today.days[1].words == 38)
    #expect(today.days[1].level == 2)
    #expect(today.sentence?.emphasis == "38 words")
    #expect(today.sentence?.continuation == " so far today.")
}

@Test
func firstWeekCountsCalendarDaysAcrossDaylightSavingAndOmitsAverages() {
    let summary = HistorySummary(
        totals: ["2026-03-07": total(600, 24), "2026-03-09": total(1_312, 30)],
        now: date(2026, 3, 10), calendar: calendar
    )
    #expect(summary.period == .firstWeek(4))
    #expect(summary.words == 1_912)
    #expect(summary.sentence?.continuation == " in your first four days.")
    #expect(summary.speakingPace == nil)
    #expect(summary.busiestDay == nil)
    #expect(summary.longestRun == nil)
    #expect(summary.days[0].date == date(2026, 3, 2))
    #expect(summary.days[7].date == date(2026, 3, 9))
}

@Test
func thresholdsScaleWithTheUserAndPreserveTies() {
    let words = [1, 3, 11, 22, 22, 30, 45, 52, 100, 120, 4_000]
    func levels(multipliedBy factor: Int) -> [Int] {
        let totals = Dictionary(uniqueKeysWithValues: words.enumerated().map {
            (String(format: "2026-03-%02d", $0.offset + 1), total($0.element * factor))
        })
        let summary = HistorySummary(totals: totals, now: date(2026, 3, 11), calendar: calendar)
        return summary.days.filter { $0.words > 0 }.compactMap(\.level)
    }
    let values = levels(multipliedBy: 1)
    #expect(values == levels(multipliedBy: 10))
    #expect(Set(values) == [1, 2, 3, 4])
    #expect(values[3] == values[4])
    #expect(values[5] == 2)
}

@Test
func timeSavedSubtractsSpeakingTimeAndLeavesOutSmallSavings() {
    let now = date(2026, 5, 15)
    let summary = HistorySummary(totals: ["2026-03-01": total(86_400, 36_000)], now: now, calendar: calendar)
    #expect(summary.period == .since(date(2026, 3, 1)))
    #expect(summary.savedMinutes == 1_320)
    #expect(summary.savedTime == "22 hours")
    #expect(summary.speakingPace == 144)
    #expect(summary.sentence?.continuation == " since March. About 22 hours of typing saved.")

    let justBelow = HistorySummary(totals: ["2026-03-01": total(450, 1)], now: now, calendar: calendar)
    #expect(justBelow.savedTime == nil)
    #expect(justBelow.sentence?.continuation == " since March.")
    let boundary = HistorySummary(totals: ["2026-03-01": total(495, 60)], now: now, calendar: calendar)
    #expect(boundary.savedTime == "10 minutes")
}

@Test
func countsTrailingYearAndEndsTheStripOnTheSundayOfThisWeek() {
    let summary = HistorySummary(
        totals: ["2025-01-01": total(4_000), "2025-11-21": total(75), "2026-11-20": total(50),
                 "2026-11-21": total(35), "2026-11-22": total(500)],
        now: date(2026, 11, 21), calendar: calendar
    )
    #expect(summary.period == .pastYear)
    #expect(summary.words == 85)
    #expect(summary.days[0].date == date(2025, 11, 17))
    #expect(summary.days.last?.date == date(2026, 11, 22))
    #expect(summary.days.last?.level == nil)
    #expect(summary.busiestDay == date(2026, 11, 20))
    #expect(summary.longestRun == 2)
}

@Test
func mostUsedAppOnlyCountsKeptEntriesThatLandedWithinThePeriod() async {
    let now = date(2026, 11, 21)
    let summary = HistorySummary(
        totals: ["2025-11-01": total(1), "2026-11-21": total(20)], now: now, calendar: calendar
    )
    func entry(_ name: String, _ at: Date, _ method: InsertionOutcome = .pasted) -> TranscriptEntry {
        TranscriptEntry(id: UUID(), text: "Example", createdAt: at, duration: 4, outcome: method,
                        insertionTargetName: name, insertionTargetBundleIdentifier: nil, modelName: "Model")
    }
    let entries = [
        entry("App A", now, .notLanded), entry("App A", now, .notLanded), entry("App A", now, .notLanded),
        entry("App B", now), entry("App B", now), entry("App C", now),
        entry("App C", date(2025, 11, 21)), entry("App C", date(2025, 11, 21))
    ]
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    for entry in entries { library.append(entry) }
    #expect(summary.facts(mostUsedApp: await library.mostUsedApp(since: summary.historyStart)).last == "Mostly in App B")
    #expect(library.change(entries[3]))
    #expect(await library.mostUsedApp(since: summary.historyStart) == nil)
}
