import SwiftUI
import CoreData

// MARK: - Recurrence Helper

struct RecurrenceRule: Codable {
    var type: String
    var interval: Int?
    var weekdays: [Int]?

    private static let decoder: JSONDecoder = {
        JSONDecoder()
    }()

    static func decode(from ruleString: String?) -> RecurrenceRule? {
        guard let ruleString,
              let ruleData = ruleString.data(using: .utf8) else {
            return nil
        }
        return try? decoder.decode(RecurrenceRule.self, from: ruleData)
    }
    
    func nextDueDate(from currentDate: Date) -> Date? {
        let calendar = Calendar.current
        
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
            return calendar.date(byAdding: .month, value: 1, to: currentDate)
            
        case "custom":
            let intervalDays = max(1, interval ?? 1)
            return calendar.date(byAdding: .day, value: intervalDays, to: currentDate)
            
        default:
            return nil
        }
    }

    /// Advances from `anchor` by at least one occurrence until the resulting date is on or after `targetDate`.
    func nextDueDateOnOrAfter(_ targetDate: Date, anchoredTo anchor: Date) -> Date? {
        guard var candidate = nextDueDate(from: anchor) else { return nil }
        var iterations = 0
        let maxIterations = 5000
        while candidate < targetDate && iterations < maxIterations {
            guard let advanced = nextDueDate(from: candidate), advanced > candidate else {
                break
            }
            candidate = advanced
            iterations += 1
        }
        return candidate < targetDate ? targetDate : candidate
    }

    /// Next calendar day at local noon after a completion — when the task uncrosses.
    static func resetDate(afterCompletion completedDate: Date, calendar: Calendar = .current) -> Date {
        let nextDayStart = calendar.date(
            byAdding: .day,
            value: 1,
            to: calendar.startOfDay(for: completedDate)
        ) ?? completedDate.addingTimeInterval(86_400)
        return calendar.date(bySettingHour: 12, minute: 0, second: 0, of: nextDayStart) ?? nextDayStart
    }

    /// Next upcoming local noon from `date` (today if still before noon, otherwise tomorrow).
    static func nextCalendarNoon(after date: Date = Date(), calendar: Calendar = .current) -> Date {
        if let todayNoon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: date),
           date < todayNoon {
            return todayNoon
        }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: date) ?? date.addingTimeInterval(86_400)
        return calendar.date(bySettingHour: 12, minute: 0, second: 0, of: tomorrow) ?? tomorrow
    }
}

// MARK: - Color Conversion Extension
extension TodoTab {
    var colorValue: Color {
        guard let colorName = color else { return DesignSystem.Colors.accent }
        switch colorName.lowercased() {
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
        default: return DesignSystem.Colors.accent
        }
    }
}

// MARK: - Todo Main View

