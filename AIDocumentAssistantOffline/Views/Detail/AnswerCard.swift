import SwiftUI

/// The answer, its validated citations, and which engine produced it.
struct AnswerCard: View {
    let answer: GroundedAnswer
    let engine: AnswerEngineKind
    var export: TableExport? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Answer")
                .font(.headline)
            Text(answer.answer)
                .textSelection(.enabled)
            ForEach(answer.citations) { citation in
                Text("\u{201C}\(citation.quote)\u{201D} — \(citation.filename), PDF page \(citation.pageNumber)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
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
