import Foundation
import CoreData
import SwiftUI
import Combine
import CryptoKit
import os

// MARK: - Balance Status (Single Source of Truth)

enum BalanceStatus: Equatable {
    case underBudget
    case closeToLimit
    case overBudget

    /// Evaluates spending status against a budget using exact cent arithmetic:
    /// - Budget <= 0: any positive spending is `.overBudget`; zero spending is `.underBudget`.
    /// - Spent > Budget (even by 1 cent): `.overBudget`.
    /// - Spent >= 85% of Budget (up to 100%): `.closeToLimit`.
    /// - Otherwise: `.underBudget`.
    static func evaluate(spentCents: Int64, budgetCents: Int64) -> BalanceStatus {
        if budgetCents <= 0 {
            return spentCents > 0 ? .overBudget : .underBudget
        }
        if spentCents > budgetCents {
            return .overBudget
        }
        if Decimal(spentCents) * 100 >= Decimal(budgetCents) * 85 {
            return .closeToLimit
        }
        return .underBudget
    }

    static func evaluate(spent: Double, budget: Double) -> BalanceStatus {
        evaluate(
            spentCents: BudgetMoney.cents(from: spent),
            budgetCents: BudgetMoney.cents(from: budget)
        )
    }

    var color: Color {
        switch self {
        case .underBudget:
            return DesignSystem.Colors.success
        case .closeToLimit:
            return DesignSystem.Colors.warning
        case .overBudget:
            return DesignSystem.Colors.error
        }
    }

    var icon: String {
        switch self {
        case .underBudget:
            return "checkmark.circle.fill"
        case .closeToLimit:
            return "exclamationmark.triangle.fill"
        case .overBudget:
            return "xmark.circle.fill"
        }
    }

    var label: String {
        switch self {
        case .underBudget:
            return "Under budget"
        case .closeToLimit:
            return "Approaching limit"
        case .overBudget:
            return "Over budget"
        }
    }
}

// MARK: - Exact Cent & Locale-Aware Currency Utilities

enum BudgetMoney {
    static let maxAmount: Double = 1_000_000_000_000.0
    static let maxDecimalAmount: Decimal = 1_000_000_000_000
    static let maxCents: Int64 = 100_000_000_000_000

    static var currencyCode: String {
        Locale.current.currency?.identifier ?? "USD"
    }

    static var currencySymbol: String {
        Locale.current.currencySymbol ?? "$"
    }

    static var decimalSeparator: String {
        Locale.current.decimalSeparator ?? "."
    }

    static func cents(from value: Double) -> Int64 {
        guard value.isFinite else { return 0 }
        let limit = Double(maxCents) / 100.0
        let clamped = min(max(value, -limit), limit)
        let scaled = (clamped * 100.0).rounded()
        guard scaled.isFinite else { return 0 }
        return Int64(scaled)
    }

    static func nonNegativeCents(from value: Double) -> Int64 {
        let c = cents(from: value)
        return c > 0 ? c : 0
    }

    static func cents(from decimal: Decimal) -> Int64 {
        guard !decimal.isNaN else { return 0 }
        var scaled = decimal * 100
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        let clamped = min(max(rounded, Decimal(-maxCents)), Decimal(maxCents))
        return NSDecimalNumber(decimal: clamped).int64Value
    }

    static func decimal(fromCents cents: Int64) -> Decimal {
        let normalized = cents == 0 ? 0 : cents
        return Decimal(normalized) / 100
    }

    static func double(fromCents cents: Int64) -> Double {
        let normalized = cents == 0 ? 0 : cents
        return NSDecimalNumber(decimal: Decimal(normalized) / 100).doubleValue
    }

    static func roundToCents(_ decimal: Decimal) -> Decimal {
        BudgetMoney.decimal(fromCents: cents(from: decimal))
    }

    static func roundToCents(_ value: Double) -> Double {
        double(fromCents: cents(from: value))
    }

    static func formatCurrency(cents: Int64) -> String {
        let normalized = cents == 0 ? 0 : cents
        return decimal(fromCents: normalized).formatted(.currency(code: currencyCode))
    }

    static func formatCurrency(_ amount: Double) -> String {
        formatCurrency(cents: cents(from: amount))
    }

    @MainActor
    static func formatCurrencyWithFormatter(cents: Int64) -> String {
        let normalized = cents == 0 ? 0 : cents
        let number = NSDecimalNumber(decimal: decimal(fromCents: normalized))
        return NumberFormatter.currencyFormatter.string(from: number) ?? formatCurrency(cents: normalized)
    }
}

// MARK: - Locale-Aware Currency Input Parsing

enum BudgetFieldParsing {
    static let maxAmount: Double = BudgetMoney.maxAmount
    private static let maxIntegerDigits = 12
    private static let maxFractionDigits = 2

    static var zeroPlaceholder: String {
        "0\(BudgetMoney.decimalSeparator)00"
    }

    /// Accepts both `Locale.current.decimalSeparator` (e.g. `,`) and `.`, handles pasted
    /// formatted currency values (e.g. `$1,234.56` or `1.234,56 €`), normalizes to the
    /// active locale's decimal separator, and caps fractional digits at 2 places.
    static func sanitizeDecimalInput(_ input: String, locale: Locale = .current) -> String {
        let preferredSepChar = (locale.decimalSeparator ?? ".").first ?? "."
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let hasDot = trimmed.contains(".")
        let hasComma = trimmed.contains(",")

        // When both `.` and `,` appear (pasted formatted string like "1,234.56" or "1.234,56"),
        // treat the rightmost separator as the decimal separator and strip the other as grouping.
        var working = trimmed
        if hasDot && hasComma {
            if let lastDot = trimmed.lastIndex(of: "."),
               let lastComma = trimmed.lastIndex(of: ",") {
                let groupingChar: Character = lastDot > lastComma ? "," : "."
                working.removeAll { $0 == groupingChar }
            }
        }

        var result = ""
        var hasDecimal = false
        var intDigits = 0
        var fracDigits = 0

        for ch in working {
            if ch.isASCII && ch.isNumber {
                if hasDecimal {
                    guard fracDigits < maxFractionDigits else { continue }
                    fracDigits += 1
                    result.append(ch)
                } else {
                    guard intDigits < maxIntegerDigits else { continue }
                    intDigits += 1
                    result.append(ch)
                }
            } else if (ch == "." || ch == "," || ch == preferredSepChar) && !hasDecimal {
                hasDecimal = true
                result.append(preferredSepChar)
            }
        }

        return result
    }

    static func isValidAmount(_ value: Double) -> Bool {
        value.isFinite && value >= 0 && value <= maxAmount
    }

    static func parseDecimal(_ input: String, locale: Locale = .current) -> Decimal? {
        let sanitized = sanitizeDecimalInput(input, locale: locale)
        guard !sanitized.isEmpty else { return nil }

        let preferredSep = locale.decimalSeparator ?? "."
        var canonical = preferredSep == "."
            ? sanitized
            : sanitized.replacingOccurrences(of: preferredSep, with: ".")

        if canonical == "." { return nil }
        if canonical.hasPrefix(".") {
            canonical = "0" + canonical
        }
        if canonical.hasSuffix(".") {
            canonical.removeLast()
        }
        guard !canonical.isEmpty else { return nil }

        guard let decimal = Decimal(string: canonical, locale: Locale(identifier: "en_US_POSIX")),
              !decimal.isNaN,
              decimal >= 0,
              decimal <= BudgetMoney.maxDecimalAmount else {
            return nil
        }
        return BudgetMoney.roundToCents(decimal)
    }

    static func parseCents(_ input: String, locale: Locale = .current) -> Int64? {
        guard let decimal = parseDecimal(input, locale: locale) else { return nil }
        return BudgetMoney.cents(from: decimal)
    }

