import SwiftUI

/// The question that was asked, the answer, its validated citations as
/// references, and which engine produced it.
struct AnswerCard: View {
    var question: String? = nil
    let answer: GroundedAnswer
    let engine: AnswerEngineKind
    var export: TableExport? = nil
    var note: String? = nil

    /// Quotes shown before "Show all"; topic summaries can cite many pages.
    private let visibleQuotes = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let question, !question.isEmpty {
                Label("You asked", systemImage: "person.wave.2")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(question)
                    .font(.body.weight(.medium))
                    .textSelection(.enabled)
                Divider()
                    .padding(.vertical, 4)
            }
            Label("Answer", systemImage: "sparkles")
                .font(.headline)
            Text(answer.answer)
                .textSelection(.enabled)
            if let note {
                Label(note, systemImage: "info.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if !answer.citations.isEmpty {
                Divider()
                    .padding(.vertical, 4)
                Label("References", systemImage: "book.pages")
                    .font(.subheadline.weight(.semibold))
            }
            ForEach(answer.citations.prefix(visibleQuotes)) { citation in
                CitationLine(citation: citation)
            }
            if answer.citations.count > visibleQuotes {
                DisclosureGroup("Show all \(answer.citations.count) quotes") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(answer.citations.dropFirst(visibleQuotes)) { citation in
                            CitationLine(citation: citation)
                        }
                    }
                }
                .font(.footnote)
            }
            if let export {
                ShareLink(item: export.text, subject: Text(export.title), preview: SharePreview(export.title)) {
                    Label("Share all \(export.title)", systemImage: "square.and.arrow.up")
                }
                .font(.subheadline.weight(.semibold))
            }
            Label(engine.rawValue, systemImage: "lock.iphone")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct CitationLine: View {
    let citation: Citation

    var body: some View {
        Text("\u{201C}\(citation.quote)\u{201D} — \(citation.filename), PDF page \(citation.pageNumber)")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
    }
}
