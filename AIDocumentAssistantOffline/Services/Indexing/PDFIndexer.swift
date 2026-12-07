import CryptoKit
import PDFKit
import UIKit
import Vision

/// Extracts text page by page, entirely on the device: PDFKit for pages with
/// a text layer, Apple Vision OCR for image-only (including color scanned)
/// pages, for pages whose text layer holds only a few words (a scan with a
/// page number on top), and for pages whose text layer is unreadable.
nonisolated enum PDFIndexer {
    /// A text layer shorter than this is treated as "mostly scanned".
    static let shortTextLimit = 40

    static func open(_ url: URL) throws -> PDFDocument {
        guard let document = PDFDocument(url: url) else { throw IndexingError.cannotOpen }
        if document.isLocked { throw IndexingError.locked }
        guard document.pageCount > 0 else { throw IndexingError.emptyDocument }
        return document
    }

    /// All pages at once (used by tests and small imports).
    static func pages(from url: URL, progress: (@Sendable (Int, Int) -> Void)? = nil) throws -> [PDFPagePayload] {
        let document = try open(url)
        var pages: [PDFPagePayload] = []
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            progress?(index + 1, document.pageCount)
            if let page = try page(at: index, of: document) { pages.append(page) }
        }
        return pages
    }

    /// One page's text, choosing between the text layer and OCR.
    static func page(at index: Int, of document: PDFDocument) throws -> PDFPagePayload? {
        guard let page = document.page(at: index) else { return nil }
        let number = index + 1
        let layerText = cleaned(page.string ?? "")
        if layerText.isEmpty {
            let text = try autoreleasepool { try ocr(page: page) }.trimmingCharacters(in: .whitespacesAndNewlines)
            return PDFPagePayload(pageNumber: number, text: text, source: "vision")
        }
        let garbled = looksGarbled(layerText)
        guard garbled || layerText.count < shortTextLimit else {
            return PDFPagePayload(pageNumber: number, text: layerText, source: "selectable")
        }
        let ocrText = ((try? autoreleasepool { try ocr(page: page) }) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !ocrText.isEmpty && (garbled || ocrText.count > layerText.count) {
            return PDFPagePayload(pageNumber: number, text: ocrText, source: "vision")
        }
        return PDFPagePayload(pageNumber: number, text: layerText, source: "selectable")
    }

    /// Joins words split by a hyphen at the end of a line ("informa-\ntion").
    static func cleaned(_ text: String) -> String {
        text.replacingOccurrences(of: #"(\p{L})-[ \t]*\r?\n[ \t]*(\p{Ll})"#, with: "$1$2", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True for text layers made of replacement characters, private-use glyph
    /// codes or other symbols instead of words (fonts without a text mapping).
    static func looksGarbled(_ text: String) -> Bool {
        let scalars = text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        guard scalars.count >= 20 else { return false }
        let broken = scalars.filter { $0 == "\u{FFFD}" || (0xE000...0xF8FF).contains($0.value) || CharacterSet.controlCharacters.contains($0) }.count
        let readable = scalars.filter { CharacterSet.alphanumerics.contains($0) }.count
        return Double(broken) / Double(scalars.count) > 0.1 || Double(readable) / Double(scalars.count) < 0.3
    }

    /// SHA-256 of the file, used to tell "the same PDF again" from "a different
    /// PDF with the same name".
    static func fingerprint(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Languages Apple Vision can recognize on this device without a download.
    static func supportedOCRLanguages() -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        return (try? request.supportedRecognitionLanguages()) ?? []
    }

    private static func ocr(page: PDFPage) throws -> String {
        let pageBounds = page.bounds(for: .mediaBox)
        // Render at 2x, capped so very large scans do not exhaust memory.
        let longestSide = max(pageBounds.width, pageBounds.height, 1)
        let scale = min(2, 3000 / longestSide)
        let size = CGSize(width: max(pageBounds.width, 1) * scale, height: max(pageBounds.height, 1) * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            context.cgContext.saveGState()
            context.cgContext.translateBy(x: 0, y: size.height)
            context.cgContext.scaleBy(x: scale, y: -scale)
            page.draw(with: .mediaBox, to: context.cgContext)
            context.cgContext.restoreGState()
        }
        guard let cgImage = image.cgImage else { throw IndexingError.ocrFailed }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])
        return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
    }
}

nonisolated enum IndexingError: LocalizedError {
    case cannotOpen
    case locked
    case emptyDocument
    case ocrFailed

    var errorDescription: String? {
        switch self {
        case .cannotOpen: return "Could not open the PDF."
        case .locked: return "The PDF is password-protected. Unlock it before importing."
        case .emptyDocument: return "The PDF contains no pages."
        case .ocrFailed: return "Local OCR could not read an image-only page."
        }
    }
}
