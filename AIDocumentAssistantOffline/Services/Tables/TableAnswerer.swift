import Foundation

/// Answers questions about results-style tables exactly, without the language
/// model: "What is the score of 90000000002?" finds that roll number's row, and
/// "How many got a score of 422?" counts matching rows across the whole PDF.
/// Every answer quotes real rows, so the usual citation checks still apply.
nonisolated struct TableAnswerer: Sendable {
    let store: LocalDocumentStore

    /// Rows quoted under a count answer.
    static let exampleRows = 3

    /// An answer, or nil when the question is not a table lookup (the normal
    /// question flow then handles it).
    func answer(_ question: String, documentFilename: String) async throws -> GroundedAnswer? {
        let parsed = TableQuestion(question)
        if parsed.isCount, let value = parsed.countValue, parsed.identifiers.isEmpty {
            return try await count(value, columns: parsed.columns, documentFilename: documentFilename)
        }
        for identifier in parsed.identifiers {
            if let answer = try await row(for: identifier, asking: parsed.columns, documentFilename: documentFilename) {
                return answer
            }
        }
        return nil
    }

    // MARK: Row lookup

    private func row(for identifier: String, asking: [ResultTable.Column], documentFilename: String) async throws -> GroundedAnswer? {
        for page in try await store.pages(containingWord: identifier, filename: documentFilename, limit: 20) {
            guard let table = ResultTable.parse(page.text) else { continue }
            for row in table.rows {
                guard let matched = row.firstIndex(where: { $0.lowercased() == identifier }) else { continue }
                let citation = Citation(filename: page.filename, pageNumber: page.pageNumber, quote: ResultTable.rowText(row))
                return GroundedAnswer(answer: Self.describe(row, matched: matched, asking: asking, in: table), citations: [citation])
            }
        }
        return nil
    }

    static func describe(_ row: [String], matched: Int, asking: [ResultTable.Column], in table: ResultTable) -> String {
        let shown = row[matched]
        guard let columns = table.columns else {
            return "The row for \(shown) in this PDF reads: \(ResultTable.rowText(row))."
        }
        let subject = "\(columns[matched].label(header: table.header)) \(shown)"
        let wanted = asking.filter { $0 != columns[matched] && columns.contains($0) }
        if !wanted.isEmpty {
            let parts = wanted.compactMap { column -> String? in
                guard let index = columns.firstIndex(of: column) else { return nil }
                return "the \(column.label(header: table.header)) is \(row[index])"
            }
            return "For \(subject), " + Self.list(parts) + "."
        }
        let parts = columns.indices
            .filter { $0 != matched && columns[$0] != .serial }
            .map { "\(columns[$0].label(header: table.header)) \(row[$0])" }
        return "For \(subject): " + parts.joined(separator: ", ") + "."
    }

    // MARK: Counting

    private func count(_ value: String, columns asked: [ResultTable.Column], documentFilename: String) async throws -> GroundedAnswer? {
        let pages = try await store.pages(containingWord: value, filename: documentFilename)
        var header: String?
        var counts: [ResultTable.Column: Int] = [:]
        var examples: [ResultTable.Column: [Citation]] = [:]
        var sawTable = false

        for page in pages {
            guard let table = ResultTable.parse(page.text), let columns = table.columns else { continue }
            sawTable = true
            header = header ?? table.header
            let searched = asked.isEmpty
                ? columns.filter { ![.serial, .application, .roll].contains($0) }
                : asked.filter(columns.contains)
            for row in table.rows {
                for column in searched {
                    guard let index = columns.firstIndex(of: column), row[index].lowercased() == value else { continue }
                    counts[column, default: 0] += 1
                    if examples[column, default: []].count < Self.exampleRows {
                        examples[column, default: []].append(
                            Citation(filename: page.filename, pageNumber: page.pageNumber, quote: ResultTable.rowText(row))
                        )
                    }
                }
            }
        }

        // Not a results table: let the normal question flow answer.
        guard sawTable, let header else { return nil }
        let found = counts.filter { $0.value > 0 }.sorted { $0.value > $1.value }
        guard !found.isEmpty else { return .doesNotSay }

        let shownValue = value.allSatisfy(\.isNumber) ? value : value.uppercased()
        let text: String
        if found.count == 1, let (column, total) = found.first {
            text = "\(total) \(total == 1 ? "entry" : "entries") in this PDF \(total == 1 ? "has" : "have") a \(column.label(header: header)) of \(shownValue)."
        } else {
            let parts = found.map { "as \($0.key.label(header: header)) in \($0.value) \($0.value == 1 ? "entry" : "entries")" }
            text = "\(shownValue) appears " + Self.list(parts) + "."
        }
        var seen = Set<String>()
        let citations = found.flatMap { examples[$0.key] ?? [] }.filter { seen.insert($0.id).inserted }
        return GroundedAnswer(answer: text + " Example rows are quoted below.", citations: citations)
    }

    private static func list(_ parts: [String]) -> String {
        switch parts.count {
        case 0: return ""
        case 1: return parts[0]
        default: return parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
        }
    }
}
