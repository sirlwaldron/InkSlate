import SwiftUI

// MARK: - Splash Screen View
struct SplashScreenView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scale: CGFloat = 1.0
    @State private var opacity: Double = 1.0
    @State private var dismissTask: Task<Void, Never>?

    let onComplete: () -> Void

    var body: some View {
        ZStack {
            DesignSystem.Colors.background
                .ignoresSafeArea()

            VStack(spacing: DesignSystem.Spacing.lg) {
                Image(systemName: "pencil")
                    .font(.system(size: 40, weight: .medium))
                    .foregroundColor(DesignSystem.Colors.accent)
                    .scaleEffect(scale)
                    .opacity(opacity)

                Text("InkSlate")
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .opacity(opacity)
            }
        }
        .accessibilityHidden(true)
        .onAppear {
            startDismissal()
        }
        .onDisappear {
            dismissTask?.cancel()
            dismissTask = nil
        }
    }

    private func startDismissal() {
        dismissTask?.cancel()
        if reduceMotion {
            onComplete()
            return
        }

        // Fade out immediately once SwiftUI mounts instead of blocking launch with an artificial delay.
        withAnimation(.easeOut(duration: 0.22)) {
            opacity = 0.0
            scale = 1.04
        }

        dismissTask = Task {
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                onComplete()
            }
        }
    }
}

#Preview {
    SplashScreenView {}
}