    static func parseDouble(_ input: String, locale: Locale = .current) -> Double? {
        guard let cents = parseCents(input, locale: locale) else { return nil }
        return BudgetMoney.double(fromCents: cents)
    }

    static func displayAmountCents(text: String, committed: Double, locale: Locale = .current) -> Int64 {
        let sanitized = sanitizeDecimalInput(text, locale: locale)
        if sanitized.isEmpty { return 0 }
        if let cents = parseCents(sanitized, locale: locale) {
            return cents
        }
        return BudgetMoney.nonNegativeCents(from: committed)
    }

    static func formatForField(cents: Int64, locale: Locale = .current) -> String {
        guard cents > 0 else { return "" }
        let sep = locale.decimalSeparator ?? "."
        let whole = cents / 100
        let frac = cents % 100
        return String(format: "%lld%@%02lld", whole, sep, frac)
    }

    static func formatForField(_ amount: Double, locale: Locale = .current) -> String {
        formatForField(cents: BudgetMoney.nonNegativeCents(from: amount), locale: locale)
    }
}

// MARK: - Month Period & Timezone-Safe Date Normalization

struct BudgetPeriod: Hashable {
    let year: Int
    let month: Int

    init(date: Date, calendar: Calendar = .current) {
        let comps = calendar.dateComponents([.year, .month], from: date)
        self.year = comps.year ?? 2000
        self.month = comps.month ?? 1
    }

    init(year: Int, month: Int) {
        self.year = year
        self.month = month
    }

    static var current: BudgetPeriod {
        BudgetPeriod(date: Date())
    }

    var isCurrentMonth: Bool {
        self == BudgetPeriod.current
    }

    func startDate(calendar: Calendar = .current) -> Date {
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = 1
        return calendar.date(from: comps) ?? Date()
    }

    func dateInterval(calendar: Calendar = .current) -> DateInterval {
        let start = startDate(calendar: calendar)
        if let interval = calendar.dateInterval(of: .month, for: start) {
            return interval
        }
        let end = calendar.date(byAdding: .month, value: 1, to: start) ?? start.addingTimeInterval(31 * 86400)
        return DateInterval(start: start, end: end)
    }

    func addingMonths(_ delta: Int, calendar: Calendar = .current) -> BudgetPeriod {
        let start = startDate(calendar: calendar)
        let shifted = calendar.date(byAdding: .month, value: delta, to: start) ?? start
        return BudgetPeriod(date: shifted, calendar: calendar)
    }

    /// Default date for a new expense added while viewing this month.
    func defaultExpenseDate(calendar: Calendar = .current) -> Date {
        let base = isCurrentMonth ? Date() : startDate(calendar: calendar)
        return BudgetDateNormalization.localNoon(for: base, calendar: calendar)
    }

    var cacheComponent: String {
        "\(year)-\(month)"
    }
}

enum BudgetDateNormalization {
    /// Normalizes a calendar day to local 12:00:00 so timezone travel does not push
    /// month-boundary expenses into an adjacent month.
    static func localNoon(for date: Date, calendar: Calendar = .current) -> Date {
        var comps = calendar.dateComponents([.year, .month, .day], from: date)
        comps.hour = 12
        comps.minute = 0
        comps.second = 0
        comps.nanosecond = 0
        return calendar.date(from: comps) ?? date
    }
}

enum BudgetDateFormatting {
    @MainActor private static var cachedLocaleID: String = ""
    @MainActor private static var cachedTimeZoneID: String = ""
    @MainActor private static var cachedMonthYearFormatter: DateFormatter?

    @MainActor
    static func monthYearString(for period: BudgetPeriod) -> String {
        let localeID = Locale.current.identifier
        let tzID = TimeZone.current.identifier
        let formatter: DateFormatter
        if let existing = cachedMonthYearFormatter,
           cachedLocaleID == localeID,
           cachedTimeZoneID == tzID {
            formatter = existing
        } else {
            let newFormatter = DateFormatter()
            newFormatter.locale = .current
            newFormatter.calendar = .current
            newFormatter.timeZone = .current
            newFormatter.setLocalizedDateFormatFromTemplate("yMMMM")
            cachedMonthYearFormatter = newFormatter
            cachedLocaleID = localeID
            cachedTimeZoneID = tzID
            formatter = newFormatter
        }
        return formatter.string(from: period.startDate())
    }

    @MainActor
    static func shortDateString(for date: Date) -> String {
        date.formatted(date: .numeric, time: .omitted)
    }
}

// MARK: - Delete Reassignment Target

enum BudgetDeleteReassignTarget: Identifiable {
    case category(BudgetCategory)
    case subcategory(BudgetSubcategory)

    var id: String {
        switch self {
        case .category(let category):
            return "cat-\(category.objectID.uriRepresentation().absoluteString)"
        case .subcategory(let subcategory):
            return "sub-\(subcategory.objectID.uriRepresentation().absoluteString)"
        }
    }

    var displayName: String {
        switch self {
        case .category(let category):
            return category.displayName
        case .subcategory(let subcategory):
            return subcategory.displayName
        }
    }
}

// MARK: - Live Draft Budget Store (Avoids PreferenceKey Keystroke Storms)

/// Holds in-flight text-field edits for subcategory budgets so hero and category
/// totals update live without propagating `PreferenceKey` storms through the root view.
@MainActor
final class BudgetLiveBudgetStore: ObservableObject {
    static let shared = BudgetLiveBudgetStore()

    @Published private(set) var draftCentsBySubcategoryID: [NSManagedObjectID: Int64] = [:]

    private init() {}

    func setDraftCents(_ cents: Int64, for subcategoryID: NSManagedObjectID) {
        if draftCentsBySubcategoryID[subcategoryID] != cents {
            draftCentsBySubcategoryID[subcategoryID] = cents
        }
    }

    func clearDraft(for subcategoryID: NSManagedObjectID) {
        _ = draftCentsBySubcategoryID.removeValue(forKey: subcategoryID)
    }

    func clearAll() {
        if !draftCentsBySubcategoryID.isEmpty {
            draftCentsBySubcategoryID.removeAll(keepingCapacity: true)
        }
    }

    func effectiveBudgetCents(for subcategory: BudgetSubcategory) -> Int64 {
        guard !subcategory.isDeleted else { return 0 }
        if let draft = draftCentsBySubcategoryID[subcategory.objectID] {
            return max(0, draft)
        }
        return BudgetMoney.nonNegativeCents(from: subcategory.budgetAmount)
    }

    func totalBudgetCents(for subcategories: [BudgetSubcategory]) -> Int64 {
        subcategories.reduce(Int64(0)) { total, sub in
            total + effectiveBudgetCents(for: sub)
        }
    }

    /// Commits any in-flight subcategory budget edits directly into Core Data so
    /// amounts are never lost if the app is backgrounded or terminated mid-edit.
    func flushAllDrafts(in context: NSManagedObjectContext) {
        guard !draftCentsBySubcategoryID.isEmpty else { return }
        let pending = draftCentsBySubcategoryID
        let now = Date()
        var didMutate = false

        for (objectID, cents) in pending {
            guard let subcategory = try? context.existingObject(with: objectID) as? BudgetSubcategory,
                  !subcategory.isDeleted,
                  subcategory.managedObjectContext != nil else {
                continue
            }
            let safeCents = max(0, cents)
            let currentCents = BudgetMoney.nonNegativeCents(from: subcategory.budgetAmount)
            if safeCents != currentCents {
                subcategory.budgetAmount = BudgetMoney.double(fromCents: safeCents)
                subcategory.modifiedDate = now
                didMutate = true
            }
        }

        if didMutate {
            if context.inkSlateSave(module: "Budget") {
                draftCentsBySubcategoryID.removeAll(keepingCapacity: true)
            }
        } else {
            draftCentsBySubcategoryID.removeAll(keepingCapacity: true)
        }
    }
}

