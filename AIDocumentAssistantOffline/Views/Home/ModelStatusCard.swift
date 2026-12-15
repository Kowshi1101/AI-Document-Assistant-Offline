import SwiftUI

/// A small chip at the top of the home screen: green when Apple's on-device
/// model answers, orange when answers quote the PDF directly. Tapping opens
/// the offline readiness check.
struct ModelStatusChip: View {
    let status: OnDeviceModelStatus
    let isNetworkConnected: Bool
    let action: () -> Void

    private var color: Color { status.isAvailable ? .green : .orange }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                    .shadow(color: color.opacity(0.6), radius: 3)
                Text(status.isAvailable ? "AI ready" : "Basic mode")
                    .font(.footnote.weight(.semibold))
                if !isNetworkConnected {
                    Image(systemName: "airplane")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
        }
        .accessibilityLabel(status.isAvailable
                            ? "On-device AI ready. Works without internet."
                            : "Basic mode: answers quote the PDF directly.")
        .accessibilityHint("Opens the offline readiness check.")
    }
}
