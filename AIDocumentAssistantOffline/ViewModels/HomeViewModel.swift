import Foundation
import Observation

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

        for (offset, url) in urls.enumerated() {
            let fileLabel = "Reading \(offset + 1) of \(urls.count): \(url.lastPathComponent)"
            statusMessage = fileLabel
            let hasAccess = url.startAccessingSecurityScopedResource()
            defer {
                if hasAccess { url.stopAccessingSecurityScopedResource() }
            }

            do {
                let pages = try await Task.detached(priority: .userInitiated) {
                    try PDFIndexer.pages(from: url) { page, total in
                        Task { @MainActor [weak self] in
                            self?.statusMessage = "\(fileLabel) · page \(page) of \(total)"
                        }
                    }
                }.value
                try await assistant.index(filename: url.lastPathComponent, pages: pages)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        isIndexing = false
        if failures.isEmpty {
            statusMessage = "Indexed \(urls.count) PDF\(urls.count == 1 ? "" : "s") on this iPhone."
        } else {
            errorMessage = failures.joined(separator: "\n")
            statusMessage = "Finished with \(failures.count) error\(failures.count == 1 ? "" : "s")."
        }
        await loadDocuments()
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
