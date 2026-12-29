import SwiftUI
import CoreData
import UserNotifications

// MARK: - To-Do Notification Scheduler

@MainActor
enum TodoNotificationScheduler {
    static let identifierPrefix = "inkslate.notification.todo."
    private static let timedTaskIDsKey = "inkslate.todo.timedTaskIDs"
    private static let maxPendingNotificationBudget = 64

    static func identifier(for taskID: UUID) -> String {
        "\(identifierPrefix)\(taskID.uuidString)"
    }

    static func setHasSpecificTime(_ hasTime: Bool, for taskID: UUID?) {
        guard let taskID else { return }
        var ids = Set(UserDefaults.standard.stringArray(forKey: timedTaskIDsKey) ?? [])
        let key = taskID.uuidString
        if hasTime {
            ids.insert(key)
        } else {
            ids.remove(key)
        }
        UserDefaults.standard.set(Array(ids), forKey: timedTaskIDsKey)
    }

    static func hasSpecificTime(for task: TodoTask) -> Bool {
        guard let dueDate = task.dueDate else { return false }
        if let id = task.id {
            let ids = UserDefaults.standard.stringArray(forKey: timedTaskIDsKey) ?? []
            if ids.contains(id.uuidString) {
                return true
            }
        }
        let comps = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: dueDate)
        return (comps.hour ?? 0) != 0 || (comps.minute ?? 0) != 0
    }

    static func cancel(for taskID: UUID?) {
        guard let taskID else { return }
        let id = identifier(for: taskID)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
    }

    static func cancel(for taskIDs: [UUID]) {
        guard !taskIDs.isEmpty else { return }
        let identifiers = taskIDs.map { identifier(for: $0) }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
        var stored = Set(UserDefaults.standard.stringArray(forKey: timedTaskIDsKey) ?? [])
        for taskID in taskIDs {
            stored.remove(taskID.uuidString)
        }
        UserDefaults.standard.set(Array(stored), forKey: timedTaskIDsKey)
    }

    static func syncNotification(for task: TodoTask) {
        guard let taskID = task.id else { return }
        guard !task.isCompleted, let dueDate = task.dueDate else {
            cancel(for: taskID)
            return
        }

        let title = (task.title ?? "Task Reminder").trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = task.notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isTimed = hasSpecificTime(for: task)

        Task { @MainActor in
            await schedule(
                taskID: taskID,
                title: title.isEmpty ? "Task Reminder" : title,
                notes: notes,
                dueDate: dueDate,
                hasSpecificTime: isTimed
            )
        }
    }

    static func schedule(
        taskID: UUID,
        title: String,
        notes: String?,
        dueDate: Date,
        hasSpecificTime: Bool
    ) async {
        let cal = Calendar.autoupdatingCurrent
        let fireDate: Date
        if hasSpecificTime {
            fireDate = dueDate
        } else {
            fireDate = cal.date(bySettingHour: 9, minute: 0, second: 0, of: dueDate) ?? dueDate
        }

        let center = UNUserNotificationCenter.current()
        let requestID = identifier(for: taskID)
        center.removePendingNotificationRequests(withIdentifiers: [requestID])

        guard fireDate > Date().addingTimeInterval(5) else {
            return
        }

        var settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            settings = await center.notificationSettings()
        }
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            return
        }

        // Respect Apple's 64-pending-notification limit: preserve non-todo notifications and
        // prioritize the soonest upcoming todo reminders.
        let pending = await center.pendingNotificationRequests()
        let activePending = pending.filter { $0.identifier != requestID }
        let todoPending = activePending.filter { $0.identifier.hasPrefix(identifierPrefix) }
        let nonTodoCount = activePending.count - todoPending.count
        let maxTodoSlots = max(0, maxPendingNotificationBudget - nonTodoCount)

        guard maxTodoSlots > 0 else { return }

        if todoPending.count >= maxTodoSlots {
            let sortedByFireDateAsc = todoPending.sorted { lhs, rhs in
                let lDate = nextFireDate(for: lhs) ?? .distantFuture
                let rDate = nextFireDate(for: rhs) ?? .distantFuture
                return lDate < rDate
            }

            let keptCount = maxTodoSlots - 1
            let furthestKeptDate = keptCount > 0
                ? (nextFireDate(for: sortedByFireDateAsc[min(keptCount - 1, sortedByFireDateAsc.count - 1)]) ?? .distantFuture)
                : .distantFuture

            // If this new task fires later than the existing full set of sooner tasks, skip it for now.
            if keptCount > 0 && fireDate > furthestKeptDate {
                return
            }

            let overflow = todoPending.count - keptCount
            if overflow > 0 {
                let idsToEvict = sortedByFireDateAsc.suffix(overflow).map(\.identifier)
                if !idsToEvict.isEmpty {
                    center.removePendingNotificationRequests(withIdentifiers: idsToEvict)
                }
            }
        }

        let content = UNMutableNotificationContent()
        content.title = title
        if let notes, !notes.isEmpty {
            content.body = notes
        } else {
            content.body = "Task due"
        }
        content.sound = .default
        content.userInfo = [
            "deepLink": "todo",
            "todoTaskID": taskID.uuidString
        ]

        let components = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        let request = UNNotificationRequest(identifier: requestID, content: content, trigger: trigger)
        try? await center.add(request)
    }

    private static func nextFireDate(for request: UNNotificationRequest) -> Date? {
        if let calTrigger = request.trigger as? UNCalendarNotificationTrigger {
            return calTrigger.nextTriggerDate()
        }
        if let timeTrigger = request.trigger as? UNTimeIntervalNotificationTrigger {
            return timeTrigger.nextTriggerDate()
        }
        return nil
    }
}

// MARK: - Recurrence Helper

struct RecurrenceRule: Codable {
    var type: String
    var interval: Int?
    var weekdays: [Int]?
    /// Preserves the original anchor day-of-month (e.g. 31) so monthly recurrences never drift
    /// (Jan 31 -> Feb 28 -> Mar 31 instead of Mar 28).
    var anchorDay: Int?

    private static let decoder = JSONDecoder()
    private static let encoder = JSONEncoder()

    static func decode(from ruleString: String?) -> RecurrenceRule? {
        guard let ruleString,
              let ruleData = ruleString.data(using: .utf8) else {
            return nil
        }
        return try? decoder.decode(RecurrenceRule.self, from: ruleData)
    }

