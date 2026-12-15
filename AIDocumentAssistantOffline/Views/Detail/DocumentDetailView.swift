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
                HStack(spacing: 14) {
                    DocumentIconTile(name: viewModel.document.filename, size: 52)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(viewModel.document.title)
                            .font(.title3.weight(.bold))
                            .lineLimit(2)
                        Text("\(viewModel.document.pagesLabel) · answers come only from this PDF")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 4)

                // Question box, mic and Ask button in one card.
                VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    // Grows to show a long spoken question in full.
                    TextField("Search or ask about this PDF", text: $viewModel.query, axis: .vertical)
                        .lineLimit(1...5)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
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

                Button {
                    typing = false
                    speech.stop()
                    speech.clearMessage()
                    Task { await viewModel.ask() }
                } label: {
                    Label("Ask On-Device AI", systemImage: "sparkles")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!viewModel.canSubmit)
                }
                .card()

                // The answer comes first; the matching pages follow it.
                if viewModel.isAsking {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(viewModel.progress ?? (appState.modelStatus.isAvailable
                             ? "Thinking on this iPhone…"
                             : "Finding the answer in this PDF…"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .card()
                }

                if let response = viewModel.response {
                    AnswerCard(question: response.historyItem.question, answer: response.answer, engine: response.engine, export: response.export, note: response.note)
                }

                if let errorMessage = viewModel.errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .card()
                }

                if viewModel.isSearching {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Searching this PDF on your iPhone…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .card()
                }

                if !viewModel.results.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Pages that match", systemImage: "text.magnifyingglass")
                            .font(.headline)
                            .padding(.horizontal, 4)
                        ForEach(viewModel.results) { result in
                            SearchResultRow(result: result)
                        }
                    }
                } else if viewModel.hasSearched && !viewModel.isSearching {
                    Label("No pages in this PDF match that search.", systemImage: "magnifyingglass")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
            }
            .padding()
            .animation(.spring(duration: 0.4, bounce: 0.2), value: speech.isListening)
        }
        .background(Color(.systemGroupedBackground))
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Ask")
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
            Text("Page \(result.pageNumber)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.tint)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
            Text(result.excerpt)
                .font(.body)
                .textSelection(.enabled)
        }
        .card(padding: 14, cornerRadius: 18)
    }
}
