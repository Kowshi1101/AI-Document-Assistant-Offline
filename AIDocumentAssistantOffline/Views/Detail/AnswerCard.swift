import SwiftUI

/// The answer, its validated citations, and which engine produced it.
struct AnswerCard: View {
    let answer: GroundedAnswer
    let engine: AnswerEngineKind
    var export: TableExport? = nil
    var note: String? = nil

    /// Quotes shown before "Show all"; topic summaries can cite many pages.
    private let visibleQuotes = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Answer")
                .font(.headline)
            Text(answer.answer)
                .textSelection(.enabled)
            if let note {
                Label(note, systemImage: "info.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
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
