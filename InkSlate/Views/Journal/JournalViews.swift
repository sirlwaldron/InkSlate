import SwiftUI
import CoreData
import Combine

enum JournalPromptKind {
    case dailyReflection
    case deepExistential
}

// MARK: - JournalBook & JournalEntry Extensions

extension JournalBook {
    var draftStorageKey: String {
        if let id {
            return id.uuidString
        }
        return objectID.uriRepresentation().absoluteString
    }

    var lastWrittenDate: Date? {
        guard let viewContext = managedObjectContext else { return nil }
        let request = NSFetchRequest<NSDictionary>(entityName: "JournalEntry")
        request.predicate = NSPredicate(format: "book == %@", self)
        request.resultType = .dictionaryResultType
        request.propertiesToFetch = ["createdDate"]
        request.sortDescriptors = [NSSortDescriptor(key: "createdDate", ascending: false)]
        request.fetchLimit = 1

        return (try? viewContext.fetch(request))?.first?["createdDate"] as? Date
    }

    var effectiveCurrentStreak: Int32 {
        JournalStreakCalculator.effectiveStreak(
            storedCurrentStreak: currentStreak,
            lastWrittenDate: lastWrittenDate
        )
    }

    func effectiveCurrentStreak(lastWrittenDate: Date?) -> Int32 {
        JournalStreakCalculator.effectiveStreak(
            storedCurrentStreak: currentStreak,
            lastWrittenDate: lastWrittenDate
        )
    }

    func updateStreak(for date: Date) {
        guard let viewContext = managedObjectContext else { return }
        recomputeStreaks(in: viewContext)
    }

    func recomputeStreaks(in viewContext: NSManagedObjectContext) {
        guard !isDeleted, managedObjectContext != nil else { return }

        let request = NSFetchRequest<NSDictionary>(entityName: "JournalEntry")
        request.predicate = NSPredicate(format: "book == %@", self)
        request.resultType = .dictionaryResultType
        request.propertiesToFetch = ["createdDate"]

        let rows = (try? viewContext.fetch(request)) ?? []
        let dates = rows.compactMap { $0["createdDate"] as? Date }
        let computed = JournalStreakCalculator.compute(from: dates)

        // Only mutate and write modifiedDate when streak values actually change so
        // BookshelfView.onAppear never clobbers CloudKit conflict resolution.
        if currentStreak != computed.current || longestStreak != computed.longest {
            currentStreak = computed.current
            longestStreak = computed.longest
            modifiedDate = Date()
            viewContext.saveQuietly(module: "Journal")
        }
    }
}

extension JournalEntry {
    var draftStorageKey: String {
        if let id {
            return id.uuidString
        }
        return objectID.uriRepresentation().absoluteString
    }
}

// MARK: - Scoped Core Data Delete Helper (Avoids Global viewContext.rollback())

@MainActor
private func deleteManagedObjectsSafely(
    _ objects: [NSManagedObject],
    in viewContext: NSManagedObjectContext,
    module: String
) -> Bool {
    let validObjects = objects.filter { !$0.isDeleted && $0.managedObjectContext === viewContext }
    guard !validObjects.isEmpty else { return true }

    let previousUndoManager = viewContext.undoManager
    let scopedUndoManager = previousUndoManager ?? UndoManager()
    if previousUndoManager == nil {
        viewContext.undoManager = scopedUndoManager
    }

    scopedUndoManager.beginUndoGrouping()
    for object in validObjects {
        viewContext.delete(object)
    }
    scopedUndoManager.endUndoGrouping()

    let saved = viewContext.inkSlateSave(module: module)
    if !saved {
        scopedUndoManager.undoNestedGroup()
    }
    if previousUndoManager == nil {
        viewContext.undoManager = nil
    }
    return saved
}

// MARK: - Precomputed Bookshelf Stats

private struct JournalBookStats: Equatable {
    let entryCount: Int
    let lastWrittenDate: Date?
}

private struct PendingPromptInjection: Equatable {
    let id = UUID()
    let text: String
}

// MARK: - Bookshelf View