struct TodoMainView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @EnvironmentObject private var sharedState: SharedStateManager
    @FetchRequest(sortDescriptors: [NSSortDescriptor(keyPath: \TodoTab.createdDate, ascending: true)]) private var tabs: FetchedResults<TodoTab>
    
    @State private var selectedTab: TodoTab?
    @State private var isAddingInline = false
    @State private var forceSubmitInline = 0
    @State private var lastAddTaskTap: Date = .distantPast
    @State private var showingAddTab = false
    @State private var editingTab: TodoTab?
    @State private var tabPendingDelete: TodoTab?
    @State private var showingDeleteTabConfirmation = false
    @State private var editingTask: TodoTask?
    
    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                
                VStack(spacing: 0) {
                    if !tabs.isEmpty {
                        TabSelectorView(
                            tabs: Array(tabs),
                            selectedTab: $selectedTab,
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
                            forceSubmitInline: $forceSubmitInline,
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
                // The inline composer belongs to one tab's list; don't carry it over to another tab.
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
                        handleAddTaskTap()
                    } label: {
                        Image(systemName: "plus.circle.fill")
                    }
                    .tint(selectedTab?.colorValue ?? DesignSystem.Colors.accent)
                    .disabled(tabs.isEmpty)
                    .accessibilityLabel("New Task")
                }
            }
            .onAppear {
                if selectedTab == nil && !tabs.isEmpty {
                    selectedTab = tabs.first
                }
                resetCompletedRecurringTasksIfNeeded()
                cleanupRecurringDuplicatesIfNeeded()
            }
            .onChange(of: tabs.count) { _, _ in
                reconcileSelectedTab()
            }
            .onChange(of: tabs.first?.objectID) { _, _ in
                reconcileSelectedTab()
            }
            .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.didBecomeActive)) { _ in
                resetCompletedRecurringTasksIfNeeded()
                cleanupRecurringDuplicatesIfNeeded()
            }
            .task {
                while !Task.isCancelled {
                    resetCompletedRecurringTasksIfNeeded()
                    let delay = max(RecurrenceRule.nextCalendarNoon().timeIntervalSinceNow, 1)
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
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
                    .inkSlateSheetDetents([.fraction(0.5), .large])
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
                    .inkSlateSheetDetents([.fraction(0.5)])
                    #if os(iOS)
                    .presentationDragIndicator(.visible)
                    #endif
            }
        }
    }

    /// One click on the toolbar plus can be delivered twice when several
    /// buttons share a single toolbar item. Ignore that second delivery so
    /// it does not open a second composer or save a second task.
    private func handleAddTaskTap() {
        let now = Date()
        guard now.timeIntervalSince(lastAddTaskTap) > 0.35 else { return }
        lastAddTaskTap = now

        if isAddingInline {
            forceSubmitInline += 1
        } else {
            isAddingInline = true
        }
        lightHaptic()
    }

    private var deleteTabConfirmationMessage: Text {
        let name = tabPendingDelete?.name ?? "Unknown"
        let count = tabPendingDelete?.tasks?.count ?? 0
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
           tabs.contains(where: { $0.objectID == current.objectID }) {
            return
        }

        selectedTab = tabs.first
    }

    private func requestDeleteTab(_ tab: TodoTab) {
        tabPendingDelete = tab
        showingDeleteTabConfirmation = true
    }
    
    private func deleteTab(_ tab: TodoTab) {
        withAnimation {
            // Explicitly remove tasks so CloudKit sync is consistent with cascade.
            if let tasks = tab.tasks as? Set<TodoTask> {
                for task in tasks {
                    viewContext.delete(task)
                }
            }
            viewContext.delete(tab)
            if viewContext.inkSlateSave(module: "To-Do") {
                if selectedTab?.objectID == tab.objectID {
                    selectedTab = tabs.first(where: { $0.objectID != tab.objectID })
                }
            } else {
                viewContext.rollback()
            }
        }
    }

    /// Uncross recurring tasks the day after completion at local noon.
    private func resetCompletedRecurringTasksIfNeeded() {
        let request: NSFetchRequest<TodoTask> = TodoTask.fetchRequest()
        request.predicate = NSPredicate(
            format: "isCompleted == YES AND recurrenceType != nil AND recurrenceType != %@ AND recurrenceType != %@",
            "",
            "none"
        )

        guard let completedRecurring = try? viewContext.fetch(request) else { return }

        let now = Date()
        let todayStart = Calendar.current.startOfDay(for: now)
        var didChange = false

        for task in completedRecurring {
            let effectiveCompletedDate = task.completedDate ?? task.modifiedDate ?? Date.distantPast
            let resetAt = RecurrenceRule.resetDate(afterCompletion: effectiveCompletedDate)
            guard now >= resetAt else { continue }

            let originalDueDate = task.dueDate
            let originalCompletedDate = task.completedDate ?? task.modifiedDate

            // Drop incomplete clones spawned by the old duplicate-on-complete behavior.
            removeIncompleteClones(of: task)

            task.isCompleted = false
            task.completedDate = nil
            task.modifiedDate = now

            if let rule = RecurrenceRule.decode(from: task.recurrenceRule) {
                let next: Date
                if let anchor = originalDueDate ?? originalCompletedDate {
                    next = rule.nextDueDateOnOrAfter(todayStart, anchoredTo: anchor) ?? todayStart
                } else {
                    next = todayStart
                }
                task.dueDate = next
                task.nextDueDate = rule.nextDueDate(from: next)
            }

            didChange = true
        }

        if didChange {
            if !viewContext.inkSlateSave(module: "To-Do") {
                viewContext.rollback()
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

        var didChange = false
        for tasks in groups.values where tasks.count > 1 {
            let sorted = tasks.sorted { ($0.createdDate ?? .distantPast) < ($1.createdDate ?? .distantPast) }
            // The old duplicate-on-complete behaviour left a COMPLETED original plus incomplete clones.
            // Only treat a group as legacy duplicates when it has that shape AND matching notes/createdDate
            // so distinct user-created recurring tasks are never silently deleted.
            guard let keeper = sorted.first(where: \.isCompleted) else { continue }

            for task in sorted where task.objectID != keeper.objectID && !task.isCompleted {
                guard isLegacyRecurringClone(task, of: keeper) else { continue }
                viewContext.delete(task)
                didChange = true
            }
        }

        if didChange {
            if !viewContext.inkSlateSave(module: "To-Do") {
                viewContext.rollback()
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

// MARK: - Task List (predicate-scoped fetch)

struct InlineAddTaskRow: View {
    @Binding var title: String
    @Binding var isAddingInline: Bool
    var onReturnSubmit: () -> Void
    var onFocusLostSubmit: () -> Void

    @FocusState private var isFocused: Bool
    @State private var justSubmitted = false
    @State private var appearedAt = Date()

    var body: some View {
        HStack(alignment: .center, spacing: DesignSystem.Spacing.md) {
            Image(systemName: "circle")
                .font(.system(size: 22))
                .foregroundColor(DesignSystem.Colors.textTertiary)
                .frame(width: 24, height: 24)
            
            TextField("", text: $title, prompt: Text("New Task"))
                .focused($isFocused)
                .font(DesignSystem.Typography.body)
                .submitLabel(.done)
                .onSubmit {
                    justSubmitted = true
                    onReturnSubmit()
                    DispatchQueue.main.async {
                        isFocused = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            justSubmitted = false
                        }
                    }
                }
        }
        .padding(DesignSystem.Spacing.md)
        .minimalistCard(.outlined)
        .onAppear {
            appearedAt = Date()
            // Wait until the row is in the hierarchy before focusing, so the
            // initial focus change does not look like the user left the field.
            DispatchQueue.main.async {
                isFocused = true
            }
        }
        .onChange(of: isFocused) { _, focused in
            guard !focused, isAddingInline, !justSubmitted else { return }
            // Insertion steals and restores focus. Treat that as still editing.
            guard Date().timeIntervalSince(appearedAt) > 0.4 else {
                DispatchQueue.main.async { isFocused = true }
                return
            }
            onFocusLostSubmit()
        }
    }
}

private struct TodoTaskListView: View {
    @Environment(\.managedObjectContext) private var viewContext

    private let selectedTab: TodoTab
    @Binding var isAddingInline: Bool
    @Binding var forceSubmitInline: Int
    let onEditTask: (TodoTask) -> Void

    @FetchRequest private var tasks: FetchedResults<TodoTask>
    @State private var inlineTitle = ""

    init(selectedTab: TodoTab, isAddingInline: Binding<Bool>, forceSubmitInline: Binding<Int>, onEditTask: @escaping (TodoTask) -> Void) {
        self.selectedTab = selectedTab
        self._isAddingInline = isAddingInline
        self._forceSubmitInline = forceSubmitInline
        self.onEditTask = onEditTask

        let request: NSFetchRequest<TodoTask> = TodoTask.fetchRequest()
        request.predicate = NSPredicate(format: "tab == %@", selectedTab)
        request.sortDescriptors = [
            NSSortDescriptor(keyPath: \TodoTask.isCompleted, ascending: true),
            NSSortDescriptor(keyPath: \TodoTask.title, ascending: true)
        ]
        request.fetchBatchSize = 40

        _tasks = FetchRequest(fetchRequest: request, animation: .default)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Kept outside the List. A conditional row inside List is inserted
            // twice for a single plus tap on macOS.
            if isAddingInline {
                InlineAddTaskRow(
                    title: $inlineTitle,
                    isAddingInline: $isAddingInline,
                    onReturnSubmit: { submitInlineTask(keepEditing: true) },
                    onFocusLostSubmit: { submitInlineTask(keepEditing: false) }
                )
                .id("inline-add-task")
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
                        TodoTaskRow(task: task)
                            .id(task.objectID)
                            .listRowInsets(EdgeInsets(top: 4, leading: DesignSystem.Spacing.lg, bottom: 4, trailing: DesignSystem.Spacing.lg))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onEditTask(task)
                            }
                    }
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
        .onChange(of: forceSubmitInline) { _, _ in
            if isAddingInline {
                submitInlineTask(keepEditing: false)
            }
        }
        .onDisappear {
            if !inlineTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                submitInlineTask(keepEditing: false)
            }
        }
    }
    
    private enum InlineSubmitLock {
        static var signature: String?
        static var time: Date = .distantPast
    }

    private func submitInlineTask(keepEditing: Bool = false) {
        let trimmed = inlineTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            // Dismiss the inline editor if submitted while empty
            isAddingInline = false
            return
        }

        let now = Date()
        let signature = "\(selectedTab.objectID.uriRepresentation().absoluteString)|\(trimmed)"

        // Plus, return, and focus-loss can all fire for one gesture, sometimes
        // from a second copy of this view. Share the lock across those copies.
        if signature == InlineSubmitLock.signature && now.timeIntervalSince(InlineSubmitLock.time) < 0.6 {
            if !keepEditing { isAddingInline = false }
            return
        }

        InlineSubmitLock.signature = signature
        InlineSubmitLock.time = now
        
        let newTask = TodoTask(context: viewContext)
        newTask.title = trimmed
        newTask.tab = selectedTab
        newTask.id = UUID()
        newTask.createdDate = now
        newTask.modifiedDate = now
        newTask.isCompleted = false
        
        let success = viewContext.inkSlateSave(module: "To-Do")
        if success {
            inlineTitle = ""
            if !keepEditing {
                isAddingInline = false
            }
        } else {
            // Clean up the entity if save failed so it isn't saved later as a duplicate
            viewContext.delete(newTask)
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
    let onAddTab: () -> Void
    let onEditTab: (TodoTab) -> Void
    let onDeleteTab: (TodoTab) -> Void
    
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignSystem.Spacing.sm) {
                ForEach(tabs) { tab in
                    TabButtonView(
                        tab: tab,
                        isSelected: selectedTab === tab,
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
    let tab: TodoTab
    let isSelected: Bool
    let onTap: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    
    var body: some View {
        Button(action: onTap) {
            HStack(spacing: DesignSystem.Spacing.xs) {
                Circle()
                    .fill(tab.colorValue)
                    .frame(width: 8, height: 8)
                
                Text(tab.name ?? "Unknown")
                    .font(DesignSystem.Typography.caption)
                    .fontWeight(.medium)
                
                Text("\(tab.tasks?.count ?? 0)")
                    .font(DesignSystem.Typography.caption)
                    .padding(.horizontal, DesignSystem.Spacing.xs)
                    .background(DesignSystem.Colors.backgroundTertiary)
                    .cornerRadius(DesignSystem.CornerRadius.xs)
            }
            .foregroundColor(isSelected ? DesignSystem.Colors.textInverse : DesignSystem.Colors.textPrimary)
            .padding(.horizontal, DesignSystem.Spacing.md)
            .padding(.vertical, DesignSystem.Spacing.sm)
            .background(isSelected ? tab.colorValue : DesignSystem.Colors.surface)
            .cornerRadius(DesignSystem.CornerRadius.md)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Edit Name") { onEdit() }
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
    
    private var hasRecurrence: Bool {
        guard let recurrenceType = task.recurrenceType, !recurrenceType.isEmpty else {
            return false
        }
        return recurrenceType != "none"
    }
    
    private var nextDueDateString: String? {
        guard let nextDue = task.nextDueDate else { return nil }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: nextDue)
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
            .padding(.top, -6) // Offset the top padding to keep the circle aligned with the text
            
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
                
                if let dueDate = task.dueDate {
                    HStack(spacing: 4) {
                        Image(systemName: "calendar")
                            .font(.system(size: 10))
                        Text(formatDate(dueDate))
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                } else if hasRecurrence, let nextDue = nextDueDateString {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10))
                        Text("Next: \(nextDue)")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.accent)
                    }
                }
            }
            
            Spacer()
        }
        .padding(DesignSystem.Spacing.md)
        .minimalistCard(.outlined)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                deleteTask()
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
                deleteTask()
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }
    
    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }
    
    private func toggleTaskCompletion(animation: Animation?) {
        let applyToggle = {
            task.isCompleted.toggle()
            task.completedDate = task.isCompleted ? Date() : nil
            task.modifiedDate = Date()  // Critical for CloudKit sync
        }

        if let animation {
            withAnimation(animation) { applyToggle() }
        } else {
            applyToggle()
        }

        // Recurring tasks stay crossed out until the next day at local noon,
        // then reset in place (see TodoMainView.resetCompletedRecurringTasksIfNeeded).
        if !viewContext.inkSlateSave(module: "To-Do") {
            viewContext.rollback()
        }
    }
    
    private func deleteTask() {
        viewContext.delete(task)
        if !viewContext.inkSlateSave(module: "To-Do") {
            viewContext.rollback()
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
    @State private var showingError = false
    @State private var errorMessage = ""
    
    @State private var dueDate: Date = Date()
    @State private var hasDueDate = false
    @State private var hasRecurrence = false
    @State private var recurrenceType = "daily"
    @State private var selectedWeekdays: Set<Int> = []
    @State private var customInterval = 1
    
    private var trimmedAddTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    private let weekdayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    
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
                                    .background(DesignSystem.Colors.surface)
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
                                    .background(DesignSystem.Colors.surface)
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
                        }
                        
                        if hasDueDate {
                            DatePicker("Due Date", selection: $dueDate, displayedComponents: [.date])
                                .datePickerStyle(.compact)
                        }
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(DesignSystem.CornerRadius.md)
                    
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                        HStack {
                            Text("Recurrence")
                                .font(DesignSystem.Typography.headline)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                            Spacer()
                            Toggle("", isOn: $hasRecurrence)
                                .labelsHidden()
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
                                        HStack(spacing: DesignSystem.Spacing.sm) {
                                            ForEach(1...7, id: \.self) { weekday in
                                                Button {
                                                    if selectedWeekdays.contains(weekday) {
                                                        selectedWeekdays.remove(weekday)
                                                    } else {
                                                        selectedWeekdays.insert(weekday)
                                                    }
                                                } label: {
                                                    Text(weekdayNames[weekday - 1])
                                                        .font(DesignSystem.Typography.caption)
                                                        .fontWeight(.medium)
                                                        .foregroundColor(selectedWeekdays.contains(weekday) ? DesignSystem.Colors.textInverse : DesignSystem.Colors.textPrimary)
                                                        .frame(width: 40, height: 40)
                                                        .background(selectedWeekdays.contains(weekday) ? DesignSystem.Colors.accent : DesignSystem.Colors.surface)
                                                        .cornerRadius(DesignSystem.CornerRadius.sm)
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        }
                                    }
                                }
                                
                                if recurrenceType == "custom" {
                                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                                        Text("Every \(customInterval) day\(customInterval == 1 ? "" : "s")")
                                            .font(DesignSystem.Typography.caption)
                                            .foregroundColor(DesignSystem.Colors.textSecondary)
                                        Stepper("", value: $customInterval, in: 1...365)
                                    }
                                }
                            }
                        }
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(DesignSystem.CornerRadius.md)
                    
                    Button {
                        addTask()
                    } label: {
                        Text(taskToEdit != nil ? "Save Changes" : "Add Task")
                            .font(DesignSystem.Typography.headline)
                            .foregroundColor(DesignSystem.Colors.textInverse)
                            .frame(maxWidth: .infinity)
                            .padding(DesignSystem.Spacing.lg)
                            .background(trimmedAddTitle.isEmpty ? DesignSystem.Colors.textTertiary : DesignSystem.Colors.accent)
                            .cornerRadius(DesignSystem.CornerRadius.md)
                    }
                    .disabled(trimmedAddTitle.isEmpty || availableTabs.isEmpty)
                    .padding(.bottom, DesignSystem.Spacing.lg)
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
            }
            .alert("Error", isPresented: $showingError) {
                Button("OK") { errorMessage = "" }
            } message: {
                Text(errorMessage)
            }
            .inkSlateFormContainer()
        }
        .onAppear {
            if let taskToEdit = taskToEdit {
                title = taskToEdit.title ?? ""
                notes = taskToEdit.notes ?? ""
                selectedTabID = taskToEdit.tab?.objectID ?? selectedTab?.objectID ?? availableTabs.first?.objectID
                
                if let due = taskToEdit.dueDate {
                    hasDueDate = true
                    dueDate = due
                }
                
                // Legacy tasks may store "" or "none" for non-recurring; don't turn them into recurring ones.
                if let type = taskToEdit.recurrenceType, !type.isEmpty, type != "none" {
                    hasRecurrence = true
                    recurrenceType = type
                    
                    if let ruleString = taskToEdit.recurrenceRule,
                       let ruleData = ruleString.data(using: .utf8),
                       let rule = try? JSONDecoder().decode(RecurrenceRule.self, from: ruleData) {
                        if type == "weekly" {
                            selectedWeekdays = Set(rule.weekdays ?? [])
                        } else if type == "custom" {
                            customInterval = rule.interval ?? 1
                        }
                    }
                }
            } else {
                selectedTabID = selectedTab?.objectID ?? availableTabs.first?.objectID
            }
        }
    }
    
    private func addTask() {
        errorMessage = ""
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return }
        
        guard !availableTabs.isEmpty else {
            errorMessage = "Create a list before adding tasks."
            showingError = true
            return
        }
        
        if hasRecurrence && recurrenceType == "weekly" && selectedWeekdays.isEmpty {
            errorMessage = "Select at least one weekday for a weekly recurrence."
            showingError = true
            return
        }
        
        let resolvedTabID = selectedTabID ?? availableTabs.first?.objectID
        guard let tabID = resolvedTabID,
              let tab = availableTabs.first(where: { $0.objectID == tabID }) else {
            errorMessage = "No list available to add task to"
            showingError = true
            return
        }
        
        let now = Date()
        let task = taskToEdit ?? TodoTask(context: viewContext)
        
        task.title = trimmedTitle
        task.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        task.tab = tab
        task.modifiedDate = now
        
        if taskToEdit == nil {
            task.id = UUID()
            task.createdDate = now
            task.isCompleted = false
        }
        
        if hasDueDate {
            task.dueDate = dueDate
        } else {
            task.dueDate = nil
        }
        
        if hasRecurrence {
            task.recurrenceType = recurrenceType
            
            var rule = RecurrenceRule(type: recurrenceType)
            if recurrenceType == "weekly" {
                rule.weekdays = Array(selectedWeekdays).sorted()
            } else if recurrenceType == "custom" {
                rule.interval = customInterval
            }
            
            if let ruleData = try? JSONEncoder().encode(rule),
               let ruleString = String(data: ruleData, encoding: .utf8) {
                task.recurrenceRule = ruleString
            }
            
            if task.dueDate == nil {
                task.dueDate = Date()
            }
            if let due = task.dueDate, let nextDue = rule.nextDueDate(from: due) {
                task.nextDueDate = nextDue
            }
        } else {
            task.recurrenceType = nil
            task.recurrenceRule = nil
            task.nextDueDate = nil
        }
        
        if viewContext.inkSlateSave(module: "To-Do", retry: { addTask() }) {
            dismiss()
        } else {
            viewContext.rollback()
            errorMessage = "Failed to save task."
            showingError = true
        }
    }
}