    func encodeToString() -> String? {
        guard let data = try? Self.encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Computes the next occurrence strictly after `currentDate`, preserving time-of-day
    /// and monthly `anchorDay` without day-of-month drift.
    func nextDueDate(from currentDate: Date, calendar: Calendar = .autoupdatingCurrent) -> Date? {
        switch type {
        case "daily":
            return calendar.date(byAdding: .day, value: 1, to: currentDate)

        case "weekly":
            guard let weekdays = weekdays, !weekdays.isEmpty else {
                return calendar.date(byAdding: .weekOfYear, value: 1, to: currentDate)
            }
            let currentWeekday = calendar.component(.weekday, from: currentDate)
            let sortedWeekdays = weekdays.sorted()

            if let next = sortedWeekdays.first(where: { $0 > currentWeekday }) {
                let daysToAdd = next - currentWeekday
                return calendar.date(byAdding: .day, value: daysToAdd, to: currentDate)
            }
            if let first = sortedWeekdays.first {
                let daysToAdd = 7 - currentWeekday + first
                return calendar.date(byAdding: .day, value: daysToAdd, to: currentDate)
            }
            return calendar.date(byAdding: .weekOfYear, value: 1, to: currentDate)

        case "monthly":
            let timeComps = calendar.dateComponents([.hour, .minute, .second], from: currentDate)
            var monthComps = calendar.dateComponents([.year, .month], from: currentDate)
            monthComps.day = 1
            guard let currentMonthStart = calendar.date(from: monthComps),
                  let nextMonthStart = calendar.date(byAdding: .month, value: 1, to: currentMonthStart) else {
                return calendar.date(byAdding: .month, value: 1, to: currentDate)
            }
            let maxDaysInNextMonth = calendar.range(of: .day, in: .month, for: nextMonthStart)?.count ?? 28
            let desiredDay = max(1, anchorDay ?? calendar.component(.day, from: currentDate))
            let clampedDay = min(desiredDay, maxDaysInNextMonth)

            var targetComps = calendar.dateComponents([.year, .month], from: nextMonthStart)
            targetComps.day = clampedDay
            targetComps.hour = timeComps.hour
            targetComps.minute = timeComps.minute
            targetComps.second = timeComps.second
            return calendar.date(from: targetComps) ?? calendar.date(byAdding: .month, value: 1, to: currentDate)

        case "custom":
            let intervalDays = max(1, interval ?? 1)
            return calendar.date(byAdding: .day, value: intervalDays, to: currentDate)

        default:
            return nil
        }
    }

    /// Advances from `anchor` by at least one occurrence until the occurrence's calendar day
    /// is on or after `targetDayStart`, preserving time-of-day and monthly anchor day.
    func nextDueDateOnOrAfter(
        _ targetDayStart: Date,
        anchoredTo anchor: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date? {
        guard var candidate = nextDueDate(from: anchor, calendar: calendar) else { return nil }
        var iterations = 0
        let maxIterations = 5000
        while calendar.startOfDay(for: candidate) < targetDayStart && iterations < maxIterations {
            guard let advanced = nextDueDate(from: candidate, calendar: calendar), advanced > candidate else {
                break
            }
            candidate = advanced
            iterations += 1
        }
        if calendar.startOfDay(for: candidate) < targetDayStart {
            let timeComps = calendar.dateComponents([.hour, .minute, .second], from: anchor)
            return calendar.date(
                bySettingHour: timeComps.hour ?? 0,
                minute: timeComps.minute ?? 0,
                second: timeComps.second ?? 0,
                of: targetDayStart
            ) ?? targetDayStart
        }
        return candidate
    }

    /// Computes the next scheduled occurrence after a completion on `completedDate`.
    /// A monthly bill completed on the 1st stays completed until the 1st of next month
    /// (never uncrossing 1 day later at noon!).
    func nextScheduledOccurrence(
        afterCompletion completedDate: Date,
        originalDueDate: Date?,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date? {
        let nextDayAfterCompletion = calendar.date(
            byAdding: .day,
            value: 1,
            to: calendar.startOfDay(for: completedDate)
        ) ?? completedDate.addingTimeInterval(86_400)

        let anchor = originalDueDate ?? completedDate
        return nextDueDateOnOrAfter(nextDayAfterCompletion, anchoredTo: anchor, calendar: calendar)
    }

    var badgeLabel: String {
        switch type {
        case "daily":
            return "Daily"
        case "weekly":
            if let days = weekdays, !days.isEmpty {
                let cal = Calendar.autoupdatingCurrent
                let symbols = cal.veryShortWeekdaySymbols
                if days.count == 7 {
                    return "Daily"
                }
                let ordered = days.sorted()
                let labels = ordered.compactMap { day -> String? in
                    let idx = day - 1
                    guard symbols.indices.contains(idx) else { return nil }
                    return symbols[idx]
                }
                if !labels.isEmpty && labels.count <= 3 {
                    return labels.joined(separator: ", ")
                }
            }
            return "Weekly"
        case "monthly":
            return "Monthly"
        case "custom":
            let days = max(1, interval ?? 1)
            return days == 1 ? "Daily" : "Every \(days)d"
        default:
            return "Repeats"
        }
    }
}

// MARK: - Color Conversion Extension
extension TodoTab {
    var normalizedColorName: String {
        guard let raw = color?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return "blue"
        }
        // Map Core Data's default "#007AFF" hex value directly to "blue".
        if raw == "#007aff" || raw == "007aff" {
            return "blue"
        }
        return raw
    }

    var colorValue: Color {
        switch normalizedColorName {
        case "blue": return .blue
        case "green": return .green
        case "orange": return .orange
        case "red": return .red
        case "purple": return .purple
        case "pink": return .pink
        case "cyan": return .cyan
        case "mint": return .mint
        case "indigo": return .indigo
        case "brown": return .brown
        default: return .blue
        }
    }
}

// MARK: - Todo Main View

struct TodoMainView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @FetchRequest(sortDescriptors: [NSSortDescriptor(keyPath: \TodoTab.createdDate, ascending: true)])
    private var tabs: FetchedResults<TodoTab>

    @State private var selectedTab: TodoTab?
    @State private var isAddingInline = false
    @State private var showingAddTab = false
    @State private var editingTab: TodoTab?
    @State private var tabPendingDelete: TodoTab?
    @State private var showingDeleteTabConfirmation = false
    @State private var editingTask: TodoTask?
    @State private var countRevision = 0
    @State private var lastMaintenanceRun: Date = .distantPast

    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()

                VStack(spacing: 0) {
                    if !tabs.isEmpty {
                        TabSelectorView(
                            tabs: Array(tabs),
                            selectedTab: $selectedTab,
                            countRevision: countRevision,
                            onAddTab: { showingAddTab = true },
                            onEditTab: { tab in
                                editingTab = tab
                            },
                            onDeleteTab: requestDeleteTab
                        )
                        .padding(.bottom, DesignSystem.Spacing.md)
                    }

                    if tabs.isEmpty {
                        EmptyTodoStateView {
                            showingAddTab = true
                        }
                    } else if let selectedTab {
                        TodoTaskListView(
                            selectedTab: selectedTab,
                            isAddingInline: $isAddingInline,
                            onEditTask: { task in
                                editingTask = task
                            }
                        )
                        .id(selectedTab.objectID)
                    }
                }
            }
            .navigationTitle(selectedTab?.name ?? "To-Do")
            .onChange(of: selectedTab?.objectID) { _, _ in
                // Inline composer belongs to one tab; cancel cleanly without committing abandoned drafts.
                isAddingInline = false
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        showingAddTab = true
                        lightHaptic()
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                    .tint(selectedTab?.colorValue ?? DesignSystem.Colors.accent)
                    .accessibilityLabel("New List")

                    Button {
                        isAddingInline = true
                        lightHaptic()
                    } label: {
                        Image(systemName: "plus.circle.fill")
                    }
                    .tint(selectedTab?.colorValue ?? DesignSystem.Colors.accent)
                    .disabled(tabs.isEmpty)
                    .accessibilityLabel("New Task")
                }
            }
            .onAppear {
                reconcileSelectedTab()
                runRecurringMaintenanceIfNeeded()
            }
            .onChange(of: tabs.map(\.objectID)) { _, _ in
                reconcileSelectedTab()
            }
            .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.didBecomeActive)) { _ in
                runRecurringMaintenanceIfNeeded()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                runRecurringMaintenanceIfNeeded(force: true)
            }
            .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.significantTimeChange)) { _ in
                runRecurringMaintenanceIfNeeded(force: true)
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave, object: viewContext)) { _ in
                countRevision &+= 1
            }
            .alert("Delete List", isPresented: $showingDeleteTabConfirmation) {
                Button("Cancel", role: .cancel) {
                    tabPendingDelete = nil
                }
                Button("Delete", role: .destructive) {
                    if let tab = tabPendingDelete {
                        deleteTab(tab)
                    }
                    tabPendingDelete = nil
                }
            } message: {
                deleteTabConfirmationMessage
            }
            .inkSlateSheet(item: $editingTask) { task in
                AddTodoTaskView(selectedTab: selectedTab, availableTabs: Array(tabs), taskToEdit: task)
                    .inkSlateSheetDetents([.fraction(0.65), .large])
                    #if os(iOS)
                    .presentationDragIndicator(.visible)
                    #endif
            }
            .inkSlateSheet(isPresented: $showingAddTab) {
                AddTodoTabView()
                    .inkSlateSheetDetents([.fraction(0.5)])
                    #if os(iOS)
                    .presentationDragIndicator(.visible)
                    #endif
            }
            .inkSlateSheet(item: $editingTab) { tab in
                EditTodoTabView(tab: tab)
                    .inkSlateSheetDetents([.fraction(0.55)])
                    #if os(iOS)
                    .presentationDragIndicator(.visible)
                    #endif
            }
        }
    }

    private func taskCount(in tab: TodoTab) -> Int {
        let request: NSFetchRequest<TodoTask> = TodoTask.fetchRequest()
        request.predicate = NSPredicate(format: "tab == %@", tab)
        return (try? viewContext.count(for: request)) ?? 0
    }

    private var deleteTabConfirmationMessage: Text {
        guard let tab = tabPendingDelete else {
            return Text("Delete this list? This cannot be undone.")
        }
        let name = tab.name ?? "Unknown"
        let count = taskCount(in: tab)
        if count > 0 {
            let taskWord = count == 1 ? "task" : "tasks"
            return Text("Delete \"\(name)\" and its \(count) \(taskWord)? This cannot be undone.")
        }
        return Text("Delete \"\(name)\"? This cannot be undone.")
    }

    private func reconcileSelectedTab() {
        guard !tabs.isEmpty else {
            selectedTab = nil
            return
        }

        if let current = selectedTab,
           !current.isDeleted,
           current.managedObjectContext != nil,
           let matched = tabs.first(where: { $0.objectID == current.objectID }) {
            if selectedTab !== matched {
                selectedTab = matched
            }
            return
        }

        selectedTab = tabs.first
    }

    private func requestDeleteTab(_ tab: TodoTab) {
        tabPendingDelete = tab
        showingDeleteTabConfirmation = true
    }

    private func deleteTab(_ tab: TodoTab) {
        let tabID = tab.objectID
        let fetchTasks: NSFetchRequest<TodoTask> = TodoTask.fetchRequest()
        fetchTasks.predicate = NSPredicate(format: "tab == %@", tab)
        let tasksToDelete = (try? viewContext.fetch(fetchTasks)) ?? []
        let taskUUIDs = tasksToDelete.compactMap(\.id)

        withAnimation {
            for task in tasksToDelete {
                viewContext.delete(task)
            }
            viewContext.delete(tab)

            if viewContext.inkSlateSave(module: "To-Do") {
                TodoNotificationScheduler.cancel(for: taskUUIDs)
                if selectedTab?.objectID == tabID {
                    selectedTab = tabs.first(where: { $0.objectID != tabID })
                }
            } else {
                for task in tasksToDelete {
                    viewContext.refresh(task, mergeChanges: false)
                }
                viewContext.refresh(tab, mergeChanges: false)
            }
        }
    }

    private func runRecurringMaintenanceIfNeeded(force: Bool = false) {
        let now = Date()
        if !force && now.timeIntervalSince(lastMaintenanceRun) < 1.0 {
            return
        }
        lastMaintenanceRun = now
        resetCompletedRecurringTasksIfNeeded()
        cleanupRecurringDuplicatesIfNeeded()
    }

    /// Advances completed recurring tasks once their next scheduled occurrence day arrives,
    /// preserving anchor day-of-month and time-of-day and never uncrossing early.
    private func resetCompletedRecurringTasksIfNeeded() {
        let request: NSFetchRequest<TodoTask> = TodoTask.fetchRequest()
        request.predicate = NSPredicate(
            format: "isCompleted == YES AND recurrenceType != nil AND recurrenceType != %@ AND recurrenceType != %@",
            "",
            "none"
        )

        guard let completedRecurring = try? viewContext.fetch(request), !completedRecurring.isEmpty else { return }

        let cal = Calendar.autoupdatingCurrent
        let now = Date()
        let todayStart = cal.startOfDay(for: now)
        var advancedTasks: [TodoTask] = []

        for task in completedRecurring {
            let effectiveCompletedDate = task.completedDate ?? task.modifiedDate ?? Date.distantPast
            let rule = RecurrenceRule.decode(from: task.recurrenceRule)
                ?? RecurrenceRule(type: task.recurrenceType ?? "daily")

            let scheduledNext = task.nextDueDate
                ?? rule.nextScheduledOccurrence(
                    afterCompletion: effectiveCompletedDate,
                    originalDueDate: task.dueDate,
                    calendar: cal
                )

            guard let scheduledNext else { continue }
            let resetDayStart = cal.startOfDay(for: scheduledNext)
            guard todayStart >= resetDayStart else { continue }

            let originalDueDate = task.dueDate

            // Drop incomplete clones spawned by the old duplicate-on-complete behavior.
            removeIncompleteClones(of: task)

            task.isCompleted = false
            task.completedDate = nil
            task.modifiedDate = now

            let nextOccurrence: Date
            if cal.startOfDay(for: scheduledNext) < todayStart {
                nextOccurrence = rule.nextDueDateOnOrAfter(
                    todayStart,
                    anchoredTo: originalDueDate ?? scheduledNext,
                    calendar: cal
                ) ?? scheduledNext
            } else {
                nextOccurrence = scheduledNext
            }

            // Preserve the user's choice: only update `dueDate` if the task actually had a due date.
            if originalDueDate != nil {
                task.dueDate = nextOccurrence
            }
            task.nextDueDate = rule.nextDueDate(from: nextOccurrence, calendar: cal)

            advancedTasks.append(task)
        }

        if !advancedTasks.isEmpty {
            if viewContext.inkSlateSave(module: "To-Do") {
                for task in advancedTasks {
                    TodoNotificationScheduler.syncNotification(for: task)
                }
            } else {
                for task in advancedTasks {
                    viewContext.refresh(task, mergeChanges: false)
                }
            }
        }
    }

    /// Removes leftover incomplete duplicates from the previous recurrence model.
    private func cleanupRecurringDuplicatesIfNeeded() {
        let request: NSFetchRequest<TodoTask> = TodoTask.fetchRequest()
        request.predicate = NSPredicate(
            format: "recurrenceType != nil AND recurrenceType != %@ AND recurrenceType != %@",
            "",
            "none"
        )

        guard let recurringTasks = try? viewContext.fetch(request), !recurringTasks.isEmpty else { return }

        var groups: [String: [TodoTask]] = [:]
        for task in recurringTasks {
            let key = recurringIdentityKey(for: task)
            groups[key, default: []].append(task)
        }

        var deletedTasks: [TodoTask] = []
        var deletedUUIDs: [UUID] = []
        for tasks in groups.values where tasks.count > 1 {
            let sorted = tasks.sorted { ($0.createdDate ?? .distantPast) < ($1.createdDate ?? .distantPast) }
            guard let keeper = sorted.first(where: \.isCompleted) else { continue }

            for task in sorted where task.objectID != keeper.objectID && !task.isCompleted {
                guard isLegacyRecurringClone(task, of: keeper) else { continue }
                if let id = task.id {
                    deletedUUIDs.append(id)
                }
                viewContext.delete(task)
                deletedTasks.append(task)
            }
        }

        if !deletedTasks.isEmpty {
            if viewContext.inkSlateSave(module: "To-Do") {
                TodoNotificationScheduler.cancel(for: deletedUUIDs)
            } else {
                for task in deletedTasks {
                    viewContext.refresh(task, mergeChanges: false)
                }
            }
        }
    }

    private func removeIncompleteClones(of task: TodoTask) {
        guard let tab = task.tab else { return }
        let request: NSFetchRequest<TodoTask> = TodoTask.fetchRequest()
        request.predicate = NSPredicate(
            format: "tab == %@ AND isCompleted == NO AND title == %@ AND recurrenceRule == %@ AND SELF != %@",
            tab,
            task.title ?? "",
            task.recurrenceRule ?? "",
            task
        )
        guard let clones = try? viewContext.fetch(request) else { return }
        for clone in clones where isLegacyRecurringClone(clone, of: task) {
            TodoNotificationScheduler.cancel(for: clone.id)
            viewContext.delete(clone)
        }
    }

    private func isLegacyRecurringClone(_ candidate: TodoTask, of original: TodoTask) -> Bool {
        let originalNotes = (original.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateNotes = (candidate.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard originalNotes == candidateNotes else { return false }

        guard let originalCreated = original.createdDate,
              let candidateCreated = candidate.createdDate,
              abs(candidateCreated.timeIntervalSince(originalCreated)) <= 5 else {
            return false
        }
        return true
    }

    private func recurringIdentityKey(for task: TodoTask) -> String {
        let tabID = task.tab?.objectID.uriRepresentation().absoluteString ?? "nil"
        let title = task.title ?? ""
        let rule = task.recurrenceRule ?? task.recurrenceType ?? ""
        let notes = (task.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(tabID)|\(title)|\(rule)|\(notes)"
    }
}

// MARK: - Inline Add Task Row

struct InlineAddTaskRow: View {
    @Binding var title: String
    var onSubmit: (_ keepEditing: Bool) -> Void
    var onCancel: () -> Void

    @FocusState private var isFocused: Bool

    private var hasContent: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(alignment: .center, spacing: DesignSystem.Spacing.md) {
            Image(systemName: "circle")
                .font(.system(size: 22))
                .foregroundColor(DesignSystem.Colors.textTertiary)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)

            TextField("", text: $title, prompt: Text("New Task"))
                .textFieldStyle(.plain)
                .focused($isFocused)
                .font(DesignSystem.Typography.body)
                .submitLabel(.done)
                .onSubmit {
                    if hasContent {
                        onSubmit(true)
                        isFocused = true
                    } else {
                        onCancel()
                    }
                }

            if hasContent {
                Button {
                    onSubmit(false)
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundColor(DesignSystem.Colors.accent)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add task")
            }

            Button {
                onCancel()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundColor(DesignSystem.Colors.textTertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel new task")
        }
        .padding(DesignSystem.Spacing.md)
        .minimalistCard(.outlined)
        .task {
            isFocused = true
        }
    }
}

// MARK: - Task List (predicate-scoped fetch)

private struct TodoTaskListView: View {
    @Environment(\.managedObjectContext) private var viewContext

    private let selectedTab: TodoTab
    @Binding var isAddingInline: Bool
    let onEditTask: (TodoTask) -> Void

    @FetchRequest private var tasks: FetchedResults<TodoTask>
    @State private var inlineTitle = ""
    @State private var taskPendingDelete: TodoTask?
    @State private var showingDeleteTaskConfirmation = false

    init(selectedTab: TodoTab, isAddingInline: Binding<Bool>, onEditTask: @escaping (TodoTask) -> Void) {
        self.selectedTab = selectedTab
        self._isAddingInline = isAddingInline
        self.onEditTask = onEditTask

        let request: NSFetchRequest<TodoTask> = TodoTask.fetchRequest()
        request.predicate = NSPredicate(format: "tab == %@", selectedTab)
        request.sortDescriptors = [
            NSSortDescriptor(keyPath: \TodoTask.isCompleted, ascending: true),
            NSSortDescriptor(keyPath: \TodoTask.sortOrder, ascending: true),
            NSSortDescriptor(
                key: "title",
                ascending: true,
                selector: #selector(NSString.localizedCaseInsensitiveCompare(_:))
            )
        ]
        request.fetchBatchSize = 40

        _tasks = FetchRequest(fetchRequest: request, animation: .default)
    }

    var body: some View {
        VStack(spacing: 0) {
            if isAddingInline {
                InlineAddTaskRow(
                    title: $inlineTitle,
                    onSubmit: { keepEditing in
                        submitInlineTask(keepEditing: keepEditing)
                    },
                    onCancel: {
                        inlineTitle = ""
                        isAddingInline = false
                    }
                )
                .padding(.horizontal, DesignSystem.Spacing.lg)
                .padding(.top, DesignSystem.Spacing.md)
                .padding(.bottom, 4)
            }

            List {
                if tasks.isEmpty && !isAddingInline {
                    EmptyTaskStateView(selectedTab: selectedTab, onCreate: { isAddingInline = true })
                        .frame(maxWidth: .infinity)
                        .listRowInsets(EdgeInsets(top: 40, leading: DesignSystem.Spacing.lg, bottom: 8, trailing: DesignSystem.Spacing.lg))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else {
                    ForEach(tasks) { task in
                        TodoTaskRow(
                            task: task,
                            onRequestDelete: { pending in
                                taskPendingDelete = pending
                                showingDeleteTaskConfirmation = true
                            }
                        )
                        .id(task.objectID)
                        .listRowInsets(EdgeInsets(top: 4, leading: DesignSystem.Spacing.lg, bottom: 4, trailing: DesignSystem.Spacing.lg))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            onEditTask(task)
                        }
                    }
                    .onMove(perform: moveTasks)
                }
            }
            .listStyle(.plain)
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .scrollContentBackground(.hidden)
            .background(DesignSystem.Colors.background)
            .refreshable {
                PersistenceController.shared.refreshFromCloud()
            }
        }
        #if os(macOS)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
                .fontWeight(.bold)
            }
            #endif
        }
        .onChange(of: isAddingInline) { _, adding in
            if !adding {
                inlineTitle = ""
            }
        }
        .alert("Delete Task", isPresented: $showingDeleteTaskConfirmation) {
            Button("Cancel", role: .cancel) {
                taskPendingDelete = nil
            }
            Button("Delete", role: .destructive) {
                if let task = taskPendingDelete {
                    deleteTask(task)
                }
                taskPendingDelete = nil
            }
        } message: {
            Text("Delete \"\(taskPendingDelete?.title ?? "this task")\"? This cannot be undone.")
        }
    }

    private func submitInlineTask(keepEditing: Bool) {
        let trimmed = inlineTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            inlineTitle = ""
            isAddingInline = false
            return
        }

        let now = Date()
        let incompleteTasks = tasks.filter { !$0.isCompleted }
        let hasCustomOrder = incompleteTasks.contains { $0.sortOrder > 0 }
        let nextOrder: Int16 = hasCustomOrder
            ? min(Int16.max, (incompleteTasks.map(\.sortOrder).max() ?? 0) + 1)
            : 0

        let newTask = TodoTask(context: viewContext)
        newTask.title = trimmed
        newTask.tab = selectedTab
        newTask.id = UUID()
        newTask.createdDate = now
        newTask.modifiedDate = now
        newTask.isCompleted = false
        newTask.sortOrder = nextOrder

        if viewContext.inkSlateSave(module: "To-Do") {
            inlineTitle = ""
            if !keepEditing {
                isAddingInline = false
            }
        } else {
            viewContext.delete(newTask)
        }
    }

    private func moveTasks(from source: IndexSet, to destination: Int) {
        var reordered = Array(tasks)
        reordered.move(fromOffsets: source, toOffset: destination)

        let now = Date()
        let incomplete = reordered.filter { !$0.isCompleted }
        let completed = reordered.filter { $0.isCompleted }
        var changed: [TodoTask] = []

        for (index, task) in incomplete.enumerated() {
            let newOrder = Int16(min(index + 1, Int(Int16.max)))
            if task.sortOrder != newOrder {
                task.sortOrder = newOrder
                task.modifiedDate = now
                changed.append(task)
            }
        }

        for (index, task) in completed.enumerated() {
            let newOrder = Int16(min(index + 1, Int(Int16.max)))
            if task.sortOrder != newOrder {
                task.sortOrder = newOrder
                task.modifiedDate = now
                changed.append(task)
            }
        }

        guard !changed.isEmpty else { return }
        if !viewContext.inkSlateSave(module: "To-Do") {
            for task in changed {
                viewContext.refresh(task, mergeChanges: false)
            }
        }
    }

    private func deleteTask(_ task: TodoTask) {
        let taskID = task.id
        viewContext.delete(task)
        if viewContext.inkSlateSave(module: "To-Do") {
            TodoNotificationScheduler.cancel(for: taskID)
        } else {
            viewContext.refresh(task, mergeChanges: false)
        }
    }
}

