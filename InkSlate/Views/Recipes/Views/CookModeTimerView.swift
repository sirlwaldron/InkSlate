import SwiftUI


struct CookModeTimerView: View {
    @EnvironmentObject private var recipeTimers: RecipeTimerController
    let step: RecipeStep
    let minutes: Int
    var recipeName: String? = nil

    private var formattedDurationLabel: String {
        if minutes >= 60 {
            let hours = minutes / 60
            let mins = minutes % 60
            return mins == 0 ? "\(hours)h" : "\(hours)h \(mins)m"
        }
        return "\(minutes)m"
    }

    var body: some View {
        Group {
            if let timerState = recipeTimers.activeTimers[step.id] {
                HStack(spacing: DesignSystem.Spacing.sm) {
                    Text(recipeTimers.timeString(from: timerState.remainingSeconds))
                        .font(DesignSystem.Typography.body)
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .foregroundColor(timerState.remainingSeconds <= 10 ? DesignSystem.Colors.error : DesignSystem.Colors.textPrimary)
                    Spacer(minLength: 0)
                    Button(action: {
                        recipeTimers.extendTimer(for: step, bySeconds: 60)
                        lightHaptic()
                    }) {
                        Text("+1m")
                            .font(DesignSystem.Typography.caption)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(DesignSystem.Colors.accent.opacity(0.12))
                            .cornerRadius(DesignSystem.CornerRadius.sm)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add 1 minute")

                    Button(action: { recipeTimers.toggleTimer(for: step); lightHaptic() }) {
                        Image(systemName: timerState.isRunning ? "pause.fill" : "play.fill")
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.accent)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(timerState.isRunning ? "Pause timer" : "Resume timer")

                    Button(action: { recipeTimers.resetTimer(for: step); lightHaptic() }) {
                        Image(systemName: "arrow.clockwise")
                            .font(DesignSystem.Typography.callout)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reset timer")
                }
            } else if minutes > 0 {
                HStack(alignment: .firstTextBaseline, spacing: DesignSystem.Spacing.sm) {
                    Button(action: {
                        recipeTimers.startTimer(
                            for: step,
                            minutes: minutes,
                            notificationContextLabel: notificationLabelForTimer()
                        )
                        lightHaptic()
                    }) {
                        HStack(spacing: 4) {
                            Image(systemName: "timer")
                                .font(DesignSystem.Typography.caption)
                            Text(formattedDurationLabel)
                                .font(DesignSystem.Typography.body)
                                .fontWeight(.medium)
                        }
                        .foregroundColor(DesignSystem.Colors.accent)
                    }
                    .buttonStyle(.plain)

                    Text("Tap to start")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                }
            }
        }
    }

    private func notificationLabelForTimer() -> String {
        let trimmed = recipeName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return step.instruction
        }
        return "\(trimmed): \(step.instruction)"
    }
}