struct BookshelfView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \JournalBook.createdDate, ascending: true)]
    ) private var books: FetchedResults<JournalBook>

    @State private var showingNewJournal = false
    @State private var editingBook: JournalBook?
    @State private var booksPendingDelete: [JournalBook] = []
    @State private var showingDeleteConfirmation = false
    @State private var bookStatsByID: [NSManagedObjectID: JournalBookStats] = [:]

    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()

                if books.isEmpty {
                    VStack(spacing: DesignSystem.Spacing.lg) {
                        Image(systemName: "book.closed")
                            .font(.system(size: 44))
                            .foregroundColor(DesignSystem.Colors.textTertiary)
                        Text("No Journals")
                            .font(DesignSystem.Typography.title3)
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                        Text("Tap + to create your first journal")
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .padding()
                } else {
                    List {
                        ForEach(books) { book in
                            let stats = bookStatsByID[book.objectID]
                            let entryCount = stats?.entryCount ?? 0
                            let activeStreak = book.isDailyJournal
                                ? book.effectiveCurrentStreak(lastWrittenDate: stats?.lastWrittenDate)
                                : 0

                            NavigationLink {
                                EntriesListView(book: book)
                            } label: {
                                JournalBookRow(
                                    book: book,
                                    entryCount: entryCount,
                                    activeStreak: activeStreak
                                )
                            }
                            .deleteDisabled(book.isDailyJournal)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if !book.isDailyJournal {
                                    Button(role: .destructive) {
                                        requestDelete([book])
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                            .contextMenu {
                                if !book.isDailyJournal {
                                    Button {
                                        editingBook = book
                                    } label: {
                                        Label("Edit Journal", systemImage: "pencil")
                                    }

                                    Divider()

                                    Button(role: .destructive) {
                                        requestDelete([book])
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                            .listRowBackground(DesignSystem.Colors.surface)
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Journals")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        lightHaptic()
                        showingNewJournal = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("New journal")
                }
            }
            .inkSlateSheet(isPresented: $showingNewJournal) {
                NewJournalView()
            }
            .inkSlateSheet(item: $editingBook) { book in
                EditJournalView(book: book)
            }
            .alert(deleteConfirmationTitle, isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) {
                    booksPendingDelete = []
                }
                Button("Delete", role: .destructive) {
                    confirmDeletePendingBooks()
                }
            } message: {
                Text(deleteConfirmationMessage)
            }
            .onAppear {
                createDefaultDailyJournalIfNeeded()
                refreshBookshelfData()
            }
            .onChange(of: books.count) { _, _ in
                refreshBookStats()
            }
            .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.didBecomeActive)) { _ in
                refreshBookshelfData()
            }
            .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.significantTimeChange)) { _ in
                refreshBookshelfData()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                refreshBookshelfData()
            }
            .onReceive(NotificationCenter.default.publisher(for: .cloudKitDataRefreshed)) { _ in
                refreshBookshelfData()
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: .NSManagedObjectContextDidSave,
                    object: viewContext
                )
            ) { _ in
                refreshBookStats()
            }
        }
    }

    private var deleteConfirmationTitle: String {
        if booksPendingDelete.count == 1, let title = booksPendingDelete.first?.title, !title.isEmpty {
            return "Delete \"\(title)\"?"
        }
        return "Delete Journal?"
    }

    private var deleteConfirmationMessage: String {
        let totalEntries = booksPendingDelete.reduce(0) { sum, book in
            sum + (bookStatsByID[book.objectID]?.entryCount ?? 0)
        }
        let entryLabel = totalEntries == 1 ? "1 entry" : "\(totalEntries) entries"
        if totalEntries > 0 {
            return "This will permanently delete this journal and its \(entryLabel). This action cannot be undone."
        }
        return "This journal has 0 entries. This action cannot be undone."
    }

    private func requestDelete(_ candidates: [JournalBook]) {
        let deletable = candidates.filter { !$0.isDailyJournal && !$0.isDeleted }
        guard !deletable.isEmpty else { return }
        booksPendingDelete = deletable
        showingDeleteConfirmation = true
    }

    private func confirmDeletePendingBooks() {
        let toDelete = booksPendingDelete.filter { !$0.isDailyJournal && !$0.isDeleted }
        booksPendingDelete = []
        guard !toDelete.isEmpty else { return }

        withAnimation {
            let deletedKeys = toDelete.map(\.draftStorageKey)
            let saved = deleteManagedObjectsSafely(toDelete, in: viewContext, module: "Journal")
            if saved {
                for key in deletedKeys {
                    JournalDraftStore.clear(for: .quickEntry(bookKey: key))
                    JournalDraftStore.clear(for: .newEntry(bookKey: key))
                }
                refreshBookStats()
                lightHaptic()
            }
        }
    }

    private func refreshBookshelfData() {
        refreshDailyJournalStreaks()
        refreshBookStats()
    }

    private func refreshDailyJournalStreaks() {
        for book in books where book.isDailyJournal && !book.isDeleted {
            book.recomputeStreaks(in: viewContext)
        }
    }

    /// Precomputes entry counts and latest entry dates for all journals in a single grouped SQLite query
    /// so `JournalBookRow.body` never faults `book.entries` or runs per-row fetches.
    private func refreshBookStats() {
        let request = NSFetchRequest<NSDictionary>(entityName: "JournalEntry")
        request.resultType = .dictionaryResultType

        let countExpression = NSExpressionDescription()
        countExpression.name = "entryCount"
        countExpression.expression = NSExpression(
            forFunction: "count:",
            arguments: [NSExpression.expressionForEvaluatedObject()]
        )
        countExpression.expressionResultType = .integer64AttributeType

        let maxDateExpression = NSExpressionDescription()
        maxDateExpression.name = "lastWrittenDate"
        maxDateExpression.expression = NSExpression(
            forFunction: "max:",
            arguments: [NSExpression(forKeyPath: "createdDate")]
        )
        maxDateExpression.expressionResultType = .dateAttributeType

        request.propertiesToFetch = ["book", countExpression, maxDateExpression]
        request.propertiesToGroupBy = ["book"]

        let rows = (try? viewContext.fetch(request)) ?? []
        var updated: [NSManagedObjectID: JournalBookStats] = [:]
        updated.reserveCapacity(rows.count)
        for row in rows {
            guard let bookID = row["book"] as? NSManagedObjectID else { continue }
            let count = (row["entryCount"] as? NSNumber)?.intValue ?? 0
            let lastDate = row["lastWrittenDate"] as? Date
            updated[bookID] = JournalBookStats(entryCount: count, lastWrittenDate: lastDate)
        }
        if updated != bookStatsByID {
            bookStatsByID = updated
        }
    }

    private func createDefaultDailyJournalIfNeeded() {
        PersistenceController.shared.ensureDailyJournalBooksConfiguredFromBookshelf()
    }
}

// MARK: - Journal Book Row

struct JournalBookRow: View {
    @ObservedObject var book: JournalBook
    let entryCount: Int
    let activeStreak: Int32

    private var entryCountLabel: String {
        entryCount == 1 ? "1 entry" : "\(entryCount) entries"
    }

    var body: some View {
        HStack(spacing: DesignSystem.Spacing.md) {
            Circle()
                .fill(Color(hex: book.color ?? "#007AFF") ?? DesignSystem.Colors.accent)
                .frame(width: 12, height: 12)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: DesignSystem.Spacing.sm) {
                    Text(book.title ?? "Untitled")
                        .font(DesignSystem.Typography.headline)
                        .foregroundColor(DesignSystem.Colors.textPrimary)

                    if book.isDailyJournal {
                        Text("Daily")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(DesignSystem.Colors.backgroundTertiary)
                            .cornerRadius(4)
                    }
                }

                HStack(spacing: DesignSystem.Spacing.md) {
                    Text(entryCountLabel)
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)

                    if book.isDailyJournal && activeStreak > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "flame.fill")
                                .font(.caption2)
                                .foregroundColor(.orange)
                            Text("\(activeStreak)")
                                .font(DesignSystem.Typography.caption)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                        }
                    }
                }
            }

            Spacer()
        }
        .padding(.vertical, DesignSystem.Spacing.xs)
    }
}

// MARK: - Journal Color Palette

private enum JournalColorPalette {
    static let options: [(hex: String, name: String)] = [
        ("#2E7D32", "Forest Green"),
        ("#1565C0", "Ocean Blue"),
        ("#E65100", "Warm Orange"),
        ("#4A148C", "Deep Purple"),
        ("#C62828", "Crimson Red"),
        ("#F57F17", "Golden Amber"),
        ("#00838F", "Teal"),
        ("#6A1B9A", "Plum")
    ]
}

