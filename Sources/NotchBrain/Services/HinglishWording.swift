import Foundation

/// Romanised Hindi ("Hinglish") question words, pronouns, possessives,
/// particles and past-tense verbs read as their English equivalents, in
/// English word order, so the wording rules (`QuestionForm`,
/// `EvidenceAcceptancePolicy.isPersonal`, `LocalAnchor`) judge a Hinglish
/// question the way they judge its English translation:
///
/// - "mera passport kahan hai" reads as "where is my passport" (personal);
/// - "dentist appointment kab hai" reads as "when is dentist appointment";
/// - "Riya ne mujhe kya bheja" reads as "what Riya sent me" (personal);
/// - "Kubernetes kya hai" reads as "what is Kubernetes" (a definition, so
///   general knowledge, exactly like the English);
/// - "Kubernetes ke baare mein batao" reads as "tell me about Kubernetes".
///
/// Only words that are not also common English words or names are mapped
/// ("the", "me", "do", "mile", "Diya", "Kia" stay as typed), and a question
/// without any Hinglish word comes back unchanged.
///
/// A Hinglish word that is also an English word or a name ("maine" and
/// Maine, "mere", "kal" and Kal Penn, "manga", "pe", `ambiguousWords`) is
/// read as Hinglish only when the question holds another Hinglish word that
/// is not ambiguous ("hai", "kya", "ne", "mujhe", …), and never when it was
/// typed with a capital inside the sentence: "What is the capital of
/// Maine?", "Is it a mere coincidence?" and "Who is Kal Penn?" stay English.
enum HinglishWording {
    /// `tokens` (as `SourceVocabulary.normalize` gives them) with Hinglish
    /// words in English, reordered when the question word or the request
    /// comes after its subject, as Hindi puts it.
    ///
    /// - Parameter typedAsNames: Words typed with a capital inside the
    ///   sentence (`QuestionForm.ProperNoun`, not sentence-initial): never
    ///   read as Hinglish.
    static func englishTokens(_ tokens: [String], typedAsNames: Set<String> = []) -> [String] {
        // A Hinglish reading needs one word that can only be Hinglish.
        let hasMarker = tokens.contains { isHinglish($0) && !ambiguousWords.contains($0) && !typedAsNames.contains($0) }
        guard hasMarker else { return tokens }
        func readsAsHinglish(_ token: String) -> Bool { !typedAsNames.contains(token) }
        var mapped = [String]()
        var objectPronoun: Int?
        var request: Range<Int>?
        var index = 0
        while index < tokens.count {
            if let (length, words) = phrase(at: index, in: tokens),
               tokens[index..<(index + length)].allSatisfy(readsAsHinglish) {
                mapped += words
                index += length
                continue
            }
            let token = tokens[index]
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            if !readsAsHinglish(token) {
                mapped.append(token)
            } else if token == "kaha" || token == "kahaa" {
                // "kaha hai" asks where; "Riya ne kya kaha" is "said".
                mapped.append(next.map(copulas.keys.contains) == true ? "where" : "said")
            } else if token == "kal" {
                // "kal kya hua tha" is yesterday; "kal kya hai" tomorrow.
                let isPast = tokens.contains { ["tha", "thi", "thhe"].contains($0) || (words[$0].map { pastVerbs.contains($0.last ?? "") } ?? false) }
                mapped.append(isPast ? "yesterday" : "tomorrow")
            } else if let words = requests[token] {
                request = mapped.count..<(mapped.count + words.count)
                mapped += words
            } else if let word = objectPronouns[token] {
                objectPronoun = mapped.count
                mapped.append(word)
            } else if let words = words[token] {
                mapped += words
            } else {
                mapped.append(token)
            }
            index += 1
        }
        return reordered(mapped, objectPronoun: objectPronoun, request: request)
    }

    /// Whether `token` is one of the Hinglish words this reads.
    static func isHinglish(_ token: String) -> Bool {
        words[token] != nil || requests[token] != nil || objectPronouns[token] != nil
            || ["kaha", "kahaa", "kal"].contains(token) || phraseStarts.contains(token)
    }

    // MARK: Order

