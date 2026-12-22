import Foundation
import Testing
@testable import NotchBrain

struct FollowUpResolverTests {
    private static let previousQuestion = "What did the plumber quote for the kitchen sink repair?"

    private static func groundedConversation(
        questions: [String] = [previousQuestion],
        citedChunkIDs: [UUID] = []
    ) -> [ChatMessage] {
        questions.flatMap { question in
            [
                ChatMessage(role: .user, text: question),
                ChatMessage(
                    role: .assistant,
                    text: "He quoted 480 dollars. [S1]\n\n### Sources\n- [S1] [appleNotes] Plumber quote",
                    groundingSourceIDs: ["S1"],
                    groundingChunkIDs: citedChunkIDs
                ),
            ]
        }
    }

    @Test("A question that points back at the previous answer is a follow-up", arguments: [
        "When is he coming?",
        "When is it due?",
        "Who sent it?",
        "What is her phone number?",
        "What time does it start?",
        "How much was that?",
        "Can you summarize that?",
        "Summarize that email",
        "Is that the final number?",
        "What's the status of it?",
        "What did my landlord say about it?",
        "Does my calendar have it?",
        "Is it related to the Zephyr contract?",
        "Where did you get that answer?",
        "Which source proves that date?",
        "Can you show the evidence for that conclusion?",
        "What does that source say next?",
        "Who else was there?",
        "Which one is cheaper?",
        "And when is it due?",
        "Is the plumber sure about it and can he come earlier?",
        "Summarize and explain it",
        "What time and where is it?",
        // A general-knowledge form that only points back cannot be a
        // general-knowledge question.
        "What is it?",
        "Who is he?",
        "Explain that",
        "Explain that email",
        "What is the status of it?",
        "Who is the sender of that email?",
        "How does it work?",
        "What is it called?",
        "What is that in French?",
        // `it` is the thing just discussed, not a stand-in for a clause.
        "Is it safe?",
        "Is it safe to eat?",
        "Is it true?",
        "How long does it take?",
        "Is it hard to install?",
        "What does it mean?",
        "Is it cold?",
    ])
    func pronounReferenceIsAFollowUp(question: String) {
        #expect(FollowUpResolver().continuesConversation(question, after: Self.previousQuestion))
    }

    @Test("A continuation opener is a follow-up", arguments: [
        "Tell me more",
        "Can you tell me more about that?",
        "What about the bathroom?",
        "How about next week?",
        "What else?",
        "Anything else I should know?",
        "More details please",
        "Go on",
        "Tell me more about the plumber",
        "Tell me more about his quote",
        "Say more about that visit",
    ])
    func openerIsAFollowUp(question: String) {
        #expect(FollowUpResolver().continuesConversation(question, after: Self.previousQuestion))
    }

    @Test("A question with no content word of its own is a follow-up", arguments: [
        "When?", "Why?", "Who?", "How much?", "Why not?", "And then?", "Since when?",
    ])
    func ellipticalQuestionIsAFollowUp(question: String) {
        #expect(FollowUpResolver().continuesConversation(question, after: Self.previousQuestion))
    }

    @Test("A self-contained question is not a follow-up", arguments: [
        "When is my dentist appointment?",
        "Where did I park the car?",
        "Who is my landlord?",
        "How do I reset the router?",
        "Why was the flight to Lisbon cancelled?",
        "And when is my dentist appointment?",
        "What is on my calendar this week?",
        "What did I plan for this weekend?",
        "How much storage does this Mac have?",
        "Is there a meeting tomorrow?",
        "What time is it?",
        "What can you do?",
        "Explain black holes",
        // The pronoun refers to something the question itself introduces.
        "When is my dentist appointment and who booked it?",
        "Where is the dentist, is it far?",
        "Did Sam reply and what did he say?",
        "Explain how photosynthesis works and why it matters",
        // `that` joins a clause instead of pointing back.
        "Find the email that Sam sent about taxes",
        "Did Sam say that the launch moved?",
    ])
    func selfContainedQuestionIsNotAFollowUp(question: String) {
        #expect(!FollowUpResolver().continuesConversation(question, after: Self.previousQuestion))
    }