// MARK: - New Journal View

struct NewJournalView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext
    @State private var title = ""
    @State private var selectedColor = "#2E7D32"
    @FocusState private var isTitleFocused: Bool

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isReservedName: Bool {
        JournalDailyDefaults.isReservedDailyTitle(trimmedTitle)
    }

    private var canCreate: Bool {
        !trimmedTitle.isEmpty && !isReservedName
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Journal name", text: $title)
                        .focused($isTitleFocused)
                } header: {
                    Text("Name")
                } footer: {
                    if isReservedName {
                        Text("\"\(JournalDailyDefaults.reservedDailyJournalTitle)\" is reserved for your built-in daily journal.")
                            .foregroundColor(DesignSystem.Colors.error)
                    }
                }

                Section {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 8), spacing: 12) {
                        ForEach(JournalColorPalette.options, id: \.hex) { option in
                            Button {
                                selectedColor = option.hex
                                lightHaptic()
                            } label: {
                                Circle()
                                    .fill(Color(hex: option.hex) ?? .gray)
                                    .frame(width: 28, height: 28)
                                    .overlay(
                                        Circle()
                                            .stroke(Color.primary, lineWidth: selectedColor == option.hex ? 2 : 0)
                                            .padding(-2)
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(option.name)
                            .accessibilityAddTraits(selectedColor == option.hex ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Color")
                }
            }
            .navigationTitle("New Journal")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { createJournal() }
                        .fontWeight(.semibold)
                        .disabled(!canCreate)
                }
            }
            .onAppear {
                isTitleFocused = true
            }
        }
    }

    private func createJournal() {
        guard canCreate else { return }

        let journal = JournalBook(context: viewContext)
        journal.title = trimmedTitle
        journal.color = selectedColor
        journal.id = UUID()
        journal.createdDate = Date()
        journal.modifiedDate = Date()
        journal.isDailyJournal = false
        viewContext.insert(journal)

        if viewContext.inkSlateSave(module: "Journal") {
            lightHaptic()
            dismiss()
        } else {
            viewContext.delete(journal)
        }
    }
}

// MARK: - Edit Journal View (Rename & Recolor Custom Journals)

struct EditJournalView: View {
    @ObservedObject var book: JournalBook
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    @State private var title: String
    @State private var selectedColor: String
    @FocusState private var isTitleFocused: Bool

    init(book: JournalBook) {
        self.book = book
        _title = State(initialValue: book.title ?? "")
        _selectedColor = State(initialValue: book.color ?? "#2E7D32")
    }

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isReservedName: Bool {
        !book.isDailyJournal && JournalDailyDefaults.isReservedDailyTitle(trimmedTitle)
    }

    private var canSave: Bool {
        !book.isDeleted && book.managedObjectContext != nil && !trimmedTitle.isEmpty && !isReservedName
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Journal name", text: $title)
                        .focused($isTitleFocused)
                } header: {
                    Text("Name")
                } footer: {
                    if isReservedName {
                        Text("\"\(JournalDailyDefaults.reservedDailyJournalTitle)\" is reserved for your built-in daily journal.")
                            .foregroundColor(DesignSystem.Colors.error)
                    }
                }

                Section {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 8), spacing: 12) {
                        ForEach(JournalColorPalette.options, id: \.hex) { option in
                            Button {
                                selectedColor = option.hex
                                lightHaptic()
                            } label: {
                                Circle()
                                    .fill(Color(hex: option.hex) ?? .gray)
                                    .frame(width: 28, height: 28)
                                    .overlay(
                                        Circle()
                                            .stroke(Color.primary, lineWidth: selectedColor == option.hex ? 2 : 0)
                                            .padding(-2)
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(option.name)
                            .accessibilityAddTraits(selectedColor == option.hex ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Color")
                }
            }
            .navigationTitle("Edit Journal")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveChanges() }
                        .fontWeight(.semibold)
                        .disabled(!canSave)
                }
            }
            .onAppear {
                isTitleFocused = true
            }
        }
    }

    private func saveChanges() {
        guard canSave else { return }

        let oldTitle = book.title
        let oldColor = book.color
        let oldModifiedDate = book.modifiedDate

        book.title = trimmedTitle
        book.color = selectedColor
        book.modifiedDate = Date()

        if viewContext.inkSlateSave(module: "Journal") {
            lightHaptic()
            dismiss()
        } else {
            book.title = oldTitle
            book.color = oldColor
            book.modifiedDate = oldModifiedDate
        }
    }
}

// MARK: - Entries List View

struct EntriesListView: View {
    @ObservedObject var book: JournalBook
    @Environment(\.managedObjectContext) private var viewContext
    @StateObject private var searchDebouncer = SearchDebouncer(delay: 0.25)

    @State private var showingNewEntry = false
    @State private var promptDraftForNewEntry: String?
    @State private var pendingQuickPrompt: PendingPromptInjection?
    @State private var displayedActiveStreak: Int32 = 0

    var accentColor: Color { Color(hex: book.color ?? "#007AFF") ?? DesignSystem.Colors.accent }