    /// - "Kubernetes about tell me" → "tell me about Kubernetes": a request
    ///   at the end opens the question.
    /// - "Riya me what sent" → "what Riya sent me": an object pronoun
    ///   follows the past verb it is the object of, and the question word
    ///   opens the question, with a lone copula after it ("when is …").
    private static func reordered(_ input: [String], objectPronoun: Int?, request: Range<Int>?) -> [String] {
        var tokens = input
        if let request {
            let verb = Array(tokens[request])
            var before = Array(tokens[..<request.lowerBound])
            let after = Array(tokens[request.upperBound...])
            var lead = [String]()
            if objectPronoun == 0, before.first == "me" || before.first == "us" { lead.append(before.removeFirst()) }
            if before.isEmpty {
                // "batao Kubernetes kya hai": "tell me what Kubernetes is"
                // asks what Kubernetes is.
                let rest = questionOrder(after)
                return rest.first.map(questionWords.contains) == true ? rest : verb + rest
            }
            if after.isEmpty {
                // "Kubernetes ke baare mein batao": "tell me about Kubernetes".
                if before.last == "about" { before = ["about"] + before.dropLast() }
                return verb + (verb.last == "me" ? [] : lead) + before
            }
        }
        if let pronoun = objectPronoun,
           let verb = tokens.indices.first(where: { $0 > pronoun && pastVerbs.contains(tokens[$0]) }) {
            let word = tokens.remove(at: pronoun)
            tokens.insert(word, at: verb)
        }
        return questionOrder(tokens)
    }

    /// "dentist appointment when is" → "when is dentist appointment".
    private static func questionOrder(_ tokens: [String]) -> [String] {
        guard let first = tokens.first, !questionWords.contains(first), !auxiliaries.contains(first),
              let wh = tokens.firstIndex(where: questionWords.contains) else { return tokens }
        var question = [tokens[wh]]
        var rest = Array(tokens[(wh + 1)...])
        if tokens[wh] == "how", rest.first == "much" {
            question.append("much")
            rest.removeFirst()
        }
        let before = Array(tokens[..<wh])
        // "when is", "where was": a lone copula goes with the question word.
        if rest.count == 1, ["is", "are", "was", "were"].contains(rest[0]) {
            return question + rest + before
        }
        // "how Kubernetes works is" → "how Kubernetes works".
        if rest.count > 1, let last = rest.last, ["is", "are"].contains(last) { rest.removeLast() }
        return question + before + rest
    }

    private static let questionWords: Set<String> = ["what", "when", "where", "who", "whom", "why", "how", "which"]

    /// Hinglish words that are also English words or names: read as Hinglish
    /// only next to a word that can only be Hinglish.
    static let ambiguousWords: Set<String> = [
        "maine", "mere", "kal", "manga", "bole", "gaya", "pe", "bata", "kiya", "mene", "kaha", "kahaa",
        "kon", "ki", "ka", "se", "toh", "mein", "hua", "saal", "raat", "kise", "diye", "boli",
    ]

    private static let auxiliaries: Set<String> = [
        "did", "does", "do", "is", "are", "was", "were", "has", "have", "will", "can", "tell", "explain",
    ]

    private static let pastVerbs: Set<String> = [
        "sent", "told", "said", "wrote", "gave", "asked", "got", "did", "called", "paid", "came", "shared",
        "happened", "went",
    ]

    // MARK: Vocabulary

    private static let copulas: [String: [String]] = [
        "hai": ["is"], "hain": ["are"], "tha": ["was"], "thi": ["was"], "thhe": ["were"],
        "hoga": ["will"], "hogi": ["will"], "honge": ["will"],
    ]

    /// The user as the object: "mujhe" → "me".
    private static let objectPronouns: [String: String] = [
        "mujhe": "me", "mujhko": "me", "mujhse": "me", "muje": "me", "mjhe": "me",
        "hume": "us", "humein": "us", "hamein": "us", "humko": "us", "hamko": "us", "humse": "us", "hamse": "us",
    ]

    /// Requests to the assistant.
    private static let requests: [String: [String]] = [
        "batao": ["tell", "me"], "bataiye": ["tell", "me"], "btao": ["tell", "me"], "bata": ["tell", "me"],
        "samjhao": ["explain"], "samjhaiye": ["explain"], "sikhao": ["teach", "me"], "likho": ["write"],
        "dikhao": ["show", "me"], "dhundo": ["find"], "dhoondo": ["find"],
    ]

