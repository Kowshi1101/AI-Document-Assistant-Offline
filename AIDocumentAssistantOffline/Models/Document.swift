import Foundation

/// A PDF stored in the on-device database.
nonisolated struct DocumentSummary: Identifiable, Hashable, Sendable {
    let id: Int64
    let filename: String
    let pageCount: Int
    let indexedPageCount: Int
    /// Pages saved so far; less than `pageCount` when an import was interrupted.
    var storedPageCount: Int = 0
    let createdAt: String

    var isComplete: Bool { storedPageCount >= pageCount }
}

/// One page extracted from a PDF by PDFKit or Apple Vision OCR.
nonisolated struct PDFPagePayload: Sendable {
    /// 1-based PDF page number.
    let pageNumber: Int
    let text: String
    /// "selectable" (PDFKit text layer) or "vision" (on-device OCR).
    let source: String
}

/// A stored page that matched a search, with its full text for grounding.
nonisolated struct PageMatch: Identifiable, Hashable, Sendable {
    let pageID: Int64
    let filename: String
    /// 1-based PDF page number.
    let pageNumber: Int
    let excerpt: String
    let text: String

    var id: Int64 { pageID }
}
