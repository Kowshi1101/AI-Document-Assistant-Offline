import Foundation

/// A supporting quote. Coded with the same keys the FastAPI backend used so
/// stored history stays readable.
nonisolated struct Citation: Codable, Identifiable, Hashable, Sendable {
    let filename: String
    let pageNumber: Int
    let quote: String

    var id: String { "\(filename)-\(pageNumber)-\(quote)" }

    enum CodingKeys: String, CodingKey {
        case filename, quote
        case pageNumber = "page_number"
    }
}

/// Structured answer: {"answer":"...","citations":[{"filename":"...","page_number":1,"quote":"..."}]}
nonisolated struct GroundedAnswer: Codable, Hashable, Sendable {
    static let notInDocument = "The document does not say."

    let answer: String
    let citations: [Citation]

    static let doesNotSay = GroundedAnswer(answer: notInDocument, citations: [])

    var jsonString: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// How an answer was produced, shown under the answer.
nonisolated enum AnswerEngineKind: String, Sendable {
    case appleFoundationModel = "Apple on-device model"
    case extractive = "Offline extractive engine"
    case table = "Exact table lookup"
    case none = "No matching evidence"
}

nonisolated struct ChatResponse: Sendable {
    let answer: GroundedAnswer
    let engine: AnswerEngineKind
    let historyItem: ChatHistoryItem
    /// A full list too long for the answer text (shared, not saved to history).
    var export: TableExport? = nil
    /// Why nothing was found, and what the PDF is about instead.
    var note: String? = nil
}
