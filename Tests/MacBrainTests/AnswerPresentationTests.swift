import Foundation
import Testing
@testable import MacBrain

private let sources = "\n\n### Sources\n"

/// The visible inline text of every block, joined.
private func shown(_ presentation: AnswerPresentation, open: Bool = false) -> String {
    AnswerPlainText.text(of: presentation, names: .empty, includesCollapsedRecords: open)
}

private func markdown(_ presentation: AnswerPresentation) -> [String] {
    presentation.blocks.flatMap { block -> [String] in
        switch block {
        case .paragraph(let text), .heading(_, let text), .quote(let text): [text]
        case .list(let list): list.items.map(\.text)
        default: []
        }
    }
}

struct AnswerPresentationTests {
    @Test("One source: no markers, no numbers, one chip")
    func singleSource() {
        let presentation = AnswerPresentation(
            text: "Your list:\n\n- Paint the shed [S1]\n- Call the plumber [S1]" + sources
                + "- [S1] [appleNotes] Winter list\n\n"
        )
        #expect(presentation.state == .answer)
        #expect(shown(presentation) == "Your list:\n\n- Paint the shed\n- Call the plumber")
        #expect(!markdown(presentation).joined().contains(AnswerSourceReference.scheme))
        #expect(presentation.sources.map(\.title) == ["Winter list"])
        #expect(presentation.sources.first?.sourceName == "Apple Notes")
    }

    @Test("Several sources: one number per run of sentences citing the same ones")
    func numbersPerGroup() {
        let presentation = AnswerPresentation(
            text: "The quote was 480 dollars [S1]. It covers the sink [S1]. The visit is Thursday [S2][S1]." + sources
                + "- [S1] [appleMail] Quote\n- [S2] [appleNotes] Visit\n\n"
        )
        let text = markdown(presentation).joined()
        #expect(text.components(separatedBy: AnswerSourceReference.scheme).count - 1 == 3, "\(text)")
        #expect(text.hasPrefix("The quote was 480 dollars. It covers the sink\u{202F}[1]"), "\(text)")
        #expect(shown(presentation) == "The quote was 480 dollars. It covers the sink. The visit is Thursday.")
    }

    @Test("Parts of one record are one source, with every cited passage")
    func sourcesAreDeduplicated() {
        let chunks = (0..<3).map { _ in UUID() }
        let presentation = AnswerPresentation(
            text: "Both days [S1][S2], and the note [S3]." + sources
                + "- [S1] [messages] Messages with Nila on 4 March 2041\n"
                + "- [S2] [messages] Messages with Nila on 4 March 2041 (part 2)\n- [S3] [appleNotes] Plan\n",
            chunkIDs: chunks
        )
        #expect(presentation.sources.map(\.id) == [1, 2])
        #expect(presentation.sources[0].citationIDs == ["S1", "S2"])
        #expect(presentation.sources[0].chunkIDs == [chunks[0], chunks[1]])
        #expect(presentation.sources[0].displayTitle(names: .empty) == "Nila, 4 March 2041")
        #expect(presentation.sources[1].chunkIDs == [chunks[2]])
    }

    @Test("Chunks that do not line up with the sources are not guessed at")
    func mismatchedChunks() {
        let presentation = AnswerPresentation(
            text: "Yes [S1]." + sources + "- [S1] [appleNotes] Plan", chunkIDs: [UUID(), UUID()]
        )
        #expect(presentation.sources.first?.chunkIDs == [])
    }

    @Test("A source list the model wrote is removed as well")
    func modelWrittenSources() {
        let presentation = AnswerPresentation(
            text: "Two items [S1].\n\nSources\n- [appleNotes] Winter list [S1]" + sources + "- [S1] [appleNotes] Winter list"
        )
        #expect(shown(presentation) == "Two items.")
    }

    @Test("A Sources heading over ordinary content is content")
    func ordinarySourcesHeading() {
        let presentation = AnswerPresentation(text: "Read more:\n\n### Sources\n- A field guide\n- An atlas")
        #expect(shown(presentation).contains("- A field guide\n- An atlas"))
        #expect(presentation.sources.isEmpty)
    }

    @Test("A sentence a marker completes names the source")
    func markerAsAWord() {
        let presentation = AnswerPresentation(
            text: "The plumber is mentioned in [S1]." + sources + "- [S1] [appleNotes] Repairs"
        )
        #expect(shown(presentation) == "The plumber is mentioned in Apple Notes.")
        let both = AnswerPresentation(
            text: "He is named in [S1] and [S2]." + sources + "- [S1] [appleNotes] Repairs\n- [S2] [appleMail] Quote"
        )
        #expect(shown(both) == "He is named in Apple Notes and Mail.")
        let whole = AnswerPresentation(text: "Riya will let him in [S1]." + sources + "- [S1] [messages] Keys")
        #expect(shown(whole) == "Riya will let him in (Messages).", "Not a word of the sentence, which looks unfinished.")
    }

    @Test("Code keeps its brackets")
    func codeIsNotCitation() {
        let presentation = AnswerPresentation(
            text: "Use this [S1]:\n\n```swift\nlet x = a[S1]\n```" + sources + "- [S1] [folder] a.swift"
        )
        #expect(presentation.blocks.last == .code(language: "swift", text: "let x = a[S1]"))
    }

