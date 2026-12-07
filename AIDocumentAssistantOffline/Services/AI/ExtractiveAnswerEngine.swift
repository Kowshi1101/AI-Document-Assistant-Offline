import Foundation

/// Model-free fallback: answers with the stored sentences that contain every
/// meaningful question term, and summarizes by quoting each page's opening.
nonisolated struct ExtractiveAnswerEngine: AnswerGenerating {
    let kind = AnswerEngineKind.extractive

    func draft(question: String, passages: [EvidencePassage], isSummary: Bool) async throws -> DraftAnswer {
        isSummary ? summary(passages, topic: TextRules.summaryTopicTerms(question)) : answer(question, passages)
    }

    private func answer(_ question: String, _ passages: [EvidencePassage]) -> DraftAnswer {
        let terms = TextRules.subjectTerms(question)
        guard !terms.isEmpty else { return DraftAnswer(answer: GroundedAnswer.notInDocument, citations: []) }

        var picks: [(source: Int, sentence: String, score: Int)] = []
        for passage in passages {
            for sentence in TextRules.sentences(passage.match.text) {
                let normalised = TextRules.normalise(sentence)
                let score = terms.filter { normalised.contains($0) }.count
                if score == terms.count { picks.append((passage.source, sentence, score)) }
            }
        }
        let best = picks.prefix(2)
        guard !best.isEmpty else { return DraftAnswer(answer: GroundedAnswer.notInDocument, citations: []) }
        return DraftAnswer(
            answer: best.map(\.sentence).joined(separator: " "),
            citations: best.map { .init(source: $0.source, quote: $0.sentence) }
        )
    }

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
