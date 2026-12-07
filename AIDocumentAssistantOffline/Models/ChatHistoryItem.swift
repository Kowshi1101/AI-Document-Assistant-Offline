import Foundation

nonisolated struct ChatHistoryItem: Identifiable, Hashable, Sendable {
    let id: Int64
    let question: String
    let answer: String
    let citations: [Citation]
    let documentFilename: String?
    let createdAt: String
}
