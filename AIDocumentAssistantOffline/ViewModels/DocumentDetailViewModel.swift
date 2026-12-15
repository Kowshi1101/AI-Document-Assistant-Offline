import Foundation
import Observation

/// State and actions for one PDF's assistant page. Search, answers and history
/// are always scoped to `document`.
@Observable
final class DocumentDetailViewModel {
    let document: DocumentSummary
    private let assistant: DocumentAssistant

    var query = ""
    private(set) var results: [PageMatch] = []
    /// The search that produced `results`, so they are not shown under an
    /// answer to a different question.
    private var resultsQuery = ""
    private(set) var hasSearched = false
    private(set) var response: ChatResponse?
    private(set) var history: [ChatHistoryItem] = []
    private(set) var isSearching = false
    private(set) var isAsking = false
    /// What a long answer (topic summary, practice questions) is doing now.
    private(set) var progress: String?
    private(set) var errorMessage: String?

    init(document: DocumentSummary, assistant: DocumentAssistant) {
        self.document = document
        self.assistant = assistant
    }

    var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isBusy: Bool { isSearching || isAsking }
    var canSubmit: Bool { !isBusy && !trimmedQuery.isEmpty }

    func search() async {
        guard canSubmit else { return }
        isSearching = true
        errorMessage = nil
        do {
            results = try await assistant.search(trimmedQuery, documentFilename: document.filename)
            resultsQuery = trimmedQuery
            hasSearched = true
            if response?.historyItem.question != trimmedQuery { response = nil }
        } catch {
            errorMessage = "Search failed: \(error.localizedDescription)"
        }
        isSearching = false
    }

    func ask() async {
        guard canSubmit else { return }
        isAsking = true
        response = nil
        errorMessage = nil
        if resultsQuery != trimmedQuery {
            results = []
            hasSearched = false
        }
        do {
            response = try await assistant.ask(trimmedQuery, documentFilename: document.filename) { [weak self] step in
                Task { @MainActor in
                    if self?.isAsking == true { self?.progress = step }
                }
            }
            // The answer card now shows the question, so the box is cleared
            // for the next one. On failure the question is kept to try again.
            query = ""
            await loadHistory()
        } catch {
            errorMessage = "Could not answer: \(error.localizedDescription)"
        }
        isAsking = false
        progress = nil
    }

    func loadHistory() async {
        do {
            history = try await assistant.history(documentFilename: document.filename)
        } catch {
            errorMessage = "Could not load this PDF's history: \(error.localizedDescription)"
        }
    }
}
