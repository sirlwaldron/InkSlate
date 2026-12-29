import SwiftUI
import CoreData
import StoreKit
import Security
import os

private let settingsLog = Logger(subsystem: "com.lucas.InkSlateNew", category: "Settings")

private enum InkSlateSupport {
    static let githubIssuesURL = URL(string: "https://github.com/sirlwaldron/InkSlate/issues")!
}

// MARK: - Settings Feature Views
struct SettingsView: View {
    @State private var showingMenuReorder = false
    @State private var showingProfileCustomization = false
    @State private var showingThemeSettings = false
    @State private var showingNotificationSettings = false
    @State private var showingCloudKitTroubleshooting = false
    @State private var showingPaywall = false
    @State private var showingManageSubscriptions = false
    @State private var showingFactoryResetWarning = false
    @State private var showingFactoryResetConfirmation = false
    @State private var restoreFeedbackMessage: String?

    @EnvironmentObject private var subscription: SubscriptionService
    @EnvironmentObject var shared: SharedStateManager
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            SettingsHeaderCard()
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

            Section {
                if subscription.hasBillingRetryIssue {
                    SettingsRowButton(
                        title: "Billing Issue",
                        subtitle: "Update your payment method to keep InkSlate Pro active",
                        systemImage: "exclamationmark.triangle.fill",
                        tint: DesignSystem.Colors.warning
                    ) {
                        openManageSubscriptions()
                    }
                }

                if subscription.isPro {
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(DesignSystem.Colors.success)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("InkSlate Pro")
                                .font(DesignSystem.Typography.headline)
                            Text(proStatusSubtitle)
                                .font(DesignSystem.Typography.footnote)
                                .foregroundStyle(DesignSystem.Colors.textSecondary)
                        }
                    }
                    .padding(.vertical, 4)

