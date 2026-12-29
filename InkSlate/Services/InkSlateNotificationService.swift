import Foundation
import UserNotifications
import os

// MARK: - UserDefaults keys (also listed in `InkSlateUserDefaultsKeys.all` for factory reset)

enum InkSlateNotificationPreferenceKeys {
    static let journalEnabled = "notifications.journal.enabled"
    static let journalHour = "notifications.journal.hour"
    static let journalMinute = "notifications.journal.minute"
    static let nudgeEnabled = "notifications.nudge.enabled"
    /// Legacy: random nudge no longer uses fixed time; keys kept for factory reset / migration
    static let nudgeHour = "notifications.nudge.hour"
    static let nudgeMinute = "notifications.nudge.minute"
    static let cookTimerEnabled = "notifications.cookTimer.enabled"
    static let nudgeLastScheduledFireTime = "notifications.nudge.lastScheduledFireTime"
    static let budgetReminders = "notifications.budget.reminders"
}

enum InkSlateNotificationIdentifiers {
    static let journalDaily = "inkslate.notification.journal.daily"
    static let nudgeDaily = "inkslate.notification.nudge.daily"
    static let nudgeSlotPrefix = "inkslate.notification.nudge.slot."
    static let cookTimerPrefix = "inkslate.notification.recipeTimer."
    static let budgetReminderPrefix = "inkslate.notification.budget."

    static func cookTimer(_ stepID: UUID) -> String {
        "\(cookTimerPrefix)\(stepID.uuidString)"
    }

    static func nudgeSlot(dayKey: String) -> String {
        "\(nudgeSlotPrefix)\(dayKey)"
    }

    static func budgetReminder(_ id: UUID) -> String {
        "\(budgetReminderPrefix)\(id.uuidString)"
    }
}

enum BudgetReminderRepeat: String, CaseIterable, Identifiable, Codable {
    case none = "none"
    case weekly = "weekly"
    case monthly = "monthly"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: return "Once"
        case .weekly: return "Weekly"
        case .monthly: return "Monthly"
        }
    }
}

struct BudgetReminderItem: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var fireDate: Date
    var repeatInterval: BudgetReminderRepeat

    init(
        id: UUID = UUID(),
        title: String,
        fireDate: Date,
        repeatInterval: BudgetReminderRepeat = .none
    ) {
        self.id = id
        self.title = title
        self.fireDate = fireDate
        self.repeatInterval = repeatInterval
    }
}

enum BudgetReminderScheduleError: Error {
    case permissionDenied
    case dateInPast
    case schedulingFailed
}

private enum InkSlateNotificationUserInfoKeys {
    static let deepLink = "deepLink"
}

@MainActor
final class InkSlateNotificationService {
    static let shared = InkSlateNotificationService()

    private let defaults = UserDefaults.standard
    private let log = Logger(subsystem: "com.lucas.InkSlateNew", category: "Notifications")

    /// iOS/macOS silently drops pending notifications past 64. Keep a hard cap with reserved slots
    /// for daily journal and rolling capture nudges.
    private let maxPendingNotificationBudget = 64
    private let captureNudgeHorizonDays = 7
    /// Random capture nudge window: 09:00 to 20:30 inclusive.
    private let captureNudgeStartMinutes = 9 * 60
    private let captureNudgeEndMinutes = 20 * 60 + 30

    private var pendingScheduleTask: Task<Void, Never>?
    private var scheduleGeneration: UInt64 = 0

    private init() {}

    // MARK: - Preferences

    var journalReminderEnabled: Bool {
        get { defaults.bool(forKey: InkSlateNotificationPreferenceKeys.journalEnabled) }
        set { defaults.set(newValue, forKey: InkSlateNotificationPreferenceKeys.journalEnabled) }
    }

    var journalReminderHour: Int {
        get {
            guard defaults.object(forKey: InkSlateNotificationPreferenceKeys.journalHour) != nil else { return 20 }
            let v = defaults.integer(forKey: InkSlateNotificationPreferenceKeys.journalHour)
            return (0...23).contains(v) ? v : 20
        }
        set { defaults.set(newValue, forKey: InkSlateNotificationPreferenceKeys.journalHour) }
    }

    var journalReminderMinute: Int {
        get {
            guard defaults.object(forKey: InkSlateNotificationPreferenceKeys.journalMinute) != nil else { return 0 }
            let v = defaults.integer(forKey: InkSlateNotificationPreferenceKeys.journalMinute)
            return (0...59).contains(v) ? v : 0
        }
        set { defaults.set(newValue, forKey: InkSlateNotificationPreferenceKeys.journalMinute) }
    }

