import Foundation
import FoundationModels

@Generable
nonisolated struct GeneratedTopicFacts {
    @Guide(description: "What the topic is in one or two words, for example character, person, bacteria, virus, disease, medicine, place, organization or idea. Empty if the passages do not say.")
    var kind: String

    @Guide(description: "Facts about the topic that the passages state. Empty if no passage is about the topic.", .maximumCount(8))
    var facts: [GeneratedTopicFact]

    @Guide(description: "Two short sentences in your own words about what the topic does or what happens to the topic in these passages. Use the names in the passages. Empty if no passage is about the topic.")
    var partSummary: String
}

@Generable
nonisolated struct GeneratedTopicFact {
    @Guide(description: "The number of the passage that states this fact, for example 1.")
    var source: Int

    @Guide(description: "One sentence copied word for word from that passage.")
    var quote: String

    @Guide(description: "The heading this fact belongs under.")
    var category: TopicFactCategory

    @Guide(description: "The fact in a few plain words, for example: Cousin of Meena. Only what the quote says.")
    var fact: String
}

@Generable
nonisolated struct GeneratedTopicOverview {
    @Guide(description: "A summary of four to six short sentences that uses only the given notes.")
    var overview: String
}

/// Apple's on-device model, used to pull facts about one topic out of the
/// passages that mention it and to introduce the topic from checked facts.
nonisolated struct FoundationModelTopicEngine: TopicFactGenerating {
    static let factInstructions = """
        You pull facts about one topic out of numbered PDF passages.
        Use only what the passages say. Never use outside knowledge.
        Every fact needs the number of the passage that states it and one sentence copied word for word from that passage.
        Useful facts: who or what the topic is, family and relationships, work or job, nature and traits, what the topic does or what happens to it,
        whether it is the hero or the villain (only when the passages make that clear), what it causes, signs and symptoms, treatment or prescription, and prevention.
        In a story, "he", "she" or "they" right after the topic's name usually means the topic.
        Skip anything that is not about the topic. If no passage is about the topic, return no facts.
        """

    static let overviewInstructions = """
        You write a short summary of one person or topic from notes taken from a PDF.
        The notes are in page order, from the start of the PDF to the end.
        Write four to six sentences, each under 25 words: who or what it is, the people it is linked to, \
        and what happens to it from the start to the end, in that order.
        Begin with the topic's name. Use the names, places and titles in the notes. Be specific, not poetic.
        Do not list the notes, do not join them with "and", and do not mention page numbers.
        Use only the notes. Do not add names, events or knowledge that are not in them.
        """

    func facts(topic: String, passages: [EvidencePassage]) async throws -> TopicFactDraft {
        do {
            return try await generateFacts(topic: topic, passages: passages)
        } catch where ModelErrors.isContextTooLong(error) {
            // Retry once with half the passages.
            return try await generateFacts(topic: topic, passages: Array(passages.prefix(max(1, passages.count / 2))))
        }
    }

    private func generateFacts(topic: String, passages: [EvidencePassage]) async throws -> TopicFactDraft {
        let session = LanguageModelSession(model: FoundationModelAnswerEngine.model, instructions: Self.factInstructions)
        let passageText = passages
            .map { "[\($0.source)] PDF page \($0.match.pageNumber)\n\($0.prompt)" }
            .joined(separator: "\n\n")
        let response = try await session.respond(
            to: "Topic: \(topic)\n\nPDF passages:\n\(passageText)",
            generating: GeneratedTopicFacts.self,
            options: GenerationOptions(sampling: .greedy)
        )
        return TopicFactDraft(
            kind: response.content.kind,
            facts: response.content.facts.map {
                .init(category: $0.category, fact: $0.fact, source: $0.source, quote: $0.quote)
            },
            summary: response.content.partSummary
        )
    }

    func overview(topic: String, kind: String, facts: [String]) async throws -> String {
        let session = LanguageModelSession(model: FoundationModelAnswerEngine.model, instructions: Self.overviewInstructions)
        let list = facts.map { "- \($0)" }.joined(separator: "\n")
        let what = kind.isEmpty ? "" : " (\(kind))"
        // Plain text, not a guided type: the permissive guardrails apply only to
        // plain text, and stories have fights and deaths the guided mode refuses.
        let response = try await session.respond(
            to: "Topic: \(topic)\(what)\n\nNotes:\n\(list)\n\nWrite the summary of \(topic) now, as one paragraph that begins with \"\(topic)\".",
            options: GenerationOptions(sampling: .greedy)
        )
        return response.content
    }
}

