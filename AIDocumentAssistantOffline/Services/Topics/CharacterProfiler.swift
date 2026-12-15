import Foundation

/// Answers "Who is Arya Stark?" with a character card instead of a pile of
/// scenes:
///
/// - Who: how the book's character list describes them, a line that says
///   what they are ("Ser Jaime Lannister was twin to Queen Cersei"), and the
///   titles the book gives them (Prince, Lord);
/// - Family: from the character list and story lines (see `RelativeFinder`);
/// - Often with: the people named most often in the same lines;
/// - In the story: a few key moments, spread from the start of the book to
///   the end, in page order.
///
/// With the on-device model, a short summary is written from these notes
/// only, and kept only where its words come from them.
nonisolated struct CharacterProfiler: Sendable {
    let store: LocalDocumentStore
    /// nil when the on-device model is not available.
    let engine: (any TopicFactGenerating)?

    struct Profile: Sendable {
        let answer: GroundedAnswer
        let note: String?
        let usedModel: Bool
    }

    static let maxMoments = 6
    static let maxCitations = 14

    /// nil when the terms are not a person's name in this PDF ("white
    /// walkers", "Winterfell"), so the usual topic answer is given.
    func profile(terms rawTerms: [String], documentFilename: String, progress: (@Sendable (String) -> Void)? = nil) async throws -> Profile? {
        guard (1...3).contains(rawTerms.count) else { return nil }
        let pages = try await store.pagesForDocument(filename: documentFilename)
        let index = NameIndex(pages: pages)
        var terms = rawTerms
        var notes: [String] = []
        if let fixed = index.corrected(terms) {
            terms = fixed.terms
            notes.append(RelativeFinder.spellingNote(fixed.changes))
        }
        guard let first = terms.first, index.isName(first, minimum: 3), !index.isMostlyPlaceOrSurname(first) else { return nil }

        // "Who is Jon?": the Jon the book means when it says just "Jon"
        // (Jon Snow), not the one always named in full (Jon Arryn).
        var surname = terms.count > 1 ? terms.last : nil
        let entries = RelativeFinder.listEntries(pages)
        var otherPeople: [String] = []
        if surname == nil, let choice = Self.likelySurname(of: first, pages: pages, index: index, listed: Self.listedNames(entries)) {
            surname = choice.surname
            otherPeople = choice.others
            if !choice.others.isEmpty {
                let names = choice.others.map { "\(first.capitalized) \($0.capitalized)" }
                notes.append("This PDF has more than one \(first.capitalized) (also \(TextRules.naturalList(names))); this is about \(first.capitalized) \(choice.surname.capitalized).")
            }
        }
        let shortForms = Self.sameNameForms(of: first, pages: pages, index: index)
        let aliases = index.otherNames(first: first, surname: surname).filter { !shortForms.contains($0) }
        let display = ([first] + (surname.map { [$0] } ?? [])).map(\.capitalized).joined(separator: " ")
        var person = RelativeFinder.Person(display: display, firstNames: [first] + aliases + shortForms, surname: surname)
        person.standalone = shortForms
        let otherNames = aliases + shortForms
        if !otherNames.isEmpty {
            notes.append("This PDF also calls \(display) \(TextRules.naturalList(otherNames.map { "\u{201C}\($0.capitalized)\u{201D}" }, joiner: "or")).")
        }
        guard let regex = try? NSRegularExpression(pattern: RelativeFinder.personPattern(person)) else { return nil }

        progress?("Reading about \(display)…")
        let mentions = Self.mentions(pages, regex: regex, others: otherPeople.map { "\(first.capitalized) \($0.capitalized)" },
                                     fullName: surname.map { "\(first.capitalized) \($0.capitalized)" })
        guard !mentions.isEmpty else { return nil }

        var citations: [Citation] = []
        func cite(_ citation: Citation) {
            if !citations.contains(citation) && citations.count < Self.maxCitations { citations.append(citation) }
        }

        // Who
        var who: [String] = []
        for (text, citation) in Self.listDescriptions(pages, person: person) {
            who.append("• \(text) (p. \(citation.pageNumber))")
            cite(citation)
        }
        for citation in Self.describingLines(mentions, regex: regex) {
            who.append("• \(citation.quote) (p. \(citation.pageNumber))")
            cite(citation)
        }
        if let titles = Self.titles(mentions, person: person) {
            who.append("• Called \(titles) in the book")
        }

        // Family
        var family: [String] = []
        var relatives = RelativeFinder.fromLists(pages, person: person, wanted: Set(Relation.family))
        relatives += RelativeFinder.fromSentences(pages, person: person, wanted: Set(Relation.family), index: index)
        relatives = RelativeFinder.deduplicated(relatives, person: person)
        for relation in Relation.family {
            let named = relatives.filter { $0.relation == relation }
            guard !named.isEmpty else { continue }
            family.append("• \(relation.label): \(TextRules.naturalList(named.map(RelativeFinder.describe)))")
            named.prefix(3).forEach { cite($0.citation) }
        }

        // Often with
        var familyWords = RelativeFinder.familyWords(pages, person: person)
        for relative in relatives { familyWords.formUnion(TextRules.tokens(relative.name)) }
        let often = RelativeFinder.oftenTogether(pages, person: person, index: index, family: familyWords, limit: 6) ?? []

        // In the story
        let moments = Self.moments(mentions, regex: regex, count: Self.maxMoments)
        moments.forEach(cite)

        guard !who.isEmpty || !family.isEmpty || !moments.isEmpty else { return nil }

        // A short summary from these notes only.
        var summary = ""
        var usedModel = false
        if let engine {
            progress?("Writing about \(display)…")
            let noteLines = who.map { Self.plain($0) } + family.map { Self.plain($0) }
                + (often.isEmpty ? [] : ["Often with: " + often.map(\.name).joined(separator: ", ")])
                + moments.map { "p. \($0.pageNumber): \($0.quote)" }
            if let text = try? await engine.overview(topic: display, kind: "character", facts: noteLines) {
                let evidence = (noteLines + [display, "character"]).joined(separator: " ")
                summary = TopicProfiler.supportedSentences(text, by: evidence, about: first)
                usedModel = !summary.isEmpty
            }
        }

        var lines = ["\(display) (character)"]
        if !summary.isEmpty { lines.append(summary) }
        if !who.isEmpty { lines += ["", "Who"] + who }
        if !family.isEmpty { lines += ["", "Family"] + family }
        if !often.isEmpty {
            lines += ["", "Often with", "• \(TextRules.naturalList(often.map(\.name))) (named most often in the same lines)"]
        }
        if !moments.isEmpty {
            lines += ["", "In the story"] + moments.map { "• \($0.quote) (p. \($0.pageNumber))" }
        }
        let pagesWith = Set(mentions.map(\.page.pageNumber))
        lines += ["", "Named in \(mentions.count) lines on \(pagesWith.count) pages."]
        return Profile(
            answer: GroundedAnswer(answer: lines.joined(separator: "\n"), citations: citations),
            note: notes.isEmpty ? nil : notes.joined(separator: " "),
            usedModel: usedModel
        )
    }

    /// A card line without its bullet and page: "Called Prince in the book".
    private static func plain(_ line: String) -> String {
        var text = line.hasPrefix("• ") ? String(line.dropFirst(2)) : line
        if let range = text.range(of: #" \(p\. \d+\)$"#, options: .regularExpression) { text.removeSubrange(range) }
        return text
    }

    /// Page numbers whose text matches a pattern.
    private static func pages(_ pages: [PageMatch], matching pattern: String) -> Set<Int> {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return Set(pages.filter { regex.firstMatch(in: $0.text, range: NSRange($0.text.startIndex..., in: $0.text)) != nil }.map(\.pageNumber))
    }

    /// The surname meant when the book writes the first name alone, and the
    /// other people with the same first name. Scored by how often the first
    /// name stands alone on pages that also have the full name.
    /// Every name in the character lists, lowercased words: [["jon", "arryn"], …].
    static func listedNames(_ entries: [RelativeFinder.ListEntry]) -> [[String]] {
        entries.flatMap { entry in
            [entry.head] + entry.relatives.map(\.0.name) + entry.members.map(\.name)
        }
        .map { TextRules.tokens($0).filter { !TextRules.nameTitles.contains($0) } }
    }

    static func likelySurname(of first: String, pages: [PageMatch], index: NameIndex, listed: [[String]] = []) -> (surname: String, others: [String])? {
        let prefix = first + " "
        let candidates = index.pairs
            .filter { $0.key.hasPrefix(prefix) && $0.value >= 2 }
            .map { String($0.key.dropFirst(prefix.count)) }
            .filter { index.isMostlyPlaceOrSurname($0) }
        guard !candidates.isEmpty else { return nil }
        let name = NSRegularExpression.escapedPattern(for: first.capitalized)
        guard let alone = try? NSRegularExpression(pattern: #"\b"# + name + #"\b(?!\s+[A-Z][a-z])"#) else { return nil }
        var aloneCount: [Int: Int] = [:]
        for page in pages where page.text.contains(first.capitalized) {
            aloneCount[page.pageNumber] = alone.numberOfMatches(in: page.text, range: NSRange(page.text.startIndex..., in: page.text))
        }
        var pagesOf: [String: Set<Int>] = [:]
        for candidate in candidates {
            pagesOf[candidate] = Self.pages(pages, matching: #"\b"# + name + #"\s+"# + NSRegularExpression.escapedPattern(for: candidate.capitalized) + #"\b"#)
        }
        let scored = candidates.map { candidate in (candidate, pagesOf[candidate, default: []].reduce(0) { $0 + aloneCount[$1, default: 0] }) }
        guard let best = scored.max(by: { ($0.1, $1.0) < ($1.1, $0.0) }), best.1 > 0 else { return nil }
        // Another surname is another person only when the character list
        // names them ("JON ARRYN"); "Daenerys Stormborn" is a byname.
        let others = candidates.filter { candidate in
            candidate != best.0 && listed.contains { $0.contains(first) && $0.contains(candidate) }
        }
        .sorted { index.pairs[prefix + $0, default: 0] > index.pairs[prefix + $1, default: 0] }
        return (best.0, Array(others.prefix(3)))
    }

    /// Short and long forms of one name that the book uses on the same pages:
    /// "Dany" for "Daenerys", "Bran" for "Brandon".
    static func sameNameForms(of first: String, pages: [PageMatch], index: NameIndex) -> [String] {
        func isSubsequence(_ short: String, _ long: String) -> Bool {
            var rest = Substring(long)
            for character in short {
                guard let found = rest.firstIndex(of: character) else { return false }
                rest = rest[rest.index(after: found)...]
            }
            return true
        }
        let candidates = index.capitalised.keys.filter { other in
            guard other != first, other.prefix(2) == first.prefix(2), index.isName(other, minimum: 5) else { return false }
            let (short, long) = other.count < first.count ? (other, first) : (first, other)
            return (3...5).contains(short.count) && long.count > short.count && isSubsequence(short, long)
        }
        let name = NSRegularExpression.escapedPattern(for: first.capitalized)
        let firstPages = Self.pages(pages, matching: #"\b"# + name + #"\b"#)
        return candidates.filter { other in
            let otherPages = Self.pages(pages, matching: #"\b"# + NSRegularExpression.escapedPattern(for: other.capitalized) + #"\b"#)
            // The long form's pages nearly always have the short form too.
            let longPages = other.count > first.count ? otherPages : firstPages
            return longPages.count >= 3 && Double(longPages.intersection(other.count > first.count ? firstPages : otherPages).count) >= 0.5 * Double(longPages.count)
        }
        .sorted()
    }

    // MARK: Mentions

    struct Mention: Sendable {
        let page: PageMatch
        let sentence: String
    }

    /// Lines that name the person. With other people of the same first name
    /// ("Jon Arryn"), a line right after one of them is left out: its "Jon"
    /// may be them.
    static func mentions(_ pages: [PageMatch], regex: NSRegularExpression, others: [String] = [], fullName: String? = nil) -> [Mention] {
        var result: [Mention] = []
        for page in pages {
            guard regex.firstMatch(in: page.text, range: NSRange(page.text.startIndex..., in: page.text)) != nil else { continue }
            var recent: [String] = []
            for sentence in TextRules.sentences(page.text) {
                defer { recent = Array((recent + [sentence]).suffix(2)) }
                guard regex.firstMatch(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)) != nil else { continue }
                if others.contains(where: { other in (recent + [sentence]).contains { $0.contains(other) } }) { continue }
                // On a page about the other Jon, a bare "Jon" is likely them.
                if let full = fullName, !sentence.contains(full), others.contains(where: { page.text.contains($0) }) { continue }
                result.append(Mention(page: page, sentence: sentence))
            }
        }
        return result
    }

    // MARK: Who

    /// How the character list describes them: "Lord of Winterfell, Warden of
    /// the North", or "In Eddard Stark's family: the younger daughter, a girl of nine".
    static func listDescriptions(_ pages: [PageMatch], person: RelativeFinder.Person) -> [(String, Citation)] {
        var result: [(String, Citation)] = []
        let calledName = "called " + person.firstNames[0]
        for entry in RelativeFinder.listEntries(pages) {
            if RelativeFinder.matches(entry.head, person: person, exact: false), let item = entry.headItem {
                var description = item.text
                if description.hasPrefix(entry.head) { description.removeFirst(entry.head.count) }
                description = description.trimmingCharacters(in: CharacterSet(charactersIn: " ,}"))
                if !description.isEmpty {
                    result.append((description, Citation(filename: item.page.filename, pageNumber: item.page.pageNumber, quote: item.text)))
                }
            }
            for (name, item) in entry.members + entry.relatives.map({ ($0.0.name, $0.1) })
            where RelativeFinder.matches(name, person: person, exact: true) || item.text.lowercased().contains(calledName) {
                let description = withoutCapitalNames(item.text)
                guard !description.isEmpty else { continue }
                let head = RelativeFinder.displayName(entry.head)
                let citation = Citation(filename: item.page.filename, pageNumber: item.page.pageNumber, quote: RelativeFinder.quote(item.text))
                guard !result.contains(where: { $0.1 == citation }) else { continue }
                result.append(("In \(head)\u{2019}s family: \(description)", citation))
            }
        }
        // A name listed as someone's child and as someone else's brother: keep the first two.
        return Array(result.prefix(2))
    }

    /// "his bastard son, JON SNOW, a boy of fourteen" → "his bastard son, a boy of fourteen".
    private static func withoutCapitalNames(_ text: String) -> String {
        let cleaned = text.replacingOccurrences(of: #"\{?\b[A-Z][A-Z’'\-]+(?:\s+[A-Z][A-Z’'\-]+)*\b\}?"#, with: "", options: .regularExpression)
        return TextRules.collapseWhitespace(cleaned.replacingOccurrences(of: #"(\s*,\s*)+"#, with: ", ", options: .regularExpression))
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
    }

    /// Lines that say what the person is: "Ser Jaime Lannister was twin to
    /// Queen Cersei…", "Sansa is Ned's daughter".
    static func describingLines(_ mentions: [Mention], regex: NSRegularExpression, limit: Int = 2) -> [Citation] {
        let linking = try? NSRegularExpression(pattern: #"^\s*(?:is|was|had been|has been)\s+(?:a|an|the|his|her|their|twin|only|one|lord|lady|king|queen|prince|princess|heir|son|daughter|brother|sister|wife|husband)\b"#)
        var result: [Citation] = []
        for mention in mentions where (40...220).contains(mention.sentence.count) {
            let sentence = mention.sentence
            guard !sentence.hasPrefix("\u{201C}"), !sentence.hasPrefix("\""), !sentence.contains("?"),
                  let match = regex.firstMatch(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)),
                  let range = Range(match.range, in: sentence) else { continue }
            // The name opens the sentence (after a title at most).
            guard sentence[..<range.lowerBound].trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let rest = String(sentence[range.upperBound...])
            guard linking?.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)) != nil else { continue }
            result.append(Citation(filename: mention.page.filename, pageNumber: mention.page.pageNumber, quote: sentence))
            if result.count >= limit { break }
        }
        return result
    }

    private static let titleWords = ["Lord", "Lady", "Ser", "King", "Queen", "Prince", "Princess", "Maester", "Septa", "Septon", "Khal", "Khaleesi", "Commander", "Captain"]

    /// "Prince Joffrey and King Joffrey": titles written before the name at least three times.
    static func titles(_ mentions: [Mention], person: RelativeFinder.Person) -> String? {
        let name = person.firstNames[0].capitalized
        var counts: [String: Int] = [:]
        for mention in mentions {
            for title in titleWords where mention.sentence.contains("\(title) \(name)") { counts[title, default: 0] += 1 }
        }
        let used = counts.filter { $0.value >= 3 && $0.value * 10 >= mentions.count }.sorted { $0.value > $1.value }.prefix(3).map { "\($0.key) \(name)" }
        return used.isEmpty ? nil : TextRules.naturalList(used, joiner: "or")
    }

    // MARK: In the story

    /// Words that mark something happening, not someone looking or thinking.
    private static let eventWords: Set<String> = [
        "killed", "kill", "died", "dead", "death", "married", "wed", "crowned", "named", "fled", "captured", "attacked",
        "saved", "swore", "sworn", "arrived", "left", "escaped", "became", "betrayed", "executed", "beheaded", "stabbed",
        "fought", "won", "lost", "born", "sent", "rode", "took", "gave", "found", "ordered", "commanded", "joined",
        "led", "freed", "burned", "hatched", "rescued", "struck", "slew", "murdered", "arrested", "imprisoned",
        "chose", "refused", "accepted", "declared", "pushed", "fell", "hanged", "wounded", "defeated", "returned",
    ]

    /// Lines where the person does something, one from each stretch of the
    /// book, so the moments run from start to end.
    static func moments(_ mentions: [Mention], regex: NSRegularExpression, count: Int) -> [Citation] {
        struct Candidate {
            let mention: Mention
            let score: Int
        }
        var candidates: [Candidate] = []
        for mention in mentions where (50...230).contains(mention.sentence.count) {
            let sentence = mention.sentence
            guard !sentence.hasPrefix("\u{201C}"), !sentence.hasPrefix("\""), !sentence.contains("?"),
                  !sentence.contains("\u{2014}"),
                  let match = regex.firstMatch(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)),
                  let range = Range(match.range, in: sentence) else { continue }
            // The person is who the line is about: named within its first few words.
            guard sentence[..<range.lowerBound].split(separator: " ").count <= 3 else { continue }
            let words = Set(TextRules.tokens(sentence))
            let events = words.intersection(eventWords).count
            guard events > 0 else { continue }
            candidates.append(Candidate(mention: mention, score: events * 10 - sentence.count / 40))
        }
        guard !candidates.isEmpty else { return [] }
        // One line from each stretch of pages, the most eventful in it.
        let pageNumbers = candidates.map(\.mention.page.pageNumber)
        let low = pageNumbers.min() ?? 0, high = pageNumbers.max() ?? 0
        let span = max(1, high - low + 1)
        var buckets: [Int: Candidate] = [:]
        for candidate in candidates {
            let bucket = min(count - 1, (candidate.mention.page.pageNumber - low) * count / span)
            if let best = buckets[bucket], best.score >= candidate.score { continue }
            buckets[bucket] = candidate
        }
        return buckets.keys.sorted().compactMap { buckets[$0] }.map {
            Citation(filename: $0.mention.page.filename, pageNumber: $0.mention.page.pageNumber, quote: $0.mention.sentence)
        }
    }
}
