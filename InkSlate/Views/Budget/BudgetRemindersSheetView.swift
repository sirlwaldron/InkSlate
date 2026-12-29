import SwiftUI
import UserNotifications

enum BudgetReminderPreset: String, CaseIterable, Identifiable {
    case oneDay = "1 Day"
    case twoDays = "2 Days"
    case threeDays = "3 Days"
    case oneWeek = "1 Week"
    case twoWeeks = "2 Weeks"
    case oneMonth = "1 Month"
    case custom = "Custom"

    var id: String { rawValue }

    func targetDate(from base: Date = Date(), calendar: Calendar = .current) -> Date {
        switch self {
        case .oneDay:
            return calendar.date(byAdding: .day, value: 1, to: base) ?? base.addingTimeInterval(86400)
        case .twoDays:
            return calendar.date(byAdding: .day, value: 2, to: base) ?? base.addingTimeInterval(2 * 86400)
        case .threeDays:
            return calendar.date(byAdding: .day, value: 3, to: base) ?? base.addingTimeInterval(3 * 86400)
        case .oneWeek:
            return calendar.date(byAdding: .day, value: 7, to: base) ?? base.addingTimeInterval(7 * 86400)
        case .twoWeeks:
            return calendar.date(byAdding: .day, value: 14, to: base) ?? base.addingTimeInterval(14 * 86400)
        case .oneMonth:
            return calendar.date(byAdding: .month, value: 1, to: base) ?? base.addingTimeInterval(30 * 86400)
        case .custom:
            return calendar.date(byAdding: .day, value: 1, to: base) ?? base.addingTimeInterval(86400)
        }
    }
}