    var body: some View {
        List {
            Section {
                if book.isDailyJournal {
                    DailyJournalStreakHeader(
                        activeStreak: displayedActiveStreak,
                        longestStreak: book.longestStreak,
                        accentColor: accentColor
                    )
                    .listRowInsets(EdgeInsets(top: 8, leading: DesignSystem.Spacing.lg, bottom: 4, trailing: DesignSystem.Spacing.lg))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                JournalPromptCard(
                    kind: book.isDailyJournal ? .dailyReflection : .deepExistential,
                    accentColor: accentColor,
                    onUsePrompt: { prompt in
                        lightHaptic()
                        if book.isDailyJournal {
                            pendingQuickPrompt = PendingPromptInjection(text: prompt)
                        } else {
                            promptDraftForNewEntry = prompt
                            showingNewEntry = true
                        }
                    }
                )
                .listRowInsets(EdgeInsets(top: 8, leading: DesignSystem.Spacing.lg, bottom: 8, trailing: DesignSystem.Spacing.lg))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

                if book.isDailyJournal {
                    TodayQuickEntryCard(
                        book: book,
                        accentColor: accentColor,
                        pendingPrompt: $pendingQuickPrompt,
                        onEntrySaved: {
                            refreshStreakDisplay()
                        }
                    )
                    .listRowInsets(EdgeInsets(top: 4, leading: DesignSystem.Spacing.lg, bottom: 8, trailing: DesignSystem.Spacing.lg))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }

            Section {
                EntriesResultsSection(
                    book: book,
                    searchText: searchDebouncer.debouncedText,
                    onEntriesChanged: {
                        refreshStreakDisplay()
                    }
                )
            }
            .listSectionSeparator(.hidden, edges: .all)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(DesignSystem.Colors.background)
        .refreshable {
            await refreshDataAsync()
        }
        .navigationTitle(book.title ?? "Journal")
        .inkSlateSearchable(text: $searchDebouncer.searchText, prompt: "Search journals", drawerDisplayMode: .always)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    lightHaptic()
                    showingNewEntry = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New entry")
            }
        }
        .inkSlateSheet(isPresented: $showingNewEntry) {
            NewEntryView(book: book, initialText: promptDraftForNewEntry)
                .onDisappear {
                    promptDraftForNewEntry = nil
                    refreshStreakDisplay()
                }
        }
        .onAppear {
            refreshStreakDisplay()
        }
        .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.didBecomeActive)) { _ in
            refreshStreakDisplay()
        }
        .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.significantTimeChange)) { _ in
            refreshStreakDisplay()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            refreshStreakDisplay()
        }
        .onReceive(NotificationCenter.default.publisher(for: .cloudKitDataRefreshed)) { _ in
            refreshStreakDisplay()
        }
    }

    private func refreshStreakDisplay() {
        guard book.isDailyJournal, !book.isDeleted else { return }
        book.recomputeStreaks(in: viewContext)
        displayedActiveStreak = book.effectiveCurrentStreak
    }

    private func refreshDataAsync() async {
        await MainActor.run {
            refreshStreakDisplay()
        }
    }
}

// MARK: - Daily Journal Streak Header

private struct DailyJournalStreakHeader: View {
    let activeStreak: Int32
    let longestStreak: Int32
    let accentColor: Color

