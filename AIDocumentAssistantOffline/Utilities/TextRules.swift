import Foundation

/// Text helpers shared by local search and answer grounding. Ported from the
/// FastAPI backend (`document_store.py` / `main.py`) so behavior matches.
nonisolated enum TextRules {
    /// Words that carry no subject meaning in a question. Kept out of both the
    /// full-text query and the evidence check, so "What is the floor color?"
    /// requires "floor" in the cited page and is not answered by a wall-color page.
    static let ignoredWords: Set<String> = [
        "a", "an", "and", "are", "about", "as", "at", "be", "by", "can", "could",
        "color", "colors", "colour", "colours", "describe", "did", "do", "does",
        "explain", "for", "from", "give", "has", "have", "how", "i", "in", "is",
        "it", "its", "me", "of", "on", "or", "please", "s", "say", "says", "tell",
        "that", "the", "there", "this", "time", "to", "was", "were", "what",
        "whats", "when", "where", "which", "who", "why", "will", "with", "would",
        "you",
    ]

    /// Lowercased word tokens (letters and digits), in order.
    static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Meaningful question terms, de-duplicated, in order.
    static func subjectTerms(_ question: String) -> [String] {
        var seen = Set<String>()
        return tokens(question).filter { !ignoredWords.contains($0) && seen.insert($0).inserted }
    }

    /// Terms for the visible search box: subject terms, or every word when the
    /// query only contains ignored words (for example a search for "color").
    static func searchTerms(_ query: String) -> [String] {
        let terms = subjectTerms(query)
        if !terms.isEmpty { return terms }
        var seen = Set<String>()
        return tokens(query).filter { seen.insert($0).inserted }
    }

    /// Collapses whitespace and lowercases, for quote containment checks.
    static func normalise(_ text: String) -> String {
        collapseWhitespace(text).lowercased()
    }

    static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    static func isSummaryRequest(_ question: String) -> Bool {
        let lowered = question.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let phrases = [
            "summar", "overview", "key points", "main points", "brief", "tl;dr", "tldr",
            "what's in this", "whats in this", "what is in this", "what is this pdf",
            "what is this document", "what is this file", "what's this pdf", "what does this pdf contain",
        ]
        return phrases.contains { lowered.contains($0) }
    }

    /// Words that only ask for a summary or point at the whole PDF.
    static let summaryWords: Set<String> = [
        "summarize", "summarise", "summarized", "summarised", "summary", "summaries",
        "contain", "contains", "inside",
        "overview", "key", "main", "points", "point", "brief", "briefly", "tl", "dr",
        "tldr", "short", "quick", "document", "pdf", "file", "whole", "entire", "all",
        "page", "pages", "content", "contents", "provide", "write", "show",
    ]

    /// The topic of a summary request: "summary of round 1" gives ["round", "1"],
    /// "summarize this PDF" gives []. An empty topic means the whole PDF.
    static func summaryTopicTerms(_ question: String) -> [String] {
        subjectTerms(question).filter { !summaryWords.contains($0) }
    }

    /// Terms a page must contain before it can back an answer: the question's
    /// subject terms, or a summary's topic terms (none for a whole-PDF summary).
    static func evidenceTerms(_ question: String, isSummary: Bool) -> [String] {
        isSummary ? summaryTopicTerms(question) : subjectTerms(question)
    }

    /// True when every term appears in the page text as a word or word prefix,
    /// matching the FTS5 prefix search. Numbers must match a whole number, so
    /// "round 1" is not satisfied by "10" or "2021".
    static func pageContainsAllTerms(_ pageText: String, terms: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        let words = Set(tokens(pageText))
        return terms.allSatisfy { term in
            if term.allSatisfy(\.isNumber) { return words.contains(term) }
            return words.contains { $0.hasPrefix(term) }
        }
    }

    /// FTS5 MATCH expression with prefix terms, e.g. `"floor"* AND "gray"*`.
    static func ftsMatchQuery(_ query: String, requireAll: Bool) -> String {
        let terms = searchTerms(query)
        guard !terms.isEmpty else { return "" }
        return terms.map { "\"\($0)\"*" }.joined(separator: requireAll ? " AND " : " OR ")
    }

    /// A short window of text around the first query term.
    static func excerpt(_ text: String, query: String, width: Int = 280) -> String {
        let clean = collapseWhitespace(text)
        guard !clean.isEmpty else { return "" }
        let positions = searchTerms(query).compactMap { term -> Int? in
            guard let range = clean.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
            return clean.distance(from: clean.startIndex, to: range.lowerBound)
        }
        let position = positions.min() ?? 0
        let start = max(0, position - 90)
        let end = min(clean.count, start + width)
        let startIndex = clean.index(clean.startIndex, offsetBy: start)
        let endIndex = clean.index(clean.startIndex, offsetBy: end)
        var result = String(clean[startIndex..<endIndex])
        if start > 0 { result = "…" + result }
        if end < clean.count { result += "…" }
        return result
    }

    /// Splits page text into sentences using the system tokenizer.
    static func sentences(_ text: String) -> [String] {
        let clean = collapseWhitespace(text)
        var result: [String] = []
        clean.enumerateSubstrings(in: clean.startIndex..<clean.endIndex, options: .bySentences) { substring, _, _, _ in
            if let sentence = substring?.trimmingCharacters(in: .whitespacesAndNewlines), !sentence.isEmpty {
                result.append(sentence)
            }
        }
        return result.isEmpty && !clean.isEmpty ? [clean] : result
    }
}
