import Foundation
import StoreKit
import os

// MARK: - StoreKit 2 subscription state (auto-refreshes from Apple signed entitlements)

@MainActor
final class SubscriptionService: ObservableObject {
    static let shared = SubscriptionService()

    @Published private(set) var isPro: Bool = false
    @Published private(set) var products: [Product] = []
    @Published private(set) var isLoadingProducts = false
    @Published private(set) var activeProductID: String? = nil
    @Published private(set) var isEligibleForIntroOffer = false
    @Published private(set) var hasBillingRetryIssue = false
    @Published var purchaseErrorMessage: String?
    @Published var isPurchasing = false

    private let log = Logger(subsystem: "com.lucas.InkSlateNew", category: "Subscription")
    private var transactionListener: Task<Void, Never>?
    private var loadProductsTask: Task<Void, Never>?

    private init() {
        // Remove legacy unsigned UserDefaults grace/entitlement cache keys.
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "proLastVerifiedAt")
        defaults.removeObject(forKey: "isPro")
        defaults.removeObject(forKey: "activeProductID")

        Task { @MainActor in
            self.transactionListener = self.listenForTransactionUpdates()
            await self.refreshEntitlements()
            await self.loadProducts()
            // Subscription group status requires loaded products, so re-check now.
            await self.refreshEntitlements()
        }
    }

    deinit {
        transactionListener?.cancel()
        loadProductsTask?.cancel()
    }

    func product(for id: String) -> Product? {
        products.first { $0.id == id }
    }

    var monthlyProduct: Product? { product(for: InkSlateProducts.monthly) }
    var yearlyProduct: Product? { product(for: InkSlateProducts.yearly) }
    var lifetimeProduct: Product? { product(for: InkSlateProducts.lifetime) }
    var isLifetime: Bool { activeProductID == InkSlateProducts.lifetime }

    func clearError() {
        purchaseErrorMessage = nil
    }

    func loadProducts() async {
        if let existingTask = loadProductsTask {
            await existingTask.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.purchaseErrorMessage = nil
            self.isLoadingProducts = true
            defer {
                self.isLoadingProducts = false
                self.loadProductsTask = nil
            }
            do {
                let loaded = try await Product.products(for: InkSlateProducts.loadOrder)
                self.products = InkSlateProducts.loadOrder.compactMap { id in
                    loaded.first { $0.id == id }
                }
                self.purchaseErrorMessage = nil
                await self.updateIntroOfferEligibility()
                self.log.info("Loaded \(self.products.count) IAP products")
            } catch {
                self.log.error("Product load failed: \(error.localizedDescription, privacy: .public)")
                self.purchaseErrorMessage = "Unable to load pricing from the App Store. Check your connection and try again."
            }
        }

        loadProductsTask = task
        await task.value
    }

    /// Re-reads entitlements exclusively from StoreKit 2's cryptographically signed on-device JWS
    /// transactions and subscription group status. Enforces strict Lifetime > Yearly > Monthly precedence.
    @discardableResult
    func refreshEntitlements() async -> Bool {
        let now = Date()
        var pro = false
        var bestProductID: String?
        var billingRetryIssue = false

        for await result in Transaction.currentEntitlements {
            let transaction: Transaction
            do {
                transaction = try checkVerified(result)
            } catch {
                log.error("Unverified transaction in currentEntitlements: \(error.localizedDescription, privacy: .public)")
                continue
            }

            guard InkSlateProducts.allProductIDs.contains(transaction.productID) else { continue }
            if isActiveTransaction(transaction, now: now) {
                pro = true
                bestProductID = higherTierProductID(bestProductID, transaction.productID)
            }
        }

        // Check subscription group status once per unique subscription group to detect grace period
        // and billing retry issues (skipped when Lifetime is already owned).
        if bestProductID != InkSlateProducts.lifetime {
            var checkedGroupIDs = Set<String>()
            for product in products {
                guard InkSlateProducts.subscriptionIDs.contains(product.id),
                      let subscription = product.subscription,
                      checkedGroupIDs.insert(subscription.subscriptionGroupID).inserted else {
                    continue
                }

                do {
                    let statuses = try await subscription.status
                    for status in statuses {
                        let renewalInfo: Product.SubscriptionInfo.RenewalInfo
                        let tx: Transaction
                        do {
                            renewalInfo = try checkVerified(status.renewalInfo)
                            tx = try checkVerified(status.transaction)
                        } catch {
                            log.error("Unverified subscription status entry: \(error.localizedDescription, privacy: .public)")
                            continue
                        }

                        let candidateID = InkSlateProducts.allProductIDs.contains(renewalInfo.currentProductID)
                            ? renewalInfo.currentProductID
                            : tx.productID
                        guard InkSlateProducts.allProductIDs.contains(candidateID) else { continue }

                        switch status.state {
                        case .subscribed:
                            if isActiveTransaction(tx, now: now) {
                                pro = true
                                bestProductID = higherTierProductID(bestProductID, candidateID)
                            }
                        case .inGracePeriod:
                            if tx.revocationDate == nil {
                                pro = true
                                billingRetryIssue = true
                                bestProductID = higherTierProductID(bestProductID, candidateID)
                            }
                        case .inBillingRetryPeriod:
                            if tx.revocationDate == nil {
                                billingRetryIssue = true
                                if isActiveTransaction(tx, now: now) {
                                    pro = true
                                    bestProductID = higherTierProductID(bestProductID, candidateID)
                                }
                            }
                        case .expired, .revoked:
                            break
                        default:
                            break
                        }
                    }
                } catch {
                    log.error("Subscription status check failed for group \(subscription.subscriptionGroupID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        isPro = pro
        activeProductID = pro ? bestProductID : nil
        hasBillingRetryIssue = (bestProductID == InkSlateProducts.lifetime) ? false : billingRetryIssue
        log.info("Entitlements refreshed — isPro=\(pro, privacy: .public), activeProductID=\(self.activeProductID ?? "none", privacy: .public), billingRetry=\(self.hasBillingRetryIssue, privacy: .public)")
        return pro
    }

    func hasFreeTrial(for product: Product?) -> Bool {
        guard let product,
              isEligibleForIntroOffer,
              let offer = product.subscription?.introductoryOffer else { return false }
        return offer.paymentMode == .freeTrial
    }

    func freeTrialPeriodDescription(for product: Product?) -> String? {
        guard let product,
              let offer = product.subscription?.introductoryOffer,
              offer.paymentMode == .freeTrial else { return nil }
        return Self.describe(period: offer.period)
    }

    func subscriptionTrialSubtitle(for product: Product, fallbackPrice: String) -> String {
        if hasFreeTrial(for: product),
           let trial = freeTrialPeriodDescription(for: product) {
            return "\(trial) free, then \(fallbackPrice)"
        }
        return fallbackPrice
    }

    func purchase(_ product: Product) async {
        guard !isPurchasing else { return }
        purchaseErrorMessage = nil
        isPurchasing = true
        defer { isPurchasing = false }

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try checkVerified(verification)
                if isActiveTransaction(transaction) {
                    isPro = true
                    activeProductID = higherTierProductID(activeProductID, transaction.productID)
                    if activeProductID == InkSlateProducts.lifetime {
                        hasBillingRetryIssue = false
                    }
                }
                await transaction.finish()
                await refreshEntitlements()
                await updateIntroOfferEligibility()
            case .userCancelled:
                break
            case .pending:
                purchaseErrorMessage = "Purchase is pending approval."
            @unknown default:
                break
            }
        } catch {
            log.error("Purchase failed: \(error.localizedDescription, privacy: .public)")
            purchaseErrorMessage = error.localizedDescription
        }
    }

    func restorePurchases() async {
        guard !isPurchasing else { return }
        purchaseErrorMessage = nil
        isPurchasing = true
        defer { isPurchasing = false }
        do {
            try await AppStore.sync()
            let confirmed = await refreshEntitlementsWithRetry()
            await updateIntroOfferEligibility()
            if !confirmed {
                purchaseErrorMessage = "No active InkSlate Pro subscription was found for this Apple Account."
            }
        } catch {
            log.error("Restore failed: \(error.localizedDescription, privacy: .public)")
            purchaseErrorMessage = error.localizedDescription
        }
    }

    func canAccess(_ menu: MenuViewType) -> Bool {
        !menu.requiresPro || isPro
    }

    // MARK: - Private

    private func isActiveTransaction(_ transaction: Transaction, now: Date = Date()) -> Bool {
        guard InkSlateProducts.allProductIDs.contains(transaction.productID) else { return false }
        guard transaction.revocationDate == nil else { return false }
        if let expirationDate = transaction.expirationDate {
            return expirationDate > now
        }
        return true
    }

    private func higherTierProductID(_ current: String?, _ candidate: String) -> String {
        guard let current else { return candidate }
        return InkSlateProducts.tierRank(for: candidate) > InkSlateProducts.tierRank(for: current)
            ? candidate
            : current
    }

    private func listenForTransactionUpdates() -> Task<Void, Never> {
        Task { [weak self] in
            for await update in Transaction.updates {
                await self?.handleTransactionUpdate(update)
            }
        }
    }

    private func handleTransactionUpdate(_ update: VerificationResult<Transaction>) async {
        let transaction: Transaction
        do {
            transaction = try checkVerified(update)
        } catch {
            log.error("Unverified transaction update ignored: \(error.localizedDescription, privacy: .public)")
            return
        }

        let isRevoked = transaction.revocationDate != nil
        if isActiveTransaction(transaction) {
            isPro = true
            activeProductID = higherTierProductID(activeProductID, transaction.productID)
            if activeProductID == InkSlateProducts.lifetime {
                hasBillingRetryIssue = false
            }
        }
        await transaction.finish()
        if isRevoked {
            await refreshEntitlements()
        } else {
            await refreshEntitlementsWithRetry()
        }
        await updateIntroOfferEligibility()
    }

    private func updateIntroOfferEligibility() async {
        guard let groupID = yearlyProduct?.subscription?.subscriptionGroupID
            ?? monthlyProduct?.subscription?.subscriptionGroupID else {
            isEligibleForIntroOffer = false
            return
        }
        isEligibleForIntroOffer = await Product.SubscriptionInfo.isEligibleForIntroOffer(for: groupID)
        log.info("Intro offer eligible=\(self.isEligibleForIntroOffer, privacy: .public)")
    }

    /// Retries briefly because a fresh purchase/restore can take a moment to settle in StoreKit.
    @discardableResult
    private func refreshEntitlementsWithRetry(maxAttempts: Int = 5) async -> Bool {
        for attempt in 0..<maxAttempts {
            if await refreshEntitlements() { return true }
            guard attempt < maxAttempts - 1 else { break }
            let delayMs = 250 * (attempt + 1)
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
        }
        return false
    }

    private static func describe(period: Product.SubscriptionPeriod) -> String {
        switch period.unit {
        case .day:
            return period.value == 1 ? "1 day" : "\(period.value) days"
        case .week:
            return period.value == 1 ? "1 week" : "\(period.value) weeks"
        case .month:
            return period.value == 1 ? "1 month" : "\(period.value) months"
        case .year:
            return period.value == 1 ? "1 year" : "\(period.value) years"
        @unknown default:
            return "\(period.value) days"
        }
    }

    private func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .unverified(_, let error):
            throw error
        case .verified(let value):
            return value
        }
    }
}
