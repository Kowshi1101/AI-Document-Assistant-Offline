import Foundation

/// Answers "Who are the sons and daughters of Ned Stark?", "Who is Catelyn's
/// father?", "Who are Jon Snow's close friends?" from two kinds of text:
///
/// - a character list ("EDDARD STARK, Lord of Winterfell, —his wife, LADY
///   CATELYN, —their children: —ROBB, …"), which many long books print at
///   the back; read both ways, so Catelyn's father is the head of the list
///   she is a daughter in;
/// - story sentences that link a name to the person ("Ned's father, Lord
///   Rickard", "Lord Eddard Stark dismounted and his ward Theon Greyjoy…").
///
/// Every name comes with the line it was read from. Friends and lovers are
/// rarely spelt out, so when no line calls anyone that, the people named
/// most often alongside the person are listed and labelled as such.
nonisolated struct RelativeFinder: Sendable {
    let store: LocalDocumentStore

    struct Finding: Sendable {
        let answer: GroundedAnswer
        let note: String?
    }

    struct Person: Sendable {
        /// "Ned Stark", as the question names them.
        let display: String
        /// Lowercased first names that mean this person: ["ned", "eddard"].
        let firstNames: [String]
        let surname: String?
        /// Short forms the book uses on their own ("Dany" for "Daenerys"),
        /// matched without the surname.
        var standalone: [String] = []
    }

    struct Relative: Equatable, Sendable {
        var name: String
        var relation: Relation
        /// "bastard son", "elder brother", when the text says more than the label.
        var detail: String?
        var citation: Citation
    }

    static let maxCitations = 8

    /// nil when the question's person is not a name in this PDF ("the mother
    /// of dragons"), so the question is answered the usual way.
    func find(_ request: RelativeRequest, documentFilename: String) async throws -> Finding? {
        let pages = try await store.pagesForDocument(filename: documentFilename)
        let index = NameIndex(pages: pages)
        var terms = request.person
        var notes: [String] = []
        if let fixed = index.corrected(terms) {
            terms = fixed.terms
            notes.append(Self.spellingNote(fixed.changes))
        }
        // Written like a name: once is enough ("KIRAN STONE" in a list), but
        // not a word that is mostly lower case ("the mother of dragons").
        guard let first = terms.first, index.isName(first, minimum: 1) else { return nil }
        let surname = terms.count > 1 ? terms.last : nil
        let aliases = index.otherNames(first: first, surname: surname)
        let person = Person(
            display: terms.map(\.capitalized).joined(separator: " "),
            firstNames: [first] + aliases,
            surname: surname
        )
        if !aliases.isEmpty {
            notes.append("This PDF also calls \(person.display) \(TextRules.naturalList(aliases.map { "\u{201C}\($0.capitalized)\u{201D}" }, joiner: "or")).")
        }

        let wanted = Set(request.relations)
        var found = Self.fromLists(pages, person: person, wanted: wanted)
        found += Self.fromSentences(pages, person: person, wanted: wanted, index: index)
        found = Self.deduplicated(found, person: person)

        var lines: [String] = []
        var citations: [Citation] = []
        func cite(_ citation: Citation) {
            if !citations.contains(citation) && citations.count < Self.maxCitations { citations.append(citation) }
        }
        for relation in request.relations {
            let named = found.filter { $0.relation == relation }
            if !named.isEmpty {
                lines.append("\(relation.label): \(TextRules.naturalList(named.map(Self.describe)))")
                named.forEach { cite($0.citation) }
            } else if [.friends, .lovers].contains(relation),
                      let often = Self.oftenTogether(pages, person: person, index: index, lovers: relation == .lovers,
                                                     family: Self.familyWords(pages, person: person)), !often.isEmpty {
                let what = relation == .friends ? "friends" : "lovers"
                lines.append("\(relation.label): no line calls anyone \(person.display)\u{2019}s \(what). Named most often alongside \(person.display): \(TextRules.naturalList(often.map(\.name)))")
                often.forEach { cite($0.citation) }
            } else if let lines2 = Self.linesMentioning(pages, person: person, relation: relation), !lines2.isEmpty {
                lines.append("\(relation.label): no name is given plainly. Lines that mention \(person.display) with \(relation.label.lowercased()):")
                lines2.forEach { cite($0) }
            } else {
                lines.append("\(relation.label): not named in this PDF")
            }
        }
        guard !citations.isEmpty else {
            let asked = TextRules.naturalList(request.relations.map { $0.label.lowercased() })
            notes.append("This PDF mentions \(person.display) but never names their \(asked).")
            return Finding(answer: .doesNotSay, note: notes.joined(separator: " "))
        }
        lines.insert(person.display, at: 0)
        return Finding(
            answer: GroundedAnswer(answer: lines.joined(separator: "\n"), citations: citations),
            note: notes.isEmpty ? nil : notes.joined(separator: " ")
        )
    }

    static func spellingNote(_ changes: [(from: String, to: String)]) -> String {
        let parts = changes.map { "\u{201C}\($0.to.capitalized)\u{201D} (this PDF never says \u{201C}\($0.from.capitalized)\u{201D})" }
        return "Showing \(TextRules.naturalList(parts))."
    }

    static func describe(_ relative: Relative) -> String {
        relative.detail.map { "\(relative.name) (\($0))" } ?? relative.name
    }

    // MARK: Character lists

    struct Item: Sendable {
        let text: String
        let page: PageMatch
    }

    /// One person's block in a character list: "EDDARD STARK, Lord of
    /// Winterfell, …" and everyone listed under them.
    struct ListEntry: Sendable {
        let head: String
        let headItem: Item?
        let relatives: [(Relative, Item)]
        /// Every name listed in the block, even under someone else in it:
        /// "PRINCESS DAENERYS, called Daenerys Stormborn".
        var members: [(name: String, item: Item)] = []
    }

    private enum Group: Equatable {
        case family(Relation)
        case other
    }

    /// Reads "—his wife, LADY CATELYN, —their children: —ROBB, …" lists.
    static func listEntries(_ pages: [PageMatch]) -> [ListEntry] {
        var entries: [ListEntry] = []
        var head: String?
        var headItem: Item?
        var relatives: [(Relative, Item)] = []
        var members: [(name: String, item: Item)] = []
        var group: Group?
        var nested = false
        var spouseFound = false

        func close() {
            if let head { entries.append(ListEntry(head: head, headItem: headItem, relatives: relatives, members: members)) }
            head = nil; headItem = nil; relatives = []; members = []; group = nil; nested = false; spouseFound = false
        }
        func add(_ names: [String], _ relation: Relation, detail: String?, item: Item) {
            for name in names {
                let citation = Citation(filename: item.page.filename, pageNumber: item.page.pageNumber, quote: quote(item.text))
                relatives.append((Relative(name: name, relation: relation, detail: detail, citation: citation), item))
            }
            if relation == .spouse { spouseFound = true }
        }

        for page in pages {
            let parts = page.text.components(separatedBy: "\u{2014}")
            guard parts.count >= 4 else { close(); continue }
            for (offset, raw) in parts.enumerated() {
                var text = TextRules.collapseWhitespace(raw)
                // Text before the first dash on a page may start a new list.
                if offset == 0 || head == nil {
                    if let found = headName(in: text), let start = text.range(of: found) {
                        close()
                        head = found
                        headItem = Item(text: quote(String(text[start.lowerBound...])), page: page)
                        continue
                    }
                    if offset == 0 && text.isEmpty { continue }
                }
                guard head != nil else { continue }
                var ends = false
                for marker in ["houses sworn", "principal houses", "Lesser houses", "Table of Contents", "Principal houses", "previous |", "next |"] {
                    if let range = text.range(of: marker) {
                        text = String(text[..<range.lowerBound])
                        ends = true
                    }
                }
                let item = Item(text: text, page: page)
                if let header = groupHeader(text) {
                    if case .family(let relation) = header, relation != .siblings, group == .family(.siblings) || nested {
                        nested = true
                    } else {
                        group = header
                        nested = false
                    }
                } else if let direct = directItem(text) {
                    let isSiblingGroup = group == .family(.siblings)
                    if group == .other {
                        // Household and bannermen: other people's families.
                    } else if isSiblingGroup && !direct.relations.contains(.siblings) {
                        nested = true
                    } else if direct.relations.contains(.spouse) && spouseFound && group != nil {
                        nested = true
                    } else {
                        nested = false
                        for relation in direct.relations { add(direct.names, relation, detail: direct.detail, item: item) }
                    }
                } else if let member = memberItem(text), group != .other {
                    members.append((member.name, item))
                }
                if groupHeader(text) == nil, directItem(text) == nil, let member = memberItem(text), case .family(let groupRelation)? = group {
                    if let labelled = member.relation {
                        if !nested || labelled == groupRelation {
                            nested = false
                            add([member.name], labelled, detail: member.detail, item: item)
                        }
                    } else if !nested {
                        add([member.name], groupRelation, detail: member.detail, item: item)
                    }
                }
                if ends { close() }
            }
        }
        close()
        return entries
    }

    static func fromLists(_ pages: [PageMatch], person: Person, wanted: Set<Relation>) -> [Relative] {
        let entries = listEntries(pages)
        var result: [Relative] = []
        for entry in entries {
            if matches(entry.head, person: person, exact: false) {
                result += entry.relatives.map(\.0).filter { wanted.contains($0.relation) }
            }
        }
        // Read the other way: Catelyn's father is the head of the list she is a daughter in.
        let calledName = "called " + person.firstNames[0]
        let asked = entries.flatMap { entry in
            entry.relatives.filter { matches($0.0.name, person: person, exact: true) || $0.1.text.lowercased().contains(calledName) }
                .map { (entry, $0) }
        }
        let exactly = asked.filter { candidate in
            candidate.1.1.text.lowercased().split(whereSeparator: { !$0.isLetter }).contains { $0 == person.firstNames[0] }
        }
        for (entry, (me, item)) in (exactly.isEmpty ? asked : exactly) {
            let headName = displayName(entry.head)
            let citation = Citation(filename: item.page.filename, pageNumber: item.page.pageNumber, quote: quote(item.text))
            let headCitation = entry.headItem.map { Citation(filename: $0.page.filename, pageNumber: $0.page.pageNumber, quote: $0.text) }
            func add(_ name: String, _ relation: Relation, _ citation: Citation) {
                if wanted.contains(relation) { result.append(Relative(name: name, relation: relation, detail: nil, citation: citation)) }
            }
            switch me.relation {
            case .children:
                add(headName, .parents, citation)
                for other in entry.relatives where other.0.relation == .children && other.0.name != me.name {
                    add(other.0.name, .siblings, other.0.citation)
                }
                // A bastard's mother is not the lord's wife.
                if !(me.detail ?? "").contains("bastard") {
                    for other in entry.relatives where other.0.relation == .spouse { add(other.0.name, .parents, other.0.citation) }
                }
            case .spouse:
                add(headName, .spouse, citation)
                for other in entry.relatives where other.0.relation == .children { add(other.0.name, .children, other.0.citation) }
            case .siblings:
                add(headName, .siblings, headCitation ?? citation)
                for other in entry.relatives where other.0.relation == .siblings && other.0.name != me.name {
                    add(other.0.name, .siblings, other.0.citation)
                }
            case .parents:
                add(headName, .children, citation)
            case .cousins, .friends, .lovers:
                add(headName, me.relation, citation)
            case .unclesAunts:
                add(headName, .nephewsNieces, citation)
            case .nephewsNieces:
                add(headName, .unclesAunts, citation)
            case .wards, .grandparents, .grandchildren:
                break
            }
        }
        return result
    }

    /// A list item quoted on its own: "his wife, LADY CATELYN, of House Tully".
    static func quote(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: " ,:;"))
        return trimmed.count > 220 ? String(trimmed.prefix(220)) : trimmed
    }

    private static let capsName = #"\{?((?:(?:[A-Z][A-Z’'\-]+)\s+){0,3}[A-Z][A-Z’'\-]+)\}?"#

    /// "EDDARD STARK, Lord of Winterfell": the name that starts a list.
    static func headName(in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: capsName + #",\s+(?:[A-Z][a-z]+|the\b|a\b)"#) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.matches(in: text, range: range).last,
              let name = Range(match.range(at: 1), in: text) else { return nil }
        let words = text[name].split(separator: " ")
        guard words.contains(where: { $0.count > 2 }), !words.contains("HOUSE") else { return nil }
        return String(text[name])
    }

    private static let otherGroups = [
        "household", "knight", "bannermen", "retainer", "court", "kingsguard", "counsel", "sworn", "guard",
        "lords", "servant", "men", "captain",
    ]

    /// "their children:" → children; "his household:" → other.
    private static func groupHeader(_ text: String) -> Group? {
        let lowered = text.trimmingCharacters(in: .whitespaces)
        guard lowered.hasSuffix(":"), let first = lowered.split(separator: " ").first,
              ["his", "her", "their"].contains(String(first)) else { return nil }
        let words = TextRules.tokens(lowered).dropFirst()
        if words.contains(where: { word in otherGroups.contains { word.hasPrefix($0) } }) { return .other }
        for word in words {
            if let relation = Relation.allCases.first(where: { $0.words.contains(word) }) { return .family(relation) }
        }
        return .other
    }

    /// "his bastard son, JON SNOW, a boy of fourteen" → [Jon Snow], [.children], "bastard son".
    private static func directItem(_ text: String) -> (names: [String], relations: [Relation], detail: String?)? {
        let pattern = #"^(?:his|her|their)\s+([a-z\- ]+?)\s*,\s*"# + capsName + #"((?:\s*(?:,|and|AND)\s+"# + capsName + #")*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let wordsRange = Range(match.range(at: 1), in: text),
              let nameRange = Range(match.range(at: 2), in: text) else { return nil }
        let phrase = String(text[wordsRange])
        // "twin sons" are sons, "sister and wife" is both: the last word of each part.
        var relations: [Relation] = []
        for part in phrase.components(separatedBy: " and ") {
            guard let word = part.split(separator: " ").last.map(String.init) else { continue }
            if let relation = Relation.allCases.first(where: { $0.words.contains(word) }), !relations.contains(relation) {
                relations.append(relation)
            }
        }
        guard !relations.isEmpty else { return nil }
        var names = [displayName(String(text[nameRange]))]
        if let restRange = Range(match.range(at: 3), in: text) {
            let rest = String(text[restRange])
            if let more = try? NSRegularExpression(pattern: capsName) {
                for extra in more.matches(in: rest, range: NSRange(rest.startIndex..., in: rest)) {
                    if let range = Range(extra.range(at: 1), in: rest), rest[range] != "AND" { names.append(displayName(String(rest[range]))) }
                }
            }
        }
        return (names, relations, detail(phrase))
    }

    /// "{BRANDON}, his elder brother, murdered…" → Brandon, siblings, "elder brother".
    private static func memberItem(_ text: String) -> (name: String, relation: Relation?, detail: String?)? {
        guard let regex = try? NSRegularExpression(pattern: "^" + capsName + #"\}?(?:,|$|\s+of\b)"#),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let nameRange = Range(match.range(at: 1), in: text) else { return nil }
        let name = displayName(String(text[nameRange]))
        let label = String(text[nameRange.upperBound...])
        let allWords = Relation.allCases.flatMap(\.words).sorted { $0.count > $1.count }.joined(separator: "|")
        if let labelRegex = try? NSRegularExpression(pattern: #"\b(?:his|her|their|the)\s+((?:[a-z]+\s+){0,2}?("# + allWords + #"))\b"#) {
            for found in labelRegex.matches(in: label, range: NSRange(label.startIndex..., in: label)) {
                guard let wordRange = Range(found.range(at: 2), in: label), let phraseRange = Range(found.range(at: 1), in: label) else { continue }
                let word = String(label[wordRange])
                if let relation = Relation.allCases.first(where: { $0.words.contains(word) }) {
                    return (name, relation, detail(String(label[phraseRange])))
                }
            }
        }
        if let called = label.range(of: #"^,\s*called\s+[A-Z][\p{L}]+"#, options: .regularExpression) {
            return (name, nil, String(label[called].dropFirst()).trimmingCharacters(in: .whitespaces))
        }
        return (name, nil, nil)
    }

    /// Keeps "bastard son" or "elder brother"; drops a plain "son".
    private static func detail(_ phrase: String) -> String? {
        let words = phrase.split(separator: " ")
        return words.count > 1 ? words.joined(separator: " ") : nil
    }

    /// "LADY CATELYN" → "Lady Catelyn"; "{BRANDON}" → "Brandon".
    static func displayName(_ caps: String) -> String {
        caps.trimmingCharacters(in: CharacterSet(charactersIn: "{} ,"))
            .split(separator: " ")
            .map { word in word.count <= 1 ? String(word) : word.prefix(1).uppercased() + word.dropFirst().lowercased() }
            .joined(separator: " ")
    }

    /// True when a name in the text is this person. `exact` asks for a name
    /// that has the person's surname or none at all ("Catelyn").
    static func matches(_ name: String, person: Person, exact: Bool) -> Bool {
        let words = TextRules.tokens(name).filter { !TextRules.nameTitles.contains($0) }
        guard words.contains(where: { person.firstNames.contains($0) }) else { return false }
        guard let surname = person.surname else { return true }
        if words.contains(surname) { return true }
        return exact && words.count == 1
    }

    // MARK: Story sentences

    static let titles = #"(?:(?:Lord|Lady|Ser|Sir|King|Queen|Prince|Princess|Maester|Septa|Uncle|Aunt|Mr\.?|Mrs\.?|Miss|Dr\.?)\s+)?"#
    private static let nameWord = #"\{?[A-Z][\p{L}\-]+\}?"#
    private static let adjectives = #"(?:(?:eldest|elder|younger|youngest|older|oldest|little|baby|bastard|trueborn|natural|half|twin|closest|close|best|dearest|dear|beloved|only|sole|surviving|second|third|first|infant|late|own|new|former|lady|lord|sworn|true|good|old|lady|lord|young)[\s\-]+){0,3}"#

    /// A regular expression for the person in running text: "Ned", "Lord
    /// Eddard Stark", "NED STARK", but not another Jon ("Jon Arryn").
    static func personPattern(_ person: Person) -> String {
        let surnameForms = person.surname.map { [$0.capitalized, $0.uppercased()] } ?? []
        let alone = [person.firstNames[0]] + person.standalone
        let asked = alone.flatMap { [$0.capitalized, $0.uppercased()] }.joined(separator: "|")
        let surnames = surnameForms.joined(separator: "|")
        // The asked name alone counts ("Ned"); another name for them only with
        // the surname ("Eddard Stark"), since a book can have two Eddards.
        let aliases = person.firstNames.dropFirst().filter { !person.standalone.contains($0) }
            .flatMap { [$0.capitalized, $0.uppercased()] }.joined(separator: "|")
        let personPattern = titles + "(?:(?:" + asked + ")" + (surnames.isEmpty ? "" : "(?:\\s+(?:" + surnames + "))?")
            + (aliases.isEmpty || surnames.isEmpty ? "" : "|(?:" + aliases + ")\\s+(?:" + surnames + ")") + #")\b"#
        // A different surname right after the first name is someone else: "Jon Arryn".
        let notOther = surnameForms.isEmpty ? "" : #"(?!\s+[A-Z][a-z]+\b(?<!"# + surnameForms[0] + "))"
        return personPattern + notOther
    }

    static func fromSentences(_ pages: [PageMatch], person: Person, wanted: Set<Relation>, index: NameIndex) -> [Relative] {
        let forms = person.firstNames.flatMap { [$0.capitalized, $0.uppercased()] }
        let p = personPattern(person)
        let name = "(" + titles + nameWord + #"(?:\s+"# + nameWord + ")?)"
        let names = "(" + titles + nameWord + #"(?:\s+"# + nameWord + #")?(?:(?:,\s*|\s+and\s+|,\s+and\s+)"# + titles + nameWord + #"(?:\s+"# + nameWord + "){0,1}){0,5})"
        let clause = #"(?:\s[^,.;:!?—“”"]{1,40},){0,2}"#

        let allWords = Relation.allCases.flatMap(\.words).sorted { $0.count > $1.count }
        let rel = "(" + adjectives + "(" + allWords.joined(separator: "|") + "))"

        struct Rule {
            let pattern: String
            /// Capture group holding the name(s), and the relation phrase.
            let namesGroup: Int
            let phraseGroup: Int
            let wordGroup: Int
            /// The relation is stated from the other side ("Ned, son of Rickard").
            let inverse: Bool
            let needsFirstName: Bool
        }
        let rules = [
            // "Ned's father, Lord Rickard"
            Rule(pattern: p + #"['’]s\s+"# + rel + #",?\s+"# + names, namesGroup: 3, phraseGroup: 1, wordGroup: 2, inverse: false, needsFirstName: false),
            // "Lord Rickard Stark, Ned's father"
            Rule(pattern: name + "," + clause + #"\s+(?:and\s+)?"# + p + #"['’]s\s+"# + rel + #"\b"#, namesGroup: 1, phraseGroup: 2, wordGroup: 3, inverse: false, needsFirstName: false),
            // "Theon Greyjoy, a ward of Lord Eddard Stark"
            Rule(pattern: name + "," + clause + #"\s+(?:the\s+|a\s+|an\s+)?"# + rel + #"\s+(?:of|to)\s+"# + p, namesGroup: 1, phraseGroup: 2, wordGroup: 3, inverse: false, needsFirstName: false),
            // "Lord Eddard Stark dismounted and his ward Theon Greyjoy"
            Rule(pattern: p + #"[^A-Z.;!?“”"]{0,50}?\b(?:his|her)\s+"# + rel + #",?\s+"# + names, namesGroup: 3, phraseGroup: 1, wordGroup: 2, inverse: false, needsFirstName: true),
            // "Ned, son of Lord Rickard"
            Rule(pattern: p + #",\s+(?:the\s+|a\s+)?"# + rel + #"\s+(?:of|to)\s+"# + name, namesGroup: 3, phraseGroup: 1, wordGroup: 2, inverse: true, needsFirstName: false),
            // "Jeyne, his daughter, Sansa's closest friend" asked as Jeyne's friends.
            Rule(pattern: p + "," + clause + #"\s+"# + name + #"['’]s\s+"# + rel + #"\b"#, namesGroup: 1, phraseGroup: 2, wordGroup: 3, inverse: true, needsFirstName: false),
        ]
        let compiled = rules.compactMap { rule in (try? NSRegularExpression(pattern: rule.pattern)).map { (rule, $0) } }
        let relationWords = Set(allWords)
        var result: [Relative] = []

        for page in pages {
            guard forms.contains(where: { page.text.contains($0) }) else { continue }
            for sentence in TextRules.sentences(page.text) {
                guard forms.contains(where: { sentence.contains($0) }),
                      !relationWords.isDisjoint(with: TextRules.tokens(sentence)) else { continue }
                // Year tables ("129-131 Aegon II eldest son of Viserys") list other people of the same name.
                guard TextRules.tokens(sentence).filter({ $0.first?.isNumber == true }).count < 3 else { continue }
                let range = NSRange(sentence.startIndex..., in: sentence)
                for (rule, regex) in compiled {
                    for match in regex.matches(in: sentence, range: range) {
                        guard let namesRange = Range(match.range(at: rule.namesGroup), in: sentence),
                              let phraseRange = Range(match.range(at: rule.phraseGroup), in: sentence),
                              let wordRange = Range(match.range(at: rule.wordGroup), in: sentence),
                              let matchRange = Range(match.range, in: sentence),
                              var relation = Relation.allCases.first(where: { $0.words.contains(String(sentence[wordRange])) }) else { continue }
                        if rule.inverse {
                            switch relation {
                            case .children: relation = .parents
                            case .parents: relation = .children
                            case .unclesAunts: relation = .nephewsNieces
                            case .nephewsNieces: relation = .unclesAunts
                            case .grandparents: relation = .grandchildren
                            case .grandchildren: relation = .grandparents
                            case .wards: continue
                            default: break
                            }
                        }
                        guard wanted.contains(relation) else { continue }
                        if rule.needsFirstName && namedBefore(sentence[..<matchRange.lowerBound], person: person, index: index) { continue }
                        let quote = sentence.count <= 300 ? sentence : String(sentence[matchRange])
                        let citation = Citation(filename: page.filename, pageNumber: page.pageNumber, quote: quote)
                        let phrase = String(sentence[phraseRange]).trimmingCharacters(in: .whitespaces)
                        for found in splitNames(String(sentence[namesRange])) where isPersonName(found, person: person, index: index) {
                            result.append(Relative(name: displayName(found), relation: relation, detail: detail(phrase), citation: citation))
                        }
                    }
                }
            }
        }
        return result
    }

    /// Someone else is named before the person in the sentence, so "his"
    /// may mean them: "Robert had accepted…, Ned had taken his son Theon".
    private static func namedBefore(_ prefix: Substring, person: Person, index: NameIndex) -> Bool {
        let words = prefix.split(whereSeparator: { !$0.isLetter })
        return words.contains { word in
            guard let first = word.first, first.isUppercase else { return false }
            let lowered = word.lowercased()
            return !StoryAnalyzer.notNames.contains(word.capitalized) && !TextRules.nameTitles.contains(lowered)
                && index.isName(lowered) && !person.firstNames.contains(lowered) && lowered != person.surname
        }
    }

    private static func splitNames(_ text: String) -> [String] {
        text.replacingOccurrences(of: ", and ", with: ",")
            .replacingOccurrences(of: " and ", with: ",")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// A real name, not "He", "The" or the person themself.
    private static func isPersonName(_ text: String, person: Person, index: NameIndex) -> Bool {
        let words = TextRules.tokens(text).filter { !TextRules.nameTitles.contains($0) }
        guard let first = words.first else { return false }
        if person.firstNames.contains(first) && (person.surname == nil || words.count == 1 || words.contains(person.surname!)) { return false }
        // "the heir to Winterfell": a place, not a parent.
        if words.count == 1 && index.isMostlyPlaceOrSurname(first) { return false }
        return !StoryAnalyzer.notNames.contains(first.capitalized) && index.isName(first)
    }

    // MARK: Named alongside

    /// Capitalised words next to names that are titles or forms of address.
    static let notPeople: Set<String> = [
        "grace", "protector", "grand", "hand", "majesty", "highness", "lordship", "ladyship", "commander", "steward",
        "kingsguard", "watch", "gods", "god", "old", "seven", "father", "mother", "khal", "khaleesi", "maester",
        "septa", "septon", "ser", "lord", "lady", "king", "queen", "prince", "princess", "council", "realm",
    ]

    /// People named most often in the same sentence as the person, each with
    /// one sentence that names both.
    static func oftenTogether(_ pages: [PageMatch], person: Person, index: NameIndex, lovers: Bool = false,
                              family: Set<String> = [], limit: Int = 6) -> [Relative]? {
        let forms = person.firstNames.map(\.capitalized)
        let loveWords: Set<String> = ["love", "loved", "loves", "lover", "lovers", "kiss", "kissed", "kisses", "kissing", "bed", "bedded", "desire", "married", "marry", "betrothed", "wed"]
        var counts: [String: Int] = [:]
        var display: [String: String] = [:]
        var example: [String: Citation] = [:]
        for page in pages where forms.contains(where: { page.text.contains($0) }) {
            for sentence in TextRules.sentences(page.text) where sentence.count <= 300 {
                let words = sentence.split(whereSeparator: { !$0.isLetter }).map(String.init)
                guard words.contains(where: { forms.contains($0) }) else { continue }
                if lovers && !words.contains(where: { loveWords.contains($0.lowercased()) }) { continue }
                var seen = Set<String>()
                for word in words {
                    guard let initial = word.first, initial.isUppercase, word.count > 2 else { continue }
                    let lowered = word.lowercased()
                    guard !person.firstNames.contains(lowered), lowered != person.surname, !family.contains(lowered),
                          !Self.notPeople.contains(lowered), !person.standalone.contains(lowered),
                          !StoryAnalyzer.notNames.contains(word.capitalized), !TextRules.nameTitles.contains(lowered),
                          index.isName(lowered, minimum: 5), index.capitalised[lowered, default: 0] >= 5,
                          word != word.uppercased(), seen.insert(lowered).inserted else { continue }
                    counts[lowered, default: 0] += 1
                    display[lowered] = display[lowered] ?? word
                    if example[lowered] == nil {
                        example[lowered] = Citation(filename: page.filename, pageNumber: page.pageNumber, quote: sentence)
                    }
                }
            }
        }
        // Surnames and places ("Stark", "Winterfell") are not the people around them.
        let ranked = counts.filter { $0.value >= (lovers ? 2 : 3) && !index.isMostlyPlaceOrSurname($0.key) }
            .sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
            .prefix(limit)
        let result = ranked.compactMap { key, _ in
            example[key].map { Relative(name: display[key] ?? key.capitalized, relation: .friends, detail: nil, citation: $0) }
        }
        return result.isEmpty ? nil : result
    }

    /// Every word of the lines that name the person's family in a character
    /// list ("BRANDON, called Bran"), so a brother is not listed as a friend.
    static func familyWords(_ pages: [PageMatch], person: Person) -> Set<String> {
        let family = fromLists(pages, person: person, wanted: Set(Relation.family + [.cousins, .unclesAunts, .nephewsNieces]))
        var words = Set(family.flatMap { TextRules.tokens($0.name + " " + $0.citation.quote) })
        // "Eddard" in the list is "Ned" in the story.
        for (nickname, formal) in NameIndex.nicknames
        where formal.contains(where: { name in words.contains(name) || words.contains { $0.count > 3 && NameIndex.oneEditApart($0, name) } }) {
            words.insert(nickname)
        }
        return words
    }

    /// Up to three short sentences that name the person and use a word for
    /// the relation ("her brother", "his sisters"), for the reader to judge.
    static func linesMentioning(_ pages: [PageMatch], person: Person, relation: Relation, limit: Int = 3) -> [Citation]? {
        let forms = Set(person.firstNames.prefix(1).map(\.capitalized))
        let words = Set(relation.words)
        var result: [Citation] = []
        for page in pages where forms.contains(where: { page.text.contains($0) }) {
            for sentence in TextRules.sentences(page.text) where sentence.count <= 240 {
                let tokens = sentence.split(whereSeparator: { !$0.isLetter && $0 != "\u{2019}" && $0 != "'" }).map(String.init)
                guard isAbout(tokens, forms: forms, words: words) else { continue }
                result.append(Citation(filename: page.filename, pageNumber: page.pageNumber, quote: sentence))
                if result.count >= limit { return result }
            }
        }
        return result.isEmpty ? nil : result
    }

    /// "Daenerys and her brother", "Ned's sisters", "His sister, Daenerys":
    /// the relation word sits right by the person, not elsewhere in the line.
    private static func isAbout(_ tokens: [String], forms: Set<String>, words: Set<String>) -> Bool {
        let possessives = Set(forms.flatMap { [$0 + "\u{2019}s", $0 + "'s"] })
        for (index, token) in tokens.enumerated() {
            let lowered = token.lowercased()
            if possessives.contains(token), index + 1 < tokens.count {
                if tokens[(index + 1)...].prefix(3).contains(where: { words.contains($0.lowercased()) }) { return true }
            }
            guard forms.contains(token) else {
                // "His sister, Daenerys"
                if words.contains(lowered), index + 1 < tokens.count, forms.contains(tokens[index + 1]),
                   index > 0, ["his", "her", "their"].contains(tokens[index - 1].lowercased()) { return true }
                continue
            }
            // "Daenerys and her brother": his/her/their + relation within six words after the name.
            let after = tokens[(index + 1)...].prefix(6)
            for (offset, word) in after.enumerated() where ["his", "her", "their"].contains(word.lowercased()) {
                let rest = after.dropFirst(offset + 1).prefix(3)
                if rest.contains(where: { words.contains($0.lowercased()) }) { return true }
            }
        }
        return false
    }

    // MARK: Cleaning up

    /// One entry per person and relation; the longer name wins ("Jon Snow" over
    /// "Jon"), titles are ignored when comparing, and the person is left out.
    static func deduplicated(_ relatives: [Relative], person: Person) -> [Relative] {
        var result: [Relative] = []
        for relative in relatives {
            if matches(relative.name, person: person, exact: true) { continue }
            let words = Set(TextRules.tokens(relative.name).filter { !TextRules.nameTitles.contains($0) })
            let ordered = TextRules.tokens(relative.name).filter { !TextRules.nameTitles.contains($0) }
            if let same = result.firstIndex(where: { other in
                other.relation == relative.relation && {
                    let otherOrdered = TextRules.tokens(other.name).filter { !TextRules.nameTitles.contains($0) }
                    let otherWords = Set(otherOrdered)
                    if otherWords.isSubset(of: words) || words.isSubset(of: otherWords) { return true }
                    // "Ned Stark" and "Eddard Stark"
                    guard ordered.count > 1, otherOrdered.count > 1, ordered.last == otherOrdered.last,
                          let first = ordered.first, let otherFirst = otherOrdered.first else { return false }
                    return NameIndex.sameFirstName(first, otherFirst)
                }()
            }) {
                if relative.name.count > result[same].name.count && words.count > 1 {
                    result[same].name = relative.name
                }
                if result[same].detail == nil { result[same].detail = relative.detail }
            } else {
                result.append(relative)
            }
        }
        return result
    }
}