@Generable
nonisolated struct GeneratedEvidence {
    @Guide(description: "The number of the passage, for example 1.")
    var source: Int

    @Guide(description: "One sentence copied word for word from that passage that shows how the two are linked.")
    var quote: String
}

@Generable
nonisolated struct GeneratedRelationship {
    @Guide(description: "Sentences that show how the two are linked. Empty if no passage shows a link.", .maximumCount(4))
    var evidence: [GeneratedEvidence]

    @Guide(description: "How the two are linked. Use samePerson only when a passage says they are one person. Use unclear when the passages do not say.")
    var kind: RelationshipKind

    @Guide(description: "Two to four plain sentences that explain the link using only the passages.")
    var explanation: String
}

@Generable
nonisolated struct GeneratedQuestion {
    @Guide(description: "The number of the passage that answers the question, for example 1.")
    var source: Int

    @Guide(description: "One sentence copied word for word from that passage that answers the question.")
    var quote: String

    @Guide(description: "An exam question a teacher could ask, answered by that sentence.")
    var question: String
}

@Generable
nonisolated struct GeneratedQuestions {
    @Guide(description: "Exam questions about the most important points in the passages.", .maximumCount(5))
    var questions: [GeneratedQuestion]
}

extension FoundationModelTopicEngine: RelationshipGenerating, QuestionGenerating {
    static let relationshipInstructions = """
        You explain how two people or things in a PDF are linked, using only the numbered passages.
        Use only what the passages say. Never use outside knowledge.
        Quote the sentences that show the link, copied word for word.
        Say they are the same person only when a passage says so, for example "also known as".
        If the passages do not show a link, use unclear.
        """

    static let questionInstructions = """
        You are a teacher writing exam questions from numbered PDF passages.
        Ask about the most important points: definitions, causes, effects, people, events, reasons and steps.
        Every question must be answered by one sentence in a passage. Copy that sentence word for word.
        Use only what the passages say.
        """

    func relationship(first: String, second: String, passages: [EvidencePassage]) async throws -> RelationshipDraft {
        let session = LanguageModelSession(model: FoundationModelAnswerEngine.model, instructions: Self.relationshipInstructions)
        let passageText = passages
            .map { "[\($0.source)] PDF page \($0.match.pageNumber)\n\($0.prompt)" }
            .joined(separator: "\n\n")
        let response = try await session.respond(
            to: "How are \(first) and \(second) linked?\n\nPDF passages:\n\(passageText)",
            generating: GeneratedRelationship.self,
            options: GenerationOptions(sampling: .greedy)
        )
        return RelationshipDraft(
            kind: response.content.kind,
            explanation: response.content.explanation,
            evidence: response.content.evidence.map { .init(source: $0.source, quote: $0.quote) }
        )
    }

    func questions(passages: [EvidencePassage]) async throws -> [QuestionDraft] {
        let session = LanguageModelSession(model: FoundationModelAnswerEngine.model, instructions: Self.questionInstructions)
        let passageText = passages
            .map { "[\($0.source)] PDF page \($0.match.pageNumber)\n\($0.prompt)" }
            .joined(separator: "\n\n")
        let response = try await session.respond(
            to: "PDF passages:\n\(passageText)",
            generating: GeneratedQuestions.self,
            options: GenerationOptions(sampling: .greedy)
        )
        return response.content.questions.map { QuestionDraft(question: $0.question, source: $0.source, quote: $0.quote) }
    }
}
