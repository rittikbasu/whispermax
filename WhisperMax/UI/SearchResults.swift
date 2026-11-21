import SwiftUI

struct SearchResults: View {
    @Environment(AppController.self) private var controller
    @Binding var resultCount: Int?
    let query: String
    var initial: [Int] = []
    @State private var completed: Response?
    @State private var visibleCount = Library.pageSize * 2

    private struct Response {
        let query: String
        let revision: Int
        let matches: [Int]
    }

    private struct Request: Equatable {
        let query: String
        let revision: Int
    }

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let revision = controller.historyRevision
        let response = completed.flatMap { $0.revision == revision ? $0 : nil }
        let matches = response?.matches ?? initial
        let displayedQuery = response?.query ?? term
        let visible = min(visibleCount, matches.count)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if matches.isEmpty, !term.isEmpty, resultCount == 0 {
                    Text("No results")
                        .font(.system(size: 19, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, 34)
                }
                ForEach(0..<visible, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 6) {
                        if let entry = controller.historyEntry(number: matches[index]) {
                            let startsDay = index == 0 || controller.historyEntry(number: matches[index - 1]).map {
                                !Calendar.current.isDate(entry.createdAt, inSameDayAs: $0.createdAt)
                            } != false
                            if startsDay {
                                Text(entry.createdAt.formatted(
                                    .dateTime.weekday(.wide).day().month(.wide).year().locale(Locale(identifier: "en_GB"))
                                ))
                                .font(WindowStyle.small.weight(.medium))
                                .foregroundStyle(WindowStyle.tertiary)
                                .accessibilityAddTraits(.isHeader)
                                .padding(.top, index == 0 ? 0 : 14)
                            }
                            searchRow(entry, query: displayedQuery)
                        }
                    }
                }
                if visible < matches.count {
                    Color.clear.frame(height: 1).accessibilityHidden(true)
                        .id(visible)
                        .onAppear { visibleCount = max(visibleCount, visible + Library.pageSize) }
                }
            }
            .frame(maxWidth: WindowStyle.width, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 10)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .id(displayedQuery)
        .task(id: Request(query: term, revision: revision)) {
            guard !term.isEmpty else {
                completed = Response(query: "", revision: revision, matches: [])
                resultCount = nil
                return
            }
            let matches = await controller.searchHistory(term)
            guard !Task.isCancelled else { return }
            visibleCount = Library.pageSize * 2
            completed = Response(query: term, revision: revision, matches: matches)
            resultCount = matches.count
        }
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
