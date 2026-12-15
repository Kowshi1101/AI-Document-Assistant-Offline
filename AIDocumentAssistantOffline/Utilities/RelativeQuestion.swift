import Foundation

/// A kind of person linked to a character: "sons and daughters", "wife", "wards".
nonisolated enum Relation: String, CaseIterable, Sendable {
    case spouse, children, parents, siblings, wards, cousins, lovers, friends, unclesAunts, nephewsNieces, grandparents, grandchildren

    /// How the answer names the group: "Sons and daughters", "Wife or husband".
    var label: String {
        switch self {
        case .spouse: "Wife or husband"
        case .children: "Sons and daughters"
        case .parents: "Father and mother"
        case .siblings: "Brothers and sisters"
        case .wards: "Wards"
        case .cousins: "Cousins"
        case .lovers: "Lovers"
        case .friends: "Friends"
        case .unclesAunts: "Uncles and aunts"
        case .nephewsNieces: "Nephews and nieces"
        case .grandparents: "Grandparents"
        case .grandchildren: "Grandchildren"
        }
    }

    /// Words a book uses for this link, singular and plural.
    var words: [String] {
        switch self {
        case .spouse: ["wife", "wives", "husband", "husbands", "spouse", "widow", "widower", "consort", "bride"]
        case .children: ["son", "sons", "daughter", "daughters", "child", "children", "bastard", "bastards", "kids"]
        case .parents: ["father", "mother", "parents", "sire"]
        case .siblings: ["brother", "brothers", "sister", "sisters", "siblings", "twin"]
        case .wards: ["ward", "wards"]
        case .cousins: ["cousin", "cousins"]
        case .lovers: ["lover", "lovers", "mistress", "paramour", "sweetheart", "betrothed"]
        case .friends: ["friend", "friends", "companion", "companions"]
        case .unclesAunts: ["uncle", "uncles", "aunt", "aunts"]
        case .nephewsNieces: ["nephew", "nephews", "niece", "nieces"]
        case .grandparents: ["grandfather", "grandmother", "grandparents"]
        case .grandchildren: ["grandson", "grandsons", "granddaughter", "granddaughters", "grandchildren"]
        }
    }

    static let family: [Relation] = [.spouse, .children, .parents, .siblings, .wards]

    /// Words in a question that ask for this link. Wider than `words`:
    /// people ask for "kids", "girlfriend" or "close circle".
    static func asked(by word: String) -> [Relation]? {
        switch word {
        case "family", "families", "relatives", "household": return family
        case "kid", "kids", "child", "children", "son", "sons", "daughter", "daughters", "heir", "heirs", "bastard", "bastards", "offspring":
            return [.children]
        case "wife", "wives", "husband", "husbands", "spouse", "spouses", "widow", "widower", "consort", "bride", "partner":
            return [.spouse]
        case "father", "mother", "parent", "parents", "dad", "mom", "mum", "daddy", "mommy", "mummy", "sire":
            return [.parents]
        case "brother", "brothers", "sister", "sisters", "sibling", "siblings", "twin", "twins": return [.siblings]
        case "ward", "wards": return [.wards]
        case "cousin", "cousins": return [.cousins]
        case "lover", "lovers", "girlfriend", "girlfriends", "boyfriend", "boyfriends", "mistress", "paramour",
             "sweetheart", "crush", "beloved", "betrothed", "fiance", "fiancee":
            return [.lovers]
        case "friend", "friends", "companion", "companions", "ally", "allies", "buddy", "buddies", "comrade",
             "comrades", "sidekick", "circle", "mates", "pals":
            return [.friends]
        case "uncle", "uncles", "aunt", "aunts", "auntie": return [.unclesAunts]
        case "nephew", "nephews", "niece", "nieces": return [.nephewsNieces]
        case "grandfather", "grandmother", "grandparents", "grandpa", "grandma": return [.grandparents]
        case "grandson", "grandsons", "granddaughter", "granddaughters", "grandchildren", "grandkids": return [.grandchildren]
        default: return nil
        }
    }
}

/// "Who are the sons and daughters of Ned Stark?" → person ["ned", "stark"], [.children].
nonisolated struct RelativeRequest: Equatable, Sendable {
    let person: [String]
    let relations: [Relation]
}

extension TextRules {
    /// Words that can sit next to a relation word without changing it:
    /// "close circle friends", "eldest son", "all the wives".
    private static let relationFiller: Set<String> = [
        "and", "or", "the", "a", "an", "all", "his", "her", "their", "names", "name", "close", "closest", "best",
        "dear", "dearest", "true", "trueborn", "elder", "eldest", "younger", "youngest", "little", "big", "older",
        "oldest", "half", "step", "first", "second", "third", "only", "real", "secret", "childhood", "old", "own",
        "inner", "main", "other", "any", "list", "of", "s", "natural", "legitimate", "sworn", "late", "former",
        "new", "current", "favourite", "favorite", "great", "in", "law",
    ]