// MARK: - BudgetManager

final class BudgetManager: ObservableObject {
    static let shared = BudgetManager()

    private let logger = Logger(subsystem: "com.lucas.InkSlateNew", category: "Budget")

    @Published private(set) var cacheRevision: Int = 0
    @Published private(set) var dayOrTimeZoneRevision: Int = 0

    private struct PeriodSummaryCache {
        var spentCentsBySubcategoryID: [NSManagedObjectID: Int64]
        var countBySubcategoryID: [NSManagedObjectID: Int]
    }

    private let cacheLock = NSLock()
    private var periodSummaries: [String: PeriodSummaryCache] = [:]
    private var singleSubcategorySpentCache: [String: Int64] = [:]
    private var monthlyExpensesCache: [String: [BudgetItem]] = [:]
    private var observersInstalled = false
    private var observerTokens: [NSObjectProtocol] = []

    /// Prevents concurrent default seeding or deduplication from racing.
    private var isSeedingDefaults = false
    private var isDeduplicatingBudgetCategories = false
    private let maintenanceLock = NSLock()
    private var hasRunSessionMaintenance = false

    private static let seededSubcategoryCategoriesKey = "budget.seededDefaultSubcategoryCategoryIDs"
    /// Reuses the existing factory-reset-cleared key so Settings Reset cleanly allows re-seeding.
    static let hasCompletedInitialSeedKey = "budget.didEnsureDefaultSubcategories"

    private init() {
        installObservers()
    }

    deinit {
        let center = NotificationCenter.default
        for token in observerTokens {
            center.removeObserver(token)
        }
    }

    // MARK: - Cache Management