    @Test("What follows the source list, such as a timeout notice, stays visible")
    func textAfterSources() {
        let presentation = AnswerPresentation(
            text: "Yes [S1]." + sources + "- [S1] [appleNotes] Plan\n\nThe model stopped."
        )
        #expect(shown(presentation) == "Yes.\n\nThe model stopped.")
    }

    @Test("No half-written marker or heading shows while text arrives")
    func streaming() {
        let answer = "The visit is **Thursday** [S1]." + sources + "- [S1] [appleNotes] Visit\n"
        for length in 1...answer.count {
            let text = String(answer.prefix(length))
            let visible = shown(AnswerPresentation(text: text, isStreaming: true))
            #expect(!visible.contains("[") && !visible.contains("#") && !visible.contains("**"), "\(text.debugDescription)")
        }
    }
}

/// Where models put citation markers, and the forms they write them in.
struct AnswerCitationFormTests {
    private let two = "\n\n### Sources\n- [S1] [appleNotes] Dec list\n- [S2] [appleMail] Quote\n"
    private let one = "\n\n### Sources\n- [S1] [appleNotes] Dec list\n"
    private let first = AnswerSourceReference.space + AnswerSourceReference.markdown(for: [1])
    private let second = AnswerSourceReference.space + AnswerSourceReference.markdown(for: [2])
    private let both = AnswerSourceReference.space + AnswerSourceReference.markdown(for: [1, 2])

