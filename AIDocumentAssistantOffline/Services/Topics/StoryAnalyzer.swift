import Foundation

/// A question about a whole story rather than one fact in it.
nonisolated enum StoryQuestionKind: String, Sendable, CaseIterable {
    /// "Who is the hero / protagonist / main character?"
    case hero
    /// "Who is the villain / antagonist?"
    case villain
    /// "Who is the comedian / the funny character?"
    case comic
    /// "How does the story start?"
    case beginning
    /// "What is the ending of the story?"
    case ending
    /// "What is the moral of the story?"
    case moral
}

nonisolated extension TextRules {
    private static let storyNouns: Set<String> = [
        "story", "stories", "novel", "novels", "tale", "tales", "plot", "narrative", "book", "fable", "fables", "drama",
    ]
    private static let heroWords: Set<String> = [
        "protagonist", "protagonists", "hero", "heroes", "heros", "heroine", "heroines",
    ]
    private static let heroPhrases = [
        "main character", "main characters", "central character", "central characters", "lead character",
        "lead characters", "lead role", "main role", "important character", "important characters", "key character",
        "key characters", "major character", "major characters", "main person", "who is the story about",
        "whom is the story about", "story is about who",
    ]
    private static let villainWords: Set<String> = [
        "antagonist", "antagonists", "villain", "villains", "villian", "villians", "villan", "villans",
        "villainess", "villainous",
    ]
    private static let villainPhrases = [
        "bad guy", "bad guys", "bad character", "bad person", "bad man", "bad woman", "negative character",
        "negative role", "evil character", "evil person",
    ]
    private static let comicWords: Set<String> = [
        "comedian", "comedians", "comic", "comical", "comedy", "funny", "funniest", "humor", "humour", "humorous",
        "joker", "jester", "clown", "clowns",
    ]
    private static let beginningWords: Set<String> = [
        "beginning", "begin", "begins", "began", "start", "starts", "starting", "started", "opening", "intro",
        "introduction",
    ]
    private static let beginningPhrases = [
        "how does it start", "how does it begin", "how did it start", "how did it begin", "how it starts",
        "how it begins", "how it started", "how it began",
    ]
    private static let endingWords: Set<String> = [
        "end", "ends", "ending", "endings", "ended", "conclusion", "concludes", "concluded", "climax", "finish",
        "finishes", "finale",
    ]
    private static let endingPhrases = [
        "at the end", "in the end", "how does it end", "how did it end", "how it ends", "how it ended",
        "what happens finally", "what happened finally", "last part", "final part",
    ]
    private static let lessonWords: Set<String> = [
        "lesson", "lessons", "message", "messages", "theme", "themes", "teach", "teaches", "taught", "learn",
        "learnt", "learned",
    ]

    /// "Who is the protagonist and antagonist?" gives [.hero, .villain];
    /// "What is the moral of the story?" gives [.moral]. Empty for any other
    /// question. A story rarely uses these words, so a word search cannot
    /// answer them: `StoryAnalyzer` works them out from the whole story.
    static func storyQuestionKinds(_ question: String) -> [StoryQuestionKind] {
        let words = tokens(question.replacingOccurrences(of: "\u{2019}", with: "'"))
        let set = Set(words)
        let text = " " + words.joined(separator: " ") + " "
        func has(_ phrases: [String]) -> Bool { phrases.contains { text.contains(" \($0) ") } }
        let aboutStory = !set.isDisjoint(with: storyNouns)
        // "How does chapter 3 end?" asks about one part, not the whole story.
        let onePart = words.contains { $0.allSatisfy(\.isNumber) }
            && !set.isDisjoint(with: ["chapter", "page", "part", "section", "episode", "scene", "act", "lesson", "unit"])

        var kinds: [StoryQuestionKind] = []
        if !set.isDisjoint(with: heroWords) || has(heroPhrases) { kinds.append(.hero) }
        if !set.isDisjoint(with: villainWords) || has(villainPhrases) { kinds.append(.villain) }
        if !set.isDisjoint(with: comicWords) || has(["comic relief", "makes everyone laugh", "makes people laugh"]) { kinds.append(.comic) }
        if !onePart {
            if (aboutStory && !set.isDisjoint(with: beginningWords)) || has(beginningPhrases) { kinds.append(.beginning) }
            if (aboutStory && !set.isDisjoint(with: endingWords)) || has(endingPhrases) { kinds.append(.ending) }
            if set.contains("moral") || set.contains("morals")
                || (!set.isDisjoint(with: lessonWords) && (aboutStory || has(["we learn", "learn from", "learnt from", "learned from"]))) {
                kinds.append(.moral)
            }
        }
        return kinds
    }
}

