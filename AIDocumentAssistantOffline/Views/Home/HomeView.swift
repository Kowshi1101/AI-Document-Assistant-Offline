import SwiftUI
import UniformTypeIdentifiers

/// Home screen: AI status chip, PDF cards (or a tap-to-add card when empty), + (Add PDF), device info and History.
struct HomeView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel: HomeViewModel
    @State private var showingPDFPicker = false
    @State private var showingHistory = false
    @State private var showingReadiness = false
    @State private var showingDeviceInfo = false
    @State private var documentToDelete: DocumentSummary?

    init(viewModel: HomeViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Ask your PDFs anything, even offline.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.top, -8)

                    if viewModel.isIndexing {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(viewModel.statusMessage)
                                .font(.subheadline)
                                .lineLimit(2)
                        }
                        .card()
                    } else if !viewModel.statusMessage.isEmpty {
                        Label(viewModel.statusMessage, systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .symbolRenderingMode(.multicolor)
                    }

                    if !viewModel.documents.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(alignment: .firstTextBaseline) {
                                Text("Your PDFs")
                                    .font(.title3.bold())
                                Text("\(viewModel.documents.count)")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("Touch and hold to delete")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                                ForEach(viewModel.documents) { document in
                                    NavigationLink(value: document) {
                                        DocumentCard(document: document)
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("Delete PDF", systemImage: "trash", role: .destructive) {
                                            documentToDelete = document
                                        }
                                    }
                                }
                                AddPDFTile { showingPDFPicker = true }
                                    .disabled(!viewModel.canImport)
                            }
                        }
                    } else if !viewModel.isIndexing {
                        EmptyLibraryView(canImport: viewModel.canImport) {
                            showingPDFPicker = true
                        }
                    }

                    if let message = viewModel.errorMessage ?? appState.startupError {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                            .card()
                    }
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("DocMate")
            .navigationDestination(for: DocumentSummary.self) { document in
                if let assistant = viewModel.assistant {
                    DocumentDetailView(viewModel: DocumentDetailViewModel(document: document, assistant: assistant))
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ModelStatusChip(status: appState.modelStatus, isNetworkConnected: appState.isNetworkConnected) {
                        showingReadiness = true
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Add PDF", systemImage: "plus") {
                        showingPDFPicker = true
                    }
                    .disabled(!viewModel.canImport)
                    DeviceInfoButton(needsAttention: appState.modelStatus.isTurnedOff) { showingDeviceInfo = true }
                    Button("History", systemImage: "clock.arrow.circlepath") {
                        Task {
                            await viewModel.loadHistory()
                            showingHistory = true
                        }
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $showingPDFPicker,
            allowedContentTypes: [.pdf],
            allowsMultipleSelection: true,
            onCompletion: viewModel.handlePickerResult
        )
        .sheet(isPresented: $showingHistory) {
            HistorySheet(history: viewModel.history)
                .presentationDetents([.medium, .large])
        }
        .confirmationDialog(
            "Delete \(documentToDelete?.filename ?? "this PDF")?",
            isPresented: Binding(get: { documentToDelete != nil }, set: { if !$0 { documentToDelete = nil } }),
            titleVisibility: .visible,
            presenting: documentToDelete
        ) { document in
            Button("Delete PDF and its history", role: .destructive) {
                Task { await viewModel.deleteDocument(document) }
            }
        } message: { _ in
            Text("Its pages, search index and saved questions are removed from this iPhone. This can't be undone. The original file in Files is not touched.")
        }
        .sheet(isPresented: $showingDeviceInfo) {
            DeviceSupportSheet(status: appState.modelStatus)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $showingReadiness) {
            OfflineReadinessView()
                .presentationDetents([.large])
        }
        .task {
            await viewModel.load()
            await appState.refreshReadiness()
        }
        .onChange(of: scenePhase) { _, phase in
            // Pick up Apple Intelligence being switched on in Settings.
            if phase == .active { Task { await appState.refreshReadiness() } }
        }
        .onChange(of: viewModel.isIndexing) { _, isIndexing in
            if !isIndexing { Task { await appState.refreshReadiness() } }
        }
    }
}
