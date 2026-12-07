import Foundation
import Network
import Observation

/// App-wide state: the on-device assistant, model status and offline readiness.
@Observable
final class AppState {
    let assistant: DocumentAssistant?
    let startupError: String?
    private(set) var modelStatus: OnDeviceModelStatus = .current()
    private(set) var isNetworkConnected = true
    private(set) var statistics: LocalDocumentStore.Statistics?
    private(set) var ocrLanguages: [String] = []

    @ObservationIgnored private let pathMonitor = NWPathMonitor()

    init() {
        do {
            assistant = DocumentAssistant(store: try LocalDocumentStore.appDefault())
            startupError = nil
        } catch {
            assistant = nil
            startupError = "Could not open on-device storage: \(error.localizedDescription)"
        }
        // Only observes whether a network exists, to tell the user that being
        // offline is fine. The app never opens a network connection.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            Task { @MainActor in self?.isNetworkConnected = connected }
        }
        pathMonitor.start(queue: DispatchQueue(label: "AIDocumentAssistantOffline.network-status"))
        FoundationModelAnswerEngine.prewarm()
    }

    var databasePath: String { assistant?.store.databaseURL.path ?? "Unavailable" }

    func refreshReadiness() async {
        modelStatus = .current()
        ocrLanguages = await Task.detached { PDFIndexer.supportedOCRLanguages() }.value
        if let assistant {
            statistics = try? await assistant.store.statistics()
        }
    }
}
