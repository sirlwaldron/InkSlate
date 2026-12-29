import SwiftUI
import StoreKit

// MARK: - Full-screen upgrade (shown when tapping a Pro module or upgrading plan)

struct PaywallView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var subscription: SubscriptionService
    @EnvironmentObject private var themeService: ThemeService

    var highlightFeature: MenuViewType?

    @State private var selectedPlan: PaywallPlan = .yearly
    @State private var autoDismissTask: Task<Void, Never>?
    @State private var showingManageSubscriptions = false
    @State private var didCompleteUpgradeInSession = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.xl) {
                    header
                    featureGrid
                    planPicker
                    purchaseSection
                    legalFooter
                }
                .padding(.horizontal, DesignSystem.Spacing.lg)
                .padding(.vertical, DesignSystem.Spacing.lg)
            }
            .background(DesignSystem.Colors.background.ignoresSafeArea())
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(subscription.isPro ? "Done" : "Not Now") {
                        autoDismissTask?.cancel()
                        autoDismissTask = nil
                        dismiss()
                    }
                    .foregroundStyle(subscription.isPro ? DesignSystem.Colors.success : DesignSystem.Colors.textSecondary)
                    .fontWeight(subscription.isPro ? .semibold : .regular)
                }
            }
        }
        .interactiveDismissDisabled(subscription.isPurchasing)
        .onAppear {
            subscription.clearError()
            if subscription.activeProductID == InkSlateProducts.yearly {
                selectedPlan = .lifetime
            } else if subscription.activeProductID == InkSlateProducts.monthly {
                selectedPlan = .yearly
            }
        }
        .onDisappear {
            autoDismissTask?.cancel()
            autoDismissTask = nil
        }
        .onChange(of: selectedPlan) { _, _ in
            subscription.clearError()
        }
        .onChange(of: subscription.isPro) { oldValue, isPro in
            if !oldValue && isPro {
                didCompleteUpgradeInSession = true
                scheduleAutoDismiss()
            }
        }
        .onChange(of: subscription.activeProductID) { oldValue, newValue in
            if let newValue, oldValue != nil, newValue != oldValue {
                didCompleteUpgradeInSession = true
                scheduleAutoDismiss()
            }
        }
        .task {
            if subscription.products.isEmpty {
                await subscription.loadProducts()
            }
        }
        #if os(iOS)
        .manageSubscriptionsSheet(isPresented: $showingManageSubscriptions)
        #endif
        .inkSlateFormContainer()
    }

    private func scheduleAutoDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                dismiss()
            }
        }
    }

    // MARK: - Sections

    private var header: some View {
        VStack(spacing: DesignSystem.Spacing.md) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [
                                themeService.accentColor.opacity(0.35),
                                themeService.accentColor.opacity(0.12)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 88, height: 88)
                Image(systemName: "sparkles")
                    .font(.system(size: 36, weight: .semibold))
                    .foregroundStyle(themeService.accentColor)
            }
            .padding(.top, DesignSystem.Spacing.sm)

            Text("InkSlate Pro")
                .font(DesignSystem.Typography.largeTitle)
                .foregroundStyle(DesignSystem.Colors.textPrimary)

            if let highlightFeature, highlightFeature.requiresPro {
                Text("Unlock \(highlightFeature.proFeatureTitle) and every Pro module.")
                    .font(DesignSystem.Typography.body)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                    .multilineTextAlignment(.center)
            } else if subscription.isPro && !subscription.isLifetime {
                Text("Switch your plan or unlock Lifetime Pro with a one-time purchase.")
                    .font(DesignSystem.Typography.body)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                    .multilineTextAlignment(.center)
            } else {
                Text("Notes, Budget, and Calendar stay free. Pro unlocks everything else.")
                    .font(DesignSystem.Typography.body)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                    .multilineTextAlignment(.center)
            }

            if let headerSubtitle = selectedPlanTrialHeader {
                Text(headerSubtitle)
                    .font(DesignSystem.Typography.callout)
                    .foregroundStyle(themeService.accentColor)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private var featureGrid: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            Text("Included with Pro")
                .font(DesignSystem.Typography.headline)
                .foregroundStyle(DesignSystem.Colors.textPrimary)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: DesignSystem.Spacing.sm) {
                ForEach(MenuViewType.proModules, id: \.self) { module in
                    HStack(spacing: 8) {
                        Image(systemName: module.icon)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(themeService.accentColor)
                            .frame(width: 22)
                        Text(module.proFeatureTitle)
                            .font(DesignSystem.Typography.callout)
                            .foregroundStyle(DesignSystem.Colors.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(DesignSystem.Colors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md, style: .continuous))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var planPicker: some View {
        if subscription.isLoadingProducts && subscription.products.isEmpty {
            VStack(spacing: DesignSystem.Spacing.md) {
                ProgressView()
                Text("Loading pricing from the App Store…")
                    .font(DesignSystem.Typography.callout)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, DesignSystem.Spacing.xxl)
            .background(DesignSystem.Colors.surface)
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md, style: .continuous)
                    .strokeBorder(DesignSystem.Colors.border, lineWidth: 1)
            )
        } else if subscription.products.isEmpty {
            VStack(spacing: DesignSystem.Spacing.md) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 28))
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                Text("Unable to load pricing from the App Store")
                    .font(DesignSystem.Typography.headline)
                    .foregroundStyle(DesignSystem.Colors.textPrimary)
                    .multilineTextAlignment(.center)
                Text("Check your internet connection and try again.")
                    .font(DesignSystem.Typography.footnote)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                Button {
                    Task { await subscription.loadProducts() }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .font(DesignSystem.Typography.button)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(themeService.accentColor)
                        .foregroundStyle(DesignSystem.Colors.textInverse)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity)
            .padding(DesignSystem.Spacing.xl)
            .background(DesignSystem.Colors.surface)
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md, style: .continuous)
                    .strokeBorder(DesignSystem.Colors.border, lineWidth: 1)
            )
        } else {
            VStack(spacing: DesignSystem.Spacing.sm) {
                if let yearly = subscription.yearlyProduct {
                    PaywallPlanCard(
                        plan: .yearly,
                        product: yearly,
                        isSelected: selectedPlan == .yearly,
                        isCurrentPlan: subscription.activeProductID == InkSlateProducts.yearly,
                        badge: subscription.activeProductID == InkSlateProducts.yearly ? "Current plan" : "Best value",
                        showsFreeTrial: subscription.hasFreeTrial(for: yearly)
                    ) { selectedPlan = .yearly }
                }

                if let monthly = subscription.monthlyProduct {
                    PaywallPlanCard(
                        plan: .monthly,
                        product: monthly,
                        isSelected: selectedPlan == .monthly,
                        isCurrentPlan: subscription.activeProductID == InkSlateProducts.monthly,
                        badge: subscription.activeProductID == InkSlateProducts.monthly ? "Current plan" : nil,
                        showsFreeTrial: subscription.hasFreeTrial(for: monthly)
                    ) { selectedPlan = .monthly }
                }

                if let lifetime = subscription.lifetimeProduct {
                    PaywallPlanCard(
                        plan: .lifetime,
                        product: lifetime,
                        isSelected: selectedPlan == .lifetime,
                        isCurrentPlan: subscription.activeProductID == InkSlateProducts.lifetime,
                        badge: subscription.activeProductID == InkSlateProducts.lifetime ? "Current plan" : "Pay once",
                        showsFreeTrial: false
                    ) { selectedPlan = .lifetime }
                }
            }
        }
    }

    private var purchaseSection: some View {
        VStack(spacing: DesignSystem.Spacing.md) {
            if selectedPlanShowsFreeTrial, let disclosure = billingDisclosureText {
                billingDisclosure(disclosure)
            }

            if !subscription.products.isEmpty {
                Button {
                    Task { await purchaseSelectedPlan() }
                } label: {
                    Group {
                        if subscription.isPurchasing || subscription.isLoadingProducts {
                            ProgressView()
                                .tint(DesignSystem.Colors.textInverse)
                        } else {
                            Text(primaryButtonTitle)
                                .font(DesignSystem.Typography.button)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                }
                .buttonStyle(.plain)
                .background(isSelectedPlanAlreadyOwned ? DesignSystem.Colors.backgroundTertiary : themeService.accentColor)
                .foregroundStyle(isSelectedPlanAlreadyOwned ? DesignSystem.Colors.textSecondary : DesignSystem.Colors.textInverse)
                .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md, style: .continuous))
                .disabled(subscription.isPurchasing || subscription.isLoadingProducts || productForSelectedPlan == nil || isSelectedPlanAlreadyOwned)
            }

            if selectedPlanShowsFreeTrial {
                Text("Cancel anytime in \(manageSubscriptionsInstructions).")
                    .font(DesignSystem.Typography.footnote)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                    .multilineTextAlignment(.center)
            }

            if let message = subscription.purchaseErrorMessage {
                Text(message)
                    .font(DesignSystem.Typography.footnote)
                    .foregroundStyle(DesignSystem.Colors.error)
                    .multilineTextAlignment(.center)
            }

            Button("Restore Purchases") {
                Task { await subscription.restorePurchases() }
            }
            .font(DesignSystem.Typography.callout)
            .foregroundStyle(DesignSystem.Colors.textSecondary)
            .disabled(subscription.isPurchasing)

            if subscription.isPro {
                Label(
                    didCompleteUpgradeInSession ? "InkSlate Pro unlocked!" : "You have InkSlate Pro",
                    systemImage: "checkmark.seal.fill"
                )
                .font(DesignSystem.Typography.callout)
                .foregroundStyle(DesignSystem.Colors.success)
            }
        }
    }

    private var legalFooter: some View {
        VStack(spacing: DesignSystem.Spacing.sm) {
            if let blurb = subscriptionLegalBlurb {
                Text(blurb)
                    .font(DesignSystem.Typography.footnote)
                    .foregroundStyle(DesignSystem.Colors.textTertiary)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: DesignSystem.Spacing.lg) {
                Button("Terms") { openURL(InkSlateLegal.termsOfUse) }
                Button("Privacy") { openURL(InkSlateLegal.privacyPolicy) }
                if subscription.isPro && !subscription.isLifetime {
                    Button("Manage") {
                        #if os(iOS)
                        showingManageSubscriptions = true
                        #else
                        openURL(InkSlateLegal.manageSubscriptions)
                        #endif
                    }
                }
            }
            .font(DesignSystem.Typography.footnote)
            .foregroundStyle(DesignSystem.Colors.textSecondary)
        }
        .padding(.bottom, DesignSystem.Spacing.lg)
    }

    // MARK: - Helpers

    private var manageSubscriptionsInstructions: String {
        #if os(macOS)
        return "System Settings › Apple Account › Media & Purchases › Subscriptions"
        #else
        return "Settings › Apple Account › Subscriptions"
        #endif
    }

    private var productForSelectedPlan: Product? {
        switch selectedPlan {
        case .monthly: return subscription.monthlyProduct
        case .yearly: return subscription.yearlyProduct
        case .lifetime: return subscription.lifetimeProduct
        }
    }

    private var isSelectedPlanAlreadyOwned: Bool {
        guard let product = productForSelectedPlan else { return false }
        if subscription.isLifetime { return true }
        return subscription.activeProductID == product.id
    }

    private var selectedPlanShowsFreeTrial: Bool {
        guard let product = productForSelectedPlan else { return false }
        return subscription.hasFreeTrial(for: product)
    }

    private var selectedPlanTrialHeader: String? {
        switch selectedPlan {
        case .monthly:
            guard let product = subscription.monthlyProduct else { return nil }
            return subscription.subscriptionTrialSubtitle(for: product, fallbackPrice: "\(product.displayPrice)/month")
        case .yearly:
            guard let product = subscription.yearlyProduct else { return nil }
            return subscription.subscriptionTrialSubtitle(for: product, fallbackPrice: "\(product.displayPrice)/year")
        case .lifetime:
            return "One-time purchase — no subscription"
        }
    }

    private func billingDisclosure(_ text: String) -> some View {
        Text(text)
            .font(DesignSystem.Typography.callout)
            .foregroundStyle(DesignSystem.Colors.textPrimary)
            .multilineTextAlignment(.center)
            .padding(DesignSystem.Spacing.md)
            .frame(maxWidth: .infinity)
            .background(DesignSystem.Colors.surface)
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md, style: .continuous)
                    .strokeBorder(DesignSystem.Colors.border, lineWidth: 1)
            )
    }

    private var billingDisclosureText: String? {
        switch selectedPlan {
        case .monthly:
            guard let product = subscription.monthlyProduct,
                  let trial = subscription.freeTrialPeriodDescription(for: product) else { return nil }
            let price = product.displayPrice
            return """
            Your \(trial) free trial starts today. When the trial ends, your Apple Account will be automatically charged \(price) for the first month. After that, \(price)/month renews automatically unless you cancel at least 24 hours before each renewal date.
            """
        case .yearly:
            guard let product = subscription.yearlyProduct,
                  let trial = subscription.freeTrialPeriodDescription(for: product) else { return nil }
            let price = product.displayPrice
            return """
            Your \(trial) free trial starts today. When the trial ends, your Apple Account will be automatically charged \(price) for the first year. After that, \(price)/year renews automatically unless you cancel at least 24 hours before each renewal date.
            """
        case .lifetime:
            return nil
        }
    }

    private var primaryButtonTitle: String {
        if isSelectedPlanAlreadyOwned {
            return subscription.isLifetime ? "Lifetime Pro Active" : "Current Plan"
        }
        guard let product = productForSelectedPlan else {
            return "Unavailable"
        }
        switch selectedPlan {
        case .monthly, .yearly:
            if selectedPlanShowsFreeTrial,
               let trial = subscription.freeTrialPeriodDescription(for: product) {
                return "Start \(trial.capitalized) Free Trial"
            }
            return subscription.isPro ? "Switch to \(selectedPlan.title)" : "Subscribe to InkSlate Pro"
        case .lifetime:
            return "Unlock Lifetime Pro · \(product.displayPrice)"
        }
    }

    private var subscriptionLegalBlurb: String? {
        switch selectedPlan {
        case .monthly:
            guard let product = subscription.monthlyProduct else { return nil }
            let price = product.displayPrice
            if selectedPlanShowsFreeTrial,
               let trial = subscription.freeTrialPeriodDescription(for: product) {
                return """
                InkSlate Pro Monthly includes a \(trial) free trial. After the trial, \(price)/month is automatically charged to your Apple Account and the subscription renews each month unless canceled at least 24 hours before the end of the current period. Manage or cancel in \(manageSubscriptionsInstructions).
                """
            }
            return """
            InkSlate Pro Monthly: \(price)/month automatically charged to your Apple Account. The subscription renews each month unless canceled at least 24 hours before the end of the current period. Manage or cancel in \(manageSubscriptionsInstructions).
            """
        case .yearly:
            guard let product = subscription.yearlyProduct else { return nil }
            let price = product.displayPrice
            if selectedPlanShowsFreeTrial,
               let trial = subscription.freeTrialPeriodDescription(for: product) {
                return """
                InkSlate Pro Yearly includes a \(trial) free trial. After the trial, \(price)/year is automatically charged to your Apple Account and the subscription renews each year unless canceled at least 24 hours before the end of the current period. Manage or cancel in \(manageSubscriptionsInstructions).
                """
            }
            return """
            InkSlate Pro Yearly: \(price)/year automatically charged to your Apple Account. The subscription renews each year unless canceled at least 24 hours before the end of the current period. Manage or cancel in \(manageSubscriptionsInstructions).
            """
        case .lifetime:
            guard let product = subscription.lifetimeProduct else { return nil }
            return """
            InkSlate Pro Lifetime: one-time \(product.displayPrice) purchase. Permanent Pro access on devices using the same Apple Account. No subscription. Restore anytime via Restore Purchases.
            """
        }
    }

    private func purchaseSelectedPlan() async {
        guard let product = productForSelectedPlan else {
            await subscription.loadProducts()
            return
        }
        await subscription.purchase(product)
    }
}

