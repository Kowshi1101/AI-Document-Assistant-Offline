import Foundation

/// Model-free fallback: answers with the stored sentences that contain every
/// meaningful question term (one sentence, or two neighbouring ones), and
/// summarizes by quoting each page's opening.
nonisolated struct ExtractiveAnswerEngine: AnswerGenerating {
    let kind = AnswerEngineKind.extractive

    func draft(question: String, passages: [EvidencePassage], isSummary: Bool) async throws -> DraftAnswer {
        isSummary ? summary(passages, topic: TextRules.summaryTopicTerms(question)) : answer(question, passages)
    }

    private func answer(_ question: String, _ passages: [EvidencePassage]) -> DraftAnswer {
        let terms = TextRules.subjectTerms(question)
        guard !terms.isEmpty else { return DraftAnswer(answer: GroundedAnswer.notInDocument, citations: []) }

        func coversAll(_ text: String) -> Bool {
            let normalised = TextRules.normalise(text)
            return terms.allSatisfy { normalised.contains($0) }
        }

        // One sentence with every term is best. Otherwise two neighbouring
        // sentences, when the second refers back to the first: "Jupiter is the
        // largest planet. Its Great Red Spot is a giant storm…" answers "What is
        // the Great Red Spot on Jupiter?", but "The floor is gray. Oak trees
        // grow outside." does not answer "Is the floor oak?".
        var picks: [(source: Int, sentence: String)] = []
        var pairs: [(source: Int, sentence: String)] = []
        for passage in passages {
            let sentences = TextRules.sentences(passage.match.text)
            for (index, sentence) in sentences.enumerated() {
                if coversAll(sentence) {
                    picks.append((passage.source, sentence))
                } else if index + 1 < sentences.count, !coversAll(sentences[index + 1]),
                          let next = TextRules.tokens(sentences[index + 1]).first, Self.referringWords.contains(next) {
                    let pair = sentence + " " + sentences[index + 1]
                    if coversAll(pair) { pairs.append((passage.source, pair)) }
                }
            }
        }
        let best = picks.isEmpty ? Array(pairs.prefix(1)) : Array(picks.prefix(2))
        guard !best.isEmpty else { return DraftAnswer(answer: GroundedAnswer.notInDocument, citations: []) }
        return DraftAnswer(
            answer: best.map(\.sentence).joined(separator: " "),
            citations: best.map { .init(source: $0.source, quote: $0.sentence) }
        )
    }

    /// Words that start a sentence about the one before it.
    static let referringWords: Set<String> = [
        "it", "its", "he", "his", "him", "she", "her", "they", "their", "them",
        "this", "these", "that", "those", "there",
    ]

    /// Quotes each page's opening sentences, or for a topic summary ("summary
    /// of round 1") the sentences that mention the topic.
    private func summary(_ passages: [EvidencePassage], topic: [String]) -> DraftAnswer {
        var sections: [String] = []
        var citations: [DraftAnswer.DraftCitation] = []
        for passage in passages.prefix(8) {
            let sentences = TextRules.sentences(passage.match.text)
            let onTopic = sentences.filter { TextRules.pageContainsAllTerms($0, terms: topic) }
            var quote = (onTopic.isEmpty ? sentences : onTopic).prefix(2).joined(separator: " ")
            if quote.count > 360 {
                quote = String(quote.prefix(360))
                if let lastSpace = quote.lastIndex(of: " ") { quote = String(quote[..<lastSpace]) }
            }
            guard !quote.isEmpty else { continue }
            sections.append("Page \(passage.match.pageNumber): \(quote)")
            citations.append(.init(source: passage.source, quote: quote))
        }
        return DraftAnswer(answer: sections.joined(separator: "\n"), citations: citations)
    }
}
