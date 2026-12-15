import SwiftUI

/// Shown once when the app opens. It starts exactly like the system launch screen
/// (same colour, same logo, same place), so the hand-off is seamless. Then the sparkle
/// twinkles, the name appears, and the splash fades away to show the home screen.
/// The whole thing takes about 1.5 seconds; the home screen loads underneath meanwhile.
struct SplashView: View {
    var onFinish: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var twinkle = false
    @State private var showName = false
    @State private var leaving = false

    /// Same size as the launch screen image (LaunchLogo is 220 pt).
    private let logoSize: CGFloat = 220

    var body: some View {
        ZStack {
            Color("LaunchBackground")

            DocMateLogo(
                size: logoSize,
                letterColor: Color("BrandLetter"),
                sparkleColor: Color("BrandSparkle"),
                sparkleScale: twinkle ? 1.35 : 1,
                sparkleTurn: .degrees(twinkle ? 90 : 0)
            )
            .overlay(alignment: .bottom) {
                Text("DocMate")
                    .font(.system(.title, design: .rounded, weight: .bold))
                    .foregroundStyle(Color("BrandLetter"))
                    .opacity(showName ? 1 : 0)
                    .offset(y: showName ? 28 : 40)
            }
            .scaleEffect(leaving && !reduceMotion ? 1.12 : 1)
        }
        .opacity(leaving ? 0 : 1)
        .ignoresSafeArea()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("DocMate")
        .task { await play() }
    }

    private func play() async {
        try? await Task.sleep(for: .milliseconds(150))
        if reduceMotion {
            withAnimation(.easeOut(duration: 0.3)) { showName = true }
        } else {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.55)) { twinkle = true }
            withAnimation(.easeOut(duration: 0.45).delay(0.1)) { showName = true }
            try? await Task.sleep(for: .milliseconds(350))
            withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) { twinkle = false }
        }
        try? await Task.sleep(for: .milliseconds(650))
        withAnimation(.easeInOut(duration: 0.35)) { leaving = true }
        try? await Task.sleep(for: .milliseconds(360))
        onFinish()
    }
}

#Preview {
    SplashView {}
}
