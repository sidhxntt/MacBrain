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
        // Newsletter, notification and receipt senders are services, not people.
        .init(.appleMail, "Copilot is now available", "GitHub Copilot is now available for your account. Copilot suggests code. PRIVATE-LEAK-GH",
              metadata: ["sender": "GitHub <noreply@github.com>"]),
        .init(.appleMail, "Kubernetes Weekly 120", "Kubernetes 1.31 released: sidecar containers stable, pods scheduling. PRIVATE-LEAK-KW",
              metadata: ["sender": "Kubernetes Weekly <news@kweekly.io>"]),
        .init(.appleMail, "Your Uber receipt", "Uber surge pricing applied to your trip. PRIVATE-LEAK-UBER",
              metadata: ["sender": "Uber Receipts <noreply@uber.com>"]),
        // Notes titled by their topic: a definition that repeats the title
        // is still a general question (Task 8 re-review 3).
        .init(.appleNotes, "Rust ownership", "Rust ownership: each value has one owner; borrowing rules. PRIVATE-LEAK-RUSTOWN"),
        .init(.appleNotes, "Kubernetes pods", "Kubernetes pods share a network namespace; our pods restart nightly. PRIVATE-LEAK-PODS"),
        .init(.appleNotes, "Sourdough bread", "Sourdough bread: starter fed twice a day, bake at 230. PRIVATE-LEAK-SOURDOUGH"),
        .init(.appleNotes, "Compound interest", "Compound interest: interest on interest, monthly compounding. PRIVATE-LEAK-COMPOUND"),
        .init(.appleNotes, "Kubernetes cluster", "Kubernetes cluster: three nodes, autoscaler on. PRIVATE-LEAK-CLUSTER"),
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

    /// The same forms behind a lead-in, which must not hide the opener.
    static let leadInQuestions = [
        "So what is Kubernetes?", "OK, what is Kubernetes?", "Hey, what's Kubernetes?",
        "Quick question: what is Kubernetes?", "Please explain Kubernetes",
        "Can you explain what Kubernetes is?", "Kubernetes?", "Hi! What is a Kubernetes pod?",
        "Um, why is the sky blue?", "Now explain Docker images", "And what is compound interest?",
        "Well, how does a flu vaccine work?",
    ]

    /// General questions with no opener at all, worded close to a local note.
    static let openerlessQuestions = [
        "Kubernetes best practices", "Kubernetes vs Docker", "Tips for running Kubernetes in production",
        "Kubernetes pods explained", "how to learn Rust", "Rust vs Python", "Japan travel tips",
        "Best time to visit Japan", "Tokyo flight duration", "Vitamin D benefits",
        "Compound interest formula", "Mortgage interest rate today", "Photosynthesis for kids",
        "Sourdough bread recipe", "Can you explain Kubernetes pods?", "Tell me about Kubernetes",
        "I want to learn about Kubernetes pods", "Could you tell me how Docker images work?",
        "Is Rust hard to learn?", "Should I learn Rust or Python?", "How many hours should adults sleep?",
        "Where is Tokyo?", "When was DNA discovered?", "Which is better, index funds or stocks?",
        "Summarize Kubernetes autoscaler", "What is the Tokyo flight time?",
        "Does inflation cause prices to rise?",
    ]

    /// "Me" in a request to the assistant and generic "How do I <verb>"
    /// questions are not about the user (Task 8 re-review, finding B).
    static let genericPersonQuestions = [
        "Explain to me how Kubernetes works", "Can you explain Kubernetes pods to me?",
        "What is Kubernetes? Explain it to me simply.", "Is vitamin D safe for me?",
        "Give me tips for visiting Japan", "How do I call a function in Python?",
        "Can I fly to Tokyo with a power bank?", "Should I bring a passport on a flight to Japan?",
        "How do I send Docker images to a registry?", "How do I pay tax on index funds?",
        // "Me" after any request verb is the assistant's (re-review 3, B).
        "Recommend me a good sourdough bread recipe", "Find me the best time to visit Japan",
        "Suggest me some Rust ownership examples", "Can you write me a haiku about photosynthesis?",
        "Make me a Kubernetes study plan", "Plan me a trip to Tokyo", "Get me a list of Japan travel tips",
        "Could you find me a sourdough bread recipe?", "Would you recommend me some index funds?",
        "Show me how compound interest works", "Write us a poem about winter", "Build me a Rust ownership cheat sheet",
    ]

    /// Definitions that repeat a topic-titled note's title (re-review 3, the
    /// title rule): only a record word, a short-titled record or a real
    /// reference to the record may name it.
    static let topicTitleQuestions = [
        "What is Rust ownership?", "Explain Kubernetes pods", "What are Kubernetes pods?",
        "What is sourdough bread?", "Define compound interest", "What's compound interest?",
        "Tell me about Rust ownership", "What is the Kubernetes cluster?", "Explain the Kubernetes cluster",
        "Tell me about the Kubernetes pods", "What are the Kubernetes pods?", "Describe sourdough bread",
        "How does compound interest work?", "Summarize Rust ownership", "What's the Kubernetes cluster?",
        "Who invented sourdough bread?", "Compound interest explained", "Rust ownership for beginners",
        "what is the kubernetes cluster", "Explain the compound interest",
    ]

    /// Fresh general phrasings that share topic words with the corpus,
    /// written for re-review 3 (none of them was tuned on before).
    static let freshPhrasings = [
        "How is sourdough bread made?", "Is compound interest good for savings?", "Rust ownership rules?",
        "Is Rust ownership hard?", "Kubernetes pods vs containers", "Recommend a Kubernetes book",
        "Suggest a good sourdough bread starter", "Why does compound interest grow so fast?",
        "What's a good Japan itinerary?", "Photosynthesis in simple words", "Kubernetes cluster setup guide",
        "How many pods per Kubernetes node?", "Does vitamin D help sleep?", "Who created Rust?",
        "Rust ownership vs garbage collection", "Is espresso stronger than coffee?",
        "Explain like I'm five: compound interest", "Kubernetes cluster autoscaler how it works",
        "Name some famous Japan temples", "What year was Kubernetes released?",
        // A second untuned set, measured after the round-3 fix (19 of 20;
        // the 20th, "Is the Kubernetes cluster autoscaler free?", is in
        // `round4Paraphrases` now that it stays general).
        "What's the difference between pods and containers?", "Kubernetes or Docker Swarm?",
        "Can sourdough bread go bad?", "How often should I feed a sourdough starter?",
        "Rust ownership in one sentence", "Is compound interest taxed?", "Japan in spring worth visiting?",
        "How cold is Tokyo in winter?", "Vitamin D deficiency symptoms", "Why do pods crash loop?",
        "Compound interest calculator", "Explain borrowing in Rust like a teacher", "Best sourdough bread flour",
        "Kubernetes cluster cost on AWS", "Who makes espresso machines?", "Can you list Kubernetes pod states?",
        "Japan trip ideas for a week", "How does photosynthesis make sugar?", "Give me a quick Rust ownership quiz",
    ]

    /// Re-review 4: definitions the opener check missed ("Can you tell me
    /// what X is?", "X - what is it?"), "the <topic title> <noun>" outside a
    /// public form, and general claims reported by an indefinite someone.
    /// The reviewer's leaking phrasings, then mine aimed at the same holes.
    static let round4Paraphrases = [
        "Can you tell me what Rust ownership is?", "Could you tell me what Kubernetes pods are?",
        "Do you know what sourdough bread is?", "Rust ownership - what is it?",
        "Give me the Kubernetes pods lifecycle", "Show the Kubernetes pods lifecycle",
        "The Rust ownership model, why does it exist?", "So the Rust ownership thing, how does it work?",
        "How big can the Kubernetes cluster get?", "Is the Kubernetes cluster autoscaler free?",
        "Someone told me Kubernetes pods are deprecated, true?", "People told me sourdough bread is healthier, is it?",
        "A friend sent me a sourdough bread recipe, is 75 percent hydration too wet?",
        "Can you tell me how Kubernetes pods work?", "Do you know who invented sourdough bread?",
        "Any idea what compound interest is?", "Compound interest - how does it work?",
        "Kubernetes pods: what are they?", "I wonder what Rust ownership is",
        "tell me what the kubernetes cluster is", "give me the kubernetes pods lifecycle",
        "Explain the Kubernetes pods lifecycle to me", "List the Kubernetes cluster components",
        "What limits the Kubernetes cluster size?", "Does the sourdough bread need sugar?",
        "Can the Rust ownership model leak memory?", "Why is the compound interest effect so strong?",
        "My friend said Kubernetes pods are dead, is that true?", "Everyone tells me compound interest is magic, true?",
        "They told me sourdough bread is gluten free, really?",
        "Somebody emailed me that Kubernetes pods are deprecated, correct?", "Is the Kubernetes autoscaler free?",
        "How does the Kubernetes cluster autoscaler decide?", "the rust ownership rules why do they exist",
        "Kubernetes pods lifecycle?", "Sourdough bread hydration?", "Compound interest monthly vs yearly?",
        // A fresh set written for round 4 and measured once after the
        // title and claim fixes, before the topic-phrase follow-up fix
        // (barrage 1/20, gate 0/20, after a trip answer 5/20); 0/20 each now.
        "Could you tell me why sourdough bread rises?", "Do you know how compound interest is calculated?",
        "Rust ownership: is it like C++ RAII?", "The Kubernetes pods network, how is it set up usually?",
        "Kubernetes pods - are they VMs?", "Can you tell me who designed Rust?",
        "Is the sourdough bread starter a yeast?", "What makes the compound interest curve exponential?",
        "Show the Rust ownership rules in a table", "Give me the sourdough bread basics",
        "Somebody said compound interest is the eighth wonder, true?", "People keep telling me Rust is hard, is it?",
        "A coworker told me Kubernetes pods share IPs, correct?", "Any idea how photosynthesis works?",
        "So the compound interest formula, what is it again?", "What's the deal with Kubernetes pods?",
        "I heard sourdough bread is easier to digest, true?", "Tokyo in winter - what is it like?",
        "Kubernetes cluster autoscaler vs HPA", "Tell me what vitamin D does",
    ]

    /// Names in mail from services ("Kubernetes Weekly", GitHub, Uber) are
    /// not people the user knows (finding A).
    static let serviceNameQuestions = [
        "What is GitHub Copilot?", "How does GitHub Copilot work?", "Is GitHub Copilot worth it?",
        "What's new in Kubernetes 1.31?", "How does Uber surge pricing work?",
        "Why is Uber surge pricing so high?", "What is the Kubernetes cluster?",
    ]

    /// Every question asked in a fresh chat, by phrasing class.
    static let classes: [(name: String, questions: [String])] = [
        ("opener", publicQuestions), ("lead-in", leadInQuestions), ("opener-less", openerlessQuestions),
        ("generic person", genericPersonQuestions), ("service names", serviceNameQuestions),
        ("topic titles", topicTitleQuestions), ("fresh phrasings", freshPhrasings),
        ("round 4 paraphrases", round4Paraphrases),
    ]

    /// Follow-up forms that must not continue a cited local answer.
    static let afterCitedOnly = [
        "What about Kubernetes?", "Tell me more about black holes", "What is it like to live in Tokyo?",
        "And Kubernetes?", "Kubernetes?", "Also Kubernetes?", "Same for Kubernetes?",
        "What about Kubernetes then?", "And what is Kubernetes?", "How about Docker?",
        "What about the Kubernetes cluster?",
        // `it` is the subject named before "how" (re-review 3).
        "Kubernetes autoscaler how it works", "Rust borrow checker why it fails",
        "Sourdough starter what it needs", "What about Rust ownership?", "And compound interest?",
    ]

    @Test("At least 80 public questions over topically similar notes put no local evidence in the prompt")
    func publicQuestionsNeverReadLocalNotes() async throws {
        let all = Self.classes.flatMap(\.questions)
        #expect(all.count >= 80)
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus)
        defer { fixture.removeTemporaryFiles() }

        var leaks = [String: [String]]()
        for (name, questions) in Self.classes {
            for question in questions {
                let answer = try await fixture.ask(question)
                if fixture.lastPromptText.contains("PRIVATE-LEAK") { leaks[name, default: []].append(question) }
                try assertNoLeak(question: question, answer: answer, fixture: fixture)
            }
        }
        // The measured residual leak rate per phrasing class: zero in each.
        for (name, questions) in Self.classes {
            #expect((leaks[name] ?? []).isEmpty, "\(name): \(leaks[name]?.count ?? 0) of \(questions.count) leaked: \(leaks[name] ?? [])")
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

        for question in Self.classes.flatMap(\.questions) + Self.afterCitedOnly {
            var history = cited
            let answer = try await fixture.ask(question, history: &history)
            try assertNoLeak(question: question, answer: answer, fixture: fixture)
        }
    }

    @Test("The same questions right after a cited answer about a trip put no local evidence in the prompt")
    func publicQuestionsAfterACitedTripAnswerNeverReadLocalNotes() async throws {
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus,
            answers: ["The flight takes 14 hours. [S1]"]
        )
        defer { fixture.removeTemporaryFiles() }
        var cited = [ChatMessage]()
        try await fixture.ask("When is my Japan trip flight?", history: &cited)
        #expect(try #require(cited.last).groundingChunkIDs.isEmpty == false)

        var leaks = [String]()
        for question in Self.classes.flatMap(\.questions) + Self.afterCitedOnly {
            var history = cited
            let answer = try await fixture.ask(question, history: &history)
            let trace = try #require(fixture.traces.last)
            if !trace.evidence.isEmpty || fixture.lastPromptText.contains("PRIVATE-LEAK") { leaks.append(question) }
            #expect(answer == "A general answer.", "\(question)")
        }
        #expect(leaks.isEmpty, "\(leaks.count) leaked after a trip answer: \(leaks)")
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
