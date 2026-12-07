import Foundation
import FoundationModels

@Generable
nonisolated struct ModelAnswer {
    @Guide(description: "A short answer that uses only the numbered PDF passages, or exactly: The document does not say.")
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

    static let instructions = """
        You answer questions using only the numbered PDF passages you are given.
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
        } catch LanguageModelSession.GenerationError.exceededContextWindowSize {
            // Retry once with half the passage text.
            let shorter = passages.prefix(max(1, passages.count / 2)).map {
                EvidencePassage(source: $0.source, match: $0.match, prompt: String($0.prompt.prefix($0.prompt.count / 2)))
            }
            return try await generate(question: question, passages: Array(shorter))
        }
    }

    private func generate(question: String, passages: [EvidencePassage]) async throws -> DraftAnswer {
        let session = LanguageModelSession(instructions: Self.instructions)
        let passageText = passages
            .map { "[\($0.source)] \($0.match.filename) — PDF page \($0.match.pageNumber)\n\($0.prompt)" }
            .joined(separator: "\n\n")
        let prompt = "Question:\n\(question)\n\nPDF passages:\n\(passageText)"
        let response = try await session.respond(
            to: prompt,
            generating: ModelAnswer.self,
            options: GenerationOptions(sampling: .greedy)
        )
        return DraftAnswer(
            answer: response.content.answer,
            citations: response.content.citations.map { .init(source: $0.source, quote: $0.quote) }
        )
    }

    static func prewarm() {
        guard OnDeviceModelStatus.current().isAvailable else { return }
        LanguageModelSession(instructions: instructions).prewarm()
    }
}
