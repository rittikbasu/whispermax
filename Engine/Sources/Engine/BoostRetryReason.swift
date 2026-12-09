import Foundation

public enum BoostRetryReason: String {
    case repeatedRun
    case tooFewWords

    public static func detect(in transcript: String, audioSeconds: Double) -> Self? {
        let words = wordPattern.matches(in: transcript, range: NSRange(transcript.startIndex..., in: transcript))
            .compactMap { Range($0.range, in: transcript).map { transcript[$0].lowercased() } }

        // Require consecutive exact copies. Very short phrases need more copies to distinguish a loop from emphasis.
        for width in 1...12 {
            let copies = width == 1 ? 6 : width == 2 ? 4 : 3
            let runLength = copies * width
            guard words.count >= runLength else { continue }
            for start in 0...(words.count - runLength) {
                let phrase = words[start..<(start + width)]
                if (1..<copies).allSatisfy({ copy in
                    let offset = start + copy * width
                    return phrase.elementsEqual(words[offset..<(offset + width)])
                }) { return .repeatedRun }
            }
        }

        // Under 30 words per minute is suspicious only after enough audio to make the rate meaningful.
        if audioSeconds.isFinite, audioSeconds >= 10, Double(words.count) < audioSeconds / 2 {
            return .tooFewWords
        }
        return nil
    }
}