    var body: some View {
        HStack(spacing: DesignSystem.Spacing.md) {
            HStack(spacing: DesignSystem.Spacing.sm) {
                Image(systemName: "flame.fill")
                    .font(.subheadline)
                    .foregroundColor(activeStreak > 0 ? .orange : DesignSystem.Colors.textTertiary)

                VStack(alignment: .leading, spacing: 1) {
                    Text(activeStreak == 1 ? "1 day" : "\(activeStreak) days")
                        .font(DesignSystem.Typography.headline)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                    Text("Current Streak")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()
                .frame(height: 28)

            HStack(spacing: DesignSystem.Spacing.sm) {
                Image(systemName: "trophy.fill")
                    .font(.subheadline)
                    .foregroundColor(longestStreak > 0 ? accentColor : DesignSystem.Colors.textTertiary)

                VStack(alignment: .leading, spacing: 1) {
                    Text(longestStreak == 1 ? "1 day" : "\(longestStreak) days")
                        .font(DesignSystem.Typography.headline)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                    Text("Longest Streak")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .padding(.vertical, DesignSystem.Spacing.md)
        .background(DesignSystem.Colors.surface)
        .cornerRadius(DesignSystem.CornerRadius.lg)
    }
}

// MARK: - Entries Results Section

private struct EntriesResultsSection: View {
    let book: JournalBook
    let searchText: String
    let onEntriesChanged: () -> Void
    @Environment(\.managedObjectContext) private var viewContext

    @FetchRequest private var entries: FetchedResults<JournalEntry>
    @State private var entryPendingDelete: JournalEntry?

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(book: JournalBook, searchText: String, onEntriesChanged: @escaping () -> Void) {
        self.book = book
        self.searchText = searchText
        self.onEntriesChanged = onEntriesChanged

        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let predicate: NSPredicate
        if trimmed.isEmpty {
            predicate = NSPredicate(format: "book == %@", book)
        } else {
            predicate = NSPredicate(
                format: "book == %@ AND ((title CONTAINS[cd] %@) OR (content CONTAINS[cd] %@))",
                book,
                trimmed,
                trimmed
            )
        }

        let request = NSFetchRequest<JournalEntry>(entityName: "JournalEntry")
        request.sortDescriptors = [NSSortDescriptor(keyPath: \JournalEntry.createdDate, ascending: false)]
        request.predicate = predicate
        request.fetchBatchSize = 40
        _entries = FetchRequest(fetchRequest: request, animation: .default)
    }

    var body: some View {
        Group {
            if entries.isEmpty && !trimmedSearchText.isEmpty {
                EmptyEntriesState(
                    accentColor: Color(hex: book.color ?? "#007AFF") ?? DesignSystem.Colors.accent,
                    searchQuery: trimmedSearchText
                )
                .padding(DesignSystem.Spacing.lg)
                .listRowInsets(EdgeInsets(top: 8, leading: DesignSystem.Spacing.lg, bottom: 8, trailing: DesignSystem.Spacing.lg))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if entries.isEmpty && !book.isDailyJournal {
                EmptyEntriesState(
                    accentColor: Color(hex: book.color ?? "#007AFF") ?? DesignSystem.Colors.accent,
                    searchQuery: ""
                )
                .padding(DesignSystem.Spacing.lg)
                .listRowInsets(EdgeInsets(top: 8, leading: DesignSystem.Spacing.lg, bottom: 8, trailing: DesignSystem.Spacing.lg))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                ForEach(entries, id: \.objectID) { entry in
                    NavigationLink {
                        EditEntryView(book: book, entry: entry)
                    } label: {
                        EntryRow(entry: entry)
                    }
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets(top: 6, leading: DesignSystem.Spacing.lg, bottom: 6, trailing: DesignSystem.Spacing.lg))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            entryPendingDelete = entry
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button(role: .destructive) {
                            entryPendingDelete = entry
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .alert(
            "Delete Entry?",
            isPresented: Binding(
                get: { entryPendingDelete != nil },
                set: { isPresented in
                    if !isPresented { entryPendingDelete = nil }
                }
            )
        ) {
            Button("Cancel", role: .cancel) {
                entryPendingDelete = nil
            }
            Button("Delete", role: .destructive) {
                if let entry = entryPendingDelete {
                    entryPendingDelete = nil
                    delete(entry)
                }
            }
        } message: {
            Text("This journal entry will be permanently deleted. This action cannot be undone.")
        }
    }

    private func delete(_ entry: JournalEntry) {
        guard !entry.isDeleted, entry.managedObjectContext != nil else { return }
        let entryKey = entry.draftStorageKey
        withAnimation {
            // Save the deletion first so streak recomputation doesn't count the removed entry.
            let saved = deleteManagedObjectsSafely([entry], in: viewContext, module: "Journal")
            if saved {
                JournalDraftStore.clear(for: .editEntry(entryKey: entryKey))
                if book.isDailyJournal {
                    book.recomputeStreaks(in: viewContext)
                }
                onEntriesChanged()
                lightHaptic()
            }
        }
    }
}

// MARK: - Journal Prompt Card

private struct JournalPromptCard: View {
    typealias Kind = JournalPromptKind

    let kind: Kind
    let accentColor: Color
    let onUsePrompt: (String) -> Void

    @State private var prompt: String = ""
    @State private var pinnedDayKey: String = ""

    private var title: String {
        switch kind {
        case .dailyReflection: return "Daily Prompt"
        case .deepExistential: return "Writing Prompt"
        }
    }

    private var subtitle: String {
        switch kind {
        case .dailyReflection: return "Optional — tap to start writing"
        case .deepExistential: return "Optional — if you want inspiration"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(DesignSystem.Typography.headline)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                    Text(subtitle)
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }

                Spacer()

                Button {
                    withAnimation(.spring) {
                        prompt = JournalPromptLibrary.randomPrompt(for: kind, excluding: prompt)
                        pinnedDayKey = JournalDailyDefaults.localDayKey()
                    }
                    lightHaptic()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline)
                        .foregroundColor(accentColor)
                        .padding(8)
                        .background(DesignSystem.Colors.backgroundSecondary)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New prompt")
            }

            Text(prompt)
                .font(DesignSystem.Typography.body)
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                onUsePrompt(prompt)
            } label: {
                Text("Use Prompt")
                    .font(DesignSystem.Typography.button)
                    .fontWeight(.medium)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, DesignSystem.Spacing.md)
                    .background(accentColor)
                    .cornerRadius(DesignSystem.CornerRadius.md)
            }
            .buttonStyle(.plain)
        }
        .padding(DesignSystem.Spacing.lg)
        .background(DesignSystem.Colors.surface)
        .cornerRadius(DesignSystem.CornerRadius.lg)
        .onAppear {
            loadDailyPromptIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            loadDailyPromptIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.didBecomeActive)) { _ in
            loadDailyPromptIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.significantTimeChange)) { _ in
            loadDailyPromptIfNeeded()
        }
    }

    private func loadDailyPromptIfNeeded() {
        let todayKey = JournalDailyDefaults.localDayKey()
        if prompt.isEmpty || pinnedDayKey != todayKey {
            prompt = JournalPromptLibrary.dailyPrompt(for: kind)
            pinnedDayKey = todayKey
        }
    }
}

// MARK: - Today Quick Entry Card (Isolated Draft State)

private struct TodayQuickEntryCard: View {
    @ObservedObject var book: JournalBook
    var accentColor: Color
    @Binding var pendingPrompt: PendingPromptInjection?
    var onEntrySaved: () -> Void = {}

    @Environment(\.managedObjectContext) private var viewContext
    @State private var title: String = ""
    @State private var text: String = ""
    @State private var wordCount: Int = 0
    @State private var hasRestoredDraft: Bool = false
    @State private var draftSaveTask: Task<Void, Never>?
    @State private var showingDiscardAlert: Bool = false
    @FocusState private var isComposerFocused: Bool

    private var draftScope: JournalDraftStore.Scope {
        .quickEntry(bookKey: book.draftStorageKey)
    }

    private var hasDraftContent: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var wordCountLabel: String {
        wordCount == 1 ? "1 word" : "\(wordCount) words"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            HStack {
                Text("Today's Entry")
                    .font(DesignSystem.Typography.headline)
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                Spacer()
                if hasDraftContent {
                    Button("Clear") {
                        showingDiscardAlert = true
                    }
                    .font(DesignSystem.Typography.caption)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                    .buttonStyle(.plain)
                }
                Text(wordCountLabel)
                    .font(DesignSystem.Typography.caption)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
            }

            TextField("Title (optional)", text: $title)
                .font(DesignSystem.Typography.body)
                .padding(DesignSystem.Spacing.sm)
                .background(DesignSystem.Colors.backgroundSecondary)
                .cornerRadius(DesignSystem.CornerRadius.sm)
                .onChange(of: title) { _, _ in
                    scheduleDraftSave()
                }

            TextEditor(text: $text)
                .font(DesignSystem.Typography.body)
                .frame(minHeight: 100)
                .scrollContentBackground(.hidden)
                .background(DesignSystem.Colors.backgroundSecondary)
                .cornerRadius(DesignSystem.CornerRadius.sm)
                .focused($isComposerFocused)
                .onChange(of: text) { _, newValue in
                    wordCount = JournalTextMetrics.wordCount(in: newValue)
                    scheduleDraftSave()
                }

            Button {
                saveInlineEntry()
            } label: {
                Text("Save Entry")
                    .font(DesignSystem.Typography.button)
                    .fontWeight(.medium)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, DesignSystem.Spacing.md)
                    .background(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.gray : accentColor)
                    .cornerRadius(DesignSystem.CornerRadius.md)
            }
            .buttonStyle(.plain)
            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(DesignSystem.Spacing.lg)
        .background(DesignSystem.Colors.surface)
        .cornerRadius(DesignSystem.CornerRadius.lg)
        .onAppear {
            restoreDraftIfNeeded()
            applyPendingPromptIfPresent()
        }
        .onChange(of: pendingPrompt?.id) { _, _ in
            applyPendingPromptIfPresent()
        }
        .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.willResignActive)) { _ in
            persistDraftImmediately()
        }
        .onDisappear {
            draftSaveTask?.cancel()
            draftSaveTask = nil
            persistDraftImmediately()
        }
        .alert("Discard Draft?", isPresented: $showingDiscardAlert) {
            Button("Keep Editing", role: .cancel) { }
            Button("Discard", role: .destructive) {
                discardDraft()
            }
        } message: {
            Text("Your unsaved text for today's entry will be cleared.")
        }
    }

