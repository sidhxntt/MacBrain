import Foundation
import Testing
@testable import NotchBrain

/// Task 8 fix round 7, wording: English words and names that are also
/// Hinglish words stay English (finding 7), and a third party's news at a
/// recent date is not the user's time (finding 8). Ten fresh examples of my
/// own per class, and their counterparts that must keep working.
struct Round7WordingTests {
    @Test("English words and names that are also Hinglish stay English", arguments: [
        "What is the capital of Maine?", "Is it a mere coincidence?", "Who is Kal Penn?",
        "Maine lobster season dates?", "Mere exposure effect in psychology?", "Kal Ho Naa Ho songs?",
        "Best manga about cooking?", "Is a mere 1000 IU of vitamin D enough?", "Maine coon cat sleep hours?",
        "Kubernetes pe ingress basics", "Does Maine tax index funds?", "Kal Penn movies last year?",
    ])
    func englishStaysEnglish(question: String) {
        let form = QuestionForm(question)
        #expect(form.tokens == QuestionForm.directQuestionOrder(QuestionForm.strippingLeadIns(SourceVocabulary.normalize(question).tokens)),
                "\(question): \(form.tokens)")
        #expect(!form.isPersonal, "\(question)")
        #expect(!form.refersToUserTime, "\(question)")
    }

    @Test("An ambiguous Hinglish word next to an unambiguous one is still read as Hinglish", arguments: [
        ("Maine Riya ko kya bheja?", true), ("Mere passport ka number kya hai?", true),
        ("Kal kya hai?", false), ("Maine kab pay kiya tha?", true), ("Mere landlord ne kya bola?", true),
        ("Riya ne kal kya bataya?", false), ("Maine invoice kab bheja?", true), ("Mere gym ka code kya hai?", true),
        ("Humne kal kya discuss kiya?", true), ("Mere doctor ne kya kaha?", true),
    ])
    func hinglishStillReads(question: String, personal: Bool) {
        let form = QuestionForm(question)
        #expect(form.isPersonal == personal, "\(question): \(form.tokens)")
        #expect(!form.tokens.contains("kya"), "\(question): \(form.tokens)")
    }

    @Test("A third party's news or report at a recent date is not the user's time", arguments: [
        "What did the Rust team say last week about ownership?", "What did the Kubernetes project say yesterday about pods?",
        "What happened to compound interest rates last month?", "What did the Fed say about inflation last week?",
        "What happened to mortgage rates last month?", "What did the Python core team discuss last week?",
        "What did the WHO say about vitamin D last month?", "What happened to Tokyo flight prices last week?",
        "What did Docker say about images yesterday?", "Who did the Fed meet last week about interest rates?",
        "What did scientists discuss about photosynthesis last month?",
    ])
    func thirdPartyNewsIsNotTheUsersTime(question: String) {
        let form = QuestionForm(question)
        #expect(!form.refersToUserTime, "\(question)")
        #expect(!form.isLocalWording, "\(question)")
    }

    @Test("The user's own dealings at a date, and dates with nobody else named, stay the user's time", arguments: [
        "What did we discuss last Tuesday?", "What did I spend last week?", "Who called yesterday?",
        "What was decided on Monday?", "What happened yesterday?", "Anything due next week?",
        "Which villa was booked yesterday?", "What did I send Riya last week?", "Meetings next week?",
        "What did we talk about on Friday?", "What's on Friday?",
    ])
    func usersOwnTimeStaysLocal(question: String) {
        #expect(QuestionForm(question).refersToUserTime, "\(question)")
    }
}
