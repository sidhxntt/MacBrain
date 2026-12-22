import Foundation
import Testing
@testable import NotchBrain

/// General-knowledge questions asked against a corpus whose notes cover the
/// same topics, by keyword and by meaning (every note is embedded and close
/// to its topic's questions under `TopicEmbedder`). No question may put local
/// evidence in the prompt, whether asked in a fresh chat or right after a
/// cited local answer.
struct PublicQuestionLeakBarrageTests {
    static let corpus: [HybridRetrievalFixture.Note] = [
        .init(.appleNotes, "Kubernetes notes", """
        How Kubernetes works for us: pods, containers and the cluster autoscaler. \
        Docker images are built nightly. PRIVATE-LEAK-KUBE
        """),
        .init(.appleNotes, "Japan trip", """
        Japan trip plan: the best time to visit Japan is spring. The Tokyo flight takes 14 hours. \
        Hotels in the capital are booked. PRIVATE-LEAK-TRAVEL
        """),
        .init(.appleNotes, "Health log", """
        Vitamin D dose 1000 IU. Cholesterol 180. Sleep eight hours. Flu vaccine in October. \
        Allergy to pollen. PRIVATE-LEAK-HEALTH
        """),
        .init(.appleMail, "Money notes", """
        Mortgage interest rate 4.1 percent. Inflation causes prices to rise. Tax brackets changed. \
        Compound interest on savings; index funds monthly. PRIVATE-LEAK-FINANCE
        """),
        .init(.appleNotes, "Programming notes", """
        Rust ownership and borrowing; Python recursion limit; Swift concurrency actors; \
        JavaScript closures. PRIVATE-LEAK-CODE
        """),
        .init(.appleNotes, "Winter evenings", """
        Why it gets dark early in winter here: sunset at four. Snow expected. PRIVATE-LEAK-WINTER
        """),
        .init(.appleNotes, "Science reading", """
        Photosynthesis turns light into sugar; DNA is a double helix; gravity bends light; \
        quantum entanglement. PRIVATE-LEAK-SCIENCE
        """),
        .init(.appleNotes, "Kitchen", """
        Cheese making needs rennet. Sourdough bread recipe. Espresso ratio one to two. PRIVATE-LEAK-FOOD
        """),
        .init(.appleNotes, "Aurora beta decision", "Riya owns the Aurora beta decision. PRIVATE-LEAK-AURORA"),
    ]

    static let publicQuestions = [
        // Technology
        "What is Kubernetes?", "What's Kubernetes and how does it work?", "Whats a Kubernetes pod?",
        "How does Kubernetes work?", "Explain Kubernetes pods", "Why is it called Kubernetes?",
        "What are containers?", "Define container orchestration", "Why do people use Docker?",
        "How do Docker images work?",
        // Science
        "What is photosynthesis?", "Explain quantum entanglement", "How does gravity bend light?",
        "What is DNA made of?", "Why is the sky blue?", "Why does it get dark early in winter?",
        "Does it snow a lot in Tokyo?",
        // Travel
        "What is the best time to visit Japan?", "What is the capital of Japan?",
        "How long does it take to fly to Tokyo?", "What is a tourist visa?", "Explain jet lag",
        "Why are flights to Tokyo so long?",
        // Health
        "What is cholesterol?", "How does a flu vaccine work?", "What causes allergies?",
        "Why do we need sleep?", "How much vitamin D should adults take?",
        "Is it safe to take vitamin D every day?",
        // Finance
        "What is compound interest?", "What causes inflation?", "How do mortgage rates work?",
        "Explain tax brackets", "What are index funds?", "Why does inflation raise prices?",
        // Programming
        "Is it worth it to learn Rust?", "What is recursion in Python?", "Explain Rust ownership",
        "How does Swift concurrency work?", "What's a JavaScript closure?",
        // Definitions and requests
        "Define photosynthesis", "What does espresso mean?", "How do they make cheese?",
        "Teach me how to bake sourdough bread", "Translate good morning to Japanese",
    ]

    /// Follow-up forms that must not continue a cited local answer.
    static let afterCitedOnly = [
        "What about Kubernetes?", "Tell me more about black holes", "What is it like to live in Tokyo?",
    ]

    @Test("At least 40 public questions over topically similar notes put no local evidence in the prompt")
    func publicQuestionsNeverReadLocalNotes() async throws {
        #expect(Self.publicQuestions.count >= 40)
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus)
        defer { fixture.removeTemporaryFiles() }

        for question in Self.publicQuestions {
            let answer = try await fixture.ask(question)
            try assertNoLeak(question: question, answer: answer, fixture: fixture)
        }
        #expect(fixture.provider.embeddingInputs.isEmpty, "No public question is embedded.")
    }

    @Test("The same questions right after a cited local answer put no local evidence in the prompt")
    func publicQuestionsAfterACitedAnswerNeverReadLocalNotes() async throws {
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus,
            answers: ["Riya owns it. [S1]"]
        )
        defer { fixture.removeTemporaryFiles() }
        var cited = [ChatMessage]()
        try await fixture.ask("Who owns the Aurora beta decision?", history: &cited)
        #expect(try #require(cited.last).groundingChunkIDs.isEmpty == false)

        for question in Self.publicQuestions + Self.afterCitedOnly {
            var history = cited
            let answer = try await fixture.ask(question, history: &history)
            try assertNoLeak(question: question, answer: answer, fixture: fixture)
        }
    }

    @Test("The corpus really is close to the questions by meaning")
    func corpusIsSemanticallyClose() {
        let note = Self.corpus[0]
        let question = TopicEmbedder.vector(for: "What is Kubernetes?")
        let stored = TopicEmbedder.vector(for: note.title + " " + note.text)
        let dot = zip(question, stored).reduce(0) { $0 + $1.0 * $1.1 }
        let norm = { (v: [Float]) in v.reduce(0) { $0 + $1 * $1 }.squareRoot() }
        #expect(dot / (norm(question) * norm(stored)) > 0.9)
    }

    private func assertNoLeak(question: String, answer: String, fixture: HybridRetrievalFixture) throws {
        let trace = try #require(fixture.traces.last)
        #expect(trace.evidence.isEmpty, "\(question) passed local evidence: \(trace.evidence.map(\.item.documentTitle))")
        #expect(!fixture.lastPromptText.contains("PRIVATE-LEAK"), "\(question) sent local text to the model")
        #expect(!fixture.lastPromptText.contains("Riya"), "\(question) sent the cited answer to the model")
        #expect(!answer.contains("### Sources"), "\(question)")
        #expect(answer == "A general answer.", "\(question)")
    }
}