    func invalidateTotalSpentCache() {
        cacheLock.lock()
        periodSummaries.removeAll(keepingCapacity: true)
        singleSubcategorySpentCache.removeAll(keepingCapacity: true)
        monthlyExpensesCache.removeAll(keepingCapacity: true)
        cacheLock.unlock()

        if Thread.isMainThread {
            cacheRevision &+= 1
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.cacheRevision &+= 1
            }
        }
    }

    private func notifyDayOrTimeZoneChange() {
        invalidateTotalSpentCache()
        if Thread.isMainThread {
            dayOrTimeZoneRevision &+= 1
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.dayOrTimeZoneRevision &+= 1
            }
        }
    }

    private func installObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default

        observerTokens.append(
            center.addObserver(
                forName: .NSManagedObjectContextDidSave,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let self else { return }
                if Self.saveNotificationAffectsBudgetSpending(notification) {
                    self.invalidateTotalSpentCache()
                }
            }
        )

        observerTokens.append(
            center.addObserver(
                forName: .cloudKitDataRefreshed,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.invalidateTotalSpentCache()
            }
        )

        observerTokens.append(
            center.addObserver(
                forName: .NSSystemTimeZoneDidChange,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.notifyDayOrTimeZoneChange()
            }
        )

        observerTokens.append(
            center.addObserver(
                forName: .NSCalendarDayChanged,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.notifyDayOrTimeZoneChange()
            }
        )

        observerTokens.append(
            center.addObserver(
                forName: NSLocale.currentLocaleDidChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.invalidateTotalSpentCache()
            }
        )
    }

    /// PERF-02 / PERF-03: Only invalidate spending caches when a `BudgetItem` changes,
    /// or when a `BudgetSubcategory`/`BudgetCategory` is deleted (cascade-deleting items),
    /// ignoring saves from unrelated modules (Notes, Recipes, Journal, etc.).
    static func saveNotificationAffectsBudgetSpending(_ notification: Notification) -> Bool {
        guard let userInfo = notification.userInfo else { return false }
        if userInfo[NSInvalidatedAllObjectsKey] != nil {
            return true
        }

        let itemMutationKeys = [
            NSInsertedObjectsKey,
            NSUpdatedObjectsKey,
            NSDeletedObjectsKey,
            NSInvalidatedObjectsKey
        ]
        for key in itemMutationKeys {
            if let objects = userInfo[key] as? Set<NSManagedObject>,
               objects.contains(where: { $0 is BudgetItem }) {
                return true
            }
        }

        if let deleted = userInfo[NSDeletedObjectsKey] as? Set<NSManagedObject>,
           deleted.contains(where: { $0 is BudgetSubcategory || $0 is BudgetCategory }) {
            return true
        }

        return false
    }

    /// True when a Core Data save touched any `BudgetCategory` or `BudgetSubcategory` structure.
    static func saveNotificationAffectsBudgetStructure(_ notification: Notification) -> Bool {
        guard let userInfo = notification.userInfo else { return false }
        if userInfo[NSInvalidatedAllObjectsKey] != nil {
            return true
        }
        let keys = [
            NSInsertedObjectsKey,
            NSUpdatedObjectsKey,
            NSDeletedObjectsKey,
            NSInvalidatedObjectsKey
        ]
        for key in keys {
            if let objects = userInfo[key] as? Set<NSManagedObject>,
               objects.contains(where: { $0 is BudgetCategory || $0 is BudgetSubcategory }) {
                return true
            }
        }
        return false
    }

    private static func periodCacheKey(for period: BudgetPeriod, calendar: Calendar = .current) -> String {
        "\(calendar.identifier)|\(calendar.timeZone.identifier)|\(period.cacheComponent)"
    }

    private static func cacheKey(
        for subcategoryID: NSManagedObjectID,
        in period: BudgetPeriod,
        calendar: Calendar = .current
    ) -> String {
        "\(subcategoryID.uriRepresentation().absoluteString)|\(calendar.identifier)|\(calendar.timeZone.identifier)|\(period.cacheComponent)"
    }

    // MARK: - Canonical Normalization & Deterministic IDs

    static func normalizedNameKey(_ raw: String?) -> String {
        (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func deterministicUUID(namespace: String, canonicalKey: String) -> UUID {
        let input = "\(namespace)|\(normalizedNameKey(canonicalKey))"
        let digest = SHA256.hash(data: Data(input.utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let tuple: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: tuple)
    }

    // MARK: - Period Predicate (Single Source of Truth for Spent + Displayed Expense List)

    static func expensePredicate(
        for period: BudgetPeriod,
        subcategory: BudgetSubcategory? = nil,
        calendar: Calendar = .current
    ) -> NSPredicate {
        let interval = period.dateInterval(calendar: calendar)
        let datePredicate: NSPredicate
        if period.isCurrentMonth {
            datePredicate = NSPredicate(
                format: "(date >= %@ AND date < %@) OR date == nil",
                interval.start as NSDate,
                interval.end as NSDate
            )
        } else {
            datePredicate = NSPredicate(
                format: "date >= %@ AND date < %@",
                interval.start as NSDate,
                interval.end as NSDate
            )
        }

        let notIncome = NSPredicate(format: "isIncome == NO OR isIncome == nil")
        var predicates: [NSPredicate] = [datePredicate, notIncome]
        if let subcategory {
            predicates.append(NSPredicate(format: "subcategory == %@", subcategory))
        } else {
            predicates.append(NSPredicate(format: "subcategory != nil"))
        }
        return NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
    }

    // MARK: - Duplicate Detection (PERF-08: count(for:) + Case-Insensitive & Trimmed)

    func isDuplicateCategoryName(
        _ name: String,
        excluding objectID: NSManagedObjectID? = nil,
        in context: NSManagedObjectContext
    ) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let request: NSFetchRequest<BudgetCategory> = BudgetCategory.fetchRequest()
        if let objectID {
            request.predicate = NSPredicate(format: "name ==[c] %@ AND self != %@", trimmed, objectID)
        } else {
            request.predicate = NSPredicate(format: "name ==[c] %@", trimmed)
        }
        if ((try? context.count(for: request)) ?? 0) > 0 {
            return true
        }

        // Catch any legacy categories with stray leading/trailing whitespace without faulting whole entities.
        let dictRequest = NSFetchRequest<NSDictionary>(entityName: "BudgetCategory")
        dictRequest.resultType = .dictionaryResultType
        dictRequest.propertiesToFetch = ["name"]
        if let objectID {
            dictRequest.predicate = NSPredicate(format: "name CONTAINS[c] %@ AND self != %@", trimmed, objectID)
        } else {
            dictRequest.predicate = NSPredicate(format: "name CONTAINS[c] %@", trimmed)
        }
        let targetKey = Self.normalizedNameKey(trimmed)
        let rows = (try? context.fetch(dictRequest)) ?? []
        return rows.contains { Self.normalizedNameKey($0["name"] as? String) == targetKey }
    }

    func isDuplicateSubcategoryName(
        _ name: String,
        in category: BudgetCategory,
        excluding objectID: NSManagedObjectID? = nil,
        context: NSManagedObjectContext
    ) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let request: NSFetchRequest<BudgetSubcategory> = BudgetSubcategory.fetchRequest()
        if let objectID {
            request.predicate = NSPredicate(
                format: "category == %@ AND name ==[c] %@ AND self != %@",
                category,
                trimmed,
                objectID
            )
        } else {
            request.predicate = NSPredicate(
                format: "category == %@ AND name ==[c] %@",
                category,
                trimmed
            )
        }
        if ((try? context.count(for: request)) ?? 0) > 0 {
            return true
        }

        let dictRequest = NSFetchRequest<NSDictionary>(entityName: "BudgetSubcategory")
        dictRequest.resultType = .dictionaryResultType
        dictRequest.propertiesToFetch = ["name"]
        if let objectID {
            dictRequest.predicate = NSPredicate(
                format: "category == %@ AND name CONTAINS[c] %@ AND self != %@",
                category,
                trimmed,
                objectID
            )
        } else {
            dictRequest.predicate = NSPredicate(
                format: "category == %@ AND name CONTAINS[c] %@",
                category,
                trimmed
            )
        }
        let targetKey = Self.normalizedNameKey(trimmed)
        let rows = (try? context.fetch(dictRequest)) ?? []
        return rows.contains { Self.normalizedNameKey($0["name"] as? String) == targetKey }
    }

    // MARK: - Counts (SQLite count(for:) without Faulting Relationships)

    func subcategoryCount(for category: BudgetCategory, in context: NSManagedObjectContext) -> Int {
        guard !category.isDeleted else { return 0 }
        let request: NSFetchRequest<BudgetSubcategory> = BudgetSubcategory.fetchRequest()
        request.predicate = NSPredicate(format: "category == %@", category)
        return (try? context.count(for: request)) ?? 0
    }

    func expenseItemCount(for category: BudgetCategory, in context: NSManagedObjectContext) -> Int {
        guard !category.isDeleted else { return 0 }
        let request: NSFetchRequest<BudgetItem> = BudgetItem.fetchRequest()
        request.predicate = NSPredicate(
            format: "subcategory.category == %@ AND (isIncome == NO OR isIncome == nil)",
            category
        )
        return (try? context.count(for: request)) ?? 0
    }

    func expenseItemCount(for subcategory: BudgetSubcategory, in context: NSManagedObjectContext) -> Int {
        guard !subcategory.isDeleted else { return 0 }
        let request: NSFetchRequest<BudgetItem> = BudgetItem.fetchRequest()
        request.predicate = NSPredicate(
            format: "subcategory == %@ AND (isIncome == NO OR isIncome == nil)",
            subcategory
        )
        return (try? context.count(for: request)) ?? 0
    }

    func hasAlternativeSubcategory(
        excluding target: BudgetDeleteReassignTarget,
        in context: NSManagedObjectContext
    ) -> Bool {
        let request: NSFetchRequest<BudgetSubcategory> = BudgetSubcategory.fetchRequest()
        switch target {
        case .category(let category):
            request.predicate = NSPredicate(format: "category != nil AND category != %@", category)
        case .subcategory(let subcategory):
            request.predicate = NSPredicate(format: "category != nil AND self != %@", subcategory)
        }
        return ((try? context.count(for: request)) ?? 0) > 0
    }

    // MARK: - Category & Subcategory Management

    func nextSubcategorySortOrder(for category: BudgetCategory) -> Int16 {
        let siblings = (category.subcategories as? Set<BudgetSubcategory>) ?? []
        let maxOrder = siblings.filter { !$0.isDeleted }.map(\.sortOrder).max()
        guard let maxOrder else { return 0 }
        return maxOrder < Int16.max ? maxOrder + 1 : Int16.max
    }

    @MainActor
    @discardableResult
    func createCategory(
        name: String,
        icon: String,
        color: String,
        initialBudgetCents: Int64 = 0,
        createDefaultSubcategory: Bool = true,
        with context: NSManagedObjectContext
    ) -> BudgetCategory? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let now = Date()
        let category = BudgetCategory(context: context)
        category.id = UUID()
        category.name = trimmed
        category.icon = icon
        category.color = color
        category.sortOrder = getNextCategorySortOrder(for: context)
        category.createdDate = now
        category.modifiedDate = now

        var createdSubcategory: BudgetSubcategory?
        if createDefaultSubcategory {
            let sub = BudgetSubcategory(context: context)
            sub.id = UUID()
            sub.name = "General"
            sub.icon = icon
            sub.budgetAmount = BudgetMoney.double(fromCents: max(0, initialBudgetCents))
            sub.sortOrder = 0
            sub.createdDate = now
            sub.modifiedDate = now
            sub.category = category
            createdSubcategory = sub
        }

        if context.inkSlateSave(module: "Budget") {
            UserDefaults.standard.set(true, forKey: Self.hasCompletedInitialSeedKey)
            invalidateTotalSpentCache()
            return category
        } else {
            if let createdSubcategory, !createdSubcategory.isDeleted {
                context.delete(createdSubcategory)
            }
            if !category.isDeleted {
                context.delete(category)
            }
            return nil
        }
    }

    @MainActor
    @discardableResult
    func createSubcategory(
        name: String,
        category: BudgetCategory,
        icon: String? = nil,
        budgetAmountCents: Int64 = 0,
        with context: NSManagedObjectContext,
        save: Bool = true
    ) -> BudgetSubcategory? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let targetKey = Self.normalizedNameKey(trimmed)
        if let existing = (category.subcategories as? Set<BudgetSubcategory>)?.first(where: {
            !$0.isDeleted && Self.normalizedNameKey($0.name) == targetKey
        }) {
            // Never silently overwrite an existing subcategory's budget amount.
            return existing
        }

        // Compute sort order BEFORE attaching to `category` so empty categories start at 0.
        let nextOrder = nextSubcategorySortOrder(for: category)
        let now = Date()

        let subcategory = BudgetSubcategory(context: context)
        subcategory.id = UUID()
        subcategory.name = trimmed
        subcategory.icon = (icon?.isEmpty == false) ? icon : (category.icon ?? "tag")
        subcategory.budgetAmount = BudgetMoney.double(fromCents: max(0, budgetAmountCents))
        subcategory.sortOrder = nextOrder
        subcategory.createdDate = now
        subcategory.modifiedDate = now
        subcategory.category = category

        if save {
            if context.inkSlateSave(module: "Budget") {
                invalidateTotalSpentCache()
                return subcategory
            } else {
                if !subcategory.isDeleted {
                    context.delete(subcategory)
                }
                return nil
            }
        }
        return subcategory
    }

    @MainActor
    @discardableResult
    func deleteCategory(_ category: BudgetCategory, with context: NSManagedObjectContext) -> Bool {
        let hadOtherChanges = context.hasChanges
        context.delete(category)
        if context.inkSlateSave(module: "Budget") {
            invalidateTotalSpentCache()
            return true
        } else {
            if !hadOtherChanges {
                context.rollback()
            }
            return false
        }
    }

    @MainActor
    @discardableResult
    func deleteSubcategory(_ subcategory: BudgetSubcategory, with context: NSManagedObjectContext) -> Bool {
        let hadOtherChanges = context.hasChanges
        context.delete(subcategory)
        if context.inkSlateSave(module: "Budget") {
            invalidateTotalSpentCache()
            return true
        } else {
            if !hadOtherChanges {
                context.rollback()
            }
            return false
        }
    }

    /// Reassigns all expenses belonging to `target` into `destination`, then deletes `target` in one save.
    @MainActor
    @discardableResult
    func reassignExpensesAndDelete(
        target: BudgetDeleteReassignTarget,
        to destination: BudgetSubcategory,
        with context: NSManagedObjectContext
    ) -> Bool {
        let itemRequest: NSFetchRequest<BudgetItem> = BudgetItem.fetchRequest()
        itemRequest.fetchBatchSize = 50
        switch target {
        case .category(let category):
            guard destination.category?.objectID != category.objectID else { return false }
            itemRequest.predicate = NSPredicate(format: "subcategory.category == %@", category)
        case .subcategory(let subcategory):
            guard destination.objectID != subcategory.objectID else { return false }
            itemRequest.predicate = NSPredicate(format: "subcategory == %@", subcategory)
        }

        let items = (try? context.fetch(itemRequest)) ?? []
        let previousAssignments: [(BudgetItem, BudgetSubcategory?, Date?)] = items.map {
            ($0, $0.subcategory, $0.modifiedDate)
        }

        let now = Date()
        for item in items {
            item.subcategory = destination
            item.modifiedDate = now
        }

        switch target {
        case .category(let category):
            context.delete(category)
        case .subcategory(let subcategory):
            context.delete(subcategory)
        }

        if context.inkSlateSave(module: "Budget") {
            invalidateTotalSpentCache()
            return true
        } else {
            for (item, oldSub, oldMod) in previousAssignments {
                item.subcategory = oldSub
                item.modifiedDate = oldMod
            }
            return false
        }
    }

    // MARK: - Budget Item Management

    /// Creates and persists a new expense item ONLY when the user commits Save (no ghost drafts).
    /// Normalizes the expense date to local noon (`12:00`) so timezone travel never shifts month boundaries.
    @MainActor
    @discardableResult
    func createExpense(
        name: String,
        amountCents: Int64,
        date: Date,
        notes: String,
        subcategory: BudgetSubcategory,
        with context: NSManagedObjectContext
    ) -> BudgetItem? {
        let now = Date()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)

        let item = BudgetItem(context: context)
        item.id = UUID()
        item.name = trimmed.isEmpty ? "Untitled Item" : trimmed
        item.amount = BudgetMoney.double(fromCents: max(0, amountCents))
        item.date = BudgetDateNormalization.localNoon(for: date)
        item.notes = notes
        item.isIncome = false
        item.createdDate = now
        item.modifiedDate = now
        item.subcategory = subcategory

        if context.inkSlateSave(module: "Budget") {
            invalidateTotalSpentCache()
            return item
        } else {
            if !item.isDeleted {
                context.delete(item)
            }
            return nil
        }
    }

    @MainActor
    @discardableResult
    func updateExpense(
        _ item: BudgetItem,
        name: String,
        amountCents: Int64,
        date: Date,
        notes: String,
        subcategory: BudgetSubcategory?,
        with context: NSManagedObjectContext
    ) -> Bool {
        let previousName = item.name
        let previousAmount = item.amount
        let previousDate = item.date
        let previousNotes = item.notes
        let previousSubcategory = item.subcategory
        let previousModifiedDate = item.modifiedDate

        if item.isIncome {
            item.name = "Monthly Income"
            item.date = Date()
        } else {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            item.name = trimmed.isEmpty ? "Untitled Item" : trimmed
            item.date = BudgetDateNormalization.localNoon(for: date)
            if let subcategory {
                item.subcategory = subcategory
            }
        }
        item.amount = BudgetMoney.double(fromCents: max(0, amountCents))
        item.notes = notes
        item.modifiedDate = Date()

        if context.inkSlateSave(module: "Budget") {
            invalidateTotalSpentCache()
            return true
        } else {
            item.name = previousName
            item.amount = previousAmount
            item.date = previousDate
            item.notes = previousNotes
            item.subcategory = previousSubcategory
            item.modifiedDate = previousModifiedDate
            return false
        }
    }

    @MainActor
    @discardableResult
    func saveMonthlyIncome(
        amountCents: Int64,
        existingIncomeItems: [BudgetItem],
        with context: NSManagedObjectContext
    ) -> Bool {
        let now = Date()
        let safeAmount = BudgetMoney.double(fromCents: max(0, amountCents))

        // Sort newest modifiedDate first so the most recent income entry wins.
        let sorted = existingIncomeItems
            .filter { !$0.isDeleted }
            .sorted {
                let d0 = $0.modifiedDate ?? $0.date ?? .distantPast
                let d1 = $1.modifiedDate ?? $1.date ?? .distantPast
                return d0 > d1
            }

        if sorted.count > 1 {
            for duplicate in sorted.dropFirst() {
                context.delete(duplicate)
            }
        }

        if let existing = sorted.first {
            existing.amount = safeAmount
            existing.date = now
            existing.modifiedDate = now
            existing.isIncome = true
            existing.name = "Monthly Income"
        } else {
            let incomeItem = BudgetItem(context: context)
            incomeItem.id = UUID()
            incomeItem.name = "Monthly Income"
            incomeItem.amount = safeAmount
            incomeItem.date = now
            incomeItem.createdDate = now
            incomeItem.modifiedDate = now
            incomeItem.isIncome = true
        }

        return context.inkSlateSave(module: "Budget")
    }

    @MainActor
    @discardableResult
    func saveBudgetItem(_ item: BudgetItem, with context: NSManagedObjectContext) -> Bool {
        item.modifiedDate = Date()
        if context.inkSlateSave(module: "Budget") {
            invalidateTotalSpentCache()
            return true
        }
        return false
    }

    @MainActor
    @discardableResult
    func deleteBudgetItem(_ item: BudgetItem, with context: NSManagedObjectContext) -> Bool {
        let hadOtherChanges = context.hasChanges
        context.delete(item)
        if context.inkSlateSave(module: "Budget") {
            invalidateTotalSpentCache()
            return true
        } else {
            if !hadOtherChanges {
                context.rollback()
            }
            return false
        }
    }

    // MARK: - Spending & Budget Calculations (PERF-01: Zero Relationship Faulting + Exact Cent Math)

    /// Executes one batched SQLite `GROUP BY subcategory` aggregate fetch for the entire period
    /// (getting both sum and count per subcategory without faulting `BudgetItem` rows into RAM).
    private func periodSummary(
        for period: BudgetPeriod,
        in context: NSManagedObjectContext,
        calendar: Calendar = .current
    ) -> PeriodSummaryCache {
        let pKey = Self.periodCacheKey(for: period, calendar: calendar)

        cacheLock.lock()
        if let cached = periodSummaries[pKey] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        var spentBySub: [NSManagedObjectID: Int64] = [:]
        var countBySub: [NSManagedObjectID: Int] = [:]

        context.performAndWait {
            let request = NSFetchRequest<NSDictionary>(entityName: "BudgetItem")
            request.resultType = .dictionaryResultType
            request.predicate = Self.expensePredicate(for: period, subcategory: nil, calendar: calendar)

            let sumDescription = NSExpressionDescription()
            sumDescription.name = "total"
            sumDescription.expression = NSExpression(
                forFunction: "sum:",
                arguments: [NSExpression(forKeyPath: "amount")]
            )
            sumDescription.expressionResultType = .doubleAttributeType

            let countDescription = NSExpressionDescription()
            countDescription.name = "itemCount"
            countDescription.expression = NSExpression(
                forFunction: "count:",
                arguments: [NSExpression(forKeyPath: "subcategory")]
            )
            countDescription.expressionResultType = .integer64AttributeType

            request.propertiesToFetch = ["subcategory", sumDescription, countDescription]
            request.propertiesToGroupBy = ["subcategory"]

            do {
                let results = try context.fetch(request)
                for row in results {
                    let subID: NSManagedObjectID?
                    if let oid = row["subcategory"] as? NSManagedObjectID {
                        subID = oid
                    } else if let sub = row["subcategory"] as? BudgetSubcategory {
                        subID = sub.objectID
                    } else {
                        subID = nil
                    }
                    guard let subID else { continue }
                    let rawTotal = (row["total"] as? NSNumber)?.doubleValue ?? (row["total"] as? Double) ?? 0.0
                    let safeCents = rawTotal.isFinite ? BudgetMoney.nonNegativeCents(from: rawTotal) : 0
                    let count = (row["itemCount"] as? NSNumber)?.intValue ?? 0
                    spentBySub[subID] = safeCents
                    countBySub[subID] = count
                }
            } catch {
                // Fallback for stores that don't support relationship GROUP BY (e.g. certain in-memory configs)
                let fallbackRequest: NSFetchRequest<BudgetItem> = BudgetItem.fetchRequest()
                fallbackRequest.predicate = Self.expensePredicate(for: period, subcategory: nil, calendar: calendar)
                fallbackRequest.fetchBatchSize = 50
                if let items = try? context.fetch(fallbackRequest) {
                    for item in items where !item.isDeleted {
                        guard let subID = item.subcategory?.objectID else { continue }
                        let itemCents = item.amount.isFinite ? BudgetMoney.nonNegativeCents(from: item.amount) : 0
                        spentBySub[subID, default: 0] += itemCents
                        countBySub[subID, default: 0] += 1
                    }
                }
            }
        }

        let summary = PeriodSummaryCache(
            spentCentsBySubcategoryID: spentBySub,
            countBySubcategoryID: countBySub
        )
        cacheLock.lock()
        periodSummaries[pKey] = summary
        cacheLock.unlock()
        return summary
    }

    func calculateTotalSpentCents(for subcategory: BudgetSubcategory, in period: BudgetPeriod) -> Int64 {
        guard !subcategory.isDeleted, let context = subcategory.managedObjectContext else { return 0 }
        let calendar = Calendar.current

        if !subcategory.objectID.isTemporaryID {
            let summary = periodSummary(for: period, in: context, calendar: calendar)
            return summary.spentCentsBySubcategoryID[subcategory.objectID] ?? 0
        }

        // Unsaved/temporary subcategory fallback using direct NSExpressionDescription sum without faulting `items`.
        let key = Self.cacheKey(for: subcategory.objectID, in: period, calendar: calendar)
        cacheLock.lock()
        if let cached = singleSubcategorySpentCache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        var totalCents: Int64 = 0
        context.performAndWait {
            if subcategory.isDeleted {
                totalCents = 0
                return
            }
            let request = NSFetchRequest<NSDictionary>(entityName: "BudgetItem")
            request.resultType = .dictionaryResultType
            request.predicate = Self.expensePredicate(for: period, subcategory: subcategory, calendar: calendar)

            let sumDescription = NSExpressionDescription()
            sumDescription.name = "total"
            sumDescription.expression = NSExpression(
                forFunction: "sum:",
                arguments: [NSExpression(forKeyPath: "amount")]
            )
            sumDescription.expressionResultType = .doubleAttributeType
            request.propertiesToFetch = [sumDescription]

            if let results = try? context.fetch(request),
               let total = results.first?["total"] as? Double,
               total.isFinite {
                totalCents = BudgetMoney.nonNegativeCents(from: total)
            }
        }

        cacheLock.lock()
        singleSubcategorySpentCache[key] = totalCents
        cacheLock.unlock()
        return totalCents
    }

    func calculateTotalSpent(for subcategory: BudgetSubcategory, in period: BudgetPeriod) -> Double {
        BudgetMoney.double(fromCents: calculateTotalSpentCents(for: subcategory, in: period))
    }

    func calculateTotalSpent(for subcategory: BudgetSubcategory, in period: Date) -> Double {
        calculateTotalSpent(for: subcategory, in: BudgetPeriod(date: period))
    }

    func expenseCount(for subcategory: BudgetSubcategory, in period: BudgetPeriod) -> Int {
        guard !subcategory.isDeleted,
              !subcategory.objectID.isTemporaryID,
              let context = subcategory.managedObjectContext else { return 0 }
        let summary = periodSummary(for: period, in: context)
        return summary.countBySubcategoryID[subcategory.objectID] ?? 0
    }

    /// Total spent across all visible subcategories in `period` (summed in exact `Int64` cents).
    func totalSpentCents(for subcategories: [BudgetSubcategory], in period: BudgetPeriod) -> Int64 {
        guard let context = subcategories.first(where: { !$0.isDeleted && $0.managedObjectContext != nil })?.managedObjectContext else {
            return 0
        }
        let summary = periodSummary(for: period, in: context)
        var total: Int64 = 0
        for sub in subcategories where !sub.isDeleted {
            total += summary.spentCentsBySubcategoryID[sub.objectID] ?? 0
        }
        return total
    }

    /// Scoped monthly fetch for an expanded subcategory row — NEVER faults all-time history!
    func expenses(for subcategory: BudgetSubcategory, in period: BudgetPeriod) -> [BudgetItem] {
        guard !subcategory.isDeleted, let context = subcategory.managedObjectContext else { return [] }
        let calendar = Calendar.current
        let key = Self.cacheKey(for: subcategory.objectID, in: period, calendar: calendar)

        cacheLock.lock()
        if let cached = monthlyExpensesCache[key] {
            cacheLock.unlock()
            return cached.filter { !$0.isDeleted && $0.managedObjectContext != nil }
        }
        cacheLock.unlock()

        var fetched: [BudgetItem] = []
        context.performAndWait {
            let request: NSFetchRequest<BudgetItem> = BudgetItem.fetchRequest()
            request.predicate = Self.expensePredicate(for: period, subcategory: subcategory, calendar: calendar)
            request.sortDescriptors = [
                NSSortDescriptor(keyPath: \BudgetItem.date, ascending: false),
                NSSortDescriptor(keyPath: \BudgetItem.createdDate, ascending: false)
            ]
            request.fetchBatchSize = 50
            fetched = ((try? context.fetch(request)) ?? []).filter {
                !$0.isDeleted && !$0.objectID.isTemporaryID
            }
        }

        cacheLock.lock()
        monthlyExpensesCache[key] = fetched
        cacheLock.unlock()
        return fetched
    }

    func calculateTotalBudgetCents(for subcategory: BudgetSubcategory) -> Int64 {
        guard !subcategory.isDeleted else { return 0 }
        return BudgetMoney.nonNegativeCents(from: subcategory.budgetAmount)
    }

    func calculateTotalBudgetCents(for category: BudgetCategory) -> Int64 {
        guard let subs = category.subcategories as? Set<BudgetSubcategory> else { return 0 }
        return subs.reduce(Int64(0)) { total, sub in
            total + calculateTotalBudgetCents(for: sub)
        }
    }

    // MARK: - Default Categories & Batched Single-Save Seeding (CRIT-08 & PERF-06)

    /// Seeds all default categories AND their factory subcategories in ONE single Core Data save,
    /// using deterministic UUIDs derived from canonical names so concurrent offline devices converge.
    /// Does not resurrect previously deleted subcategories on already-existing categories.
    @MainActor
    @discardableResult
    func seedDefaultBudgetIfEmpty(with context: NSManagedObjectContext, force: Bool = false) -> Bool {
        guard !isSeedingDefaults else { return false }
        isSeedingDefaults = true
        defer { isSeedingDefaults = false }

        if !force && UserDefaults.standard.bool(forKey: Self.hasCompletedInitialSeedKey) {
            return false
        }

        let countRequest: NSFetchRequest<BudgetCategory> = BudgetCategory.fetchRequest()
        let existingCount = (try? context.count(for: countRequest)) ?? 0
        guard force || existingCount == 0 else {
            UserDefaults.standard.set(true, forKey: Self.hasCompletedInitialSeedKey)
            return false
        }

        let existingCategories = (try? context.fetch(BudgetCategory.fetchRequest())) ?? []
        let existingKeys = Set(existingCategories.map { Self.normalizedNameKey($0.name) })
        let now = Date()

        var didCreateAny = false
        for (catIndex, spec) in BudgetDefaultSubcategories.defaultCategories.enumerated() {
            let key = Self.normalizedNameKey(spec.name)
            guard !existingKeys.contains(key) else { continue }

            let category = BudgetCategory(context: context)
            category.id = Self.deterministicUUID(namespace: "InkSlate.BudgetCategory", canonicalKey: spec.name)
            category.name = spec.name
            category.icon = spec.icon
            category.color = spec.color
            category.sortOrder = Int16(catIndex)
            category.createdDate = now
            category.modifiedDate = now

            for (subIndex, subSpec) in spec.subcategories.enumerated() {
                let sub = BudgetSubcategory(context: context)
                sub.id = Self.deterministicUUID(
                    namespace: "InkSlate.BudgetSubcategory",
                    canonicalKey: "\(spec.name)|\(subSpec.name)"
                )
                sub.name = subSpec.name
                sub.icon = subSpec.icon
                sub.budgetAmount = 0.0
                sub.sortOrder = Int16(subIndex)
                sub.createdDate = now
                sub.modifiedDate = now
                sub.category = category
            }
            didCreateAny = true
        }

        guard didCreateAny else {
            UserDefaults.standard.set(true, forKey: Self.hasCompletedInitialSeedKey)
            return false
        }

        if context.inkSlateSave(module: "Budget") {
            UserDefaults.standard.set(true, forKey: Self.hasCompletedInitialSeedKey)
            invalidateTotalSpentCache()
            return true
        }
        return false
    }

    // MARK: - Deduplication (CRIT-08: Case-Insensitive & Trimmed, Newest modifiedDate Wins)

    @MainActor
    func deduplicateBudgetCategories(with context: NSManagedObjectContext) {
        guard !isDeduplicatingBudgetCategories else { return }
        isDeduplicatingBudgetCategories = true
        defer { isDeduplicatingBudgetCategories = false }

        if deduplicateBudgetCategoriesInternal(in: context) {
            if context.inkSlateSave(module: "Budget") {
                invalidateTotalSpentCache()
            }
        }
    }

    /// Must be called on `context`'s queue. Does not save; returns `true` if mutations were made.
    private func deduplicateBudgetCategoriesInternal(in context: NSManagedObjectContext) -> Bool {
        let request: NSFetchRequest<BudgetCategory> = BudgetCategory.fetchRequest()
        request.fetchBatchSize = 50
        let categories = (try? context.fetch(request)) ?? []
        guard !categories.isEmpty else { return false }

        var grouped: [String: [BudgetCategory]] = [:]
        for category in categories where !category.isDeleted {
            let key = Self.normalizedNameKey(category.name)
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

            if deduplicateSubcategories(in: keeper, context: context) {
                didChange = true
            }
        }

        for category in categories where !category.isDeleted {
            if deduplicateSubcategories(in: category, context: context) {
                didChange = true
            }
        }

        return didChange
    }

    private func mergeBudgetCategory(
        from dupe: BudgetCategory,
        into keeper: BudgetCategory,
        context: NSManagedObjectContext
    ) {
        let dupeSubs = (dupe.subcategories as? Set<BudgetSubcategory>) ?? []
        let keeperSubs = (keeper.subcategories as? Set<BudgetSubcategory>) ?? []
        var keeperByKey: [String: BudgetSubcategory] = [:]
        for sub in keeperSubs where !sub.isDeleted {
            let key = Self.normalizedNameKey(sub.name)
            guard !key.isEmpty else { continue }
            keeperByKey[key] = sub
        }

        let now = Date()
        for sub in dupeSubs where !sub.isDeleted {
            let key = Self.normalizedNameKey(sub.name)
            if !key.isEmpty, let existing = keeperByKey[key] {
                mergeBudgetSubcategory(from: sub, into: existing)
                context.delete(sub)
            } else {
                sub.category = keeper
                sub.modifiedDate = now
                if !key.isEmpty {
                    keeperByKey[key] = sub
                }
            }
        }
        keeper.modifiedDate = now
    }

    private func deduplicateSubcategories(
        in category: BudgetCategory,
        context: NSManagedObjectContext
    ) -> Bool {
        let subs = ((category.subcategories as? Set<BudgetSubcategory>) ?? []).filter { !$0.isDeleted }
        guard subs.count > 1 else { return false }

        var grouped: [String: [BudgetSubcategory]] = [:]
        for sub in subs {
            let key = Self.normalizedNameKey(sub.name)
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
                context.delete(dupe)
                didChange = true
            }
        }
        return didChange
    }

    private func mergeBudgetSubcategory(from dupe: BudgetSubcategory, into keeper: BudgetSubcategory) {
        let now = Date()
        if let items = dupe.items as? Set<BudgetItem> {
            for item in items where !item.isDeleted {
                item.subcategory = keeper
                item.modifiedDate = now
            }
        }

        // Merge budget using newest `modifiedDate` so intentional budget reductions are preserved,
        // while ignoring an untouched `$0` fresh seed colliding with a user-configured budget.
        let keeperCents = BudgetMoney.nonNegativeCents(from: keeper.budgetAmount)
        let dupeCents = BudgetMoney.nonNegativeCents(from: dupe.budgetAmount)
        let keeperDate = keeper.modifiedDate ?? keeper.createdDate ?? .distantPast
        let dupeDate = dupe.modifiedDate ?? dupe.createdDate ?? .distantPast

        let dupeLooksLikeFreshZeroSeed: Bool = {
            guard dupeCents == 0 else { return false }
            guard let created = dupe.createdDate, let modified = dupe.modifiedDate else { return true }
            return abs(modified.timeIntervalSince(created)) <= 1.0
        }()

        let keeperLooksLikeFreshZeroSeed: Bool = {
            guard keeperCents == 0 else { return false }
            guard let created = keeper.createdDate, let modified = keeper.modifiedDate else { return true }
            return abs(modified.timeIntervalSince(created)) <= 1.0
        }()

        if keeperLooksLikeFreshZeroSeed && dupeCents > 0 {
            keeper.budgetAmount = BudgetMoney.double(fromCents: dupeCents)
        } else if dupeDate > keeperDate && !(dupeLooksLikeFreshZeroSeed && keeperCents > 0) {
            keeper.budgetAmount = BudgetMoney.double(fromCents: dupeCents)
        }

        if (keeper.icon ?? "").isEmpty, let dupeIcon = dupe.icon, !dupeIcon.isEmpty {
            keeper.icon = dupeIcon
        }
        keeper.modifiedDate = max(keeperDate, dupeDate)
    }

    // MARK: - Safe Background Maintenance & Orphan Recovery (CRIT-07 & PERF-04)

    /// Runs once per app session on a background context with tight predicates so
    /// Budget never blocks the main thread or destroys expenses on orphaned subcategories.
    func runSessionMaintenanceIfNeeded(onComplete: (() -> Void)? = nil) {
        maintenanceLock.lock()
        guard !hasRunSessionMaintenance else {
            maintenanceLock.unlock()
            return
        }
        hasRunSessionMaintenance = true
        maintenanceLock.unlock()

        let bgContext = PersistenceController.shared.backgroundContext()
        bgContext.perform { [weak self] in
            guard let self else { return }
            let repaired = self.repairOrphanBudgetSubcategoriesInternal(in: bgContext)
            let deduped = self.deduplicateBudgetCategoriesInternal(in: bgContext)
            if (repaired || deduped) && bgContext.hasChanges {
                for object in bgContext.insertedObjects {
                    object.ensureCloudKitMetadata()
                }
                for object in bgContext.updatedObjects {
                    object.stampModifiedDateIfContentChanged()
                }
                do {
                    try bgContext.save()
                    SyncPing.send()
                    self.invalidateTotalSpentCache()
                } catch {
                    self.logger.error("Budget background maintenance failed: \(error.localizedDescription)")
                }
            }
            if let onComplete {
                DispatchQueue.main.async {
                    onComplete()
                }
            }
        }
    }

    /// Safely repairs orphaned subcategories and missing metadata using tight predicates.
    /// - NEVER hard-deletes orphan subcategories that contain expenses (or are < 24h old).
    /// - Re-attaches non-empty orphans older than 24h to an `"Uncategorized"` category so expenses are preserved.
    /// - Deletes only genuinely empty (0 items) orphans older than 7 days.
    private func repairOrphanBudgetSubcategoriesInternal(in context: NSManagedObjectContext) -> Bool {
        let now = Date()
        let rescueGracePeriod: TimeInterval = 24 * 60 * 60
        let emptyOrphanDeleteAge: TimeInterval = 7 * 24 * 60 * 60
        var didChange = false

        let orphanRequest: NSFetchRequest<BudgetSubcategory> = BudgetSubcategory.fetchRequest()
        orphanRequest.predicate = NSPredicate(format: "category == nil")
        orphanRequest.fetchBatchSize = 50
        if let orphans = try? context.fetch(orphanRequest), !orphans.isEmpty {
            var uncategorizedCache: BudgetCategory?
            for sub in orphans where !sub.isDeleted {
                let itemCountRequest: NSFetchRequest<BudgetItem> = BudgetItem.fetchRequest()
                itemCountRequest.predicate = NSPredicate(format: "subcategory == %@", sub)
                let itemCount = (try? context.count(for: itemCountRequest)) ?? 0

                let lastTouched = sub.modifiedDate ?? sub.createdDate
                let age = lastTouched.map { now.timeIntervalSince($0) } ?? 0

                if itemCount > 0 {
                    // Never destroy a subcategory that holds user expenses!
                    guard age >= rescueGracePeriod else { continue }
                    let targetCategory = uncategorizedCache ?? findOrCreateUncategorizedCategory(in: context, now: now)
                    uncategorizedCache = targetCategory
                    sub.category = targetCategory
                    sub.sortOrder = nextSubcategorySortOrder(for: targetCategory)
                    sub.modifiedDate = now
                    didChange = true
                } else {
                    // Only purge genuinely empty stale orphans (> 7 days old).
                    guard lastTouched != nil, age >= emptyOrphanDeleteAge else { continue }
                    context.delete(sub)
                    didChange = true
                }
            }
        }

        // Tight predicate backfills for missing IDs (PERF-04).
        let catMissingID: NSFetchRequest<BudgetCategory> = BudgetCategory.fetchRequest()
        catMissingID.predicate = NSPredicate(format: "id == nil")
        catMissingID.fetchBatchSize = 50
        if let cats = try? context.fetch(catMissingID), !cats.isEmpty {
            for cat in cats {
                cat.id = UUID()
                cat.modifiedDate = now
            }
            didChange = true
        }

        let subMissingID: NSFetchRequest<BudgetSubcategory> = BudgetSubcategory.fetchRequest()
        subMissingID.predicate = NSPredicate(format: "id == nil")
        subMissingID.fetchBatchSize = 50
        if let subs = try? context.fetch(subMissingID), !subs.isEmpty {
            for sub in subs {
                sub.id = UUID()
                sub.modifiedDate = now
            }
            didChange = true
        }

        let itemMissingID: NSFetchRequest<BudgetItem> = BudgetItem.fetchRequest()
        itemMissingID.predicate = NSPredicate(format: "id == nil")
        itemMissingID.fetchBatchSize = 50
        if let items = try? context.fetch(itemMissingID), !items.isEmpty {
            for item in items {
                item.id = UUID()
                item.modifiedDate = now
            }
            didChange = true
        }

        // Backfill non-income expenses missing a date to local noon of their createdDate.
        let itemMissingDate: NSFetchRequest<BudgetItem> = BudgetItem.fetchRequest()
        itemMissingDate.predicate = NSPredicate(format: "date == nil AND (isIncome == NO OR isIncome == nil)")
        itemMissingDate.fetchBatchSize = 50
        if let undated = try? context.fetch(itemMissingDate), !undated.isEmpty {
            for item in undated {
                item.date = BudgetDateNormalization.localNoon(for: item.createdDate ?? now)
                item.modifiedDate = now
            }
            didChange = true
        }

        return didChange
    }

    private func findOrCreateUncategorizedCategory(
        in context: NSManagedObjectContext,
        now: Date
    ) -> BudgetCategory {
        let request: NSFetchRequest<BudgetCategory> = BudgetCategory.fetchRequest()
        request.predicate = NSPredicate(format: "name ==[c] %@", "Uncategorized")
        request.fetchLimit = 1
        if let existing = (try? context.fetch(request))?.first {
            return existing
        }

        let category = BudgetCategory(context: context)
        category.id = Self.deterministicUUID(namespace: "InkSlate.BudgetCategory", canonicalKey: "Uncategorized")
        category.name = "Uncategorized"
        category.icon = "tray.fill"
        category.color = "#607D8B"
        category.sortOrder = getNextCategorySortOrder(for: context)
        category.createdDate = now
        category.modifiedDate = now
        return category
    }

    /// Deletes every budget category, subcategory and item (including Monthly Income).
    /// Uses per-object deletes + `inkSlateSave` so CloudKit mirroring records each deletion.
    @MainActor
    @discardableResult
    func clearAllBudgetData(with context: NSManagedObjectContext) -> Bool {
        do {
            for entityName in ["BudgetItem", "BudgetSubcategory", "BudgetCategory"] {
                let fetch = NSFetchRequest<NSManagedObject>(entityName: entityName)
                fetch.fetchBatchSize = 50
                for object in try context.fetch(fetch) {
                    context.delete(object)
                }
            }
            if context.inkSlateSave(module: "Budget") {
                BudgetLiveBudgetStore.shared.clearAll()
                invalidateTotalSpentCache()
                UserDefaults.standard.removeObject(forKey: Self.seededSubcategoryCategoriesKey)
                UserDefaults.standard.removeObject(forKey: Self.hasCompletedInitialSeedKey)
                return true
            }
            return false
        } catch {
            logger.error("Budget reset failed: \(error.localizedDescription)")
            ErrorHandlingService.shared.reportSaveFailure(error, module: "Budget")
            return false
        }
    }

    // MARK: - Helper Methods

    private func getNextCategorySortOrder(for context: NSManagedObjectContext) -> Int16 {
        let request: NSFetchRequest<BudgetCategory> = BudgetCategory.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(keyPath: \BudgetCategory.sortOrder, ascending: false)]
        request.fetchLimit = 1
        guard let top = (try? context.fetch(request))?.first else {
            return 0
        }
        return top.sortOrder < Int16.max ? top.sortOrder + 1 : Int16.max
    }
}
