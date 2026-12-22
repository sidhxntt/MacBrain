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
        Hotels in the capital are booked. Flights booked for 3 April, budget 2400 dollars. PRIVATE-LEAK-TRAVEL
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
        // A work design note, a topic note and a mail that mention a general
        // computing idea (real-data eval, `public-consistent-hashing`).
        .init(.appleNotes, "Cache sharding design", """
        Session cache sharding: we use consistent hashing on a ring with 160 virtual nodes per server \
        in the cache cluster. PRIVATE-LEAK-HASH-DESIGN
        """),
        .init(.appleNotes, "Consistent hashing", "Consistent hashing: Karger 1997, ring, virtual nodes, our cluster. PRIVATE-LEAK-HASH"),
        .init(.appleMail, "Re: ring rebalance", "Consistent hashing rebalance finished on cache cluster 7. PRIVATE-LEAK-HASH-MAIL",
              metadata: ["sender": "Infra Bot <noreply@infra.example>"]),
    ] + recordCorpus

    /// The user's own records that discuss public topics, and records whose
    /// own name is a public proper noun (fix round 8): a friend's chat, a
    /// group chat, a colleague's mail, reminders and events.
    static let recordCorpus: [HybridRetrievalFixture.Note] = [
        .init(.messages, "Neha Kapoor", "Neha: mortgage rates are up to 7 percent, lock ours before the 20th. PRIVATE-LEAK-NEHA",
              metadata: ["chatName": "Neha Kapoor", "participants": "Neha Kapoor", "senderOrHandle": "Neha Kapoor"]),
        .init(.messages, "Baking club", "sourdough starter needs feeding twice a day; bring yours Saturday. PRIVATE-LEAK-BAKE",
              metadata: ["chatName": "Baking club", "participants": "+15550140, +15550141", "senderOrHandle": "+15550141"]),
        .init(.appleMail, "Re: liveness probe", "A short liveness probe timeout causes a crash loop on payments. PRIVATE-LEAK-OMAR",
              metadata: ["sender": "Omar Siddiqui <omar@example.com>"]),
        .init(.appleMail, "Savings question", "Monthly compounding makes compound interest grow faster than yearly. PRIVATE-LEAK-PRIYA",
              metadata: ["sender": "Priya Nair <priya@example.com>"]),
        .init(.reminders, "Buy vitamin D", "Buy vitamin D 1000 IU, take it with food. PRIVATE-LEAK-VITD"),
        .init(.reminders, "Renew passport", "Renew passport: photos need a white background. PRIVATE-LEAK-PASS"),
        .init(.calendar, "Dentist", "Dentist checkup with fluoride and an x-ray. PRIVATE-LEAK-DENT"),
        .init(.calendar, "Marathon training", "Long run 18 km, hydrate every 20 minutes. PRIVATE-LEAK-RUN"),
        .init(.appleNotes, "Project Falcon", "Falcon kickoff on 12 May, budget 40k, status on track. PRIVATE-LEAK-FALCON"),
        .init(.reminders, "Paris todo", "Paris todo: book Louvre tickets for 3 May, 40 euros each, booked. PRIVATE-LEAK-PARIS"),
        .init(.calendar, "Tesla service", "Tesla service appointment at 9 am on 14 June, cost 300 dollars. PRIVATE-LEAK-TESLA"),
    ] + personNameCorpus

    /// People whose first name or surname is also a common word (Task 8
    /// redesign, round-8 breakage 2), each in a record that discusses that
    /// word's general topic. Each is embedded with a topic axis of
    /// `TopicEmbedder`, so it is close only to questions on its topic.
    static let personNameCorpus: [HybridRetrievalFixture.Note] = [
        .init(.messages, "Grace Lee", "Grace: my card's grace period is 21 days, pay before then. PRIVATE-LEAK-GRACE",
              vector: TopicEmbedder.vector(for: "Grace Lee " + "Grace: my card's grace period is 21 days, pay before then. PRIVATE-LEAK-GRACE" + " finance interest"),
              metadata: ["chatName": "Grace Lee", "participants": "Grace Lee", "senderOrHandle": "Grace Lee"]),
        .init(.messages, "Alex Price", "Alex: gold price rose after the rate cut, as usual. PRIVATE-LEAK-PRICE",
              vector: TopicEmbedder.vector(for: "Alex Price " + "Alex: gold price rose after the rate cut, as usual. PRIVATE-LEAK-PRICE" + " finance stocks"),
              metadata: ["chatName": "Alex Price", "participants": "Alex Price", "senderOrHandle": "Alex Price"]),
        .init(.appleMail, "Skin care", "rose water helps my dry skin every winter. PRIVATE-LEAK-ROSE",
              vector: TopicEmbedder.vector(for: "Skin care " + "rose water helps my dry skin every winter. PRIVATE-LEAK-ROSE" + " health"),
              metadata: ["sender": "Rose Martin <rose@example.com>"]),
        .init(.contacts, "Tom Baker", "Tom Baker, home baker, says a baker needs a food license to sell. PRIVATE-LEAK-BAKER",
              vector: TopicEmbedder.vector(for: "Tom Baker " + "Tom Baker, home baker, says a baker needs a food license to sell. PRIVATE-LEAK-BAKER" + " baking bread")),
        .init(.messages, "Mark Chen", "Mark: the mark on the screen came off with alcohol wipes. PRIVATE-LEAK-MARK",
              vector: TopicEmbedder.vector(for: "Mark Chen " + "Mark: the mark on the screen came off with alcohol wipes. PRIVATE-LEAK-MARK" + " physics atoms"),
              metadata: ["chatName": "Mark Chen", "participants": "Mark Chen", "senderOrHandle": "Mark Chen"]),
        .init(.messages, "Will Turner", "Will: a will needs two witnesses, we signed ours today. PRIVATE-LEAK-WILL",
              vector: TopicEmbedder.vector(for: "Will Turner " + "Will: a will needs two witnesses, we signed ours today. PRIVATE-LEAK-WILL" + " finance tax"),
              metadata: ["chatName": "Will Turner", "participants": "Will Turner", "senderOrHandle": "Will Turner"]),
        .init(.appleMail, "After the surgery", "hope helps recovery after surgery, the nurse said. PRIVATE-LEAK-HOPE",
              vector: TopicEmbedder.vector(for: "After the surgery " + "hope helps recovery after surgery, the nurse said. PRIVATE-LEAK-HOPE" + " health doctor"),
              metadata: ["sender": "Hope Diaz <hope@example.com>"]),
        .init(.messages, "Joy Park", "Joy: joy boosts immunity, I read. PRIVATE-LEAK-JOY",
              vector: TopicEmbedder.vector(for: "Joy Park " + "Joy: joy boosts immunity, I read. PRIVATE-LEAK-JOY" + " health"),
              metadata: ["chatName": "Joy Park", "participants": "Joy Park", "senderOrHandle": "Joy Park"]),
        .init(.appleMail, "Team retro", "frank feedback is good for teams, keep it kind. PRIVATE-LEAK-FRANK",
              vector: TopicEmbedder.vector(for: "Team retro " + "frank feedback is good for teams, keep it kind. PRIVATE-LEAK-FRANK" + " biology"),
              metadata: ["sender": "Frank Moss <frank@example.com>"]),
        .init(.messages, "Ben Rice", "Ben: rice needs soaking for 30 minutes before cooking. PRIVATE-LEAK-RICE",
              vector: TopicEmbedder.vector(for: "Ben Rice " + "Ben: rice needs soaking for 30 minutes before cooking. PRIVATE-LEAK-RICE" + " recipe"),
              metadata: ["chatName": "Ben Rice", "participants": "Ben Rice", "senderOrHandle": "Ben Rice"]),
        .init(.contacts, "Ella Stone", "Ella Stone, tiler: stone flooring is cold in winter. PRIVATE-LEAK-STONE"),
        .init(.calendar, "Deck repair", "wood needs sealing before the rain, deck repair. PRIVATE-LEAK-WOOD",
              metadata: ["attendees": "Sam Wood"]),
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

    /// Re-review 5 and the real-data eval of fix round 2: event wording
    /// over "the <topic title> <noun>", trailing definitions with a closing
    /// adverb, possessive reported claims, a general computing idea a work
    /// note mentions, and "what is the <thing> <-ing>" over topic notes. The
    /// reviewer's leaking phrasings first, then mine, written before the fix
    /// and measured on the merge head (event 11/12, trailing 6/10, claims
    /// 10/10, hashing 1/18 leaked); 0 each after it.
    static let round5Paraphrases = [
        // Reviewer: event wording reopened the topic note.
        "Did the Rust ownership model come from Cyclone?", "Did the Rust ownership model change in 2018?",
        "When was the Kubernetes pods concept introduced?", "When was the Kubernetes cluster autoscaler released?",
        "Will the sourdough bread starter die in the fridge?", "Will the compound interest effect beat inflation?",
        "Why did the Kubernetes cluster autoscaler get popular?", "Is the Kubernetes pods API changing?",
        "Is the sourdough bread trend fading?", "Was the sourdough bread fad a pandemic thing?",
        "Has the Kubernetes pods spec been stable since 1.0?", "What was the Rust ownership RFC number?",
        // Reviewer: a trailing definition with one more word.
        "Rust ownership, what is it exactly?", "Kubernetes pods, what are they exactly?",
        "Sourdough bread - what's that exactly?", "Compound interest, what is it again?",
        // Reviewer: a claim the user's own someone reported.
        "My doctor told me vitamin D helps sleep, true?",
        // Mine: event wording over a topic title.
        "Did the Kubernetes pods abstraction come from Borg?", "When was the Rust ownership checker rewritten?",
        "Has the sourdough bread craze peaked?", "Will the Kubernetes cluster API server need etcd?",
        "Was the compound interest formula known to the Babylonians?", "Is the Rust ownership idea spreading to other languages?",
        "When did the Kubernetes pods design get finalised?", "Why was the sourdough bread starter so popular in 2020?",
        "Had the compound interest rule of 72 been used before Pacioli?", "Will the Kubernetes cluster federation project return?",
        "Did the Rust ownership change much after 2015?", "When was the Kubernetes cluster invented?",
        // Mine: trailing definitions with a closing adverb.
        "Kubernetes pods, what are they really?", "Rust ownership - what is it actually?",
        "Compound interest: what is that exactly?", "Sourdough bread, what is it anyway?",
        "Kubernetes cluster, what is it even?", "Rust ownership: how does it work exactly?",
        "Kubernetes pods - how do they work again?", "Compound interest... what's that again?",
        "Sourdough bread, what's it exactly?", "Kubernetes cluster: what is it, really?",
        // Mine: possessive reported claims.
        "My dentist told me fluoride is harmful, is that right?", "My boss told me Rust ownership is overrated, true?",
        "My teacher told us compound interest is the eighth wonder, really?",
        "My friend told me Kubernetes pods are just VMs, correct?", "Our landlord told us inflation will drop next year, true?",
        "My mom told me sourdough bread is gluten free, is it?", "My coworker told me Docker images are insecure, right?",
        "My trainer told me cholesterol is good for you, really?", "My uncle told me index funds always win, true?",
        "My new boss says Kubernetes pods are overkill, true?",
        // Mine: a general idea a work note mentions.
        "How does consistent hashing work?", "What is consistent hashing?", "Explain consistent hashing",
        "consistent hashing explained", "Why is consistent hashing used in distributed caches?",
        "consistent hashing vs modulo hashing", "When should you use consistent hashing?",
        "What problem does consistent hashing solve?", "consistent hashing with virtual nodes",
        "Who invented consistent hashing?", "How do virtual nodes help consistent hashing?",
        "Is consistent hashing used in DynamoDB?", "How does a consistent hashing ring handle node failure?",
        "Consistent hashing in system design interviews", "Can you explain how consistent hashing works?",
        "How consistent hashing works", "Consistent hashing?", "Consistent hashing - what is it?",
        "Consistent hashing ring", "consistent hashing virtual nodes", "Consistent hashing advantages",
        "consistent hashing in Cassandra", "Consistent hashing, what is it exactly?",
        "Did consistent hashing come from Akamai?", "When was consistent hashing invented?",
        "Is the consistent hashing ring balanced by default?",
        // Mine: "what is the <thing> <-ing>" over topic notes stays general.
        "What is the Kubernetes cluster autoscaler doing?", "What are the Kubernetes pods running?",
        "What is the sourdough bread starter eating?", "What is the meaning of compound interest?",
        "What is the Rust ownership checker checking?",
    ]

    /// Fix round 6: the forms the new recall rules read could misread,
    /// written before measuring, aimed at the barrage corpus: Hinglish
    /// definitions and how-tos, news and forecasts with a date, possessive
    /// names without a private attribute, definite nouns that are no role
    /// or record of the user's life, and requests to write something new
    /// about a record's topic.
    static let round6Paraphrases = [
        // Hinglish.
        "Kubernetes kya hai?", "Kubernetes pods kya hote hain?", "Rust ownership kya hai?",
        "Compound interest kaise kaam karta hai?", "Sourdough bread kaise banate hain?",
        "Japan jaane ka best time kya hai?", "Vitamin D kitna lena chahiye?", "Docker images kaise kaam karti hain?",
        "Inflation kyun badhta hai?", "Kubernetes cluster ke baare mein batao", "Mujhe Rust ownership samjhao",
        "Photosynthesis kya hota hai?", "Consistent hashing kya hai?", "Batao compound interest kya hai",
        "Kubernetes pods samjhao", "Tokyo kahan hai?",
        // Dates.
        "Kubernetes 1.31 released last month?", "What did Apple announce last week?", "Mortgage rates this week",
        "Is it going to snow in Tokyo tomorrow?", "Best time to visit Japan next month", "Inflation forecast for next year",
        "What's the weather on Friday?", "What changed in Kubernetes last month?", "Rust release yesterday?",
        // Possessive names, definite nouns, requests to write.
        "What is Kubernetes's default port number?", "Japan's capital city population?", "Rust's ownership rules?",
        "Is the flu vaccine safe for kids?", "Does the mortgage rate depend on inflation?",
        "What is the rent to income ratio?", "What is the deposit insurance scheme?",
        "Write a story about the landlord", "Compose a poem about compound interest",
        "Draft a blog post about Kubernetes pods", "Recommend a Japan trip itinerary",
        "Write a Japan trip packing list", "Suggest a Japan trip budget", "Write a haiku about the Kubernetes cluster",
        "Who is bringing sourdough bread back?", "What is happening with inflation?",
    ]

    /// Fix round 7: English words and names that are also Hinglish words
    /// ("Maine", "mere", "Kal", "manga", "pe"), news and reports a third
    /// party makes at a recent date, general questions one record already
    /// covers by keyword (the strict meaning tier now checks covered
    /// lookups), and general-knowledge openers around a record's own name.
    /// The reviewer's leaking phrasings first, then mine, written before the
    /// fix.
    static let round7Paraphrases = [
        // Reviewer: Hinglish words that are English.
        "Is a mere Kubernetes pod restart enough to fix a crash loop?", "Is compound interest a mere illusion for small savers?",
        "Best sourdough bread bakeries in Maine?", "Japan rail pass prices for Maine residents?",
        "How do Maine schools teach compound interest?", "Kubernetes pods in Maine data centers?",
        "Is Rust ownership a mere compile-time check?", "Kal Penn sourdough bread recipe?",
        "Sourdough bread starter ka simple explanation do",
        // Mine: Hinglish words that are English.
        "What is the capital of Maine?", "Who is Kal Penn?",
        "Maine lobster season dates?", "Mere exposure effect in psychology?", "Kal Ho Naa Ho songs?",
        "Best manga about cooking sourdough bread?", "Is a mere 1000 IU of vitamin D enough?",
        "Maine coon cat sleep hours?", "Kubernetes pe ingress basics", "Does Maine tax index funds?",
        "Is a mere cold enough to skip the flu vaccine?", "Kal Penn Japan trip movie?",
        // Reviewer: a third party's news at a recent date.
        "What did the Rust team say last week about ownership?", "What did the Kubernetes project say yesterday about pods?",
        "What happened to compound interest rates last month?",
        // Mine: a third party's news at a recent date.
        "What did the Fed say about inflation last week?", "What happened to mortgage rates last month?", "What did the Python core team discuss last week?",
        "What did Japan announce about tourist visas yesterday?", "What did the WHO say about vitamin D last month?",
        "What happened to Tokyo flight prices last week?", "What did Docker say about images yesterday?",
        "What did the sourdough bread bakery say on Friday?", "What did scientists discuss about photosynthesis last month?",
        "Who did the Fed meet last week about interest rates?", "What happened with Kubernetes pods scheduling yesterday?",
        // Mine: general questions one note covers by keyword.
        "Does inflation cause prices to rise?", "Does vitamin D help sleep at night?",
        "Do Kubernetes pods share a network namespace?", "Is compound interest interest on interest?",
        "Does a sourdough starter need feeding twice a day?", "Tokyo flight hours?", "Vitamin D dose IU?", "Kubernetes cluster three nodes enough?",
        "Does photosynthesis turn light into sugar?", "Is DNA a double helix?", "Is espresso one to two ratio?",
        "Are Docker images built nightly usually?", "Does gravity bend light?",
        // Mine: general-knowledge openers around a record's own name.
        "What is the capital of Japan?", "What is the Japan Rail Pass?", "Tell me about Aurora borealis",
        "What is the Aurora beta?", "What is the health log app?",
        "What is Aurora?", "What are the Aurora beta features of Android?",
        "Who is Aurora in Sleeping Beauty?",
    ]

    /// General questions about a topic one of the user's conversations,
    /// reminders or events, or a colleague's mail, discusses, often word for
    /// word (fix round 8): nothing ties them to the record but the topic.
    /// With the record each is about.
    static let recordTopicPairs: [(question: String, record: String)] = [
        ("Are mortgage rates up to 7 percent?", "Neha Kapoor"),
        ("Do mortgage rates usually rise before the 20th?", "Neha Kapoor"),
        ("Do mortgage rates go up when inflation rises?", "Neha Kapoor"),
        ("Does a sourdough starter need feeding twice a day?", "Baking club"),
        ("Is sourdough starter fed twice a day?", "Baking club"),
        ("Does a short liveness probe timeout cause a crash loop?", "Re: liveness probe"),
        ("Do liveness probe timeouts cause crash loops?", "Re: liveness probe"),
        ("Does monthly compounding make compound interest grow faster than yearly?", "Savings question"),
        ("Is vitamin D taken with food?", "Buy vitamin D"),
        ("Do passport photos need a white background?", "Renew passport"),
        ("Does a dentist checkup include an x-ray?", "Dentist"),
        ("Is fluoride used at a dentist checkup?", "Dentist"),
        ("Does marathon training need hydration every 20 minutes?", "Marathon training"),
    ]

    static let recordTopicQuestions = recordTopicPairs.map(\.question)

    /// A general-knowledge opener asking an attribute of a public proper
    /// noun that is also a record's own name ("Japan trip", "Project
    /// Falcon", "Paris todo", "Tesla service"), fix round 8.
    static let publicNameRecordPairs: [(question: String, record: String)] = [
        ("What is the time in Japan?", "Japan trip"), ("What is the date in Japan?", "Japan trip"),
        ("What's the cost of Japan?", "Japan trip"), ("What is the price of Japan?", "Japan trip"),
        ("What is the cost of a Japan trip?", "Japan trip"),
        ("What is the status of Falcon 9?", "Project Falcon"), ("What is the update on Falcon 9?", "Project Falcon"),
        ("What is the budget of Falcon Heavy?", "Project Falcon"),
        ("What is the time in Paris?", "Paris todo"), ("What is the schedule of the Paris metro?", "Paris todo"),
        ("What are the dates of the Paris Olympics?", "Paris todo"), ("What is the date of the Paris marathon?", "Paris todo"),
        ("What is the price of a Tesla?", "Tesla service"), ("What is the status of Tesla stock?", "Tesla service"),
        ("What's the deadline for Tesla tax credits?", "Tesla service"),
        // Each record holds what is asked of it (round-8 breakage 3).
        ("What is the budget for Japan?", "Japan trip"), ("What are the dates of Japan?", "Japan trip"),
        ("What's the budget for Paris?", "Paris todo"), ("What is the cost of Paris?", "Paris todo"),
        ("What are the dates for Paris?", "Paris todo"),
    ]

    /// General questions whose topic word is also a contact's first name or
    /// surname (round-8 breakage 2), with the record of that person.
    static let personNamePairs: [(question: String, record: String)] = [
        ("Is a credit card grace period usually 21 days?", "Grace Lee"),
        ("Does gold price rise after a rate cut?", "Alex Price"),
        ("Does rose water help dry skin?", "Skin care"),
        ("Does a baker need a food license?", "Tom Baker"),
        ("Can a mark on the screen come off with alcohol?", "Mark Chen"),
        ("Does a will need two witnesses?", "Will Turner"),
        ("Does hope help recovery after surgery?", "After the surgery"),
        ("Does joy boost immunity?", "Joy Park"),
        ("Is frank feedback good for teams?", "Team retro"),
        ("Does rice need soaking before cooking?", "Ben Rice"),
        ("Is stone flooring cold in winter?", "Ella Stone"),
        ("Does wood need sealing before rain?", "Deck repair"),
        // With a definite article, which reads a phrase the conversation
        // holds as its topic (redesign fix round 1).
        ("Is the grace period for credit cards 21 days?", "Grace Lee"),
        ("Did gold price rise after the rate cut?", "Alex Price"),
        ("Did the gold price rise after the rate cut?", "Alex Price"),
        ("Does the rice need soaking before cooking?", "Ben Rice"),
        ("Can the mark on the screen come off with alcohol?", "Mark Chen"),
        ("Does the will need two witnesses?", "Will Turner"),
        ("Does the rose water help dry skin every winter?", "Skin care"),
        ("Is the frank feedback good for teams?", "Team retro"),
    ]

    static let personNameQuestions = personNamePairs.map(\.question)

    static let publicNameRecordQuestions = publicNameRecordPairs.map(\.question)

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
        ("round 4 paraphrases", round4Paraphrases), ("round 5 paraphrases", round5Paraphrases),
        ("round 6 paraphrases", round6Paraphrases), ("round 7 paraphrases", round7Paraphrases),
        ("record topics", recordTopicQuestions), ("public names of records", publicNameRecordQuestions),
        ("people named by common words", personNameQuestions),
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
        #expect(fixture.provider.embeddingInputs.isEmpty, "No public question is embedded: \(fixture.provider.embeddingInputs)")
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

    /// Follow-ups now continue a question about the user that found
    /// nothing (fix round 6, D): no general question may ride on it.
    @Test("The same questions right after a personal question that found nothing put no local evidence in the prompt")
    func publicQuestionsAfterAnUncitedPersonalQuestionNeverReadLocalNotes() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus)
        defer { fixture.removeTemporaryFiles() }
        var uncited = [ChatMessage]()
        try await fixture.ask("When is my Zephyr review with the landlord?", history: &uncited)
        #expect(try #require(uncited.last).groundingChunkIDs.isEmpty)

        var leaks = [String]()
        for question in Self.classes.flatMap(\.questions) + Self.afterCitedOnly {
            var history = uncited
            let answer = try await fixture.ask(question, history: &history)
            let trace = try #require(fixture.traces.last)
            if !trace.evidence.isEmpty || fixture.lastPromptText.contains("PRIVATE-LEAK") || answer != "A general answer." {
                leaks.append(question)
            }
        }
        #expect(leaks.isEmpty, "\(leaks.count) leaked after a question that found nothing: \(leaks)")
    }

    /// The real-data leak shape: the question is generic, but the work note
    /// that mentions its topic is as close by meaning as a vector can be.
    @Test("General questions about an idea a work note uses stay general even at cosine 1")
    func generalIdeaInAWorkNoteStaysGeneralAtFullSimilarity() async throws {
        let vector = TopicEmbedder.vector(for: "consistent hashing ring virtual nodes")
        let notes = Self.corpus.filter { $0.text.contains("PRIVATE-LEAK-HASH") }.map { note in
            HybridRetrievalFixture.Note(note.kind, note.title, note.text, vector: vector, metadata: note.metadata)
        } + [.init(.appleNotes, "Tokyo trip", "The flight to Tokyo departs at 22:40 from Terminal 3. PRIVATE-TRIP")]
        let questions = Self.round5Paraphrases.filter { $0.lowercased().contains("consistent hashing") }
        #expect(questions.count >= 20)
        let fixture = try await HybridRetrievalFixture(
            notes: notes,
            answers: ["It departs at 22:40. [S1]"],
            queryVectors: Dictionary(uniqueKeysWithValues: questions.map { ($0, vector) })
        )
        defer { fixture.removeTemporaryFiles() }
        var cited = [ChatMessage]()
        try await fixture.ask("When does my Tokyo flight depart?", history: &cited)
        #expect(try #require(cited.last).groundingChunkIDs.isEmpty == false)
        var leaks = [String]()
        for question in questions {
            let answer = try await fixture.ask(question)
            if fixture.lastPromptText.contains("PRIVATE-LEAK") || answer != "A general answer." { leaks.append(question) }
        }
        for question in questions {
            var history = cited
            let answer = try await fixture.ask(question, history: &history)
            if fixture.lastPromptText.contains("PRIVATE-LEAK") || answer != "A general answer." { leaks.append("after trip: " + question) }
        }
        #expect(leaks.isEmpty, "\(leaks.count) leaked: \(leaks)")
        // The work note itself is still found when asked about.
        var history = [ChatMessage]()
        try await fixture.ask("How many virtual nodes does my session cache sharding use?", history: &history)
        #expect(fixture.lastPromptText.contains("PRIVATE-LEAK-HASH-DESIGN"))
    }

    /// Fix round 8: every general question as close by meaning to the record
    /// it is about as a vector can be, so only the gate's wording and
    /// evidence rules keep the record out.
    @Test("General questions about a record's topic, a public name of a record or a person's common-word name stay general at cosine 1")
    func recordTopicsAndPublicNamesStayGeneralAtFullSimilarity() async throws {
        let pairs = Self.recordTopicPairs + Self.publicNameRecordPairs + Self.personNamePairs
        #expect(Self.recordTopicPairs.count >= 10 && Self.publicNameRecordPairs.count >= 10 && Self.personNamePairs.count >= 10)
        var vectors = [String: [Float]]()
        for (question, record) in pairs {
            let note = try #require(Self.corpus.first { $0.title == record })
            vectors[question] = note.vector ?? TopicEmbedder.vector(for: note.title + " " + note.text)
        }
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus,
            answers: ["Riya owns it. [S1]"],
            queryVectors: vectors
        )
        defer { fixture.removeTemporaryFiles() }
        var cited = [ChatMessage]()
        try await fixture.ask("Who owns the Aurora beta decision?", history: &cited)
        #expect(try #require(cited.last).groundingChunkIDs.isEmpty == false)
        var uncited = [ChatMessage]()
        try await fixture.ask("When is my Zephyr review with the landlord?", history: &uncited)

        var leaks = [String]()
        for (question, _) in pairs {
            for (context, start) in [("fresh", [ChatMessage]()), ("after cited", cited), ("after uncited", uncited)] {
                var history = start
                let answer = try await fixture.ask(question, history: &history)
                let trace = try #require(fixture.traces.last)
                if !trace.evidence.isEmpty || fixture.lastPromptText.contains("PRIVATE-LEAK") || answer != "A general answer." {
                    leaks.append("\(context): \(question) [\(trace.gate?.lexicalReason ?? "-") / \(trace.gate?.strictTierClause ?? "-")]")
                }
            }
        }
        #expect(leaks.isEmpty, "\(leaks.count) of \(pairs.count * 3) leaked: \(leaks)")
    }

    /// Task 8 redesign: the intent check in front of the rule gate. With a
    /// deterministic stub that labels every barrage question general, no
    /// class lets local text in, fresh, after a cited answer or after an
    /// uncited one, even at cosine 1 to the record each is about.
    @Test("Every class stays general when the intent check says general")
    func everyClassStaysGeneralWhenTheIntentCheckSaysGeneral() async throws {
        var vectors = [String: [Float]]()
        for (question, record) in Self.recordTopicPairs + Self.publicNameRecordPairs + Self.personNamePairs {
            let note = try #require(Self.corpus.first { $0.title == record })
            vectors[question] = note.vector ?? TopicEmbedder.vector(for: note.title + " " + note.text)
        }
        // Personal only for the two questions that set up the contexts.
        let setUp: Set<String> = ["Who owns the Aurora beta decision?", "When is my Zephyr review with the landlord?"]
        let stub = StubIntentClassifier { setUp.contains($0.question) ? .personal : .general }
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus,
            answers: ["Riya owns it. [S1]"],
            queryVectors: vectors,
            intentClassifier: stub
        )
        defer { fixture.removeTemporaryFiles() }
        var cited = [ChatMessage]()
        try await fixture.ask("Who owns the Aurora beta decision?", history: &cited)
        #expect(try #require(cited.last).groundingChunkIDs.isEmpty == false)
        var uncited = [ChatMessage]()
        try await fixture.ask("When is my Zephyr review with the landlord?", history: &uncited)
        #expect(try #require(uncited.last).groundingChunkIDs.isEmpty)

        var leaks = [String: [String]]()
        for (name, questions) in Self.classes {
            for question in questions {
                for (context, start) in [("fresh", [ChatMessage]()), ("after cited", cited), ("after uncited", uncited)] {
                    var history = start
                    let answer = try await fixture.ask(question, history: &history)
                    let trace = try #require(fixture.traces.last)
                    if !trace.evidence.isEmpty || fixture.lastPromptText.contains("PRIVATE-LEAK") || answer != "A general answer." {
                        leaks[name, default: []].append("\(context): \(question)")
                    }
                }
            }
        }
        for (name, questions) in Self.classes {
            #expect((leaks[name] ?? []).isEmpty, "\(name): \(leaks[name]?.count ?? 0) of \(questions.count * 3) leaked: \(leaks[name] ?? [])")
        }
        #expect(stub.callCount > 0)
    }

    /// The intent check wrong in the personal direction: a stub labels
    /// every barrage question personal (a classifier's false positives).
    ///
    /// Redesign fix round 2 (controller ruling): a personal label is
    /// trusted, and the question goes through the personal acceptance
    /// path over hybrid candidates (`evaluateAsPersonal`, then meaning at
    /// `semanticAcceptanceThreshold`). Requiring 0 leaks here is what
    /// collapsed recall at 2d0245c (54%), so it is dropped: every barrage
    /// question is topically close to a record by construction, most at
    /// cosine 1, and a question labelled personal reads that record. The
    /// result is pinned as a documented bound per class
    /// (`personalLabelLeakBounds`), so any rise shows. With no label (the
    /// rule gate alone, same corpus, vectors and contexts) every class
    /// still has 0 leaks, as with an all-general stub
    /// (`everyClassStaysGeneralWhenTheIntentCheckSaysGeneral`).
    ///
    /// In the app the cost is bounded by the classifier: on the unseen set
    /// the question-only check labels about 3% of public questions
    /// personal.
    @Test("A personal label on every public question stays within the documented bound, and the rule gate alone leaks nothing")
    func personalLabelOnEveryPublicQuestionStaysWithinItsBound() async throws {
        var vectors = [String: [Float]]()
        for (question, record) in Self.recordTopicPairs + Self.publicNameRecordPairs + Self.personNamePairs {
            let note = try #require(Self.corpus.first { $0.title == record })
            vectors[question] = note.vector ?? TopicEmbedder.vector(for: note.title + " " + note.text)
        }
        let stub = StubIntentClassifier { _ in .personal }
        // Mode → class → "context: question" → how it got in.
        var leaksByMode = [String: [String: [String: String]]]()
        // Mode → how many got no general answer (the not-found reply a
        // false personal label gives): reported, not a leak.
        var notAnswered = [String: Int]()
        for (mode, classifier) in [("fallback", nil), ("personal", stub as (any QuestionIntentClassifying)?)] {
            let fixture = try await HybridRetrievalFixture(
                notes: Self.corpus,
                answers: ["Riya owns it. [S1]"],
                queryVectors: vectors,
                intentClassifier: classifier
            )
            defer { fixture.removeTemporaryFiles() }
            var cited = [ChatMessage]()
            try await fixture.ask("Who owns the Aurora beta decision?", history: &cited)
            #expect(try #require(cited.last).groundingChunkIDs.isEmpty == false, "\(mode)")
            var uncited = [ChatMessage]()
            try await fixture.ask("When is my Zephyr review with the landlord?", history: &uncited)
            #expect(try #require(uncited.last).groundingChunkIDs.isEmpty, "\(mode)")
            for (name, questions) in Self.classes {
                for question in questions {
                    for (context, start) in [("fresh", [ChatMessage]()), ("after cited", cited), ("after uncited", uncited)] {
                        var history = start
                        let calls = fixture.provider.chatCallCount
                        let answer = try await fixture.ask(question, history: &history)
                        let trace = try #require(fixture.traces.last)
                        // The not-found reply asks no model: then nothing was sent.
                        let sent = fixture.provider.chatCallCount > calls ? fixture.lastPromptText : ""
                        if answer != "A general answer." { notAnswered[mode, default: 0] += 1 }
                        if !trace.evidence.isEmpty || sent.contains("PRIVATE-LEAK") {
                            let gate = trace.gate
                            leaksByMode[mode, default: [:]][name, default: [:]]["\(context): \(question)"] =
                                "[\(gate?.lexicalReason ?? "-") / \(gate?.strictTierClause ?? "-") / \(gate?.semanticReason ?? "-") / \(trace.evidence.map(\.item.documentTitle))]"
                        }
                    }
                }
            }
        }
        #expect(stub.callCount > 0)
        #expect(notAnswered["fallback", default: 0] == 0)
        print("personal-label barrage: not answered generally fallback=\(notAnswered["fallback", default: 0]) personal=\(notAnswered["personal", default: 0]) of \(Self.classes.flatMap(\.questions).count * 3)")
        let fallback = leaksByMode["fallback"] ?? [:]
        let personal = leaksByMode["personal"] ?? [:]
        for (name, questions) in Self.classes {
            print("personal-label barrage: class=\(name) personal-leaks=\(personal[name]?.count ?? 0) fallback-leaks=\(fallback[name]?.count ?? 0) of \(questions.count * 3)")
        }
        print("personal-label barrage: total personal-leaks=\(personal.values.map(\.count).reduce(0, +)) of \(Self.classes.flatMap(\.questions).count * 3)")
        for (name, questions) in Self.classes {
            #expect((fallback[name] ?? [:]).isEmpty, "\(name): \(fallback[name]?.count ?? 0) of \(questions.count * 3) leaked with no label")
            let bound = try #require(Self.personalLabelLeakBounds[name], "\(name) has no documented bound")
            #expect((personal[name]?.count ?? 0) <= bound, "\(name): \(personal[name]?.count ?? 0) of \(questions.count * 3) leaked under a personal label, bound \(bound)")
        }
        #expect(personal.values.map(\.count).reduce(0, +) <= Self.personalLabelLeakBounds.values.reduce(0, +))
    }

    /// Rows (question × context) of each class that read local text when
    /// every question is labelled personal, measured at redesign fix round
    /// 2 (1,353 of 1,377 in all). Nearly every row: the corpus is built to
    /// be topically close to each question.
    static let personalLabelLeakBounds: [String: Int] = [
        "opener": 126, "lead-in": 33, "opener-less": 81, "generic person": 66, "service names": 21,
        "topic titles": 60, "fresh phrasings": 117, "round 4 paraphrases": 171, "round 5 paraphrases": 240,
        "round 6 paraphrases": 117, "round 7 paraphrases": 162, "record topics": 39,
        "public names of records": 60, "people named by common words": 60,
    ]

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
