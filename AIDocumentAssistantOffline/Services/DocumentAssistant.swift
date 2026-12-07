import Foundation

/// The app's local service layer. It replaces the FastAPI `DocumentAPI`
/// (index, documents, search, chat, history) with calls that run on the iPhone.
nonisolated final class DocumentAssistant: Sendable {
    let store: LocalDocumentStore
    private let modelEngine: any AnswerGenerating
    private let fallbackEngine: any AnswerGenerating
    private let modelStatus: @Sendable () -> OnDeviceModelStatus

    /// Characters of passage text sent to the on-device model. Apple's model has
    /// a 4,096-token context shared by instructions, passages and the answer.
    static let passageBudget = 6_000

    init(
        store: LocalDocumentStore,
        modelEngine: any AnswerGenerating = FoundationModelAnswerEngine(),
        fallbackEngine: any AnswerGenerating = ExtractiveAnswerEngine(),
        modelStatus: @escaping @Sendable () -> OnDeviceModelStatus = { OnDeviceModelStatus.current() }
    ) {
        self.store = store
        self.modelEngine = modelEngine
        self.fallbackEngine = fallbackEngine
        self.modelStatus = modelStatus
    }

    // MARK: Documents and search

    @discardableResult
    func index(filename: String, pages: [PDFPagePayload]) async throws -> DocumentSummary {
        try await store.replaceDocument(filename: filename, pages: pages)
    }

    func beginImport(filename: String, pageCount: Int, fingerprint: String?) async throws -> LocalDocumentStore.ImportTarget {
        try await store.beginDocument(filename: filename, pageCount: pageCount, fingerprint: fingerprint)
    }

    func appendPages(_ pages: [PDFPagePayload], to target: LocalDocumentStore.ImportTarget) async throws {
        try await store.appendPages(pages, to: target)
    }

    func deleteDocument(filename: String) async throws {
        try await store.deleteDocument(filename: filename)
    }

    func documents() async throws -> [DocumentSummary] {
        try await store.listDocuments()
    }

    func search(_ query: String, documentFilename: String) async throws -> [PageMatch] {
        try await store.search(query, filename: documentFilename, limit: 20)
    }

    func history(documentFilename: String? = nil) async throws -> [ChatHistoryItem] {
        try await store.chatHistory(documentFilename: documentFilename)
    }

    // MARK: Questions

    /// Answers from the selected PDF only, validates every citation against the
    /// stored page text, and saves the result to history.
    func ask(_ rawQuestion: String, documentFilename: String) async throws -> ChatResponse {
        let question = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { throw AssistantError.emptyQuestion }

        // Results tables (roll number → score → rank) are answered exactly from
        // their rows: a page of 50 rows has no sentences for a model to quote,
        // and counting needs every page, not the best few.
        if let table = try await TableAnswerer(store: store).answer(question, documentFilename: documentFilename) {
            let checked = try await revalidatedAgainstStore(table.answer)
            let isAnswered = checked != .doesNotSay
            var response = try await finish(question, checked, engine: isAnswered ? .table : .none, documentFilename: documentFilename)
            response.export = isAnswered ? table.export : nil
            return response
        }

        let isSummary = TextRules.isSummaryRequest(question)
        let evidenceTerms = TextRules.evidenceTerms(question, isSummary: isSummary)
        let matches: [PageMatch]
        if isSummary && evidenceTerms.isEmpty {
            // "Summarize this PDF": every page is in scope.
            matches = try await store.pagesForDocument(filename: documentFilename)
        } else {
            // Every meaningful term must appear on a page before it can be used
            // as evidence, so a wall-color page cannot answer a floor question
            // and "summary of round 1" needs pages that mention round 1.
            let searchText = isSummary ? evidenceTerms.joined(separator: " ") : question
            matches = try await store.search(searchText, filename: documentFilename, limit: 8, requireAll: true)
                .filter { TextRules.pageContainsAllTerms($0.text, terms: evidenceTerms) }
        }

        guard !matches.isEmpty else {
            return try await finish(question, .doesNotSay, engine: .none, documentFilename: documentFilename)
        }

        let passages = Self.passages(for: matches, question: question, isSummary: isSummary)
        var engine: any AnswerGenerating = modelStatus().isAvailable ? modelEngine : fallbackEngine
        var draft: DraftAnswer
        do {
            draft = try await engine.draft(question: question, passages: passages, isSummary: isSummary)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The on-device model can refuse (guardrails) or fail; the
            // extractive engine still gives a grounded, offline answer.
            guard engine.kind != fallbackEngine.kind else { throw error }
            engine = fallbackEngine
            draft = try await engine.draft(question: question, passages: passages, isSummary: isSummary)
        }

        var answer = AnswerValidator.validate(draft, passages: passages, question: question, isSummary: isSummary)
        if isSummary && answer == .doesNotSay && engine.kind != fallbackEngine.kind {
            engine = fallbackEngine
            let fallback = try await engine.draft(question: question, passages: passages, isSummary: true)
            answer = AnswerValidator.validate(fallback, passages: passages, question: question, isSummary: true)
        }
        answer = try await revalidatedAgainstStore(answer)
        return try await finish(question, answer, engine: answer == .doesNotSay ? .none : engine.kind, documentFilename: documentFilename)
    }

    /// Final check that each quote is still present in the page stored in SQLite.
    private func revalidatedAgainstStore(_ answer: GroundedAnswer) async throws -> GroundedAnswer {
        var kept: [Citation] = []
        for citation in answer.citations {
            guard let text = try await store.pageText(filename: citation.filename, pageNumber: citation.pageNumber) else { continue }
            if TextRules.normalise(text).contains(TextRules.normalise(citation.quote)) { kept.append(citation) }
        }
        return kept.isEmpty ? .doesNotSay : GroundedAnswer(answer: answer.answer, citations: kept)
    }

    private func finish(_ question: String, _ answer: GroundedAnswer, engine: AnswerEngineKind, documentFilename: String) async throws -> ChatResponse {
        let saved = try await store.saveChat(question: question, answer: answer, documentFilename: documentFilename)
        return ChatResponse(answer: answer, engine: engine, historyItem: saved)
    }

    /// Numbers the passages and trims them to the model's context budget,
    /// keeping the text around the question's terms.
    static func passages(for matches: [PageMatch], question: String, isSummary: Bool) -> [EvidencePassage] {
        let selected = isSummary ? Array(matches.prefix(12)) : Array(matches.prefix(4))
        let share = max(300, passageBudget / max(selected.count, 1))
        return selected.enumerated().map { offset, match in
            let focus = isSummary ? TextRules.summaryTopicTerms(question).joined(separator: " ") : question
            let prompt = match.text.count <= share
                ? match.text
                : TextRules.excerpt(match.text, query: focus, width: share)
            return EvidencePassage(source: offset + 1, match: match, prompt: prompt)
        }
    }
}

nonisolated enum AssistantError: LocalizedError {
    case emptyQuestion

    var errorDescription: String? {
        switch self {
        case .emptyQuestion: return "Type a question first."
        }
    }
}
