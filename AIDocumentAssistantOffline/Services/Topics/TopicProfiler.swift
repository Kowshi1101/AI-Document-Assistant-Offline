import Foundation

/// Answers "Who is Ravi?" or "Tell me about Streptococcus" with a summary
/// grouped under headings, instead of one sentence:
///
/// 1. find every sentence in the PDF that mentions the topic, with the two
///    sentences after it (so "He is her cousin." is kept);
/// 2. hand them to the on-device model in small batches that fit its context;
/// 3. keep a fact only if its quote is in the stored page and its words come
///    from that passage;
/// 4. group the checked facts under headings, with page numbers.
///
/// Without the model, keyword rules sort the mention sentences instead.
nonisolated struct TopicProfiler: Sendable {
    let store: LocalDocumentStore
    /// nil when the on-device model is not available.
    let engine: (any TopicFactGenerating)?

    /// Most mention passages read for one answer, spread through the PDF.
    static let maxSnippets = 40
    /// Characters of passage text per model call (Apple's model has 4,096 tokens).
    static let batchCharacters = 4_500
    /// Most model calls for facts (each takes a few seconds on the iPhone).
    static let maxBatches = 5
    static let maxFactsPerHeading = 5
    static let maxSnippetCharacters = 700

    /// One mention: the sentence with the topic, the sentence before it (who
    /// "he" is) and up to two sentences after it ("He is her cousin.").
    struct Snippet: Sendable {
        let page: PageMatch
        let sentences: [String]
        let mentionIndex: Int
        var text: String { sentences.joined(separator: " ") }
        var mention: String { sentences[mentionIndex] }
    }

    struct Profile: Sendable {
        let answer: GroundedAnswer
        let usedModel: Bool
    }

    // MARK: Building the answer

    func profile(terms: [String], documentFilename: String, progress: (@Sendable (String) -> Void)? = nil) async throws -> Profile? {
        let pages = try await store.search(terms.joined(separator: " "), filename: documentFilename, limit: 20_000, requireAll: true)
            .filter { TextRules.pageContainsAllTerms($0.text, terms: terms) }
            .sorted { $0.pageNumber < $1.pageNumber }
        let mentions = Self.snippets(pages, terms: terms)
        guard !mentions.isEmpty else { return nil }

        let name = Self.displayName(terms, in: mentions)
        let selected = Self.spread(mentions, count: Self.maxSnippets)
        let batches = Self.batches(selected)

        var facts: [VerifiedTopicFact] = []
        var kinds: [String] = []
        var usedModel = false
        for (index, batch) in batches.enumerated() {
            try Task.checkCancellation()
            progress?(batches.count == 1 ? "Reading about \(name)…" : "Reading about \(name): part \(index + 1) of \(batches.count)…")
            var batchFacts: [VerifiedTopicFact] = []
            if let engine {
                do {
                    let draft = try await engine.facts(topic: name, passages: Self.passages(batch))
                    batchFacts = Self.verify(draft, batch: batch, topic: name)
                    if !batchFacts.isEmpty {
                        usedModel = true
                        kinds.append(draft.kind)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Context, guardrail or other model errors: use the rules for this batch.
                }
            }
            let ruleFacts = Self.extractiveFacts(batch, terms: terms)
            if batchFacts.isEmpty {
                batchFacts = ruleFacts
            } else {
                // The model can miss a fact the keyword rules catch ("cousin",
                // "hero"); add those sentences when no model fact quotes them.
                let quoted = Set(batchFacts.map { TextRules.normalise($0.citation.quote) })
                batchFacts += ruleFacts.filter { $0.category != .other && !quoted.contains(TextRules.normalise($0.citation.quote)) }
            }
            facts.append(contentsOf: batchFacts)
        }

        let grouped = Self.grouped(facts)
        guard !grouped.isEmpty else { return nil }
        let kind = Self.commonKind(kinds)

        var overview = ""
        if let engine, usedModel, grouped.count >= 2 {
            progress?("Writing the summary of \(name)…")
            let factLines = grouped.map(\.fact)
            if let text = try? await engine.overview(topic: name, kind: kind, facts: factLines) {
                let clean = TextRules.collapseWhitespace(text)
                if Self.isSupported(clean, by: (factLines + [name, kind]).joined(separator: " "), threshold: 0.75) {
                    overview = clean
                }
            }
        }

        let answer = Self.render(name: name, kind: kind, overview: overview, facts: grouped, read: selected, total: mentions.count)
        return Profile(answer: answer, usedModel: usedModel)
    }

    // MARK: Finding mentions

    /// Mention passages in page order. A sentence mentions the topic when it
    /// has every term, or for a name of several words ("Ravi Kumar") any of
    /// them, on a page that has them all. Numbers must always match ("round 1").
    static func snippets(_ pages: [PageMatch], terms: [String]) -> [Snippet] {
        let hasNumber = terms.contains { $0.allSatisfy(\.isNumber) }
        var result: [Snippet] = []
        for page in pages {
            let sentences = TextRules.sentences(page.text)
            var next = 0
            for (index, sentence) in sentences.enumerated() where index >= next {
                let mentions = hasNumber
                    ? TextRules.pageContainsAllTerms(sentence, terms: terms)
                    : terms.contains { TextRules.pageContainsAllTerms(sentence, terms: [$0]) }
                guard mentions else { continue }
                let start = max(next, index - 1)
                var window: [String] = []
                var length = 0
                for candidate in sentences[start..<min(index + 3, sentences.count)] {
                    if window.count > index - start && length + candidate.count > maxSnippetCharacters { break }
                    window.append(candidate)
                    length += candidate.count + 1
                }
                result.append(Snippet(page: page, sentences: window, mentionIndex: index - start))
                next = start + window.count
            }
        }
        return result
    }

    /// Mentions packed into model-sized batches, at most `maxBatches`.
    static func batches(_ snippets: [Snippet]) -> [[Snippet]] {
        var batches: [[Snippet]] = []
        var current: [Snippet] = []
        var size = 0
        for snippet in snippets {
            if !current.isEmpty && size + snippet.text.count > batchCharacters {
                batches.append(current)
                current = []
                size = 0
            }
            current.append(snippet)
            size += snippet.text.count
        }
        if !current.isEmpty { batches.append(current) }
        return spread(batches, count: maxBatches)
    }

    static func passages(_ batch: [Snippet]) -> [EvidencePassage] {
        batch.enumerated().map { EvidencePassage(source: $0.offset + 1, match: $0.element.page, prompt: $0.element.text) }
    }

    /// Up to `count` items spread evenly, first and last included.
    static func spread<T>(_ items: [T], count: Int) -> [T] {
        guard items.count > count, count > 1 else { return Array(items.prefix(max(count, 1))) }
        let step = Double(items.count - 1) / Double(count - 1)
        return (0..<count).map { items[Int((Double($0) * step).rounded())] }
    }

    /// The topic as the PDF writes it ("ravi" → "Ravi").
    static func displayName(_ terms: [String], in snippets: [Snippet]) -> String {
        terms.map { term in
            var prefixMatch: String?
            for snippet in snippets {
                for word in snippet.text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                    let lowered = word.lowercased()
                    if lowered == term { return String(word) }
                    if prefixMatch == nil && lowered.hasPrefix(term) { prefixMatch = String(word) }
                }
            }
            return prefixMatch ?? term.capitalized
        }
        .joined(separator: " ")
    }

    // MARK: Checking facts

    /// Keeps a drafted fact only when its quote is in one of the batch's
    /// passages and, except for the hero/villain judgement, the fact's own
    /// words come from that passage.
    static func verify(_ draft: TopicFactDraft, batch: [Snippet], topic: String) -> [VerifiedTopicFact] {
        var result: [VerifiedTopicFact] = []
        for fact in draft.facts {
            let text = cleanedFact(fact.fact)
            guard !text.isEmpty else { continue }
            // Prefer the passage the model named; models sometimes misnumber.
            let named = batch.indices.contains(fact.source - 1) ? [batch[fact.source - 1]] : []
            var found: (Snippet, String)?
            for snippet in named + batch {
                if let quote = AnswerValidator.verifiedQuote(fact.quote, in: snippet.text) {
                    found = (snippet, fullSentence(for: quote, in: snippet))
                    break
                }
            }
            guard let (snippet, quote) = found else { continue }
            if fact.category != .role && !isSupported(text, by: snippet.text + " " + topic, threshold: 0.6) { continue }
            let citation = Citation(filename: snippet.page.filename, pageNumber: snippet.page.pageNumber, quote: quote)
            result.append(VerifiedTopicFact(category: fact.category, fact: text, citation: citation))
        }
        return result
    }

    /// A very short quote ("Ravi") is replaced by the whole sentence holding it.
    static func fullSentence(for quote: String, in snippet: Snippet) -> String {
        guard TextRules.tokens(quote).count < 4 else { return quote }
        let needle = TextRules.normalise(quote)
        return snippet.sentences.first { TextRules.normalise($0).contains(needle) } ?? quote
    }

    private static let fillerWords: Set<String> = [
        "he", "she", "him", "her", "his", "hers", "they", "them", "their", "who", "which", "also",
        "had", "been", "being", "not", "no", "but", "very", "one", "into", "than", "then", "so",
    ]

    /// True when at least `threshold` of the text's meaningful words (or their
    /// stems: "treated"/"treatment") appear in the evidence.
    static func isSupported(_ text: String, by evidence: String, threshold: Double) -> Bool {
        let words = TextRules.tokens(text).filter { !TextRules.ignoredWords.contains($0) && !fillerWords.contains($0) }
        guard !words.isEmpty else { return false }
        let evidenceWords = Set(TextRules.tokens(evidence))
        let found = words.filter { word in
            evidenceWords.contains(word) || evidenceWords.contains { sharesStem($0, word) }
        }
        return Double(found.count) / Double(words.count) >= threshold
    }

    static func sharesStem(_ a: String, _ b: String) -> Bool {
        let length = min(5, a.count, b.count)
        guard length >= 4 else { return a == b }
        return a.prefix(length) == b.prefix(length)
    }

    static func cleanedFact(_ fact: String) -> String {
        var text = TextRules.collapseWhitespace(fact).trimmingCharacters(in: CharacterSet(charactersIn: " .•-–"))
        if text.count > 200 {
            text = String(text.prefix(200))
            if let space = text.lastIndex(of: " ") { text = String(text[..<space]) }
            text += "…"
        }
        guard let first = text.first else { return "" }
        return first.uppercased() + text.dropFirst()
    }

    // MARK: Without the model

    private static let keywords: [(TopicFactCategory, Set<String>)] = [
        (.role, ["hero", "heroine", "villain", "villains", "protagonist", "antagonist"]),
        (.work, [
            "work", "works", "worked", "working", "job", "farmer", "doctor", "teacher", "owner", "owns", "runs",
            "manager", "servant", "king", "queen", "soldier", "officer", "merchant", "employed", "business",
        ]),
        (.relationships, [
            "cousin", "cousins", "brother", "brothers", "sister", "sisters", "father", "mother", "son", "daughter",
            "wife", "husband", "uncle", "aunt", "friend", "friends", "married", "marry", "grandfather", "grandmother",
            "nephew", "niece", "enemy", "enemies", "rival", "family", "parents", "child", "children", "lover",
        ]),
        (.treatment, [
            "treat", "treated", "treating", "treatment", "treatments", "therapy", "prescribe", "prescribed",
            "prescription", "dose", "doses", "dosage", "mg", "antibiotic", "antibiotics", "drug", "drugs", "medicine",
            "medicines", "medication", "tablet", "tablets", "cure", "cured", "injection", "vaccine",
        ]),
        (.symptoms, [
            "symptom", "symptoms", "sign", "signs", "fever", "pain", "cough", "rash", "swelling", "swollen", "fatigue",
            "vomiting", "diarrhea", "diarrhoea", "headache", "sore", "inflammation", "itching", "bleeding",
        ]),
        (.prevention, ["prevent", "prevents", "prevented", "prevention", "avoid", "hygiene", "vaccination"]),
        (.effects, [
            "cause", "causes", "caused", "causing", "leads", "infects", "infect", "infection", "infections",
            "spread", "spreads", "transmitted", "damage", "damages", "disease", "diseases",
        ]),
        (.traits, [
            "kind", "brave", "cruel", "greedy", "honest", "clever", "wise", "angry", "gentle", "proud", "selfish",
            "loyal", "generous", "cunning", "lazy", "shy", "jealous", "caring",
        ]),
    ]

    /// Sorts a sentence under a heading using fixed keyword lists.
    static func classify(_ sentence: String, terms: [String]) -> TopicFactCategory {
        let lowered = TextRules.normalise(sentence)
        for term in terms where !term.allSatisfy(\.isNumber) {
            let pattern = "\\b\(NSRegularExpression.escapedPattern(for: term))\\w*(\\s+(is|was|are|were)\\s+(a|an|the|one)\\b|,\\s+(a|an|the)\\s)"
            if lowered.range(of: pattern, options: .regularExpression) != nil { return .identity }
        }
        let words = Set(TextRules.tokens(sentence))
        return keywords.first { !$0.1.isDisjoint(with: words) }?.0 ?? .other
    }

    private static let pronouns: Set<String> = ["he", "she", "they", "it", "his", "her", "their", "its"]

    /// The mention sentences themselves, plus the sentences after them when
    /// they fit a heading: medical details ("Symptoms include fever.") always,
    /// story details only when they start with a pronoun ("He is her cousin.").
    static func extractiveFacts(_ batch: [Snippet], terms: [String]) -> [VerifiedTopicFact] {
        var result: [VerifiedTopicFact] = []
        for snippet in batch {
            for (index, sentence) in snippet.sentences.enumerated() where index >= snippet.mentionIndex {
                let category = classify(sentence, terms: terms)
                // A later sentence that names the topic again is a mention too.
                let namesTopic = terms.contains { !$0.allSatisfy(\.isNumber) && TextRules.pageContainsAllTerms(sentence, terms: [$0]) }
                if index > snippet.mentionIndex && !namesTopic {
                    let medical: Set<TopicFactCategory> = [.effects, .symptoms, .treatment, .prevention]
                    let startsWithPronoun = TextRules.tokens(sentence).first.map { pronouns.contains($0) } ?? false
                    guard medical.contains(category) || (startsWithPronoun && category != .other) else { continue }
                }
                let citation = Citation(filename: snippet.page.filename, pageNumber: snippet.page.pageNumber, quote: sentence)
                result.append(VerifiedTopicFact(category: category, fact: cleanedFact(sentence), citation: citation))
            }
        }
        return result
    }

    // MARK: Writing the answer

    /// Facts in heading order, without near-duplicates, at most
    /// `maxFactsPerHeading` each.
    static func grouped(_ facts: [VerifiedTopicFact]) -> [VerifiedTopicFact] {
        var kept: [VerifiedTopicFact] = []
        for category in TopicFactCategory.allCases {
            var inCategory: [VerifiedTopicFact] = []
            for fact in facts where fact.category == category {
                let words = Set(TextRules.tokens(fact.fact).filter { !TextRules.ignoredWords.contains($0) })
                let duplicate = kept.contains { $0.citation == fact.citation && $0.fact == fact.fact }
                    || inCategory.contains { other in
                        let otherWords = Set(TextRules.tokens(other.fact).filter { !TextRules.ignoredWords.contains($0) })
                        let union = words.union(otherWords).count
                        return union > 0 && Double(words.intersection(otherWords).count) / Double(union) >= 0.7
                    }
                if duplicate { continue }
                inCategory.append(fact)
                if inCategory.count == maxFactsPerHeading { break }
            }
            kept.append(contentsOf: inCategory)
        }
        return kept
    }

    /// The kind most batches agreed on ("character", "bacteria"), or "".
    static func commonKind(_ kinds: [String]) -> String {
        let cleaned = kinds
            .map { TextRules.collapseWhitespace($0).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .")) }
            .filter { !$0.isEmpty && $0.split(separator: " ").count <= 3 && !["unknown", "none", "topic", "n/a"].contains($0) }
        let counts = Dictionary(cleaned.map { ($0, 1) }, uniquingKeysWith: +)
        return counts.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key ?? ""
    }

    private static let medicalKinds = ["bacteri", "virus", "viral", "disease", "infection", "medicine", "drug", "parasite", "fung", "syndrome", "disorder", "condition"]

    static func render(name: String, kind: String, overview: String, facts: [VerifiedTopicFact], read: [Snippet], total: Int) -> GroundedAnswer {
        var lines = [kind.isEmpty ? name : "\(name) (\(kind))"]
        if !overview.isEmpty { lines.append(overview) }
        var heading: TopicFactCategory?
        for fact in facts {
            if fact.category != heading {
                lines.append("")
                lines.append(fact.category.heading)
                heading = fact.category
            }
            lines.append("• \(fact.fact) (p. \(fact.citation.pageNumber))")
        }

        let pageNumbers = read.map(\.page.pageNumber)
        if let first = pageNumbers.min(), let last = pageNumbers.max() {
            let pages = first == last ? "page \(first)" : "pages \(first)–\(last)"
            lines.append("")
            lines.append(total > read.count
                ? "Read \(read.count) of \(total) mentions, spread across \(pages)."
                : "From \(total) mention\(total == 1 ? "" : "s") on \(pages).")
        }
        if facts.contains(where: \.category.isMedical) || medicalKinds.contains(where: { kind.contains($0) }) {
            lines.append("Only what this PDF says. Not medical advice.")
        }

        var seen = Set<String>()
        let citations = facts.map(\.citation).filter { seen.insert($0.id).inserted }
        return GroundedAnswer(answer: lines.joined(separator: "\n"), citations: citations)
    }
}