    private func restoreDraftIfNeeded() {
        guard !hasRestoredDraft else { return }
        hasRestoredDraft = true
        if title.isEmpty && text.isEmpty,
           let savedDraft = JournalDraftStore.load(for: draftScope) {
            title = savedDraft.title
            text = savedDraft.content
            wordCount = JournalTextMetrics.wordCount(in: savedDraft.content)
        } else {
            wordCount = JournalTextMetrics.wordCount(in: text)
        }
    }

    private func applyPendingPromptIfPresent() {
        guard let injection = pendingPrompt else { return }
        pendingPrompt = nil

        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            text = injection.text + "\n\n"
        } else {
            text += "\n\n" + injection.text + "\n\n"
        }
        wordCount = JournalTextMetrics.wordCount(in: text)
        persistDraftImmediately()
        isComposerFocused = true
    }

    private func scheduleDraftSave() {
        draftSaveTask?.cancel()
        draftSaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            persistDraftImmediately()
        }
    }

    private func persistDraftImmediately() {
        JournalDraftStore.save(
            JournalEntryDraft(title: title, content: text, date: nil, updatedAt: Date()),
            for: draftScope
        )
    }

    private func discardDraft() {
        draftSaveTask?.cancel()
        draftSaveTask = nil
        title = ""
        text = ""
        wordCount = 0
        JournalDraftStore.clear(for: draftScope)
        isComposerFocused = false
    }

    private func saveInlineEntry() {
        guard !book.isDeleted, book.managedObjectContext != nil else { return }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let entryDate = Date()
        let entry = JournalEntry(context: viewContext)
        entry.title = trimmedTitle.isEmpty ? nil : trimmedTitle
        entry.content = text
        entry.createdDate = entryDate
        entry.modifiedDate = entryDate
        entry.id = UUID()
        entry.book = book
        viewContext.insert(entry)

        var saved = false
        withAnimation(.spring) {
            saved = viewContext.inkSlateSave(module: "Journal")
        }
        guard saved else {
            // Keep what the user typed; drop only the unsaved copy so a retry doesn't duplicate it.
            viewContext.delete(entry)
            return
        }

        if book.isDailyJournal {
            book.updateStreak(for: entryDate)
        }

        draftSaveTask?.cancel()
        draftSaveTask = nil
        JournalDraftStore.clear(for: draftScope)
        title = ""
        text = ""
        wordCount = 0
        isComposerFocused = false
        onEntrySaved()
        lightHaptic()
    }
}

// MARK: - Entry Row

struct EntryRow: View {
    @ObservedObject var entry: JournalEntry

    private var parsedContent: (title: String, preview: String) {
        let content = entry.content ?? ""
        if let rawTitle = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTitle.isEmpty {
            let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
            return (rawTitle, trimmedContent)
        }

        let split = JournalTextMetrics.firstLineAndRemainder(in: content)
        let heading = split.firstLine.isEmpty ? "Untitled" : String(split.firstLine.prefix(60))
        return (heading, split.remainder)
    }

    var body: some View {
        let display = parsedContent
        let entryDate = entry.createdDate ?? Date()

        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            HStack(spacing: DesignSystem.Spacing.xs) {
                Text(entryDate, style: .date)
                Text("·")
                Text(entryDate, style: .time)
            }
            .font(DesignSystem.Typography.caption)
            .foregroundColor(DesignSystem.Colors.textSecondary)

            Text(display.title)
                .font(DesignSystem.Typography.headline)
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .lineLimit(1)

            if !display.preview.isEmpty {
                Text(display.preview)
                    .font(DesignSystem.Typography.body)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DesignSystem.Spacing.md)
        .background(DesignSystem.Colors.surface)
        .cornerRadius(DesignSystem.CornerRadius.md)
    }
}

// MARK: - Empty Entries State

struct EmptyEntriesState: View {
    var accentColor: Color
    var searchQuery: String = ""

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.xl) {
            Image(systemName: searchQuery.isEmpty ? "square.and.pencil" : "magnifyingglass")
                .font(.system(size: 48))
                .foregroundColor(DesignSystem.Colors.textTertiary)
            Text(searchQuery.isEmpty ? "No Entries Yet" : "No matching entries")
                .font(DesignSystem.Typography.title2)
                .foregroundColor(DesignSystem.Colors.textPrimary)
            Text(searchQuery.isEmpty ? "Start writing your first entry." : "No entries match \"\(searchQuery)\".")
                .font(DesignSystem.Typography.body)
                .foregroundColor(DesignSystem.Colors.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity)
    }
}

// MARK: - New Entry View

struct NewEntryView: View {
    @ObservedObject var book: JournalBook
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    @State private var title: String
    @State private var text: String
    @State private var date: Date
    @State private var wordCount: Int
    @State private var showingDiscardAlert = false
    @State private var draftSaveTask: Task<Void, Never>?
    @State private var didCommitOrDiscard = false
    @FocusState private var focusedField: Field?

    enum Field { case title, content }

    private let draftScope: JournalDraftStore.Scope

    var accentColor: Color { Color(hex: book.color ?? "#007AFF") ?? DesignSystem.Colors.accent }

    private var hasUnsavedChanges: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var wordCountLabel: String {
        wordCount == 1 ? "1 word" : "\(wordCount) words"
    }

    init(book: JournalBook, initialText: String? = nil) {
        self.book = book
        let scope = JournalDraftStore.Scope.newEntry(bookKey: book.draftStorageKey)
        self.draftScope = scope

        let existingDraft = JournalDraftStore.load(for: scope)
        let resolvedTitle = existingDraft?.title ?? ""
        var resolvedText = existingDraft?.content ?? ""
        let resolvedDate = existingDraft?.date ?? Date()

        if let prompt = initialText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !prompt.isEmpty {
            if resolvedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolvedText = prompt + "\n\n"
            } else {
                resolvedText += "\n\n" + prompt + "\n\n"
            }
        }

