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
    let columns: [Column]?
    let rows: [[String]]

    static func rowText(_ row: [String]) -> String { row.joined(separator: " ") }

    func index(of column: Column) -> Int? { columns?.firstIndex(of: column) }

    /// Reads the table on a page, or nil when the page has no run of at least
    /// three rows with consecutive serial numbers and a fixed number of cells.
    static func parse(_ pageText: String) -> ResultTable? {
        let tokens = pageText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 6 else { return nil }
        for start in tokens.indices {
            guard let first = Int(tokens[start]) else { continue }
            for width in 2...12 {
                var rows: [[String]] = []
                var index = start
                while index + width <= tokens.count, Int(tokens[index]) == first + rows.count {
                    rows.append(Array(tokens[index..<(index + width)]))
                    index += width
                }
                guard rows.count >= 3 else { continue }
                let header = tokens[..<start].joined(separator: " ")
                return ResultTable(header: header, columns: columns(in: header, width: width), rows: rows)
            }
        }
        return nil
    }

    /// Orders the recognised column titles by where they appear in the header.
    static func columns(in header: String, width: Int) -> [Column]? {
        let found: [(position: Int, column: Column)] = Column.allCases.compactMap { column in
            guard let range = header.range(of: column.headerPattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
            return (header.distance(from: header.startIndex, to: range.lowerBound), column)
        }
        guard found.count == width else { return nil }
        return found.sorted { $0.position < $1.position }.map(\.column)
    }
}

/// What a question asks of a results table.
nonisolated struct TableQuestion: Sendable {
    /// Roll numbers, application numbers and other long identifiers.
    let identifiers: [String]
    /// Columns the question names ("score", "rank", ...).
    let columns: [ResultTable.Column]
    /// True for "how many ..." questions.
    let isCount: Bool
    /// The value to count, such as "422" or "absent".
    let countValue: String?

    init(_ question: String) {
        let words = TextRules.tokens(question)
        identifiers = words.filter { word in word.count >= 6 && word.filter(\.isNumber).count >= 5 }
        columns = ResultTable.Column.allCases.filter { !$0.questionWords.isDisjoint(with: words) }
        let lowered = question.lowercased()
        isCount = lowered.contains("how many") || words.contains("count")
        countValue = words.first { word in
            (word.allSatisfy(\.isNumber) && word.count < 6) || word == "absent" || word == "withheld"
        }
    }
}
