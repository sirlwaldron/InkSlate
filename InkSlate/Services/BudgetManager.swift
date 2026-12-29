import Foundation
import CoreData
import SwiftUI
import Combine
import os

class BudgetManager: ObservableObject {
    static let shared = BudgetManager()

    private let logger = Logger(subsystem: "com.lucas.InkSlateNew", category: "Budget")

    @Published private(set) var cacheRevision: Int = 0

    private let cacheLock = NSLock()
    private var totalSpentCache: [String: Double] = [:]
    private var totalSpentObserversInstalled = false
    /// Prevents concurrent default seeding from racing and creating duplicate categories.
    private var isInitializingDefaultCategories = false
    private var isDeduplicatingBudgetCategories = false

    private init() {
        installCacheInvalidationObservers()
    }

    func invalidateTotalSpentCache() {
        cacheLock.lock()
        totalSpentCache.removeAll(keepingCapacity: true)
        cacheLock.unlock()

        if Thread.isMainThread {
            cacheRevision &+= 1
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.cacheRevision &+= 1
            }
        }
    }

    private func installCacheInvalidationObservers() {
        guard !totalSpentObserversInstalled else { return }
        totalSpentObserversInstalled = true
        let center = NotificationCenter.default
        center.addObserver(
            forName: .NSManagedObjectContextDidSave,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidateTotalSpentCache()
        }
        center.addObserver(
            forName: .cloudKitDataRefreshed,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidateTotalSpentCache()
        }
    }

    private static func cacheKey(for subcategory: BudgetSubcategory, in period: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month], from: period)
        let year = components.year ?? 0
        let month = components.month ?? 0
        return "\(subcategory.objectID.uriRepresentation().absoluteString)|\(calendar.identifier)|\(year)-\(month)"
    }
    
    // MARK: - Category Management
    
    func createCategory(
        name: String,
        icon: String,
        color: String,
        initialBudget: Double = 0.0,
        createDefaultSubcategory: Bool = true,
        with context: NSManagedObjectContext
    ) -> BudgetCategory {
        let category = BudgetCategory(context: context)
        category.id = UUID()
        category.name = name
        category.icon = icon
        category.color = color
        category.sortOrder = Int16(getNextSortOrder(for: context))
        category.createdDate = Date()
        category.modifiedDate = Date()
        context.insert(category)
        
        if createDefaultSubcategory {
            _ = createSubcategory(
                name: "General",
                category: category,
                budgetAmount: initialBudget,
                with: context
            )
        }
        
        saveContext(context)
        return category
    }
    
    func createSubcategory(
        name: String,
        category: BudgetCategory,
        budgetAmount: Double = 0.0,
        with context: NSManagedObjectContext
    ) -> BudgetSubcategory {
        if let existing = category.subcategories?.first(where: {
            guard let subcategory = $0 as? BudgetSubcategory else { return false }
            return subcategory.name == name
        }) as? BudgetSubcategory {
            if existing.budgetAmount != budgetAmount {
                existing.budgetAmount = budgetAmount
                existing.modifiedDate = Date()
                saveContext(context)
            }
            return existing
        }
        
        let subcategory = BudgetSubcategory(context: context)
        subcategory.id = UUID()
        subcategory.name = name
        subcategory.category = category
        subcategory.budgetAmount = budgetAmount
        subcategory.createdDate = Date()
        subcategory.modifiedDate = Date()
        let siblings = (category.subcategories as? Set<BudgetSubcategory>) ?? []
        let next = (siblings.map(\.sortOrder).max() ?? -1) + 1
        subcategory.sortOrder = next
        
        context.insert(subcategory)
        saveContext(context)
        return subcategory
    }
    
    func deleteCategory(_ category: BudgetCategory, with context: NSManagedObjectContext) {
        context.delete(category)
        saveContext(context)
    }
    
    // MARK: - Budget Item Management
    
    func createBudgetItem(
        name: String,
        amount: Double,
        subcategory: BudgetSubcategory?,
        with context: NSManagedObjectContext,
        save: Bool = true
    ) -> BudgetItem {
        let item = BudgetItem(context: context)
        item.id = UUID()
        item.name = name
        item.amount = amount
        item.date = Date()
        item.isIncome = false
        item.subcategory = subcategory
        item.createdDate = Date()
        item.modifiedDate = Date()
        
        context.insert(item)
        if save {
            saveContext(context)
        }
        return item
    }
    
    @discardableResult
    func saveBudgetItem(_ item: BudgetItem, with context: NSManagedObjectContext) -> Bool {
        item.modifiedDate = Date()
        return saveContext(context)
    }
    
    @discardableResult
    func deleteBudgetItem(_ item: BudgetItem, with context: NSManagedObjectContext) -> Bool {
        context.delete(item)
        return saveContext(context)
    }
    
    // MARK: - Calculations
    
    func calculateTotalSpent(for subcategory: BudgetSubcategory, in period: Date) -> Double {
        guard let context = subcategory.managedObjectContext else { return 0.0 }

        let calendar = Calendar.current
        let cacheKey = Self.cacheKey(for: subcategory, in: period, calendar: calendar)

        cacheLock.lock()
        if let cached = totalSpentCache[cacheKey] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let startOfMonth = calendar.dateInterval(of: .month, for: period)?.start ?? period
        let endOfMonth = calendar.dateInterval(of: .month, for: period)?.end ?? period

        var total: Double = 0.0
        context.performAndWait {
            if subcategory.isDeleted || (subcategory.items?.count ?? 0) == 0 {
                total = 0.0
                return
            }

            let request = NSFetchRequest<NSDictionary>(entityName: "BudgetItem")
            request.resultType = .dictionaryResultType
            request.predicate = NSPredicate(
                format: "subcategory == %@ AND date >= %@ AND date < %@ AND (isIncome == NO OR isIncome == nil)",
                subcategory,
                startOfMonth as NSDate,
                endOfMonth as NSDate
            )

            let sumDescription = NSExpressionDescription()
            sumDescription.name = "total"
            sumDescription.expression = NSExpression(
                forFunction: "sum:",
                arguments: [NSExpression(forKeyPath: "amount")]
            )
            sumDescription.expressionResultType = .doubleAttributeType

            request.propertiesToFetch = [sumDescription]

            do {
                let results = try context.fetch(request)
                total = (results.first?["total"] as? Double) ?? 0.0
            } catch {
                total = 0.0
            }
        }

        cacheLock.lock()
        totalSpentCache[cacheKey] = total
        cacheLock.unlock()
        return total
    }
    
    func calculateTotalBudget(for category: BudgetCategory, in period: Date) -> Double {
        guard let subcategories = category.subcategories else { return 0.0 }
        
        return subcategories.reduce(0.0) { total, subcategory in
            guard let sub = subcategory as? BudgetSubcategory else { return total }
            return total + calculateTotalBudget(for: sub, in: period)
        }
    }
    
    func calculateTotalBudget(for subcategory: BudgetSubcategory, in period: Date) -> Double {
        let amount = subcategory.budgetAmount
        return amount.isFinite && amount >= 0 ? amount : 0.0
    }
    
    // MARK: - Default Categories
    
    func initializeDefaultCategories(with context: NSManagedObjectContext) {
        // Idempotent: skip names that already exist so CloudKit/onAppear races
        // don't create a second full set of Housing/Food/etc.
        guard !isInitializingDefaultCategories else { return }
        isInitializingDefaultCategories = true
        defer { isInitializingDefaultCategories = false }

        context.performAndWait {
            let existing = (try? context.fetch(BudgetCategory.fetchRequest())) ?? []
            let existingNames = Set(existing.compactMap { $0.name })

            let defaultCategories = [
                ("🏠 Housing", "house.fill", "#2196F3"),
                ("🍽️ Food", "fork.knife", "#4CAF50"),
                ("🚗 Transportation", "car.fill", "#8B4513"),
                ("🧾 Bills", "doc.plaintext.fill", "#FF9800"),
                ("🛍️ Shopping", "cart.fill", "#FF5722"),
                ("💰 Savings", "banknote.fill", "#E91E63"),
                ("🎉 Fun", "sparkles", "#9C27B0"),
                ("📺 Subscriptions", "tv.fill", "#00BCD4"),
                ("📝 Misc", "ellipsis.circle.fill", "#607D8B")
            ]

            var didChange = false
            for (index, (name, icon, color)) in defaultCategories.enumerated() {
                guard !existingNames.contains(name) else { continue }

                let category = BudgetCategory(context: context)
                category.id = UUID()
                category.name = name
                category.icon = icon
                category.color = color
                category.sortOrder = Int16(index)
                category.createdDate = Date()
                category.modifiedDate = Date()
                context.insert(category)
                didChange = true
            }

            if didChange {
                saveContext(context)
            }
        }
    }

    /// Merges same-named categories/subcategories created by seeding + CloudKit races.
    func deduplicateBudgetCategories(with context: NSManagedObjectContext) {
        guard !isDeduplicatingBudgetCategories else { return }
        isDeduplicatingBudgetCategories = true
        defer { isDeduplicatingBudgetCategories = false }

        context.performAndWait {
            let categories = (try? context.fetch(BudgetCategory.fetchRequest())) ?? []
            guard !categories.isEmpty else { return }

            var grouped: [String: [BudgetCategory]] = [:]
            for category in categories {
                let key = (category.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { continue }
                grouped[key, default: []].append(category)
            }

            var didChange = false
            for (_, group) in grouped where group.count > 1 {
                let keeper = group.min { a, b in
                    let da = a.createdDate ?? .distantFuture
                    let db = b.createdDate ?? .distantFuture
                    if da != db { return da < db }
                    return (a.id?.uuidString ?? "") < (b.id?.uuidString ?? "")
                }!

                for dupe in group where dupe.objectID != keeper.objectID {
                    mergeBudgetCategory(from: dupe, into: keeper, context: context)
                    context.delete(dupe)
                    didChange = true
                }

                if deduplicateSubcategories(in: keeper) {
                    didChange = true
                }
            }

            // Also collapse same-named subcategories inside unique categories.
            for category in categories where !category.isDeleted {
                if deduplicateSubcategories(in: category) {
                    didChange = true
                }
            }

            if didChange {
                saveContext(context)
            }
        }
    }

    private func mergeBudgetCategory(
        from dupe: BudgetCategory,
        into keeper: BudgetCategory,
        context: NSManagedObjectContext
    ) {
        let dupeSubs = (dupe.subcategories as? Set<BudgetSubcategory>) ?? []
        let keeperSubs = (keeper.subcategories as? Set<BudgetSubcategory>) ?? []
        var keeperByName: [String: BudgetSubcategory] = [:]
        for sub in keeperSubs {
            let key = (sub.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            keeperByName[key] = sub
        }

        for sub in dupeSubs {
            let key = (sub.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty, let existing = keeperByName[key] {
                mergeBudgetSubcategory(from: sub, into: existing)
                context.delete(sub)
            } else {
                sub.category = keeper
                sub.modifiedDate = Date()
                if !key.isEmpty {
                    keeperByName[key] = sub
                }
            }
        }
        keeper.modifiedDate = Date()
    }

    private func deduplicateSubcategories(in category: BudgetCategory) -> Bool {
        let subs = (category.subcategories as? Set<BudgetSubcategory>) ?? []
        guard subs.count > 1 else { return false }

        var grouped: [String: [BudgetSubcategory]] = [:]
        for sub in subs {
            let key = (sub.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            grouped[key, default: []].append(sub)
        }

        var didChange = false
        for (_, group) in grouped where group.count > 1 {
            let keeper = group.min { a, b in
                let da = a.createdDate ?? .distantFuture
                let db = b.createdDate ?? .distantFuture
                if da != db { return da < db }
                return (a.id?.uuidString ?? "") < (b.id?.uuidString ?? "")
            }!

            for dupe in group where dupe.objectID != keeper.objectID {
                mergeBudgetSubcategory(from: dupe, into: keeper)
                category.managedObjectContext?.delete(dupe)
                didChange = true
            }
        }
        return didChange
    }

    private func mergeBudgetSubcategory(from dupe: BudgetSubcategory, into keeper: BudgetSubcategory) {
        if let items = dupe.items as? Set<BudgetItem> {
            for item in items {
                item.subcategory = keeper
                item.modifiedDate = Date()
            }
        }
        // Prefer the non-zero / higher budget so a fresh seed (0) doesn't wipe user amounts.
        keeper.budgetAmount = max(keeper.budgetAmount, dupe.budgetAmount)
        keeper.modifiedDate = Date()
    }
    
    // MARK: - Cleanup
    
    func cleanupExpiredItems(with context: NSManagedObjectContext) {
    }
    
    func repairOrphanBudgetSubcategories(with context: NSManagedObjectContext) {
        // Grace period before deleting orphan subcategories — CloudKit may deliver parent after child.
        let orphanGracePeriod: TimeInterval = 10 * 60
        let staleCutoff = Date().addingTimeInterval(-orphanGracePeriod)
        let orphanRequest: NSFetchRequest<BudgetSubcategory> = BudgetSubcategory.fetchRequest()
        orphanRequest.predicate = NSPredicate(format: "category == nil")
        if let orphans = try? context.fetch(orphanRequest) {
            for sub in orphans {
                let lastTouched = sub.modifiedDate ?? sub.createdDate
                guard let lastTouched, lastTouched < staleCutoff else { continue }
                context.delete(sub)
            }
        }
        
        if let categories = try? context.fetch(BudgetCategory.fetchRequest()) {
            for cat in categories where cat.id == nil {
                cat.id = UUID()
                cat.modifiedDate = Date()
            }
        }
        if let subs = try? context.fetch(BudgetSubcategory.fetchRequest()) {
            for sub in subs where sub.id == nil {
                sub.id = UUID()
                sub.modifiedDate = Date()
            }
        }
        if let items = try? context.fetch(BudgetItem.fetchRequest()) {
            for item in items where item.id == nil {
                item.id = UUID()
                item.modifiedDate = Date()
            }
        }
        
        saveContext(context)
    }
    
    /// Deletes every budget category, subcategory and item (including the Monthly Income item).
    /// Uses per-object deletes + a normal save instead of `NSBatchDeleteRequest` so CloudKit
    /// mirroring records each deletion and relationship rules are applied.
    func clearAllBudgetData(with context: NSManagedObjectContext) {
        context.performAndWait {
            do {
                for entityName in ["BudgetItem", "BudgetSubcategory", "BudgetCategory"] {
                    let fetch = NSFetchRequest<NSManagedObject>(entityName: entityName)
                    for object in try context.fetch(fetch) {
                        context.delete(object)
                    }
                }
                try context.save()
                invalidateTotalSpentCache()
                // The next seeding pass should treat the recreated categories as new.
                UserDefaults.standard.removeObject(forKey: Self.seededSubcategoryCategoriesKey)
            } catch {
                logger.error("Budget reset failed: \(error.localizedDescription)")
                context.rollback()
                ErrorHandlingService.shared.reportSaveFailure(error, module: "Budget")
            }
        }
    }

    private static let seededSubcategoryCategoriesKey = "budget.seededDefaultSubcategoryCategoryIDs"

    private func seededCategoryIDs() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: Self.seededSubcategoryCategoriesKey) ?? [])
    }

    /// True when a category with factory subcategories hasn't been looked at yet on this device.
    func hasCategoriesNeedingDefaultSubcategories(_ categories: [BudgetCategory]) -> Bool {
        let seeded = seededCategoryIDs()
        return categories.contains { category in
            guard let id = category.id?.uuidString else { return false }
            return !seeded.contains(id) && !BudgetDefaultSubcategories.subcategories(for: category.name ?? "").isEmpty
        }
    }

    /// Adds the factory subcategories to a default category the FIRST time this device sees it empty.
    /// Afterwards the category is remembered, so subcategories the user deletes (e.g. a streaming
    /// service they don't use) are not brought back every time the Budget screen appears.
    func ensureAllDefaultSubcategoriesExist(
        categories: [BudgetCategory],
        with context: NSManagedObjectContext
    ) {
        context.performAndWait {
            var didChange = false
            var seeded = seededCategoryIDs()
            let seededBefore = seeded.count

            for category in categories {
                guard let categoryID = category.id?.uuidString, !seeded.contains(categoryID) else { continue }
                let categoryName = category.name ?? ""
                let defaults = BudgetDefaultSubcategories.subcategories(for: categoryName)
                guard !defaults.isEmpty else { continue }

                let existing = (category.subcategories as? Set<BudgetSubcategory>) ?? []
                seeded.insert(categoryID)
                // Categories that already have subcategories are left exactly as the user has them.
                guard existing.isEmpty else { continue }

                for name in defaults {
                    _ = createSubcategory(
                        name: name,
                        category: category,
                        budgetAmount: 0.0,
                        with: context
                    )
                    didChange = true
                }
                _ = normalizeSubcategorySortOrdersIfNeeded(category: category, defaults: defaults)
            }

            if didChange {
                saveContext(context)
            }
            if seeded.count != seededBefore {
                UserDefaults.standard.set(Array(seeded), forKey: Self.seededSubcategoryCategoriesKey)
            }
        }
    }

    private func normalizeSubcategorySortOrdersIfNeeded(category: BudgetCategory, defaults: [String]) -> Bool {
        let subs = (category.subcategories as? Set<BudgetSubcategory>) ?? []
        guard !subs.isEmpty else { return false }

        let defaultIndex: [String: Int] = Dictionary(uniqueKeysWithValues: defaults.enumerated().map { ($0.element, $0.offset) })

        let ordered = subs.sorted { a, b in
            let aName = a.name ?? ""
            let bName = b.name ?? ""
            let aIsDefault = defaultIndex[aName] != nil
            let bIsDefault = defaultIndex[bName] != nil

            if aIsDefault && bIsDefault {
                return (defaultIndex[aName] ?? 0) < (defaultIndex[bName] ?? 0)
            }
            if aIsDefault != bIsDefault { return aIsDefault }

            if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
            return aName.localizedCaseInsensitiveCompare(bName) == .orderedAscending
        }

        var changed = false
        for (idx, sub) in ordered.enumerated() {
            let desired = Int16(idx)
            if sub.sortOrder != desired {
                sub.sortOrder = desired
                sub.modifiedDate = Date()
                changed = true
            }
        }
        return changed
    }
    
    // MARK: - Helper Methods
    
    private func getNextSortOrder(for context: NSManagedObjectContext) -> Int {
        let request: NSFetchRequest<BudgetCategory> = BudgetCategory.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(keyPath: \BudgetCategory.sortOrder, ascending: false)]
        request.fetchLimit = 1
        
        do {
            let categories = try context.fetch(request)
            return Int(categories.first?.sortOrder ?? 0) + 1
        } catch {
            return 0
        }
    }
    
    @discardableResult
    private func saveContext(_ context: NSManagedObjectContext) -> Bool {
        guard context.hasChanges else { return true }
        
        do {
            try context.save()
            invalidateTotalSpentCache()
            return true
        } catch {
            logger.error("Budget save failed: \(error.localizedDescription)")
            // Don't fail silently: a failed budget save used to leave the edit unsaved with no message.
            ErrorHandlingService.shared.reportSaveFailure(error, module: "Budget")
            return false
        }
    }
}