// MARK: - Empty States

struct EmptyTodoStateView: View {
    let onCreate: () -> Void

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.xl) {
            Image(systemName: "list.bullet.rectangle.portrait")
                .font(.system(size: 44))
                .foregroundColor(DesignSystem.Colors.textTertiary)

            Text("No To-Do Lists")
                .font(DesignSystem.Typography.title2)
                .foregroundColor(DesignSystem.Colors.textPrimary)

            Text("Create your first list to get started.")
                .font(DesignSystem.Typography.body)
                .foregroundColor(DesignSystem.Colors.textSecondary)

            Button("Create List", action: onCreate)
                .minimalistButton(variant: .primary, size: .medium)
        }
        .padding(.horizontal, DesignSystem.Spacing.xxl)
    }
}

struct EmptyTaskStateView: View {
    let selectedTab: TodoTab
    let onCreate: () -> Void

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.lg) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 40))
                .foregroundColor(DesignSystem.Colors.textTertiary)

            Text("No tasks in \"\(selectedTab.name ?? "List")\"")
                .font(DesignSystem.Typography.title3)
                .foregroundColor(DesignSystem.Colors.textPrimary)

            Text("Tap below to add your first task.")
                .font(DesignSystem.Typography.body)
                .foregroundColor(DesignSystem.Colors.textSecondary)

            Button("Add Task", action: onCreate)
                .minimalistButton(variant: .secondary, size: .medium)
        }
    }
}