    @Test("A marker before its text keeps the line breaks and stays with that text")
    func leadingMarkers() {
        let paragraphs = AnswerPresentation(text: "First paragraph.\n\n[S1] Paint the shed.\n\n[S2] The quote is 480." + two)
        #expect(paragraphs.blocks == [
            .paragraph("First paragraph."), .paragraph("Paint the shed.\(first)"), .paragraph("The quote is 480.\(second)"),
        ])
        let lines = AnswerPresentation(text: "Here is what I found:\n[S1] A.\n[S2] B." + two)
        #expect(lines.blocks == [.paragraph("Here is what I found:\nA.\(first)\nB.\(second)")])
        let afterList = AnswerPresentation(text: "- a [S1]\n- b [S1]\n\n[S2] The quote is 480." + two)
        #expect(afterList.blocks == [
            .list(AnswerList(start: nil, items: [.init(text: "a"), .init(text: "b\(first)")])),
            .paragraph("The quote is 480.\(second)"),
        ])
        let single = AnswerPresentation(text: "First.\n\n[S1] Second.\n\n[S1] Third." + one)
        #expect(single.blocks == [.paragraph("First."), .paragraph("Second."), .paragraph("Third.")])
    }

    @Test("Leading markers inside a line, a list, a heading or bold text")
    func leadingMarkersElsewhere() {
        func blocks(_ text: String) -> [AnswerBlock] { AnswerPresentation(text: text + two).blocks }
        #expect(blocks("[S1] Paint it. [S2] It costs 480.") == [.paragraph("Paint it.\(first) It costs 480.\(second)")])
        #expect(blocks("[S1] Paint it. It costs 480 [S2].") == [.paragraph("Paint it.\(first) It costs 480\(second).")])
        #expect(blocks("1. [S1] Paint it.\n2. [S2]: Pay 480.") == [
            .list(AnswerList(start: 1, items: [.init(text: "Paint it.\(first)"), .init(text: "Pay 480.\(second)")])),
        ])
        #expect(blocks("### [S1] Shed\n**[S2] Price:** 480") == [
            .heading(level: 3, text: "Shed\(first)"), .paragraph("**Price:** 480\(second)"),
        ])
    }

    @Test("A marker on a line of its own, or wrapped before a full stop, belongs to the text above")
    func trailingMarkersOnTheNextLine() {
        func blocks(_ text: String) -> [AnswerBlock] { AnswerPresentation(text: text + two).blocks }
        #expect(blocks("Paint the shed.\n[S1]\n\nIt costs 480.\n\n[S2]") == [
            .paragraph("Paint the shed.\(first)"), .paragraph("It costs 480.\(second)"),
        ])
        #expect(blocks("Paint the shed\n[S1]. It costs 480 [S2].") == [
            .paragraph("Paint the shed\(first). It costs 480\(second)."),
        ])
    }

    /// What `expected`, written for two sources, is when both markers cite
    /// the note.
    private func withOneSource(_ expected: String) -> String {
        expected.replacingOccurrences(of: "(Apple Notes, Mail)", with: "(Apple Notes)")
            .replacingOccurrences(of: "Mail", with: "Apple Notes")
    }

    private func expectShown(_ text: String, _ expected: String) {
        #expect(shown(AnswerPresentation(text: text + two)) == expected)
        #expect(shown(AnswerPresentation(text: text.replacingOccurrences(of: "[S2]", with: "[S1]") + one)) == withOneSource(expected))
    }

    @Test("A marker inside a sentence is the source's name in brackets, never a word of it and never a gap", arguments: [
        ("The deck [S1] is due Friday.", "The deck (Apple Notes) is due Friday."),
        ("The quote [S1] is 480 dollars and the visit [S2] is on Thursday.",
         "The quote (Apple Notes) is 480 dollars and the visit (Mail) is on Thursday."),
        ("Your December to-dos [S1] include painting the shed.", "Your December to-dos (Apple Notes) include painting the shed."),
        ("Both notes [S1][S2] mention the shed.", "Both notes (Apple Notes, Mail) mention the shed."),
        ("Both notes [S1] and [S2] mention the shed.", "Both notes (Apple Notes) and (Mail) mention the shed."),
        ("The red shed (the old one) [S1] has a leak.", "The red shed (the old one) (Apple Notes) has a leak."),
        ("The \"deck\" [S1] was late.", "The \"deck\" (Apple Notes) was late."),
        ("Riya [S1] says the shed leaks.", "Riya (Apple Notes) says the shed leaks."),
        ("The deck [S1], [S2] is due Friday.", "The deck (Apple Notes), (Mail) is due Friday."),
        ("**The deck** [S1] is due Friday.", "The deck (Apple Notes) is due Friday."),
        ("- The deck [S1] is due\n- The visit [S2] was moved", "- The deck (Apple Notes) is due\n- The visit (Mail) was moved"),
        ("The visit at 5 p.m. [S1] is with Riya.", "The visit at 5 p.m. (Apple Notes) is with Riya."),
        ("It is 480 [S1], and the visit is on Thursday [S2].", "It is 480 (Apple Notes), and the visit is on Thursday."),
        ("The shed[S1] is red.", "The shed (Apple Notes) is red."),
        ("The [team][S1] is late.", "The [team] (Apple Notes) is late."),
        // Between commas, and after one.
        ("The first note, [S1], lists three visits.", "The first note, (Apple Notes), lists three visits."),
        ("The deck, due Friday, [S1] includes the slides.", "The deck, due Friday, (Apple Notes) includes the slides."),
    ])
    func markerInsideASentence(text: String, expected: String) { expectShown(text, expected) }

    @Test("A sentence that needs its marker keeps the source", arguments: [
        ("The deadline in [S1] is Friday.", "The deadline in (Apple Notes) is Friday."),
        ("The note in [S1] says to paint it.", "The note in (Apple Notes) says to paint it."),
        ("The email from [S2] says the quote is 480 dollars.", "The email from (Mail) says the quote is 480 dollars."),
        ("The list in [S1] includes paint.", "The list in (Apple Notes) includes paint."),
        ("Only [S1] mentions the shed.", "Only (Apple Notes) mentions the shed."),
        ("However, [S1] is about paint.", "However, (Apple Notes) is about paint."),
        ("Neither [S1] nor [S2] mentions the shed.", "Neither (Apple Notes) nor (Mail) mentions the shed."),
        ("In [S1], the deadline is Friday.", "In Apple Notes, the deadline is Friday."),
        ("Per [S1], the shed is red.", "Per Apple Notes, the shed is red."),
        ("Two things. In [S1], the deadline is Friday.", "Two things. In (Apple Notes), the deadline is Friday."),
        ("From [S1] and [S2], the deadline is Friday.", "From Apple Notes and Mail, the deadline is Friday."),
        ("The deadline comes from [S1].", "The deadline comes from (Apple Notes)."),
        ("The deadline comes from\n[S1].", "The deadline comes from\n(Apple Notes)."),
        ("You can find it in [S1].", "You can find it in (Apple Notes)."),
        ("This contradicts [S1].", "This contradicts (Apple Notes)."),
        ("The source is [S1].", "The source is (Apple Notes)."),
        ("Here it is: [S1].", "Here it is: (Apple Notes)."),
        ("[S1] suggests painting it.", "(Apple Notes) suggests painting it."),
        ("[S1] will be updated on Friday.", "(Apple Notes) will be updated on Friday."),
        ("[S1] clearly says it leaks.", "(Apple Notes) clearly says it leaks."),
        ("[S1]'s deadline is Friday.", "(Apple Notes)'s deadline is Friday."),
        ("[S1]: is due Friday.", "(Apple Notes): is due Friday."),
        ("Two things\n[S1]: is due Friday.", "Two things\n(Apple Notes): is due Friday."),
        ("[S1], the older one, is right.", "(Apple Notes), the older one, is right."),
        ("**[S1]** says it leaks.", "(Apple Notes) says it leaks."),
        ("According to [S1], [S2] is wrong.", "According to Apple Notes, Mail is wrong."),
    ])
    func sentenceNeedsItsMarker(text: String, expected: String) { expectShown(text, expected) }

    @Test("Several markers a statement ends with are one thing")
    func severalMarkersAtTheEnd() {
        let nothing = AnswerPresentation(text: "There is nothing about this in [S1] or [S2]." + two)
        #expect(shown(nothing) == "There is nothing about this in (Apple Notes) or (Mail).")
        let notes = "\n\n### Sources\n- [S1] [appleNotes] Dec list\n- [S2] [appleNotes] Shed\n"
        #expect(shown(AnswerPresentation(text: "There is nothing about this in [S1] or [S2]." + notes))
            == "There is nothing about this in (Apple Notes).")
        #expect(shown(AnswerPresentation(text: "It is mentioned in [S1] and [S2]." + notes)) == "It is mentioned in Apple Notes.")
        #expect(shown(AnswerPresentation(text: "[S1][S2] say to paint it." + notes)) == "(Apple Notes) say to paint it.")
        // Written apart they may belong to two clauses, so both stay.
        #expect(shown(AnswerPresentation(text: "[S1] and [S2] say to paint it." + notes))
            == "(Apple Notes) and (Apple Notes) say to paint it.")
    }

    @Test("An abbreviation's full stop does not make a word of the source", arguments: [
        ("The invoice from Acme Inc. [S1] is due Friday.", "The invoice from Acme Inc. (Apple Notes) is due Friday."),
        ("The visit with Harbor Ltd. [S2] was moved to Friday.", "The visit with Harbor Ltd. (Mail) was moved to Friday."),
        ("The shed on Main St. [S1] has a leak.", "The shed on Main St. (Apple Notes) has a leak."),
        ("The shed (paint, door, etc.) [S1] is on the list.", "The shed (paint, door, etc.) (Apple Notes) is on the list."),
        ("[S1] Acme Inc. owes 480 [S2].", "Acme Inc. (Apple Notes) owes 480."),
        ("The invoice is from Acme Inc. [S1].", "The invoice is from Acme Inc."),
        ("The invoice from Acme Inc. [S1]: due Friday.", "The invoice from Acme Inc. (Apple Notes): due Friday."),
    ])
    func markerAfterAnAbbreviation(text: String, expected: String) { expectShown(text, expected) }

    @Test("A marker behind a finished statement leaves nothing behind", arguments: [
        ("Paint the shed [S1] and [S2].", "Paint the shed."),
        ("Paint the shed, [S1].", "Paint the shed."),
        ("The deck (due Friday, [S1]) is late.", "The deck (due Friday) is late."),
        ("The deck (due Friday [S1]) is late.", "The deck (due Friday) is late."),
        ("The items [S1]: list the car, do the laundry.", "The items: list the car, do the laundry."),
        ("It is red [S1]; the door is blue [S2].", "It is red; the door is blue."),
        ("Is the shed red [S1]? Yes [S2]!", "Is the shed red? Yes!"),
        ("It is **red [S1]**. It leaks. [S2]", "It is red. It leaks."),
    ])
    func markerBehindAStatement(text: String, expected: String) { expectShown(text, expected) }

    @Test("A marker before a text of its own is left out; before a small letter it is kept", arguments: [
        ("- [S1] Do the laundry\n- [S1] List the car for sale\n- [S1] Name the project",
         "- Do the laundry\n- List the car for sale\n- Name the project"),
        ("- [S1] do the laundry\n- [S2] list the car for sale\n- [S1][S2] name the project",
         "- (Apple Notes) do the laundry\n- (Mail) list the car for sale\n- (Apple Notes, Mail) name the project"),
        ("- [S1] notes from the meeting\n- [S2] lists for the shop",
         "- (Apple Notes) notes from the meeting\n- (Mail) lists for the shop"),
        ("[S1] Notes from the meeting.", "Notes from the meeting."),
        ("[S1] 480 dollars is the price.", "480 dollars is the price."),
        ("[S1] Is the shed painted?", "Is the shed painted?"),
        ("[S1] is the shed painted?", "(Apple Notes) is the shed painted?"),
        ("[S1] States and capitals. [S2] Records of the visit.", "States and capitals. Records of the visit."),
        ("- [S1] and [S2] Paint the shed\n- [S1] Call Riya", "- Paint the shed\n- Call Riya"),
        ("[S1] \u{0936}\u{0947}\u{0921}", "(Apple Notes) \u{0936}\u{0947}\u{0921}"),
    ])
    func markerBeforeItsText(text: String, expected: String) { expectShown(text, expected) }

    @Test("No verb makes a source of a marker behind a noun, or of one before a capital", arguments: [
        "say", "state", "show", "mention", "list", "note", "describe", "give", "contain", "record", "confirm",
        "indicate", "refer", "name", "include",
    ].flatMap { [$0, $0 + "s"] } + ["is", "are", "was", "were", "has", "have", "do", "does"])
    func everyVerb(verb: String) {
        for noun in ["The deck", "Your to-dos", "The shed and the deck", "The list in", "Only", "Yet"] {
            let text = AnswerPresentation(text: "\(noun) [S1] \(verb) paint" + one)
            #expect(shown(text) == "\(noun) (Apple Notes) \(verb) paint")
        }
        for noun in ["- The visit", "**Price**"] {
            #expect(shown(AnswerPresentation(text: "\(noun) [S1] \(verb) paint" + one)).hasSuffix(" (Apple Notes) \(verb) paint"))
        }
        for start in ["", "- ", "1. ", "Two things. "] {
            #expect(!shown(AnswerPresentation(text: "\(start)[S1] \(verb.capitalized) paint" + one)).contains("Apple Notes"))
        }
    }

    @Test("A marker that is a word of its clause names the source", arguments: [
        ("Two notes.\n\n[S1] says to paint it, while [S2] gives the price.",
         "Two notes.\n\n(Apple Notes) says to paint it, while (Mail) gives the price."),
        ("[S1] is about the shed.", "(Apple Notes) is about the shed."),
        ("- [S1] has the price\n- [S2] lists three visits", "- (Apple Notes) has the price\n- (Mail) lists three visits"),
        ("Two notes. [S2] doesn't mention it.", "Two notes. (Mail) doesn't mention it."),
        ("It is red [S1] and [S2] says it is blue.", "It is red (Apple Notes) and (Mail) says it is blue."),
        ("It is red [S1]; [S2] says it is blue.", "It is red (Apple Notes); (Mail) says it is blue."),
        ("It is red. [S1]\n\n[S2] says it is blue.", "It is red.\n\n(Mail) says it is blue."),
        ("As [S1] says, paint it.", "As (Apple Notes) says, paint it."),
        ("While [S1] is about paint, [S2] is about price.", "While (Apple Notes) is about paint, (Mail) is about price."),
        ("Although it is red [S1], [S2] is about blue.", "Although it is red (Apple Notes), (Mail) is about blue."),
        ("What [S1] shows is a list.", "What (Apple Notes) shows is a list."),
        ("For the shed, [S2] gives a price.", "For the shed, (Mail) gives a price."),
        ("[S1] has no price; [S2] has.", "(Apple Notes) has no price; (Mail) has."),
        ("[S1] and [S2] say to paint it.", "(Apple Notes) and (Mail) say to paint it."),
        ("[S1][S2] both mention the shed.", "(Apple Notes, Mail) both mention the shed."),
    ])
    func markerInItsClause(text: String, expected: String) { expectShown(text, expected) }

    @Test("With several sources a name in brackets has its number")
    func namesAreNumbered() {
        #expect(markdown(AnswerPresentation(text: "The list in [S1] and the quote [S2] differ." + two))
            == ["The list in (Apple Notes\(first)) and the quote (Mail\(second)) differ."])
        #expect(shown(AnswerPresentation(text: "The shed is mentioned in [S1][S2]." + two))
            == "The shed is mentioned in Apple Notes and Mail.")
    }

    @Test("Markers with no text of their own are shown as the sources they name")
    func onlyMarkers() {
        expectShown("- [S1]\n- [S2]", "(Apple Notes)\n(Mail)")
        expectShown("They are in these notes:\n- [S1]\n- [S2]\n\nThat is all.", "They are in these notes:\n(Apple Notes)\n(Mail)\n\nThat is all.")
        expectShown("1. [S1]\n2. [S2] is late", "(Apple Notes)\n\n2. (Mail) is late")
    }

    @Test("While text arrives, a source not known yet still has a word in the sentence")
    func sourceNotKnownYet() {
        let presentation = AnswerPresentation(text: "The deadline in [S1] is Fri", isStreaming: true)
        #expect(shown(presentation) == "The deadline in (source) is Fri")
    }

    @Test("A table cell that opens with a marker has no blank in its place")
    func markerInATableCell() {
        let table = AnswerPresentation(text: "| Task | Day |\n|---|---|\n| [S1] Deck | Friday [S2] |\n| Shed | in [S1] |" + two)
        #expect(shown(table) == "Task\tDay\nDeck\tFriday\nShed\tin (Apple Notes)")
    }

    @Test("Every way a source list is written is removed, on screen and in Copy", arguments: [
        "\n\nSources: [S1]", "\n\nSource: [S1].", "\n\n**Sources:** [S1], [S2]", "\n\n**Sources**: [S1, S2]",
        "\n\nSources:\n1. [S1] Dec list\n2. [S2] Quote", "\n\n### Sources\n\n* Dec list ([S1])\n* Quote ([S2])",
        "\n\nSources: Dec list [S1], Quote [S2]", "\n\nSources:\n• [S1] Apple Notes, Dec list\n• [S2] Mail",
        "\n\nReferences:\n[S1]\n[S2]", "\n\nSources: Dec list (Apple Notes)", "\n\n- [S1]\n- [S2]", "\n\n[S1], [S2]",
    ])
    func writtenSourceLists(list: String) {
        let presentation = AnswerPresentation(text: "Paint the shed [S1]. Pay 480 [S2]." + list + two)
        #expect(shown(presentation) == "Paint the shed. Pay 480.")
        #expect(presentation.blocks.count == 1, "\(presentation.blocks)")
        #expect(presentation.sources.map(\.title) == ["Dec list", "Quote"])
    }

    @Test("Content that only looks like a source list stays")
    func contentIsNotASourceList() {
        for text in [
            "The money comes from here.\n\nSources: rent and a salary [S1]",
            "Sources:\n- Rent [S1]\n- Salary [S1]",
            "Read on.\n\nSources:\n- A field guide\n- An atlas",
        ] {
            #expect(shown(AnswerPresentation(text: text + one)).contains("Sources:"), "\(text)")
        }
        let code = AnswerPresentation(text: "Run it [S1]:\n\n```yaml\nSources:\n- [S1]\n```" + one)
        #expect(code.blocks.last == .code(language: "yaml", text: "Sources:\n- [S1]"))
    }

    @Test("No form of a marker is shown raw", arguments: [
        "Paint the shed ([S1]).", "Paint the shed ([S1], [S2]).", "Paint the shed [S1, S2].", "Paint the shed [S1-S2].",
        "Paint the shed [S1]–[S2].", "Paint the shed (S1).", "Paint the shed (S1, S2).", "Paint the shed [S1 and S2].",
        "Paint the shed [Source: S1].", "Paint the shed (source: [S1]).", "Paint the shed (see [S1] and [S2]).",
        "Paint the shed **[S1]**.", "Paint the shed `[S1]`.", "Paint the shed 【S1】.", "Paint the shed [s1].", "Paint the shed [S1; S2][S1].",
    ])
    func markerForms(text: String) {
        #expect(shown(AnswerPresentation(text: text + two)) == "Paint the shed.")
        #expect(shown(AnswerPresentation(text: text + one)) == "Paint the shed.")
    }

    @Test
    func combinedMarkersKeepTheirNumbers() {
        #expect(markdown(AnswerPresentation(text: "A [S1]. B [S1, S2]." + two)) == ["A\(first). B\(both)."])
        #expect(markdown(AnswerPresentation(text: "A [S1-S2]." + two)) == ["A\(both)."])
        #expect(CitationMarkerForms.canonical("A [S1-S3], [S2, S9].", known: ["S1", "S2", "S3"]) == "A [S1][S2][S3], [S2][S9].")
    }

    @Test("Brackets that cite nothing are left alone")
    func otherBrackets() {
        for text in ["Take the A4 (S9) road", "An [x, y] pair", "`f(S1)` and `a[S1]`", "[S1](https://example.com/a) here", "(480 dollars)", "[A1-B2]"] {
            #expect(CitationMarkerForms.canonical(text, known: ["S1", "S2"]) == text)
        }
        #expect(shown(AnswerPresentation(text: "Call `a[S1]` twice [S1]." + one)) == "Call a[S1] twice.")
    }
}

