import SwiftUI

/// Shows whether answers come from Apple's on-device model or the extractive
/// engine; tapping opens the offline readiness check.
struct ModelStatusCard: View {
    let status: OnDeviceModelStatus
    let isNetworkConnected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: status.isAvailable ? "cpu.fill" : "text.quote")
                    .font(.title3)
                    .foregroundStyle(status.isAvailable ? Color.green : Color.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(status.isAvailable ? "On-device AI ready" : "Offline answers: extractive mode")
                        .font(.subheadline.weight(.semibold))
                    Text(isNetworkConnected
                         ? "Works without internet. Tap for the offline readiness check."
                         : "No network connection: everything still runs on this iPhone.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(12)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }
}