// MARK: - Tab Selector View

struct TabSelectorView: View {
    let tabs: [TodoTab]
    @Binding var selectedTab: TodoTab?
    let countRevision: Int
    let onAddTab: () -> Void
    let onEditTab: (TodoTab) -> Void
    let onDeleteTab: (TodoTab) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignSystem.Spacing.sm) {
                ForEach(tabs) { tab in
                    TabButtonView(
                        tab: tab,
                        isSelected: selectedTab?.objectID == tab.objectID,
                        countRevision: countRevision,
                        onTap: {
                            withAnimation(.easeInOut) {
                                selectedTab = tab
                                lightHaptic()
                            }
                        },
                        onEdit: { onEditTab(tab) },
                        onDelete: { onDeleteTab(tab) }
                    )
                }

                Button(action: onAddTab) {
                    Label("New List", systemImage: "plus.circle")
                        .labelStyle(.titleAndIcon)
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .padding(.horizontal, DesignSystem.Spacing.md)
                        .padding(.vertical, DesignSystem.Spacing.sm)
                        .background(DesignSystem.Colors.backgroundSecondary)
                        .cornerRadius(DesignSystem.CornerRadius.md)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, DesignSystem.Spacing.lg)
        }
        .padding(.vertical, DesignSystem.Spacing.sm)
        .background(DesignSystem.Colors.backgroundSecondary)
    }
}