    /// Opening words before the relation: "who are the", "tell me", "list all".
    private static let relationLeadIn: Set<String> = [
        "who", "whos", "is", "are", "was", "were", "the", "what", "whats", "tell", "me", "about", "list", "name",
        "names", "give", "show", "all", "please", "can", "you", "could", "i", "want", "to", "know", "find", "out",
        "a", "an", "of", "do", "does", "did", "we", "know", "explain", "describe",
    ]

    /// Titles left off a name: "Lord Eddard Stark" is ["eddard", "stark"].
    static let nameTitles: Set<String> = [
        "lord", "lady", "ser", "sir", "king", "queen", "prince", "princess", "mr", "mrs", "ms", "miss", "dr",
        "maester", "septa", "septon", "uncle", "aunt", "captain", "master",
    ]

    /// "Who is Ned Stark's wife?", "Who are the sons and daughters of Ned Stark?",
    /// "Does Arya have any sisters?". Nil for a link between two people
    /// ("Are Ravi and Meena cousins?") and for questions with no relation word.
    static func relativeRequest(_ question: String) -> RelativeRequest? {
        let text = normalise(question)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "who's ", with: "who is ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ?.!"))
        // Keep the possessive mark as its own word: "ned stark's wife" → ned stark 's wife.
        let words = text
            .replacingOccurrences(of: "'s ", with: " 's ")
            .replacingOccurrences(of: "s' ", with: "s 's ")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty && $0 != "'" }

        // "Is Ravi Meena's cousin?" asks yes or no about two people.
        if let first = words.first, ["is", "was", "are", "were"].contains(first) { return nil }

        func relations(_ part: ArraySlice<String>) -> [Relation]? {
            var found: [Relation] = []
            for word in part {
                if let asked = Relation.asked(by: word) {
                    for relation in asked where !found.contains(relation) { found.append(relation) }
                } else if !relationFiller.contains(word) && !relationLeadIn.contains(word) {
                    return nil
                }
            }
            return found.isEmpty ? nil : found
        }
        func person(_ part: ArraySlice<String>) -> [String]? {
            var names = Array(part)
            while let first = names.first, relationLeadIn.contains(first) || nameTitles.contains(first) { names.removeFirst() }
            let terms = names.filter { !nameTitles.contains($0) && !ignoredWords.contains($0) && $0 != "'s" }
            guard !terms.isEmpty, terms.count <= 4,
                  !terms.contains(where: { Relation.asked(by: $0) != nil || relationWords.contains($0) }) else { return nil }
            return terms
        }

        // "Ned Stark's sons and daughters"
        if let mark = words.firstIndex(of: "'s"), mark > 0,
           let found = relations(words[(mark + 1)...]),
           let who = person(words[..<mark]) {
            return RelativeRequest(person: who, relations: found)
        }
        // "the sons and daughters of Ned Stark": the last "of" splits them.
        if let of = words.lastIndex(of: "of"), of > 0, of < words.count - 1,
           let found = relations(words[..<of]),
           let who = person(words[(of + 1)...]) {
            return RelativeRequest(person: who, relations: found)
        }
        // "Does Arya have any sisters?", "How many children did Ned have?"
        if let have = words.lastIndex(where: { ["have", "has", "had"].contains($0) }) {
            let opening = ["does", "did", "has", "had"]
            if let first = words.first, opening.contains(first), have > 1,
               let found = relations(words[(have + 1)...]), let who = person(words[1..<have]) {
                return RelativeRequest(person: who, relations: found)
            }
            if words.starts(with: ["how", "many"]),
               let verb = words.firstIndex(where: { ["does", "did", "do"].contains($0) }), verb > 2, verb < have,
               let found = relations(words[2..<verb]), let who = person(words[(verb + 1)..<have]) {
                return RelativeRequest(person: who, relations: found)
            }
        }
        return nil
    }
}

extension TextRules {
    private static let greetingWords: Set<String> = [
        "hi", "hii", "hiii", "hello", "helo", "hey", "heya", "hai", "yo", "hola", "namaste", "vanakkam", "good",
        "morning", "afternoon", "evening", "night", "thanks", "thank", "you", "thankyou", "ok", "okay", "bye",
        "there", "buddy", "bro", "dear", "how", "are", "doing", "whats", "up", "sup",
    ]

    /// "Hi", "Hello there", "Good morning", "Thanks": small talk, not a question.
    static func isGreeting(_ question: String) -> Bool {
        let words = tokens(question)
        guard !words.isEmpty, words.count <= 5, words.allSatisfy(greetingWords.contains) else { return false }
        return words.contains { ["hi", "hii", "hiii", "hello", "helo", "hey", "heya", "hai", "yo", "hola", "namaste", "vanakkam", "thanks", "thank", "thankyou", "good", "bye", "ok", "okay"].contains($0) }
    }
}