/// Answers questions about a whole story: who the hero, villain or funny
/// character is, how it starts and ends, and its moral. Stories almost never
/// say "the protagonist is…", so these are worked out:
///
/// - characters are the names the story uses most (words written with a
///   capital that act like people: "Ravi said", "Ravi's", not "in Kalur");
/// - the hero is the character named most, unless the story calls another
///   one the hero;
/// - the villain and the funny character are the ones whose sentences are
///   most often about cruel or harmful acts, or jokes and laughter;
/// - the start and end come from the first and last pages of the story
///   itself, skipping the title, contents and "About the author" pages.
///
/// When the on-device model is ready it reads the same sentences and makes
/// the final choice; its pick must be one of the characters found, and every
/// quote is checked against the stored page.
nonisolated struct StoryAnalyzer: Sendable {
    let store: LocalDocumentStore
    /// Picks roles and the moral. nil when the on-device model is not available.
    let engine: (any StoryGenerating)?
    /// Summarizes the start and end. nil when the on-device model is not available.
    let answerEngine: (any AnswerGenerating)?

    /// Characters considered for each role.
    static let maxCast = 8
    /// Pages read for the start or the end of the story.
    static let edgePages = 3
    /// Characters of story text per model call (Apple's model has 4,096 tokens).
    static let passageCharacters = 4_500

    struct Character: Sendable, Equatable {
        let name: String
        let count: Int
        let firstPage: Int
        let lastPage: Int
    }

    /// One sentence of the story with the characters it names. `subject` is
    /// who it is about: the first name in it, or for "He laughed." the
    /// subject of the sentence before.
    struct Line: Sendable {
        let page: PageMatch
        let sentence: String
        let names: Set<String>
        let subject: String?
    }

    struct Result: Sendable {
        let answer: GroundedAnswer
        let usedModel: Bool
        /// How the answer was worked out, or why there is none.
        let note: String?
    }

    private struct Part {
        var text = ""
        var citations: [Citation] = []
        var usedModel = false
        var note: String?
    }

    func answer(_ kinds: [StoryQuestionKind], documentFilename: String, progress: (@Sendable (String) -> Void)? = nil) async throws -> Result? {
        let pages = try await store.allPages(filename: documentFilename)
        guard !pages.isEmpty else { return nil }
        let story = Self.storyPages(pages)

        var cast: [Character] = []
        var lines: [Line] = []
        if kinds.contains(where: { [.hero, .villain, .comic].contains($0) }) {
            progress?("Finding the characters in the story…")
            cast = Array(Self.characters(in: story).prefix(Self.maxCast))
            lines = Self.lines(for: Set(cast.map(\.name)), in: story)
        }
        let hero = Self.hero(cast: cast, lines: lines)

        var parts: [Part] = []
        for kind in kinds {
            try Task.checkCancellation()
            switch kind {
            case .hero:
                progress?("Working out the main character…")
                parts.append(try await heroPart(hero, cast: cast, lines: lines))
            case .villain:
                progress?("Working out the villain…")
                parts.append(try await rolePart(.villain, hero: hero, cast: cast, lines: lines))
            case .comic:
                progress?("Looking for the funny character…")
                parts.append(try await rolePart(.comic, hero: hero, cast: cast, lines: lines))
            case .beginning:
                progress?("Reading the start of the story…")
                parts.append(try await edgePart(beginning: true, story: story))
            case .ending:
                progress?("Reading the end of the story…")
                parts.append(try await edgePart(beginning: false, story: story))
            case .moral:
                progress?("Working out the moral…")
                parts.append(try await moralPart(story: story))
            }
        }

        var seenNotes = Set<String>()
        let notes = parts.compactMap(\.note).filter { seenNotes.insert($0).inserted }
        let note = notes.isEmpty ? nil : notes.joined(separator: " ")
        let answered = parts.filter { !$0.citations.isEmpty }
        guard !answered.isEmpty else { return Result(answer: .doesNotSay, usedModel: false, note: note) }
        var seen = Set<String>()
        let citations = answered.flatMap(\.citations).filter { seen.insert($0.id).inserted }
        return Result(
            answer: GroundedAnswer(answer: answered.map(\.text).joined(separator: "\n\n"), citations: citations),
            usedModel: answered.contains(where: \.usedModel),
            note: note
        )
    }

    // MARK: Hero, villain and funny character

    enum Role {
        case hero, villain, comic

        var heading: String {
            switch self {
            case .hero: return "Hero (main character)"
            case .villain: return "Villain (antagonist)"
            case .comic: return "Funny character (comedian)"
            }
        }

        /// Words in a sentence that point to the role. The role's own name
        /// ("the villain") counts three times.
        var words: Set<String> {
            switch self {
            case .hero:
                return ["brave", "bravely", "bravery", "courage", "courageous", "saved", "saves", "save", "rescued",
                        "rescues", "rescue", "protected", "protects", "honest", "kind", "won", "wins", "fought"]
            case .villain:
                return ["kill", "kills", "killed", "killing", "murder", "murdered", "murderer", "evil", "wicked", "cruel",
                        "cruelly", "cruelty", "greedy", "greed", "hated", "hate", "hates", "betray", "betrayed", "betrays",
                        "traitor", "cheat", "cheated", "cheats", "lied", "liar", "lies", "steal", "stole", "stolen", "robbed",
                        "threatened", "threatens", "threat", "attack", "attacked", "attacks", "burned", "burnt", "burn",
                        "kidnapped", "poison", "poisoned", "plotted", "revenge", "enemy", "enemies", "jealous", "jealousy",
                        "selfish", "tyrant", "monster", "demon", "cursed", "tricked", "trick", "beat", "beaten", "punished",
                        "destroy", "destroyed", "harm", "harmed", "hurt", "angry", "rage", "furious", "sneered", "mocked"]
            case .comic:
                return ["laughed", "laugh", "laughs", "laughing", "laughter", "joke", "jokes", "joked", "joking", "funny",
                        "giggle", "giggled", "giggles", "chuckled", "chuckle", "grinned", "tease", "teased", "teasing",
                        "prank", "pranks", "silly", "fool", "foolish", "clown", "jester", "comic", "amusing", "amused",
                        "witty", "humor", "humour", "mischief", "mischievous", "jest"]
            }
        }

        var strongWords: Set<String> {
            switch self {
            case .hero: return ["hero", "heroes", "heroine", "protagonist"]
            case .villain: return ["villain", "villains", "villainous", "antagonist"]
            case .comic: return ["comedian", "clown", "jester", "joker"]
            }
        }
    }

    struct RoleScore: Sendable {
        let character: Character
        /// Sentences about the character that have a role word.
        let hits: [Line]
        let strongHits: Int
        let score: Double
    }

    /// Characters ranked by how often their own sentences have the role's
    /// words, relative to how often they appear: a minor thug who is cruel in
    /// both of his scenes outranks a hero who is attacked in ten of eighty.
    static func scores(_ role: Role, cast: [Character], lines: [Line]) -> [RoleScore] {
        cast.compactMap { character in
            let own = lines.filter { $0.subject == character.name }
            var hits: [Line] = []
            var weight = 0
            var strong = 0
            for line in own {
                let words = Set(TextRules.tokens(line.sentence))
                if !words.isDisjoint(with: role.strongWords) {
                    hits.append(line)
                    weight += 3
                    strong += 1
                } else if !words.isDisjoint(with: role.words) {
                    hits.append(line)
                    weight += 1
                }
            }
            guard !hits.isEmpty else { return nil }
            let score = Double(weight * weight) / Double(max(own.count, 1))
            return RoleScore(character: character, hits: hits, strongHits: strong, score: score)
        }
        .sorted { $0.score > $1.score || ($0.score == $1.score && $0.character.count > $1.character.count) }
    }

    /// The character named most, unless the story calls another main
    /// character the hero (or heroine) and never calls the first one that.
    static func hero(cast: [Character], lines: [Line]) -> Character? {
        guard let top = cast.first else { return nil }
        let named = scores(.hero, cast: Array(cast.prefix(4)), lines: lines).filter { $0.strongHits > 0 }
        if named.contains(where: { $0.character == top }) { return top }
        return named.first?.character ?? top
    }

    private func heroPart(_ hero: Character?, cast: [Character], lines: [Line]) async throws -> Part {
        guard let hero else { return Self.noCastPart }
        var chosen = hero
        var explanation = ""
        var citations: [Citation] = []
        var usedModel = false

        if let engine {
            // The main characters' first, last and most heroic sentences.
            var picked: [Line] = []
            for character in cast.prefix(3) {
                let own = lines.filter { $0.subject == character.name }
                let heroic = Self.scores(.hero, cast: [character], lines: lines).first?.hits ?? []
                picked += TopicProfiler.spread(own, count: 3) + heroic.prefix(2)
            }
            let question = "Who is the hero (the protagonist, the main character the story follows)? Choose one of: \(cast.prefix(5).map(\.name).joined(separator: ", "))."
            if let pick = try await modelPick(question, lines: picked, cast: Array(cast.prefix(5))) {
                chosen = pick.character
                explanation = pick.explanation
                citations = pick.citations
                usedModel = true
            }
        }

        // "Everyone calls Ravi the hero": the story says it outright.
        let named = Self.scores(.hero, cast: [chosen], lines: lines).first
        let stated = (named?.strongHits ?? 0) > 0
        if citations.isEmpty {
            let own = lines.filter { $0.subject == chosen.name }
            let calledHero = named?.hits.filter { !Set(TextRules.tokens($0.sentence)).isDisjoint(with: Role.hero.strongWords) } ?? []
            citations = Self.citations(Array(calledHero.prefix(1)) + TopicProfiler.spread(own, count: 2), limit: 3)
        }
        if explanation.isEmpty {
            let name = chosen.name
            let range = Self.pageRange(chosen.firstPage, chosen.lastPage)
            if chosen == cast.first {
                explanation = "\(name) is named \(chosen.count) times \(range), more than any other character, so the story mainly follows \(name)."
                if stated { explanation += " The story also calls \(name) the hero." }
            } else if stated {
                explanation = "The story calls \(name) the hero."
            } else {
                explanation = "\(name) is named \(chosen.count) times \(range)."
            }
        }

        var text = ["\(Role.hero.heading): \(chosen.name)", explanation]
        let others = cast.filter { $0 != chosen }.prefix(4).map(\.name)
        if !others.isEmpty { text.append("Other main characters: \(TextRules.naturalList(others)).") }
        return Part(
            text: text.joined(separator: "\n"),
            citations: citations,
            usedModel: usedModel,
            note: stated ? nil : Self.workedOutNote
        )
    }

    private func rolePart(_ role: Role, hero: Character?, cast: [Character], lines: [Line]) async throws -> Part {
        guard !cast.isEmpty else { return Self.noCastPart }
        // The villain works against the hero, so it is never the hero.
        let candidates = role == .villain ? cast.filter { $0 != hero } : cast
        let ranked = Self.scores(role, cast: candidates, lines: lines)
        guard let best = ranked.first else { return Self.noRolePart(role, hero: hero) }

        var chosen = best
        var explanation = ""
        var citations: [Citation] = []
        var usedModel = false

        if let engine {
            let shortlist = Array(ranked.prefix(3))
            let picked = shortlist.flatMap { TopicProfiler.spread($0.hits, count: 4) }
            let choices = shortlist.map(\.character.name).joined(separator: ", ")
            let question: String
            switch role {
            case .villain:
                question = "Who is the villain (the antagonist, who works against \(hero?.name ?? "the hero") or does cruel or harmful things)? Choose one of: \(choices). If none of them is a villain, the name is None."
            case .comic:
                question = "Who is the funny character (the comedian, who jokes or makes others laugh)? Choose one of: \(choices). If none of them is funny, the name is None."
            case .hero:
                question = ""
            }
            if let pick = try await modelPick(question, lines: picked, cast: shortlist.map(\.character)),
               let score = shortlist.first(where: { $0.character == pick.character }) {
                chosen = score
                explanation = pick.explanation
                citations = pick.citations
                usedModel = true
            }
        }

        // One mention of a harsh word ("he was angry") is not enough to call
        // someone the villain of a long story.
        if !usedModel && best.strongHits == 0 && best.hits.count < 2 && best.character.count > 4 {
            return Self.noRolePart(role, hero: hero)
        }
        if citations.isEmpty { citations = Self.citations(TopicProfiler.spread(chosen.hits, count: 3), limit: 3) }
        let name = chosen.character.name
        if explanation.isEmpty {
            let places = "\(chosen.hits.count) place\(chosen.hits.count == 1 ? "" : "s")"
            switch role {
            case .villain:
                explanation = chosen.strongHits > 0
                    ? "The story calls \(name) the villain."
                    : "The story shows \(name) doing cruel or harmful things in \(places), more often than the other characters."
            case .comic:
                explanation = chosen.strongHits > 0
                    ? "The story calls \(name) a clown or a joker."
                    : "The story links \(name) with jokes, fun or laughter in \(places), more often than the other characters."
            case .hero:
                break
            }
        }
        var text = ["\(role.heading): \(name)", explanation]
        if role == .villain, let hero { text.append("The hero is \(hero.name).") }
        return Part(
            text: text.joined(separator: "\n"),
            citations: citations,
            usedModel: usedModel,
            note: chosen.strongHits > 0 ? nil : Self.workedOutNote
        )
    }

    private struct Pick {
        let character: Character
        let explanation: String
        let citations: [Citation]
    }

    /// Asks the model to choose from `cast`. Its pick counts only when it is
    /// one of those characters and at least one quote is in the story; its
    /// explanation keeps only sentences whose words come from the passages.
    private func modelPick(_ question: String, lines: [Line], cast: [Character]) async throws -> Pick? {
        guard let engine, !lines.isEmpty, !cast.isEmpty else { return nil }
        let passages = Self.passages(lines)
        let castLine = cast.map { "\($0.name) (named \($0.count) times, \(Self.pageRange($0.firstPage, $0.lastPage)))" }.joined(separator: "; ")
        let draft: StoryDraft
        do {
            draft = try await engine.storyAnswer(question: question, characters: castLine, passages: passages)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
        let named = Set(TextRules.tokens(draft.name))
        guard let character = cast.first(where: { named.contains($0.name.lowercased()) }) else { return nil }
        let citations = Self.verified(draft.evidence, passages: passages)
        guard !citations.isEmpty else { return nil }
        let evidence = passages.map(\.match.text).joined(separator: " ") + " " + castLine + " " + Self.roleVocabulary
        let explanation = TopicProfiler.supportedSentences(draft.answer, by: evidence)
        return Pick(character: character, explanation: explanation, citations: citations)
    }

    /// Words an explanation may use that the story itself might not.
    private static let roleVocabulary = "hero heroine protagonist main character villain antagonist funny comic comedian jokes laughter story follows works against cruel harmful evil brave named times most character characters"

    static let workedOutNote = "The story does not use words like hero or villain, so this is worked out from how often each character is named and what they do."

    private static var noCastPart: Part {
        Part(note: "No character names were found in this PDF, so the app can't tell who plays which part. It may not be a story, or it may tell the story without names (\u{201C}I\u{201D}, \u{201C}the boy\u{201D}).")
    }

    private static func noRolePart(_ role: Role, hero: Character?) -> Part {
        let heroLine = hero.map { " The main character is \($0.name)." } ?? ""
        switch role {
        case .villain:
            return Part(note: "No character in this story is clearly shown doing cruel or harmful things, so the app can't name a villain.\(heroLine)")
        case .comic:
            return Part(note: "No character in this story is clearly linked with jokes or laughter, so the app can't name a funny character.\(heroLine)")
        case .hero:
            return noCastPart
        }
    }

    // MARK: Start, end and moral

    private func edgePart(beginning: Bool, story: [PageMatch]) async throws -> Part {
        let pages = beginning ? Array(story.prefix(Self.edgePages)) : Array(story.suffix(Self.edgePages))
        guard let first = pages.first, let last = pages.last else { return Part() }
        let pagesLabel = first.pageNumber == last.pageNumber ? "page \(first.pageNumber)" : "pages \(first.pageNumber)–\(last.pageNumber)"
        let heading = (beginning ? "How the story begins" : "How the story ends") + " (\(pagesLabel)):"
        let share = Self.passageCharacters / pages.count
        let passages = pages.enumerated().map { offset, page in
            let text = TextRules.collapseWhitespace(page.text)
            // The start of the opening pages, the end of the closing ones.
            return EvidencePassage(source: offset + 1, match: page, prompt: String(beginning ? text.prefix(share) : text.suffix(share)))
        }
        let question = beginning
            ? "How does the story begin? In three or four sentences, say who we meet first, where it happens and what starts the story."
            : "How does the story end? In three or four sentences, say what finally happens to the main characters and how the main problem ends."
        if let summary = try await modelSummary(question, passages: passages) {
            return Part(text: "\(heading)\n\(summary.answer)", citations: summary.citations, usedModel: true)
        }
        let lines = Self.storySentences(pages, fromEnd: !beginning, count: 4)
        guard !lines.isEmpty else { return Part() }
        return Part(
            text: ([heading] + lines.map { "• \($0.sentence) (p. \($0.page.pageNumber))" }).joined(separator: "\n"),
            citations: lines.map { Citation(filename: $0.page.filename, pageNumber: $0.page.pageNumber, quote: $0.sentence) }
        )
    }

    private func moralPart(story: [PageMatch]) async throws -> Part {
        // "Moral: Honesty is the best policy." Fables often say it outright.
        if let stated = Self.statedMoral(story) {
            return Part(text: "Moral of the story: \(stated.moral)", citations: [stated.citation])
        }
        let ending = Array(story.suffix(Self.edgePages))
        let pages = (story.first.map { [$0] } ?? []).filter { page in !ending.contains { $0.pageNumber == page.pageNumber } } + ending
        let share = Self.passageCharacters / max(pages.count, 1)
        let passages = pages.enumerated().map { offset, page in
            let text = TextRules.collapseWhitespace(page.text)
            return EvidencePassage(source: offset + 1, match: page, prompt: String(offset == 0 && pages.count > 1 ? text.prefix(share) : text.suffix(share)))
        }
        if let engine {
            let draft: StoryDraft?
            do {
                draft = try await engine.storyAnswer(
                    question: "What is the moral of this story, the lesson it teaches? Give it in one or two short sentences in your own words, then quote the sentences that show it. The name is None.",
                    characters: "",
                    passages: passages
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                draft = nil
            }
            if let draft {
                let moral = TextRules.sentences(TextRules.collapseWhitespace(draft.answer)).prefix(2).joined(separator: " ")
                let citations = Self.verified(draft.evidence, passages: passages)
                if !moral.isEmpty, TextRules.tokens(moral).count <= 60, !citations.isEmpty,
                   !TextRules.normalise(moral).hasPrefix("the document does not say") {
                    return Part(
                        text: "Moral of the story: \(moral)",
                        citations: citations,
                        usedModel: true,
                        note: "The story does not state its moral in words. The on-device model worked it out from how the story ends."
                    )
                }
            }
        }
        let lines = Self.storySentences(ending, fromEnd: true, count: 3)
        guard !lines.isEmpty else { return Part() }
        return Part(
            text: (["The story does not state a moral in words. This is how it ends, which shows its lesson:"]
                   + lines.map { "• \($0.sentence) (p. \($0.page.pageNumber))" }).joined(separator: "\n"),
            citations: lines.map { Citation(filename: $0.page.filename, pageNumber: $0.page.pageNumber, quote: $0.sentence) },
            note: engine == nil ? "Turn on Apple Intelligence to have the moral worked out in a sentence." : nil
        )
    }

    /// A sentence that states the moral: "Moral: Honesty is the best policy."
    /// or "The moral of the story is that…", nearest the end of the story.
    static func statedMoral(_ story: [PageMatch]) -> (moral: String, citation: Citation)? {
        let prefix = try? NSRegularExpression(pattern: #"^(?i)(?:and\s+)?(?:so\s+)?(?:the\s+)?(?:moral|lesson)(?:\s+of\s+(?:the|this)\s+(?:story|tale|fable))?(?:\s+(?:is|was))?(?:\s+that)?\s*[:\-–—]?\s*"#)
        for page in story.reversed() {
            let lowered = page.text.lowercased()
            guard lowered.contains("moral") || lowered.contains("lesson") else { continue }
            for sentence in TextRules.sentences(page.text).reversed() {
                let words = TextRules.tokens(sentence)
                let states = words.first == "moral"
                    || TextRules.normalise(sentence).contains("moral of the")
                    || TextRules.normalise(sentence).contains("the moral is")
                    || TextRules.normalise(sentence).hasPrefix("lesson:")
                guard states, words.count >= 4 else { continue }
                let range = NSRange(sentence.startIndex..., in: sentence)
                var moral = sentence
                if let match = prefix?.firstMatch(in: sentence, range: range), let found = Range(match.range, in: sentence) {
                    moral = String(sentence[found.upperBound...])
                }
                moral = moral.trimmingCharacters(in: .whitespaces)
                guard TextRules.tokens(moral).count >= 3 else { continue }
                if let first = moral.first, first.isLowercase { moral = first.uppercased() + moral.dropFirst() }
                return (moral, Citation(filename: page.filename, pageNumber: page.pageNumber, quote: sentence))
            }
        }
        return nil
    }

    /// The model's summary of the start or end, with every quote checked and
    /// every sentence's words found in the pages.
    private func modelSummary(_ question: String, passages: [EvidencePassage]) async throws -> GroundedAnswer? {
        guard let answerEngine, answerEngine.kind == .appleFoundationModel else { return nil }
        let draft: DraftAnswer
        do {
            draft = try await answerEngine.draft(question: question, passages: passages, isSummary: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
        // "summary" has no topic words, so only the quotes are checked here.
        let checked = AnswerValidator.validate(draft, passages: passages, question: "summary", isSummary: true)
        guard checked != .doesNotSay else { return nil }
        let text = TopicProfiler.supportedSentences(checked.answer, by: passages.map(\.match.text).joined(separator: " "))
        guard !text.isEmpty else { return nil }
        return GroundedAnswer(answer: text, citations: checked.citations)
    }

    /// The first (or last) story sentences of the pages, at least four words
    /// each, in page order.
    static func storySentences(_ pages: [PageMatch], fromEnd: Bool, count: Int) -> [(page: PageMatch, sentence: String)] {
        var picked: [(page: PageMatch, sentence: String)] = []
        let ordered = fromEnd ? Array(pages.reversed()) : pages
        for page in ordered {
            var sentences = TextRules.sentences(page.text).filter { TextRules.tokens($0).count >= 4 }
            if fromEnd { sentences.reverse() }
            for sentence in sentences {
                picked.append((page, sentence))
                if picked.count == count { return fromEnd ? picked.reversed() : picked }
            }
        }
        return fromEnd ? picked.reversed() : picked
    }

    // MARK: Story pages

    /// Words that mark a page as front or back matter, not the story.
    private static let matterAnywhere = ["copyright", "all rights reserved", "isbn", "library of congress", "printed in"]
    private static let matterHeadings = [
        "contents", "table of contents", "dedication", "dedicated to", "acknowledgments", "acknowledgements",
        "acknowledgment", "acknowledgement", "praise for", "also by", "foreword", "preface", "about the author",
        "about the authors", "glossary", "appendix", "index", "bibliography", "reading group", "discussion questions",
        "questions for discussion", "a note from the author", "author's note", "notes",
    ]

    /// True for a page of the story itself: at least two real sentences and
    /// no copyright notice or "Contents" / "About the author" heading.
    static func isStoryPage(_ page: PageMatch) -> Bool {
        let text = TextRules.collapseWhitespace(page.text)
        let lowered = text.lowercased()
        if matterAnywhere.contains(where: lowered.contains) { return false }
        let opening = String(lowered.prefix(60))
        if matterHeadings.contains(where: opening.hasPrefix) { return false }
        let sentences = TextRules.sentences(text).filter { sentence in
            TextRules.tokens(sentence).count >= 4 && sentence.last.map { ".!?\"\u{201D}\u{2019}'".contains($0) } == true
        }
        return sentences.count >= 2
    }

    /// The pages of the story: the PDF without the title, copyright and
    /// contents pages at the front and the notes and "About the author" pages
    /// at the back. All pages when that would leave none.
    static func storyPages(_ pages: [PageMatch]) -> [PageMatch] {
        let limit = max(1, min(25, pages.count / 3))
        var start = 0
        while start < min(limit, pages.count - 1), !isStoryPage(pages[start]) { start += 1 }
        var end = pages.count - 1
        while end > start, pages.count - 1 - end < limit, !isStoryPage(pages[end]) { end -= 1 }
        let story = Array(pages[start...end])
        return story.isEmpty ? pages : story
    }

    // MARK: Characters

    private static let notNames: Set<String> = [
        "The", "This", "That", "These", "Those", "They", "There", "Then", "Their", "Them", "When", "What", "Where",
        "Which", "While", "Who", "Whom", "Whose", "Why", "How", "And", "But", "For", "With", "From", "Into", "Upon",
        "Over", "Under", "After", "Before", "Without", "About", "Through", "Because", "Although", "Though", "Since",
        "Until", "Yet", "Also", "Not", "All", "Some", "Many", "Most", "Each", "Every", "Everyone", "Everybody",
        "Someone", "Somebody", "Nobody", "Nothing", "Something", "Everything", "Anyone", "Anything", "Suddenly",
        "Finally", "However", "Perhaps", "Maybe", "Still", "Now", "Later", "Soon", "Once", "One", "Two", "Three",
        "His", "Her", "Hers", "Our", "Your", "She", "You", "Its", "Him", "Yes", "Okay", "Well", "Even", "Only",
        "Just", "Again", "Today", "Tomorrow", "Yesterday", "Tonight", "Morning", "Night", "Mother", "Father", "Mom",
        "Dad", "Mama", "Papa", "Lord", "Lady", "Sir", "Ser", "Madam", "Miss", "Mrs", "Uncle", "Aunt", "Saint",
        "Moral", "Lesson", "Chapter", "Prologue", "Epilogue", "Part", "Book", "Page", "Contents", "Copyright", "God",
        "English", "Here", "Let", "Did", "Does", "Was", "Were", "Had", "Has", "Have", "Are", "Can", "Could", "Would",
        "Should", "Will", "Shall", "May", "Might", "Must", "Never", "Always", "Please", "Thank", "Thanks", "Hello",
        "Come", "Look", "Listen", "Wait", "Stop", "Don", "Isn", "Didn", "Won", "Ain", "Next", "Last",
        "First", "Another", "Other", "Such", "Both", "Either", "Neither", "Like", "Unlike", "Oh", "Ah", "Hey",
        "January", "February", "March", "April", "June", "July", "August", "September", "October", "November",
        "December", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday", "Christmas",
    ]

    /// Words before a place name ("in Kalur", "from Kalur").
    private static let placeWords: Set<String> = [
        "in", "at", "from", "into", "near", "across", "through", "toward", "towards", "inside", "outside", "of", "to",
        "around", "within", "beyond",
    ]

    /// Words after a person's name ("Ravi said", "Ravi was").
    private static let personVerbs: Set<String> = [
        "was", "is", "had", "has", "did", "does", "said", "says", "asked", "asks", "told", "tells", "replied", "answered",
        "went", "goes", "came", "comes", "saw", "sees", "took", "takes", "gave", "gives", "made", "makes", "ran", "runs",
        "felt", "feels", "knew", "knows", "thought", "thinks", "looked", "looks", "smiled", "smiles", "laughed",
        "laughs", "cried", "cries", "shouted", "whispered", "nodded", "stood", "sat", "walked", "turned", "wanted",
        "wants", "loved", "loves", "hated", "hates", "lived", "lives", "worked", "works", "saved", "saves", "began",
        "could", "would", "will", "should", "must", "might", "can", "never", "always", "also", "still", "got", "gets",
        "tried", "tries", "kept", "keeps", "left", "found", "finds", "heard", "hears", "met", "meets", "sang",
        "sings", "fell", "held", "holds", "hit", "lost", "loses", "won", "wins", "slept", "woke", "ate", "drank",
        "spoke", "speaks", "wrote", "writes", "read", "reads", "became", "becomes", "seemed", "seems", "decided",
        "who", "himself", "herself",
    ]

    private static let speechWords: Set<String> = ["said", "asked", "told", "replied", "whispered", "shouted", "cried", "called", "answered"]

    /// Names the story uses most, most first. A word counts as a name when
    /// it is written with a capital, is rarely written in lower case, and is
    /// used like a person at least as often as like a place.
    static func characters(in pages: [PageMatch]) -> [Character] {
        struct Tally {
            var count = 0
            var person = 0
            var place = 0
            var firstPage = Int.max
            var lastPage = 0
        }
        var tallies: [String: Tally] = [:]
        var lowercase: [String: Int] = [:]
        for page in pages {
            var previous = ""
            var pendingName: String?
            for raw in page.text.split(whereSeparator: \.isWhitespace) {
                let core = raw.drop { !$0.isLetter }
                let word = String(core.prefix { $0.isLetter })
                let rest = core.dropFirst(word.count)
                guard !word.isEmpty else {
                    previous = ""
                    pendingName = nil
                    continue
                }
                let lowered = word.lowercased()
                // "Ravi was", "Ravi laughed": the name before acts like a person.
                if let name = pendingName, personVerbs.contains(lowered) || (lowered.hasSuffix("ed") && lowered.count > 3) {
                    tallies[name]?.person += 1
                }
                pendingName = nil

                if let first = word.first, first.isUppercase, word.count >= 3, word.dropFirst().allSatisfy(\.isLowercase),
                   !notNames.contains(word), !TextRules.ignoredWords.contains(lowered) {
                    var tally = tallies[word, default: Tally()]
                    tally.count += 1
                    tally.firstPage = min(tally.firstPage, page.pageNumber)
                    tally.lastPage = max(tally.lastPage, page.pageNumber)
                    if speechWords.contains(previous) || rest.hasPrefix("'s") || rest.hasPrefix("\u{2019}s") {
                        tally.person += 1
                    } else if placeWords.contains(previous) {
                        tally.place += 1
                    }
                    tallies[word] = tally
                    // Only a name directly followed by the next word ("Ravi
                    // said", not "Ravi. Said") is judged by that word.
                    if rest.isEmpty { pendingName = word }
                } else if word.first?.isLowercase == true {
                    lowercase[lowered, default: 0] += 1
                }
                previous = lowered
            }
        }
        return tallies.compactMap { name, tally in
            guard tally.count >= 2, tally.person >= 1, tally.place <= tally.person,
                  lowercase[name.lowercased(), default: 0] * 2 <= tally.count else { return nil }
            return Character(name: name, count: tally.count, firstPage: tally.firstPage, lastPage: tally.lastPage)
        }
        .sorted { $0.count > $1.count || ($0.count == $1.count && ($0.firstPage, $0.name) < ($1.firstPage, $1.name)) }
    }

    private static let pronouns: Set<String> = ["He", "She", "They", "His", "Her", "Their", "Him", "Them"]

    /// Every sentence that names one of the characters or follows on with
    /// "He…" / "She…", in story order.
    static func lines(for names: Set<String>, in pages: [PageMatch]) -> [Line] {
        guard !names.isEmpty else { return [] }
        var result: [Line] = []
        var lastSubject: String?
        for page in pages {
            for sentence in TextRules.sentences(page.text) {
                let words = sentence.split(whereSeparator: { !$0.isLetter }).map(String.init)
                let named = words.filter(names.contains)
                let startsWithPronoun = words.first.map(pronouns.contains) ?? false
                let subject = startsWithPronoun ? lastSubject : named.first
                if !named.isEmpty || startsWithPronoun { lastSubject = subject }
                guard subject != nil || !named.isEmpty else { continue }
                result.append(Line(page: page, sentence: sentence, names: Set(named), subject: subject))
            }
        }
        return result
    }

    // MARK: Helpers

    static func passages(_ lines: [Line]) -> [EvidencePassage] {
        var seen = Set<String>()
        var total = 0
        var result: [EvidencePassage] = []
        for line in lines where seen.insert("\(line.page.pageNumber)|\(line.sentence)").inserted {
            guard total + line.sentence.count <= passageCharacters else { break }
            total += line.sentence.count
            result.append(EvidencePassage(source: result.count + 1, match: line.page, prompt: line.sentence))
        }
        return result
    }

    /// The drafted quotes that are in the passages' pages, as citations.
    static func verified(_ evidence: [StoryDraft.Evidence], passages: [EvidencePassage]) -> [Citation] {
        var seen = Set<String>()
        var result: [Citation] = []
        for item in evidence {
            let named = passages.filter { $0.source == item.source }
            for passage in named + passages {
                guard let quote = AnswerValidator.verifiedQuote(item.quote, in: passage.match.text) else { continue }
                let citation = Citation(filename: passage.match.filename, pageNumber: passage.match.pageNumber, quote: quote)
                if seen.insert(citation.id).inserted { result.append(citation) }
                break
            }
        }
        return Array(result.prefix(3))
    }

    static func citations(_ lines: [Line], limit: Int) -> [Citation] {
        var seen = Set<String>()
        return lines
            .map { Citation(filename: $0.page.filename, pageNumber: $0.page.pageNumber, quote: $0.sentence) }
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.pageNumber < $1.pageNumber }
            .prefix(limit)
            .map { $0 }
    }

    static func pageRange(_ first: Int, _ last: Int) -> String {
        first == last ? "on page \(first)" : "on pages \(first)–\(last)"
    }
}
