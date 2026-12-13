import Foundation
import FoundationModels

@Generable
nonisolated struct ModelAnswer {
    @Guide(description: "An exam-style answer that uses only the numbered PDF passages: the direct answer first, then one to three sentences that explain it with details from the passages. Or exactly: The document does not say.")
    var answer: String

    @Guide(description: "Passages that directly support the answer. Empty when the answer is The document does not say.")
    var citations: [ModelCitation]
}

@Generable
nonisolated struct ModelCitation {
    @Guide(description: "The number of the supporting passage, for example 1.")
    var source: Int

    @Guide(description: "One sentence copied word for word from that passage.")
    var quote: String
}

/// Apple's on-device foundation model (Apple Intelligence). Runs locally with
/// no network access; available on Apple Intelligence devices such as iPhone 17 Pro.
nonisolated struct FoundationModelAnswerEngine: AnswerGenerating {
    let kind = AnswerEngineKind.appleFoundationModel

    /// The app only transforms text the user brought (their PDF), so it uses
    /// Apple's guardrails for content transformations: a medical or story PDF
    /// is not refused as "sensitive" just for describing an infection or a fight.
    static let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)

    static let instructions = """
        You answer questions using only the numbered PDF passages you are given.
        Answer like a good student writing an exam answer: give the direct answer first, then explain it briefly with details from the passages.
        Each citation must name the number of a passage that directly supports the answer,
        and its quote must be copied exactly from that passage.
        Do not use a related subject as evidence: a wall-color passage cannot answer a floor-color question.
        If the passages do not directly answer the question, answer exactly "The document does not say." with no citations.
        For a request to summarize, write a concise summary of the passages and cite the passages it relies on.
        Never use outside knowledge.
        """

    func draft(question: String, passages: [EvidencePassage], isSummary: Bool) async throws -> DraftAnswer {
        do {
            return try await generate(question: question, passages: passages)
        } catch where ModelErrors.isContextTooLong(error) {
            // Retry once with half the passage text.
            let shorter = passages.prefix(max(1, passages.count / 2)).map {
                EvidencePassage(source: $0.source, match: $0.match, prompt: String($0.prompt.prefix($0.prompt.count / 2)))
            }
            return try await generate(question: question, passages: Array(shorter))
        }
    }

    private func generate(question: String, passages: [EvidencePassage]) async throws -> DraftAnswer {
        let session = LanguageModelSession(model: Self.model, instructions: Self.instructions)
        let passageText = passages
            .map { "[\($0.source)] \($0.match.filename) — PDF page \($0.match.pageNumber)\n\($0.prompt)" }
            .joined(separator: "\n\n")
        let prompt = "Question:\n\(question)\n\nPDF passages:\n\(passageText)"
        do {
            let response = try await session.respond(
                to: prompt,
                generating: ModelAnswer.self,
                options: GenerationOptions(sampling: .greedy)
            )
            return DraftAnswer(
                answer: response.content.answer,
                citations: response.content.citations.map { .init(source: $0.source, quote: $0.quote) }
            )
        } catch where ModelErrors.isGuardrail(error) {
            // Structured replies use Apple's default guardrails, which can
            // refuse a medical or violent passage. Plain-text replies honour
            // the content-transformation guardrails, so ask again as text.
            return try await plainTextDraft(prompt: prompt, passages: passages)
        }
    }

    static let plainTextFormat = """
        Reply with an Answer line, then a Quote line for each passage you used, like this example:
        Answer: The shop opens at nine a.m. It closes at six p.m.
        Quote 1: The shop opens at nine a.m.
        Each quote is one sentence copied word for word from a passage. If the passages do not answer the question, reply: Answer: The document does not say.
        """

    private func plainTextDraft(prompt: String, passages: [EvidencePassage]) async throws -> DraftAnswer {
        let session = LanguageModelSession(model: Self.model, instructions: Self.instructions + "\n" + Self.plainTextFormat)
        let response = try await session.respond(to: prompt, options: GenerationOptions(sampling: .greedy))
        return Self.parsePlainText(response.content, passages: passages)
    }

    /// Reads "Answer: …" and "Quote 1: …" from a plain-text reply, even when
    /// it is all on one line. A quote's passage is found by its text, since
    /// models sometimes leave the number out.
    static func parsePlainText(_ text: String, passages: [EvidencePassage]) -> DraftAnswer {
        let clean = TextRules.collapseWhitespace(text)
        guard let quoteRegex = try? NSRegularExpression(pattern: #"quote\s*\[?\s*(\d*)[^:]{0,24}:"#, options: .caseInsensitive) else {
            return DraftAnswer(answer: clean, citations: [])
        }
        let matches = quoteRegex.matches(in: clean, range: NSRange(clean.startIndex..., in: clean))
        let answerEnd = matches.first.flatMap { Range($0.range, in: clean)?.lowerBound } ?? clean.endIndex
        var answer = String(clean[..<answerEnd])
        if let label = answer.range(of: "answer:", options: .caseInsensitive) { answer = String(answer[label.upperBound...]) }

        var citations: [DraftAnswer.DraftCitation] = []
        for (index, match) in matches.enumerated() {
            guard let whole = Range(match.range, in: clean) else { continue }
            let end = index + 1 < matches.count ? Range(matches[index + 1].range, in: clean)?.lowerBound ?? clean.endIndex : clean.endIndex
            var quote = String(clean[whole.upperBound..<end])
            // Drop any echo of the instructions after the quote.
            for echo in ["Each quote is", "Write one", "If the passages"] {
                if let range = quote.range(of: echo) { quote = String(quote[..<range.lowerBound]) }
            }
            quote = quote.trimmingCharacters(in: .whitespaces)
            let number = Range(match.range(at: 1), in: clean).flatMap { Int(clean[$0]) }
            let source = passages.first { $0.source == number && AnswerValidator.verifiedQuote(quote, in: $0.match.text) != nil }?.source
                ?? passages.first { AnswerValidator.verifiedQuote(quote, in: $0.match.text) != nil }?.source
                ?? number ?? 1
            if !quote.isEmpty { citations.append(.init(source: source, quote: quote)) }
        }
        return DraftAnswer(answer: answer.trimmingCharacters(in: .whitespaces), citations: citations)
    }

    static func prewarm() {
        guard OnDeviceModelStatus.current().isAvailable else { return }
        LanguageModelSession(model: model, instructions: instructions).prewarm()
    }
}
