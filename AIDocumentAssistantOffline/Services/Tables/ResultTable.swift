import Foundation

/// A results-style table read from one PDF page: a header, then rows that
/// start with a running serial number, for example
/// `S.No. Application Sequence Number Roll Number Total Score Rank`
/// `1 AP26000001 90000000001 331 88900`
/// `2 AP26000002 90000000002 328 90900`
nonisolated struct ResultTable: Sendable {
    /// Column kinds recognised from header words.
    enum Column: CaseIterable, Sendable {
        case serial, application, roll, name, score, rank, percentile, category

        /// Header pattern that marks where this column's title starts.
        fileprivate var headerPattern: String {
            switch self {
            case .serial: return #"\b(s\.?\s?no|sl\.?\s?no|sr\.?\s?no|serial)\b"#
            case .application: return #"\bapplication\b"#
            case .roll: return #"\broll\b"#
            case .name: return #"\bname\b"#
            case .score: return #"\b(score|marks)\b"#
            case .rank: return #"\brank\b"#
            case .percentile: return #"\bpercentile\b"#
            case .category: return #"\bcategory\b"#
            }
        }

        /// Question words that ask for this column (including common typos).
        var questionWords: Set<String> {
            switch self {
            case .serial: return ["serial"]
            case .application: return ["application"]
            case .roll: return ["roll"]
            case .name: return ["name"]
            case .score: return ["score", "scores", "scored", "marks", "mark", "sroce", "socre", "scroe", "scor"]
            case .rank: return ["rank", "ranks", "ranked", "ranking"]
            case .percentile: return ["percentile"]
            case .category: return ["category"]
            }
        }

        func label(header: String) -> String {
            switch self {
            case .serial: return "S.No."
            case .application: return "application number"
            case .roll: return "roll number"
            case .name: return "name"
            case .score: return header.lowercased().contains("total score") ? "total score" : "score"
            case .rank: return "rank"
            case .percentile: return "percentile"
            case .category: return "category"
            }
        }
    }

    let header: String
    /// One kind per row cell, or nil when the header does not name exactly
    /// as many columns as each row has cells.
    var columns: [Column]?
    let rows: [[String]]
    /// Text after the last row, such as notes and "Page 1 of 120".
    var footer: String = ""

    /// The header before its column titles, e.g. "PUBLISHED RESULT OF ENTRANCE TEST 2026".
    var title: String {
        let starts = Column.allCases.compactMap { header.range(of: $0.headerPattern, options: [.regularExpression, .caseInsensitive])?.lowerBound }
        guard let first = starts.min() else { return "" }
        return String(header[..<first]).trimmingCharacters(in: .whitespaces)
    }

    /// The first sentence of the footer, e.g. "Result is displayed in ascending order of Roll Numbers."
    var footerNote: String? {
        let sentence = TextRules.sentences(footer).first?.trimmingCharacters(in: .whitespaces) ?? ""
        return sentence.count >= 12 && sentence.contains(" ") ? sentence : nil
    }

    static func rowText(_ row: [String]) -> String { row.joined(separator: " ") }

    func index(of column: Column) -> Int? { columns?.firstIndex(of: column) }

    /// This table with `known` columns when its own header did not name them,
    /// e.g. pages after the first that repeat no header.
    func resolved(with known: [Column]?) -> ResultTable {
        guard columns == nil, let known, let width = rows.first?.count, width == known.count,
              rows.allSatisfy({ $0.count == width }) else { return self }
        var copy = self
        copy.columns = known
        return copy
    }

    /// Reads the table on a page, or nil when the page has no run of at least
    /// three rows with consecutive serial numbers. Rows usually have a fixed
    /// number of cells; when the header has a Name column, names of several
    /// words ("Rahul Kumar") are kept together in one cell.
    static func parse(_ pageText: String) -> ResultTable? {
        let tokens = pageText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 6 else { return nil }
        for start in tokens.indices {
            guard let first = Int(tokens[start]) else { continue }
            let header = tokens[..<start].joined(separator: " ")
            if header.range(of: "name", options: .caseInsensitive) != nil {
                let titled = orderedColumns(in: header)
                if titled.contains(.name), titled.count >= 3,
                   let (rows, end) = rowsWithNames(tokens, start: start, first: first, columns: titled) {
                    return ResultTable(header: header, columns: titled, rows: rows, footer: tokens[end...].joined(separator: " "))
                }
            }
            for width in 2...12 {
                var rows: [[String]] = []
                var index = start
                while index + width <= tokens.count, Int(tokens[index]) == first + rows.count {
                    rows.append(Array(tokens[index..<(index + width)]))
                    index += width
                }
                guard rows.count >= 3 else { continue }
                return ResultTable(
                    header: header,
                    columns: columns(in: header, width: width),
                    rows: rows,
                    footer: tokens[index...].joined(separator: " ")
                )
            }
        }
        return nil
    }

    /// Recognised column titles in header order.
    static func orderedColumns(in header: String) -> [Column] {
        Column.allCases.compactMap { column -> (Int, Column)? in
            guard let range = header.range(of: column.headerPattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
            return (header.distance(from: header.startIndex, to: range.lowerBound), column)
        }
        .sorted { $0.0 < $1.0 }
        .map(\.1)
    }

    /// The header's columns when it names exactly `width` of them.
    static func columns(in header: String, width: Int) -> [Column]? {
        let found = orderedColumns(in: header)
        return found.count == width ? found : nil
    }

    // MARK: Rows with multi-word names

    /// Long numbers (roll and application numbers) versus any other cell.
    private enum CellKind { case identifier, value }

    private static func kind(_ cell: String) -> CellKind {
        cell.filter(\.isNumber).count >= 5 ? .identifier : .value
    }

    /// Splits rows at each next serial number, merging the extra words of a
    /// name into the Name cell. The cells after the name must have the same
    /// kinds as in earlier rows, which also finds where the last row ends.
    private static func rowsWithNames(_ tokens: [String], start: Int, first: Int, columns: [Column]) -> ([[String]], Int)? {
        guard let nameIndex = columns.firstIndex(of: .name) else { return nil }
        let width = columns.count
        let trailing = width - nameIndex - 1
        var rows: [[String]] = []
        var index = start
        var pattern: [CellKind]?

        func merged(_ cells: ArraySlice<String>) -> [String] {
            let cells = Array(cells)
            let nameEnd = cells.count - trailing
            return Array(cells[..<nameIndex]) + [cells[nameIndex..<nameEnd].joined(separator: " ")] + Array(cells[nameEnd...])
        }
        func fits(_ cells: ArraySlice<String>) -> Bool {
            guard let pattern else { return true }
            return cells.suffix(trailing).map(kind) == pattern
        }

        while index < tokens.count, Int(tokens[index]) == first + rows.count {
            let next = String(first + rows.count + 1)
            var end: Int?
            var candidate = index + width
            while candidate < tokens.count, candidate - index <= width + 6 {
                if tokens[candidate] == next, fits(tokens[index..<candidate]) { end = candidate; break }
                candidate += 1
            }
            var isLast = false
            if end == nil {
                // The last row: the shortest run whose trailing cells look like earlier rows'.
                guard pattern != nil else { break }
                for extra in 0...6 where index + width + extra <= tokens.count {
                    if fits(tokens[index..<(index + width + extra)]) { end = index + width + extra; break }
                }
                isLast = true
            }
            guard let end else { break }
            let row = merged(tokens[index..<end])
            if pattern == nil { pattern = row.suffix(trailing).map(kind) }
            rows.append(row)
            index = end
            if isLast { break }
        }
        return rows.count >= 3 ? (rows, index) : nil
    }
}

/// What a question asks of a results table.
nonisolated struct TableQuestion: Sendable {
    /// A question about a whole numeric column.
    enum Aggregate: Sendable, Equatable {
        /// "above 600", "between 400 and 500", "at most 100" (inclusive bounds).
        case range(min: Int?, max: Int?, wording: String)
        /// "top 10", "highest score"; for rank, the best (lowest) ranks.
        case top(Int)
        /// "lowest 5", "minimum score".
        case bottom(Int)
        case average
    }

    /// Roll numbers, application numbers and other long identifiers.
    let identifiers: [String]
    /// Columns the question names ("score", "rank", ...), apart from `listColumn`.
    let columns: [ResultTable.Column]
    /// True for "how many ...", "who has ..." and "list ..." questions.
    let isCount: Bool
    /// The value to count, such as "422", "120000" or "absent".
    let countValue: String?
    /// The column to list for the matching rows: "return those roll numbers".
    let listColumn: ResultTable.Column?
    /// "who/which ..." without naming what to list: list the row's identity.
    let wantsIdentity: Bool
    let aggregate: Aggregate?

    /// Status words that fill a score or rank cell, with their plural forms.
    static let statusWords: [String: String] = [
        "absent": "absent", "absents": "absent", "absentee": "absent", "absentees": "absent",
        "withheld": "withheld", "disqualified": "disqualified", "cancelled": "cancelled",
    ]
    static let listWords: Set<String> = ["list", "return", "show", "give", "which", "who", "whose", "those", "their", "them", "print", "display", "get", "send"]
    static let countWords: Set<String> = ["how", "count", "who", "whose", "which", "list", "number"]

    init(_ question: String) {
        let words = TextRules.tokens(question)
        let lowered = question.lowercased()
        let aggregate = Self.aggregate(in: lowered)
        self.aggregate = aggregate
        let named = ResultTable.Column.allCases.filter { !$0.questionWords.isDisjoint(with: words) }
        let wantsList = !Self.listWords.isDisjoint(with: words)
        let listed = wantsList ? named.first { [.roll, .application, .name, .serial].contains($0) } : nil
        listColumn = listed
        columns = named.filter { $0 != listed }

        // In a "how many"/"who" question a number like 120000 is a value to
        // count; elsewhere a long number is something to look up.
        let countIntent = lowered.contains("how many") || lowered.contains("how much") || !Self.countWords.isDisjoint(with: words)
        let ids = words.filter { word in
            let digits = word.filter(\.isNumber).count
            if digits >= 5 && digits < word.count { return true }          // AP26000001
            guard digits == word.count else { return false }
            return countIntent ? digits >= 8 : digits >= 5                   // 90000000002
        }
        identifiers = ids
        let value: String? = aggregate != nil ? nil : words.compactMap { word -> String? in
            if word.allSatisfy(\.isNumber) && !ids.contains(word) { return word }
            return Self.statusWords[word]
        }.first
        countValue = value
        wantsIdentity = listed == nil && !Set(["who", "whose", "which"]).isDisjoint(with: words)
        isCount = value != nil && (countIntent || listed != nil)
    }

    private static func aggregate(in text: String) -> Aggregate? {
        func match(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let result = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            return (0..<result.numberOfRanges).map { index in
                Range(result.range(at: index), in: text).map { String(text[$0]) } ?? ""
            }
        }
        let number = #"(-?\d+)"#
        if let m = match(#"between\s+"# + number + #"\s+(?:and|to|-)\s+"# + number), let a = Int(m[1]), let b = Int(m[2]) {
            return .range(min: min(a, b), max: max(a, b), wording: "between \(min(a, b)) and \(max(a, b))")
        }
        if let m = match(#"(at least|minimum of|not less than|>=|≥)\s*"# + number), let a = Int(m[2]) {
            return .range(min: a, max: nil, wording: "of \(a) or more")
        }
        if let m = match(#"(above|over|more than|greater than|higher than|>)\s*"# + number), let a = Int(m[2]) {
            return .range(min: a + 1, max: nil, wording: "above \(a)")
        }
        if let m = match(#"(at most|maximum of|not more than|<=|≤)\s*"# + number), let a = Int(m[2]) {
            return .range(min: nil, max: a, wording: "of \(a) or less")
        }
        if let m = match(#"(below|under|less than|lower than|<)\s*"# + number), let a = Int(m[2]) {
            return .range(min: nil, max: a - 1, wording: "below \(a)")
        }
        if let m = match(#"\b(top|best|highest|first)\s+(\d+)\b"#), let n = Int(m[2]), n > 0 { return .top(n) }
        if let m = match(#"\b(bottom|lowest|least|worst|last)\s+(\d+)\b"#), let n = Int(m[2]), n > 0 { return .bottom(n) }
        if match(#"\b(average|mean)\b"#) != nil { return .average }
        if match(#"\b(highest|maximum|max|topper|top scorer|first rank)\b"#) != nil { return .top(1) }
        if match(#"\b(lowest|minimum|min|least)\b"#) != nil { return .bottom(1) }
        return nil
    }
}