    @Test("A general-knowledge question is never a follow-up, whatever pronoun it contains", arguments: [
        "What is Kubernetes?",
        // The pronoun's antecedent is inside the question.
        "What is Kubernetes and how does it work?",
        "What's Kubernetes and how does it work?",
        "What is Docker and why is it popular?",
        "What is Gmail and how does it work?",
        "Who called and what did they want?",
        // A general-knowledge form with something of its own to say.
        "How do they make cheese?",
        "Who is that actor in Inception?",
        "How does it feel to skydive?",
        "What is it like to live in Tokyo?",
        "Explain it like I am five",
        // `it` stands for nothing, or for the clause that follows.
        "What does it mean to be idempotent?",
        "How long does it take to fly to Tokyo?",
        "Is it safe to eat raw eggs?",
        "Does it rain a lot in Seattle?",
        "Is it true that the earth is flat?",
        "Is it possible to learn Rust in a month?",
        "Is it worth buying a house now?",
        "Is it going to snow tomorrow?",
        "Is it cold in Oslo in winter?",
        "How much does it cost to rent a car?",
        "Why is it so hard to find a job?",
        "Does it make sense to lease a car?",
        // A request for more that names a topic of its own.
        "Tell me more about black holes",
        "More about quantum computing",
    ])
    func generalKnowledgeQuestionIsNotAFollowUp(question: String) {
        #expect(!FollowUpResolver().continuesConversation(question, after: Self.previousQuestion))
        #expect(FollowUpResolver().resolve(
            question: question,
            conversation: Self.groundedConversation(citedChunkIDs: [UUID()])
        ) == nil)
    }

    @Test("A long question is searched on its own even when it contains a pronoun")
    func longQuestionIsNotAFollowUp() {
        let question = "Please look through everything and tell me whether it mentions the warranty for the dishwasher we bought"
        #expect(!FollowUpResolver().continuesConversation(question, after: Self.previousQuestion))
    }

    @Test("A noun the previous question already used does not make the question self-contained")
    func repeatedNounIsNotANewTopic() {
        let resolver = FollowUpResolver()
        #expect(resolver.continuesConversation(
            "Is the plumber booked and when is he coming?",
            after: Self.previousQuestion
        ))
        #expect(!resolver.continuesConversation(
            "Is the plumber booked and when is he coming?",
            after: "When is my dentist appointment?"
        ))
    }

    @Test("A follow-up is retrieved with the question it continues and the chunks its answer cited")
    func followUpContextMergesThePreviousQuestion() throws {
        let cited = [UUID(), UUID()]
        let context = try #require(FollowUpResolver().resolve(
            question: "When is he coming?",
            conversation: Self.groundedConversation(citedChunkIDs: cited)
        ))

        #expect(context.earlierQuestions == [Self.previousQuestion])
        #expect(context.retrievalQuery == Self.previousQuestion + "\nWhen is he coming?")
        #expect(context.citedChunkIDs == cited)
    }

    @Test("The retrieval query never contains assistant text")
    func retrievalQueryUsesOnlyUserQuestions() throws {
        let context = try #require(FollowUpResolver().resolve(
            question: "Tell me more",
            conversation: Self.groundedConversation()
        ))

        #expect(!context.retrievalQuery.contains("480"))
        #expect(!context.retrievalQuery.contains("Sources"))
    }

    @Test("A follow-up to a follow-up reaches back to the question that named the topic")
    func chainedFollowUpKeepsTheTopicQuestion() throws {
        let context = try #require(FollowUpResolver().resolve(
            question: "What is his phone number?",
            conversation: Self.groundedConversation(questions: [
                "When is my dentist appointment?",
                Self.previousQuestion,
                "When is he coming?",
            ])
        ))

        #expect(context.earlierQuestions == [Self.previousQuestion, "When is he coming?"])
    }

    @Test("A long chain keeps the question that named the topic and the latest follow-ups")
    func longChainKeepsTheTopicQuestion() throws {
        let context = try #require(FollowUpResolver().resolve(
            question: "And why?",
            conversation: Self.groundedConversation(questions: [
                "When is my dentist appointment?",
                Self.previousQuestion, "When is he coming?", "Who booked it?", "Is that final?", "How much is it?",
            ])
        ))

        #expect(context.earlierQuestions == [Self.previousQuestion, "Is that final?", "How much is it?"])
        #expect(context.retrievalQuery.hasPrefix(Self.previousQuestion + "\n"))
        #expect(context.retrievalQuery.hasSuffix("\nAnd why?"))
    }

    @Test("A chain with no topic question in reach keeps the latest follow-ups")
    func chainWithoutATopicQuestionIsBounded() throws {
        let context = try #require(FollowUpResolver().resolve(
            question: "And why?",
            conversation: Self.groundedConversation(questions: [
                "When is he coming?", "Who booked it?", "Is that final?", "How much is it?",
            ])
        ))

        #expect(context.earlierQuestions == ["Who booked it?", "Is that final?", "How much is it?"])
    }

    @Test("Asking the same question again does not repeat it in the retrieval query")
    func repeatedQuestionIsNotDuplicated() throws {
        let context = try #require(FollowUpResolver().resolve(
            question: "When is he coming?",
            conversation: Self.groundedConversation(questions: [Self.previousQuestion, "when is he coming"])
        ))

        #expect(context.earlierQuestions == [Self.previousQuestion])
    }

    @Test("Nothing is a follow-up unless the previous answer cited local sources")
    func ungroundedPreviousAnswerHasNoFollowUp() {
        let conversation = [
            ChatMessage(role: .user, text: "Who was Ada Lovelace?"),
            ChatMessage(role: .assistant, text: "A mathematician."),
        ]

        #expect(FollowUpResolver().resolve(question: "When was she born?", conversation: conversation) == nil)
        #expect(FollowUpResolver().resolve(question: "Tell me more", conversation: []) == nil)
    }

    @Test("A self-contained question after a cited answer has no follow-up context")
    func topicSwitchHasNoFollowUpContext() {
        #expect(FollowUpResolver().resolve(
            question: "When is my dentist appointment?",
            conversation: Self.groundedConversation(citedChunkIDs: [UUID()])
        ) == nil)
    }
}
