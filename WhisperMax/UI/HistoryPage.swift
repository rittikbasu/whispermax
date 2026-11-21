import AppKit
import SwiftUI

struct HistoryScene {
    var more = false
    var hovered: UUID?
    var correction: NSRange?
    var replacement = ""
}

struct HistoryPage: View {
    @Environment(AppController.self) private var controller
    @Environment(\.locale) private var locale
    let now: Date
    let scene: HistoryScene
    @State private var more = false
    @State private var facts: [String] = []
    @State private var missing: HistorySummary.Day?

    var body: some View {
        let summary = HistorySummary(totals: controller.dailyTotals, now: now, locale: locale)
        let entries = controller.history
        let missingIndex = missing.map { firstIndex(on: $0.date, in: entries) }
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    headline(summary) { day in
                        let index = firstIndex(on: day.date, in: entries)
                        if index < entries.count, Calendar.current.isDate(entries[index].createdAt, inSameDayAs: day.date) {
                            missing = nil
                            scroll.scrollTo(entries[index].id, anchor: .top)
                        } else if missing?.id == day.id {
                            scrollToMissing(at: index, entries: entries, with: scroll)
                        } else {
                            missing = day
                        }
                    }
                    .zIndex(1)
                    .padding(.bottom, 22)

                    ForEach(entries.enumerated(), id: \.element.id) { index, entry in
                        VStack(alignment: .leading, spacing: 0) {
                            if index == missingIndex, let missing { missingRow(missing) }
                            if index == 0 || !Calendar.current.isDate(entry.createdAt, inSameDayAs: entries[index - 1].createdAt) {
                                dayLabel(entry.createdAt)
                                    .padding(.top, index == 0 ? 0 : 12)
                                    .padding(.bottom, 6)
                            }
                            HistoryRow(entry: entry, scene: scene.hovered == entry.id ? scene : HistoryScene())
                        }
                    }
                    if missingIndex == entries.count, let missing {
                        missingRow(missing)
                            .id("missing-day")
                    }
                }
                .frame(maxWidth: WindowStyle.width, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 14)
                .padding(.bottom, 36)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .onChange(of: missing?.id) {
                if let missingIndex {
                    scrollToMissing(at: missingIndex, entries: entries, with: scroll)
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let deletion = controller.pendingTranscriptDeletion {
                HStack(spacing: 12) {
                    Text(deletion.title)
                    Button("Undo", action: controller.undoPendingDeletion)
                        .keyboardShortcut("z", modifiers: .command)
                }
                .font(WindowStyle.small)
                .padding(10)
                .background(WindowStyle.raised, in: WindowStyle.row)
                .padding(16)
            }
        }
        .onChange(of: more || scene.more, initial: true) { _, expanded in
            if expanded { facts = summary.facts(in: entries) }
        }
        .onChange(of: entries.count) {
            if more || scene.more { facts = summary.facts(in: entries) }
        }
        .onChange(of: controller.dailyTotals) {
            if more || scene.more { facts = summary.facts(in: entries) }
        }
    }

