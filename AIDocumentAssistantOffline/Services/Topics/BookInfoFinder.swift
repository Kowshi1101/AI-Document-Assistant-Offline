import Foundation

/// What a "who wrote this book?" style question asks for.
nonisolated enum BookInfoKind: Sendable, Equatable {
    case author, title, publisher, year
}

/// Answers questions about the book itself (author, title, publisher, year)
/// from its title, cover and copyright pages, not from the story. A word
/// search cannot do this: a title page says "By George R.R. Martin" and never
/// uses the word "author", while the story says "authority" hundreds of times.
nonisolated struct BookInfoFinder: Sendable {
    let store: LocalDocumentStore

    /// Cover, title and copyright pages are at the front; "About the author"
    /// and some copyright pages are at the back.
    static let frontPages = 12
    static let backPages = 6

    func find(_ kind: BookInfoKind, extraTerms: [String] = [], documentFilename: String) async throws -> GroundedAnswer? {
        let all = try await store.allPages(filename: documentFilename)
        guard !all.isEmpty else { return nil }
        let front = Array(all.prefix(Self.frontPages))
        let back = all.count > Self.frontPages ? Array(all.suffix(min(Self.backPages, all.count - Self.frontPages))) : []
        let pages = front + back

        switch kind {
        case .author, .title:
            let candidates = Self.authorCandidates(in: pages)
            let usable = kind == .title ? candidates.filter { $0.isByLine } : candidates
            guard let best = usable.max(by: { $0.score < $1.score }) else { return nil }
            // "Who wrote Game of Thrones?": the extra words must be on the title page.
            guard Self.mentions(extraTerms, in: [best.page] + Array(front.prefix(1))) else { return nil }
            return kind == .author ? Self.authorAnswer(best, pages: pages) : Self.titleAnswer(best)
        case .year:
            guard Self.mentions(extraTerms, in: Array(front.prefix(3))),
                  let found = Self.firstMatch(Self.yearPattern, in: pages) else { return nil }
            return GroundedAnswer(answer: "The year printed in this PDF is \(found.value).", citations: [found.citation])
        case .publisher:
            guard Self.mentions(extraTerms, in: Array(front.prefix(3))),
                  let found = Self.firstMatch(Self.publisherPattern, in: pages),
                  let name = Self.cleanName(found.value, allowCompany: true) else { return nil }
            return GroundedAnswer(answer: "The publisher is \(Self.displayName(name)).", citations: [found.citation])
        }
    }

    /// Shown under "The document does not say." when nothing was found.
    static func notFoundNote(_ kind: BookInfoKind) -> String {
        let what: String
        switch kind {
        case .author: what = "the author's name"
        case .title: what = "a title page"
        case .publisher: what = "the publisher"
        case .year: what = "a copyright or publication year"
        }
        return "The first \(frontPages) and last \(backPages) pages of this PDF do not show \(what). Some PDFs leave out the cover and copyright pages."
    }

    // MARK: Author

    struct Candidate {
        let name: String
        let page: PageMatch
        let quote: String
        let score: Int
        /// Found as "By <name>" on a title page, so the words before it are the title.
        let isByLine: Bool
        let byLocation: Int
        /// "By George R.R. Martin" exactly as printed (whitespace collapsed).
        let byText: String
    }

    /// One capitalised name part: "George", "Martin", "R.R.", "R.", "O'Brien".
    private static let nameToken = #"(?:[A-Z]\.(?:[ \t]?[A-Z]\.)*|[A-Z][A-Za-z'’\-]+\.?)"#
    private static var name: String { "(\(nameToken)(?:[ \t]+\(nameToken)){0,5})" }

    /// (pattern, weight, is a by-line). The name is capture group 1.
    private static var authorPatterns: [(String, Int, Bool)] {
        [
            (#"(?i:written|authored)\s+(?i:by)\s+"# + name, 5, false),
            (#"(?i:author)\s*[:\-–]\s*"# + name, 5, false),
            (name + #"\s+(?:is|was)\s+(?i:the)\s+(?i:author|writer)\b"#, 5, false),
            (#"(?:^|\n)[ \t]*(?i:by)[ \t]+"# + name, 5, true),
            (#"\b(?:By|BY)\s+"# + name, 4, true),
            (#"(?:(?i:copyright)\s*(?:©|\((?i:c)\))?|©|\((?i:c)\))\s*(?:(?:1[5-9]|20)\d{2}\s*,?\s*)*(?i:by)?\s*"# + name, 3, false),
        ]
    }

    /// Words that end a name ("By George R.R. Martin Contents Maps").
    private static let stopWords: Set<String> = [
        "contents", "copyright", "chapter", "table", "prologue", "introduction", "preface", "foreword", "published",
        "publisher", "edition", "illustrated", "illustrations", "maps", "map", "book", "books", "part", "volume",
        "dedication", "acknowledgments", "acknowledgements", "isbn", "the", "a", "an", "and", "of", "in", "for", "with",
        "all", "rights", "first", "printed", "cover", "new", "previous", "next", "page", "series", "author", "novel",
    ]

    /// Story titles, not author names ("By Ser Waymar Royce's order").
    private static let honorifics: Set<String> = [
        "ser", "sir", "lord", "lady", "king", "queen", "prince", "princess", "maester", "septon", "khal", "captain",
        "uncle", "aunt", "father", "mother", "god", "gods", "saint", "st", "mr", "mrs", "miss", "ms",
    ]

    /// "Random House", "Bantam Books": a company, not a person.
    private static let companyWords: Set<String> = [
        "house", "books", "press", "publishing", "publishers", "publications", "inc", "ltd", "llc", "group", "media",
        "company", "corporation", "corp", "co", "limited", "pvt", "university", "editions",
    ]

    /// Words before "by" that make the name someone other than the author.
    private static let otherRoles: Set<String> = [
        "edited", "translated", "illustrated", "illustrations", "cover", "design", "designed", "photographs", "photo",
        "photography", "introduction", "foreword", "narrated", "read", "compiled", "map", "maps", "art", "artwork",
    ]

    static func authorCandidates(in pages: [PageMatch]) -> [Candidate] {
        var candidates: [Candidate] = []
        for page in pages {
            let text = page.text
            let ns = text as NSString
            for (pattern, weight, isByLine) in authorPatterns {
                guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
                for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    let nameRange = match.range(at: 1)
                    guard nameRange.location != NSNotFound,
                          let cleaned = cleanName(ns.substring(with: nameRange), allowCompany: false) else { continue }
                    let before = TextRules.tokens(ns.substring(to: match.range.location)).last ?? ""
                    if otherRoles.contains(before) { continue }
                    // The name may have been cut ("... Martin Contents"); quote up to its end.
                    let nameEnd = nameRange.location + (ns.substring(with: nameRange) as NSString).range(of: lastWord(of: cleaned), options: .backwards).upperBound
                    let quote = snippet(ns, from: match.range.location, to: nameEnd)
                    let byText = TextRules.collapseWhitespace(ns.substring(with: NSRange(location: match.range.location, length: nameEnd - match.range.location)))
                    let repeats = pages.filter { $0.pageID != page.pageID && namePattern(cleaned)?.firstMatch(in: $0.text, range: NSRange(location: 0, length: ($0.text as NSString).length)) != nil }.count
                    let score = weight * 10 + min(repeats, 3) * 12 + (page.pageNumber <= 5 ? 4 : 0) - page.pageNumber / 50
                    candidates.append(Candidate(name: cleaned, page: page, quote: quote, score: score, isByLine: isByLine, byLocation: match.range.location, byText: byText))
                }
            }
        }
        return candidates
    }

    private static func authorAnswer(_ best: Candidate, pages: [PageMatch]) -> GroundedAnswer {
        let name = displayName(best.name)
        var citations = [Citation(filename: best.page.filename, pageNumber: best.page.pageNumber, quote: best.quote)]
        // The cover usually prints the name again ("GEORGE R. R. MARTIN").
        if let regex = namePattern(best.name),
           let other = pages.first(where: { $0.pageID != best.page.pageID && regex.firstMatch(in: $0.text, range: NSRange(location: 0, length: ($0.text as NSString).length)) != nil }),
           let match = regex.firstMatch(in: other.text, range: NSRange(location: 0, length: (other.text as NSString).length)) {
            let ns = other.text as NSString
            citations.append(Citation(filename: other.filename, pageNumber: other.pageNumber, quote: snippet(ns, from: match.range.location, to: match.range.upperBound)))
        }
        citations.sort { $0.pageNumber < $1.pageNumber }
        return GroundedAnswer(answer: "The author is \(name).", citations: citations)
    }

    /// The words just before "By <author>" on the title page.
    private static func titleAnswer(_ best: Candidate) -> GroundedAnswer? {
        let ns = best.page.text as NSString
        let before = TextRules.collapseWhitespace(ns.substring(to: best.byLocation))
        // Start after the last sentence end, so a quoted review is not part of the title.
        let start = before.lastIndex(where: { ".!?\"”".contains($0) }).map { before.index(after: $0) } ?? before.startIndex
        let words = before[start...].split(separator: " ").suffix(15)
        guard !words.isEmpty, words.joined().contains(where: \.isLetter) else { return nil }
        let title = words.joined(separator: " ")
        let quote = title + " " + best.byText
        guard TextRules.normalise(best.page.text).contains(TextRules.normalise(quote)) else { return nil }
        return GroundedAnswer(
            answer: "The title page says \u{201C}\(title)\u{201D}, by \(displayName(best.name)).",
            citations: [Citation(filename: best.page.filename, pageNumber: best.page.pageNumber, quote: quote)]
        )
    }

    // MARK: Year and publisher

    private static let yearPattern = #"(?i:copyright|first published|published in|published|©|\(c\))[^0-9\n]{0,15}((?:1[5-9]|20)\d{2})\b"#
    private static var publisherPattern: String { #"(?i:published by|publisher\s*[:\-–])\s+"# + name }

    private static func firstMatch(_ pattern: String, in pages: [PageMatch]) -> (value: String, citation: Citation)? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        for page in pages {
            let ns = page.text as NSString
            guard let match = regex.firstMatch(in: page.text, range: NSRange(location: 0, length: ns.length)),
                  match.range(at: 1).location != NSNotFound else { continue }
            let value = ns.substring(with: match.range(at: 1))
            let quote = snippet(ns, from: match.range.location, to: match.range.upperBound)
            return (value, Citation(filename: page.filename, pageNumber: page.pageNumber, quote: quote))
        }
        return nil
    }

    // MARK: Helpers

    /// Trims stop words off a captured name; nil when it is not a person's name.
    static func cleanName(_ raw: String, allowCompany: Bool) -> String? {
        var kept: [String] = []
        for part in raw.split(whereSeparator: \.isWhitespace).map(String.init) {
            let word = part.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".'’"))
            // "Lotus Books" is a publisher's name, not the end of one.
            if stopWords.contains(word) && !(allowCompany && companyWords.contains(word)) { break }
            if word.hasSuffix("'s") || word.hasSuffix("’s") { kept.append(part); break }
            kept.append(part)
        }
        // "Lotus Books." ends a sentence; "K." is an initial and keeps its dot.
        if let last = kept.last, last.hasSuffix("."), last.filter(\.isLetter).count > 1, !last.dropLast().contains(".") {
            kept[kept.count - 1] = String(last.dropLast())
        }
        guard let first = kept.first?.lowercased().trimmingCharacters(in: .punctuationCharacters),
              !honorifics.contains(first) else { return nil }
        // A possessive ("Robb's side") is narrative, not a by-line.
        if kept.contains(where: { $0.hasSuffix("'s") || $0.hasSuffix("’s") }) { return nil }
        let words = kept.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        if !allowCompany && words.contains(where: companyWords.contains) { return nil }
        let full = kept.filter { $0.filter(\.isLetter).count >= 2 }
        guard allowCompany ? !full.isEmpty : (kept.count >= 2 && !full.isEmpty) else { return nil }
        return kept.joined(separator: " ")
    }

    /// "GEORGE R. R. MARTIN" → "George R. R. Martin"; mixed case is kept.
    static func displayName(_ name: String) -> String {
        guard name == name.uppercased() else { return name }
        return name.split(separator: " ").map { word in
            word.count > 2 && !word.contains(".") ? word.prefix(1) + word.dropFirst().lowercased() : String(word)
        }.joined(separator: " ")
    }

    private static func lastWord(of name: String) -> String {
        String(name.split(separator: " ").last ?? Substring(name))
    }

    /// Matches the name's letters with any spaces or dots between them, so
    /// "George R.R. Martin" also finds "GEORGE R. R. MARTIN".
    private static func namePattern(_ name: String) -> NSRegularExpression? {
        let letters = name.lowercased().filter(\.isLetter)
        guard letters.count >= 4 else { return nil }
        let body = letters.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"[\s.]*"#)
        return try? NSRegularExpression(pattern: "(?<![A-Za-z])" + body + "(?![A-Za-z])", options: .caseInsensitive)
    }

    /// The match plus a few words before it, whitespace collapsed, cut at word
    /// boundaries, so it is an exact (normalised) substring of the page.
    private static func snippet(_ text: NSString, from start: Int, to end: Int) -> String {
        let lead = max(0, start - 60)
        var prefix = text.substring(with: NSRange(location: lead, length: start - lead))
        if lead > 0, let space = prefix.firstIndex(where: \.isWhitespace) { prefix = String(prefix[space...]) }
        // Keep only the current line of a title page.
        if let newline = prefix.lastIndex(where: \.isNewline) { prefix = String(prefix[prefix.index(after: newline)...]) }
        let body = text.substring(with: NSRange(location: start, length: max(0, end - start)))
        return TextRules.collapseWhitespace(prefix + body)
    }

    private static func mentions(_ terms: [String], in pages: [PageMatch]) -> Bool {
        terms.isEmpty || TextRules.pageContainsAllTerms(pages.map(\.text).joined(separator: " "), terms: terms)
    }
}