struct AnswerStateTests {
    private let evidence = (1...5).map { index in
        RetrievalEvidence(
            citationID: "S\(index)", chunkID: UUID(), sourceTitle: "Note \(index)", sourceType: "appleNotes",
            sourcePath: "n\(index)", sourceDate: nil, excerpt: "Excerpt \(index).", startOffset: 0, endOffset: 10,
            pageNumber: nil, score: 1
        )
    }

    @Test("Related sources: one sentence, at most three sources, no excerpt")
    func relatedSources() {
        let text = AnswerFallback.relatedSources.text(evidence: evidence, leadingWith: ["S4"])
        #expect(!text.contains("Excerpt"))
        let presentation = AnswerPresentation(text: text)
        #expect(presentation.state == .relatedSources)
        #expect(presentation.blocks == [.paragraph(AnswerFallback.relatedSourcesSentence)])
        #expect(presentation.sources.map(\.title) == ["Note 4", "Note 1", "Note 2"])
    }

    @Test("Not found is recognised from the reply L1 asks for")
    func notFound() {
        let text = AnswerFallback.notFound(scope: [.appleNotes]).text(evidence: Array(evidence.prefix(1)))
        let presentation = AnswerPresentation(text: text)
        #expect(presentation.state == .notFound)
        #expect(presentation.sources.map(\.title) == ["Note 1"])
        #expect(AnswerState(of: StreamingChatResponder.personalQuestionNotFoundMessage) == .notFound)
    }

