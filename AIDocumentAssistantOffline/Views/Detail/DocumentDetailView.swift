import SwiftUI

/// One PDF's assistant page: search, Ask On-Device AI, answer and history.
struct DocumentDetailView: View {
    @Environment(AppState.self) private var appState
    @State private var viewModel: DocumentDetailViewModel
    @State private var showingHistory = false
    @State private var speech = SpeechInput()
    @FocusState private var typing: Bool
    @Environment(\.openURL) private var openURL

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

                HStack(alignment: .center, spacing: 12) {
                    // Grows to show a long spoken question in full.
                    TextField("Search or ask about this PDF", text: $viewModel.query, axis: .vertical)
                        .lineLimit(1...5)
                        .textFieldStyle(.roundedBorder)
                        .focused($typing)
                        .disabled(viewModel.isBusy)
                        .submitLabel(.search)
                        .onSubmit {
                            speech.stop()
                            speech.clearMessage()
                            Task { await viewModel.search() }
                        }
                        .onChange(of: viewModel.query) { _, text in
                            // If Return types a new line instead (pasted text, older iOS), treat it as Search.
                            guard text.contains("\n") else { return }
                            viewModel.query = text.replacingOccurrences(of: "\n", with: " ")
                                .trimmingCharacters(in: .whitespaces)
                            speech.stop()
                            Task { await viewModel.search() }
                        }
                    MicButton(isListening: speech.isListening, level: speech.level) {
                        // Speaking and typing don't mix: put the keyboard away.
                        typing = false
                        Task {
                            await speech.toggle(currentText: viewModel.query) { viewModel.query = $0 }
                        }
                    }
                    .disabled(viewModel.isBusy)
                    .sensoryFeedback(speech.isListening ? .start : .stop, trigger: speech.isListening)
                }

                if speech.isListening {
                    ListeningPanel(levels: speech.levels)
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else if let message = speech.message {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if speech.needsSettings, let settings = URL(string: UIApplication.openSettingsURLString) {
                            Button("Open Settings") { openURL(settings) }
                                .font(.footnote.weight(.semibold))
                        }
                    }
                }

                Button("Ask On-Device AI", systemImage: "bubble.left.and.text.bubble.right") {
                    typing = false
                    speech.stop()
                    speech.clearMessage()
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
                    AnswerCard(question: response.historyItem.question, answer: response.answer, engine: response.engine, export: response.export, note: response.note)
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
            .animation(.spring(duration: 0.4, bounce: 0.2), value: speech.isListening)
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
        .onDisappear { speech.stop() }
        .onChange(of: typing) { _, isTyping in
            // Tapping the box to type while listening stops the mic.
            if isTyping {
                speech.stop()
                speech.clearMessage()
            }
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
