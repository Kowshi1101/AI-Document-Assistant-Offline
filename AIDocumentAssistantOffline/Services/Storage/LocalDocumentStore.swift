import Foundation
import SQLite3

/// On-device replacement for the FastAPI `DocumentStore`: documents, pages,
/// extracted text, an FTS5 search index and question history in one SQLite
/// file under Application Support. Nothing here touches the network.
actor LocalDocumentStore {
    nonisolated let databaseURL: URL
    private var db: OpaquePointer?
    /// False only if this SQLite build lacks FTS5; search then falls back to
    /// an in-memory term match over stored pages.
    private(set) var isFullTextSearchAvailable = true

    /// The app's database: `Application Support/AIDocumentAssistantOffline/documents.sqlite3`.
    static func appDefault() throws -> LocalDocumentStore {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        return try LocalDocumentStore(directory: support.appendingPathComponent("AIDocumentAssistantOffline", isDirectory: true))
    }

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databaseURL = directory.appendingPathComponent("documents.sqlite3")

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            throw StoreError.sqlite("Could not open the local database: \(message)")
        }
        db = handle
        try Self.createSchema(handle, ftsAvailable: &isFullTextSearchAvailable)
    }

    deinit {
        sqlite3_close(db)
    }

    // MARK: - Schema

    private static func createSchema(_ db: OpaquePointer, ftsAvailable: inout Bool) throws {
        try execute(db, """
            PRAGMA foreign_keys = ON;
            PRAGMA journal_mode = WAL;
            CREATE TABLE IF NOT EXISTS documents (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                filename TEXT NOT NULL UNIQUE,
                page_count INTEGER NOT NULL,
                created_at TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS pages (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                document_id INTEGER NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                page_number INTEGER NOT NULL,
                text TEXT NOT NULL,
                source TEXT NOT NULL,
                UNIQUE(document_id, page_number)
            );
            CREATE TABLE IF NOT EXISTS chat_history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                question TEXT NOT NULL,
                answer TEXT NOT NULL,
                citations_json TEXT NOT NULL,
                document_filename TEXT,
                created_at TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS chat_history_document ON chat_history(document_filename);
            """)
        // Columns added after the first release.
        try addColumnIfMissing(db, table: "documents", column: "fingerprint", type: "TEXT")
        try addColumnIfMissing(db, table: "chat_history", column: "export_json", type: "TEXT")
        do {
            try execute(db, """
                CREATE VIRTUAL TABLE IF NOT EXISTS page_search USING fts5(
                    page_id UNINDEXED,
                    filename,
                    page_number UNINDEXED,
                    text
                );
                """)
            ftsAvailable = true
        } catch {
            ftsAvailable = false
        }
    }

    private static func addColumnIfMissing(_ db: OpaquePointer, table: String, column: String, type: String) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK, let statement else {
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if string(statement, 1) == column { return }
        }
        try execute(db, "ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
    }

    // MARK: - Documents

    /// Where an import's pages go. `filename` may differ from the picked file's
    /// name when a different PDF with that name is already stored.
    struct ImportTarget: Sendable, Hashable {
        let documentID: Int64
        let filename: String
        let replacedExisting: Bool
    }

    /// Starts an import. The same file imported again (same fingerprint)
    /// replaces its earlier copy and keeps its history; a different PDF with
    /// the same filename is stored next to it as "name (2).pdf".
    func beginDocument(filename: String, pageCount: Int, fingerprint: String?) throws -> ImportTarget {
        let cleanName = (filename as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { throw StoreError.invalid("The PDF filename is empty.") }
        guard pageCount > 0 else { throw StoreError.invalid("The PDF contains no pages.") }

        var target: ImportTarget?
        try transaction {
            var name = cleanName
            var replaced = false
            let sameFile = try fingerprint.flatMap {
                try rows("SELECT id, filename FROM documents WHERE fingerprint = ? ORDER BY id LIMIT 1", [.text($0)]) {
                    (sqlite3_column_int64($0, 0), Self.string($0, 1))
                }.first
            }
            if let sameFile {
                name = sameFile.1
                try removeDocument(id: sameFile.0)
                replaced = true
            } else if let existing = try rows("SELECT id, fingerprint FROM documents WHERE filename = ?", [.text(cleanName)], map: {
                (sqlite3_column_int64($0, 0), sqlite3_column_type($0, 1) == SQLITE_NULL ? nil : Self.string($0, 1))
            }).first {
                if fingerprint == nil || existing.1 == nil {
                    // Unknown content (older imports, tests): keep the old
                    // replace-by-filename behavior.
                    try removeDocument(id: existing.0)
                    replaced = true
                } else {
                    name = try uniqueFilename(for: cleanName)
                }
            }
            try run(
                "INSERT INTO documents(filename, page_count, created_at, fingerprint) VALUES (?, ?, ?, ?)",
                [.text(name), .int(Int64(pageCount)), .text(Self.timestamp()), fingerprint.map(Binding.text) ?? .null]
            )
            target = ImportTarget(documentID: sqlite3_last_insert_rowid(db), filename: name, replacedExisting: replaced)
        }
        guard let target else { throw StoreError.sqlite("The PDF was not saved.") }
        return target
    }

    /// Saves one batch of an import's pages, so a long import keeps the pages
    /// read so far even if the app is closed part-way.
    func appendPages(_ pages: [PDFPagePayload], to target: ImportTarget) throws {
        let cleanPages = try pages.map { page -> PDFPagePayload in
            guard page.pageNumber >= 1 else { throw StoreError.invalid("PDF page numbers must be 1-based.") }
            return PDFPagePayload(pageNumber: page.pageNumber, text: TextRules.collapseWhitespace(page.text), source: page.source)
        }
        try transaction {
            for page in cleanPages {
                try run(
                    "INSERT OR REPLACE INTO pages(document_id, page_number, text, source) VALUES (?, ?, ?, ?)",
                    [.int(target.documentID), .int(Int64(page.pageNumber)), .text(page.text), .text(page.source)]
                )
                let pageID = sqlite3_last_insert_rowid(db)
                if isFullTextSearchAvailable && !page.text.isEmpty {
                    try run(
                        "INSERT INTO page_search(page_id, filename, page_number, text) VALUES (?, ?, ?, ?)",
                        [.int(pageID), .text(target.filename), .int(Int64(page.pageNumber)), .text(page.text)]
                    )
                }
            }
        }
    }

    /// Deletes a PDF, its pages, its search index and its question history,
    /// then compacts the database file to give the space back.
    func deleteDocument(filename: String) throws {
        try transaction {
            if let id = try queryInt("SELECT id FROM documents WHERE filename = ?", [.text(filename)]) {
                try removeDocument(id: id)
            }
            try run("DELETE FROM chat_history WHERE document_filename = ?", [.text(filename)])
        }
        try Self.execute(try connection(), "VACUUM")
    }

    private func removeDocument(id: Int64) throws {
        if isFullTextSearchAvailable {
            try run("DELETE FROM page_search WHERE page_id IN (SELECT id FROM pages WHERE document_id = ?)", [.int(id)])
        }
        try run("DELETE FROM pages WHERE document_id = ?", [.int(id)])
        try run("DELETE FROM documents WHERE id = ?", [.int(id)])
    }

    private func uniqueFilename(for filename: String) throws -> String {
        let base = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        for number in 2... {
            let candidate = ext.isEmpty ? "\(base) (\(number))" : "\(base) (\(number)).\(ext)"
            if try queryInt("SELECT id FROM documents WHERE filename = ?", [.text(candidate)]) == nil { return candidate }
        }
        return filename
    }

    /// Stores a PDF's pages, replacing an earlier import with the same filename.
    /// Question history is kept.
    @discardableResult
    func replaceDocument(filename: String, pages: [PDFPagePayload]) throws -> DocumentSummary {
        let cleanName = (filename as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { throw StoreError.invalid("The PDF filename is empty.") }
        guard !pages.isEmpty else { throw StoreError.invalid("The PDF contains no pages.") }
        guard pages.allSatisfy({ $0.pageNumber >= 1 }) else { throw StoreError.invalid("PDF page numbers must be 1-based.") }
        let target = try beginDocument(filename: cleanName, pageCount: pages.count, fingerprint: nil)
        try appendPages(pages.sorted { $0.pageNumber < $1.pageNumber }, to: target)
        guard let summary = try listDocuments().first(where: { $0.filename == cleanName }) else {
            throw StoreError.sqlite("The PDF was not saved.")
        }
        return summary
    }

    func listDocuments() throws -> [DocumentSummary] {
        try rows("""
            SELECT documents.id, documents.filename, documents.page_count, documents.created_at,
                   (SELECT COUNT(*) FROM pages WHERE pages.document_id = documents.id AND pages.text <> ''),
                   (SELECT COUNT(*) FROM pages WHERE pages.document_id = documents.id)
            FROM documents ORDER BY documents.created_at DESC, documents.id DESC
            """) { statement in
            DocumentSummary(
                id: sqlite3_column_int64(statement, 0),
                filename: Self.string(statement, 1),
                pageCount: Int(sqlite3_column_int64(statement, 2)),
                indexedPageCount: Int(sqlite3_column_int64(statement, 4)),
                storedPageCount: Int(sqlite3_column_int64(statement, 5)),
                createdAt: Self.string(statement, 3)
            )
        }
    }

    /// Every page's text without excerpts: a cheaper read for whole-PDF scans.
    func allPages(filename: String) throws -> [PageMatch] {
        try rows("""
            SELECT pages.id, documents.filename, pages.page_number, pages.text
            FROM pages JOIN documents ON documents.id = pages.document_id
            WHERE documents.filename = ? AND pages.text <> ''
            ORDER BY pages.page_number
            """, [.text(filename)]) { statement in
            PageMatch(
                pageID: sqlite3_column_int64(statement, 0),
                filename: Self.string(statement, 1),
                pageNumber: Int(sqlite3_column_int64(statement, 2)),
                excerpt: "",
                text: Self.string(statement, 3)
            )
        }
    }

    /// Every page with text, in page order (used for summaries).
    func pagesForDocument(filename: String) throws -> [PageMatch] {
        try rows("""
            SELECT pages.id, documents.filename, pages.page_number, pages.text
            FROM pages JOIN documents ON documents.id = pages.document_id
            WHERE documents.filename = ? AND pages.text <> ''
            ORDER BY pages.page_number
            """, [.text(filename)]) { statement in
            let text = Self.string(statement, 3)
            return PageMatch(
                pageID: sqlite3_column_int64(statement, 0),
                filename: Self.string(statement, 1),
                pageNumber: Int(sqlite3_column_int64(statement, 2)),
                excerpt: TextRules.excerpt(text, query: ""),
                text: text
            )
        }
    }

    /// Stored text of one page, for validating citations.
    func pageText(filename: String, pageNumber: Int) throws -> String? {
        var result: String?
        _ = try rows("""
            SELECT pages.text FROM pages JOIN documents ON documents.id = pages.document_id
            WHERE documents.filename = ? AND pages.page_number = ?
            """, [.text(filename), .int(Int64(pageNumber))]) { statement in
            result = Self.string(statement, 0)
        }
        return result
    }

    // MARK: - Search

    /// Full-text search. `requireAll` demands every meaningful term (used to
    /// ground answers); the search box uses any-term matching ranked by BM25.
    func search(_ query: String, filename: String? = nil, limit: Int = 20, requireAll: Bool = false) throws -> [PageMatch] {
        let matchQuery = TextRules.ftsMatchQuery(query, requireAll: requireAll)
        guard !matchQuery.isEmpty else { return [] }
        guard isFullTextSearchAvailable else {
            return try fallbackSearch(query, filename: filename, limit: limit, requireAll: requireAll)
        }

        var sql = "SELECT page_id, filename, page_number, text FROM page_search WHERE page_search MATCH ?"
        var bindings: [Binding] = [.text(matchQuery)]
        if let filename {
            sql += " AND filename = ?"
            bindings.append(.text((filename as NSString).lastPathComponent))
        }
        sql += " ORDER BY bm25(page_search) LIMIT ?"
        bindings.append(.int(Int64(limit)))

        return try rows(sql, bindings) { statement in
            let text = Self.string(statement, 3)
            return PageMatch(
                pageID: sqlite3_column_int64(statement, 0),
                filename: Self.string(statement, 1),
                pageNumber: Int(sqlite3_column_int64(statement, 2)),
                excerpt: TextRules.excerpt(text, query: query),
                text: text
            )
        }
    }

    /// Pages of one PDF that contain `token` as a whole word, in page order.
    /// Used by table lookups, which need every matching page rather than the
    /// best few: "how many scored 422" must see all 389 pages with "422".
    func pages(containingWord token: String, filename: String, limit: Int = 20_000) throws -> [PageMatch] {
        let word = token.lowercased()
        guard !word.isEmpty, word.allSatisfy({ $0.isLetter || $0.isNumber }) else { return [] }
        let candidates: [PageMatch]
        if isFullTextSearchAvailable {
            candidates = try rows("""
                SELECT page_id, filename, page_number, text FROM page_search
                WHERE page_search MATCH ? AND filename = ?
                ORDER BY page_number LIMIT ?
                """, [.text("text : \"\(word)\""), .text(filename), .int(Int64(limit))]) { statement in
                PageMatch(
                    pageID: sqlite3_column_int64(statement, 0),
                    filename: Self.string(statement, 1),
                    pageNumber: Int(sqlite3_column_int64(statement, 2)),
                    excerpt: "",
                    text: Self.string(statement, 3)
                )
            }
        } else {
            candidates = try pagesForDocument(filename: filename)
        }
        return candidates.filter { TextRules.tokens($0.text).contains(word) }
    }

    private func fallbackSearch(_ query: String, filename: String?, limit: Int, requireAll: Bool) throws -> [PageMatch] {
        let terms = TextRules.searchTerms(query)
        var sql = """
            SELECT pages.id, documents.filename, pages.page_number, pages.text
            FROM pages JOIN documents ON documents.id = pages.document_id WHERE pages.text <> ''
            """
        var bindings: [Binding] = []
        if let filename {
            sql += " AND documents.filename = ?"
            bindings.append(.text(filename))
        }
        let candidates: [(PageMatch, Int)] = try rows(sql, bindings) { statement in
            let text = Self.string(statement, 3)
            let words = TextRules.tokens(text)
            let hits = terms.filter { term in words.contains { $0.hasPrefix(term) } }.count
            let match = PageMatch(
                pageID: sqlite3_column_int64(statement, 0),
                filename: Self.string(statement, 1),
                pageNumber: Int(sqlite3_column_int64(statement, 2)),
                excerpt: TextRules.excerpt(text, query: query),
                text: text
            )
            return (match, hits)
        }
        return candidates
            .filter { requireAll ? $0.1 == terms.count : $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
            .map(\.0)
    }

    // MARK: - History

    @discardableResult
    func saveChat(question: String, answer: GroundedAnswer, documentFilename: String?, export: TableExport? = nil) throws -> ChatHistoryItem {
        let createdAt = Self.timestamp()
        let citationsData = try JSONEncoder().encode(answer.citations)
        let exportJSON = try export.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        let filename = documentFilename.flatMap { $0.isEmpty ? nil : $0 }
        try run(
            "INSERT INTO chat_history(question, answer, citations_json, document_filename, created_at, export_json) VALUES (?, ?, ?, ?, ?, ?)",
            [.text(question), .text(answer.answer), .text(String(decoding: citationsData, as: UTF8.self)),
             filename.map(Binding.text) ?? .null, .text(createdAt), exportJSON.map(Binding.text) ?? .null]
        )
        return ChatHistoryItem(
            id: sqlite3_last_insert_rowid(db), question: question, answer: answer.answer,
            citations: answer.citations, documentFilename: filename, createdAt: createdAt, export: export
        )
    }

    func chatHistory(documentFilename: String? = nil, limit: Int = 100) throws -> [ChatHistoryItem] {
        var sql = "SELECT id, question, answer, citations_json, document_filename, created_at, export_json FROM chat_history"
        var bindings: [Binding] = []
        if let documentFilename {
            sql += " WHERE document_filename = ?"
            bindings.append(.text(documentFilename))
        }
        sql += " ORDER BY id DESC LIMIT ?"
        bindings.append(.int(Int64(limit)))
        return try rows(sql, bindings) { statement in
            let citationsJSON = Self.string(statement, 3)
            let citations = (try? JSONDecoder().decode([Citation].self, from: Data(citationsJSON.utf8))) ?? []
            return ChatHistoryItem(
                id: sqlite3_column_int64(statement, 0),
                question: Self.string(statement, 1),
                answer: Self.string(statement, 2),
                citations: citations,
                documentFilename: sqlite3_column_type(statement, 4) == SQLITE_NULL ? nil : Self.string(statement, 4),
                createdAt: Self.string(statement, 5),
                export: sqlite3_column_type(statement, 6) == SQLITE_NULL
                    ? nil : try? JSONDecoder().decode(TableExport.self, from: Data(Self.string(statement, 6).utf8))
            )
        }
    }

    // MARK: - Status

    struct Statistics: Sendable {
        let documentCount: Int
        let pageCount: Int
        let indexedPageCount: Int
        let historyCount: Int
        let databaseBytes: Int64
        let fullTextSearch: Bool
    }

    func statistics() throws -> Statistics {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: databaseURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        return Statistics(
            documentCount: Int(try queryInt("SELECT COUNT(*) FROM documents") ?? 0),
            pageCount: Int(try queryInt("SELECT COUNT(*) FROM pages") ?? 0),
            indexedPageCount: Int(try queryInt("SELECT COUNT(*) FROM pages WHERE text <> ''") ?? 0),
            historyCount: Int(try queryInt("SELECT COUNT(*) FROM chat_history") ?? 0),
            databaseBytes: bytes,
            fullTextSearch: isFullTextSearchAvailable
        )
    }

    // MARK: - SQLite helpers

    enum Binding {
        case text(String)
        case int(Int64)
        case null
    }

    enum StoreError: LocalizedError {
        case sqlite(String)
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .sqlite(let message), .invalid(let message): return message
            }
        }
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    private static func string(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, column) else { return "" }
        return String(cString: pointer)
    }

    private static func execute(_ db: OpaquePointer, _ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(error)
            throw StoreError.sqlite(message)
        }
    }

    private func connection() throws -> OpaquePointer {
        guard let db else { throw StoreError.sqlite("The local database is closed.") }
        return db
    }

    private func prepare(_ sql: String, _ bindings: [Binding]) throws -> OpaquePointer {
        let db = try connection()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            switch binding {
            case .text(let value): sqlite3_bind_text(statement, index, value, -1, Self.sqliteTransient)
            case .int(let value): sqlite3_bind_int64(statement, index, value)
            case .null: sqlite3_bind_null(statement, index)
            }
        }
        return statement
    }

    private func run(_ sql: String, _ bindings: [Binding] = []) throws {
        let statement = try prepare(sql, bindings)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(try connection())))
        }
    }

    private func rows<T>(_ sql: String, _ bindings: [Binding] = [], map: (OpaquePointer) throws -> T) throws -> [T] {
        let statement = try prepare(sql, bindings)
        defer { sqlite3_finalize(statement) }
        var results: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_ROW {
                results.append(try map(statement))
            } else if code == SQLITE_DONE {
                return results
            } else {
                throw StoreError.sqlite(String(cString: sqlite3_errmsg(try connection())))
            }
        }
    }

    private func queryInt(_ sql: String, _ bindings: [Binding] = []) throws -> Int64? {
        try rows(sql, bindings) { sqlite3_column_int64($0, 0) }.first
    }

    private func transaction(_ body: () throws -> Void) throws {
        let db = try connection()
        try Self.execute(db, "BEGIN IMMEDIATE")
        do {
            try body()
            try Self.execute(db, "COMMIT")
        } catch {
            try? Self.execute(db, "ROLLBACK")
            throw error
        }
    }
}
