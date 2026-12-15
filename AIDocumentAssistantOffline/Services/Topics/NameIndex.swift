import Foundation

/// The names a PDF uses, found from how words are capitalised. Used to fix a
/// misspelt name ("John" when the book says "Jon", which speech input often
/// writes) and to find another name for the same person ("Ned" and "Eddard").
nonisolated struct NameIndex: Sendable {
    /// Lowercased word → times written anywhere.
    private(set) var total: [String: Int] = [:]
    /// Lowercased word → times written with a capital first letter.
    private(set) var capitalised: [String: Int] = [:]
    /// "ned stark", "eddard stark": two names written next to each other.
    private(set) var pairs: [String: Int] = [:]
    /// Lowercased name → times written after "of", "at", "in" or "House" (a place or a family).
    private(set) var afterPlaceWord: [String: Int] = [:]
    /// Lowercased name → times written right after another name (a surname).
    private(set) var afterName: [String: Int] = [:]

    init(pages: [PageMatch]) {
        for page in pages { add(page.text) }
    }

    init(texts: [String]) {
        for text in texts { add(text) }
    }

    private mutating func add(_ text: String) {
        var previousName: String?
        var previousWord = ""
        for word in text.split(whereSeparator: { !$0.isLetter }) where word.count > 1 {
            let lowered = word.lowercased()
            total[lowered, default: 0] += 1
            defer { previousWord = lowered }
            guard let first = word.first, first.isUppercase, !StoryAnalyzer.notNames.contains(word.capitalized) else {
                previousName = nil
                continue
            }
            capitalised[lowered, default: 0] += 1
            if Self.placeWords.contains(previousWord) { afterPlaceWord[lowered, default: 0] += 1 }
            if let previousName {
                pairs[previousName + " " + lowered, default: 0] += 1
                afterName[lowered, default: 0] += 1
            }
            previousName = lowered
        }
    }

    private static let placeWords: Set<String> = ["of", "at", "in", "from", "to", "into", "near", "house", "towards", "toward", "the", "your", "my"]

    /// "Winterfell" (at Winterfell) or "Stark" (Ned Stark, House Stark):
    /// a place or a family name rather than a person's first name.
    func isMostlyPlaceOrSurname(_ term: String) -> Bool {
        let caps = Double(max(capitalised[term, default: 0], 1))
        return Double(afterPlaceWord[term, default: 0] + afterName[term, default: 0]) >= 0.45 * caps
    }

    /// Written in the PDF at all, in any case.
    func contains(_ term: String) -> Bool { total[term, default: 0] > 0 }

    /// Written with a capital nearly every time, like a name ("Ned"), not
    /// like a word that starts some sentences ("dragons").
    func isName(_ term: String, minimum: Int = 2) -> Bool {
        let caps = capitalised[term, default: 0]
        return caps >= minimum && Double(caps) >= 0.6 * Double(total[term, default: 1])
    }

    /// The name the PDF most likely means by a word it never uses: "john" →
    /// "jon". Only names one letter away (added, dropped, changed or swapped),
    /// and only when the word itself is not in the PDF.
    func correction(for term: String) -> String? {
        guard term.count >= 3, !contains(term), term.allSatisfy(\.isLetter) else { return nil }
        let candidates = capitalised.keys.filter { name in
            abs(name.count - term.count) <= 1 && name.first == term.first && isName(name, minimum: 3)
                && Self.oneEditApart(term, name)
        }
        return candidates.max { (capitalised[$0] ?? 0, $1) < (capitalised[$1] ?? 0, $0) }
    }

    /// Fixes each misspelt name in a question's terms; nil when nothing changed.
    func corrected(_ terms: [String]) -> (terms: [String], changes: [(from: String, to: String)])? {
        var changes: [(from: String, to: String)] = []
        var fixed: [String] = []
        for term in terms {
            if let better = correction(for: term) {
                changes.append((from: term, to: better))
                fixed.append(better)
            } else {
                fixed.append(term)
            }
        }
        return changes.isEmpty ? nil : (terms: fixed, changes: changes)
    }

    /// Other first names the PDF uses for the same person: "ned" → ["eddard"]
    /// when the PDF says both "Ned Stark" and "Eddard Stark". Common English
    /// nicknames give the candidates; spellings one letter away ("Eddard" for
    /// "Edward") count.
    func otherNames(first: String, surname: String?) -> [String] {
        guard let surname = surname ?? usualSurname(of: first) else { return [] }
        var candidates = Set<String>()
        for (nickname, formal) in Self.nicknames {
            if nickname == first { candidates.formUnion(formal) }
            if formal.contains(where: { $0 == first || Self.oneEditApart($0, first) }) { candidates.insert(nickname) }
        }
        var found: [String] = []
        for candidate in candidates.sorted() {
            let spellings = [candidate] + capitalised.keys.filter {
                $0.first == candidate.first && abs($0.count - candidate.count) <= 1 && Self.oneEditApart($0, candidate)
            }
            for spelling in spellings where spelling != first && isName(spelling, minimum: 3)
                && pairs[spelling + " " + surname, default: 0] > 0 && !found.contains(spelling) {
                found.append(spelling)
            }
        }
        return found
    }

    /// "ned" and "eddard", "bob" and "robert": one is an everyday nickname
    /// for the other (allowing one letter of difference in the full name).
    static func sameFirstName(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        func nickname(_ short: String, _ full: String) -> Bool {
            nicknames[short]?.contains { $0 == full || (full.count > 3 && oneEditApart($0, full)) } ?? false
        }
        return nickname(a, b) || nickname(b, a)
    }

    /// The capitalised word that most often follows a first name: "stark" for "ned".
    func usualSurname(of first: String) -> String? {
        let prefix = first + " "
        let best = pairs.filter { $0.key.hasPrefix(prefix) }.max { ($0.value, $1.key) < ($1.value, $0.key) }
        guard let best, best.value >= 2 else { return nil }
        return String(best.key.dropFirst(prefix.count))
    }

    /// True when one letter added, dropped, changed or two neighbours swapped
    /// turns one word into the other.
    static func oneEditApart(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        if x == y { return false }
        if x.count == y.count {
            let differences = x.indices.filter { x[$0] != y[$0] }
            if differences.count == 1 { return true }
            if differences.count == 2, differences[1] == differences[0] + 1 {
                return x[differences[0]] == y[differences[1]] && x[differences[1]] == y[differences[0]]
            }
            return false
        }
        let (short, long) = x.count < y.count ? (x, y) : (y, x)
        guard long.count - short.count == 1 else { return false }
        var i = 0, j = 0, skipped = false
        while i < short.count && j < long.count {
            if short[i] == long[j] { i += 1; j += 1 } else if skipped { return false } else { skipped = true; j += 1 }
        }
        return true
    }

    /// Everyday English nicknames and the full names they stand for.
    static let nicknames: [String: [String]] = [
        "ned": ["edward", "edmund"], "ed": ["edward", "edmund", "edwin"], "eddie": ["edward"], "ted": ["edward", "theodore"],
        "teddy": ["edward", "theodore"], "bran": ["brandon"], "rob": ["robert"], "robb": ["robert"], "bob": ["robert"],
        "bobby": ["robert"], "bert": ["robert", "albert"], "bill": ["william"], "will": ["william"], "billy": ["william"],
        "willy": ["william"], "jim": ["james"], "jimmy": ["james"], "jamie": ["james"], "tom": ["thomas"], "tommy": ["thomas"],
        "dick": ["richard"], "rick": ["richard", "rickard"], "ricky": ["richard"], "kate": ["katherine", "catherine"],
        "katie": ["katherine", "catherine"], "cat": ["catherine", "catelyn"], "cathy": ["catherine"], "liz": ["elizabeth"],
        "lizzie": ["elizabeth"], "beth": ["elizabeth"], "betty": ["elizabeth"], "sam": ["samuel", "samwell", "samantha"],
        "sammy": ["samuel"], "alex": ["alexander", "alexandra"], "ben": ["benjamin"], "benjy": ["benjamin"],
        "joe": ["joseph"], "joey": ["joseph"], "tony": ["anthony"], "mike": ["michael"], "mick": ["michael"],
        "nick": ["nicholas"], "chris": ["christopher", "christine"], "dan": ["daniel"], "danny": ["daniel"],
        "dave": ["david"], "davy": ["david"], "pat": ["patrick", "patricia"], "steve": ["steven", "stephen"],
        "sue": ["susan"], "susie": ["susan"], "meg": ["margaret"], "maggie": ["margaret"], "peggy": ["margaret"],
        "jenny": ["jennifer"], "jen": ["jennifer"], "harry": ["henry", "harold"], "hal": ["henry"], "jack": ["john"],
        "johnny": ["john"], "fred": ["frederick"], "freddie": ["frederick"], "andy": ["andrew"], "drew": ["andrew"],
        "nell": ["eleanor", "helen"], "ellie": ["eleanor"], "abby": ["abigail"], "becky": ["rebecca"],
        "vicky": ["victoria"], "tori": ["victoria"], "matt": ["matthew"], "greg": ["gregory"], "jeff": ["jeffrey"],
        "larry": ["lawrence"], "len": ["leonard"], "leo": ["leonard"], "ray": ["raymond"], "ron": ["ronald"],
        "don": ["donald"], "doug": ["douglas"], "phil": ["philip"], "pete": ["peter"], "charlie": ["charles"],
        "chuck": ["charles"], "frank": ["francis"], "fanny": ["frances"], "gus": ["augustus"], "kit": ["christopher"],
        "sandy": ["alexander", "sandra"], "tess": ["theresa"], "val": ["valerie"], "wendy": ["gwendolyn"],
    ]
}
