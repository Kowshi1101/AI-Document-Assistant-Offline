import SwiftUI

/// Square card for one imported PDF.
struct DocumentCard: View {
    let document: DocumentSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "doc.text.fill")
                .font(.title2)
                .foregroundStyle(.tint)
            Text(document.filename)
                .font(.subheadline.weight(.semibold))
                .lineLimit(3)
                .multilineTextAlignment(.leading)
            Text("\(document.pageCount) page\(document.pageCount == 1 ? "" : "s")")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !document.isComplete {
                Text("Import stopped at page \(document.storedPageCount) of \(document.pageCount). Add it again to finish.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            Spacer(minLength: 0)
            Text("Open PDF")
                .font(.caption.weight(.medium))
                .foregroundStyle(.tint)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(14)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .aspectRatio(1, contentMode: .fit)
    }
}
