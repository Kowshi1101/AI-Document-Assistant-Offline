import SwiftUI

/// Card for one imported PDF in the home grid.
struct DocumentCard: View {
    let document: DocumentSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                DocumentIconTile(name: document.filename)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            Text(document.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Label(document.pagesLabel, systemImage: "doc.plaintext")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !document.isComplete {
                Label("Stopped at page \(document.storedPageCount). Add it again to finish.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
        .card(padding: 14)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens this PDF")
    }
}

/// The last tile in the grid: tap to add more PDFs.
struct AddPDFTile: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: "plus")
                    .font(.title2.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .background(Color.accentColor.opacity(0.12), in: Circle())
                Text("Add PDF")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.tint)
            .frame(maxWidth: .infinity, minHeight: 150)
            .padding(14)
            .background(Color.accentColor.opacity(0.04), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [7, 6]))
            )
        }
        .buttonStyle(.plain)
    }
}

/// First-run screen. The whole card opens Files to pick PDFs.
struct EmptyLibraryView: View {
    let canImport: Bool
    let action: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Button(action: action) {
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(Color.accentColor.opacity(0.12))
                            .frame(width: 96, height: 96)
                        Image(systemName: "doc.badge.plus")
                            .font(.system(size: 40, weight: .medium))
                            .foregroundStyle(.tint)
                    }
                    Text("No PDFs yet")
                        .font(.title2.bold())
                        .foregroundStyle(.primary)
                    Text("Tap here to pick PDFs from Files. They are read and kept only on this iPhone.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Label("Add PDF", systemImage: "plus")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                        .background(Color.accentColor.gradient, in: Capsule())
                        .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .padding(.horizontal, 20)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [7, 6]))
                )
                .contentShape(RoundedRectangle(cornerRadius: 24))
            }
            .buttonStyle(.plain)
            .disabled(!canImport)
            .accessibilityLabel("No PDFs yet. Add PDF from Files.")

            VStack(alignment: .leading, spacing: 14) {
                Text("How it works")
                    .font(.headline)
                StepRow(number: 1, icon: "doc.badge.plus", text: "Add a PDF from Files")
                StepRow(number: 2, icon: "mic.fill", text: "Type or speak your question")
                StepRow(number: 3, icon: "book.pages", text: "Get the answer with page references")
            }
            .card()
        }
    }
}

private struct StepRow: View {
    let number: Int
    let icon: String
    let text: String

    var body: some View {
        HStack(spacing: 12) {
            Text("\(number)")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Color.accentColor.gradient, in: Circle())
            Text(text)
                .font(.subheadline)
            Spacer(minLength: 0)
            Image(systemName: icon)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
