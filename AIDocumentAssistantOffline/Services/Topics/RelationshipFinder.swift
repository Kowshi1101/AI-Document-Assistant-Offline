import Foundation

/// Answers "Is there any link between Ravi and Meena?":
///
/// - one of them is never mentioned → says so;
/// - both are mentioned but never in the same passage → says they never
///   appear together, with where each one appears;
/// - otherwise the passages that mention both go to the on-device model (or
///   keyword rules), and every quoted line is checked against the page.
nonisolated struct RelationshipFinder: Sendable {
    let store: LocalDocumentStore
    /// nil when the on-device model is not available.
    let engine: (any RelationshipGenerating)?

    static let maxPassages = 10

    struct Finding: Sendable {
        let answer: GroundedAnswer
        let usedModel: Bool
    }

    func find(first: [String], second: [String], documentFilename: String) async throws -> Finding? {
        let firstPages = try await pages(first, documentFilename)
        let secondPages = try await pages(second, documentFilename)
        let firstMentions = TopicProfiler.snippets(firstPages, terms: first)
        let secondMentions = TopicProfiler.snippets(secondPages, terms: second)
        let firstName = TopicProfiler.displayName(first, in: firstMentions)
        let secondName = TopicProfiler.displayName(second, in: secondMentions)

        // One of them is not in this PDF at all: there is nothing to link.
        guard let firstQuote = firstMentions.first, let secondQuote = secondMentions.first else { return nil }

        let together = Self.sharedPassages(firstPages, first: first, second: second)
        guard !together.isEmpty else {
            let answer = """
                \(firstName) and \(secondName): never appear together
                In this PDF, \(firstName) and \(secondName) are never mentioned in the same passage, so they may never meet here. \
                \(firstName) appears on \(Self.pageList(firstMentions)); \(secondName) appears on \(Self.pageList(secondMentions)).
                """
            return Finding(answer: GroundedAnswer(answer: answer, citations: [
                Self.citation(firstQuote, firstQuote.mention),
                Self.citation(secondQuote, secondQuote.mention),
            ]), usedModel: false)
        }

        let selected = TopicProfiler.spread(together, count: Self.maxPassages)
        let passages = TopicProfiler.passages(selected)
        if let engine,
           let draft = try? await engine.relationship(first: firstName, second: secondName, passages: passages),
           let finding = Self.checked(draft, passages: selected, firstName: firstName, secondName: secondName, total: together.count) {
            return finding
        }
        return Self.extractive(selected, firstName: firstName, secondName: secondName, total: together.count)
    }

    private func pages(_ terms: [String], _ filename: String) async throws -> [PageMatch] {
        try await store.search(terms.joined(separator: " "), filename: filename, limit: 20_000, requireAll: true)
            .filter { TextRules.pageContainsAllTerms($0.text, terms: terms) }
            .sorted { $0.pageNumber < $1.pageNumber }
    }

    /// Passages (a sentence and the two after it) that mention both.
    static func sharedPassages(_ pages: [PageMatch], first: [String], second: [String]) -> [TopicProfiler.Snippet] {
        TopicProfiler.snippets(pages, terms: first).filter { snippet in
            TextRules.pageContainsAllTerms(snippet.text, terms: second)
        }
    }

    /// Keeps the verdict only when at least one quoted line is in a passage
    /// that mentions both; the explanation is kept only when its words come
    /// from those passages.
    static func checked(_ draft: RelationshipDraft, passages: [TopicProfiler.Snippet], firstName: String, secondName: String, total: Int) -> Finding? {
        var citations: [Citation] = []
        var seen = Set<String>()
        for evidence in draft.evidence {
            let named = passages.indices.contains(evidence.source - 1) ? [passages[evidence.source - 1]] : []
            for snippet in named + passages {
                guard let quote = AnswerValidator.verifiedQuote(evidence.quote, in: snippet.text) else { continue }
                let citation = citation(snippet, TopicProfiler.fullSentence(for: quote, in: snippet))
                if seen.insert(citation.id).inserted { citations.append(citation) }
                break
            }
        }
        guard !citations.isEmpty else { return nil }

        let evidenceText = (passages.map(\.text) + [firstName, secondName]).joined(separator: " ")
        let explanation = TextRules.collapseWhitespace(draft.explanation)
        var lines = ["\(firstName) and \(secondName): \(draft.kind.label)"]
        if !explanation.isEmpty && TopicProfiler.isSupported(explanation, by: evidenceText, threshold: 0.6) {
            lines.append(explanation)
        }
        lines.append(togetherLine(passages, total: total))
        return Finding(answer: GroundedAnswer(answer: lines.joined(separator: "\n"), citations: citations), usedModel: true)
    }

    private static let kindWords: [(RelationshipKind, Set<String>)] = [
        (.samePerson, ["alias", "disguise", "disguised", "pseudonym"]),
        (.married, ["married", "wife", "husband", "wedding", "wed"]),
        (.lovers, ["love", "loved", "loves", "lover", "kissed", "kiss", "sweetheart", "romance"]),
        (.family, [
            "cousin", "brother", "sister", "father", "mother", "son", "daughter", "uncle", "aunt", "nephew",
            "niece", "grandfather", "grandmother", "twin", "sibling", "siblings",
        ]),
        (.enemies, ["enemy", "enemies", "hated", "hate", "fought", "fight", "killed", "attacked", "betrayed", "revenge"]),
        (.rivals, ["rival", "rivals", "competed", "competition"]),
        (.friends, ["friend", "friends", "friendship", "together", "helped", "helps", "trusted"]),
        (.colleagues, ["colleague", "colleagues", "worked", "partner", "partners", "boss", "assistant"]),
    ]

    /// Without the model: the commonest link word in the shared passages.
    static func extractive(_ passages: [TopicProfiler.Snippet], firstName: String, secondName: String, total: Int) -> Finding {
        var counts: [RelationshipKind: Int] = [:]
        var lines: [(TopicProfiler.Snippet, String, RelationshipKind?)] = []
        for snippet in passages {
            let normalised = TextRules.normalise(snippet.text)
            let words = Set(TextRules.tokens(snippet.text))
            var kind = kindWords.first { !$0.1.isDisjoint(with: words) }?.0
            if normalised.contains("also known as") || normalised.contains("same person") || normalised.contains("real name") {
                kind = .samePerson
            }
            if let kind { counts[kind, default: 0] += 1 }
            let sentence = snippet.sentences.first { TextRules.pageContainsAllTerms($0, terms: TextRules.tokens(secondName)) } ?? snippet.mention
            lines.append((snippet, sentence, kind))
        }
        let kind = counts.max { $0.value < $1.value || ($0.value == $1.value && $0.key.rawValue > $1.key.rawValue) }?.key ?? .unclear
        // Quote the lines that show the chosen link first.
        let ordered = lines.filter { $0.2 == kind } + lines.filter { $0.2 != kind }
        let citations = ordered.prefix(4).map { citation($0.0, $0.1) }
        let answer = [
            "\(firstName) and \(secondName): \(kind.label)",
            togetherLine(passages, total: total),
        ].joined(separator: "\n")
        return Finding(answer: GroundedAnswer(answer: answer, citations: Array(citations)), usedModel: false)
    }

    static func togetherLine(_ passages: [TopicProfiler.Snippet], total: Int) -> String {
        "They appear together in \(total) passage\(total == 1 ? "" : "s"), on \(pageList(passages))."
    }

    /// "page 4" or "pages 4, 12 and 31" (shortened past eight pages).
    static func pageList(_ snippets: [TopicProfiler.Snippet]) -> String {
        var numbers: [Int] = []
        for number in snippets.map(\.page.pageNumber) where !numbers.contains(number) { numbers.append(number) }
        guard numbers.count > 1 else { return "page \(numbers.first ?? 0)" }
        if numbers.count > 8 { return "pages \(numbers[0])–\(numbers[numbers.count - 1]) (\(numbers.count) pages)" }
        return "pages " + numbers.dropLast().map(String.init).joined(separator: ", ") + " and \(numbers[numbers.count - 1])"
    }

    static func citation(_ snippet: TopicProfiler.Snippet, _ quote: String) -> Citation {
        Citation(filename: snippet.page.filename, pageNumber: snippet.page.pageNumber, quote: quote)
    }
}
