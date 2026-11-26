import SwiftUI

struct DictionaryPage: View {
    struct Draft {
        let id: UUID
        var word: String
        var form = ""
        var adding = false
    }

    @Environment(AppController.self) private var controller
    let now: Date
    var openEntry: UUID?
    var query = ""
    @Binding var draft: Draft?

    @State private var position = ScrollPosition()
    @State private var unfilteredOffset: CGFloat = 0

    @ScaledMetric(relativeTo: .body) private var bodySize = WindowStyle.bodySize
    @ScaledMetric(relativeTo: .caption) private var smallSize: CGFloat = 12
    @State private var newWord = ""
    @FocusState private var addFocused: Bool

    var body: some View {
        let words = query.isEmpty ? controller.wordDictionary : controller.wordDictionary.filter {
            $0.text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                addField
                if controller.wordDictionary.isEmpty && query.isEmpty {
                    empty
                } else {
                    if query.isEmpty {
                        summary.padding(.vertical, 14)
                    } else {
                        Text(words.isEmpty ? "Nothing matches “\(query)”." : "\(words.count.formatted()) \(words.count == 1 ? "word matches" : "words match") “\(query)”.")
                            .foregroundStyle(WindowStyle.secondary)
                            .font(.system(size: bodySize))
                            .padding(.vertical, 14)
                    }
                    ForEach(words) { entry in
                        if let current = draft, current.id == entry.id {
                            let editing = Binding(
                                get: { draft?.id == entry.id ? draft ?? current : current },
                                set: { if draft?.id == entry.id { draft = $0 } }
                            )
                            DictionaryEditor(entry: entry, draft: editing) { draft = nil }
                                .padding(.horizontal, -12)
                        } else {
                            Button {
                                if let draft, let previous = controller.wordDictionary.first(where: { $0.id == draft.id }),
                                   draft.word != previous.text,
                                   !controller.updateDictionaryEntry(draft.id, word: draft.word) {
                                    return
                                }
                                draft = Draft(id: entry.id, word: entry.text)
                            } label: {
                                row(entry)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(maxWidth: WindowStyle.width, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity)
            .background(PageScrollVisibility())
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }) { _, offset in
            if query.isEmpty { unfilteredOffset = max(0, offset) }
        }
        .onChange(of: query) { oldQuery, newQuery in
            if !newQuery.isEmpty { position.scrollTo(edge: .top) }
            else if !oldQuery.isEmpty { position.scrollTo(y: unfilteredOffset) }
        }
        .contentMargins(.top, 14, for: .scrollContent)
        .windowScrollFade()
        .onAppear {
            if draft == nil, let openEntry, let entry = controller.wordDictionary.first(where: { $0.id == openEntry }) {
                draft = Draft(id: entry.id, word: entry.text)
            }
        }
    }

    private var addField: some View {
        HStack(spacing: 10) {
            Button {
                if controller.canAddWordDictionaryEntry(newWord) { add() }
                else { addFocused = true }
            } label: {
                Image(systemName: "plus").frame(width: 14)
            }
            .buttonStyle(.plain)
            .foregroundStyle(WindowStyle.tertiary)
            .accessibilityLabel("Add a word or a name")
            TextField("Add a word or a name", text: $newWord, prompt: Text(""))
                .textFieldStyle(.plain)
                .overlay(alignment: .leading) {
                    if newWord.isEmpty {
                        Text("Add a word or a name")
                            .foregroundStyle(WindowStyle.placeholder)
                            .accessibilityHidden(true)
                            .allowsHitTesting(false)
                    }
                }
                .font(.system(size: bodySize + 1))
                .onSubmit(add)
                .focused($addFocused)
        }
        .padding(.vertical, 8)
        .background(addFocused ? WindowStyle.raised : .clear, in: WindowStyle.row)
    }

    private func add() {
        guard controller.canAddWordDictionaryEntry(newWord) else { return }
        controller.addWordDictionaryEntry(newWord)
        newWord = ""
    }

    private var summary: some View {
        let count = controller.wordDictionary.count
        let learned = controller.wordDictionary.lazy.filter { $0.learnedAt != nil }.count
        let formatter = NumberFormatter()
        formatter.numberStyle = .spellOut
        let amount = formatter.string(from: learned as NSNumber)?.capitalized ?? learned.formatted()
        let lead = Text("\(count.formatted()) \(count == 1 ? "word" : "words").").fontWeight(.medium)
        let detail = Text(learned == 0 ? "" : " \(amount) learned from your corrections.")
            .foregroundStyle(WindowStyle.secondary)
        return Text("\(lead)\(detail)").font(.system(size: bodySize)).lineSpacing(4)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Names and words it should know.")
                .font(.system(size: 19, weight: .semibold))
                .tracking(-0.28)
                .accessibilityAddTraits(.isHeader)
            Text("Add them here, or double-click a wrong word in History and type what you meant. Either way it is spelled your way from then on.")
                .font(.system(size: bodySize))
                .lineSpacing(4)
                .foregroundStyle(WindowStyle.secondary)
        }
        .frame(maxWidth: 390, alignment: .leading)
        .padding(.top, 34)
    }

    private func row(_ entry: WordDictionaryEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(entry.text).font(.system(size: bodySize, weight: .medium))
                Spacer()
                if let learned = entry.learnedAt {
                    let date = learned.formatted(.dateTime.day().month(.abbreviated).locale(Locale(identifier: "en_GB")))
                    Text(Calendar.current.isDate(learned, inSameDayAs: now) ? "learned today" : "learned \(date)")
                        .font(.system(size: smallSize))
                        .foregroundStyle(WindowStyle.tertiary)
                }
            }
            if let forms = entry.heardAs, !forms.isEmpty {
                let replaces = Text("replaces").foregroundStyle(WindowStyle.tertiary)
                Text("\(replaces) \(forms.joined(separator: ", "))")
                    .font(.system(size: smallSize))
                    .foregroundStyle(WindowStyle.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
    }
}

private struct DictionaryEditor: View {
    @Environment(AppController.self) private var controller
    let entry: WordDictionaryEntry
    @Binding var draft: DictionaryPage.Draft
    let close: () -> Void

    @FocusState private var formFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 12) {
                TextField("Word", text: $draft.word)
                    .textFieldStyle(.plain)
                    .font(WindowStyle.body.weight(.medium))
                    .onSubmit {
                        if draft.word == entry.text || controller.updateDictionaryEntry(entry.id, word: draft.word) { close() }
                    }
                Button("Remove") {
                    controller.deleteWordDictionaryEntry(entry)
                    close()
                }
                .buttonStyle(.plain)
                .foregroundStyle(WindowStyle.tertiary)
                .font(WindowStyle.small)
                .accessibilityLabel("Remove \(entry.text)")
            }

            FormChips(spacing: 6) {
                Text("replaces").foregroundStyle(WindowStyle.tertiary)
                ForEach(entry.heardAs ?? [], id: \.self) { variant in
                    Button {
                        controller.updateDictionaryEntry(entry.id, forms: (entry.heardAs ?? []).filter { $0 != variant })
                    } label: {
                        HStack(spacing: 5) {
                            Text(variant)
                            Image(systemName: "xmark").font(.system(size: 8)).foregroundStyle(WindowStyle.tertiary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(WindowStyle.levels[1].opacity(0.6), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop replacing \(variant)")
                }
                if draft.adding {
                    TextField("Another way it gets written", text: $draft.form)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 183)
                        .focused($formFocused)
                        .onSubmit(addForm)
                        .onExitCommand { draft.adding = false }
                } else {
                    Button {
                        draft.adding = true
                        formFocused = true
                    } label: {
                        Text("+ another way it gets written")
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .foregroundStyle(WindowStyle.tertiary)
                            .background { Capsule().strokeBorder(WindowStyle.future, lineWidth: 0.5) }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add another way it gets written")
                }
            }
            .font(WindowStyle.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(WindowStyle.raised, in: WindowStyle.row)
        .onExitCommand(perform: close)
    }

    private func addForm() {
        let value = draft.form.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let forms = entry.heardAs ?? []
        if !value.isEmpty, !forms.contains(where: { $0.localizedCaseInsensitiveCompare(value) == .orderedSame }) {
            controller.updateDictionaryEntry(entry.id, forms: forms + [value])
        }
        draft.form = ""
        draft.adding = false
    }
}

private struct FormChips: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(width: bounds.width, subviews: subviews).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0
        var rowStart = 0
        func centerRow() {
            for index in rowStart..<frames.count { frames[index].origin.y += (rowHeight - frames[index].height) / 2 }
        }
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = subview.sizeThatFits(ProposedViewSize(width: min(width, ideal.width), height: ideal.height))
            if x > 0, x + size.width > width {
                centerRow()
                rowStart = frames.count
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            totalWidth = max(totalWidth, x + size.width)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        centerRow()
        return (CGSize(width: totalWidth, height: y + rowHeight), frames)
    }
}
