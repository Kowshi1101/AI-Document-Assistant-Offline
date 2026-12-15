import Foundation

/// The app's local service layer. It replaces the FastAPI `DocumentAPI`
/// (index, documents, search, chat, history) with calls that run on the iPhone.
nonisolated final class DocumentAssistant: Sendable {
    let store: LocalDocumentStore
    private let modelEngine: any AnswerGenerating
    private let fallbackEngine: any AnswerGenerating
    private let topicEngine: any StudyGenerating
    private let modelStatus: @Sendable () -> OnDeviceModelStatus

    /// Characters of passage text sent to the on-device model. Apple's model has
    /// a 4,096-token context shared by instructions, passages and the answer.
    static let passageBudget = 6_000

    init(
        store: LocalDocumentStore,
        modelEngine: any AnswerGenerating = FoundationModelAnswerEngine(),
        fallbackEngine: any AnswerGenerating = ExtractiveAnswerEngine(),
        topicEngine: any StudyGenerating = FoundationModelTopicEngine(),
        modelStatus: @escaping @Sendable () -> OnDeviceModelStatus = { OnDeviceModelStatus.current() }
    ) {
        self.store = store
        self.modelEngine = modelEngine
        self.fallbackEngine = fallbackEngine
        self.topicEngine = topicEngine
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

    /// Saved questions, newest first, each checked against the stored pages:
    /// an answer whose quotes are no longer in its PDF is marked outdated.
    func history(documentFilename: String? = nil) async throws -> [ChatHistoryItem] {
        var items = try await store.chatHistory(documentFilename: documentFilename)
        var pageCache: [String: String?] = [:]
        for index in items.indices {
            for citation in items[index].citations {
                let key = "\(citation.filename)#\(citation.pageNumber)"
                if pageCache[key] == nil {
                    pageCache[key] = .some(try await store.pageText(filename: citation.filename, pageNumber: citation.pageNumber))
                }
                let text = pageCache[key] ?? nil
                if !TextRules.normalise(text ?? "").contains(TextRules.normalise(citation.quote)) {
                    items[index].isOutdated = true
                    break
                }
            }
        }
        return items
    }

    // MARK: Questions

    /// Answers from the selected PDF only, validates every citation against the
    /// stored page text, and saves the result to history.
    func ask(_ rawQuestion: String, documentFilename: String, progress: (@Sendable (String) -> Void)? = nil) async throws -> ChatResponse {
        let question = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { throw AssistantError.emptyQuestion }

        // "Hi" is not a question about the PDF: a random passage is no answer.
        if TextRules.isGreeting(question) {
            let hello = GroundedAnswer(answer: Self.greetingReply, citations: [])
            return try await finish(question, hello, engine: .none, documentFilename: documentFilename)
        }

        // Results tables (roll number → score → rank) are answered exactly from
        // their rows: a page of 50 rows has no sentences for a model to quote,
        // and counting needs every page, not the best few.
        if let table = try await TableAnswerer(store: store).answer(question, documentFilename: documentFilename) {
            let checked = try await revalidatedAgainstStore(table.answer)
            let isAnswered = checked != .doesNotSay
            let export = isAnswered ? table.export : nil
            var response = try await finish(question, checked, engine: isAnswered ? .table : .none, documentFilename: documentFilename, export: export)
            response.export = export
            return response
        }

        // "Who is the villain?", "What is the moral of the story?": a story
        // rarely uses these words, so they are worked out from the whole story
        // (who is named most, who does cruel things, the first and last pages).
        let storyKinds = TextRules.storyQuestionKinds(question)
        if !storyKinds.isEmpty {
            progress?("Reading the story…")
            let ready = modelStatus().isAvailable
            let analyzer = StoryAnalyzer(store: store, engine: ready ? topicEngine : nil, answerEngine: ready ? modelEngine : nil)
            if let result = try await analyzer.answer(storyKinds, documentFilename: documentFilename, progress: progress) {
                let checked = try await revalidatedAgainstStore(result.answer)
                let engine: AnswerEngineKind = checked == .doesNotSay ? .none : result.usedModel ? .appleFoundationModel : .extractive
                var response = try await finish(question, checked, engine: engine, documentFilename: documentFilename)
                response.note = result.note
                return response
            }
        }

        // "Who is the author?": the title and copyright pages, not a word search
        // (a title page says "By George R.R. Martin"; the story says "authority").
        if let request = TextRules.bookInfoRequest(question) {
            progress?("Checking the title and copyright pages…")
            let finder = BookInfoFinder(store: store)
            if let found = try await finder.find(request.kind, extraTerms: request.extraTerms, documentFilename: documentFilename) {
                let checked = try await revalidatedAgainstStore(found)
                if checked != .doesNotSay {
                    return try await finish(question, checked, engine: .extractive, documentFilename: documentFilename)
                }
            }
            if request.extraTerms.isEmpty {
                var response = try await finish(question, .doesNotSay, engine: .none, documentFilename: documentFilename)
                response.note = BookInfoFinder.notFoundNote(request.kind)
                return response
            }
        }

        let modelReady = modelStatus().isAvailable

        // "What questions can I ask?": exam questions from the whole PDF.
        if TextRules.isPracticeQuestionRequest(question) {
            progress?("Reading this PDF for questions…")
            let maker = QuestionMaker(store: store, engine: modelReady ? topicEngine : nil)
            if let result = try await maker.make(documentFilename: documentFilename, progress: progress) {
                let checked = try await revalidatedAgainstStore(result.answer)
                if checked != .doesNotSay {
                    return try await finish(question, checked, engine: result.usedModel ? .appleFoundationModel : .extractive, documentFilename: documentFilename)
                }
            }
        }

        // "Is there any link between Ravi and Meena?"
        if var pair = TextRules.relationshipPair(question) {
            progress?("Looking for passages with both…")
            var spelling: String?
            if let fixed = try await spellingFixed(pair.first + pair.second, documentFilename: documentFilename) {
                pair = (Array(fixed.terms.prefix(pair.first.count)), Array(fixed.terms.dropFirst(pair.first.count)))
                spelling = RelativeFinder.spellingNote(fixed.changes)
            }
            let finder = RelationshipFinder(store: store, engine: modelReady ? topicEngine : nil)
            if let finding = try await finder.find(first: pair.first, second: pair.second, documentFilename: documentFilename) {
                let checked = try await revalidatedAgainstStore(finding.answer)
                if checked != .doesNotSay {
                    var response = try await finish(question, checked, engine: finding.usedModel ? .appleFoundationModel : .extractive, documentFilename: documentFilename)
                    response.note = spelling
                    return response
                }
            }
            return try await notFound(question, documentFilename: documentFilename, terms: pair.first + pair.second)
        }

        // "Who are the sons and daughters of Ned Stark?", "Who is Catelyn's
        // father?": the book's character list and the lines that name them.
        if let request = TextRules.relativeRequest(question) {
            progress?("Looking for the family and friends…")
            if let finding = try await RelativeFinder(store: store).find(request, documentFilename: documentFilename) {
                let checked = try await revalidatedAgainstStore(finding.answer)
                var response = try await finish(question, checked, engine: checked == .doesNotSay ? .none : .extractive, documentFilename: documentFilename)
                response.note = finding.note
                return response
            }
        }

        // "Who is Ravi?", "Tell me about Streptococcus": every mention, grouped
        // under headings. Falls through to a normal answer when no sentence
        // mentions the topic.
        if var terms = TextRules.topicTerms(question) {
            progress?("Finding every mention in this PDF…")
            // "Who's John Snow?" when the book says "Jon": speech input often
            // spells a name the everyday way.
            var spelling: String?
            if let fixed = try await spellingFixed(terms, documentFilename: documentFilename) {
                terms = fixed.terms
                spelling = RelativeFinder.spellingNote(fixed.changes)
            }
            // "Who is Arya Stark?": who they are, family, who they are with and
            // key moments, not a pile of scenes.
            let characters = CharacterProfiler(store: store, engine: modelReady ? topicEngine : nil)
            if let card = try await characters.profile(terms: terms, documentFilename: documentFilename, progress: progress) {
                let checked = try await revalidatedAgainstStore(card.answer)
                if checked != .doesNotSay {
                    var response = try await finish(question, checked, engine: card.usedModel ? .appleFoundationModel : .extractive, documentFilename: documentFilename)
                    let notes = [spelling, card.note].compactMap { $0 }
                    response.note = notes.isEmpty ? nil : notes.joined(separator: " ")
                    return response
                }
            }
            let profiler = TopicProfiler(store: store, engine: modelReady ? topicEngine : nil)
            if let profile = try await profiler.profile(terms: terms, documentFilename: documentFilename, progress: progress) {
                let checked = try await revalidatedAgainstStore(profile.answer)
                if checked != .doesNotSay {
                    let engine: AnswerEngineKind = profile.usedModel ? .appleFoundationModel : .extractive
                    var response = try await finish(question, checked, engine: engine, documentFilename: documentFilename)
                    response.note = spelling
                    return response
                }
            }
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
            return try await notFound(question, documentFilename: documentFilename)
        }

        if isSummary && evidenceTerms.isEmpty && matches.count > Self.summaryPagesPerSection {
            let (answer, engine) = try await sectionedSummary(question, pages: matches)
            let checked = try await revalidatedAgainstStore(answer)
            if checked == .doesNotSay { return try await notFound(question, documentFilename: documentFilename) }
            return try await finish(question, checked, engine: engine, documentFilename: documentFilename)
        }

        let passages = Self.passages(for: matches, question: question, isSummary: isSummary)
        let (grounded, engine) = try await groundedAnswer(question, passages: passages, isSummary: isSummary)
        let answer = try await revalidatedAgainstStore(grounded)
        if answer == .doesNotSay { return try await notFound(question, documentFilename: documentFilename) }
        return try await finish(question, answer, engine: engine, documentFilename: documentFilename)
    }

    static let greetingReply = "Hi! Ask me anything about this PDF, for example \u{201C}Who is the main character?\u{201D}, \u{201C}Who are Ravi\u{2019}s friends?\u{201D} or \u{201C}Summarize this PDF\u{201D}."

    /// Names the PDF never uses, swapped for the name one letter away that it
    /// does use ("john" → "jon"). Nil when every term is in the PDF.
    private func spellingFixed(_ terms: [String], documentFilename: String) async throws -> (terms: [String], changes: [(from: String, to: String)])? {
        var missing = false
        for term in terms where term.count >= 3 {
            if try await store.search(term, filename: documentFilename, limit: 1, requireAll: true).isEmpty {
                missing = true
                break
            }
        }
        guard missing else { return nil }
        let index = NameIndex(pages: try await store.pagesForDocument(filename: documentFilename))
        return index.corrected(terms)
    }

    /// "The document does not say.", plus a note on why: which words of the
    /// question are not in this PDF, and what the PDF is mostly about, so a
    /// question about a different book or chapter is easy to spot.
    private func notFound(_ question: String, documentFilename: String, terms: [String]? = nil) async throws -> ChatResponse {
        var response = try await finish(question, .doesNotSay, engine: .none, documentFilename: documentFilename)
        response.note = try await notFoundNote(question, documentFilename: documentFilename, terms: terms)
        return response
    }

    func notFoundNote(_ question: String, documentFilename: String, terms: [String]? = nil) async throws -> String? {
        let questionTerms = terms ?? TextRules.subjectTerms(question).filter {
            !TextRules.summaryWords.contains($0) && !TextRules.topicWords.contains($0) && !TextRules.relationWords.contains($0)
        }
        var missing: [String] = []
        for term in questionTerms where term.count > 2 {
            if try await store.search(term, filename: documentFilename, limit: 1, requireAll: true).isEmpty { missing.append(term) }
        }
        let subjects = TextRules.mainSubjects(try await store.pagesForDocument(filename: documentFilename).map(\.text))
        let about = subjects.isEmpty ? "" : "This PDF is mostly about \(TextRules.naturalList(subjects))."

        if !missing.isEmpty {
            // Shown as the user typed it: "Arjun", not "arjun".
            let typed = question.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            let words = TextRules.naturalList(missing.map { term in
                "\u{201C}\(typed.first { $0.lowercased() == term } ?? term)\u{201D}"
            }, joiner: "or")
            let different = subjects.isEmpty ? "" : " \(about) Your question may be about a different book, story or chapter."
            return "\(words) is not mentioned anywhere in this PDF.\(different)"
        }
        return about.isEmpty ? nil : "No passage in this PDF answers this directly. \(about)"
    }

    /// Drafts with the on-device model when it is ready, validates every quote,
    /// and falls back to the extractive engine when the model fails, refuses,
    /// or words its quotes so differently that none can be verified.
    private func groundedAnswer(_ question: String, passages: [EvidencePassage], isSummary: Bool) async throws -> (GroundedAnswer, AnswerEngineKind) {
        var engine: any AnswerGenerating = modelStatus().isAvailable ? modelEngine : fallbackEngine
        var draft: DraftAnswer
        do {
            draft = try await engine.draft(question: question, passages: passages, isSummary: isSummary)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard engine.kind != fallbackEngine.kind else { throw error }
            engine = fallbackEngine
            draft = try await engine.draft(question: question, passages: passages, isSummary: isSummary)
        }

        var answer = AnswerValidator.validate(draft, passages: passages, question: question, isSummary: isSummary)
        // An exam-style explanation must be written from the passages, not from
        // what the model already knows.
        if answer != .doesNotSay && engine.kind != fallbackEngine.kind
            && !TopicProfiler.isSupported(answer.answer, by: passages.map(\.match.text).joined(separator: " ") + " " + question, threshold: 0.6) {
            answer = .doesNotSay
        }
        if answer == .doesNotSay && engine.kind != fallbackEngine.kind {
            engine = fallbackEngine
            let fallback = try await engine.draft(question: question, passages: passages, isSummary: isSummary)
            answer = AnswerValidator.validate(fallback, passages: passages, question: question, isSummary: isSummary)
        }
        return (answer, engine.kind)
    }

    /// Pages per section of a long-PDF summary; also the most pages one
    /// summary request can send to the model.
    static let summaryPagesPerSection = 12
    /// Sections in a long-PDF summary (each is one model call).
    static let maxSummarySections = 8

    /// Summarizes a long PDF section by section so every part of it is
    /// covered, instead of only its first pages. Each section is validated on
    /// its own; the answer lists them in page order.
    private func sectionedSummary(_ question: String, pages: [PageMatch]) async throws -> (GroundedAnswer, AnswerEngineKind) {
        var parts: [String] = []
        var citations: [Citation] = []
        var usedModel = false
        for section in Self.summarySections(pages) {
            try Task.checkCancellation()
            let passages = Self.passages(for: Self.evenlySpaced(section, count: Self.summaryPagesPerSection), question: question, isSummary: true)
            let (answer, engine) = try await groundedAnswer(question, passages: passages, isSummary: true)
            guard answer != .doesNotSay, let first = section.first, let last = section.last else { continue }
            usedModel = usedModel || engine == .appleFoundationModel
            let range = first.pageNumber == last.pageNumber ? "Page \(first.pageNumber)" : "Pages \(first.pageNumber)–\(last.pageNumber)"
            // Keep each section short: the extractive engine quotes every page.
            let lines = answer.answer.split(separator: "\n").prefix(3).joined(separator: " ")
            parts.append("\(range): \(lines)")
            citations.append(contentsOf: answer.citations.prefix(3))
        }
        guard !citations.isEmpty else { return (.doesNotSay, .none) }
        return (GroundedAnswer(answer: parts.joined(separator: "\n"), citations: citations), usedModel ? .appleFoundationModel : .extractive)
    }

    /// Splits pages into at most `maxSummarySections` runs of consecutive pages.
    static func summarySections(_ pages: [PageMatch]) -> [[PageMatch]] {
        guard !pages.isEmpty else { return [] }
        let sectionCount = min(maxSummarySections, Int((Double(pages.count) / Double(summaryPagesPerSection)).rounded(.up)))
        let size = Int((Double(pages.count) / Double(sectionCount)).rounded(.up))
        return stride(from: 0, to: pages.count, by: size).map { Array(pages[$0..<min($0 + size, pages.count)]) }
    }

    /// Up to `count` pages spread evenly through `pages`, first and last included.
    static func evenlySpaced(_ pages: [PageMatch], count: Int) -> [PageMatch] {
        TopicProfiler.spread(pages, count: count)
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

    private func finish(_ question: String, _ answer: GroundedAnswer, engine: AnswerEngineKind, documentFilename: String, export: TableExport? = nil) async throws -> ChatResponse {
        let saved = try await store.saveChat(question: question, answer: answer, documentFilename: documentFilename, export: export)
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
