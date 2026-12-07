import SwiftUI

/// Saved questions and answers: all of them, or one PDF's when `documentTitle` is set.
struct HistorySheet: View {
    let history: [ChatHistoryItem]
    var documentTitle: String? = nil

    var body: some View {
        NavigationStack {
            Group {
                if history.isEmpty {
                    ContentUnavailableView(
                        "No questions yet",
                        systemImage: "bubble.left.and.bubble.right",
                        description: documentTitle.map { Text("History for \($0)") }
                    )
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(history) { item in
                                HistoryRow(item: item)
                            }
                        }
                        .padding()
                    }
                }
            }
            .navigationTitle(documentTitle == nil ? "Question history" : "History for this PDF")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct HistoryRow: View {
    let item: ChatHistoryItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.question)
                .font(.subheadline.weight(.semibold))
            HStack {
                if let filename = item.documentFilename {
                    Text(filename)
                        .foregroundStyle(.tint)
                }
                Spacer(minLength: 0)
                Text(Self.displayDate(item.createdAt))
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
            if item.isOutdated {
                Label("This PDF has changed since; some quotes are no longer in it.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Text(item.answer)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let export = item.export {
                ShareLink(item: export.text, subject: Text(export.title), preview: SharePreview(export.title)) {
                    Label("Share all \(export.title)", systemImage: "square.and.arrow.up")
                }
                .font(.caption.weight(.semibold))
            }
            ForEach(item.citations) { citation in
                Text("PDF page \(citation.pageNumber): \u{201C}\(citation.quote)\u{201D}")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private static func displayDate(_ isoString: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: isoString) else { return isoString }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