        _title = State(initialValue: resolvedTitle)
        _text = State(initialValue: resolvedText)
        _date = State(initialValue: resolvedDate)
        _wordCount = State(initialValue: JournalTextMetrics.wordCount(in: resolvedText))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.lg) {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                        Text("Title")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                        TextField("Entry title (optional)", text: $title)
                            .font(DesignSystem.Typography.title3)
                            .focused($focusedField, equals: .title)
                            .onChange(of: title) { _, _ in
                                scheduleDraftSave()
                            }
                    }
                    .padding(DesignSystem.Spacing.md)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(DesignSystem.CornerRadius.md)

                    HStack {
                        Text("Date")
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                        Spacer()
                        DatePicker(
                            "",
                            selection: $date,
                            in: ...max(Date(), date),
                            displayedComponents: [.date, .hourAndMinute]
                        )
                        .labelsHidden()
                        .onChange(of: date) { _, _ in
                            scheduleDraftSave()
                        }
                    }
                    .padding(DesignSystem.Spacing.md)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(DesignSystem.CornerRadius.md)

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                        HStack {
                            Text("Content")
                                .font(DesignSystem.Typography.caption)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                            Spacer()
                            Text(wordCountLabel)
                                .font(DesignSystem.Typography.caption)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                        }

                        TextEditor(text: $text)
                            .font(DesignSystem.Typography.body)
                            .frame(minHeight: 200)
                            .focused($focusedField, equals: .content)
                            .onChange(of: text) { _, newValue in
                                wordCount = JournalTextMetrics.wordCount(in: newValue)
                                scheduleDraftSave()
                            }
                    }
                    .padding(DesignSystem.Spacing.md)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(DesignSystem.CornerRadius.md)
                }
                .padding(DesignSystem.Spacing.lg)
            }
            .background(DesignSystem.Colors.background)
            .navigationTitle("New Entry")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if hasUnsavedChanges {
                            showingDiscardAlert = true
                        } else {
                            didCommitOrDiscard = true
                            JournalDraftStore.clear(for: draftScope)
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveEntry() }
                        .fontWeight(.semibold)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .interactiveDismissDisabled(hasUnsavedChanges)
            .alert("Discard Draft?", isPresented: $showingDiscardAlert) {
                Button("Keep Editing", role: .cancel) { }
                Button("Discard", role: .destructive) {
                    discardAndDismiss()
                }
            } message: {
                Text("Your unsaved journal entry will be discarded.")
            }
            .onAppear {
                focusedField = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .title : .content
            }
            .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.willResignActive)) { _ in
                if !didCommitOrDiscard {
                    persistDraftImmediately()
                }
            }
            .onDisappear {
                draftSaveTask?.cancel()
                draftSaveTask = nil
                if !didCommitOrDiscard {
                    persistDraftImmediately()
                }
            }
        }
    }

    private func scheduleDraftSave() {
        draftSaveTask?.cancel()
        draftSaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, !didCommitOrDiscard else { return }
            persistDraftImmediately()
        }
    }

    private func persistDraftImmediately() {
        JournalDraftStore.save(
            JournalEntryDraft(title: title, content: text, date: date, updatedAt: Date()),
            for: draftScope
        )
    }

    private func discardAndDismiss() {
        didCommitOrDiscard = true
        draftSaveTask?.cancel()
        draftSaveTask = nil
        JournalDraftStore.clear(for: draftScope)
        dismiss()
    }

    private func saveEntry() {
        guard !book.isDeleted, book.managedObjectContext != nil else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = JournalEntry(context: viewContext)
        entry.title = trimmedTitle.isEmpty ? nil : trimmedTitle
        entry.content = text
        entry.createdDate = date
        entry.modifiedDate = Date()
        entry.id = UUID()
        entry.book = book
        viewContext.insert(entry)

        guard viewContext.inkSlateSave(module: "Journal") else {
            // Stay on the form so the text isn't lost; drop only the unsaved copy so a retry doesn't duplicate it.
            viewContext.delete(entry)
            return
        }

        if book.isDailyJournal {
            book.updateStreak(for: date)
        }

        didCommitOrDiscard = true
        draftSaveTask?.cancel()
        draftSaveTask = nil
        JournalDraftStore.clear(for: draftScope)
        lightHaptic()
        dismiss()
    }
}

// MARK: - Edit Entry View

struct EditEntryView: View {
    @ObservedObject var book: JournalBook
    @ObservedObject var entry: JournalEntry
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    @State private var title: String
    @State private var text: String
    @State private var createdDate: Date
    @State private var wordCount: Int
    @State private var showingDiscardAlert = false
    @State private var showingDeletedRecoveryAlert = false
    @State private var draftSaveTask: Task<Void, Never>?
    @State private var didCommitOrDiscard = false
    @FocusState private var focusedField: Field?

    enum Field { case title, content }

    private let initialTitle: String
    private let initialText: String
    private let initialDate: Date
    private let draftScope: JournalDraftStore.Scope

    private var isEntryRemoved: Bool {
        entry.isDeleted || entry.managedObjectContext == nil
    }

    private var hasUnsavedChanges: Bool {
        title != initialTitle || text != initialText || createdDate != initialDate
    }