    @Test("Excerpt dumps stored by earlier versions show as the designed state")
    func storedExcerptDump() {
        let presentation = AnswerPresentation(
            text: "Here is the matching local evidence:\n\n- [S1] Plan: a long passage cut mid wo" + sources
                + "- [S1] [appleNotes] Plan\n"
        )
        #expect(presentation.state == .relatedSources)
        #expect(shown(presentation) == AnswerFallback.relatedSourcesSentence)
        #expect(presentation.sources.map(\.title) == ["Plan"])
    }

    @Test
    func failuresAndAnswers() {
        #expect(AnswerState(of: StreamingChatResponder.providerUnavailableMessage) == .failed)
        #expect(AnswerState(of: ChatStore.failureOpening + ". Try again.") == .failed)
        #expect(AnswerState(of: "Paris.") == .answer)
        let text = AnswerFallback.modelUnavailable.text(evidence: evidence)
        #expect(AnswerPresentation(text: text).state == .failed, "The user learns that the model is not running.")
        #expect(AnswerPresentation(text: text).sources.count == 3)
        #expect(!ResponseCachePolicy.mayStore(text))
    }
}

struct AnswerBlockParserTests {
    @Test
    func numberedStepsKeepTheirNumbersAndNesting() {
        let blocks = AnswerBlockParser.blocks(from: "Do this:\n\n1. Shut down.\n\n2. Wait:\n   - ten seconds\n   - no more\n3) Start.")
        #expect(blocks.count == 2)
        guard case .list(let list) = blocks.last else { Issue.record("\(blocks)"); return }
        #expect(list.start == 1)
        #expect(list.items.map(\.text) == ["Shut down.", "Wait:", "Start."])
        #expect(list.items[1].children == [
            .list(AnswerList(start: nil, items: [.init(text: "ten seconds"), .init(text: "no more")])),
        ])
    }

    @Test
    func aLoneBulletIsASentence() {
        #expect(AnswerBlockParser.blocks(from: "- Paris is the capital.") == [.paragraph("Paris is the capital.")])
    }

    @Test
    func wrappedAndInterruptedLists() {
        let blocks = AnswerBlockParser.blocks(from: "- one\n  more\n- two\n\nAfter.\n\n2. later")
        #expect(blocks == [
            .list(AnswerList(start: nil, items: [.init(text: "one more"), .init(text: "two")])),
            .paragraph("After."),
            .list(AnswerList(start: 2, items: [.init(text: "later")])),
        ])
    }

    @Test("A line at the margin after a list ends the list")
    func textDirectlyAfterAList() {
        func bullets(_ items: String...) -> AnswerBlock { .list(AnswerList(start: nil, items: items.map { .init(text: $0) })) }
        #expect(AnswerBlockParser.blocks(from: "**Work**\n- Send deck\n- Book room\n**Home**\n- Paint shed") == [
            .paragraph("**Work**"), bullets("Send deck", "Book room"), .paragraph("**Home**"), bullets("Paint shed"),
        ])
        #expect(AnswerBlockParser.blocks(from: "1. Shut down.\n2. Wait.\nNote: keep it plugged in.") == [
            .list(AnswerList(start: 1, items: [.init(text: "Shut down."), .init(text: "Wait.")])),
            .paragraph("Note: keep it plugged in."),
        ])
        #expect(AnswerBlockParser.blocks(from: "- a\n- b\nHome:\n- c") == [bullets("a", "b"), .paragraph("Home:"), bullets("c")])
        #expect(AnswerBlockParser.blocks(from: "1. a\nThen:\n2. b") == [
            .list(AnswerList(start: 1, items: [.init(text: "a")])), .paragraph("Then:"),
            .list(AnswerList(start: 2, items: [.init(text: "b")])),
        ])
        let copied = AnswerPresentation(text: "**Work**\n- Send deck\n- Book room\n**Home**\n- Paint shed")
        #expect(shown(copied) == "Work\n\n- Send deck\n- Book room\n\nHome\n\n- Paint shed")
    }

    @Test("Tables and quotes directly after a list, or inside an item, are blocks")
    func tablesAndQuotesAfterAList() {
        let table = AnswerBlock.table(AnswerTable(header: ["A", "B"], rows: [["1", "2"]]))
        #expect(AnswerBlockParser.blocks(from: "- a\n- b\n| A | B |\n|---|---|\n| 1 | 2 |\n- c\n- d\n> said") == [
            .list(AnswerList(start: nil, items: [.init(text: "a"), .init(text: "b")])), table,
            .list(AnswerList(start: nil, items: [.init(text: "c"), .init(text: "d")])), .quote("said"),
        ])
        #expect(AnswerBlockParser.blocks(from: "1. a\n   | A | B |\n   |---|---|\n   | 1 | 2 |\n2. b\n   > said") == [
            .list(AnswerList(start: 1, items: [.init(text: "a", children: [table]), .init(text: "b", children: [.quote("said")])])),
        ])
    }

    @Test("A list marker without its text is held back while text arrives")
    func halfWrittenListItems() {
        for tail in ["\n-", "\n- ", "\n2", "\n2.", "\n2. "] {
            let presentation = AnswerPresentation(text: "1. a" + tail, isStreaming: true)
            #expect(shown(presentation) == "1. a", "\(tail.debugDescription)")
        }
    }

    @Test
    func tablesQuotesRulesAndHeadings() {
        let blocks = AnswerBlockParser.blocks(
            from: "## Plan\n| A | B |\n|---|:-:|\n| 1 | 2 |\n| 3 |\n\n> quoted\n> twice\n\n---\n**bold** line"
        )
        #expect(blocks == [
            .heading(level: 2, text: "Plan"),
            .table(AnswerTable(header: ["A", "B"], rows: [["1", "2"], ["3", ""]])),
            .quote("quoted\ntwice"),
            .rule,
            .paragraph("**bold** line"),
        ])
    }

    @Test
    func ordinaryTextIsLeftAlone() {
        for text in ["2041. A good year", "a | b", "#hashtag", "*emphasis* here", "3.5 metres"] {
            #expect(AnswerBlockParser.blocks(from: text) == [.paragraph(text)])
        }
    }

    @Test("Text a model cuts anywhere never traps")
    func everyPrefixParses() {
        let text = "1. a\n   - b\n\n```\ncode\n```\n| a | b |\n|--|--|\n| c |\n> q\n- \n-\n"
        for length in 0...text.count { _ = AnswerBlockParser.blocks(from: String(text.prefix(length))) }
    }

    @Test("Only web and mail links can be clicked")
    func linkSchemes() {
        func links(_ text: String) -> [URL] { ChatMarkdownRenderer.render(text).runs.compactMap(\.link) }
        #expect(links("[a](https://example.com)").count == 1)
        #expect(links("[a](file:///etc/hosts) [b](javascript:x) [c](shortcuts://run)").isEmpty)
    }
}