    private func headline(_ summary: HistorySummary, choose: @escaping (HistorySummary.Day) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            YearStrip(summary: summary, choose: choose)
            if more || scene.more {
                figures(summary)
                    .overlay(alignment: .topTrailing) {
                        Button("Less") { more = false }
                            .font(WindowStyle.small)
                            .foregroundStyle(WindowStyle.tertiary)
                            .buttonStyle(.plain)
                    }
                .padding(.top, 16)
                Rectangle().fill(WindowStyle.hairline).frame(height: 1)
                    .padding(.top, 18)
                    .padding(.bottom, 12)
                HStack(alignment: .firstTextBaseline) {
                    Text(facts.joined(separator: " · "))
                        .foregroundStyle(WindowStyle.tertiary)
                    Spacer(minLength: 12)
                    Button("Copy as image") { copySummary(summary) }
                        .foregroundStyle(WindowStyle.secondary)
                        .buttonStyle(.plain)
                        .fixedSize()
                }
                .font(WindowStyle.small)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if let sentence = summary.sentence {
                        let lead = Text(sentence.emphasis).foregroundStyle(WindowStyle.primary).fontWeight(.medium)
                        Text("\(lead)\(sentence.continuation)")
                    } else if controller.usesOptionTapShortcut {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text("Your year starts here. Tap").fixedSize()
                            keycap("⌥")
                            keycap("⌥")
                            Text("in any app and start talking.")
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Your year starts here. Tap Option twice in any app and start talking.")
                    } else if controller.hotkeyRegistrationFailure == nil {
                        Text("Your year starts here. Press ⌃⌥⇧ Space in any app and start talking.")
                    } else {
                        Text("Your year starts here. Start recording from the menu bar and start talking.")
                    }
                    Spacer(minLength: 0)
                    if summary.words > 0 {
                        Button("More ›") { more = true }
                            .accessibilityLabel("More history statistics")
                            .buttonStyle(.plain)
                            .font(WindowStyle.small)
                            .foregroundStyle(WindowStyle.tertiary)
                            .fixedSize()
                    }
                }
                .font(WindowStyle.body)
                .lineSpacing(4)
                .foregroundStyle(WindowStyle.secondary)
                .padding(.top, 13)
            }
        }
    }

    private func keycap(_ key: String) -> some View {
        Text(key)
            .font(WindowStyle.small)
            .foregroundStyle(WindowStyle.primary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(WindowStyle.raised, in: RoundedRectangle(cornerRadius: 5))
    }

    private func figures(_ summary: HistorySummary) -> some View {
        HStack(alignment: .top, spacing: 16) {
            figure(summary.words.formatted(.number.locale(locale)), summary.wordCaption)
            if let saved = summary.savedTime { figure(saved, "of typing saved") }
            if let pace = summary.speakingPace { figure(pace.formatted(.number.locale(locale)), "words a minute, spoken") }
        }
    }

    private func figure(_ value: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(WindowStyle.figure)
            Text(detail).font(WindowStyle.small).foregroundStyle(WindowStyle.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func copySummary(_ summary: HistorySummary) {
        let content = VStack(alignment: .leading, spacing: 16) {
            YearStrip(summary: summary)
            figures(summary)
            if !facts.isEmpty {
                Text(facts.joined(separator: " · ")).font(WindowStyle.small).foregroundStyle(WindowStyle.tertiary)
            }
        }
        .frame(width: WindowStyle.width)
        .padding(24)
        .background(WindowStyle.background)
        .foregroundStyle(WindowStyle.primary)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        if let image = renderer.nsImage {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([image])
        }
    }

    private func dayLabel(_ date: Date) -> some View {
        let calendar = Calendar.current
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!
        let label = calendar.isDate(date, inSameDayAs: now) ? "Today"
            : calendar.isDate(date, inSameDayAs: yesterday) ? "Yesterday"
            : date.formatted(.dateTime.weekday(.wide).day().month(.wide).locale(Locale(identifier: "en_GB")))
        return Text(label)
            .font(WindowStyle.small.weight(.medium))
            .foregroundStyle(WindowStyle.tertiary)
            .accessibilityAddTraits(.isHeader)
    }

    private func missingRow(_ day: HistorySummary.Day) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            dayLabel(day.date)
            Text(missingText(day))
                .font(WindowStyle.body)
                .foregroundStyle(WindowStyle.secondary)
        }
        .padding(.bottom, 14)
    }

    private func scrollToMissing(at index: Int, entries: [TranscriptEntry], with scroll: ScrollViewProxy) {
        if index == entries.count { scroll.scrollTo("missing-day", anchor: .top) }
        else { scroll.scrollTo(entries[index].id, anchor: .top) }
    }

    private func missingText(_ day: HistorySummary.Day) -> String {
        let date = day.date.formatted(.dateTime.day().month(.wide).locale(Locale(identifier: "en_GB")))
        if day.words == 0 { return "No words on \(date)." }
        return "\(day.words.formatted(.number.locale(locale))) \(day.words == 1 ? "word" : "words") on \(date). The text is no longer kept."
    }

    private func firstIndex(on date: Date, in entries: [TranscriptEntry]) -> Int {
        let end = Calendar.current.date(byAdding: .day, value: 1, to: date)!
        var low = 0
        var high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].createdAt >= end { low = middle + 1 }
            else { high = middle }
        }
        return low
    }
}