// MARK: - Add Todo Tab View

struct AddTodoTabView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext
    
    @State private var tabName = ""
    @State private var selectedColor: Color = .blue
    @State private var showingError = false
    @State private var errorMessage = ""
    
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
                            .buttonStyle(PlainButtonStyle())
                        }
                    }
                }
                
                Spacer()
                
                Button {
                    createTab()
                } label: {
                    Text("Create List")
                        .font(DesignSystem.Typography.headline)
                        .foregroundColor(DesignSystem.Colors.textInverse)
                        .frame(maxWidth: .infinity)
                        .padding(DesignSystem.Spacing.lg)
                        .background(trimmedTabName.isEmpty ? DesignSystem.Colors.textTertiary : DesignSystem.Colors.accent)
                        .cornerRadius(DesignSystem.CornerRadius.md)
                }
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
            .alert("Error", isPresented: $showingError) {
                Button("OK") { errorMessage = "" }
            } message: {
                Text(errorMessage)
            }
            .inkSlateFormContainer()
        }
    }
    
    private func createTab() {
        errorMessage = ""
        let trimmed = trimmedTabName
        guard !trimmed.isEmpty else { return }

        let newTab = TodoTab(context: viewContext)
        newTab.name = trimmed
        newTab.color = getColorString(from: selectedColor)
        newTab.id = UUID()
        newTab.createdDate = Date()
        newTab.modifiedDate = Date()
        viewContext.insert(newTab)
        if viewContext.inkSlateSave(module: "To-Do", retry: { createTab() }) {
            dismiss()
        } else {
            viewContext.rollback()
            errorMessage = "Failed to create list."
            showingError = true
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
    @State private var showingError = false
    @State private var errorMessage = ""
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
                            .buttonStyle(PlainButtonStyle())
                        }
                    }
                }
                
                Button {
                    showingDeleteConfirmation = true
                } label: {
                    Text("Delete List")
                        .font(DesignSystem.Typography.body)
                        .foregroundColor(.red)
                        .frame(maxWidth: .infinity)
                        .padding(DesignSystem.Spacing.md)
                        .background(Color.red.opacity(0.1))
                        .cornerRadius(DesignSystem.CornerRadius.sm)
                }
                
                Spacer()
                
                Button {
                    saveChanges()
                } label: {
                    Text("Save Changes")
                        .font(DesignSystem.Typography.headline)
                        .foregroundColor(DesignSystem.Colors.textInverse)
                        .frame(maxWidth: .infinity)
                        .padding(DesignSystem.Spacing.lg)
                        .background(trimmedTabName.isEmpty ? DesignSystem.Colors.textTertiary : DesignSystem.Colors.accent)
                        .cornerRadius(DesignSystem.CornerRadius.md)
                }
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
            .alert("Error", isPresented: $showingError) {
                Button("OK") { errorMessage = "" }
            } message: {
                Text(errorMessage)
            }
            .alert("Delete List", isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) { }
                Button("Delete", role: .destructive) {
                    deleteTab()
                }
            } message: {
                let count = tab.tasks?.count ?? 0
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
        errorMessage = ""
        let trimmed = trimmedTabName
        guard !trimmed.isEmpty else { return }

        tab.name = trimmed
        tab.color = getColorString(from: selectedColor)
        tab.modifiedDate = Date()
        if viewContext.inkSlateSave(module: "To-Do", retry: { saveChanges() }) {
            dismiss()
        } else {
            viewContext.rollback()
            errorMessage = "Failed to save changes."
            showingError = true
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
        errorMessage = ""
        if let tasks = tab.tasks as? Set<TodoTask> {
            for task in tasks {
                viewContext.delete(task)
            }
        }
        viewContext.delete(tab)
        if viewContext.inkSlateSave(module: "To-Do") {
            dismiss()
        } else {
            viewContext.rollback()
            errorMessage = "Failed to delete list."
            showingError = true
        }
    }
}