struct AnswerRecordTests {
    private let text = """
    You got 34 emails on Tuesday 8 December.

    ### Show emails
    The 2 most recent:
    - Lunch · on · Friday · from Riya Shah · 16:38 [S1]
    - [Team] *Build* passed [S7] · from ops@example.com · 09:05 [S2]

    ### Sources
    - [S1] [appleMail] Lunch · on · Friday
    - [S2] [appleMail] [Team] *Build* passed [S7]

    """

    @Test("A counted list is closed, its rows split into subject, sender and time")
    func disclosedRows() throws {
        let presentation = AnswerPresentation(text: text)
        #expect(presentation.blocks.first == .paragraph("You got 34 emails on Tuesday 8 December."))
        guard case .records(let list) = presentation.blocks.last else { Issue.record("no rows"); return }
        #expect(list.disclosureTitle == "Show emails")
        #expect(list.caption == "The 2 most recent")
        #expect(list.records.map(\.title) == ["Lunch · on · Friday", "[Team] *Build* passed [S7]"])
        #expect(list.records.map(\.detail) == ["Riya Shah", "ops@example.com"])
        #expect(list.records.map(\.time) == ["16:38", "09:05"])
        #expect(presentation.sources.isEmpty, "The rows are the sources.")
    }

    @Test("Copy holds the rows only while they are open")
    func copiedRows() {
        let presentation = AnswerPresentation(text: text)
        #expect(shown(presentation) == "You got 34 emails on Tuesday 8 December.")
        #expect(shown(presentation, open: true).contains("- Lunch · on · Friday · Riya Shah · 16:38"))
    }

