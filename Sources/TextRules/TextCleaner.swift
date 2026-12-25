import Foundation

/// Fixed rules that tidy dictated text. When a rule could change the meaning, the words stay as they are.
public enum TextCleaner {
    static let fillers: Set = ["um", "umm", "uh", "uhh", "uhm", "er", "erm", "hmm", "hm", "mm"]
    /// Merged as soon as they repeat. "that" is left out on purpose: "that that day" can be right.
    static let joiningWords: Set = [
        "the", "a", "an", "to", "of", "in", "on", "at", "and", "or", "but", "so", "i", "my", "we", "you", "it", "is",
        "that's", "this", "for", "with", "if",
    ]
    /// Merged across a comma too ("I, I think"). The others can be right there: "if you want it, it works".
    static let mergedAcrossComma: Set = ["the", "a", "an", "and", "or", "but", "i", "my", "we", "that's", "if"]
    /// Said in a row when reading out a number, so never merged.
    static let spokenNumbers: Set = [
        "oh", "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty",
        "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "billion",
    ]

    public static func clean(_ text: String, enabled: Bool) -> String {
        var words = split(text)
        if enabled {
            words = withoutFillers(words)
            words = withoutRepeats(words)
            if words.count == 1 { words[0].dropFinalFullStop() }
        }
        return words.map(\.text).joined(separator: " ")
    }

    public static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count { $0.contains { $0.isLetter || $0.isNumber } }
    }

    public static func needsLeadingSpace(after c: Character?) -> Bool {
        guard let c else { return false }
        return c.isLetter || c.isNumber || ".,!?;:)]}\"'”’…%".contains(c)
    }

    // MARK: Words

    /// One word with the punctuation around it: `"Hello,` is `"` + `Hello` + `,`.
    private struct Word {
        var before: Substring
        var core: Substring
        var after: Substring

        init(_ token: Substring) {
            let start = token.firstIndex { !"\"'“‘([{".contains($0) } ?? token.endIndex
            before = token[..<start]
            let rest = token[start...]
            let end = rest.lastIndex { !".,!?;:…\"'”’)]}".contains($0) }.map(rest.index(after:)) ?? rest.startIndex
            core = rest[..<end]
            after = rest[end...]
        }

        var text: String { "\(before)\(core)\(after)" }
        var plain: String { core.lowercased().replacingOccurrences(of: "’", with: "'") }
        /// ER, IT, US: a name, not the small word it looks like.
        var isAcronym: Bool { core.count > 1 && core == core.uppercased() && core != core.lowercased() }
        var isNumber: Bool { core.contains(where: \.isNumber) || spokenNumbers.contains(plain) }
        var endsSentence: Bool { after.contains { ".!?…".contains($0) } }

        mutating func dropFinalFullStop() {
            let parts = core.split(separator: ".")
            let isAbbreviation = parts.count > 1 && parts.allSatisfy { $0.count == 1 && $0.first!.isLetter }  // p.m.
            if after == ".", !core.isEmpty, !isAbbreviation { after = "" }
        }
    }

    private static func split(_ text: String) -> [Word] {
        var words: [Word] = []
        for token in text.split(whereSeparator: \.isWhitespace) {
            // A loose comma or full stop belongs to the word before it.
            if let last = words.indices.last, token.allSatisfy({ ".,!?;:…".contains($0) }) {
                words[last].after += token
            } else {
                words.append(Word(token))
            }
        }
        return words
    }

    // MARK: Rules

    private static func withoutFillers(_ words: [Word]) -> [Word] {
        var kept: [Word] = []
        var opening: Substring = ""  // a quote that started at a removed filler
        var capitalize = false
        for (index, var word) in words.enumerated() {
            // "Uh huh" and "uh oh" mean something. "Uh, huh" with a comma is a filler.
            let next = index + 1 < words.count ? words[index + 1].plain : ""
            let isAnswer = word.plain == "uh" && word.after.isEmpty && ["huh", "oh"].contains(next)
            let isMillimetres = word.plain == "mm" && kept.last?.isNumber == true
            guard fillers.contains(word.plain), !word.isAcronym, !isAnswer, !isMillimetres else {
                word.before = opening + word.before
                // Not iPhone, not example.com and not [missing].
                if capitalize, !word.before.contains("["), word.core == word.core.lowercased(), !word.core.contains(where: { ".@/".contains($0) }) {
                    word.core = word.core.prefix(1).uppercased() + word.core.dropFirst()
                }
                (opening, capitalize) = ("", false)
                kept.append(word)
                continue
            }

            if word.core.first!.isUppercase, kept.last?.endsSentence ?? true { capitalize = true }
            let marks = word.after.filter { ".!?…".contains($0) }
            var closing = word.after.filter { "\"'”’)]}".contains($0) }
            if closing.isEmpty {
                opening += word.before
            } else if !word.before.isEmpty || !opening.isEmpty {
                (opening, closing) = ("", "")  // the quote held only fillers
            }
            guard let last = kept.indices.last else { continue }
            if !marks.isEmpty, !kept[last].endsSentence {
                while let mark = kept[last].after.last, ",;:".contains(mark) { kept[last].after.removeLast() }
                kept[last].after += marks
            }
            kept[last].after += closing
        }
        return kept
    }

    private static func withoutRepeats(_ words: [Word]) -> [Word] {
        var kept: [Word] = []
        var start = 0
        while start < words.count {
            let first = words[start]
            var end = start + 1
            while end < words.count, isRepeat(words[end], of: words[end - 1]) { end += 1 }
            let joining = joiningWords.contains(first.plain) && !first.isAcronym
            if joining, end - start < 4, !mergedAcrossComma.contains(first.plain) {
                // Only up to the first comma.
                end = words[start..<end].firstIndex { !$0.after.isEmpty }.map { $0 + 1 } ?? end
            }
            if end - start >= (joining ? 2 : 4) {
                var merged = first
                merged.after = words[end - 1].after
                kept.append(merged)
            } else {
                kept += words[start..<end]
            }
            start = end
        }
        return kept
    }

    private static func isRepeat(_ word: Word, of last: Word) -> Bool {
        word.plain == last.plain && word.isAcronym == last.isAcronym && !word.core.isEmpty && !word.isNumber
            && word.before.isEmpty && (last.after.isEmpty || last.after == ",")
    }
}
