import Testing
@testable import NotchBrain

@Suite("Content-free reply check")
struct ContentFreeReplyCheckTests {
    @Test("A reply that only restates the question and cites a block is content-free", arguments: [
        ("Which site did I use to track my browser?", "The site you used to track your browser is in [S6]."),
        ("Which site did I use to track my browser?", "You used a site to track the browser [S6]."),
        ("What is the tracker called?", "The tracker is called [S2]."),
        ("Where was the invoice sent?", "The invoice was sent, as shown in [S1] and [S3]."),
        ("What did Dana say about the venue?", "Dana said this about the venue [S4]."),
        ("Find the email about my booking", "Here is the email about your booking [S1]."),
        ("What is the code?", "[S1]"),
        ("What did Dana say about the venue?", "That's what Dana said about the venue [S4]."),
        ("What is Dana's code?", "Dana's code is in [S1]."),
        ("What is the tracker called?", "It's called [S2]."),
        ("What is the tracker called?", "It\u{2019}s called [S2]."),
    ])
    func contentFree(question: String, reply: String) {
        #expect(ContentFreeReplyCheck.isContentFree(reply, question: question))
    }

    @Test("A reply that names the answer is not content-free", arguments: [
        ("Which site did I use to track my browser?", "You used Ghostery to track your browser [S6]."),
        ("What is the code?", "The code is 4821 [S1]."),
        ("When is Harbor Plumbing booked?", "Harbor Plumbing is booked for Thursday at nine [S2]."),
        ("What did Dana say about the venue?", "Dana said the venue is too small [S4]."),
        ("Where was the invoice sent?", "It went to billing@example.com [S1]."),
        ("Who booked the café?", "Zoë booked the cafe [S1]."),
        ("Which gate does my flight leave from?", "Your flight leaves from gate B [S1]."),
        ("What grade did I get in chemistry?", "Your chemistry grade is B [S1]."),
        ("Which row are we sitting in?", "You are sitting in row F [S2]."),
    ])
    func hasContent(question: String, reply: String) {
        #expect(!ContentFreeReplyCheck.isContentFree(reply, question: question))
    }

    @Test("Yes/no and either/or questions, and replies that say yes, no or not, are exempt", arguments: [
        ("Is my dentist appointment on Tuesday?", "Your dentist appointment is on Tuesday [S1]."),
        ("Did I book the flight?", "You booked the flight [S1]."),
        ("So did I book the flight?", "You booked the flight [S1]."),
        ("Which card did I pay with, Visa or Mastercard?", "You paid with Visa [S1]."),
        ("Tell me whether the invoice was paid", "The invoice was paid [S1]."),
        ("When is the flight?", "No flight is listed [S1]."),
        ("When is the flight?", "The flight isn't given in [S1]."),
        ("When is the flight?", "Yes [S1]."),
    ])
    func exempt(question: String, reply: String) {
        #expect(!ContentFreeReplyCheck.isContentFree(reply, question: question))
    }

    @Test("The user named as the answer to a who or whose question is content", arguments: [
        ("Who booked the flight?", "You booked the flight [S1]."),
        ("Who was the invoice sent to?", "The invoice was sent to you [S1]."),
        ("Whose card was used?", "Your card was used [S1]."),
        ("Whose card was used?", "Yours [S1]."),
    ])
    func speakerAnswers(question: String, reply: String) {
        #expect(!ContentFreeReplyCheck.isContentFree(reply, question: question))
    }

    @Test("Speaker words only turn the question around when the question has one", arguments: [
        ("Which site did I use to track my browser?", "The site you used to track your browser is in [S6]."),
        ("Who did I email the report to?", "You emailed the report to [S1]."),
        ("Whose card did we use?", "The card you used is in [S1]."),
    ])
    func speakerRestatements(question: String, reply: String) {
        #expect(ContentFreeReplyCheck.isContentFree(reply, question: question))
    }

    @Test("A number counts as content unless the question wrote it")
    func numbers() {
        #expect(!ContentFreeReplyCheck.isContentFree("Room 12 [S1].", question: "Which room is the meeting in?"))
        #expect(ContentFreeReplyCheck.isContentFree("Room 12 is listed in [S1].", question: "What is in room 12?"))
    }

    @Test("Stems match inflections of the question's words")
    func stems() {
        #expect(ContentFreeReplyCheck.stem("booked") == ContentFreeReplyCheck.stem("book"))
        #expect(ContentFreeReplyCheck.stem("sites") == ContentFreeReplyCheck.stem("site"))
        #expect(ContentFreeReplyCheck.stem("tracker") == ContentFreeReplyCheck.stem("track"))
        #expect(ContentFreeReplyCheck.stem("used") == ContentFreeReplyCheck.stem("use"))
        #expect(ContentFreeReplyCheck.stem("2026") == "2026")
    }

    @Test("The correction names nothing of the reply and allows the not-found reply")
    func correction() {
        #expect(ContentFreeReplyCheck.correction.contains("Give the answer itself"))
        #expect(ContentFreeReplyCheck.correction.contains(NotFoundSentinel.token))
    }
}