    /// One Hinglish word → its English words.
    private static let words: [String: [String]] = copulas.merging([
        // Possessives of the user.
        "mera": ["my"], "meri": ["my"], "mere": ["my"], "mero": ["my"],
        "apna": ["my"], "apni": ["my"], "apne": ["my"],
        "hamara": ["our"], "hamari": ["our"], "hamare": ["our"],
        "humara": ["our"], "humari": ["our"], "humare": ["our"],
        // The user as the doer of a past action: "I did".
        "maine": ["i", "did"], "mene": ["i", "did"], "humne": ["we", "did"], "hamne": ["we", "did"],
        // Question words.
        "kab": ["when"], "kahan": ["where"], "kahaan": ["where"], "kidhar": ["where"],
        "kya": ["what"], "kyun": ["why"], "kyon": ["why"], "kyu": ["why"],
        "kaise": ["how"], "kese": ["how"], "kaisa": ["how"], "kaisi": ["how"],
        "kaun": ["who"], "kon": ["who"], "kisne": ["who"], "kisko": ["whom"], "kise": ["whom"],
        "kaunsa": ["which"], "kaunsi": ["which"], "konsa": ["which"], "konsi": ["which"],
        "kitna": ["how", "much"], "kitni": ["how", "much"], "kitne": ["how", "much"],
        // Particles.
        "ka": ["of"], "ki": ["of"], "ke": ["of"], "ko": ["to"], "se": ["from"], "mein": ["in"],
        "pe": ["on"], "aur": ["and"], "bhi": ["also"], "nahi": ["not"], "nahin": ["not"], "toh": ["so"],
        "ne": [], "wala": [], "wali": [], "wale": [], "karo": [], "kro": [], "kijiye": [],
        "karna": [], "karni": [], "karne": [], "chahiye": ["should"],
        // Past tense.
        "bheja": ["sent"], "bheji": ["sent"], "bheje": ["sent"],
        "bataya": ["told"], "batayi": ["told"], "bataye": ["told"],
        "bola": ["said"], "boli": ["said"], "bole": ["said"],
        "likha": ["wrote"], "likhi": ["wrote"], "diye": ["gave"],
        "manga": ["asked"], "maanga": ["asked"], "pucha": ["asked"], "poocha": ["asked"],
        "kiya": ["did"], "kiye": ["did"], "hua": ["happened"], "hui": ["happened"],
        "aaya": ["came"], "aayi": ["came"], "aaye": ["came"],
        "gaya": ["went"], "gayi": ["went"], "gaye": ["went"],
        // Time. "kal" is yesterday or tomorrow by tense (`englishTokens`).
        "aaj": ["today"], "pichle": ["last"], "pichhle": ["last"], "agle": ["next"],
        "hafte": ["week"], "hafta": ["week"], "mahine": ["month"], "mahina": ["month"], "saal": ["year"],
        "subah": ["morning"], "shaam": ["evening"], "raat": ["night"],
    ]) { hinglish, _ in hinglish }

    /// Multi-word Hinglish phrases: "ke baare mein" → "about", "kaam karta
    /// hai" → "works".
    private static let phrases: [([String], [String])] = [
        (["ke", "baare", "mein"], ["about"]), (["ke", "bare", "mein"], ["about"]),
        (["ke", "baare", "me"], ["about"]), (["ke", "bare", "me"], ["about"]),
        (["kaam", "karta", "hai"], ["works"]), (["kaam", "karti", "hai"], ["works"]),
        (["kaam", "karte", "hain"], ["work"]), (["kaam", "karta"], ["works"]), (["kaam", "karti"], ["works"]),
        (["kya", "hota", "hai"], ["what", "is"]), (["kya", "hoti", "hai"], ["what", "is"]),
        (["kya", "hote", "hain"], ["what", "are"]),
    ]

    private static let phraseStarts: Set<String> = Set(phrases.map { $0.0[0] })

    private static func phrase(at index: Int, in tokens: [String]) -> (Int, [String])? {
        for (words, english) in phrases where index + words.count <= tokens.count
            && Array(tokens[index..<(index + words.count)]) == words {
            return (words.count, english)
        }
        return nil
    }
}