                    if !subscription.isLifetime {
                        SettingsRowButton(
                            title: "Manage Subscription",
                            subtitle: "Billing, renewal, or cancellation",
                            systemImage: "creditcard",
                            tint: DesignSystem.Colors.accent
                        ) {
                            openManageSubscriptions()
                        }

                        SettingsRowButton(
                            title: "Upgrade / Change Plan",
                            subtitle: "Switch plan or unlock Lifetime Pro",
                            systemImage: "arrow.up.circle",
                            tint: DesignSystem.Colors.accent
                        ) {
                            showingPaywall = true
                        }
                    }
                } else {
                    SettingsRowButton(
                        title: "Upgrade to InkSlate Pro",
                        subtitle: "Mind Maps, Journal, Recipes, and more",
                        systemImage: "sparkles",
                        tint: DesignSystem.Colors.accent
                    ) {
                        showingPaywall = true
                    }
                }

                Button {
                    Task { await restorePurchasesFromSettings() }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIcon(
                            systemImage: "arrow.clockwise",
                            tint: DesignSystem.Colors.accent,
                            isDestructive: false
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Restore Purchases")
                                .foregroundStyle(DesignSystem.Colors.textPrimary)
                                .font(DesignSystem.Typography.body.weight(.medium))
                            if let feedback = restoreFeedbackMessage {
                                Text(feedback)
                                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                                    .font(DesignSystem.Typography.footnote)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 8)
                        if subscription.isPurchasing {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .disabled(subscription.isPurchasing)
            } header: {
                Text("InkSlate Pro")
            } footer: {
                if !subscription.isPro {
                    Text("Notes, Budget, and Calendar are free forever.")
                }
            }

            Section("Appearance") {
                SettingsRowButton(
                    title: "Profile",
                    systemImage: "person.crop.circle",
                    tint: DesignSystem.Colors.accent
                ) {
                    showingProfileCustomization = true
                }

                SettingsRowButton(
                    title: "Theme & Display",
                    systemImage: "paintbrush",
                    tint: DesignSystem.Colors.accent
                ) {
                    showingThemeSettings = true
                }
            }

            Section("Notifications") {
                SettingsRowButton(
                    title: "Reminders",
                    subtitle: "Journal, capture nudge, cook timers",
                    systemImage: "bell.badge",
                    tint: DesignSystem.Colors.accent
                ) {
                    showingNotificationSettings = true
                }
            }

            Section("Navigation") {
                #if os(iOS)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Menu Style")
                        .font(DesignSystem.Typography.subheadline)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)

                    Picker("Menu Style", selection: $shared.navigationMenuStyle) {
                        ForEach(NavigationMenuStyle.allCases) { style in
                            Label(style.title, systemImage: style.icon)
                                .tag(style)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(shared.navigationMenuStyle.subtitle)
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.textTertiary)
                }
                .padding(.vertical, 4)
                #else
                VStack(alignment: .leading, spacing: 4) {
                    Text("macOS Sidebar")
                        .font(DesignSystem.Typography.subheadline)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                    Text("InkSlate uses the native macOS sidebar for quick navigation. Customize the order and visibility of modules below.")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.textTertiary)
                }
                .padding(.vertical, 4)
                #endif

                SettingsRowButton(
                    title: "Menu Order",
                    subtitle: "Reorder or hide tabs · Pro modules marked",
                    systemImage: "list.bullet.rectangle",
                    tint: DesignSystem.Colors.accent
                ) {
                    showingMenuReorder = true
                }
            }

            Section("Sync") {
                CloudKitSyncStatusView(persistence: PersistenceController.shared)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))

                SettingsRowButton(
                    title: "iCloud Sync",
                    subtitle: "Status, errors, and troubleshooting",
                    systemImage: "icloud",
                    tint: DesignSystem.Colors.accent
                ) {
                    showingCloudKitTroubleshooting = true
                }
            }

            Section("Support") {
                SettingsRowButton(
                    title: "Report a bug",
                    subtitle: "GitHub Issues",
                    systemImage: "ladybug",
                    tint: DesignSystem.Colors.accent
                ) {
                    openURL(InkSlateSupport.githubIssuesURL)
                }
            }

            Section {
                SettingsRowButton(
                    title: "Factory Reset",
                    subtitle: shared.isResettingData
                        ? "Erasing data and CloudKit photos…"
                        : "Delete all data on this device (iCloud deletions may take time)",
                    systemImage: "trash",
                    tint: DesignSystem.Colors.error,
                    isDestructive: true
                ) {
                    showingFactoryResetWarning = true
                }
                .disabled(shared.isResettingData)
            } header: {
                Text("Danger Zone")
            } footer: {
                VStack(spacing: 10) {
                    Text("In loving memory of my Father")
                        .font(.footnote)
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                    Text("🕊️")
                        .font(.footnote)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
            }
        }
        .navigationTitle("Settings")
        .inlineNavigationTitle()
        #if os(iOS)
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(DesignSystem.Colors.background.ignoresSafeArea())
        .manageSubscriptionsSheet(isPresented: $showingManageSubscriptions)
        #else
        .inkSlateMacListLayout()
        #endif
        .inkSlateSheet(isPresented: $showingMenuReorder) {
            MenuReorderView()
                .environmentObject(subscription)
        }
        .inkSlateSheet(isPresented: $showingProfileCustomization) {
            ProfileCustomizationView(profileService: ProfileService.shared)
        }
        .inkSlateSheet(isPresented: $showingThemeSettings) {
            ThemeSettingsView()
                .environmentObject(ThemeService.shared)
                #if os(iOS)
                .presentationBackgroundInteraction(.enabled)
                #endif
        }
        .inkSlateSheet(isPresented: $showingNotificationSettings) {
            NavigationStack {
                NotificationSettingsView()
                    .environmentObject(subscription)
            }
            .inkSlateFormContainer()
        }
        .inkSlateSheet(isPresented: $showingCloudKitTroubleshooting) {
            CloudKitTroubleshootingView()
        }
        .fullScreenCoverIfAvailable(isPresented: $showingPaywall) {
            PaywallView()
                .environmentObject(subscription)
                .environmentObject(ThemeService.shared)
        }
        .alert("⚠️ Factory Reset Warning", isPresented: $showingFactoryResetWarning) {
            Button("Continue", role: .destructive) {
                showingFactoryResetConfirmation = true
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This will permanently delete ALL your data including notes, journals, todos, recipes, and all other content. This action cannot be undone. Are you absolutely sure you want to continue?")
        }
        .alert("🔥 Final Confirmation", isPresented: $showingFactoryResetConfirmation) {
            Button("DELETE EVERYTHING", role: .destructive) {
                performFactoryReset()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This is your last chance to cancel. Clicking 'DELETE EVERYTHING' removes all InkSlate data from this device immediately. If iCloud is enabled, CloudKit will propagate those deletes to your account over time (not always instant while offline).")
        }
    }

    private var proStatusSubtitle: String {
        guard let id = subscription.activeProductID else {
            return "Active subscription"
        }
        switch id {
        case InkSlateProducts.lifetime: return "Lifetime access"
        case InkSlateProducts.yearly: return "Yearly plan"
        case InkSlateProducts.monthly: return "Monthly plan"
        default: return "Active subscription"
        }
    }

    private func openManageSubscriptions() {
        #if os(iOS)
        showingManageSubscriptions = true
        #else
        openURL(InkSlateLegal.manageSubscriptions)
        #endif
    }

    private func restorePurchasesFromSettings() async {
        restoreFeedbackMessage = nil
        await subscription.restorePurchases()
        if let error = subscription.purchaseErrorMessage {
            restoreFeedbackMessage = error
        } else if subscription.isPro {
            restoreFeedbackMessage = "InkSlate Pro restored."
        }
    }

    private func performFactoryReset() {
        settingsLog.info("User initiated Factory Reset from Settings")
        shared.startFactoryReset(viewContext: viewContext)
    }
}

