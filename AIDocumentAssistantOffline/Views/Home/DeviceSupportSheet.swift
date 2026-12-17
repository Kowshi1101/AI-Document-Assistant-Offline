import SwiftUI

/// Explains which iPhones and iPads give written AI answers, what has to be
/// switched on, and what this device is doing right now.
struct DeviceSupportSheet: View {
    let status: OnDeviceModelStatus
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    thisDeviceCard

                    section(title: "Written AI answers", systemImage: "sparkles", tint: .green) {
                        bullet("iPhone 18 Pro, iPhone 18 Pro Max and iPhone Duo")
                        bullet("All iPhone 17 models, including iPhone 17e, and iPhone Air")
                        bullet("All iPhone 16 models, including iPhone 16e")
                        bullet("iPhone 15 Pro and iPhone 15 Pro Max")
                        bullet("Any newer iPhone")
                        bullet("iPad with an M1 chip or newer, and iPad mini (A17 Pro)")
                    }

                    section(title: "What you need to turn on", systemImage: "checklist", tint: .blue) {
                        step(1, "iOS 26.4 or newer")
                        step(2, "Settings › Apple Intelligence & Siri › turn on Apple Intelligence")
                        step(3, "Wait for the Apple Intelligence model to finish downloading (Wi-Fi and power help)")
                    }

                    section(title: "Basic mode on other iPhones", systemImage: "text.quote", tint: .orange) {
                        Text("iPhone 11 and newer, and iPhone SE (2nd generation and newer), on iOS 26.4. DocMate still finds the right lines in your PDF and shows them with page numbers. Only the written AI answer is missing.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Label("Everything runs on this device. Your PDFs and questions never leave it.", systemImage: "lock.fill")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Which devices work")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    // MARK: This device

    private var statusColor: Color {
        switch status {
        case .available: return .green
        case .notReady: return .orange
        case .unsupported: return .secondary
        }
    }

    private var statusHeadline: String {
        switch status {
        case .available: return "AI answers are on"
        case .notReady where status.isTurnedOff: return "Apple Intelligence is switched off"
        case .notReady: return "AI answers are not ready yet"
        case .unsupported: return "This device uses basic mode"
        }
    }

    private var statusMessage: String {
        switch status {
        case .available:
            return "This device writes answers with Apple Intelligence, fully offline."
        case .notReady where status.isTurnedOff:
            return "This device supports AI answers, but Apple Intelligence is off. Until you turn it on, DocMate quotes the PDF directly."
        case .notReady(let reason):
            return reason + " Until then, DocMate quotes the PDF directly."
        case .unsupported:
            return "This device can't run Apple Intelligence. DocMate quotes the matching lines from your PDF with page numbers."
        }
    }

    private var statusIcon: String {
        switch status {
        case .available: return "checkmark.seal.fill"
        case .notReady: return "exclamationmark.triangle.fill"
        case .unsupported: return "info.circle.fill"
        }
    }

    private var thisDeviceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("THIS DEVICE")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Label(statusHeadline, systemImage: statusIcon)
                .font(.headline)
                .foregroundStyle(statusColor)
            Text(statusMessage)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if status.isTurnedOff {
                turnOnSteps
            }
        }
        .card()
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(statusColor.opacity(0.35), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }

    /// Apple has no public link straight to Apple Intelligence settings, so
    /// this opens DocMate's page in Settings and says where to go from there.
    private var turnOnSteps: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            step(1, "Tap Open Settings below")
            step(2, "Go back to the main Settings list and tap Apple Intelligence & Siri")
            step(3, "Turn on Apple Intelligence, then come back to DocMate")
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            } label: {
                Label("Open Settings", systemImage: "gear")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .padding(.top, 4)
        }
        .padding(.top, 4)
    }

    // MARK: Building blocks

    private func section<Content: View>(title: String, systemImage: String, tint: Color,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .foregroundStyle(tint)
            content()
        }
        .card()
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "checkmark")
                .font(.caption.weight(.bold))
                .foregroundStyle(.green)
            Text(text)
                .font(.subheadline)
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(.blue))
            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The info button in the home toolbar. It glows until the person opens it
/// once, and again whenever Apple Intelligence is switched off.
struct DeviceInfoButton: View {
    /// True when the person should look, for example Apple Intelligence is off.
    var needsAttention = false
    let action: () -> Void
    @AppStorage("hasOpenedDeviceInfo") private var hasOpened = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        Button {
            hasOpened = true
            action()
        } label: {
            Image(systemName: needsAttention ? "info.circle.fill" : "info.circle")
                .foregroundStyle(glowing ? tint : Color.primary)
                .shadow(color: glowing ? tint.opacity(pulse ? 0.9 : 0.2) : .clear,
                        radius: pulse ? 6 : 1)
                .scaleEffect(!glowing || reduceMotion ? 1 : (pulse ? 1.12 : 1))
        }
        .accessibilityLabel("Which devices work")
        .accessibilityHint("Shows which iPhones and iPads give written AI answers.")
        .onAppear(perform: startPulse)
        .onChange(of: needsAttention) { _, _ in startPulse() }
    }

    private var glowing: Bool { needsAttention || !hasOpened }
    private var tint: Color { needsAttention ? .orange : .accentColor }

    private func startPulse() {
        guard glowing, !reduceMotion, !pulse else { return }
        withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }
}