    @Test("Rows of answers stored by earlier versions lose the address and marker")
    func storedRows() {
        let presentation = AnswerPresentation(
            text: "I found 1 email sent on Tue 22 Dec:\n\n- Hello · from Riya Shah <riya@example.com> · Tue 22 Dec, 16:38 [S1]"
                + sources + "- [S1] [appleMail] Hello"
        )
        guard case .records(let list) = presentation.blocks.last else { Issue.record("no rows"); return }
        #expect(list.disclosureTitle == nil)
        #expect(list.records.first?.detail == "Riya Shah")
        #expect(list.records.first?.time == "Tue 22 Dec, 16:38")
    }

    @Test("Bullets a model wrote are not rows")
    func modelBullets() {
        let presentation = AnswerPresentation(
            text: "- Paint the shed [S1]\n- Plan: call Nila [S1]" + sources + "- [S1] [appleNotes] Plan"
        )
        guard case .list = presentation.blocks.first else { Issue.record("\(presentation.blocks)"); return }
        #expect(presentation.sources.count == 1)
    }
}

struct ContactDirectoryTests {
    private let names = ContactDirectory(contacts: [
        .init(name: "Riya Shah", phones: ["+91 98765 43210"], emails: ["Riya@Example.com"]),
        .init(name: "Nila Quill", phones: ["(650) 555-0142"]),
        .init(name: "Home", phones: ["+44 7700 900123"]),
        .init(name: "Sam Vale", phones: ["07700 900123"]),
        .init(name: "+1 650 555 0199", phones: ["+1 650 555 0199"]),
    ])