// MARK: - Settings UI Components

private struct SettingsRowButton: View {
    let title: String
    var subtitle: String? = nil
    let systemImage: String
    let tint: Color
    var isDestructive: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                SettingsIcon(systemImage: systemImage, tint: tint, isDestructive: isDestructive)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(isDestructive ? tint : DesignSystem.Colors.textPrimary)
                        .font(DesignSystem.Typography.body.weight(.medium))

                    if let subtitle {
                        Text(subtitle)
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                            .font(DesignSystem.Typography.subheadline)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(DesignSystem.Typography.callout.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.textTertiary)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Opens \(title)"))
    }
}

private struct SettingsIcon: View {
    let systemImage: String
    let tint: Color
    let isDestructive: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tint.opacity(isDestructive ? 0.12 : 0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(DesignSystem.Colors.border, lineWidth: 0.5)
                )
                .frame(width: 32, height: 32)

            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
        }
        .accessibilityHidden(true)
    }
}

private struct SettingsHeaderCard: View {
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(DesignSystem.Colors.backgroundSecondary)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(DesignSystem.Colors.border, lineWidth: 0.5)
                    )
                    .frame(width: 52, height: 52)

                Image(systemName: "pencil.and.scribble")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(DesignSystem.Colors.accent)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("InkSlate")
                    .font(DesignSystem.Typography.title3.weight(.medium))
                    .foregroundStyle(DesignSystem.Colors.textPrimary)

                Text("Personalize your workspace")
                    .font(DesignSystem.Typography.callout)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
            }

            Spacer()
        }
        .padding(14)
        .minimalistCard(.filled)
    }
}

// MARK: - App-owned UserDefaults keys
enum InkSlateUserDefaultsKeys {
    static let all: [String] = [
        "MenuOrder",
        "HiddenMenuItems",

        "lastSelectedFolderID",

        "selectedCalendarIdentifiers",
        "hasCustomizedCalendarSelection",

        "profileUserName",
        "profileUserIcon",
        "profileUserImage",
        "profileUserImageModified",
        "places.geocode.failCounts",
        "hasSeenLocationOnboarding",
        "InkSlate_SavedLocations",
        "InkSlate_ActiveLocation",
        "InkSlate_SavedLocations_Modified",
        "NavigationMenuStyle",
        "recipeTimer.activeSnapshots",
        "homeBackgroundScale",
        "homeBackgroundOffsetX",
        "homeBackgroundRelativeOffsetX",
        "homeBackgroundRelativeOffsetY",
        "homeBackgroundOffsetY",

        "lastQuoteDate",
        "currentQuoteId",
        "currentQuoteKey",

        "theme.appearanceMode",
        "theme.isDarkMode",
        "theme.accentTheme",
        "theme.dynamicFonts",
        "theme.fontSize",

        "hasCompletedOnboarding",

        "budget.didEnsureDefaultSubcategories",
        "budget.seededDefaultSubcategoryCategoryIDs",

        "InkSlate.PendingNotePhotoUploads",
        "InkSlate.PendingNoteAssetCleanups",

        "migration.schemaFixups.version",
        "inkslate.notes.encryptionRemoved.v1",
        "inkslate.encryption.failedAttempts",
        "inkslate.encryption.lockoutUntil",

        "lastSyncDate",
        "proLastVerifiedAt",
        "isPro",
        "activeProductID",

        JournalDailyDefaults.bookIDUserDefaultsKey,

        "notifications.journal.enabled",
        "notifications.journal.hour",
        "notifications.journal.minute",
        "notifications.nudge.enabled",
        "notifications.nudge.hour",
        "notifications.nudge.minute",
        "notifications.nudge.lastScheduledFireTime",
        "notifications.cookTimer.enabled"
    ]
}

