import SwiftUI

/// Shared look for DocMate: grouped background with rounded white cards.
extension View {
    /// A rounded card on the grouped background.
    func card(padding: CGFloat = 16, cornerRadius: CGFloat = 20) -> some View {
        self
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// A coloured tile with a document icon. Each PDF keeps the same colour,
/// picked from its name, so cards are easy to tell apart.
struct DocumentIconTile: View {
    let name: String
    var size: CGFloat = 44

    private static let palette: [Color] = [.blue, .indigo, .purple, .pink, .orange, .teal, .green, .cyan]

    private var color: Color {
        let sum = name.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return Self.palette[sum % Self.palette.count]
    }

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(color.gradient)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "doc.text.fill")
                    .font(.system(size: size * 0.45, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}

extension DocumentSummary {
    /// The file name without ".pdf", for titles.
    var title: String {
        filename.lowercased().hasSuffix(".pdf") ? String(filename.dropLast(4)) : filename
    }

    var pagesLabel: String {
        "\(pageCount) page\(pageCount == 1 ? "" : "s")"
    }
}