    private var wordCountLabel: String {
        wordCount == 1 ? "1 word" : "\(wordCount) words"
    }

    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(book: JournalBook, entry: JournalEntry) {
        self.book = book
        self.entry = entry
        let baseTitle = entry.title ?? ""
        let baseText = entry.content ?? ""
        let baseDate = entry.createdDate ?? Date()
        let scope = JournalDraftStore.Scope.editEntry(entryKey: entry.draftStorageKey)

        self.initialTitle = baseTitle
        self.initialText = baseText
        self.initialDate = baseDate
        self.draftScope = scope

        let savedDraft = JournalDraftStore.load(for: scope)
        let entryModified = entry.modifiedDate ?? .distantPast
        let shouldRestoreDraft = savedDraft != nil && (savedDraft!.updatedAt >= entryModified)

        let resolvedTitle = shouldRestoreDraft ? savedDraft!.title : baseTitle
        let resolvedText = shouldRestoreDraft ? savedDraft!.content : baseText
        let resolvedDate = (shouldRestoreDraft ? savedDraft?.date : nil) ?? baseDate

        _title = State(initialValue: resolvedTitle)
        _text = State(initialValue: resolvedText)
        _createdDate = State(initialValue: resolvedDate)
        _wordCount = State(initialValue: JournalTextMetrics.wordCount(in: resolvedText))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: DesignSystem.Spacing.lg) {
                if isEntryRemoved {
                    HStack(alignment: .top, spacing: DesignSystem.Spacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(DesignSystem.Colors.warning)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("This entry was deleted on another device.")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.semibold)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                            Text("Tap Save to keep your writing as a new entry.")
                                .font(DesignSystem.Typography.caption)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                        }
                        Spacer()
                    }
                    .padding(DesignSystem.Spacing.md)
                    .background(DesignSystem.Colors.warning.opacity(0.12))
                    .cornerRadius(DesignSystem.CornerRadius.md)
                }

                VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                    Text("Title")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                    TextField("Entry title (optional)", text: $title)
                        .font(DesignSystem.Typography.title3)
                        .focused($focusedField, equals: .title)
                        .onChange(of: title) { _, _ in
                            scheduleDraftSave()
                        }
                }
                .padding(DesignSystem.Spacing.md)
                .background(DesignSystem.Colors.surface)
                .cornerRadius(DesignSystem.CornerRadius.md)

                HStack {
                    Text("Date")
                        .font(DesignSystem.Typography.body)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                    Spacer()
                    DatePicker(
                        "",
                        selection: $createdDate,
                        in: ...max(Date(), max(initialDate, createdDate)),
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .labelsHidden()
                    .onChange(of: createdDate) { _, _ in
                        scheduleDraftSave()
                    }
                }
                .padding(DesignSystem.Spacing.md)
                .background(DesignSystem.Colors.surface)
                .cornerRadius(DesignSystem.CornerRadius.md)

                VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                    HStack {
                        Text("Content")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                        Spacer()
                        Text(wordCountLabel)
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }

                    TextEditor(text: $text)
                        .font(DesignSystem.Typography.body)
                        .frame(minHeight: 300)
                        .focused($focusedField, equals: .content)
                        .onChange(of: text) { _, newValue in
                            wordCount = JournalTextMetrics.wordCount(in: newValue)
                            scheduleDraftSave()
                        }
                }
                .padding(DesignSystem.Spacing.md)
                .background(DesignSystem.Colors.surface)
                .cornerRadius(DesignSystem.CornerRadius.md)
            }
            .padding(DesignSystem.Spacing.lg)
        }
        .background(DesignSystem.Colors.background)
        .navigationTitle("Edit Entry")
        .inlineNavigationTitle()
        .navigationBarBackButtonHidden(hasUnsavedChanges)
        .interactiveDismissDisabled(hasUnsavedChanges)
        .toolbar {
            if hasUnsavedChanges {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        showingDiscardAlert = true
                    }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isEntryRemoved ? "Save as New" : "Save") {
                    saveEntry()
                }
                .fontWeight(.semibold)
                .disabled(!canSave)
            }
        }
        .alert("Discard Changes?", isPresented: $showingDiscardAlert) {
            Button("Keep Editing", role: .cancel) { }
            Button("Discard", role: .destructive) {
                discardAndDismiss()
            }
        } message: {
            Text("Your unsaved edits to this entry will be lost.")
        }
        .alert("Entry Deleted Elsewhere", isPresented: $showingDeletedRecoveryAlert) {
            Button("Save as New Entry") {
                saveAsNewEntry()
            }
            .disabled(!canSave || book.isDeleted || book.managedObjectContext == nil)
            Button("Discard", role: .destructive) {
                discardAndDismiss()
            }
            Button("Keep Editing", role: .cancel) { }
        } message: {
            Text("This entry was deleted while you were editing it. Would you like to save your writing as a new entry instead?")
        }
        .onChange(of: entry.isDeleted) { _, deleted in
            if deleted && !didCommitOrDiscard && canSave {
                showingDeletedRecoveryAlert = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.willResignActive)) { _ in
            if !didCommitOrDiscard && hasUnsavedChanges {
                persistDraftImmediately()
            }
        }
        .onDisappear {
            draftSaveTask?.cancel()
            draftSaveTask = nil
            if !didCommitOrDiscard && hasUnsavedChanges {
                persistDraftImmediately()
            }
        }
    }

    private func scheduleDraftSave() {
        draftSaveTask?.cancel()
        guard hasUnsavedChanges else {
            JournalDraftStore.clear(for: draftScope)
            return
        }
        draftSaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, !didCommitOrDiscard, hasUnsavedChanges else { return }
            persistDraftImmediately()
        }
    }

    private func persistDraftImmediately() {
        JournalDraftStore.save(
            JournalEntryDraft(title: title, content: text, date: createdDate, updatedAt: Date()),
            for: draftScope
        )
    }

    private func discardAndDismiss() {
        didCommitOrDiscard = true
        draftSaveTask?.cancel()
        draftSaveTask = nil
        JournalDraftStore.clear(for: draftScope)
        dismiss()
    }

    private func saveEntry() {
        guard canSave else { return }

        // If the entry was deleted on another device while editing, offer to save as a new entry
        // instead of silently discarding the user's writing.
        guard !isEntryRemoved else {
            showingDeletedRecoveryAlert = true
            return
        }

        let oldTitle = entry.title
        let oldContent = entry.content
        let oldCreatedDate = entry.createdDate
        let oldModifiedDate = entry.modifiedDate

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.title = trimmedTitle.isEmpty ? nil : trimmedTitle
        entry.content = text
        entry.createdDate = createdDate
        entry.modifiedDate = Date()

        if viewContext.inkSlateSave(module: "Journal") {
            if book.isDailyJournal && oldCreatedDate != createdDate {
                book.recomputeStreaks(in: viewContext)
            }
            didCommitOrDiscard = true
            draftSaveTask?.cancel()
            draftSaveTask = nil
            JournalDraftStore.clear(for: draftScope)
            lightHaptic()
            dismiss()
        } else {
            // Restore only this entry's fields rather than calling global viewContext.rollback().
            entry.title = oldTitle
            entry.content = oldContent
            entry.createdDate = oldCreatedDate
            entry.modifiedDate = oldModifiedDate
        }
    }

    private func saveAsNewEntry() {
        guard canSave, !book.isDeleted, book.managedObjectContext != nil else { return }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = JournalEntry(context: viewContext)
        replacement.id = UUID()
        replacement.title = trimmedTitle.isEmpty ? nil : trimmedTitle
        replacement.content = text
        replacement.createdDate = createdDate
        replacement.modifiedDate = Date()
        replacement.book = book
        viewContext.insert(replacement)

        guard viewContext.inkSlateSave(module: "Journal") else {
            viewContext.delete(replacement)
            return
        }

        if book.isDailyJournal {
            book.recomputeStreaks(in: viewContext)
        }

        didCommitOrDiscard = true
        draftSaveTask?.cancel()
        draftSaveTask = nil
        JournalDraftStore.clear(for: draftScope)
        lightHaptic()
        dismiss()
    }
}
