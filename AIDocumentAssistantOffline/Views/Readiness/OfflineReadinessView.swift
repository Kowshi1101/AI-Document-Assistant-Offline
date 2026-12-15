import SwiftUI

/// Shows whether everything the app needs is on the device, so the user can
/// confirm it will work in Airplane Mode.
struct OfflineReadinessView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var isChecking = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ReadinessRow(
                        title: "Ready for offline use",
                        detail: overallDetail,
                        state: appState.assistant == nil ? .failed : .ok
                    )
                }

                Section("Checks") {
                    ReadinessRow(
                        title: "On-device storage",
                        detail: storageDetail,
                        state: appState.assistant == nil ? .failed : .ok
                    )
                    ReadinessRow(
                        title: "PDF text extraction (PDFKit)",
                        detail: "Built into iOS. Reads selectable text page by page.",
                        state: .ok
                    )
                    ReadinessRow(
                        title: "Scanned page OCR (Apple Vision)",
                        detail: appState.ocrLanguages.isEmpty
                            ? "Checking recognition languages…"
                            : "Runs on this iPhone. Languages: \(appState.ocrLanguages.prefix(6).joined(separator: ", "))\(appState.ocrLanguages.count > 6 ? "…" : "")",
                        state: appState.ocrLanguages.isEmpty ? .warning : .ok
                    )
                    ReadinessRow(
                        title: "Full-text search (SQLite FTS5)",
                        detail: (appState.statistics?.fullTextSearch ?? true)
                            ? "Indexed search runs locally."
                            : "FTS5 is unavailable; using slower local term matching.",
                        state: (appState.statistics?.fullTextSearch ?? true) ? .ok : .warning
                    )
                    ReadinessRow(
                        title: appState.modelStatus.title,
                        detail: appState.modelStatus.detail,
                        state: appState.modelStatus.isAvailable ? .ok : .warning
                    )
                    ReadinessRow(
                        title: "Server connection",
                        detail: "None required. The app has no backend and never uploads documents or questions.",
                        state: .ok
                    )
                    ReadinessRow(
                        title: "Network right now",
                        detail: appState.isNetworkConnected
                            ? "Connected, but not used. You can switch on Airplane Mode."
                            : "Offline. Import, search, answers and history all keep working.",
                        state: .ok
                    )
                }

                if case .notReady = appState.modelStatus {
                    Section("Set up the on-device model") {
                        Text("Open Settings › Apple Intelligence & Siri and turn on Apple Intelligence. iOS downloads the model once; after that, answers are generated fully offline.")
                            .font(.footnote)
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                    }
                }

                Section("About DocMate") {
                    LabeledContent("Version", value: Self.appVersion)
                }
            }
            .navigationTitle("Offline readiness")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Check again", systemImage: "arrow.clockwise") {
                        Task {
                            isChecking = true
                            await appState.refreshReadiness()
                            isChecking = false
                        }
                    }
                    .disabled(isChecking)
                }
            }
            .task { await appState.refreshReadiness() }
        }
    }

    /// "1.0 (1)": the App Store version, then the build number.
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    private var overallDetail: String {
        guard appState.assistant != nil else { return appState.startupError ?? "Storage is unavailable." }
        return appState.modelStatus.isAvailable
            ? "Everything runs on this iPhone, including AI answers."
            : "Import, OCR, search and cited answers work offline. Generated answers need Apple Intelligence."
    }

    private var storageDetail: String {
        guard let stats = appState.statistics else { return appState.databasePath }
        let size = ByteCountFormatter.string(fromByteCount: stats.databaseBytes, countStyle: .file)
        return "\(stats.documentCount) PDFs, \(stats.indexedPageCount) of \(stats.pageCount) pages with text, \(stats.historyCount) saved answers · \(size) in Application Support"
    }
}

private struct ReadinessRow: View {
    enum State { case ok, warning, failed }

    let title: String
    let detail: String
    let state: State

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var icon: String {
        switch state {
        case .ok: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch state {
        case .ok: return .green
        case .warning: return .orange
        case .failed: return .red
        }
    }
}