// MARK: - Plan model

private enum PaywallPlan: String, CaseIterable {
    case monthly
    case yearly
    case lifetime

    var title: String {
        switch self {
        case .monthly: return "Monthly"
        case .yearly: return "Yearly"
        case .lifetime: return "Lifetime"
        }
    }

    func subtitle(displayPrice: String, trialDescription: String?) -> String {
        switch self {
        case .monthly:
            if let trialDescription {
                return "\(trialDescription) free, then \(displayPrice)/month"
            }
            return "\(displayPrice)/month"
        case .yearly:
            if let trialDescription {
                return "\(trialDescription) free, then \(displayPrice)/year"
            }
            return "\(displayPrice)/year"
        case .lifetime:
            return "One-time · Keep forever"
        }
    }

    func priceLabel(displayPrice: String) -> String {
        switch self {
        case .monthly:
            return "\(displayPrice)/mo"
        case .yearly:
            return "\(displayPrice)/yr"
        case .lifetime:
            return displayPrice
        }
    }
}

// MARK: - Plan card

private struct PaywallPlanCard: View {
    let plan: PaywallPlan
    let product: Product
    let isSelected: Bool
    let isCurrentPlan: Bool
    let badge: String?
    let showsFreeTrial: Bool
    let onSelect: () -> Void