    @Test
    func resolvesNumbersAndAddresses() {
        #expect(names.name(for: "+919876543210") == "Riya Shah")
        #expect(names.name(for: "9876543210") == "Riya Shah")
        #expect(names.name(for: "riya@example.com") == "Riya Shah")
        #expect(names.name(for: "+16505550142") == "Nila Quill")
    }

    @Test("No name rather than a wrong one")
    func ambiguousAndUnrelated() {
        #expect(names.name(for: "+447700900123") == nil, "Two names share it.")
        #expect(names.name(for: "+449876543210") == nil, "The same digits in another country.")
        #expect(names.name(for: "+16505550199") == nil, "The contact has no name.")
        #expect(names.name(for: "5550142") == nil)
        #expect(names.name(for: "AX-BANK") == nil)
    }

    @Test
    func replacesHandlesInTitles() {
        #expect(
            AnswerRecordTitle.display("Messages with +919876543210 on 4 March 2041 (part 5)", kind: .messages, names: names)
                == "Riya Shah, 4 March 2041"
        )
        #expect(
            AnswerRecordTitle.display("Messages with +12025550170, AX-BANK on 4 March 2041", kind: .messages, names: names)
                == "+1 202 555 0170, AX-BANK, 4 March 2041"
        )
        #expect(AnswerRecordTitle.display("Order 9876543210", kind: .appleMail, names: names) == "Order 9876543210")
        #expect(names.replacingHandles(in: "Order 1234567890 shipped") == "Order 1234567890 shipped")
    }

    @Test
    func formatsNumbers() {
        #expect(PhoneNumberFormat.formatted("+447700900123") == "+44 7700 900123")
        #expect(PhoneNumberFormat.formatted("+919876543210") == "+91 98765 43210")
        #expect(PhoneNumberFormat.formatted("+6591234567") == "+65 9123 4567")
        #expect(PhoneNumberFormat.formatted("+35312345678") == "+353 1234 5678")
        #expect(PhoneNumberFormat.formatted("12345") == "12345")
    }

    @Test
    func excerptsAreCutBetweenWords() {
        #expect(ExcerptText.shortened("one two three", limit: 9) == "one two…")
        #expect(ExcerptText.shortened("one two three", limit: 7) == "one two…")
        #expect(ExcerptText.shortened(" one\n\n <b>two</b>  ", limit: 40) == "one\ntwo")
    }

    @Test("Names come only from Contacts that may be read")
    func eligibleContactsOnly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-names-\(UUID().uuidString)", isDirectory: true)
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("sources.json"),
            database: try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        )
        try await repository.bootstrap()
        var record = ConnectorRecord(
            kind: .contacts, displayName: "Contacts",
            configuration: .init(initialSyncCompleted: true), status: .ready, lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(record: record, documents: [ConnectorDocument(
            connectorID: record.id, externalID: "c1", title: "Riya Shah", text: "Phone: +91 98765 43210",
            sourceLabel: "Contacts", metadata: ["phones": "+91 98765 43210", "emails": "riya@example.com"]
        )])
        #expect(await repository.eligibleContacts() == [
            .init(name: "Riya Shah", phones: ["+91 98765 43210"], emails: ["riya@example.com"]),
        ])

        record = try #require(await repository.record(id: record.id))
        record.status = .needsAuthorization
        try await repository.save(record)
        #expect(await repository.eligibleContacts().isEmpty)
    }
}