// MARK: - Tab Button View

struct TabButtonView: View {
    @ObservedObject var tab: TodoTab
    @Environment(\.managedObjectContext) private var viewContext

    let isSelected: Bool
    let countRevision: Int
    let onTap: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    private var incompleteCount: Int {
        _ = countRevision
        guard !tab.isDeleted, tab.managedObjectContext != nil else { return 0 }
        let request: NSFetchRequest<TodoTask> = TodoTask.fetchRequest()
        request.predicate = NSPredicate(format: "tab == %@ AND isCompleted == NO", tab)
        return (try? viewContext.count(for: request)) ?? 0
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: DesignSystem.Spacing.xs) {
                Circle()
                    .fill(isSelected ? Color.white.opacity(0.92) : tab.colorValue)
                    .frame(width: 8, height: 8)

                Text(tab.name ?? "Unknown")
                    .font(DesignSystem.Typography.caption)
                    .fontWeight(.semibold)

                Text("\(incompleteCount)")
                    .font(DesignSystem.Typography.caption)
                    .fontWeight(.medium)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(isSelected ? Color.white.opacity(0.22) : DesignSystem.Colors.backgroundTertiary)
                    .foregroundColor(isSelected ? .white : DesignSystem.Colors.textSecondary)
                    .cornerRadius(DesignSystem.CornerRadius.xs)
            }
            .foregroundColor(isSelected ? .white : DesignSystem.Colors.textPrimary)
            .padding(.horizontal, DesignSystem.Spacing.md)
            .padding(.vertical, DesignSystem.Spacing.sm)
            .background(isSelected ? tab.colorValue : DesignSystem.Colors.surface)
            .cornerRadius(DesignSystem.CornerRadius.md)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(tab.name ?? "List"), \(incompleteCount) remaining")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Button("Edit List") { onEdit() }
            Button("Delete List", role: .destructive) {
                onDelete()
            }
        }
    }
}

// MARK: - Todo Task Row

struct TodoTaskRow: View {
    @ObservedObject var task: TodoTask
    @Environment(\.managedObjectContext) private var viewContext
    let onRequestDelete: (TodoTask) -> Void

    private var hasRecurrence: Bool {
        guard let recurrenceType = task.recurrenceType, !recurrenceType.isEmpty else {
            return false
        }
        return recurrenceType != "none"
    }

    private var decodedRule: RecurrenceRule? {
        guard hasRecurrence else { return nil }
        return RecurrenceRule.decode(from: task.recurrenceRule)
            ?? RecurrenceRule(type: task.recurrenceType ?? "daily")
    }

    private enum DueBadgeStyle {
        case overdue
        case today
        case tomorrow
        case upcoming
    }

    private func dueStatus(for dueDate: Date) -> (label: String, style: DueBadgeStyle) {
        let cal = Calendar.autoupdatingCurrent
        let hasTime = TodoNotificationScheduler.hasSpecificTime(for: task)
        let timeSuffix = hasTime ? " · \(dueDate.formatted(date: .omitted, time: .shortened))" : ""
        let now = Date()

        let isOverdue: Bool
        if task.isCompleted {
            isOverdue = false
        } else if hasTime {
            isOverdue = dueDate < now
        } else {
            isOverdue = cal.startOfDay(for: dueDate) < cal.startOfDay(for: now)
        }

        if isOverdue {
            let dateStr = cal.isDateInToday(dueDate)
                ? "Today"
                : dueDate.formatted(.dateTime.month(.abbreviated).day())
            return ("Overdue · \(dateStr)\(timeSuffix)", .overdue)
        }

        if cal.isDateInToday(dueDate) {
            return ("Today\(timeSuffix)", .today)
        }

        if cal.isDateInTomorrow(dueDate) {
            return ("Tomorrow\(timeSuffix)", .tomorrow)
        }

        return ("\(dueDate.formatted(date: .abbreviated, time: .omitted))\(timeSuffix)", .upcoming)
    }

