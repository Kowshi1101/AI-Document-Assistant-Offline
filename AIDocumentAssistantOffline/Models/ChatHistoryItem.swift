import Foundation

nonisolated struct ChatHistoryItem: Identifiable, Hashable, Sendable {
    let id: Int64
    let question: String
    let answer: String
    let citations: [Citation]
    let documentFilename: String?
    let createdAt: String
    /// The full list behind a long table answer, for sharing again.
    var export: TableExport? = nil
    /// True when a quote is no longer in the stored PDF (it was re-imported
    /// with different content).
    var isOutdated = false
}
