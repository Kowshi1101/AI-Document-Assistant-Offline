import Foundation

nonisolated enum AnswerValidator {
    /// Keeps only citations whose quote appears in the stored page text and
    /// whose page contains every question term (for a summary, every topic term).
    /// Returns "The document does not say." when nothing survives.
    static func validate(_ draft: DraftAnswer, passages: [EvidencePassage], question: String, isSummary: Bool) -> GroundedAnswer {
        let answer = draft.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        if answer.isEmpty || TextRules.normalise(answer).hasPrefix("the document does not say") {
            return .doesNotSay
        }

        let terms = TextRules.evidenceTerms(question, isSummary: isSummary)
        var citations: [Citation] = []
        var seen = Set<String>()
        for raw in draft.citations {
            guard let passage = passages.first(where: { $0.source == raw.source }) else { continue }
            let pageText = passage.match.text
            if !TextRules.pageContainsAllTerms(pageText, terms: terms) { continue }
            guard let quote = verifiedQuote(raw.quote, in: pageText) else { continue }
            let citation = Citation(filename: passage.match.filename, pageNumber: passage.match.pageNumber, quote: quote)
            if seen.insert(citation.id).inserted { citations.append(citation) }
        }
        return citations.isEmpty ? .doesNotSay : GroundedAnswer(answer: answer, citations: citations)
    }

    /// The quote itself when it occurs in the page, otherwise the page sentence
    /// that the quote closely reproduces (models sometimes alter punctuation or
    /// a word). Returned text is always copied from the stored page.
    static func verifiedQuote(_ quote: String, in pageText: String) -> String? {
        let trimmed = quote.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”…")))
        guard !trimmed.isEmpty else { return nil }
        if TextRules.normalise(pageText).contains(TextRules.normalise(trimmed)) { return trimmed }

        let quoteTokens = Set(TextRules.tokens(trimmed))
        guard quoteTokens.count >= 3 else { return nil }
        var best: (sentence: String, score: Double)?
        for sentence in TextRules.sentences(pageText) {
            let sentenceTokens = Set(TextRules.tokens(sentence))
            guard !sentenceTokens.isEmpty else { continue }
            let overlap = Double(quoteTokens.intersection(sentenceTokens).count)
            let score = min(overlap / Double(quoteTokens.count), overlap / Double(sentenceTokens.count))
            if score > (best?.score ?? 0) { best = (sentence, score) }
        }
        guard let best, best.score >= 0.75 else { return nil }
        return best.sentence
    }
}
