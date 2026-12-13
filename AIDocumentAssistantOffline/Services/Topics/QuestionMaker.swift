import Foundation

/// Answers "What questions can I ask?" / "important questions" with exam-style
/// questions drawn from the whole PDF. Each question keeps the sentence that
/// answers it, checked against the stored page, so the student can look it up.
nonisolated struct QuestionMaker: Sendable {
    let store: LocalDocumentStore
    /// nil when the on-device model is not available.
    let engine: (any QuestionGenerating)?

    /// Parts of the PDF read (one model call each), spread from start to end.
    static let maxSections = 4
    static let charactersPerSection = 4_000
    static let maxQuestions = 12

    struct Result: Sendable {
        let answer: GroundedAnswer
        let usedModel: Bool
    }

    func make(documentFilename: String, progress: (@Sendable (String) -> Void)? = nil) async throws -> Result? {
        let pages = try await store.pagesForDocument(filename: documentFilename)
        guard !pages.isEmpty else { return nil }
        let sections = DocumentAssistant.summarySections(pages)
        let chosen = TopicProfiler.spread(sections, count: Self.maxSections)

        var items: [(question: String, citation: Citation)] = []
        var usedModel = false
        for (index, section) in chosen.enumerated() {
            try Task.checkCancellation()
            progress?("Making questions: part \(index + 1) of \(chosen.count)…")
            let passages = Self.passages(section)
            var found: [(String, Citation)] = []
            if let engine, let drafts = try? await engine.questions(passages: passages) {
                found = Self.verify(drafts, passages: passages)
                usedModel = usedModel || !found.isEmpty
            }
            if found.isEmpty { found = Self.extractiveQuestions(passages) }
            items.append(contentsOf: found.prefix(Self.maxQuestions / chosen.count + 1).map { (question: $0.0, citation: $0.1) })
        }

        var seen = Set<String>()
        let unique = items.filter { seen.insert(TextRules.normalise($0.question)).inserted }.prefix(Self.maxQuestions)
        guard !unique.isEmpty else { return nil }
        var lines = ["Practice questions from this PDF"]
        for (number, item) in unique.enumerated() {
            lines.append("\(number + 1). \(item.question) (p. \(item.citation.pageNumber))")
        }
        lines.append("")
        lines.append("Each answer is on the page shown. Ask any question here to get its answer.")
        return Result(answer: GroundedAnswer(answer: lines.joined(separator: "\n"), citations: unique.map(\.citation)), usedModel: usedModel)
    }

    /// The section's pages, evenly sampled and trimmed to fit one model call.
    static func passages(_ section: [PageMatch]) -> [EvidencePassage] {
        let pages = TopicProfiler.spread(section, count: 4)
        let share = max(400, charactersPerSection / max(pages.count, 1))
        return pages.enumerated().map { offset, page in
            let text = TextRules.collapseWhitespace(page.text)
            return EvidencePassage(source: offset + 1, match: page, prompt: String(text.prefix(share)))
        }
    }

    /// Keeps a question only when its answer sentence is in the passage and
    /// the question's words come from that passage.
    static func verify(_ drafts: [QuestionDraft], passages: [EvidencePassage]) -> [(String, Citation)] {
        var result: [(String, Citation)] = []
        for draft in drafts {
            var question = TextRules.collapseWhitespace(draft.question)
            guard question.count >= 8 else { continue }
            if !question.hasSuffix("?") && !question.hasSuffix(".") { question += "?" }
            let named = passages.filter { $0.source == draft.source }
            guard let passage = (named + passages).first(where: { AnswerValidator.verifiedQuote(draft.quote, in: $0.prompt) != nil }),
                  let quote = AnswerValidator.verifiedQuote(draft.quote, in: passage.prompt),
                  TopicProfiler.isSupported(question, by: passage.prompt, threshold: 0.6) else { continue }
            result.append((question, Citation(filename: passage.match.filename, pageNumber: passage.match.pageNumber, quote: quote)))
        }
        return result
    }

    private static let vagueSubjects: Set<String> = ["It", "This", "That", "These", "Those", "They", "He", "She", "There", "Here", "What", "Which", "Its", "His", "Her", "Their", "One"]

    /// Without the model: definition sentences ("Malaria is a disease that…")
    /// become "What is malaria?", cause sentences become "What does X cause?".
    static func extractiveQuestions(_ passages: [EvidencePassage]) -> [(String, Citation)] {
        let definition = try? NSRegularExpression(pattern: #"^([A-Z][\w'\- ]{1,40}?) (is|are|was|were|means|refers to) (a|an|the|one of|called|known as)\b"#)
        let cause = try? NSRegularExpression(pattern: #"^([A-Z][\w'\- ]{1,40}?) (causes|caused|leads to|led to|results in)\b"#)
        var result: [(String, Citation)] = []
        for passage in passages {
            for sentence in TextRules.sentences(passage.prompt) where sentence.count <= 300 {
                let range = NSRange(sentence.startIndex..., in: sentence)
                var question: String?
                var subjectText = ""
                if let match = definition?.firstMatch(in: sentence, range: range),
                   let subject = Range(match.range(at: 1), in: sentence), let verb = Range(match.range(at: 2), in: sentence) {
                    subjectText = String(sentence[subject])
                    let plural = ["are", "were"].contains(String(sentence[verb]))
                    question = "What \(plural ? "are" : "is") \(subjectText)?"
                } else if let match = cause?.firstMatch(in: sentence, range: range),
                          let subject = Range(match.range(at: 1), in: sentence) {
                    subjectText = String(sentence[subject])
                    question = "What does \(subjectText) cause?"
                }
                // "It is a…" or "This is the…" has no subject to ask about.
                let firstWord = subjectText.split(separator: " ").first.map(String.init) ?? ""
                guard let question, !vagueSubjects.contains(firstWord) else { continue }
                result.append((question, Citation(filename: passage.match.filename, pageNumber: passage.match.pageNumber, quote: sentence)))
                if result.count >= 4 { return result }
            }
        }
        return result
    }
}
