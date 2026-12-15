import SwiftUI

/// The mic button. While listening it turns into a red stop button with
/// rings that ripple out all the time and swell with the voice.
struct MicButton: View {
    let isListening: Bool
    let level: Float
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            ZStack {
                if isListening {
                    if !reduceMotion {
                        RippleRings()
                    }
                    Circle()
                        .fill(Color.red.opacity(0.22))
                        .scaleEffect(reduceMotion ? 1.2 : 1.05 + CGFloat(level) * 0.45)
                        .animation(.easeOut(duration: 0.12), value: level)
                }
                Circle()
                    .fill(isListening ? AnyShapeStyle(Color.red.gradient) : AnyShapeStyle(Color.accentColor.opacity(0.12)))
                Image(systemName: isListening ? "stop.fill" : "mic.fill")
                    .font(.system(size: isListening ? 14 : 18, weight: .semibold))
                    .foregroundStyle(isListening ? Color.white : Color.accentColor)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: 40, height: 40)
            .animation(.spring(duration: 0.35, bounce: 0.3), value: isListening)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isListening ? "Stop listening" : "Speak your question")
    }
}

/// Two soft rings that keep spreading out from the button, so it is clear
/// the app is listening even before the user starts talking.
private struct RippleRings: View {
    var body: some View {
        TimelineView(.animation) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            ZStack {
                ForEach(0..<2, id: \.self) { ring in
                    let phase = (time / 1.6 + Double(ring) / 2).truncatingRemainder(dividingBy: 1)
                    Circle()
                        .stroke(Color.red.opacity(0.45 * (1 - phase)), lineWidth: 2)
                        .scaleEffect(1 + phase * 0.55)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// Shown under the question box while listening: a live waveform of the
/// voice and a short hint.
struct ListeningPanel: View {
    let levels: [Float]

    var body: some View {
        HStack(spacing: 14) {
            VoiceWaveform(levels: levels)
                .frame(width: 140, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text("Listening…")
                    .font(.subheadline.weight(.semibold))
                Text("Speak, then tap the red stop button.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.red.opacity(0.18)))
        .accessibilityElement(children: .combine)
    }
}

/// Bars that move from right to left as the user speaks. Newer bars are
/// brighter; a quiet moment shows as small dots.
struct VoiceWaveform: View {
    let levels: [Float]

    var body: some View {
        GeometryReader { proxy in
            let count = max(levels.count, 1)
            let spacing: CGFloat = 3
            let width = max(2, (proxy.size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            HStack(alignment: .center, spacing: spacing) {
                ForEach(levels.indices, id: \.self) { index in
                    Capsule()
                        .fill(Color.red.gradient)
                        .frame(width: width, height: max(width, CGFloat(levels[index]) * proxy.size.height))
                        .opacity(0.35 + 0.65 * Double(index + 1) / Double(count))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.easeOut(duration: 0.1), value: levels)
        }
        .accessibilityHidden(true)
    }
}

#Preview("Listening") {
    VStack(spacing: 30) {
        MicButton(isListening: false, level: 0) {}
        MicButton(isListening: true, level: 0.6) {}
        ListeningPanel(levels: (0..<24).map { Float(abs(sin(Double($0) / 2.5))) })
    }
    .padding()
}
