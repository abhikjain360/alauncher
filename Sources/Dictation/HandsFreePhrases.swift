import Foundation

enum HandsFreePhrases {
    /// Strips a wake phrase from the start of `text`, allowing optional leading filler words
    /// (e.g. "Um, hey Jarvis, ..."). Used for strict wake detection on head checks.
    static func afterWakePhrase(
        in text: String, wakePhrases: [String], leadingFillers: [String] = []
    ) -> String? {
        for candidate in leadingCandidates(of: text, fillers: leadingFillers) {
            for phrase in wakePhrases {
                if let rest = TextProcessing.rest(of: candidate, afterPrefix: phrase) { return rest }
            }
        }
        return nil
    }

    /// Strips the wake phrase from a final hands-free transcript after wake was already confirmed.
    /// Falls back to a tight edit-distance match at the start of the transcript so a slight ASR
    /// shift on full-clip re-transcription (e.g. "Hey launcher" → "He launched.") is still
    /// stripped instead of typed into the target app.
    static func strippingWakePhrase(
        from text: String, wakePhrases: [String], leadingFillers: [String] = []
    ) -> String? {
        if let exact = afterWakePhrase(in: text, wakePhrases: wakePhrases, leadingFillers: leadingFillers) {
            return exact
        }
        for candidate in leadingCandidates(of: text, fillers: leadingFillers) {
            let spans = wordSpans(in: candidate)
            guard !spans.isEmpty else { continue }
            for phrase in wakePhrases {
                let wanted = phrase.lowercased().filter(TextProcessing.isWordCharacter)
                guard wanted.count >= 5 else { continue }
                let phraseWords = wordSpans(in: phrase).count
                let maxDistance = max(1, min(2, wanted.count / 5))
                let minSpanCount = max(1, phraseWords - 1)
                let maxSpanCount = min(spans.count, phraseWords + 1)
                guard minSpanCount <= maxSpanCount else { continue }
                for count in minSpanCount...maxSpanCount {
                    let prefixRange = spans[0].lowerBound..<spans[count - 1].upperBound
                    let actual = candidate[prefixRange].lowercased().filter(TextProcessing.isWordCharacter)
                    guard abs(actual.count - wanted.count) <= maxDistance else { continue }
                    if editDistance(actual, wanted) <= maxDistance {
                        let tail = candidate[prefixRange.upperBound...].drop { $0.isPunctuationOrWhitespace }
                        return String(tail).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
        }
        return nil
    }

    static func isOnly(_ text: String, phrases: [String]) -> Bool {
        let textWords = text.lowercased().filter(TextProcessing.isWordCharacter)
        guard !textWords.isEmpty else { return false }
        return phrases.contains { phrase in
            let phraseWords = phrase.lowercased().filter(TextProcessing.isWordCharacter)
            return !phraseWords.isEmpty && phraseWords == textWords
        }
    }

    static func strippingSendPhrase(from text: String, sendPhrases: [String]) -> (text: String, sendIt: Bool) {
        for phrase in sendPhrases {
            let wanted = Array(phrase.lowercased().filter(TextProcessing.isWordCharacter))
            guard !wanted.isEmpty else { continue }
            var cursor = text.endIndex
            while cursor > text.startIndex, text[text.index(before: cursor)].isPunctuationOrWhitespace {
                cursor = text.index(before: cursor)
            }
            var wantedIndex = wanted.count - 1
            var matched = false
            while cursor > text.startIndex {
                let index = text.index(before: cursor)
                let character = text[index]
                if TextProcessing.isWordCharacter(character) {
                    guard character.lowercased() == String(wanted[wantedIndex]) else { break }
                    cursor = index
                    if wantedIndex == 0 {
                        matched = true
                        break
                    }
                    wantedIndex -= 1
                } else {
                    cursor = index
                }
            }
            guard matched else { continue }
            let before = cursor == text.startIndex ? cursor : text.index(before: cursor)
            if cursor != text.startIndex, TextProcessing.isWordCharacter(text[before]) { continue }
            return (String(text[..<cursor]).trimmingCharacters(in: .whitespacesAndNewlines), true)
        }
        return (text, false)
    }

    private static func leadingCandidates(of text: String, fillers: [String]) -> [String] {
        var result = [text]
        guard !fillers.isEmpty else { return result }
        var current = text
        var stripped = false
        for _ in 0..<3 {
            var matched = false
            for filler in fillers {
                if let rest = TextProcessing.rest(of: current, afterPrefix: filler) {
                    current = rest
                    matched = true
                    stripped = true
                    break
                }
            }
            if !matched { break }
        }
        if stripped { result.append(current) }
        return result
    }

    private static func wordSpans(in text: String) -> [Range<String.Index>] {
        var spans: [Range<String.Index>] = []
        var index = text.startIndex
        while index < text.endIndex {
            while index < text.endIndex, !TextProcessing.isWordCharacter(text[index]) {
                index = text.index(after: index)
            }
            guard index < text.endIndex else { break }
            let start = index
            while index < text.endIndex, TextProcessing.isWordCharacter(text[index]) {
                index = text.index(after: index)
            }
            spans.append(start..<index)
        }
        return spans
    }

    private static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = Array(repeating: 0, count: b.count + 1)
        for (i, ca) in a.enumerated() {
            current[0] = i + 1
            for (j, cb) in b.enumerated() {
                let cost = ca == cb ? 0 : 1
                current[j + 1] = min(previous[j + 1] + 1, current[j] + 1, previous[j] + cost)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}

private extension Character {
    var isPunctuationOrWhitespace: Bool { isPunctuation || isWhitespace }
}