    var captureNudgeEnabled: Bool {
        get { defaults.bool(forKey: InkSlateNotificationPreferenceKeys.nudgeEnabled) }
        set { defaults.set(newValue, forKey: InkSlateNotificationPreferenceKeys.nudgeEnabled) }
    }

    var cookTimerNotificationsEnabled: Bool {
        get {
            if defaults.object(forKey: InkSlateNotificationPreferenceKeys.cookTimerEnabled) == nil {
                return true
            }
            return defaults.bool(forKey: InkSlateNotificationPreferenceKeys.cookTimerEnabled)
        }
        set { defaults.set(newValue, forKey: InkSlateNotificationPreferenceKeys.cookTimerEnabled) }
    }

    // MARK: - Authorization

    func authorizationStatus() async -> UNAuthorizationStatus {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus
    }

    @discardableResult
    func requestAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            log.error("Notification authorization request failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func refreshRepeatingNotificationsFromDefaultsIfAuthorized() async {
        let status = await authorizationStatus()
        guard status == .authorized || status == .provisional else { return }
        await scheduleJournalAndNudgeFromDefaults()
        await refreshBudgetRemindersIfAuthorized()
    }

    private func enqueueSerializedSchedule(_ operation: @escaping @MainActor (UInt64) async -> Void) async {
        scheduleGeneration &+= 1
        let generation = scheduleGeneration
        let previous = pendingScheduleTask
        let task = Task { @MainActor in
            await previous?.value
            guard self.scheduleGeneration == generation else { return }
            await operation(generation)
            if self.scheduleGeneration == generation {
                self.pendingScheduleTask = nil
            }
        }
        pendingScheduleTask = task
        await task.value
    }

    func scheduleJournalAndNudgeFromDefaults() async {
        await enqueueSerializedSchedule { generation in
            await self.performScheduleJournalAndNudge(generation: generation)
        }
    }

    func rescheduleCaptureNudgeIfNeeded() async {
        await enqueueSerializedSchedule { generation in
            await self.performRescheduleCaptureNudge(generation: generation)
        }
    }

    private func performScheduleJournalAndNudge(generation: UInt64) async {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [InkSlateNotificationIdentifiers.journalDaily])

