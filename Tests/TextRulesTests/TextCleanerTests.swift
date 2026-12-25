import Testing

@testable import TextRules

struct TextCleanerTests {
    /// What the cleaner does with each, row by row.
    @Test(arguments: [
        ("Um, I think, uh, we should go.", "I think, we should go."),
        ("the the the the layout", "the layout"),
        ("I I want to to to go", "I want to go"),
        ("My my my device", "My device"),
        ("no no no, very very good", "no no no, very very good"),
        ("he had had that that day", "he had had that that day"),
        ("really really really really fast", "really fast"),
        ("five five five", "five five five"),
        ("5 5 5 5", "5 5 5 5"),
        ("The hummus and the umbrella.", "The hummus and the umbrella."),
        ("Um. So that works.", "So that works."),
        ("Yes.", "Yes"),
        ("42.", "42"),
        ("me@example.com.", "me@example.com"),
        ("example.com.", "example.com"),
        ("Yes?", "Yes?"),
        ("um", ""),
    ])
    func planTable(_ row: (String, String)) { expectClean(row) }

    @Test(arguments: [
        "The hummus and the umbrella.", "An error in the summer number.", "Her ermine hummed.", "Uh-oh, mm-hmm.",
        "Uh huh, sure.", "Uh oh, that is bad.", "She said uh huh and left.",
        "He is in the ER now.", "She studies at UM in Miami.", "Use a 5 mm bolt.", "It is ten mm wide.",
    ])
    func wordsThatContainFillersAreUntouched(_ text: String) { expectClean((text, text)) }

    @Test(arguments: ["um", "Umm", "uh", "uhh", "uhm", "er", "erm", "hmm", "hm", "mm"])
    func everyFillerGoes(_ filler: String) { expectClean(("we \(filler) go now", "we go now")) }

    @Test(arguments: [
        "the", "a", "an", "to", "of", "in", "on", "at", "and", "or", "but", "so", "i", "my", "we", "you", "it", "is",
        "that's", "that’s", "this", "for", "with", "if",
    ])
    func everyJoiningWordIsMerged(_ word: String) {
        expectClean(("x \(word) \(word) y", "x \(word) y"))
        expectClean(("x \(word) \(word) \(word) \(word) \(word) y", "x \(word) y"))
    }

    @Test(arguments: [
        // The end of a sentence moves to the word before the filler.
        ("I went home, um. Then I slept.", "I went home. Then I slept."),
        ("You did what, hmm?", "You did what?"),
        ("It works. Um, we can go.", "It works. We can go."),
        ("um we can go", "we can go"),
        ("Um, iPhone sales are up.", "iPhone sales are up."),
        ("He said \"um, hello\" to me.", "He said \"hello\" to me."),
        ("Um, yes.", "Yes"),
        ("um, uh, er", ""),
        // The marker for a part that could not be heard stays exactly as it is.
        ("Um, [missing] and then", "[missing] and then"),
        ("[missing] [missing] um, so", "[missing] [missing] so"),
    ])
    func punctuationAndCapitalsAfterAFiller(_ row: (String, String)) { expectClean(row) }

    @Test(arguments: [
        ("I, I think so", "I think so"),
        ("the uh the layout", "the layout"),
        ("the, uh, the layout", "the layout"),
        ("no, no, no, no, stop", "no, stop"),
        ("Go to the the.", "Go to the."),
        ("if you do it it, it works", "if you do it, it works"),
    ])
    func repeatsAcrossCommasAndFillers(_ row: (String, String)) { expectClean(row) }

    @Test(arguments: [
        "If you want it, it works.", "Come on, on Monday we start.", "What is it? It is late.", "I think so. So do they.",
        "No. No. No. No.", "Let it IT handle this.", "zero zero zero zero one", "twenty twenty twenty twenty",
    ])
    func repeatsWithAMeaningStay(_ text: String) { expectClean((text, text)) }

    @Test(arguments: [
        ("3.5.", "3.5"), ("5,000.", "5,000"), ("https://example.com/a.", "https://example.com/a"),
        ("U.S.", "U.S."), ("p.m.", "p.m."), ("Well...", "Well..."), ("Yes!", "Yes!"), ("Thank you.", "Thank you."),
    ])
    func finalFullStop(_ row: (String, String)) { expectClean(row) }

    @Test(arguments: [("  so   we \n go  ", "so we go"), ("hello , world .", "hello, world."), ("", ""), ("   ", "")])
    func spacing(_ row: (String, String)) {
        expectClean(row)
        #expect(TextCleaner.clean(row.0, enabled: false) == row.1)
    }

    @Test(arguments: [
        ("um  the the", "um the the"), ("Yes.", "Yes."), ("Um, really really really really.", "Um, really really really really."),
    ])
    func withCleanupOffOnlySpacingChanges(_ row: (String, String)) {
        #expect(TextCleaner.clean(row.0, enabled: false) == row.1)
    }

    @Test func leadingSpaceAfterWordsAndPunctuation() {
        for c in "aZé5.,!?;:)]}\"'”’…%" { #expect(TextCleaner.needsLeadingSpace(after: c), "\(c)") }
    }

    @Test func noLeadingSpaceAfterAnythingElse() {
        #expect(!TextCleaner.needsLeadingSpace(after: nil))
        for c in " \n\t\u{00A0}([{“‘/@#$-—_<=*" as String { #expect(!TextCleaner.needsLeadingSpace(after: c), "\(c)") }
    }

    @Test(arguments: [("don't stop, now", 3), ("", 0), ("  ", 0), ("one - two", 2), ("well-known 5 %", 2), ("a\nb", 2)])
    func wordCount(_ row: (String, Int)) { #expect(TextCleaner.wordCount(row.0) == row.1) }
}

private func expectClean(_ row: (String, String), at place: SourceLocation = #_sourceLocation) {
    let once = TextCleaner.clean(row.0, enabled: true)
    #expect(once == row.1, sourceLocation: place)
}
