import PDFKit
import UIKit
import Vision

/// Extracts text page by page, entirely on the device: PDFKit for pages with
/// a text layer, Apple Vision OCR for image-only (including color scanned) pages.
nonisolated enum PDFIndexer {
    static func pages(from url: URL, progress: (@Sendable (Int, Int) -> Void)? = nil) throws -> [PDFPagePayload] {
        guard let document = PDFDocument(url: url) else { throw IndexingError.cannotOpen }
        if document.isLocked { throw IndexingError.locked }
        guard document.pageCount > 0 else { throw IndexingError.emptyDocument }

        var pages: [PDFPagePayload] = []
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            progress?(index + 1, document.pageCount)
            guard let page = document.page(at: index) else { continue }
            let selectableText = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !selectableText.isEmpty {
                pages.append(PDFPagePayload(pageNumber: index + 1, text: selectableText, source: "selectable"))
            } else {
                let text = try autoreleasepool { try ocr(page: page) }.trimmingCharacters(in: .whitespacesAndNewlines)
                pages.append(PDFPagePayload(pageNumber: index + 1, text: text, source: "vision"))
            }
        }
        return pages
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