        if journalReminderEnabled && SubscriptionService.shared.isPro {
            let content = UNMutableNotificationContent()
            content.title = "Daily journal"
            content.body = "Take a moment to reflect in InkSlate."
            content.sound = .default
            content.userInfo = [InkSlateNotificationUserInfoKeys.deepLink: "journal"]

            var components = DateComponents()
            components.hour = journalReminderHour
            components.minute = journalReminderMinute
            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: true)
            let request = UNNotificationRequest(
                identifier: InkSlateNotificationIdentifiers.journalDaily,
                content: content,
                trigger: trigger
            )
            do {
                try await center.add(request)
            } catch {
                log.error("Failed to schedule daily journal reminder: \(error.localizedDescription, privacy: .public)")
            }
        }

        guard scheduleGeneration == generation else { return }
        await performRescheduleCaptureNudge(generation: generation)
    }

    /// Maintains a rolling 7-day window of randomized daily capture nudges (09:00–20:30),
    /// preserving already-scheduled future days so reopening the app does not reshuffle today's time.
    private func performRescheduleCaptureNudge(generation: UInt64) async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        guard scheduleGeneration == generation else { return }

        let existingNudgeRequests = pending.filter {
            $0.identifier == InkSlateNotificationIdentifiers.nudgeDaily
                || $0.identifier.hasPrefix(InkSlateNotificationIdentifiers.nudgeSlotPrefix)
        }

        guard captureNudgeEnabled else {
            let allNudgeIDs = existingNudgeRequests.map(\.identifier)
            if !allNudgeIDs.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: allNudgeIDs)
            }
            defaults.removeObject(forKey: InkSlateNotificationPreferenceKeys.nudgeLastScheduledFireTime)
            return
        }

        let status = await authorizationStatus()
        guard scheduleGeneration == generation else { return }
        guard status == .authorized || status == .provisional else { return }

        let calendar = Calendar.current
        let now = Date()
        let todayStart = calendar.startOfDay(for: now)

        let lastFireTs = defaults.double(forKey: InkSlateNotificationPreferenceKeys.nudgeLastScheduledFireTime)
        let lastFireDate = Date(timeIntervalSince1970: lastFireTs)
        let nudgeAlreadyFiredToday = lastFireTs > 0
            && lastFireDate < now
            && calendar.isDate(lastFireDate, inSameDayAs: now)

        let nowComponents = calendar.dateComponents([.hour, .minute], from: now)
        let nowMinutes = (nowComponents.hour ?? 0) * 60 + (nowComponents.minute ?? 0)
        let canScheduleToday = !nudgeAlreadyFiredToday && (nowMinutes + 5 <= captureNudgeEndMinutes)

        // Build the rolling 7-day target set.
        var targetDays: [(dayStart: Date, identifier: String)] = []
        let startDayOffset = canScheduleToday ? 0 : 1
        for offset in 0..<captureNudgeHorizonDays {
            guard let day = calendar.date(byAdding: .day, value: startDayOffset + offset, to: todayStart) else { continue }
            let identifier = InkSlateNotificationIdentifiers.nudgeSlot(dayKey: Self.dayKey(for: day, calendar: calendar))
            targetDays.append((dayStart: day, identifier: identifier))
        }
        let targetIDSet = Set(targetDays.map(\.identifier))

        // Identify valid already-scheduled slots to keep, and prune stale/legacy slots.
        var validScheduledIDs = Set<String>()
        var idsToRemove: [String] = []
        for request in existingNudgeRequests {
            if targetIDSet.contains(request.identifier),
               let calTrigger = request.trigger as? UNCalendarNotificationTrigger,
               let nextFire = calTrigger.nextTriggerDate(),
               nextFire > now.addingTimeInterval(30) {
                validScheduledIDs.insert(request.identifier)
            } else {
                idsToRemove.append(request.identifier)
            }
        }
        if !idsToRemove.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: idsToRemove)
        }

        var earliestScheduledFire: Date?
        for target in targetDays {
            guard scheduleGeneration == generation else { return }
            guard !validScheduledIDs.contains(target.identifier) else { continue }

            let fireDate: Date
            if calendar.isDate(target.dayStart, inSameDayAs: now) {
                let minMinute = max(captureNudgeStartMinutes, nowMinutes + 5)
                let chosenMinute = Int.random(in: minMinute...captureNudgeEndMinutes)
                fireDate = dateFor(dayStart: target.dayStart, minuteOfDay: chosenMinute, calendar: calendar)
            } else {
                let chosenMinute = Int.random(in: captureNudgeStartMinutes...captureNudgeEndMinutes)
                fireDate = dateFor(dayStart: target.dayStart, minuteOfDay: chosenMinute, calendar: calendar)
            }

            let content = UNMutableNotificationContent()
            content.title = "InkSlate"
            content.body = "Come back to InkSlate. Open the app and capture what’s on your mind."
            content.sound = .default
            content.userInfo = [InkSlateNotificationUserInfoKeys.deepLink: "notes"]

            let dc = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
            let trigger = UNCalendarNotificationTrigger(dateMatching: dc, repeats: false)
            let request = UNNotificationRequest(
                identifier: target.identifier,
                content: content,
                trigger: trigger
            )
            do {
                try await center.add(request)
                if earliestScheduledFire == nil || fireDate < earliestScheduledFire! {
                    earliestScheduledFire = fireDate
                }
            } catch {
                log.error("Failed to schedule capture nudge \(target.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        if let earliestScheduledFire, scheduleGeneration == generation {
            defaults.set(earliestScheduledFire.timeIntervalSince1970, forKey: InkSlateNotificationPreferenceKeys.nudgeLastScheduledFireTime)
        }
    }

    private func dateFor(dayStart: Date, minuteOfDay: Int, calendar: Calendar) -> Date {
        let hour = minuteOfDay / 60
        let minute = minuteOfDay % 60
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: dayStart)
            ?? dayStart.addingTimeInterval(Double(minuteOfDay * 60))
    }

    private static func dayKey(for date: Date, calendar: Calendar) -> String {
        let dc = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", dc.year ?? 0, dc.month ?? 0, dc.day ?? 0)
    }

    func cancelJournalAndNudgeNotifications() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [
            InkSlateNotificationIdentifiers.journalDaily,
            InkSlateNotificationIdentifiers.nudgeDaily
        ])
        Task {
            let pending = await center.pendingNotificationRequests()
            let slotIDs = pending.map(\.identifier).filter {
                $0.hasPrefix(InkSlateNotificationIdentifiers.nudgeSlotPrefix)
            }
            if !slotIDs.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: slotIDs)
            }
        }
    }

    func removeAllPendingNotifications() {
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
    }

    /// Removes all pending notifications, delivered notifications, and resets the app badge to 0.
    func clearAllNotificationsAndBadge() {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        defaults.removeObject(forKey: InkSlateNotificationPreferenceKeys.budgetReminders)
        Task {
            do {
                try await center.setBadgeCount(0)
            } catch {
                self.log.error("Failed to clear notification badge count: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Budget Reminders

    func loadBudgetReminders() -> [BudgetReminderItem] {
        guard let data = defaults.data(forKey: InkSlateNotificationPreferenceKeys.budgetReminders),
              let decoded = try? JSONDecoder().decode([BudgetReminderItem].self, from: data) else {
            return []
        }
        let now = Date()
        let active = decoded
            .filter { $0.repeatInterval != .none || $0.fireDate > now }
            .sorted { $0.fireDate < $1.fireDate }
        if active.count != decoded.count {
            saveBudgetReminders(active)
        }
        return active
    }

    private func saveBudgetReminders(_ items: [BudgetReminderItem]) {
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: InkSlateNotificationPreferenceKeys.budgetReminders)
        }
    }

    @discardableResult
    func scheduleBudgetReminder(
        title: String,
        fireDate: Date,
        repeatInterval: BudgetReminderRepeat = .none
    ) async -> Result<BudgetReminderItem, BudgetReminderScheduleError> {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeTitle = trimmedTitle.isEmpty ? "Budget Reminder" : trimmedTitle

        if repeatInterval == .none && fireDate <= Date().addingTimeInterval(5) {
            return .failure(.dateInPast)
        }

        var status = await authorizationStatus()
        if status == .notDetermined {
            _ = await requestAuthorization()
            status = await authorizationStatus()
        }
        guard status == .authorized || status == .provisional else {
            return .failure(.permissionDenied)
        }

        let item = BudgetReminderItem(
            title: safeTitle,
            fireDate: fireDate,
            repeatInterval: repeatInterval
        )

        let scheduled = await addBudgetNotificationRequest(for: item)
        guard scheduled else {
            return .failure(.schedulingFailed)
        }

        var all = loadBudgetReminders()
        all.append(item)
        all.sort { $0.fireDate < $1.fireDate }
        saveBudgetReminders(all)
        return .success(item)
    }

    func cancelBudgetReminder(id: UUID) {
        let identifier = InkSlateNotificationIdentifiers.budgetReminder(id)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
        var all = loadBudgetReminders()
        all.removeAll { $0.id == id }
        saveBudgetReminders(all)
    }

    func refreshBudgetRemindersIfAuthorized() async {
        let status = await authorizationStatus()
        guard status == .authorized || status == .provisional else { return }

        let active = loadBudgetReminders()
        guard !active.isEmpty else { return }

        let center = UNUserNotificationCenter.current()
        let pendingIDs = Set(await center.pendingNotificationRequests().map(\.identifier))
        for item in active {
            let id = InkSlateNotificationIdentifiers.budgetReminder(item.id)
            if !pendingIDs.contains(id) {
                _ = await addBudgetNotificationRequest(for: item)
            }
        }
    }

    private func addBudgetNotificationRequest(for item: BudgetReminderItem) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let identifier = InkSlateNotificationIdentifiers.budgetReminder(item.id)
        center.removePendingNotificationRequests(withIdentifiers: [identifier])

        let content = UNMutableNotificationContent()
        content.title = item.title
        content.body = "Time to check in on your InkSlate budget."
        content.sound = .default
        content.userInfo = [InkSlateNotificationUserInfoKeys.deepLink: "budget"]

        let calendar = Calendar.autoupdatingCurrent
        let trigger: UNCalendarNotificationTrigger
        switch item.repeatInterval {
        case .none:
            let dc = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: item.fireDate)
            trigger = UNCalendarNotificationTrigger(dateMatching: dc, repeats: false)
        case .weekly:
            let dc = calendar.dateComponents([.weekday, .hour, .minute], from: item.fireDate)
            trigger = UNCalendarNotificationTrigger(dateMatching: dc, repeats: true)
        case .monthly:
            let dc = calendar.dateComponents([.day, .hour, .minute], from: item.fireDate)
            trigger = UNCalendarNotificationTrigger(dateMatching: dc, repeats: true)
        }

        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        do {
            try await center.add(request)
            return true
        } catch {
            log.error("Failed to schedule budget reminder \(identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - Recipe timers

    func scheduleCookTimerNotificationIfNeeded(stepID: UUID, remainingSeconds: Int, title: String, body: String) async {
        guard cookTimerNotificationsEnabled else {
            cancelCookTimerNotification(stepID: stepID)
            return
        }
        guard remainingSeconds > 0 else {
            cancelCookTimerNotification(stepID: stepID)
            return
        }

        var status = await authorizationStatus()
        if status == .notDetermined {
            _ = await requestAuthorization()
            status = await authorizationStatus()
        }
        guard status == .authorized || status == .provisional else {
            return
        }

        let identifier = InkSlateNotificationIdentifiers.cookTimer(stepID)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])

        // Enforce the system 64-pending-notification budget while preserving daily journal & nudge slots.
        await enforcePendingBudgetForCookTimer(excluding: identifier, using: center)

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.userInfo = [InkSlateNotificationUserInfoKeys.deepLink: "recipes"]

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(remainingSeconds), repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        do {
            try await center.add(request)
        } catch {
            log.error("Failed to schedule cook timer notification \(identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func enforcePendingBudgetForCookTimer(excluding newIdentifier: String, using center: UNUserNotificationCenter) async {
        let pending = await center.pendingNotificationRequests()
        let activePending = pending.filter { $0.identifier != newIdentifier }
        let timerRequests = activePending.filter {
            $0.identifier.hasPrefix(InkSlateNotificationIdentifiers.cookTimerPrefix)
        }
        let nonTimerCount = activePending.count - timerRequests.count
        let maxTimerSlots = max(1, maxPendingNotificationBudget - nonTimerCount)
        let allowedExistingTimers = max(0, maxTimerSlots - 1)

        guard timerRequests.count > allowedExistingTimers else { return }

        let overflow = timerRequests.count - allowedExistingTimers
        let sortedOldestFirst = timerRequests.sorted { lhs, rhs in
            let lDate = Self.nextFireDate(for: lhs) ?? .distantPast
            let rDate = Self.nextFireDate(for: rhs) ?? .distantPast
            return lDate < rDate
        }
        let idsToEvict = sortedOldestFirst.prefix(overflow).map(\.identifier)
        if !idsToEvict.isEmpty {
            log.info("Evicting \(idsToEvict.count) oldest cook timer notification(s) to stay within the 64-notification budget.")
            center.removePendingNotificationRequests(withIdentifiers: idsToEvict)
        }
    }

    private static func nextFireDate(for request: UNNotificationRequest) -> Date? {
        if let timeTrigger = request.trigger as? UNTimeIntervalNotificationTrigger {
            return timeTrigger.nextTriggerDate()
        }
        if let calTrigger = request.trigger as? UNCalendarNotificationTrigger {
            return calTrigger.nextTriggerDate()
        }
        return nil
    }

    func cancelCookTimerNotification(stepID: UUID) {
        let identifier = InkSlateNotificationIdentifiers.cookTimer(stepID)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
    }

    func cancelAllCookTimerNotifications() async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let ids = pending.map(\.identifier).filter { $0.hasPrefix(InkSlateNotificationIdentifiers.cookTimerPrefix) }
        if !ids.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: ids)
        }
    }

    // MARK: - Response handling (from AppDelegate)

    func handleNotificationResponse(_ response: UNNotificationResponse) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }

        let request = response.notification.request
        let identifier = request.identifier

        let deepLink: String?
        if let fromInfo = request.content.userInfo[InkSlateNotificationUserInfoKeys.deepLink] as? String {
            deepLink = fromInfo
        } else if identifier == InkSlateNotificationIdentifiers.journalDaily {
            deepLink = "journal"
        } else if identifier == InkSlateNotificationIdentifiers.nudgeDaily
            || identifier.hasPrefix(InkSlateNotificationIdentifiers.nudgeSlotPrefix) {
            deepLink = "notes"
        } else if identifier.hasPrefix(InkSlateNotificationIdentifiers.cookTimerPrefix) {
            deepLink = "recipes"
        } else if identifier.hasPrefix(InkSlateNotificationIdentifiers.budgetReminderPrefix) {
            deepLink = "budget"
        } else if identifier.hasPrefix("inkslate.todo.task.") {
            deepLink = "todo"
        } else {
            deepLink = nil
        }

        guard let deepLink else { return }

        let menu: MenuViewType?
        switch deepLink {
        case "journal": menu = .journal
        case "notes": menu = .notes
        case "recipes": menu = .recipes
        case "budget": menu = .budget
        case "todo": menu = .todo
        case "calendar": menu = .calendar
        default: menu = nil
        }

        guard let menu else { return }

        // Already on @MainActor; route directly before AppDelegate invokes completionHandler().
        SharedStateManager.shared.requestOpenMenu(menu)
    }
}
