import Foundation

/// A full list that is too long to show in the answer, for the Share button.
nonisolated struct TableExport: Codable, Sendable, Hashable {
    let title: String
    let text: String
}

nonisolated struct TableResult: Sendable {
    let answer: GroundedAnswer
    var export: TableExport? = nil
}

/// Answers questions about results-style tables exactly, without the language
/// model:
/// - "What is the score of 90000000002?" reads that roll number's row.
/// - "How many got a score of 422?" counts matching rows across the whole PDF,
///   and "... return those roll numbers" lists them.
/// - "Summarize this PDF" describes the table: title, columns, row count,
///   value ranges and status counts such as ABSENT.
/// Every answer quotes real text from the pages, so the usual checks still apply.
nonisolated struct TableAnswerer: Sendable {
    let store: LocalDocumentStore

    /// Rows quoted under a count answer.
    static let exampleRows = 3
    /// Values listed inside the answer text; the rest go to the Share list.
    static let listedInline = 100

    /// An answer, or nil when the question is not a table question (the normal
    /// question flow then handles it).
    func answer(_ question: String, documentFilename: String) async throws -> TableResult? {
        if TextRules.isSummaryRequest(question) && TextRules.summaryTopicTerms(question).isEmpty {
            return try await summary(documentFilename: documentFilename)
        }
        let parsed = TableQuestion(question)
        if let aggregate = parsed.aggregate, parsed.identifiers.isEmpty {
            return try await self.aggregate(aggregate, question: parsed, documentFilename: documentFilename)
        }
        if parsed.isCount, let value = parsed.countValue, parsed.identifiers.isEmpty {
            let listing = parsed.listColumn ?? (parsed.wantsIdentity ? .roll : nil)
            return try await count(value, columns: parsed.columns, listing: listing, documentFilename: documentFilename)
        }
        for identifier in parsed.identifiers {
            if let answer = try await row(for: identifier, asking: parsed.columns, documentFilename: documentFilename) {
                return TableResult(answer: answer)
            }
        }
        return nil
    }

    /// Column titles from the first table page that names them, for pages
    /// that repeat no header.
    private func documentColumns(_ documentFilename: String) async throws -> (columns: [ResultTable.Column], header: String)? {
        for number in 1...5 {
            guard let text = try await store.pageText(filename: documentFilename, pageNumber: number) else { continue }
            if let table = ResultTable.parse(text), let columns = table.columns { return (columns, table.header) }
        }
        return nil
    }

    // MARK: Row lookup

    /// Every row holding `identifier` (a roll number can appear twice), up to 5.
    private func row(for identifier: String, asking: [ResultTable.Column], documentFilename: String) async throws -> GroundedAnswer? {
        var known: (columns: [ResultTable.Column], header: String)??
        var found: [(text: String, citation: Citation)] = []
        for page in try await store.pages(containingWord: identifier, filename: documentFilename, limit: 20) {
            guard var table = ResultTable.parse(page.text) else { continue }
            if table.columns == nil {
                if known == nil { known = .some(try await documentColumns(documentFilename)) }
                table = table.resolved(with: known??.columns)
            }
            for row in table.rows {
                guard let matched = row.firstIndex(where: { $0.lowercased() == identifier }), found.count < 5 else { continue }
                let citation = Citation(filename: page.filename, pageNumber: page.pageNumber, quote: ResultTable.rowText(row))
                let header = table.header.isEmpty ? (known??.header ?? "") : table.header
                let described = Self.describe(row, matched: matched, asking: asking, in: ResultTable(header: header, columns: table.columns, rows: []))
                found.append((described, citation))
            }
        }
        guard !found.isEmpty else { return nil }
        if found.count == 1 { return GroundedAnswer(answer: found[0].text, citations: [found[0].citation]) }
        let text = "\(identifier.uppercased()) appears in \(found.count) rows. "
            + found.enumerated().map { "\($0.offset + 1). \($0.element.text)" }.joined(separator: " ")
        return GroundedAnswer(answer: text, citations: found.map(\.citation))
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
            return "For \(subject), " + list(parts) + "."
        }
        let parts = columns.indices
            .filter { $0 != matched && columns[$0] != .serial }
            .map { "\(columns[$0].label(header: table.header)) \(row[$0])" }
        return "For \(subject): " + parts.joined(separator: ", ") + "."
    }

    // MARK: Counting and listing

    private func count(
        _ value: String,
        columns asked: [ResultTable.Column],
        listing listColumn: ResultTable.Column?,
        documentFilename: String
    ) async throws -> TableResult? {
        let pages = try await store.pages(containingWord: value, filename: documentFilename)
        var header: String?
        var columnOrder: [ResultTable.Column] = []
        var counts: [ResultTable.Column: Int] = [:]
        var matchedRows = 0
        var examples: [Citation] = []
        var listed: [String] = []
        var sawTable = false

        var known: (columns: [ResultTable.Column], header: String)??
        for page in pages {
            guard var table = ResultTable.parse(page.text) else { continue }
            if table.columns == nil {
                if known == nil { known = .some(try await documentColumns(documentFilename)) }
                table = table.resolved(with: known??.columns)
            }
            guard let columns = table.columns else { continue }
            sawTable = true
            header = header ?? (table.header.isEmpty ? known??.header : table.header) ?? ""
            if columnOrder.isEmpty { columnOrder = columns }
            let searched = asked.isEmpty
                ? columns.filter { ![.serial, .application, .roll, .name].contains($0) }
                : asked.filter(columns.contains)
            let listIndex = listColumn.flatMap { columns.firstIndex(of: $0) }
            for row in table.rows {
                var rowMatches = false
                for column in searched {
                    guard let index = columns.firstIndex(of: column), row[index].lowercased() == value else { continue }
                    counts[column, default: 0] += 1
                    rowMatches = true
                }
                guard rowMatches else { continue }
                matchedRows += 1
                if examples.count < Self.exampleRows {
                    examples.append(Citation(filename: page.filename, pageNumber: page.pageNumber, quote: ResultTable.rowText(row)))
                }
                if let listIndex { listed.append(row[listIndex]) }
            }
        }

        // Not a results table: let the normal question flow answer.
        guard sawTable, let header else { return nil }
        let found = counts.filter { $0.value > 0 }.sorted {
            (columnOrder.firstIndex(of: $0.key) ?? 0) < (columnOrder.firstIndex(of: $1.key) ?? 0)
        }
        guard !found.isEmpty else { return TableResult(answer: .doesNotSay) }

        let isNumber = value.allSatisfy(\.isNumber)
        let shownValue = isNumber ? value : value.uppercased()
        func has(_ total: Int, _ column: ResultTable.Column) -> String {
            let label = column.label(header: header)
            let entries = Self.entries(total)
            return isNumber
                ? "\(entries) \(total == 1 ? "has" : "have") a \(label) of \(shownValue)"
                : "\(entries) \(total == 1 ? "is" : "are") marked \(shownValue) for \(label)"
        }

        var text: String
        if found.count == 1, let only = found.first {
            text = "In this PDF, \(has(only.value, only.key))."
        } else if found.allSatisfy({ $0.value == matchedRows }) {
            // The same rows match in every column, e.g. "ABSENT ABSENT".
            let labels = Self.list(found.map { $0.key.label(header: header) })
            let verb = matchedRows == 1 ? (isNumber ? "has" : "is") : (isNumber ? "have" : "are")
            text = isNumber
                ? "In this PDF, \(Self.entries(matchedRows)) \(verb) \(shownValue) as their \(labels)."
                : "In this PDF, \(Self.entries(matchedRows)) \(verb) marked \(shownValue) for \(labels)."
        } else {
            let parts = found.map { "\($0.key.label(header: header)) in \($0.value.formatted())" }
            text = "In this PDF, \(Self.entries(matchedRows)) \(matchedRows == 1 ? "contains" : "contain") \(shownValue): as " + Self.list(parts) + "."
        }

        var export: TableExport?
        if let listColumn {
            let label = listColumn.label(header: header)
            let shown = listed.prefix(Self.listedInline)
            text += " Their \(label)s: " + shown.joined(separator: ", ")
            if listed.count > shown.count {
                text += ", … and \((listed.count - shown.count).formatted()) more. Tap Share to get all \(listed.count.formatted())."
                let title = "\(listed.count.formatted()) \(label)s (\(shownValue))"
                export = TableExport(title: title, text: ([label] + listed).joined(separator: "\n"))
            } else {
                text += "."
            }
        }
        text += examples.count == 1 ? " An example row is quoted below." : " Example rows are quoted below."
        return TableResult(answer: GroundedAnswer(answer: text, citations: examples), export: export)
    }

    // MARK: Ranges, top N and averages

    private func aggregate(_ aggregate: TableQuestion.Aggregate, question: TableQuestion, documentFilename: String) async throws -> TableResult? {
        let pages = try await store.allPages(filename: documentFilename)
        guard let firstTable = pages.lazy.prefix(5).compactMap({ ResultTable.parse($0.text) }).first(where: { $0.columns != nil }),
              let columns = firstTable.columns else { return nil }
        let header = firstTable.header
        let numeric: [ResultTable.Column] = [.score, .rank, .percentile]
        guard let column = question.columns.first(where: { numeric.contains($0) && columns.contains($0) })
                ?? numeric.first(where: columns.contains),
              let valueIndex = columns.firstIndex(of: column) else { return nil }
        let identity = question.listColumn ?? [.roll, .application, .name].first(where: columns.contains)
        let identityIndex = identity.flatMap { columns.firstIndex(of: $0) }
        let label = column.label(header: header)
        // Rank 1 is the best rank; for scores the highest value is best.
        let lowerIsBetter = column == .rank

        var matched: [(value: Int, row: [String], page: Int)] = []
        var count = 0
        var sum = 0
        var lowest: (value: Int, row: [String], page: Int)?
        var highest: (value: Int, row: [String], page: Int)?

        for page in pages {
            guard let table = ResultTable.parse(page.text)?.resolved(with: columns), table.columns == columns else { continue }
            for row in table.rows {
                guard let value = Int(row[valueIndex]) else { continue }   // ABSENT, WITHHELD
                let entry = (value, row, page.pageNumber)
                switch aggregate {
                case .range(let low, let high, _):
                    if value >= (low ?? .min) && value <= (high ?? .max) { count += 1; matched.append(entry) }
                case .top, .bottom:
                    matched.append(entry)
                case .average:
                    count += 1
                    sum += value
                    if value < (lowest?.value ?? .max) { lowest = entry }
                    if value > (highest?.value ?? .min) { highest = entry }
                }
            }
        }

        func who(_ row: [String]) -> String {
            guard let identity, let identityIndex else { return ResultTable.rowText(row) }
            return "\(identity.label(header: header)) \(row[identityIndex])"
        }
        func cite(_ entry: (value: Int, row: [String], page: Int)) -> Citation {
            Citation(filename: documentFilename, pageNumber: entry.page, quote: ResultTable.rowText(entry.row))
        }

        switch aggregate {
        case .range(_, _, let wording):
            guard count > 0 else { return TableResult(answer: .doesNotSay) }
            var text = "In this PDF, \(Self.entries(count)) \(count == 1 ? "has" : "have") a \(label) \(wording)."
            var export: TableExport?
            if let listColumn = question.listColumn, let listIndex = columns.firstIndex(of: listColumn) {
                let values = matched.map { $0.row[listIndex] }
                (text, export) = Self.appendList(values, label: listColumn.label(header: header), title: "\(label) \(wording)", to: text)
            }
            text += " Example rows are quoted below."
            return TableResult(answer: GroundedAnswer(answer: text, citations: matched.prefix(Self.exampleRows).map(cite)), export: export)

        case .top(let n), .bottom(let n):
            guard !matched.isEmpty else { return TableResult(answer: .doesNotSay) }
            let wantsBest: Bool = { if case .top = aggregate { return true } else { return false } }()
            let ascending = wantsBest == lowerIsBetter
            let ranked = matched.sorted { ascending ? $0.value < $1.value : $0.value > $1.value }.prefix(n)
            let lines = ranked.enumerated().map { "\($0.offset + 1). \(label) \($0.element.value) — \(who($0.element.row))" }
            let heading: String
            if n == 1 {
                let entry = ranked[ranked.startIndex]
                heading = "The \(wantsBest ? "best" : "lowest") \(label) in this PDF is \(entry.value), for \(who(entry.row))."
                return TableResult(answer: GroundedAnswer(answer: heading, citations: [cite(entry)]))
            }
            heading = "\(wantsBest ? "Top" : "Bottom") \(ranked.count) by \(label)\(lowerIsBetter ? " (rank 1 is best)" : ""):"
            var text = heading + " " + lines.prefix(Self.listedInline).joined(separator: "; ")
            var export: TableExport?
            if lines.count > Self.listedInline {
                text += "; … and \((lines.count - Self.listedInline).formatted()) more. Tap Share to get all \(lines.count.formatted())."
                export = TableExport(title: "\(lines.count.formatted()) entries by \(label)", text: lines.joined(separator: "\n"))
            } else {
                text += "."
            }
            return TableResult(answer: GroundedAnswer(answer: text, citations: ranked.prefix(10).map(cite)), export: export)

        case .average:
            guard count > 0, let lowest, let highest else { return TableResult(answer: .doesNotSay) }
            let average = (Double(sum) / Double(count)).formatted(.number.precision(.fractionLength(0...1)))
            let text = "The average \(label) is \(average) across \(Self.entries(count)) with a number (entries such as ABSENT are not counted). It ranges from \(lowest.value) (\(who(lowest.row))) to \(highest.value) (\(who(highest.row)))."
            return TableResult(answer: GroundedAnswer(answer: text, citations: [cite(lowest), cite(highest)]))
        }
    }

    /// Adds the first `listedInline` values to `text`, and a Share list when there are more.
    private static func appendList(_ values: [String], label: String, title: String, to text: String) -> (String, TableExport?) {
        guard !values.isEmpty else { return (text, nil) }
        let shown = values.prefix(listedInline)
        var text = text + " Their \(label)s: " + shown.joined(separator: ", ")
        guard values.count > shown.count else { return (text + ".", nil) }
        text += ", … and \((values.count - shown.count).formatted()) more. Tap Share to get all \(values.count.formatted())."
        return (text, TableExport(title: "\(values.count.formatted()) \(label)s (\(title))", text: ([label] + values).joined(separator: "\n")))
    }

    // MARK: Summary

    /// Describes a results-table PDF, or nil when its first page is not one.
    private func summary(documentFilename: String) async throws -> TableResult? {
        let pages = try await store.allPages(filename: documentFilename)
        guard let firstPage = pages.first,
              let first = ResultTable.parse(firstPage.text),
              let columns = first.columns else { return nil }

        var rowCount = 0
        var tablePages = 0
        var numbers: [ResultTable.Column: (min: Int, max: Int, sum: Int, count: Int)] = [:]
        var statuses: [String: Int] = [:]
        var best: (value: Int, row: [String], page: Int)?
        let scoreIndex = columns.firstIndex(of: .score)
        let summarised = columns.indices.filter { ![.serial, .application, .roll, .name].contains(columns[$0]) }

        for page in pages {
            guard let table = ResultTable.parse(page.text)?.resolved(with: columns), table.columns == columns else { continue }
            tablePages += 1
            rowCount += table.rows.count
            for row in table.rows {
                var rowStatuses = Set<String>()
                for index in summarised {
                    let cell = row[index]
                    if let number = Int(cell) {
                        var stats = numbers[columns[index]] ?? (number, number, 0, 0)
                        stats = (min(stats.min, number), max(stats.max, number), stats.sum + number, stats.count + 1)
                        numbers[columns[index]] = stats
                        if index == scoreIndex, number > (best?.value ?? .min) {
                            best = (number, row, page.pageNumber)
                        }
                    } else {
                        rowStatuses.insert(cell.uppercased())
                    }
                }
                for status in rowStatuses { statuses[status, default: 0] += 1 }
            }
        }

        let header = first.header
        var sentences: [String] = []
        var citations: [Citation] = []
        if !first.title.isEmpty {
            sentences.append("This PDF is the \(first.title).")
            citations.append(Citation(filename: firstPage.filename, pageNumber: firstPage.pageNumber, quote: first.title))
        }
        let names = columns.map { $0.label(header: header) }
        sentences.append("It is a table of \(Self.entries(rowCount)) on \(tablePages.formatted()) pages, with the columns " + Self.list(names) + ".")
        if let note = first.footerNote {
            sentences.append(note)
            citations.append(Citation(filename: firstPage.filename, pageNumber: firstPage.pageNumber, quote: note))
        }
        for index in summarised {
            guard let stats = numbers[columns[index]], stats.count > 0 else { continue }
            let label = columns[index].label(header: header)
            var sentence = "The \(label) ranges from \(stats.min.formatted()) to \(stats.max.formatted())"
            if columns[index] != .rank {
                let average = Double(stats.sum) / Double(stats.count)
                sentence += " (average \(average.formatted(.number.precision(.fractionLength(0)))))"
            }
            sentences.append(sentence + " across \(Self.entries(stats.count)).")
        }
        if !statuses.isEmpty {
            let parts = statuses.sorted { $0.value > $1.value }.map { "\(Self.entries($0.value)) \($0.value == 1 ? "is" : "are") marked \($0.key)" }
            sentences.append(Self.list(parts) + ".")
        }
        if let best, let scoreIndex, let rollIndex = columns.firstIndex(of: .roll) ?? columns.firstIndex(of: .application) {
            sentences.append("The highest \(columns[scoreIndex].label(header: header)), \(best.value), belongs to \(columns[rollIndex].label(header: header)) \(best.row[rollIndex]).")
            citations.append(Citation(filename: documentFilename, pageNumber: best.page, quote: ResultTable.rowText(best.row)))
        }
        if citations.isEmpty, let row = first.rows.first {
            citations.append(Citation(filename: firstPage.filename, pageNumber: firstPage.pageNumber, quote: ResultTable.rowText(row)))
        }
        return TableResult(answer: GroundedAnswer(answer: sentences.joined(separator: " "), citations: citations))
    }

    // MARK: Wording

    private static func entries(_ count: Int) -> String {
        "\(count.formatted()) \(count == 1 ? "entry" : "entries")"
    }

    private static func list(_ parts: [String]) -> String {
        switch parts.count {
        case 0: return ""
        case 1: return parts[0]
        default: return parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
        }
    }
}