    @EnvironmentObject private var themeService: ThemeService
    @EnvironmentObject private var subscription: SubscriptionService

    var body: some View {
        Button(action: onSelect) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(plan.title)
                            .font(DesignSystem.Typography.headline)
                            .foregroundStyle(DesignSystem.Colors.textPrimary)
                        if let badge {
                            Text(badge)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(isCurrentPlan ? Color.white : DesignSystem.Colors.textInverse)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(isCurrentPlan ? DesignSystem.Colors.success : themeService.accentColor)
                                .clipShape(Capsule())
                        }
                    }
                    Text(plan.subtitle(
                        displayPrice: product.displayPrice,
                        trialDescription: showsFreeTrial ? subscription.freeTrialPeriodDescription(for: product) : nil
                    ))
                    .font(DesignSystem.Typography.footnote)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                    .multilineTextAlignment(.leading)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    if showsFreeTrial,
                       let trial = subscription.freeTrialPeriodDescription(for: product) {
                        Text("Free for \(trial)")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(themeService.accentColor)
                    }
                    Text(plan.priceLabel(displayPrice: product.displayPrice))
                        .font(DesignSystem.Typography.headline)
                        .foregroundStyle(DesignSystem.Colors.textPrimary)
                }
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? themeService.accentColor : DesignSystem.Colors.textTertiary)
            }
            .padding(DesignSystem.Spacing.md)
            .background(DesignSystem.Colors.surface)
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md, style: .continuous)
                    .strokeBorder(
                        isSelected ? themeService.accentColor : DesignSystem.Colors.border,
                        lineWidth: isSelected ? 2 : 1
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Pro badge (menu reorder, radial launcher)

struct ProFeatureBadge: View {
    var compact: Bool = false

    var body: some View {
        Text("PRO")
            .font(.system(size: compact ? 9 : 10, weight: .bold, design: .rounded))
            .foregroundStyle(DesignSystem.Colors.textInverse)
            .padding(.horizontal, compact ? 5 : 6)
            .padding(.vertical, compact ? 2 : 3)
            .background(
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [
                                DesignSystem.Colors.accent,
                                DesignSystem.Colors.accent.opacity(0.85)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            )
            .accessibilityLabel("Pro feature")
    }
}

struct ProLockedFeatureView: View {
    let feature: MenuViewType
    var title: String?
    var message: String?
    var onUpgrade: () -> Void

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.xl) {
            Spacer()
            Image(systemName: "lock.fill")
                .font(.system(size: 44))
                .foregroundStyle(DesignSystem.Colors.textTertiary)
            Text(title ?? "\(feature.proFeatureTitle) is Pro")
                .font(DesignSystem.Typography.title2)
                .foregroundStyle(DesignSystem.Colors.textPrimary)
            Text(message ?? "Notes, Budget, and Calendar are free. Upgrade to open this module.")
                .font(DesignSystem.Typography.body)
                .foregroundStyle(DesignSystem.Colors.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("View InkSlate Pro", action: onUpgrade)
                .font(DesignSystem.Typography.button)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .background(DesignSystem.Colors.accent)
                .foregroundStyle(DesignSystem.Colors.textInverse)
                .clipShape(Capsule())
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DesignSystem.Colors.background.ignoresSafeArea())
    }
}