    private func dueBadgeColors(for style: DueBadgeStyle) -> (fg: Color, bg: Color) {
        switch style {
        case .overdue:
            return (DesignSystem.Colors.error, DesignSystem.Colors.error.opacity(0.14))
        case .today:
            return (DesignSystem.Colors.warning, DesignSystem.Colors.warning.opacity(0.14))
        case .tomorrow:
            return (DesignSystem.Colors.info, DesignSystem.Colors.info.opacity(0.12))
        case .upcoming:
            return (DesignSystem.Colors.textSecondary, DesignSystem.Colors.backgroundSecondary)
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: DesignSystem.Spacing.md) {
            Button {
                toggleTaskCompletion(animation: .spring(response: 0.25, dampingFraction: 0.8))
                lightHaptic()
            } label: {
                Image(systemName: task.isCompleted ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundColor(task.isCompleted ? DesignSystem.Colors.success : DesignSystem.Colors.textTertiary)
                    .frame(width: 24, height: 24)
                    .padding(10) // 24 + 20 = 44x44 touch target
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.leading, -10)
            .padding(.top, -6)
            .accessibilityLabel(task.title ?? "Task")
            .accessibilityValue(task.isCompleted ? "Completed" : "Incomplete")
            .accessibilityHint(task.isCompleted ? "Double tap to mark incomplete" : "Double tap to mark complete")

            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                Text(task.title ?? "Untitled")
                    .font(DesignSystem.Typography.body)
                    .fontWeight(.medium)
                    .foregroundColor(task.isCompleted ? DesignSystem.Colors.textSecondary : DesignSystem.Colors.textPrimary)
                    .strikethrough(task.isCompleted)

                if let notes = task.notes, !notes.isEmpty {
                    Text(notes)
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .lineLimit(3)
                }

                if task.dueDate != nil || hasRecurrence {
                    HStack(spacing: DesignSystem.Spacing.sm) {
                        if let dueDate = task.dueDate {
                            let status = dueStatus(for: dueDate)
                            let colors = dueBadgeColors(for: status.style)
                            HStack(spacing: 4) {
                                Image(systemName: status.style == .overdue ? "exclamationmark.circle.fill" : "calendar")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(status.label)
                                    .font(.system(size: 11, weight: status.style == .upcoming ? .medium : .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundColor(colors.fg)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule()
                                    .fill(colors.bg)
                            )
                        }

                        if let rule = decodedRule {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10, weight: .semibold))
                                if task.dueDate == nil, let nextDue = task.nextDueDate {
                                    Text("\(rule.badgeLabel) · Next \(nextDue.formatted(.dateTime.month(.abbreviated).day()))")
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(1)
                                } else {
                                    Text(rule.badgeLabel)
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(1)
                                }
                            }
                            .foregroundColor(DesignSystem.Colors.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule()
                                    .fill(DesignSystem.Colors.accent.opacity(0.12))
                            )
                        }
                    }
                    .padding(.top, 2)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(DesignSystem.Spacing.md)
        .minimalistCard(.outlined)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                onRequestDelete(task)
            } label: {
                Label("Delete", systemImage: "trash")
            }

            Button {
                withAnimation {
                    toggleTaskCompletion(animation: nil)
                    lightHaptic()
                }
            } label: {
                Label(
                    task.isCompleted ? "Incomplete" : "Complete",
                    systemImage: task.isCompleted ? "arrow.uturn.backward" : "checkmark"
                )
            }
            .tint(task.isCompleted ? DesignSystem.Colors.warning : DesignSystem.Colors.success)
        }
        .contextMenu {
            Button {
                withAnimation {
                    toggleTaskCompletion(animation: nil)
                    lightHaptic()
                }
            } label: {
                Label(
                    task.isCompleted ? "Mark Incomplete" : "Mark Complete",
                    systemImage: task.isCompleted ? "arrow.uturn.backward" : "checkmark"
                )
            }
            Button(role: .destructive) {
                onRequestDelete(task)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func toggleTaskCompletion(animation: Animation?) {
        let now = Date()
        let applyToggle = {
            task.isCompleted.toggle()
            task.completedDate = task.isCompleted ? now : nil
            task.modifiedDate = now

            if task.isCompleted, let rule = decodedRule {
                task.nextDueDate = rule.nextScheduledOccurrence(
                    afterCompletion: now,
                    originalDueDate: task.dueDate,
                    calendar: .autoupdatingCurrent
                )
            }
        }

        if let animation {
            withAnimation(animation) { applyToggle() }
        } else {
            applyToggle()
        }

        if viewContext.inkSlateSave(module: "To-Do") {
            TodoNotificationScheduler.syncNotification(for: task)
        } else {
            viewContext.refresh(task, mergeChanges: false)
        }
    }
}

// MARK: - Add/Edit Task View

struct AddTodoTaskView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    let selectedTab: TodoTab?
    let availableTabs: [TodoTab]
    let taskToEdit: TodoTask?

    @State private var title = ""
    @State private var notes = ""
    @State private var selectedTabID: NSManagedObjectID?
    @State private var showingValidationError = false
    @State private var validationMessage = ""
    @State private var showingDeleteConfirmation = false

    @State private var dueDate: Date = Date()
    @State private var hasDueDate = false
    @State private var hasDueTime = false
    @State private var dueTime: Date = Calendar.autoupdatingCurrent.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()

    @State private var hasRecurrence = false
    @State private var recurrenceType = "daily"
    @State private var selectedWeekdays: Set<Int> = []
    @State private var customInterval = 1

    private var trimmedAddTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct LocalizedWeekdayOption: Identifiable {
        let weekday: Int // 1 = Sunday ... 7 = Saturday (Calendar.Component.weekday)
        let shortLabel: String
        let fullName: String
        var id: Int { weekday }
    }

    private var orderedWeekdayOptions: [LocalizedWeekdayOption] {
        let cal = Calendar.autoupdatingCurrent
        let shortSymbols = cal.shortWeekdaySymbols
        let fullSymbols = cal.weekdaySymbols
        let start = max(1, min(cal.firstWeekday, 7))
        return (0..<7).map { offset in
            let weekday = ((start - 1 + offset) % 7) + 1
            let idx = weekday - 1
            let short = shortSymbols.indices.contains(idx) ? shortSymbols[idx] : "\(weekday)"
            let full = fullSymbols.indices.contains(idx) ? fullSymbols[idx] : short
            return LocalizedWeekdayOption(weekday: weekday, shortLabel: short, fullName: full)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.lg) {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                        Text("Task Details")
                            .font(DesignSystem.Typography.headline)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        VStack(spacing: DesignSystem.Spacing.lg) {
                            VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                                Text("Title")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)

                                TextField("Enter task title", text: $title)
                                    .font(DesignSystem.Typography.body)
                                    .padding(DesignSystem.Spacing.md)
                                    .background(DesignSystem.Colors.backgroundSecondary)
                                    .cornerRadius(DesignSystem.CornerRadius.sm)
                            }

                            VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                                Text("Notes")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)

                                TextField("Add notes (optional)", text: $notes, axis: .vertical)
                                    .font(DesignSystem.Typography.body)
                                    .lineLimit(3...6)
                                    .padding(DesignSystem.Spacing.md)
                                    .background(DesignSystem.Colors.backgroundSecondary)
                                    .cornerRadius(DesignSystem.CornerRadius.sm)
                            }
                        }
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(DesignSystem.CornerRadius.md)

