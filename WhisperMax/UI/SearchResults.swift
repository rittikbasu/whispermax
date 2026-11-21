import Darwin
import SwiftUI

struct SearchResults: View {
    @Environment(AppController.self) private var controller
    @Binding var resultCount: Int?
    let query: String
    var initial: [Int] = []
    @State private var completed: Response?

    private struct Response {
        let query: String
        let entries: [TranscriptEntry]
        let matches: [Int]
    }

    private struct Request: Equatable {
        let query: String
        let revision: Int
    }

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = completed?.matches ?? initial
        let entries = completed?.entries ?? controller.history
        let displayedQuery = completed?.query ?? term
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if matches.isEmpty, !term.isEmpty, resultCount == 0 {
                    Text("No results")
                        .font(.system(size: 19, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, 34)
                }
                ForEach(matches.indices, id: \.self) { index in
                    let entry = entries[matches[index]]
                    let startsDay = index == 0 || !Calendar.current.isDate(
                        entry.createdAt, inSameDayAs: entries[matches[index - 1]].createdAt
                    )
                    VStack(alignment: .leading, spacing: 6) {
                        if startsDay {
                            Text(entry.createdAt.formatted(
                                .dateTime.weekday(.wide).day().month(.wide).year().locale(Locale(identifier: "en_GB"))
                            ))
                            .font(WindowStyle.small.weight(.medium))
                            .foregroundStyle(WindowStyle.tertiary)
                            .accessibilityAddTraits(.isHeader)
                        }
                        searchRow(entry, query: displayedQuery)
                    }
                    .padding(.top, startsDay && index != 0 ? 14 : 0)
                }
            }
            .frame(maxWidth: WindowStyle.width, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 10)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .id(displayedQuery)
        .task(id: Request(query: term, revision: controller.historyRevision)) {
            guard !term.isEmpty else {
                completed = Response(query: "", entries: [], matches: [])
                resultCount = nil
                return
            }
            let entries = controller.history
            let task = Task.detached(priority: .userInitiated) { Self.find(term, in: entries) }
            let matches = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            guard !Task.isCancelled else { return }
            completed = Response(query: term, entries: entries, matches: matches)
            resultCount = matches.count
        }
    }

    nonisolated static func find(_ query: String, in entries: [TranscriptEntry]) -> [Int] {
        var needle = folded(query)
        return needle.withUTF8 { needleBytes in
            var matches: [Int] = []
            for index in entries.indices {
                if index.isMultiple(of: 256), Task.isCancelled { return [] }
                var text = folded(entries[index].text)
                if text.withUTF8({ bytes in
                    memmem(bytes.baseAddress, bytes.count, needleBytes.baseAddress, needleBytes.count) != nil
                }) {
                    matches.append(index)
                }
            }
            return matches
        }
    }

    nonisolated private static func folded(_ text: String) -> String {
        if text.utf8.count == text.utf16.count { return text.lowercased() }
        return text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .precomposedStringWithCanonicalMapping
    }

    private func searchRow(_ entry: TranscriptEntry, query: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(entry.createdAt.formatted(Date.VerbatimFormatStyle(
                format: "\(hour: .defaultDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
                locale: .current, timeZone: .current, calendar: .current
            )))
                .font(WindowStyle.time)
                .foregroundStyle(WindowStyle.tertiary)
                .frame(width: 62, alignment: .leading)
            Text(highlighted(entry.text, query: query))
                .font(WindowStyle.body)
                .foregroundStyle(WindowStyle.secondary)
                .lineSpacing(4)
                .textSelection(.enabled)
        }
        .padding(.vertical, 9)
        .contextMenu {
            Button("Copy") { controller.copy(entry) }
            Button("Paste again") { controller.reinsert(entry) }
            if let url = controller.recordingURL(for: entry) {
                Button("Play Recording") { controller.playRecording(url) }
            }
            Button("Delete") { controller.deleteEntry(entry) }
        }
    }

    private func highlighted(_ text: String, query: String) -> AttributedString {
        var result = AttributedString()
        var start = text.startIndex
        while !query.isEmpty, start < text.endIndex,
              let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                     range: start..<text.endIndex) {
            result += AttributedString(text[start..<range.lowerBound])
            var match = AttributedString(text[range])
            match.underlineStyle = .single
            match.foregroundColor = WindowStyle.primary
            match.font = WindowStyle.body.weight(.medium)
            result += match
            start = range.upperBound
        }
        result += AttributedString(text[start...])
        return result
    }
}
