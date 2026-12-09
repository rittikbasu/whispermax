import Foundation

/// The encoder for the pinned Nano tokenizer. The shipped vocabulary supplies the IDs;
/// tokenizer.json supplies the ordered BPE merges and SentencePiece normalization map.
public struct NameBoostTokenizer {
    private struct Assets: Decodable {
        struct Model: Decodable {
            let type: String
            let merges: [[String]]
        }
        struct Normalizer: Decodable {
            struct Rule: Decodable { let precompiled_charsmap: Data? }
            let normalizers: [Rule]
        }
        struct AddedToken: Decodable { let id: Int; let content: String }
        let model: Model
        let normalizer: Normalizer
        let added_tokens: [AddedToken]
    }

    private struct Pair: Hashable { let left: Int; let right: Int }
    private struct Merge { let rank: Int; let id: Int }
    private enum Failure: Error { case invalidTokenizer }

    private let ids: [Data: Int]
    private let merges: [Pair: Merge]
    private let byteIDs: [Int]
    private let normalization: NormalizationMap
    private let added: [Data: Int]
    private let addedPattern: NSRegularExpression

    public init(vocabFolder: URL, tokenizerFile: URL) throws {
        let vocab = try NanoVocabulary(folder: vocabFolder)
        let asset = try JSONDecoder().decode(Assets.self, from: Data(contentsOf: tokenizerFile))
        guard asset.model.type == "BPE", let map = asset.normalizer.normalizers.first?.precompiled_charsmap else {
            throw Failure.invalidTokenizer
        }
        normalization = try NormalizationMap(map)
        var ids: [Data: Int] = [:]
        for (id, piece) in vocab.pieces.enumerated() { ids[Data(piece.utf8)] = id }
        self.ids = ids
        byteIDs = try (0..<256).map { byte in
            guard let id = ids[Data(String(format: "<0x%02X>", byte).utf8)] else { throw Failure.invalidTokenizer }
            return id
        }
        var merges: [Pair: Merge] = [:]
        for (rank, pieces) in asset.model.merges.enumerated() {
            guard pieces.count == 2, let left = ids[Data(pieces[0].utf8)], let right = ids[Data(pieces[1].utf8)],
                  let id = ids[Data((pieces[0] + pieces[1]).utf8)] else { throw Failure.invalidTokenizer }
            merges[Pair(left: left, right: right)] = Merge(rank: rank, id: id)
        }
        self.merges = merges
        var added: [Data: Int] = [:]
        for token in asset.added_tokens {
            let key = Data(token.content.utf8)
            guard ids[key] == token.id else { throw Failure.invalidTokenizer }
            added[key] = token.id
        }
        self.added = added
        addedPattern = try NSRegularExpression(pattern: asset.added_tokens.map {
            NSRegularExpression.escapedPattern(for: $0.content)
        }.joined(separator: "|"))
    }

    /// Preferred spellings in dictionary order; aliases used for post-processing are not names to emit.
    public func spellings(for terms: [String]) -> [[Int]] {
        terms.flatMap { term in
            let lower = term.lowercased()
            let other = lower == term ? term.prefix(1).uppercased() + term.dropFirst() : lower
            return Set([encode(term), encode(other)].filter { !$0.isEmpty })
                .sorted { $0.lexicographicallyPrecedes($1) }
        }
    }

    func encode(_ text: String) -> [Int] {
        // Added tokens are recognized verbatim, before normalization, with no BOS or EOS inserted.
        let matches = addedPattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        if matches.isEmpty { return encodeSection(text) }
        var tokens: [Int] = []
        var start = text.startIndex
        for match in matches {
            guard let range = Range(match.range, in: text), let id = added[Data(text[range].utf8)] else { continue }
            if start < range.lowerBound { tokens += encodeSection(String(text[start..<range.lowerBound])) }
            tokens.append(id)
            start = range.upperBound
        }
        if start < text.endIndex { tokens += encodeSection(String(text[start...])) }
        return tokens
    }

    private func encodeSection(_ text: String) -> [Int] {
        var normalized = "▁"
        for grapheme in text {
            if grapheme.utf8.count < 6, let replacement = normalization.replacement(for: grapheme.utf8) {
                normalized += replacement
            } else {
                for scalar in grapheme.unicodeScalars {
                    if let replacement = normalization.replacement(for: scalar.utf8) { normalized += replacement }
                    else { normalized.unicodeScalars.append(scalar) }
                }
            }
        }
        var symbols: [(id: Int, fallback: [Int])] = []
        for scalar in normalized.unicodeScalars {
            let bytes = (scalar == " " ? "▁" : String(scalar)).utf8
            if let id = ids[Data(bytes)] { symbols.append((id, [])) }
            else { symbols.append((-1, bytes.map { byteIDs[Int($0)] })) }
        }
        // Dictionary terms are short. Select the lowest rank, breaking ties at the leftmost pair.
        while symbols.count > 1 {
            var best: (index: Int, merge: Merge)?
            for i in 0..<(symbols.count - 1) {
                if let merge = merges[Pair(left: symbols[i].id, right: symbols[i + 1].id)],
                   best.map({ merge.rank < $0.merge.rank }) ?? true { best = (i, merge) }
            }
            guard let best else { break }
            symbols[best.index] = (best.merge.id, [])
            symbols.remove(at: best.index + 1)
        }
        return symbols.flatMap { $0.id < 0 ? $0.fallback : [$0.id] }
    }

    /// SentencePiece stores normalization as a double-array trie over UTF-8, followed by C strings.
    private struct NormalizationMap {
        let nodes: [UInt32]
        let strings: ArraySlice<UInt8>

        init(_ data: Data) throws {
            let bytes = Array(data)
            func word(_ i: Int) -> UInt32 {
                (0..<4).reduce(0) { $0 | (UInt32(bytes[i + $1]) << (8 * $1)) }
            }
            guard bytes.count >= 8 else { throw Failure.invalidTokenizer }
            let size = Int(word(0))
            guard size > 0, size.isMultiple(of: 4), size <= bytes.count - 4 else { throw Failure.invalidTokenizer }
            nodes = stride(from: 4, to: 4 + size, by: 4).map(word)
            strings = bytes[(size + 4)...]
        }

        func replacement(for bytes: some Sequence<UInt8>) -> String? {
            func nextOffset(_ value: UInt32) -> Int {
                Int(value >> 10) << (value & 0x200 == 0 ? 0 : 8)
            }
            var offset = nextOffset(nodes[0])
            for byte in bytes {
                let index = offset ^ Int(byte)
                guard byte != 0, nodes.indices.contains(index), nodes[index] & 0x8000_00ff == UInt32(byte) else { break }
                let node = nodes[index]
                offset = index ^ nextOffset(node)
                if node & 0x100 != 0, nodes.indices.contains(offset) {
                    let start = strings.startIndex + Int(nodes[offset] & 0x7fff_ffff)
                    guard strings.indices.contains(start) else { break }
                    return String(decoding: strings[start...].prefix { $0 != 0 }, as: UTF8.self)
                }
            }
            return nil
        }
    }
}

public extension Engine {
    /// Apply this request's spellings and decode with the production options.
    func transcribeDictation(_ samples: [Float], nameBoost: [[Int]]) throws -> String {
        try setNameBoost(nameBoost, bonus: 6, startGap: 4, contGap: 5)
        let audio = samples.count < 16_000 ? samples + Array(repeating: 0, count: 16_000 - samples.count) : samples
        return try transcribe(audio, mode: .clean).text
    }
}