// MARK: - Menu Reorder View
struct MenuReorderView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var subscription: SubscriptionService
    @State private var menuItems: [MenuViewType] = MenuViewType.allCases
    @State private var hiddenItems: Set<MenuViewType> = []
    @State private var hasUnsavedChanges = false

    private let cloudStore = NSUbiquitousKeyValueStore.default

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(visibleItems, id: \.self) { item in
                        let hideAllowed = canHide(item)
                        HStack(spacing: DesignSystem.Spacing.md) {
                            Image(systemName: item.icon)
                                .foregroundColor(
                                    item.requiresPro && !subscription.isPro
                                        ? DesignSystem.Colors.textTertiary
                                        : DesignSystem.Colors.accent
                                )
                                .frame(width: 24)
                            Text(item.menuTitle)
                            if item.requiresPro {
                                ProFeatureBadge(compact: true)
                            }
                            Spacer()
                            Button(action: {
                                toggleVisibility(for: item)
                            }) {
                                Image(systemName: "eye.slash")
                                    .foregroundColor(hideAllowed ? DesignSystem.Colors.error : DesignSystem.Colors.textTertiary.opacity(0.4))
                                    .frame(width: 28, height: 28)
                            }
                            .buttonStyle(.plain)
                            .disabled(!hideAllowed)
                            .accessibilityLabel(item == .settings ? "Settings cannot be hidden" : "Hide \(item.menuTitle)")
                        }
                        .padding(.vertical, 4)
                    }
                    .onMove(perform: moveVisibleItems)
                    .deleteDisabled(true)
                } header: {
                    Text("Visible Menu Items")
                } footer: {
                    Text("Drag rows to reorder. Modules marked PRO require InkSlate Pro to open.")
                }

                if !hiddenItems.isEmpty {
                    Section {
                        ForEach(Array(hiddenItems).sorted(by: { $0.menuTitle < $1.menuTitle }), id: \.self) { item in
                            HStack(spacing: DesignSystem.Spacing.md) {
                                Image(systemName: item.icon)
                                    .foregroundColor(DesignSystem.Colors.textTertiary)
                                    .frame(width: 24)
                                Text(item.menuTitle)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                                if item.requiresPro {
                                    ProFeatureBadge(compact: true)
                                }
                                Spacer()
                                Button(action: {
                                    toggleVisibility(for: item)
                                }) {
                                    Image(systemName: "eye")
                                        .foregroundColor(DesignSystem.Colors.success)
                                        .frame(width: 28, height: 28)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Show \(item.menuTitle)")
                            }
                            .padding(.vertical, 4)
                        }
                    } header: {
                        Text("Hidden Menu Items")
                    }
                }
            }
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            #endif
            .navigationTitle("Customize Menu")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Save") {
                        saveMenuConfiguration()
                        dismiss()
                    }
                }
            }
            .inkSlateFormContainer()
        }
        .onAppear {
            loadMenuConfiguration()
        }
        .onReceive(
            NotificationCenter.default
                .publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)
                .filter { ($0.object as? NSUbiquitousKeyValueStore) === cloudStore }
                .receive(on: DispatchQueue.main)
        ) { _ in
            guard !hasUnsavedChanges else { return }
            loadMenuConfiguration()
        }
    }

    private var visibleItems: [MenuViewType] {
        menuItems.filter { !hiddenItems.contains($0) }
    }

    private func canHide(_ item: MenuViewType) -> Bool {
        guard item != .settings else { return false }
        let visibleNonSettings = visibleItems.filter { $0 != .settings }
        return visibleNonSettings.count > 1
    }

    private func moveVisibleItems(from source: IndexSet, to destination: Int) {
        var newOrder = visibleItems
        newOrder.move(fromOffsets: source, toOffset: destination)

        var updatedMenuItems: [MenuViewType] = []
        for item in newOrder {
            if menuItems.contains(item) {
                updatedMenuItems.append(item)
            }
        }
        for item in menuItems {
            if hiddenItems.contains(item) && !updatedMenuItems.contains(item) {
                updatedMenuItems.append(item)
            }
        }
        menuItems = updatedMenuItems
        hasUnsavedChanges = true
    }

    private func toggleVisibility(for item: MenuViewType) {
        if hiddenItems.contains(item) {
            hiddenItems.remove(item)
        } else {
            guard canHide(item) else { return }
            hiddenItems.insert(item)
        }
        hiddenItems.remove(.settings)
        hasUnsavedChanges = true
    }

    private func loadMenuConfiguration() {
        let config = MenuViewType.loadMenuConfiguration()
        menuItems = config.orderedItems
        hiddenItems = config.hiddenItems
    }

    private func saveMenuConfiguration() {
        MenuViewType.saveMenuConfiguration(orderedItems: menuItems, hiddenItems: hiddenItems)
        hasUnsavedChanges = false
    }
}
