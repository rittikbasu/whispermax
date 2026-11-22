import AppKit
import SwiftUI

struct HistoryScene {
    var more = false
    var hovered: UUID?
    var correction: NSRange?
    var replacement = ""
#if DEBUG
    var connectDayPicker: ((@escaping (Date) -> Void) -> Void)?
    var searchCompleted: ((SearchResults) -> Void)?
#endif
}

struct HistoryPage: View {
    @Environment(AppController.self) private var controller
    @Environment(\.locale) private var locale
    let now: Date
    let scene: HistoryScene
    @Binding var correction: HistoryCorrection?
    var results: SearchResults?
    var awaitingSearch = false
    @State private var more = false
    @State private var mostUsedApp: String?
    @State private var missing: HistorySummary.Day?
    @State private var rows = 0..<Library.pageSize
    @State private var pagedRequest: SearchResults.Request?
    @State private var anchor: (Int, UnitPoint) = (0, .top)
    @ScaledMetric(relativeTo: .body) private var bodySize = WindowStyle.bodySize
    @ScaledMetric(relativeTo: .caption) private var smallSize: CGFloat = 12
    @ScaledMetric(relativeTo: .title3) private var figureSize: CGFloat = 21

    var body: some View {
        let summary = HistorySummary(totals: controller.dailyTotals, now: now, locale: locale)
        let revision = controller.historyRevision
        let request = results?.request
        let count = results?.hits.count ?? controller.historyCount
        let missingIndex = missing.map { firstIndex(on: $0.date) }
        func transcript(at index: Int) -> TranscriptEntry? {
            if let results { return controller.historyEntry(number: results.hits[index].number) }
            return controller.historyEntry(at: index)
        }
        let visibleRows = pagedRequest == request ? rows : 0..<Library.pageSize
        let lower = min(visibleRows.lowerBound, count)
        let upper = min(visibleRows.upperBound, count)
        return ScrollViewReader { scroll in
            let choose: (HistorySummary.Day) -> Void = { day in
                let index: Int
                if let results {
                    guard let match = results.dayStarts[day.date] else { return }
                    index = match
                } else {
                    index = firstIndex(on: day.date)
                    if let entry = controller.historyEntry(at: index),
                       Calendar.current.isDate(entry.createdAt, inSameDayAs: day.date) {
                        missing = nil
                    } else {
                        missing = day
                    }
                }
                anchor = (index, .top)
                rows = index..<(index + Library.pageSize * 2)
                if index == lower { scroll.scrollTo(index, anchor: .top) }
            }
            return ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if controller.historyPreparing {
                        Text("Preparing history…").font(.system(size: bodySize))
                    } else {
                        headline(summary, results: results, choose: choose)
                            .zIndex(1)
                            .padding(.bottom, 22)
                            .id(-1)

                        if results == nil, lower == 0 {
                            RecognitionRecoveries()
                        }
                        if lower > 0 {
                            Color.clear.frame(height: 1).accessibilityHidden(true)
                                .id("newer-\(lower)")
                                .onAppear {
                                    guard pagedRequest == request, rows.lowerBound == lower else { return }
                                    anchor = (lower, .top)
                                    let start = max(0, lower - Library.pageSize)
                                    rows = start..<min(upper, start + Library.pageSize * 4)
                                }
                        }
                        ForEach(lower..<upper, id: \.self) { index in
                            VStack(alignment: .leading, spacing: 0) {
                                if index == missingIndex, let missing { missingRow(missing) }
                                if let entry = transcript(at: index) {
                                    if index == lower || !Calendar.current.isDate(entry.createdAt, inSameDayAs:
                                        results.map { $0.hits[index - 1].date } ?? transcript(at: index - 1)?.createdAt ?? .distantPast) {
                                        dayLabel(entry.createdAt)
                                            .padding(.top, index == lower ? 0 : 12)
                                            .padding(.bottom, 6)
                                    }
                                    HistoryRow(entry: entry, scene: scene.hovered == entry.id ? scene : HistoryScene(),
                                               correction: $correction, query: request?.query ?? "")
                                        .id(entry.id)
                                }
                            }
                            .id(index)
                        }
                        if upper < count {
                            Color.clear.frame(height: 1).accessibilityHidden(true)
                                .id("older-\(upper)")
                                .onAppear {
                                    guard pagedRequest == request, rows.upperBound == upper else { return }
                                    anchor = (upper - 1, .bottom)
                                    let end = upper + Library.pageSize
                                    rows = max(lower, end - Library.pageSize * 4)..<end
                                }
                        }
                        if missingIndex == count, let missing { missingRow(missing).id(count) }
                    }
                }
                .disabled(awaitingSearch)
                .allowsHitTesting(!awaitingSearch)
                .accessibilityHidden(awaitingSearch)
                .frame(maxWidth: WindowStyle.width, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 14)
                .padding(.bottom, 36)
                .frame(maxWidth: .infinity, alignment: .top)
                .background(PageScrollVisibility())
            }
            .windowScrollFade()
            .onChange(of: rows) {
                scroll.scrollTo(anchor.0, anchor: anchor.1)
            }
            .onChange(of: request, initial: true) {
                guard pagedRequest != request else { return }
                pagedRequest = request
                anchor = (-1, .top)
                rows = 0..<Library.pageSize
                scroll.scrollTo(-1, anchor: .top)
            }
#if DEBUG
            .onChange(of: results?.dayStarts, initial: true) {
                scene.connectDayPicker? { date in
                    if let day = summary.days.first(where: { $0.date == date }) { choose(day) }
                }
            }
#endif
            .onChange(of: count) {
                if rows.lowerBound > 0 && count <= rows.lowerBound {
                    anchor = (0, .top)
                    rows = 0..<Library.pageSize
                }
            }
        }
        .task(id: results == nil && (more || scene.more) ? revision : nil) {
            mostUsedApp = nil
            guard results == nil, (more || scene.more), summary.busiestDay != nil else { return }
            let app = await controller.mostUsedApp(since: summary.historyStart)
            if !Task.isCancelled { mostUsedApp = app }
        }
    }

    private func headline(_ summary: HistorySummary, results: SearchResults?, choose: @escaping (HistorySummary.Day) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            YearStrip(summary: summary, matchingDays: results?.dayStarts, choose: choose)
            if let results {
                searchSentence(results)
                    .font(.system(size: bodySize))
                    .lineSpacing(4)
                    .foregroundStyle(WindowStyle.secondary)
                    .padding(.top, 13)
            } else if more || scene.more {
                let facts = summary.facts(mostUsedApp: mostUsedApp)
                figures(summary)
                    .overlay(alignment: .topTrailing) {
                        Button("Less") { more = false }
                            .font(.system(size: smallSize))
                            .foregroundStyle(WindowStyle.tertiary)
                            .buttonStyle(.plain)
                    }
                .padding(.top, 16)
                HStack(alignment: .firstTextBaseline) {
                    Text(facts.joined(separator: " · "))
                        .foregroundStyle(WindowStyle.tertiary)
                    Spacer(minLength: 12)
                    Button("Copy as image") { copySummary(summary, facts: facts) }
                        .foregroundStyle(WindowStyle.secondary)
                        .buttonStyle(.plain)
                        .fixedSize()
                }
                .font(.system(size: smallSize))
                .padding(.top, 18)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if let sentence = summary.sentence {
                        let lead = Text(sentence.emphasis).foregroundStyle(WindowStyle.primary).fontWeight(.medium)
                        Text("\(lead)\(sentence.continuation)")
                    } else if controller.usesOptionTapShortcut {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text("Your year starts here. Tap").fixedSize()
                            ShortcutKeycaps(modifier: controller.shortcutModifier)
                            Text("in any app and start talking.")
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Your year starts here. Tap \(controller.shortcutModifier.title) twice in any app and start talking.")
                    } else if controller.hotkeyDisplay == "Menu Bar" {
                        Text("Choose Start Dictating in the menu bar. Allow Accessibility to paste into apps.")
                    } else {
                        Text("Press \(controller.hotkeyDisplay) to dictate. Allow Accessibility to paste into apps.")
                    }
                    Spacer(minLength: 0)
                    if summary.busiestDay != nil {
                        Button("More ›") { more = true }
                            .accessibilityLabel("More history statistics")
                            .buttonStyle(.plain)
                            .font(.system(size: smallSize))
                            .foregroundStyle(WindowStyle.tertiary)
                            .fixedSize()
                            .opacity(awaitingSearch ? 0 : 1)
                            .disabled(awaitingSearch)
                            .accessibilityHidden(awaitingSearch)
                    }
                }
                .font(.system(size: bodySize))
                .lineSpacing(4)
                .foregroundStyle(WindowStyle.secondary)
                .padding(.top, 13)
            }
        }
    }

    private func searchSentence(_ results: SearchResults) -> Text {
        let query = results.request.query
        guard let first = results.hits.last else { return Text("Nothing mentions “\(query)”.") }
        if results.hits.count == 1 {
            let lead = Text("1 dictation").foregroundStyle(WindowStyle.primary)
            return Text("\(lead) mentions “\(query)”.")
        }
        let count = results.hits.count.formatted(.number.locale(locale))
        let date = first.date.formatted(.dateTime.day().month(.wide).locale(Locale(identifier: "en_GB")))
        let lead = Text("\(count) dictations").foregroundStyle(WindowStyle.primary)
        return Text("\(lead) mention “\(query)”. The first was on \(date).")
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
            Text(value).font(.system(size: figureSize, weight: .medium).monospacedDigit())
            Text(detail).font(.system(size: smallSize)).foregroundStyle(WindowStyle.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func copySummary(_ summary: HistorySummary, facts: [String]) {
        let content = VStack(alignment: .leading, spacing: 16) {
            YearStrip(summary: summary)
            figures(summary)
            if !facts.isEmpty {
                Text(facts.joined(separator: " · ")).font(.system(size: smallSize)).foregroundStyle(WindowStyle.tertiary)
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
            .font(.system(size: smallSize, weight: .medium))
            .foregroundStyle(WindowStyle.tertiary)
            .accessibilityAddTraits(.isHeader)
    }

    private func missingRow(_ day: HistorySummary.Day) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            dayLabel(day.date)
            Text(missingText(day))
                .font(.system(size: bodySize))
                .foregroundStyle(WindowStyle.secondary)
        }
        .padding(.bottom, 14)
    }

    private func missingText(_ day: HistorySummary.Day) -> String {
        let date = day.date.formatted(.dateTime.day().month(.wide).locale(Locale(identifier: "en_GB")))
        if day.words == 0 { return "No words on \(date)." }
        return "\(day.words.formatted(.number.locale(locale))) \(day.words == 1 ? "word" : "words") on \(date). The text is no longer kept."
    }

    private func firstIndex(on date: Date) -> Int {
        controller.historyIndex(before: Calendar.current.date(byAdding: .day, value: 1, to: date)!)
    }
}

struct RecognitionRecoveries: View {
    @Environment(AppController.self) private var controller
    @ScaledMetric(relativeTo: .body) private var bodySize = WindowStyle.bodySize
    @ScaledMetric(relativeTo: .caption) private var smallSize: CGFloat = 12

    var body: some View {
        if !controller.recognitionRecordings.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Recordings to retry")
                    .font(.system(size: smallSize, weight: .medium))
                    .foregroundStyle(WindowStyle.secondary)
                    .accessibilityAddTraits(.isHeader)
                ForEach(controller.recognitionRecordings) { recording in
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 18) {
                            details(recording)
                            Spacer(minLength: 0)
                            actions(recording)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            details(recording)
                            actions(recording)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(WindowStyle.raised, in: WindowStyle.row)
                    .accessibilityElement(children: .contain)
                }
                if let message = controller.recognitionRecoveryMessage {
                    Text(message)
                        .font(.system(size: smallSize))
                        .foregroundStyle(WindowStyle.secondary)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            .padding(.bottom, 18)
        }
    }

    private func details(_ recording: RecognitionRecording) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(controller.retryingRecording == recording.id ? "Transcribing…" : "Couldn’t transcribe")
                .font(.system(size: bodySize, weight: .medium))
            Text(recording.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                .font(.system(size: smallSize))
                .foregroundStyle(WindowStyle.secondary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func actions(_ recording: RecognitionRecording) -> some View {
        HStack(spacing: 13) {
            if controller.retryingRecording == recording.id {
                Button("Cancel", action: controller.cancelRecognitionRetry)
            } else {
                Button("Retry") { controller.retryRecognition(recording) }
                    .disabled(!controller.canRetryRecognition)
                    .accessibilityLabel("Retry transcription")
            }
            Button("Play") { controller.playRecognitionRecording(recording) }
                .accessibilityLabel("Play recording")
            Button("Delete") { controller.deleteRecognitionRecording(recording) }
                .accessibilityLabel("Delete recording")
        }
        .font(.system(size: smallSize, weight: .medium))
        .buttonStyle(.borderless)
        .fixedSize(horizontal: true, vertical: false)
    }
}
