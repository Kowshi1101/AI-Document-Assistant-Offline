import SwiftUI
import UniformTypeIdentifiers

/// Home screen: model status, PDF cards, + (Add PDF) and History.
struct HomeView: View {
    @Environment(AppState.self) private var appState
    @State private var viewModel: HomeViewModel
    @State private var showingPDFPicker = false
    @State private var showingHistory = false
    @State private var showingReadiness = false
    @State private var documentToDelete: DocumentSummary?

    init(viewModel: HomeViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ModelStatusCard(status: appState.modelStatus, isNetworkConnected: appState.isNetworkConnected) {
                        showingReadiness = true
                    }

                    if viewModel.isIndexing {
                        ProgressView(viewModel.statusMessage)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if !viewModel.statusMessage.isEmpty {
                        Text(viewModel.statusMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    if !viewModel.documents.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Your PDFs")
                                .font(.headline)
                            Text("Touch and hold a PDF to delete it.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                                ForEach(viewModel.documents) { document in
                                    NavigationLink(value: document) {
                                        DocumentCard(document: document)
                                    }
                                    .contextMenu {
                                        Button("Delete PDF", systemImage: "trash", role: .destructive) {
                                            documentToDelete = document
                                        }
                                    }
                                }
                            }
                        }
                    } else if !viewModel.isIndexing {
                        ContentUnavailableView(
                            "No PDFs yet",
                            systemImage: "doc.badge.plus",
                            description: Text("Tap + to add one or more PDFs. They are read and stored only on this iPhone.")
                        )
                    }

                    if let message = viewModel.errorMessage ?? appState.startupError {
                        Text(message)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }
                .padding()
            }
            .navigationTitle("Document Assistant")
            .navigationDestination(for: DocumentSummary.self) { document in
                if let assistant = viewModel.assistant {
                    DocumentDetailView(viewModel: DocumentDetailViewModel(document: document, assistant: assistant))
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Add PDF", systemImage: "plus") {
                        showingPDFPicker = true
                    }
                    .disabled(!viewModel.canImport)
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
        .sheet(isPresented: $showingReadiness) {
            OfflineReadinessView()
                .presentationDetents([.large])
        }
        .task {
            await viewModel.load()
            await appState.refreshReadiness()
        }
        .onChange(of: viewModel.isIndexing) { _, isIndexing in
            if !isIndexing { Task { await appState.refreshReadiness() } }
        }
    }
}
