import SwiftUI

/// One PDF's assistant page: search, Ask On-Device AI, answer and history.
struct DocumentDetailView: View {
    @Environment(AppState.self) private var appState
    @State private var viewModel: DocumentDetailViewModel
    @State private var showingHistory = false

    init(viewModel: DocumentDetailViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(viewModel.document.filename)
                        .font(.title3.weight(.semibold))
                    Text("\(viewModel.document.pageCount) page\(viewModel.document.pageCount == 1 ? "" : "s") · searching only this PDF")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    TextField("Search or ask about this PDF", text: $viewModel.query)
                        .textFieldStyle(.roundedBorder)
                        .disabled(viewModel.isBusy)
                        .submitLabel(.search)
                        .onSubmit { Task { await viewModel.search() } }
                    Button("Search", systemImage: "magnifyingglass") {
                        Task { await viewModel.search() }
                    }
                    .labelStyle(.iconOnly)
                    .disabled(!viewModel.canSubmit)
                }

                Button("Ask On-Device AI", systemImage: "bubble.left.and.text.bubble.right") {
                    Task { await viewModel.ask() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!viewModel.canSubmit)

                // The answer comes first; the matching pages follow it.
                if viewModel.isAsking {
                    ProgressView(viewModel.progress ?? (appState.modelStatus.isAvailable
                                 ? "Thinking on this iPhone…"
                                 : "Finding the answer in this PDF…"))
                }

                if let response = viewModel.response {
                    AnswerCard(answer: response.answer, engine: response.engine, export: response.export, note: response.note)
                }

                if let errorMessage = viewModel.errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                if viewModel.isSearching {
                    ProgressView("Searching this PDF on your iPhone…")
                }

                if !viewModel.results.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Results in this PDF")
                            .font(.headline)
                        ForEach(viewModel.results) { result in
                            SearchResultRow(result: result)
                        }
                    }
                } else if viewModel.hasSearched && !viewModel.isSearching {
                    Text("No pages in this PDF match that search.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
        }
        .navigationTitle("PDF Assistant")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("History", systemImage: "clock.arrow.circlepath") {
                    showingHistory = true
                }
            }
        }
        .sheet(isPresented: $showingHistory) {
            HistorySheet(history: viewModel.history, documentTitle: viewModel.document.filename)
                .presentationDetents([.medium, .large])
        }
        .task {
            await viewModel.loadHistory()
        }
    }
}

private struct SearchResultRow: View {
    let result: PageMatch

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("PDF page \(result.pageNumber)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tint)
            Text(result.excerpt)
                .font(.body)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}
