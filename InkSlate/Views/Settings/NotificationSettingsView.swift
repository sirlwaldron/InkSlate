import SwiftUI
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

struct NotificationSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var subscription: SubscriptionService

    @AppStorage(InkSlateNotificationPreferenceKeys.journalEnabled) private var journalEnabled = false
    @AppStorage(InkSlateNotificationPreferenceKeys.journalHour) private var journalHour = 20
    @AppStorage(InkSlateNotificationPreferenceKeys.journalMinute) private var journalMinute = 0

    @AppStorage(InkSlateNotificationPreferenceKeys.nudgeEnabled) private var nudgeEnabled = false

    @AppStorage(InkSlateNotificationPreferenceKeys.cookTimerEnabled) private var cookTimerNotify = true

    @State private var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @State private var showingDeniedAlert = false
    @State private var paywallHighlightFeature: MenuViewType?
    @State private var rescheduleTask: Task<Void, Never>?

    private var journalTimeMinutes: Int {
        journalHour * 60 + journalMinute
    }

    var body: some View {
        notificationList
            .navigationTitle("Notifications")
            .inlineNavigationTitle()
            #if os(iOS)
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(DesignSystem.Colors.background.ignoresSafeArea())
            #else
            .inkSlateMacListLayout()
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                await refreshAuthorizationStatus()
                await InkSlateNotificationService.shared.refreshRepeatingNotificationsFromDefaultsIfAuthorized()
            }
            .onDisappear {
                rescheduleTask?.cancel()
                rescheduleTask = nil
            }
            .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.willEnterForeground)) { _ in
                Task {
                    await refreshAuthorizationStatus()
                    await InkSlateNotificationService.shared.refreshRepeatingNotificationsFromDefaultsIfAuthorized()
                }
            }
            .onChange(of: journalTimeMinutes) { _, _ in
                scheduleCoalescedRepeatingRefresh()
            }
            .alert("Notifications Disabled", isPresented: $showingDeniedAlert) {
                Button("Open Settings") {
                    openSystemNotificationSettings()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Notifications for InkSlate are turned off in system settings. Enable them to receive reminders and cook timer alerts.")
            }
            .fullScreenCoverIfAvailable(item: $paywallHighlightFeature) { feature in
                PaywallView(highlightFeature: feature)
                    .environmentObject(subscription)
                    .environmentObject(ThemeService.shared)
            }
    }

    private var notificationList: some View {
        List {
            permissionSection
            cookTimersSection
            journalSection
            nudgeSection
        }
    }

    private var permissionSection: some View {
        Section {
            HStack {
                Text("Permission")
                Spacer()
                Text(statusLabel)
                    .foregroundStyle(authorizationStatus == .denied ? DesignSystem.Colors.error : DesignSystem.Colors.textSecondary)
                    .font(DesignSystem.Typography.subheadline)
            }
            if authorizationStatus == .notDetermined {
                Button("Enable Notifications") {
                    Task {
                        _ = await InkSlateNotificationService.shared.requestAuthorization()
                        await refreshAuthorizationStatus()
                        await InkSlateNotificationService.shared.refreshRepeatingNotificationsFromDefaultsIfAuthorized()
                    }
                }
            } else if authorizationStatus == .denied {
                Button("Open Notification Settings") {
                    openSystemNotificationSettings()
                }
            }
        } footer: {
            Text("Journal uses a daily time you pick. Capture nudge schedules a rolling 7-day window between 9:00 AM and 8:30 PM. Cook timers alert as time-sensitive notifications when a timer finishes.")
        }
    }

    private func openSystemNotificationSettings() {
        #if canImport(UIKit)
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
            openURL(url)
        }
        #elseif canImport(AppKit)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    private var cookTimersSection: some View {
        Section {
            if subscription.isPro {
                Toggle("Notify when a timer finishes", isOn: cookTimerToggleBinding)
                    .tint(DesignSystem.Colors.accent)
            } else {
                proLockedNotificationRow(
                    title: "Notify when a timer finishes",
                    subtitle: "Available with InkSlate Pro Recipes",
                    feature: .recipes
                )
            }
        } header: {
            HStack(spacing: 6) {
                Text("Cook timers")
                if !subscription.isPro {
                    ProFeatureBadge(compact: true)
                }
            }
        }
    }

    private var journalSection: some View {
        Section {
            if subscription.isPro {
                Toggle("Daily journal reminder", isOn: journalToggleBinding)
                    .tint(DesignSystem.Colors.accent)
                if journalEnabled && authorizationStatus != .denied {
                    DatePicker(
                        "Reminder time",
                        selection: journalTimeBinding,
                        displayedComponents: .hourAndMinute
                    )
                }
            } else {
                proLockedNotificationRow(
                    title: "Daily journal reminder",
                    subtitle: "Available with InkSlate Pro Journal",
                    feature: .journal
                )
            }
        } header: {
            HStack(spacing: 6) {
                Text("Journal")
                if !subscription.isPro {
                    ProFeatureBadge(compact: true)
                }
            }
        }
    }

    private var nudgeSection: some View {
        Section {
            Toggle("Capture nudge", isOn: nudgeToggleBinding)
                .tint(DesignSystem.Colors.accent)
        } header: {
            Text("Notes")
        } footer: {
            Text("A gentle once-per-day reminder between 9:00 AM and 8:30 PM to capture a thought in Notes.")
        }
    }

    private func proLockedNotificationRow(title: String, subtitle: String, feature: MenuViewType) -> some View {
        Button {
            paywallHighlightFeature = feature
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(DesignSystem.Colors.textPrimary)
                        .font(DesignSystem.Typography.body)
                    Text(subtitle)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .font(DesignSystem.Typography.footnote)
                }
                Spacer()
                Image(systemName: "lock.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(DesignSystem.Colors.accent)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Effective Toggle Bindings (never show ON when system permission is denied)

    private var cookTimerToggleBinding: Binding<Bool> {
        Binding(
            get: { authorizationStatus != .denied && cookTimerNotify },
            set: { newValue in
                if newValue && authorizationStatus == .denied {
                    showingDeniedAlert = true
                    return
                }
                cookTimerNotify = newValue
                Task { await handleCookTimerToggle(newValue) }
            }
        )
    }

    private var journalToggleBinding: Binding<Bool> {
        Binding(
            get: { authorizationStatus != .denied && journalEnabled },
            set: { newValue in
                if newValue && authorizationStatus == .denied {
                    showingDeniedAlert = true
                    return
                }
                journalEnabled = newValue
                Task { await handleJournalToggle(newValue) }
            }
        )
    }

    private var nudgeToggleBinding: Binding<Bool> {
        Binding(
            get: { authorizationStatus != .denied && nudgeEnabled },
            set: { newValue in
                if newValue && authorizationStatus == .denied {
                    showingDeniedAlert = true
                    return
                }
                nudgeEnabled = newValue
                Task { await handleNudgeToggle(newValue) }
            }
        )
    }

    private var journalTimeBinding: Binding<Date> {
        Binding(
            get: {
                var components = DateComponents()
                components.hour = journalHour
                components.minute = journalMinute
                return Calendar.current.date(from: components) ?? Date()
            },
            set: { newDate in
                let components = Calendar.current.dateComponents([.hour, .minute], from: newDate)
                journalHour = components.hour ?? 20
                journalMinute = components.minute ?? 0
            }
        )
    }

    private var statusLabel: String {
        switch authorizationStatus {
        case .authorized, .provisional, .ephemeral: return "Allowed"
        case .denied: return "Denied"
        case .notDetermined: return "Not set"
        @unknown default: return "Unknown"
        }
    }

    private func refreshAuthorizationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        await MainActor.run {
            authorizationStatus = settings.authorizationStatus
        }
    }

    private func handleJournalToggle(_ enabled: Bool) async {
        if enabled {
            let granted = await InkSlateNotificationService.shared.requestAuthorization()
            await refreshAuthorizationStatus()
            guard granted else {
                await MainActor.run {
                    journalEnabled = false
                    if authorizationStatus == .denied {
                        showingDeniedAlert = true
                    }
                }
                return
            }
        }
        await rescheduleRepeatingIfAllowed()
    }

    private func handleNudgeToggle(_ enabled: Bool) async {
        if enabled {
            let granted = await InkSlateNotificationService.shared.requestAuthorization()
            await refreshAuthorizationStatus()
            guard granted else {
                await MainActor.run {
                    nudgeEnabled = false
                    if authorizationStatus == .denied {
                        showingDeniedAlert = true
                    }
                }
                return
            }
        }
        await InkSlateNotificationService.shared.refreshRepeatingNotificationsFromDefaultsIfAuthorized()
    }

    private func handleCookTimerToggle(_ enabled: Bool) async {
        if enabled {
            let granted = await InkSlateNotificationService.shared.requestAuthorization()
            await refreshAuthorizationStatus()
            if !granted {
                await MainActor.run {
                    cookTimerNotify = false
                    if authorizationStatus == .denied {
                        showingDeniedAlert = true
                    }
                }
            }
        } else {
            await InkSlateNotificationService.shared.cancelAllCookTimerNotifications()
        }
    }

    private func scheduleCoalescedRepeatingRefresh() {
        rescheduleTask?.cancel()
        rescheduleTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await rescheduleRepeatingIfAllowed()
        }
    }

    private func rescheduleRepeatingIfAllowed() async {
        await InkSlateNotificationService.shared.refreshRepeatingNotificationsFromDefaultsIfAuthorized()
    }
}