                    if availableTabs.isEmpty {
                        VStack(spacing: DesignSystem.Spacing.md) {
                            Text("No lists available")
                                .font(DesignSystem.Typography.body)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                            Text("Create a to-do list before adding tasks.")
                                .font(DesignSystem.Typography.caption)
                                .foregroundColor(DesignSystem.Colors.textTertiary)
                        }
                        .padding(DesignSystem.Spacing.lg)
                        .frame(maxWidth: .infinity)
                        .background(DesignSystem.Colors.backgroundSecondary)
                        .cornerRadius(DesignSystem.CornerRadius.md)
                    } else {
                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                            Text("List")
                                .font(DesignSystem.Typography.headline)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            Picker("List", selection: $selectedTabID) {
                                ForEach(availableTabs, id: \.objectID) { tab in
                                    Text(tab.name ?? "Untitled List")
                                        .tag(Optional(tab.objectID))
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(DesignSystem.Spacing.lg)
                        .background(DesignSystem.Colors.surface)
                        .cornerRadius(DesignSystem.CornerRadius.md)
                    }

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                        HStack {
                            Text("Due Date")
                                .font(DesignSystem.Typography.headline)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                            Spacer()
                            Toggle("", isOn: $hasDueDate)
                                .labelsHidden()
                                .accessibilityLabel("Enable due date")
                        }

                        if hasDueDate {
                            DatePicker("Date", selection: $dueDate, displayedComponents: [.date])
                                .datePickerStyle(.compact)
                                .environment(\.calendar, .autoupdatingCurrent)
                                .environment(\.timeZone, .autoupdatingCurrent)

                            Divider()

                            HStack {
                                Text("Due Time")
                                    .font(DesignSystem.Typography.subheadline)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                                Spacer()
                                Toggle("", isOn: $hasDueTime)
                                    .labelsHidden()
                                    .accessibilityLabel("Enable due time")
                            }

                            if hasDueTime {
                                DatePicker("Time", selection: $dueTime, displayedComponents: [.hourAndMinute])
                                    .datePickerStyle(.compact)
                                    .environment(\.calendar, .autoupdatingCurrent)
                                    .environment(\.timeZone, .autoupdatingCurrent)
                            }
                        }
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(DesignSystem.CornerRadius.md)
                    .onChange(of: hasDueDate) { _, enabled in
                        if !enabled {
                            hasDueTime = false
                        }
                    }

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                        HStack {
                            Text("Recurrence")
                                .font(DesignSystem.Typography.headline)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                            Spacer()
                            Toggle("", isOn: $hasRecurrence)
                                .labelsHidden()
                                .accessibilityLabel("Enable recurrence")
                        }

                        if hasRecurrence {
                            VStack(spacing: DesignSystem.Spacing.md) {
                                Picker("Recurrence Type", selection: $recurrenceType) {
                                    Text("Daily").tag("daily")
                                    Text("Weekly").tag("weekly")
                                    Text("Monthly").tag("monthly")
                                    Text("Custom").tag("custom")
                                }
                                .pickerStyle(.segmented)

                                if recurrenceType == "weekly" {
                                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                                        Text("Select Days")
                                            .font(DesignSystem.Typography.caption)
                                            .foregroundColor(DesignSystem.Colors.textSecondary)

                                        HStack(spacing: 4) {
                                            ForEach(orderedWeekdayOptions) { option in
                                                let isPicked = selectedWeekdays.contains(option.weekday)
                                                Button {
                                                    if isPicked {
                                                        selectedWeekdays.remove(option.weekday)
                                                    } else {
                                                        selectedWeekdays.insert(option.weekday)
                                                    }
                                                } label: {
                                                    Text(option.shortLabel)
                                                        .font(.system(size: 12, weight: .semibold))
                                                        .lineLimit(1)
                                                        .minimumScaleFactor(0.7)
                                                        .foregroundColor(isPicked ? DesignSystem.Colors.textInverse : DesignSystem.Colors.textPrimary)
                                                        .frame(maxWidth: .infinity, minHeight: 38)
                                                        .background(isPicked ? DesignSystem.Colors.accent : DesignSystem.Colors.backgroundSecondary)
                                                        .cornerRadius(DesignSystem.CornerRadius.sm)
                                                }
                                                .buttonStyle(.plain)
                                                .accessibilityLabel(option.fullName)
                                                .accessibilityValue(isPicked ? "Selected" : "Not selected")
                                            }
                                        }
                                    }
                                }

                                if recurrenceType == "custom" {
                                    HStack {
                                        Text("Every \(customInterval) day\(customInterval == 1 ? "" : "s")")
                                            .font(DesignSystem.Typography.callout)
                                            .foregroundColor(DesignSystem.Colors.textPrimary)
                                        Spacer()
                                        Stepper("", value: $customInterval, in: 1...365)
                                            .labelsHidden()
                                    }
                                }
                            }
                        }
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(DesignSystem.CornerRadius.md)

                    Button {
                        saveTask()
                    } label: {
                        Text(taskToEdit != nil ? "Save Changes" : "Add Task")
                            .font(DesignSystem.Typography.headline)
                            .foregroundColor(trimmedAddTitle.isEmpty ? .white : DesignSystem.Colors.textInverse)
                            .frame(maxWidth: .infinity)
                            .padding(DesignSystem.Spacing.lg)
                            .background(trimmedAddTitle.isEmpty ? DesignSystem.Colors.textTertiary : DesignSystem.Colors.accent)
                            .cornerRadius(DesignSystem.CornerRadius.md)
                    }
                    .buttonStyle(.plain)
                    .disabled(trimmedAddTitle.isEmpty || availableTabs.isEmpty)

                    if taskToEdit != nil {
                        Button(role: .destructive) {
                            showingDeleteConfirmation = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "trash")
                                Text("Delete Task")
                            }
                            .font(DesignSystem.Typography.headline)
                            .foregroundColor(DesignSystem.Colors.error)
                            .frame(maxWidth: .infinity)
                            .padding(DesignSystem.Spacing.md)
                            .background(DesignSystem.Colors.error.opacity(0.12))
                            .cornerRadius(DesignSystem.CornerRadius.md)
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, DesignSystem.Spacing.lg)
                    }
                }
                .padding(DesignSystem.Spacing.lg)
            }
            .navigationTitle(taskToEdit != nil ? "Edit Task" : "Add Task")
            .inlineNavigationTitle()
            .toolbar {
                #if os(iOS)
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                    .fontWeight(.bold)
                }
                #endif

                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundColor(DesignSystem.Colors.accent)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button(taskToEdit != nil ? "Save" : "Add") {
                        saveTask()
                    }
                    .fontWeight(.semibold)
                    .disabled(trimmedAddTitle.isEmpty || availableTabs.isEmpty)
                }
            }
            .alert("Check Task Details", isPresented: $showingValidationError) {
                Button("OK", role: .cancel) { validationMessage = "" }
            } message: {
                Text(validationMessage)
            }
            .alert("Delete Task", isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) { }
                Button("Delete", role: .destructive) {
                    deleteExistingTask()
                }
            } message: {
                Text("Delete \"\(taskToEdit?.title ?? "this task")\"? This cannot be undone.")
            }
            .inkSlateFormContainer()
        }
        .onAppear {
            loadInitialState()
        }
    }

    private func loadInitialState() {
        let cal = Calendar.autoupdatingCurrent
        if let taskToEdit {
            title = taskToEdit.title ?? ""
            notes = taskToEdit.notes ?? ""
            selectedTabID = taskToEdit.tab?.objectID ?? selectedTab?.objectID ?? availableTabs.first?.objectID

            if let due = taskToEdit.dueDate {
                hasDueDate = true
                dueDate = due
                let timed = TodoNotificationScheduler.hasSpecificTime(for: taskToEdit)
                hasDueTime = timed
                dueTime = timed
                    ? due
                    : (cal.date(bySettingHour: 9, minute: 0, second: 0, of: due) ?? due)
            }

            // Legacy tasks may store "" or "none" for non-recurring; don't turn them into recurring ones.
            if let type = taskToEdit.recurrenceType, !type.isEmpty, type != "none" {
                hasRecurrence = true
                recurrenceType = type

                if let rule = RecurrenceRule.decode(from: taskToEdit.recurrenceRule) {
                    if type == "weekly" {
                        selectedWeekdays = Set(rule.weekdays ?? [])
                    } else if type == "custom" {
                        customInterval = max(1, rule.interval ?? 1)
                    }
                }
            }
        } else {
            selectedTabID = selectedTab?.objectID ?? availableTabs.first?.objectID
        }
    }

    private func combinedDueDate() -> Date? {
        guard hasDueDate else { return nil }
        let cal = Calendar.autoupdatingCurrent
        if hasDueTime {
            var comps = cal.dateComponents([.year, .month, .day], from: dueDate)
            let timeComps = cal.dateComponents([.hour, .minute], from: dueTime)
            comps.hour = timeComps.hour
            comps.minute = timeComps.minute
            comps.second = 0
            return cal.date(from: comps) ?? dueDate
        }
        return cal.startOfDay(for: dueDate)
    }

    private func saveTask() {
        validationMessage = ""
        let trimmedTitle = trimmedAddTitle
        guard !trimmedTitle.isEmpty else { return }

        guard !availableTabs.isEmpty else {
            validationMessage = "Create a list before adding tasks."
            showingValidationError = true
            return
        }

        if hasRecurrence && recurrenceType == "weekly" && selectedWeekdays.isEmpty {
            validationMessage = "Select at least one weekday for a weekly recurrence."
            showingValidationError = true
            return
        }

        let resolvedTabID = selectedTabID ?? availableTabs.first?.objectID
        guard let tabID = resolvedTabID,
              let tab = availableTabs.first(where: { $0.objectID == tabID }) else {
            validationMessage = "No list available to add task to."
            showingValidationError = true
            return
        }

        let cal = Calendar.autoupdatingCurrent
        let now = Date()
        let isNewTask = (taskToEdit == nil)
        let task = taskToEdit ?? TodoTask(context: viewContext)

        task.title = trimmedTitle
        task.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        task.tab = tab
        task.modifiedDate = now

        if isNewTask {
            task.id = UUID()
            task.createdDate = now
            task.isCompleted = false
            let orderRequest: NSFetchRequest<TodoTask> = TodoTask.fetchRequest()
            orderRequest.predicate = NSPredicate(format: "tab == %@ AND isCompleted == NO AND sortOrder > 0", tab)
            orderRequest.sortDescriptors = [NSSortDescriptor(keyPath: \TodoTask.sortOrder, ascending: false)]
            orderRequest.fetchLimit = 1
            if let highest = (try? viewContext.fetch(orderRequest))?.first {
                task.sortOrder = min(Int16.max, highest.sortOrder + 1)
            } else {
                task.sortOrder = 0
            }
        } else if task.id == nil {
            task.id = UUID()
        }

        let resolvedDue = combinedDueDate()
        task.dueDate = resolvedDue

        if hasRecurrence {
            task.recurrenceType = recurrenceType

            var rule = RecurrenceRule(type: recurrenceType)
            if recurrenceType == "weekly" {
                rule.weekdays = Array(selectedWeekdays).sorted()
            } else if recurrenceType == "custom" {
                rule.interval = max(1, customInterval)
            } else if recurrenceType == "monthly" {
                let anchorDate = resolvedDue ?? now
                rule.anchorDay = cal.component(.day, from: anchorDate)
            }

            task.recurrenceRule = rule.encodeToString()
            // Do NOT force `dueDate` on if the user intentionally left Due Date OFF.
            let anchor = resolvedDue ?? now
            task.nextDueDate = rule.nextDueDate(from: anchor, calendar: cal)
        } else {
            task.recurrenceType = nil
            task.recurrenceRule = nil
            task.nextDueDate = nil
        }

        if viewContext.inkSlateSave(module: "To-Do") {
            TodoNotificationScheduler.setHasSpecificTime(hasDueDate && hasDueTime, for: task.id)
            TodoNotificationScheduler.syncNotification(for: task)
            dismiss()
        } else {
            if isNewTask {
                viewContext.delete(task)
            } else {
                viewContext.refresh(task, mergeChanges: false)
            }
        }
    }

    private func deleteExistingTask() {
        guard let task = taskToEdit else { return }
        let taskID = task.id
        viewContext.delete(task)
        if viewContext.inkSlateSave(module: "To-Do") {
            TodoNotificationScheduler.cancel(for: taskID)
            dismiss()
        } else {
            viewContext.refresh(task, mergeChanges: false)
        }
    }
}

