import Foundation

/// A numbered passage handed to an answer engine. `prompt` may be shortened to
/// fit the model's context; `match.text` is the full stored page text and is
/// what citations are validated against.
nonisolated struct EvidencePassage: Sendable {
    let source: Int
    let match: PageMatch
    let prompt: String
}

/// An unvalidated answer: citations point at passage numbers.
nonisolated struct DraftAnswer: Sendable {
    struct DraftCitation: Sendable {
        let source: Int
        let quote: String
    }

    let answer: String
    let citations: [DraftCitation]
}

nonisolated protocol AnswerGenerating: Sendable {
    var kind: AnswerEngineKind { get }
    func draft(question: String, passages: [EvidencePassage], isSummary: Bool) async throws -> DraftAnswer
}
