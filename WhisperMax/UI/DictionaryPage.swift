import SwiftUI

struct DictionaryPage: View {
    @Environment(AppController.self) private var controller
    let now: Date
    var openEntry: UUID?

    @State private var newWord = ""
    @State private var selected: UUID?
    @FocusState private var addFocused: Bool

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                addField
                if controller.wordDictionary.isEmpty {
                    empty
                } else {
                    summary
                        .padding(.vertical, 14)
                    ForEach(controller.wordDictionary) { entry in
                        if selected == entry.id {
                            DictionaryEditor(entry: entry) { selected = nil }
                                .padding(.horizontal, -12)
                        } else {
                            Button {
                                selected = entry.id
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
            .padding(.top, 14)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity)
        }
        .onAppear { selected = openEntry }
    }

    private var addField: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    if controller.canAddWordDictionaryEntry(newWord) { add() }
                    else { addFocused = true }
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 14)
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
                    .font(.system(size: 15))
                    .onSubmit(add)
                    .focused($addFocused)
            }
            .padding(.top, 4)
            .padding(.bottom, 13)
            Rectangle().fill(WindowStyle.hairline).frame(height: 1)
        }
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
        return Text("\(lead)\(detail)").font(WindowStyle.body).lineSpacing(4)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Names and words it should know.")
                .font(.system(size: 19, weight: .semibold))
                .tracking(-0.28)
                .accessibilityAddTraits(.isHeader)
            Text("Add them here, or double-click a wrong word in History and type what you meant. Either way it is spelled your way from then on.")
                .font(WindowStyle.body)
                .lineSpacing(4)
                .foregroundStyle(WindowStyle.secondary)
        }
        .frame(maxWidth: 390, alignment: .leading)
        .padding(.top, 34)
    }

    private func row(_ entry: WordDictionaryEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(entry.text).font(WindowStyle.body.weight(.medium))
                Spacer()
                if let learned = entry.learnedAt {
                    let date = learned.formatted(.dateTime.day().month(.abbreviated).locale(Locale(identifier: "en_GB")))
                    Text(Calendar.current.isDate(learned, inSameDayAs: now) ? "learned today" : "learned \(date)")
                        .font(WindowStyle.small)
                        .foregroundStyle(WindowStyle.tertiary)
                }
            }
            if let forms = entry.heardAs, !forms.isEmpty {
                let replaces = Text("replaces").foregroundStyle(WindowStyle.tertiary)
                Text("\(replaces) \(forms.joined(separator: ", "))")
                    .font(WindowStyle.small)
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
    let close: () -> Void

    @State private var word = ""
    @State private var form = ""
    @State private var adding = false
    @FocusState private var formFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 12) {
                TextField("Word", text: $word)
                    .textFieldStyle(.plain)
                    .font(WindowStyle.body.weight(.medium))
                    .onSubmit {
                        if saveWord() { close() }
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
                if adding {
                    TextField("Another way it gets written", text: $form)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 183)
                        .focused($formFocused)
                        .onSubmit(addForm)
                        .onExitCommand { adding = false }
                } else {
                    Button {
                        adding = true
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
        .onAppear { word = entry.text }
        .onDisappear { _ = saveWord() }
        .onExitCommand {
            word = entry.text
            close()
        }
    }

    private func saveWord() -> Bool {
        word == entry.text || controller.updateDictionaryEntry(entry.id, word: word)
    }

    private func addForm() {
        let value = form.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let forms = entry.heardAs ?? []
        if !value.isEmpty, !forms.contains(where: { $0.localizedCaseInsensitiveCompare(value) == .orderedSame }) {
            controller.updateDictionaryEntry(entry.id, forms: forms + [value])
        }
        form = ""
        adding = false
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
