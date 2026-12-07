import Foundation
import Observation
import PDFKit
import UIKit

/// State and actions for the home screen: the PDF list, importing, and all history.
@Observable
final class HomeViewModel {
    private(set) var documents: [DocumentSummary] = []
    private(set) var history: [ChatHistoryItem] = []
    private(set) var statusMessage = ""
    private(set) var isIndexing = false
    var errorMessage: String?

    let assistant: DocumentAssistant?

    init(assistant: DocumentAssistant?) {
        self.assistant = assistant
    }

    var canImport: Bool { assistant != nil && !isIndexing }

    func load() async {
        await loadDocuments()
        await loadHistory()
    }

    func handlePickerResult(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard !urls.isEmpty else { return }
            Task { await importPDFs(urls) }
        } catch {
            errorMessage = "PDF selection failed: \(error.localizedDescription)"
        }
    }

    /// Reads each PDF on the device (PDFKit, then Vision OCR for scanned pages)
    /// and saves its pages. One failing file does not stop the others.
    func importPDFs(_ urls: [URL]) async {
        guard let assistant else { return }
        isIndexing = true
        errorMessage = nil
        var failures: [String] = []
        var renamed: [String] = []
        // Ask iOS for extra time so leaving the app does not stop an import at once.
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Import PDFs")
        defer { UIApplication.shared.endBackgroundTask(backgroundTask) }

        for (offset, url) in urls.enumerated() {
            let fileLabel = "Reading \(offset + 1) of \(urls.count): \(url.lastPathComponent)"
            statusMessage = fileLabel
            let hasAccess = url.startAccessingSecurityScopedResource()
            defer {
                if hasAccess { url.stopAccessingSecurityScopedResource() }
            }

            do {
                let target = try await Task.detached(priority: .userInitiated) { [assistant] in
                    try await Self.read(url, into: assistant) { page, total in
                        Task { @MainActor [weak self] in
                            self?.statusMessage = "\(fileLabel) · page \(page) of \(total)"
                        }
                    }
                }.value
                if target.filename != url.lastPathComponent {
                    renamed.append("\(url.lastPathComponent) → \(target.filename)")
                }
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        isIndexing = false
        if failures.isEmpty {
            statusMessage = "Indexed \(urls.count) PDF\(urls.count == 1 ? "" : "s") on this iPhone."
            if !renamed.isEmpty {
                statusMessage += " A different PDF already had the same name, so this one was saved as: " + renamed.joined(separator: ", ") + "."
            }
        } else {
            errorMessage = failures.joined(separator: "\n")
            statusMessage = "Finished with \(failures.count) error\(failures.count == 1 ? "" : "s")."
        }
        await loadDocuments()
    }

    /// Reads a PDF page by page and saves it in batches of `batchSize`, so an
    /// interrupted import keeps the pages read so far.
    nonisolated static func read(
        _ url: URL,
        into assistant: DocumentAssistant,
        batchSize: Int = 50,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> LocalDocumentStore.ImportTarget {
        let document = try PDFIndexer.open(url)
        let total = document.pageCount
        let target = try await assistant.beginImport(
            filename: url.lastPathComponent, pageCount: total, fingerprint: PDFIndexer.fingerprint(of: url)
        )
        var batch: [PDFPagePayload] = []
        for index in 0..<total {
            try Task.checkCancellation()
            progress(index + 1, total)
            if let page = try PDFIndexer.page(at: index, of: document) { batch.append(page) }
            if batch.count >= batchSize {
                try await assistant.appendPages(batch, to: target)
                batch.removeAll(keepingCapacity: true)
            }
        }
        if !batch.isEmpty { try await assistant.appendPages(batch, to: target) }
        return target
    }

    func deleteDocument(_ document: DocumentSummary) async {
        guard let assistant else { return }
        do {
            try await assistant.deleteDocument(filename: document.filename)
            statusMessage = "Deleted \(document.filename) and its history from this iPhone."
        } catch {
            errorMessage = "Could not delete \(document.filename): \(error.localizedDescription)"
        }
        await load()
    }

    func loadDocuments() async {
        guard let assistant else { return }
        do {
            documents = try await assistant.documents()
        } catch {
            errorMessage = "Could not load your PDFs: \(error.localizedDescription)"
        }
    }

    func loadHistory() async {
        guard let assistant else { return }
        do {
            history = try await assistant.history()
        } catch {
            errorMessage = "Could not load question history: \(error.localizedDescription)"
        }
    }
}