struct BudgetRemindersSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var reminderTitle: String = "Review Budget"
    @State private var selectedPreset: BudgetReminderPreset = .oneDay
    @State private var customDate: Date = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86400)
    @State private var repeatInterval: BudgetReminderRepeat = .none
    @State private var reminders: [BudgetReminderItem] = []
    @State private var authStatus: UNAuthorizationStatus = .notDetermined
    @State private var isScheduling = false
    @State private var alertMessage: String?
    @State private var showSavedToast = false

    let onRemindersChanged: () -> Void

    private var effectiveFireDate: Date {
        if selectedPreset == .custom {
            return customDate
        }
        return selectedPreset.targetDate()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.lg) {
                    if authStatus == .denied {
                        permissionDeniedBanner
                    }

                    reminderComposerCard

                    scheduledRemindersSection
                }
                .padding(DesignSystem.Spacing.lg)
            }
            .inkSlateEditorSheetChrome()
            .navigationTitle("Budget Reminders")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(DesignSystem.Colors.accent)
                }
            }
            .keyboardDismissToolbar()
            .task {
                reminders = InkSlateNotificationService.shared.loadBudgetReminders()
                authStatus = await InkSlateNotificationService.shared.authorizationStatus()
            }
            .alert("Budget Reminder", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                if authStatus == .denied {
                    Button("Open Settings") {
                        openSystemNotificationSettings()
                        alertMessage = nil
                    }
                }
                Button("OK", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    // MARK: - Permission Banner

    private var permissionDeniedBanner: some View {
        HStack(spacing: DesignSystem.Spacing.md) {
            Image(systemName: "bell.slash.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(DesignSystem.Colors.warning)

            VStack(alignment: .leading, spacing: 2) {
                Text("Notifications are turned off")
                    .font(DesignSystem.Typography.callout)
                    .fontWeight(.semibold)
                    .foregroundStyle(DesignSystem.Colors.textPrimary)
                Text("Enable notifications in Settings to receive budget reminders.")
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
            }

            Spacer()

            Button("Settings") {
                openSystemNotificationSettings()
            }
            .font(DesignSystem.Typography.caption)
            .fontWeight(.semibold)
            .foregroundStyle(DesignSystem.Colors.accent)
        }
        .padding(DesignSystem.Spacing.md)
        .background(DesignSystem.Colors.warning.opacity(0.12))
        .cornerRadius(DesignSystem.CornerRadius.md)
    }

    // MARK: - Composer Card

    private var reminderComposerCard: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            Text("Remind Me")
                .font(DesignSystem.Typography.headline)
                .foregroundStyle(DesignSystem.Colors.textPrimary)

            VStack(alignment: .leading, spacing: 6) {
                Text("Reminder Title")
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)

                TextField("Review Budget", text: $reminderTitle)
                    .font(DesignSystem.Typography.body)
                    .padding(DesignSystem.Spacing.md)
                    .background(DesignSystem.Colors.backgroundSecondary)
                    .cornerRadius(DesignSystem.CornerRadius.sm)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("When")
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)

                let columns = [
                    GridItem(.adaptive(minimum: 88), spacing: DesignSystem.Spacing.xs)
                ]
                LazyVGrid(columns: columns, spacing: DesignSystem.Spacing.xs) {
                    ForEach(BudgetReminderPreset.allCases) { preset in
                        let isSelected = selectedPreset == preset
                        Button {
                            lightHaptic()
                            selectedPreset = preset
                            if preset != .custom {
                                customDate = preset.targetDate()
                            }
                        } label: {
                            Text(preset.rawValue)
                                .font(DesignSystem.Typography.caption)
                                .fontWeight(.semibold)
                                .foregroundStyle(isSelected ? DesignSystem.Colors.textInverse : DesignSystem.Colors.textPrimary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(isSelected ? DesignSystem.Colors.accent : DesignSystem.Colors.backgroundSecondary)
                                .cornerRadius(DesignSystem.CornerRadius.sm)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if selectedPreset == .custom {
                DatePicker(
                    "Date & Time",
                    selection: $customDate,
                    in: Date().addingTimeInterval(60)...,
                    displayedComponents: [.date, .hourAndMinute]
                )
                .font(DesignSystem.Typography.callout)
                .padding(.top, 4)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DesignSystem.Colors.accent)
                    Text("Fires \(effectiveFireDate.formatted(date: .abbreviated, time: .shortened))")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Repeat")
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)

                Picker("Repeat", selection: $repeatInterval) {
                    ForEach(BudgetReminderRepeat.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .pickerStyle(.segmented)
            }

            Button {
                Task { await addReminder() }
            } label: {
                HStack(spacing: 8) {
                    if isScheduling {
                        ProgressView()
                            .tint(DesignSystem.Colors.textInverse)
                    } else {
                        Image(systemName: showSavedToast ? "checkmark.circle.fill" : "bell.badge.fill")
                    }
                    Text(showSavedToast ? "Reminder Scheduled" : "Add Reminder")
                        .font(DesignSystem.Typography.headline)
                }
                .foregroundStyle(DesignSystem.Colors.textInverse)
                .frame(maxWidth: .infinity)
                .padding(DesignSystem.Spacing.md)
                .background(showSavedToast ? DesignSystem.Colors.success : DesignSystem.Colors.accent)
                .cornerRadius(DesignSystem.CornerRadius.md)
            }
            .disabled(isScheduling)
            .buttonStyle(.plain)
        }
        .padding(DesignSystem.Spacing.lg)
        .background(DesignSystem.Colors.surface)
        .cornerRadius(DesignSystem.CornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
        )
    }

    // MARK: - Scheduled List

    private var scheduledRemindersSection: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            HStack {
                Text("Scheduled Reminders")
                    .font(DesignSystem.Typography.headline)
                    .foregroundStyle(DesignSystem.Colors.textPrimary)

                Spacer()

                if !reminders.isEmpty {
                    Text("\(reminders.count)")
                        .font(DesignSystem.Typography.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(DesignSystem.Colors.surface)
                        .clipShape(Capsule())
                }
            }

            if reminders.isEmpty {
                Text("No budget reminders scheduled yet. Pick a timeframe above to get notified.")
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                    .padding(DesignSystem.Spacing.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(DesignSystem.CornerRadius.md)
            } else {
                VStack(spacing: DesignSystem.Spacing.xs) {
                    ForEach(reminders) { item in
                        HStack(spacing: DesignSystem.Spacing.md) {
                            Image(systemName: "bell.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(DesignSystem.Colors.accent)
                                .frame(width: 34, height: 34)
                                .background(DesignSystem.Colors.accent.opacity(0.14))
                                .clipShape(Circle())

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(DesignSystem.Typography.callout)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(DesignSystem.Colors.textPrimary)
                                    .lineLimit(1)

                                HStack(spacing: 6) {
                                    Text(item.fireDate.formatted(date: .abbreviated, time: .shortened))
                                        .font(DesignSystem.Typography.caption)
                                        .foregroundStyle(DesignSystem.Colors.textSecondary)

                                    if item.repeatInterval != .none {
                                        Text(item.repeatInterval.displayName)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(DesignSystem.Colors.accent)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(DesignSystem.Colors.accent.opacity(0.12))
                                            .clipShape(Capsule())
                                    }
                                }
                            }

                            Spacer()

                            Button {
                                lightHaptic()
                                InkSlateNotificationService.shared.cancelBudgetReminder(id: item.id)
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    reminders = InkSlateNotificationService.shared.loadBudgetReminders()
                                }
                                onRemindersChanged()
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(DesignSystem.Colors.error)
                                    .frame(minWidth: 40, minHeight: 40)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Delete reminder \(item.title)")
                        }
                        .padding(DesignSystem.Spacing.md)
                        .background(DesignSystem.Colors.surface)
                        .cornerRadius(DesignSystem.CornerRadius.md)
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                                .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
                        )
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func addReminder() async {
        isScheduling = true
        defer { isScheduling = false }

        let result = await InkSlateNotificationService.shared.scheduleBudgetReminder(
            title: reminderTitle,
            fireDate: effectiveFireDate,
            repeatInterval: repeatInterval
        )
        authStatus = await InkSlateNotificationService.shared.authorizationStatus()

        switch result {
        case .success:
            lightHaptic()
            withAnimation(.easeInOut(duration: 0.2)) {
                reminders = InkSlateNotificationService.shared.loadBudgetReminders()
                showSavedToast = true
            }
            onRemindersChanged()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showSavedToast = false
                }
            }
        case .failure(.permissionDenied):
            alertMessage = "Notifications are disabled for InkSlate. Enable them in Settings to receive budget reminders."
        case .failure(.dateInPast):
            alertMessage = "Please pick a date and time in the future."
        case .failure(.schedulingFailed):
            alertMessage = "Could not schedule the reminder. Please try again."
        }
    }

    private func openSystemNotificationSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
        #elseif os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            openURL(url)
        }
        #endif
    }
}