// MARK: - Add Todo Tab View

struct AddTodoTabView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    @State private var tabName = ""
    @State private var selectedColor: Color = .blue

    private var trimmedTabName: String {
        tabName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private let availableColors: [Color] = [
        .blue, .green, .orange, .red, .purple, .pink, .cyan, .mint, .indigo, .brown
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: DesignSystem.Spacing.xl) {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                    Text("List Name")
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.medium)
                        .foregroundColor(DesignSystem.Colors.textPrimary)

                    TextField("Enter list name", text: $tabName)
                        .font(DesignSystem.Typography.body)
                        .padding(DesignSystem.Spacing.md)
                        .background(DesignSystem.Colors.surface)
                        .cornerRadius(DesignSystem.CornerRadius.sm)
                }

                VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                    Text("Color")
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.medium)
                        .foregroundColor(DesignSystem.Colors.textPrimary)

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: DesignSystem.Spacing.md) {
                        ForEach(availableColors, id: \.self) { color in
                            Button {
                                selectedColor = color
                            } label: {
                                Circle()
                                    .fill(color)
                                    .frame(width: 40, height: 40)
                                    .overlay(
                                        Circle()
                                            .stroke(Color.white, lineWidth: selectedColor == color ? 3 : 1)
                                    )
                                    .scaleEffect(selectedColor == color ? 1.1 : 1.0)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Spacer()

                Button {
                    createTab()
                } label: {
                    Text("Create List")
                        .font(DesignSystem.Typography.headline)
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(DesignSystem.Spacing.lg)
                        .background(trimmedTabName.isEmpty ? DesignSystem.Colors.textTertiary : selectedColor)
                        .cornerRadius(DesignSystem.CornerRadius.md)
                }
                .buttonStyle(.plain)
                .disabled(trimmedTabName.isEmpty)
            }
            .padding(DesignSystem.Spacing.lg)
            .navigationTitle("New List")
            .inlineNavigationTitle()
            .toolbar {
                #if os(iOS)
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                    .fontWeight(.bold)
                }
                #endif
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                }
            }
            .inkSlateFormContainer()
        }
    }

    private func createTab() {
        let trimmed = trimmedTabName
        guard !trimmed.isEmpty else { return }

        let newTab = TodoTab(context: viewContext)
        newTab.name = trimmed
        newTab.color = getColorString(from: selectedColor)
        newTab.id = UUID()
        newTab.createdDate = Date()
        newTab.modifiedDate = Date()

        if viewContext.inkSlateSave(module: "To-Do") {
            dismiss()
        } else {
            viewContext.delete(newTab)
        }
    }

    private func getColorString(from color: Color) -> String {
        if color == .blue { return "blue" }
        if color == .green { return "green" }
        if color == .orange { return "orange" }
        if color == .red { return "red" }
        if color == .purple { return "purple" }
        if color == .pink { return "pink" }
        if color == .cyan { return "cyan" }
        if color == .mint { return "mint" }
        if color == .indigo { return "indigo" }
        if color == .brown { return "brown" }
        return "blue"
    }
}

// MARK: - Edit Todo Tab View

struct EditTodoTabView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    let tab: TodoTab
    @State private var tabName: String
    @State private var selectedColor: Color
    @State private var showingDeleteConfirmation = false

    private var trimmedTabName: String {
        tabName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private let availableColors: [Color] = [
        .blue, .green, .orange, .red, .purple, .pink, .cyan, .mint, .indigo, .brown
    ]

    init(tab: TodoTab) {
        self.tab = tab
        self._tabName = State(initialValue: tab.name ?? "")
        self._selectedColor = State(initialValue: tab.colorValue)
    }

    private var tabTaskCount: Int {
        let request: NSFetchRequest<TodoTask> = TodoTask.fetchRequest()
        request.predicate = NSPredicate(format: "tab == %@", tab)
        return (try? viewContext.count(for: request)) ?? 0
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: DesignSystem.Spacing.xl) {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                    Text("List Name")
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.medium)
                        .foregroundColor(DesignSystem.Colors.textPrimary)

                    TextField("Enter list name", text: $tabName)
                        .font(DesignSystem.Typography.body)
                        .padding(DesignSystem.Spacing.md)
                        .background(DesignSystem.Colors.surface)
                        .cornerRadius(DesignSystem.CornerRadius.sm)
                }

                VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                    Text("Color")
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.medium)
                        .foregroundColor(DesignSystem.Colors.textPrimary)

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: DesignSystem.Spacing.md) {
                        ForEach(availableColors, id: \.self) { color in
                            Button {
                                selectedColor = color
                            } label: {
                                Circle()
                                    .fill(color)
                                    .frame(width: 40, height: 40)
                                    .overlay(
                                        Circle()
                                            .stroke(Color.white, lineWidth: selectedColor == color ? 3 : 1)
                                    )
                                    .scaleEffect(selectedColor == color ? 1.1 : 1.0)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Button {
                    showingDeleteConfirmation = true
                } label: {
                    Text("Delete List")
                        .font(DesignSystem.Typography.body)
                        .foregroundColor(DesignSystem.Colors.error)
                        .frame(maxWidth: .infinity)
                        .padding(DesignSystem.Spacing.md)
                        .background(DesignSystem.Colors.error.opacity(0.1))
                        .cornerRadius(DesignSystem.CornerRadius.sm)
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    saveChanges()
                } label: {
                    Text("Save Changes")
                        .font(DesignSystem.Typography.headline)
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(DesignSystem.Spacing.lg)
                        .background(trimmedTabName.isEmpty ? DesignSystem.Colors.textTertiary : selectedColor)
                        .cornerRadius(DesignSystem.CornerRadius.md)
                }
                .buttonStyle(.plain)
                .disabled(trimmedTabName.isEmpty)
            }
            .padding(DesignSystem.Spacing.lg)
            .navigationTitle("Edit List")
            .inlineNavigationTitle()
            .toolbar {
                #if os(iOS)
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                    .fontWeight(.bold)
                }
                #endif
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                }
            }
            .alert("Delete List", isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) { }
                Button("Delete", role: .destructive) {
                    deleteTab()
                }
            } message: {
                let count = tabTaskCount
                if count > 0 {
                    let taskWord = count == 1 ? "task" : "tasks"
                    Text("Delete \"\(tab.name ?? "Unknown")\" and its \(count) \(taskWord)? This cannot be undone.")
                } else {
                    Text("Are you sure you want to delete \"\(tab.name ?? "Unknown")\"? This action cannot be undone.")
                }
            }
            .inkSlateFormContainer()
        }
    }

    private func saveChanges() {
        let trimmed = trimmedTabName
        guard !trimmed.isEmpty else { return }

        tab.name = trimmed
        tab.color = getColorString(from: selectedColor)
        tab.modifiedDate = Date()

        if viewContext.inkSlateSave(module: "To-Do") {
            dismiss()
        } else {
            viewContext.refresh(tab, mergeChanges: false)
        }
    }

    private func getColorString(from color: Color) -> String {
        if color == .blue { return "blue" }
        if color == .green { return "green" }
        if color == .orange { return "orange" }
        if color == .red { return "red" }
        if color == .purple { return "purple" }
        if color == .pink { return "pink" }
        if color == .cyan { return "cyan" }
        if color == .mint { return "mint" }
        if color == .indigo { return "indigo" }
        if color == .brown { return "brown" }
        return "blue"
    }

    private func deleteTab() {
        let fetchTasks: NSFetchRequest<TodoTask> = TodoTask.fetchRequest()
        fetchTasks.predicate = NSPredicate(format: "tab == %@", tab)
        let tasksToDelete = (try? viewContext.fetch(fetchTasks)) ?? []
        let taskUUIDs = tasksToDelete.compactMap(\.id)

        for task in tasksToDelete {
            viewContext.delete(task)
        }
        viewContext.delete(tab)

        if viewContext.inkSlateSave(module: "To-Do") {
            TodoNotificationScheduler.cancel(for: taskUUIDs)
            dismiss()
        } else {
            for task in tasksToDelete {
                viewContext.refresh(task, mergeChanges: false)
            }
            viewContext.refresh(tab, mergeChanges: false)
        }
    }
}
