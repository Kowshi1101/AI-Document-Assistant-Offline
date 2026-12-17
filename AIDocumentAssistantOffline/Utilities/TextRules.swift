import Foundation

/// Text helpers shared by local search and answer grounding. Ported from the
/// FastAPI backend (`document_store.py` / `main.py`) so behavior matches.
nonisolated enum TextRules {
    /// Words that carry no subject meaning in a question. Kept out of both the
    /// full-text query and the evidence check, so "What is the floor color?"
    /// requires "floor" in the cited page and is not answered by a wall-color page.
    static let ignoredWords: Set<String> = [
        "a", "an", "and", "are", "about", "as", "at", "be", "by", "can", "could",
        "color", "colors", "colour", "colours", "describe", "did", "do", "does",
        "explain", "for", "from", "give", "has", "have", "how", "i", "in", "is",
        "it", "its", "me", "of", "on", "or", "please", "s", "say", "says", "tell",
        "that", "the", "there", "this", "time", "to", "was", "were", "what",
        "whats", "when", "where", "which", "who", "why", "will", "with", "would",
        "you",
    ]

    /// Lowercased word tokens (letters and digits), in order.
    static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Words that only finish "how …" ("How long does it take?"): the page
    /// says "8 minutes", not "long", so they must not be required as evidence.
    static let howWords: Set<String> = [
        "long", "many", "much", "far", "old", "big", "large", "often", "soon", "tall", "high", "deep", "fast",
    ]

    /// Meaningful question terms, de-duplicated, in order.
    static func subjectTerms(_ question: String) -> [String] {
        var seen = Set<String>()
        var previous = ""
        return tokens(question).filter { word in
            defer { previous = word }
            if previous == "how" && howWords.contains(word) { return false }
            return !ignoredWords.contains(word) && seen.insert(word).inserted
        }
    }

    /// Terms for the visible search box: subject terms, or every word when the
    /// query only contains ignored words (for example a search for "color").
    static func searchTerms(_ query: String) -> [String] {
        let terms = subjectTerms(query)
        if !terms.isEmpty { return terms }
        var seen = Set<String>()
        return tokens(query).filter { seen.insert($0).inserted }
    }

    /// Collapses whitespace and lowercases, for quote containment checks.
    static func normalise(_ text: String) -> String {
        collapseWhitespace(text).lowercased()
    }

    static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    static func isSummaryRequest(_ question: String) -> Bool {
        let lowered = question.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let phrases = [
            "summar", "overview", "key points", "main points", "brief", "tl;dr", "tldr",
            "what's in this", "whats in this", "what is in this", "what is this pdf",
            "what is this document", "what is this file", "what's this pdf", "what does this pdf contain",
        ]
        return phrases.contains { lowered.contains($0) }
    }

    /// Words that only ask for a summary or point at the whole PDF.
    static let summaryWords: Set<String> = [
        "summarize", "summarise", "summarized", "summarised", "summary", "summaries",
        "contain", "contains", "inside",
        "overview", "key", "main", "points", "point", "brief", "briefly", "tl", "dr",
        "tldr", "short", "quick", "document", "pdf", "file", "whole", "entire", "all",
        "page", "pages", "content", "contents", "provide", "write", "show",
        "book", "books", "novel", "ebook", "story",
    ]

    /// The topic of a summary request: "summary of round 1" gives ["round", "1"],
    /// "summarize this PDF" gives []. An empty topic means the whole PDF.
    static func summaryTopicTerms(_ question: String) -> [String] {
        subjectTerms(question).filter { !summaryWords.contains($0) }
    }

    /// Words that only ask for a topic summary ("character sketch of", "details about").
    static let topicWords: Set<String> = [
        "character", "characters", "sketch", "profile", "role", "roles", "details", "detail",
        "information", "info", "everything", "know", "full", "complete", "person", "story",
    ]

    /// Openings that ask about one topic rather than one fact.
    private static let topicLeadIns = [
        "tell me everything about ", "tell me more about ", "tell me about ", "tell about ",
        "what do you know about ", "what does the pdf say about ", "what does this pdf say about ",
        "what does the document say about ", "what does it say about ",
        "give me details about ", "give me details of ", "give me information about ",
        "information about ", "information on ", "details about ", "details of ",
        "describe ", "explain ", "character sketch of ", "character summary of ",
        "character of ", "profile of ", "about ",
    ]

    /// Words that start a fact question rather than a topic ("who is the hero?").
    private static let determiners: Set<String> = [
        "the", "this", "that", "these", "those", "his", "her", "its", "their", "my", "your", "our", "it", "he", "she", "they",
    ]

    /// The topic of a "tell me about X" question: "Who is Ravi?" gives ["ravi"],
    /// "Tell me about Streptococcus" gives ["streptococcus"], "Summary of round 1"
    /// gives ["round", "1"]. Returns nil for a fact question ("What is the floor
    /// color?", "What time does the shop open?") and for a whole-PDF summary.
    static func topicTerms(_ question: String) -> [String]? {
        if isSummaryRequest(question) {
            let terms = summaryTopicTerms(question).filter { !topicWords.contains($0) }
            return terms.isEmpty ? nil : terms
        }

        var text = normalise(question)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ?.!"))
        for polite in ["please ", "pls ", "can you ", "could you ", "kindly "] where text.hasPrefix(polite) {
            text.removeFirst(polite.count)
        }
        // "Who's Ned Stark?" is "Who is Ned Stark?".
        for (short, full) in [("who's ", "who is "), ("whos ", "who is "), ("who're ", "who are ")] where text.hasPrefix(short) {
            text = full + text.dropFirst(short.count)
        }

        var subject: String?
        if let leadIn = topicLeadIns.first(where: { text.hasPrefix($0) }) {
            subject = String(text.dropFirst(leadIn.count))
        } else if let leadIn = topicLeadIns.dropLast().first(where: { $0.count > 10 && text.contains(" " + $0) }),
                  let range = text.range(of: " " + leadIn) {
            // "Give me a character sketch of Ravi", "I want details about malaria".
            subject = String(text[range.upperBound...])
        } else if let leadIn = ["who is ", "who was ", "who are ", "who were ", "what is ", "what are ", "what's ", "whats "]
            .first(where: { text.hasPrefix($0) }) {
            let rest = String(text.dropFirst(leadIn.count))
            let words = tokens(rest)
            // "What is the floor color?" and "who is the hero?" are fact questions.
            guard let first = words.first, !determiners.contains(first) else { return nil }
            // "Who is Ravi's cousin?" asks one fact; "What is Ravi's character?" asks about Ravi.
            if let apostrophe = words.firstIndex(of: "s"), apostrophe > 0,
               words[(apostrophe + 1)...].contains(where: { !topicWords.contains($0) && !ignoredWords.contains($0) }) {
                return nil
            }
            if leadIn.hasPrefix("what") {
                let meaningful = words.filter { $0 != "a" && $0 != "an" }
                guard meaningful.count <= 4, !meaningful.contains(where: { ignoredWords.contains($0) && $0 != "s" }) else { return nil }
            }
            subject = rest
        }
        guard let subject else { return nil }
        let terms = subjectTerms(subject).filter { !topicWords.contains($0) && !summaryWords.contains($0) }
        return terms.isEmpty ? nil : terms
    }

    /// Words that only ask about a link ("friends", "related", "know each other").
    static let relationWords: Set<String> = [
        "link", "links", "linked", "relation", "relations", "relationship", "relationships", "related", "connection",
        "connected", "bond", "between", "each", "other", "know", "knew", "meet", "met", "friends", "friend",
        "enemies", "enemy", "lovers", "lover", "same", "person", "people", "married", "siblings", "brothers",
        "sisters", "cousins", "rivals", "any", "there", "characters", "character", "two", "both", "together", "ever",
    ]

    private static let relationPatterns = [
        #"(?:link|links|relation|relationship|relationships|connection|bond)s? (?:between|of) (.+?) (?:and|with|&) (.+)"#,
        #"how (?:is|was) (.+?) (?:related|connected|linked) (?:to|with) (.+)"#,
        #"how (?:are|were|do|did) (.+?) (?:and|&) (.+?) (?:related|connected|linked|know each other|meet|met)\b"#,
        #"^(?:are|were|is|was|do|did|have|had) (.+?) (?:and|&) (.+?) (?:ever )?(?:friends|enemies|lovers|related|connected|linked|the same|same person|know each other|meet|met|married|siblings|brothers|sisters|cousins|rivals)\b"#,
        #"^(?:is|was) (.+?) (?:the same (?:person )?as|related to|connected to|linked to|married to|friends with|the enemy of) (.+)"#,
        #"^(.+?) (?:and|&) (.+?) (?:relationship|relation|link|connection)$"#,
    ]

    /// The two sides of "Is there any link between Ravi and Meena?": (["ravi"], ["meena"]).
    static func relationshipPair(_ question: String) -> (first: [String], second: [String])? {
        var text = normalise(question)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ?.!"))
        for polite in ["please ", "can you tell me ", "tell me ", "is there any ", "is there a ", "what is the ", "what's the ", "whats the "]
        where text.hasPrefix(polite) {
            text.removeFirst(polite.count)
        }
        for pattern in relationPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let firstRange = Range(match.range(at: 1), in: text),
                  let secondRange = Range(match.range(at: 2), in: text) else { continue }
            let clean: (Substring) -> [String] = { side in
                subjectTerms(String(side)).filter { !relationWords.contains($0) && !topicWords.contains($0) && !summaryWords.contains($0) }
            }
            let first = clean(text[firstRange])
            let second = clean(text[secondRange])
            if !first.isEmpty && !second.isEmpty && first != second { return (first, second) }
        }
        return nil
    }

    private static let authorWords: Set<String> = [
        "author", "authors", "writer", "writers", "wrote", "written", "authored", "novelist",
    ]

    /// Words that only point at the book itself ("this book", "the pdf", "its name").
    private static let bookInfoWords: Set<String> = [
        "book", "books", "pdf", "document", "file", "novel", "story", "series", "text", "ebook", "volume", "saga",
        "work", "name", "title", "titled", "called", "real", "original", "actual", "full", "publisher", "publishers",
        "published", "publication", "release", "released", "year", "first", "edition", "copyright", "whose", "by",
        "behind", "creator", "created", "s",
    ]

    /// "Who is the author?", "Who wrote this book?", "What is the name of this
    /// book?", "When was it published?". Extra words ("Who wrote Game of
    /// Thrones?" → ["game", "thrones"]) must be on the title page to count.
    static func bookInfoRequest(_ question: String) -> (kind: BookInfoKind, extraTerms: [String])? {
        let words = Set(tokens(question.replacingOccurrences(of: "\u{2019}", with: "'")))
        let bookNouns: Set<String> = ["book", "books", "pdf", "novel", "document", "file", "series", "ebook", "story"]
        let kind: BookInfoKind
        if (words.contains("when") || words.contains("year"))
            && !words.isDisjoint(with: ["published", "publication", "released", "release", "written", "wrote", "copyright"]) {
            kind = .year
        } else if !words.isDisjoint(with: authorWords) || (words.contains("who") && !words.isDisjoint(with: ["creator", "created"]) && !words.isDisjoint(with: bookNouns)) {
            kind = .author
        } else if words.contains("publisher") || words.contains("publishers")
                    || (words.contains("published") && (words.contains("who") || words.contains("which"))) {
            kind = .publisher
        } else if words.contains("title") || words.contains("titled")
                    || (!words.isDisjoint(with: ["name", "called"]) && !words.isDisjoint(with: bookNouns))
                    || (words.contains("book") && !words.isDisjoint(with: ["which", "what"]) && words.count <= 5) {
            kind = .title
        } else {
            return nil
        }
        let extra = subjectTerms(question).filter { !authorWords.contains($0) && !bookInfoWords.contains($0) }
        return (kind, extra)
    }

    /// "What questions can I ask?", "important questions", "quiz me".
    static func isPracticeQuestionRequest(_ question: String) -> Bool {
        let lowered = normalise(question).replacingOccurrences(of: "\u{2019}", with: "'")
        let phrases = [
            "important questions", "practice questions", "exam questions", "possible questions", "expected questions",
            "questions can i ask", "questions should i ask", "questions i can ask", "questions to ask", "questions may come",
            "questions will come", "question paper", "make questions", "make some questions", "generate questions",
            "create questions", "give me questions", "give questions", "questions from this", "questions on this",
            "questions about this", "what questions", "which questions", "quiz me", "test me", "ask me questions",
        ]
        return phrases.contains { lowered.contains($0) }
    }

    private static let commonCapitalized: Set<String> = [
        "The", "This", "That", "These", "Those", "They", "There", "Then", "When", "What", "Where", "Which", "While",
        "Page", "Chapter", "Figure", "Fig", "Table", "Section", "Part", "Unit", "Lesson", "Note", "See", "And", "But",
        "January", "February", "March", "April", "May", "June", "July", "August", "September", "October",
        "November", "December", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
        "Mr", "Mrs", "Ms", "Dr", "Sir", "Madam", "God", "English", "Yes", "No", "Oh",
    ]

    private static let commonLongWords: Set<String> = [
        "because", "before", "should", "through", "between", "without", "another", "people", "little", "always",
        "however", "although", "different", "something", "nothing", "everything", "around", "against", "during",
        "whether", "therefore", "example", "important", "following", "called", "number", "within", "become",
        "became", "others", "itself", "himself", "herself", "themselves", "really", "thought", "looked", "turned",
        "inside", "outside", "toward", "towards", "almost", "enough", "rather", "across", "behind", "beyond",
        "except", "further", "perhaps", "already", "usually", "whose", "should", "would", "could", "things",
        "become", "chapter", "section", "figure", "answer", "question", "questions", "answers", "page",
    ]

    /// The names or terms a PDF mentions most: words capitalized mid-sentence
    /// ("Ravi", "Kalur"), or else its most repeated long words ("bacteria").
    static func mainSubjects(_ pageTexts: [String], count: Int = 4) -> [String] {
        var names: [String: Int] = [:]
        let regex = try? NSRegularExpression(pattern: #"(?<=[a-z,;:] )[A-Z][a-z]{2,}"#)
        for text in pageTexts {
            let clean = collapseWhitespace(text)
            regex?.enumerateMatches(in: clean, range: NSRange(clean.startIndex..., in: clean)) { match, _, _ in
                guard let match, let range = Range(match.range, in: clean) else { return }
                let word = String(clean[range])
                if !commonCapitalized.contains(word) { names[word, default: 0] += 1 }
            }
        }
        let topNames = names.filter { $0.value >= 2 }.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
        if topNames.count >= 2 { return topNames.prefix(count).map(\.key) }

        var words: [String: Int] = [:]
        for text in pageTexts {
            for word in tokens(text) where word.count >= 6 && !commonLongWords.contains(word) && !word.allSatisfy(\.isNumber) {
                words[word, default: 0] += 1
            }
        }
        return words.filter { $0.value >= 3 }
            .sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
            .prefix(count).map(\.key)
    }

    /// "a", "a and b", "a, b and c".
    static func naturalList(_ items: [String], joiner: String = "and") -> String {
        guard items.count > 1, let last = items.last else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " \(joiner) " + last
    }

    /// Terms a page must contain before it can back an answer: the question's
    /// subject terms, or a summary's topic terms (none for a whole-PDF summary).
    static func evidenceTerms(_ question: String, isSummary: Bool) -> [String] {
        isSummary ? summaryTopicTerms(question) : subjectTerms(question)
    }

    /// True when every term appears in the page text as a word or word prefix,
    /// matching the FTS5 prefix search. Numbers must match a whole number, so
    /// "round 1" is not satisfied by "10" or "2021".
    static func pageContainsAllTerms(_ pageText: String, terms: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        let words = Set(tokens(pageText))
        return terms.allSatisfy { term in
            if term.allSatisfy(\.isNumber) { return words.contains(term) }
            return words.contains { isForm($0, of: term) }
        }
    }

    /// Endings that keep a word's meaning: "shop" → "shops", "close" → "closing".
    private static let wordEndings: Set<String> = [
        "", "s", "es", "ed", "d", "ing", "er", "ers", "est", "ly", "al", "ion", "ions", "ies", "ied", "y",
        "ment", "ments", "ness", "ful", "ic", "ical", "ist", "ists", "ism", "n", "en",
    ]

    /// True when `word` is `term` or a simple form of it. "authority" is not a
    /// form of "author", so a question about the author does not match it.
    static func isForm(_ word: String, of term: String) -> Bool {
        if word == term { return true }
        if word.hasPrefix(term) { return wordEndings.contains(String(word.dropFirst(term.count))) }
        // "close" → "closing", "city" → "cities".
        if term.count > 3, let last = term.last, last == "e" || last == "y" {
            let stem = term.dropLast()
            if word.hasPrefix(stem) { return wordEndings.contains(String(word.dropFirst(stem.count))) }
        }
        return false
    }

    /// FTS5 MATCH expression with prefix terms, e.g. `"floor"* AND "gray"*`.
    static func ftsMatchQuery(_ query: String, requireAll: Bool) -> String {
        let terms = searchTerms(query)
        guard !terms.isEmpty else { return "" }
        return terms.map { "\"\($0)\"*" }.joined(separator: requireAll ? " AND " : " OR ")
    }

    /// A short window of text around the first query term.
    static func excerpt(_ text: String, query: String, width: Int = 280) -> String {
        let clean = collapseWhitespace(text)
        guard !clean.isEmpty else { return "" }
        let positions = searchTerms(query).compactMap { term -> Int? in
            guard let range = clean.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
            return clean.distance(from: clean.startIndex, to: range.lowerBound)
        }
        let position = positions.min() ?? 0
        let start = max(0, position - 90)
        let end = min(clean.count, start + width)
        let startIndex = clean.index(clean.startIndex, offsetBy: start)
        let endIndex = clean.index(clean.startIndex, offsetBy: end)
        var result = String(clean[startIndex..<endIndex])
        if start > 0 { result = "…" + result }
        if end < clean.count { result += "…" }
        return result
    }

    /// Splits page text into sentences using the system tokenizer.
    static func sentences(_ text: String) -> [String] {
        let clean = collapseWhitespace(text)
        var result: [String] = []
        clean.enumerateSubstrings(in: clean.startIndex..<clean.endIndex, options: .bySentences) { substring, _, _, _ in
            if let sentence = substring?.trimmingCharacters(in: .whitespacesAndNewlines), !sentence.isEmpty {
                result.append(sentence)
            }
        }
        return result.isEmpty && !clean.isEmpty ? [clean] : result
    }
}
