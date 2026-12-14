import Foundation
import FoundationModels

/// Headings of a topic summary ("Who is Ravi?", "Tell me about Streptococcus").
/// The same list serves people in a story and medical or technical terms: the
/// model, or the keyword rules, only fill the headings the PDF supports.
@Generable
nonisolated enum TopicFactCategory: String, CaseIterable, Sendable {
    case identity
    case relationships
    case work
    case traits
    case actions
    case role
    case effects
    case symptoms
    case treatment
    case prevention
    case other

    /// Heading shown in the answer.
    var heading: String {
        switch self {
        case .identity: return "Who / what"
        case .relationships: return "Relationships"
        case .work: return "Work"
        case .traits: return "Nature"
        case .actions: return "What happens"
        case .role: return "Role in the story"
        case .effects: return "What it causes"
        case .symptoms: return "Signs and symptoms"
        case .treatment: return "Treatment in the PDF"
        case .prevention: return "Prevention"
        case .other: return "More from the PDF"
        }
    }

    var isMedical: Bool { self == .symptoms || self == .treatment }
}

/// Facts an engine drafted from one batch of passages. Nothing here is trusted
/// until `TopicProfiler` has found each quote in the stored page text.
nonisolated struct TopicFactDraft: Sendable {
    struct Fact: Sendable {
        let category: TopicFactCategory
        let fact: String
        let source: Int
        let quote: String
    }

    var kind: String
    var facts: [Fact]
    /// One or two sentences on what happens to the topic in these passages.
    var summary: String = ""
}

/// A fact whose quote was found in the PDF.
nonisolated struct VerifiedTopicFact: Sendable, Hashable {
    let category: TopicFactCategory
    let fact: String
    let citation: Citation
}

/// Drafts topic facts and the short overview from verified facts.
nonisolated protocol TopicFactGenerating: Sendable {
    func facts(topic: String, passages: [EvidencePassage]) async throws -> TopicFactDraft
    func overview(topic: String, kind: String, facts: [String]) async throws -> String
}

/// How two people or things in a PDF are linked.
@Generable
nonisolated enum RelationshipKind: String, CaseIterable, Sendable {
    case family
    case friends
    case lovers
    case married
    case enemies
    case rivals
    case colleagues
    case acquaintances
    case samePerson
    case unclear

    var label: String {
        switch self {
        case .family: return "Family"
        case .friends: return "Friends"
        case .lovers: return "Lovers"
        case .married: return "Married"
        case .enemies: return "Enemies"
        case .rivals: return "Rivals"
        case .colleagues: return "Work together"
        case .acquaintances: return "Know each other"
        case .samePerson: return "The same person"
        case .unclear: return "Appear together, link not stated"
        }
    }
}

/// An unchecked relationship verdict: evidence points at passage numbers.
nonisolated struct RelationshipDraft: Sendable {
    struct Evidence: Sendable {
        let source: Int
        let quote: String
    }

    let kind: RelationshipKind
    let explanation: String
    let evidence: [Evidence]
}

/// A practice question and the passage that answers it.
nonisolated struct QuestionDraft: Sendable {
    let question: String
    let source: Int
    let quote: String
}

/// Drafts the link between two topics from passages that mention both.
nonisolated protocol RelationshipGenerating: Sendable {
    func relationship(first: String, second: String, passages: [EvidencePassage]) async throws -> RelationshipDraft
}

/// Drafts exam-style practice questions from passages.
nonisolated protocol QuestionGenerating: Sendable {
    func questions(passages: [EvidencePassage]) async throws -> [QuestionDraft]
}

/// An unchecked answer to a story question ("Who is the villain?", "What is
/// the moral?"). `name` must be one of the characters the app found, and the
/// evidence quotes must be in the story, before any of it is shown.
nonisolated struct StoryDraft: Sendable {
    struct Evidence: Sendable {
        let source: Int
        let quote: String
    }

    let name: String
    let answer: String
    let evidence: [Evidence]
}

/// Answers questions about a whole story from chosen sentences of it.
nonisolated protocol StoryGenerating: Sendable {
    /// `characters` lists the story's main names and how often each is used.
    func storyAnswer(question: String, characters: String, passages: [EvidencePassage]) async throws -> StoryDraft
}

/// Everything the study features need from the on-device model.
typealias StudyGenerating = TopicFactGenerating & RelationshipGenerating & QuestionGenerating & StoryGenerating
