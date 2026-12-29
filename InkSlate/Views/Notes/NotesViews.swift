import SwiftUI
import Foundation
import Combine
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif
import CoreData

// MARK: - Lightweight Folder Counts (No Full Notes Fetch / Faulting)
private enum NotesFolderCountQuery {
    static func fetchCounts(in context: NSManagedObjectContext) -> (totalActive: Int, byProjectID: [NSManagedObjectID: Int]) {
        let activePredicate = NSPredicate(format: "isMarkedDeleted == NO")

        let totalRequest = NSFetchRequest<NSFetchRequestResult>(entityName: "Notes")
        totalRequest.predicate = activePredicate
        let totalActive = (try? context.count(for: totalRequest)) ?? 0

        let groupRequest = NSFetchRequest<NSDictionary>(entityName: "Notes")
        groupRequest.resultType = .dictionaryResultType
        groupRequest.predicate = NSPredicate(format: "isMarkedDeleted == NO AND project != nil")

        let countExpression = NSExpression(
            forFunction: "count:",
            arguments: [NSExpression(forKeyPath: "isMarkedDeleted")]
        )
        let countDesc = NSExpressionDescription()
        countDesc.name = "noteCount"
        countDesc.expression = countExpression
        countDesc.expressionResultType = .integer64AttributeType

        groupRequest.propertiesToFetch = ["project", countDesc]
        groupRequest.propertiesToGroupBy = ["project"]

        var byProjectID: [NSManagedObjectID: Int] = [:]
        if let rows = try? context.fetch(groupRequest) {
            for row in rows {
                if let projectID = row["project"] as? NSManagedObjectID,
                   let count = (row["noteCount"] as? NSNumber)?.intValue {
                    byProjectID[projectID] = count
                }
            }
        }
        return (totalActive, byProjectID)
    }
}

// MARK: - Main Notes List View
struct NotesListView: View {
    static let allNotesFolderSentinel = "__ALL_NOTES__"

    @Environment(\.managedObjectContext) private var viewContext

    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \FSProject.name, ascending: true)]
    ) private var projects: FetchedResults<FSProject>

    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \FSTag.name, ascending: true)]
    ) private var allTags: FetchedResults<FSTag>

    @StateObject private var searchDebouncer = SearchDebouncer(delay: 0.4)
    @State private var searchQuery: String = ""
    @FocusState private var isSearchFocused: Bool

    @State private var showingNewNoteSheet = false
    @State private var selectedNote: Notes?
    @State private var selectedProject: FSProject?
    @State private var selectedTagFilter: String?
    @State private var showingFoldersSheet = false
    @State private var showingNewProjectSheet = false
    @State private var showingProjectSettings = false
    @State private var showingTagManager = false
    @State private var noteToMove: Notes?
    @State private var noteForDetails: Notes?
    @State private var showingNoteDetails = false
    @State private var noteToPermanentlyDelete: Notes?

    @AppStorage("lastSelectedFolderID") private var lastSelectedFolderID: String?

    @State private var sortBy: SortBy = .modificationDate
    @State private var sortDirection: SortDirection = .descending
    @State private var showPinnedOnly = false

    @State private var showingDeletedNotes = false
    @State private var showingEmptyTrashAlert = false

    @State private var showingError = false
    @State private var errorMessage = ""
    @State private var isLoading = false

    /// Notes resolved once per background refresh, so body never has to do per-render Core Data lookups.
    @State private var resolvedNotes: [Notes] = []
    @State private var didLoadNoteList = false
    @State private var filterGeneration = 0
    @State private var refreshWorkItem: DispatchWorkItem?

    private var defaultProject: FSProject? {
        projects.first { $0.isDefault }
    }

    private func loadLastSelectedFolder() {
        if lastSelectedFolderID == Self.allNotesFolderSentinel {
            selectedProject = nil
            return
        }
        if let folderIDString = lastSelectedFolderID,
           let folderID = UUID(uuidString: folderIDString) {
            if let savedFolder = projects.first(where: { $0.id == folderID }) {
                selectedProject = savedFolder
                syncToolbarFiltersFromSelectedProject()
                return
            }
            lastSelectedFolderID = nil
        }

        if let fallbackDefault = defaultProject {
            selectedProject = fallbackDefault
            syncToolbarFiltersFromSelectedProject()
        } else {
            selectedProject = nil
        }
    }

    private func saveLastSelectedFolder(_ folder: FSProject?) {
        if let folder = folder {
            lastSelectedFolderID = folder.id?.uuidString
        } else {
            lastSelectedFolderID = Self.allNotesFolderSentinel
        }
    }

    private func syncToolbarFiltersFromSelectedProject() {
        guard let settings = selectedProject?.settings else { return }
        sortBy = SortBy.fromProjectSettings(settings.sortBy)
        sortDirection = SortDirection.fromProjectSettings(settings.sortOrder)
        showPinnedOnly = (settings.filterBy == "pinned")
    }

    private var tagColorByLowercasedName: [String: String] {
        var dict: [String: String] = [:]
        for tag in allTags {
            let name = (tag.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let key = name.lowercased()
            if dict[key] == nil { dict[key] = tag.color }
        }
        return dict
    }

    var body: some View {
        notesNavigationStack
            .modifier(NotesListPresentationModifier(
                showingFoldersSheet: $showingFoldersSheet,
                showingNewNoteSheet: $showingNewNoteSheet,
                showingNewProjectSheet: $showingNewProjectSheet,
                showingProjectSettings: $showingProjectSettings,
                showingTagManager: $showingTagManager,
                noteToMove: $noteToMove,
                selectedNote: $selectedNote,
                selectedProject: $selectedProject,
                showingError: $showingError,
                showingNoteDetails: $showingNoteDetails,
                noteForDetails: $noteForDetails,
                noteToPermanentlyDelete: $noteToPermanentlyDelete,
                errorMessage: errorMessage,
                tagColorByLowercasedName: tagColorByLowercasedName,
                onConfirmPermanentDelete: permanentlyDelete
            ))
            .modifier(NotesListLifecycleModifier(
                viewContext: viewContext,
                searchDebouncer: searchDebouncer,
                searchQuery: $searchQuery,
                selectedProject: $selectedProject,
                showingDeletedNotes: showingDeletedNotes,
                showPinnedOnly: showPinnedOnly,
                selectedTagFilter: selectedTagFilter,
                sortBy: sortBy,
                sortDirection: sortDirection,
                isEditorPresented: selectedNote != nil || showingNewNoteSheet,
                showingProjectSettings: showingProjectSettings,
                onLoadFolder: loadLastSelectedFolder,
                onSaveFolder: saveLastSelectedFolder,
                onSyncFolderSettings: syncToolbarFiltersFromSelectedProject,
                onPurgeTrash: purgeOldDeletedNotes,
                onRefresh: refreshFilteredNotes,
                onScheduleRefresh: { scheduleRefreshFilteredNotes(debounce: $0) }
            ))
    }

    private var notesNavigationStack: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                VStack(spacing: 0) {
                    notesHeroHeader
                    notesSearchAndFilters
                    if !didLoadNoteList {
                        Spacer(minLength: 0)
                    } else if filteredNotes.isEmpty {
                        notesEmptyState
                    } else {
                        notesListView
                    }
                }
            }
            .navigationTitle("")
            .inlineNavigationTitle()
            .toolbarBackgroundForNavigationBar(DesignSystem.Colors.background)
            .overlay { if isLoading { loadingOverlay } }
            .onDrop(of: [.plainText, .utf8PlainText, .fileURL], isTargeted: nil) { providers in
                handleNoteDrop(providers)
            }
            .onReceive(NotificationCenter.default.publisher(for: .inkSlateNewNote)) { _ in
                showingNewNoteSheet = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .inkSlateSearchNotes)) { _ in
                isSearchFocused = true
            }
            .onReceive(
                SharedStateManager.shared.$pendingOpenNoteID
                    .combineLatest(SharedStateManager.shared.$showSplashScreen)
                    .receive(on: DispatchQueue.main)
            ) { objectID, splashVisible in
                // Wait for the launch/splash transition to finish before presenting
                // the editor, otherwise the full-screen cover fights the layout.
                guard let objectID, !splashVisible else { return }
                SharedStateManager.shared.pendingOpenNoteID = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    openImportedNote(objectID)
                }
            }
        }
    }

    private func openImportedNote(_ objectID: NSManagedObjectID) {
        guard let note = try? viewContext.existingObject(with: objectID) as? Notes,
              !note.isMarkedDeleted else { return }
        selectedNote = note
    }
}

private struct NotesListPresentationModifier: ViewModifier {
    @Binding var showingFoldersSheet: Bool
    @Binding var showingNewNoteSheet: Bool
    @Binding var showingNewProjectSheet: Bool
    @Binding var showingProjectSettings: Bool
    @Binding var showingTagManager: Bool
    @Binding var noteToMove: Notes?
    @Binding var selectedNote: Notes?
    @Binding var selectedProject: FSProject?
    @Binding var showingError: Bool
    @Binding var showingNoteDetails: Bool
    @Binding var noteForDetails: Notes?
    @Binding var noteToPermanentlyDelete: Notes?
    let errorMessage: String
    let tagColorByLowercasedName: [String: String]
    let onConfirmPermanentDelete: (Notes) -> Void

    private var noteDetailsMessage: String {
        let created = (noteForDetails?.createdDate ?? Date()).formatted(.dateTime.month(.abbreviated).day().year(.defaultDigits))
        let modified = (noteForDetails?.modifiedDate ?? noteForDetails?.createdDate ?? Date()).formatted(.dateTime.month(.abbreviated).day().year(.defaultDigits))
        return "Created: \(created)\nLast edited: \(modified)"
    }

    func body(content: Content) -> some View {
        content
            .inkSlateSheet(isPresented: $showingFoldersSheet) {
                FoldersListView(selectedProject: $selectedProject)
            }
            .inkSlateSheet(isPresented: $showingNewNoteSheet) {
                NewNoteView(selectedProject: selectedProject)
            }
            .inkSlateSheet(isPresented: $showingNewProjectSheet) {
                NewProjectView()
            }
            .inkSlateSheet(isPresented: $showingProjectSettings) {
                if let project = selectedProject {
                    ProjectSettingsView(project: project)
                }
            }
            .inkSlateSheet(isPresented: $showingTagManager) {
                TagManagerView()
            }
            .inkSlateSheet(item: $noteToMove) { note in
                MoveToFolderView(note: note) {
                    noteToMove = nil
                }
            }
            .fullScreenCoverIfAvailable(item: $selectedNote) { note in
                Group {
                    if note.isMarkedDeleted {
                        Text("This note is in Recently Deleted. Restore it from the Trash list to edit.")
                            .padding()
                    } else if note.isDeleted {
                        Text("This note is no longer available.")
                            .padding()
                    } else {
                        TextEditorView(note: note, tagColorByLowercasedName: tagColorByLowercasedName)
                    }
                }
            }
            .alert("Error", isPresented: $showingError) {
                Button("OK") {}
            } message: {
                Text(errorMessage)
            }
            .alert("Note Details", isPresented: $showingNoteDetails) {
                Button("OK", role: .cancel) {
                    noteForDetails = nil
                }
            } message: {
                Text(noteDetailsMessage)
            }
            .alert(
                "Delete Note Permanently?",
                isPresented: Binding(
                    get: { noteToPermanentlyDelete != nil },
                    set: { if !$0 { noteToPermanentlyDelete = nil } }
                )
            ) {
                Button("Cancel", role: .cancel) {
                    noteToPermanentlyDelete = nil
                }
                Button("Delete Permanently", role: .destructive) {
                    if let doomed = noteToPermanentlyDelete {
                        noteToPermanentlyDelete = nil
                        onConfirmPermanentDelete(doomed)
                    }
                }
            } message: {
                Text("This note and its attachments will be permanently removed and cannot be recovered.")
            }
    }
}

private struct NotesListLifecycleModifier: ViewModifier {
    let viewContext: NSManagedObjectContext
    @ObservedObject var searchDebouncer: SearchDebouncer
    @Binding var searchQuery: String
    @Binding var selectedProject: FSProject?
    let showingDeletedNotes: Bool
    let showPinnedOnly: Bool
    let selectedTagFilter: String?
    let sortBy: SortBy
    let sortDirection: SortDirection
    let isEditorPresented: Bool
    let showingProjectSettings: Bool
    let onLoadFolder: () -> Void
    let onSaveFolder: (FSProject?) -> Void
    let onSyncFolderSettings: () -> Void
    let onPurgeTrash: () -> Void
    let onRefresh: () -> Void
    let onScheduleRefresh: (TimeInterval) -> Void

    @State private var pendingRefreshAfterEditorDismiss = false

    private static func changeAffectsNotesList(_ notification: Notification) -> Bool {
        let keys = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey, NSRefreshedObjectsKey, NSInvalidatedObjectsKey]
        for key in keys {
            guard let objects = notification.userInfo?[key] as? Set<NSManagedObject> else { continue }
            if objects.contains(where: { $0 is Notes || $0 is FSProject || $0 is ProjectSettings }) { return true }
        }
        // Invalidate-all / reset notifications carry no object sets.
        return notification.userInfo?[NSInvalidatedAllObjectsKey] != nil
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                NotesEncryptionRemoval.scheduleMigrationIfNeeded()
                onPurgeTrash()
                onLoadFolder()
                onRefresh()
                Task {
                    await NotePhotoSync.flushPendingUploads()
                }
            }
            .onReceive(searchDebouncer.$debouncedText) { value in
                searchQuery = value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .onChange(of: selectedProject) { _, newValue in
                onSaveFolder(newValue)
            }
            .onChange(of: showingDeletedNotes) { _, _ in onRefresh() }
            .onChange(of: selectedProject?.objectID) { _, _ in
                onSyncFolderSettings()
                onRefresh()
            }
            .onChange(of: showingProjectSettings) { oldValue, newValue in
                if oldValue && !newValue {
                    onSyncFolderSettings()
                    onRefresh()
                }
            }
            .onChange(of: showPinnedOnly) { _, _ in onRefresh() }
            .onChange(of: selectedTagFilter) { _, _ in onRefresh() }
            .onChange(of: sortBy) { _, _ in onRefresh() }
            .onChange(of: sortDirection) { _, _ in onRefresh() }
            .onChange(of: searchDebouncer.debouncedText) { _, _ in onRefresh() }
            .onChange(of: isEditorPresented) { oldValue, newValue in
                if oldValue && !newValue {
                    pendingRefreshAfterEditorDismiss = false
                    onRefresh()
                }
            }
            // Pause background list refreshes while the note editor or new note sheet is open so
            // auto-saves don't trigger redundant fetches and list diffs; refresh cleanly on dismiss.
            .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange, object: viewContext)) { notification in
                if Self.changeAffectsNotesList(notification) {
                    if isEditorPresented {
                        pendingRefreshAfterEditorDismiss = true
                    } else {
                        onScheduleRefresh(0.35)
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .cloudKitDataRefreshed)) { _ in
                if isEditorPresented {
                    pendingRefreshAfterEditorDismiss = true
                } else {
                    onScheduleRefresh(0.35)
                }
            }
    }
}

// MARK: - Folders List View (Sheet)
struct FoldersListView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss

    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \FSProject.name, ascending: true)]
    ) private var projects: FetchedResults<FSProject>

    @Binding var selectedProject: FSProject?

    @AppStorage("lastSelectedFolderID") private var lastSelectedFolderID: String?

    @State private var totalActiveNotesCount: Int = 0
    @State private var folderCountsByID: [NSManagedObjectID: Int] = [:]
    @State private var showingLocalNewFolder = false
    @State private var projectToDelete: FSProject?
    @State private var showingDeleteAlert = false
    @State private var projectToRename: FSProject?
    @State private var renameFolderText: String = ""
    @State private var showingRenameAlert = false
    @State private var showingFolderSaveError = false
    @State private var folderSaveErrorMessage = ""

    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.lg) {
                        Text("Folders")
                            .font(.system(size: 22, weight: .semibold, design: .rounded))
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                            .padding(.horizontal, DesignSystem.Spacing.lg)
                            .padding(.top, DesignSystem.Spacing.sm)

                        folderSelectCard(
                            title: "All notes",
                            subtitle: formattedNoteCount(totalActiveNotesCount),
                            isSelected: selectedProject == nil,
                            systemImage: "square.grid.2x2"
                        ) {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                                selectedProject = nil
                            }
                            saveFolderSelection(nil)
                            dismiss()
                        }
                        .padding(.horizontal, DesignSystem.Spacing.lg)

                        if !projects.isEmpty {
                            Text("Your folders")
                                .font(DesignSystem.Typography.headline)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                                .padding(.horizontal, DesignSystem.Spacing.lg)

                            ForEach(projects) { project in
                                folderSelectCard(
                                    title: project.name ?? "Unnamed folder",
                                    subtitle: formattedNoteCount(folderCountsByID[project.objectID] ?? 0),
                                    isSelected: selectedProject?.objectID == project.objectID,
                                    systemImage: "folder"
                                ) {
                                    withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                                        selectedProject = project
                                    }
                                    saveFolderSelection(project)
                                    dismiss()
                                }
                                .contextMenu {
                                    Button {
                                        projectToRename = project
                                        renameFolderText = (project.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                        showingRenameAlert = true
                                    } label: {
                                        Label("Rename folder", systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        projectToDelete = project
                                        showingDeleteAlert = true
                                    } label: {
                                        Label("Delete folder", systemImage: "trash")
                                    }
                                }
                                .padding(.horizontal, DesignSystem.Spacing.lg)
                            }
                        }

                        Button {
                            showingLocalNewFolder = true
                        } label: {
                            HStack {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 18, weight: .semibold))
                                Text("New folder")
                                    .font(DesignSystem.Typography.button)
                            }
                            .foregroundColor(DesignSystem.Colors.textInverse)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, DesignSystem.Spacing.lg)
                            .background(DesignSystem.Colors.accent)
                            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                        .padding(.top, DesignSystem.Spacing.sm)
                    }
                    .padding(.bottom, 32)
                }
            }
            .navigationTitle("")
            .inlineNavigationTitle()
            .toolbarBackgroundForNavigationBar(DesignSystem.Colors.background)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingLocalNewFolder = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                    }
                }
            }
            .onAppear {
                refreshFolderCounts()
            }
            .onChange(of: projects.count) { _, _ in
                refreshFolderCounts()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange, object: viewContext)) { notification in
                let keys = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey, NSRefreshedObjectsKey, NSInvalidatedObjectsKey]
                let relevant = notification.userInfo?[NSInvalidatedAllObjectsKey] != nil || keys.contains { key in
                    (notification.userInfo?[key] as? Set<NSManagedObject>)?.contains(where: { $0 is Notes || $0 is FSProject }) == true
                }
                if relevant {
                    refreshFolderCounts()
                }
            }
            .alert("Rename Folder", isPresented: $showingRenameAlert) {
                TextField("Folder name", text: $renameFolderText)
                Button("Cancel", role: .cancel) {
                    projectToRename = nil
                }
                Button("Save") {
                    if let project = projectToRename {
                        renameProject(project, to: renameFolderText)
                    }
                    projectToRename = nil
                }
            } message: {
                Text("Enter a new name for this folder.")
            }
            .alert("Delete Folder", isPresented: $showingDeleteAlert) {
                Button("Cancel", role: .cancel) { projectToDelete = nil }
                Button("Delete", role: .destructive) {
                    if let project = projectToDelete {
                        deleteProject(project)
                        projectToDelete = nil
                    }
                }
            } message: {
                Text("Are you sure you want to delete this folder? All notes in this folder will be moved to 'All Notes'.")
            }
            .inkSlateSheet(isPresented: $showingLocalNewFolder) {
                NewProjectView()
            }
            .alert("Couldn’t save", isPresented: $showingFolderSaveError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(folderSaveErrorMessage)
            }
        }
    }

    private func refreshFolderCounts() {
        let result = NotesFolderCountQuery.fetchCounts(in: viewContext)
        totalActiveNotesCount = result.totalActive
        folderCountsByID = result.byProjectID
    }

    private func formattedNoteCount(_ count: Int) -> String {
        count == 1 ? "1 note" : "\(count) notes"
    }

    @ViewBuilder
    private func folderSelectCard(
        title: String,
        subtitle: String,
        isSelected: Bool,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: DesignSystem.Spacing.lg) {
                ZStack {
                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md, style: .continuous)
                        .fill(DesignSystem.Colors.backgroundTertiary)
                        .frame(width: 44, height: 44)
                    Image(systemName: systemImage)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(DesignSystem.Typography.title3)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                    Text(subtitle)
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                }
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(DesignSystem.Colors.accent)
                        .font(.system(size: 18, weight: .medium))
                }
            }
            .padding(DesignSystem.Spacing.lg)
            .background(DesignSystem.Colors.surface)
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                    .stroke(isSelected ? DesignSystem.Colors.accent : DesignSystem.Colors.border, lineWidth: isSelected ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func renameProject(_ project: FSProject, to rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            folderSaveErrorMessage = "Folder name can't be blank."
            showingFolderSaveError = true
            return
        }
        if trimmed.contains(",") {
            folderSaveErrorMessage = "Folder names can't contain commas."
            showingFolderSaveError = true
            return
        }
        let isDuplicate = projects.contains { other in
            other.objectID != project.objectID &&
            (other.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(trimmed) == .orderedSame
        }
        if isDuplicate {
            folderSaveErrorMessage = "A folder named “\(trimmed)” already exists."
            showingFolderSaveError = true
            return
        }

        let previousName = project.name
        project.name = trimmed
        project.modifiedDate = Date()

        if !viewContext.inkSlateSave(module: "Notes") {
            project.name = previousName
            viewContext.refresh(project, mergeChanges: false)
            folderSaveErrorMessage = "Failed to rename folder."
            showingFolderSaveError = true
        }
    }

    private func deleteProject(_ project: FSProject) {
        mediumHaptic()

        if selectedProject?.objectID == project.objectID {
            selectedProject = nil
            saveFolderSelection(nil)
        }

        let notesRequest = NSFetchRequest<Notes>(entityName: "Notes")
        notesRequest.predicate = NSPredicate(format: "project == %@", project)
        notesRequest.fetchBatchSize = 50
        let affectedNotes = (try? viewContext.fetch(notesRequest)) ?? []
        for note in affectedNotes {
            note.project = nil
            note.modifiedDate = Date()
        }

        viewContext.delete(project)

        if !viewContext.inkSlateSave(module: "Notes") {
            viewContext.refresh(project, mergeChanges: false)
            for note in affectedNotes {
                viewContext.refresh(note, mergeChanges: false)
            }
            folderSaveErrorMessage = "Failed to delete folder."
            showingFolderSaveError = true
        } else {
            refreshFolderCounts()
        }
    }

    private func saveFolderSelection(_ folder: FSProject?) {
        if let folder = folder {
            lastSelectedFolderID = folder.id?.uuidString
        } else {
            lastSelectedFolderID = NotesListView.allNotesFolderSentinel
        }
    }
}

extension NotesListView {
    private func handleNoteDrop(_ providers: [NSItemProvider]) -> Bool {
        let targetProjectID = showingDeletedNotes ? nil : selectedProject?.objectID
        var handled = false

        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL? = {
                        if let u = item as? URL { return u }
                        if let data = item as? Data {
                            return URL(dataRepresentation: data, relativeTo: nil)
                        }
                        return nil
                    }()
                    guard let url else { return }
                    DispatchQueue.main.async {
                        SharedImportManager.importDroppedFileURL(url, projectObjectID: targetProjectID, in: viewContext)
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                handled = true
                provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                    let text: String? = {
                        if let s = item as? String { return s }
                        if let data = item as? Data { return String(data: data, encoding: .utf8) }
                        return nil
                    }()
                    guard let text, !text.isEmpty else { return }
                    DispatchQueue.main.async {
                        SharedImportManager.importDroppedText(text, projectObjectID: targetProjectID, in: viewContext)
                    }
                }
            }
        }

        return handled
    }

    private var notesHeroHeader: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            HStack(alignment: .top, spacing: DesignSystem.Spacing.lg) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(showingDeletedNotes ? "Recently deleted" : "Notes")
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                    Text(notesHeroSubtitle)
                        .font(DesignSystem.Typography.subheadline)
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                }
                Spacer(minLength: 0)
                if showingDeletedNotes {
                    Button {
                        lightHaptic()
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                            showingDeletedNotes = false
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.backward")
                                .font(.system(size: 12, weight: .semibold))
                            Text("Notes")
                                .font(DesignSystem.Typography.button)
                        }
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .padding(.horizontal, DesignSystem.Spacing.md)
                        .padding(.vertical, DesignSystem.Spacing.sm)
                        .background(DesignSystem.Colors.surface)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule()
                                .stroke(DesignSystem.Colors.border, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back to notes")
                } else {
                    HStack(spacing: DesignSystem.Spacing.md) {
                        Button {
                            lightHaptic()
                            showingTagManager = true
                        } label: {
                            Image(systemName: "tag")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                                .frame(width: 36, height: 36)
                                .background(DesignSystem.Colors.surface)
                                .clipShape(Circle())
                                .overlay(Circle().stroke(DesignSystem.Colors.border, lineWidth: 1))
                        }
                        .accessibilityLabel("Tags")
                        if selectedProject != nil {
                            Button {
                                lightHaptic()
                                showingProjectSettings = true
                            } label: {
                                Image(systemName: "gearshape")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                                    .frame(width: 36, height: 36)
                                    .background(DesignSystem.Colors.surface)
                                    .clipShape(Circle())
                                    .overlay(Circle().stroke(DesignSystem.Colors.border, lineWidth: 1))
                            }
                            .accessibilityLabel("Folder settings")
                        }
                        Button {
                            mediumHaptic()
                            showingNewNoteSheet = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(DesignSystem.Colors.textInverse)
                                .frame(width: 40, height: 40)
                                .background(DesignSystem.Colors.accent)
                                .clipShape(Circle())
                        }
                        .accessibilityLabel("New note")
                    }
                }
            }
        }
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .padding(.top, DesignSystem.Spacing.md)
    }
    
    private var notesHeroSubtitle: String {
        if showingDeletedNotes {
            return "Permanently removed after 30 days"
        }
        if let p = selectedProject, let name = p.name, !name.isEmpty {
            return "Folder · \(name)"
        }
        return "Capture ideas in one place"
    }
    
    private var notesSearchAndFilters: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            SearchBar(text: $searchDebouncer.searchText, isFocused: $isSearchFocused)
                .padding(.horizontal, DesignSystem.Spacing.lg)
            if !showingDeletedNotes {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: DesignSystem.Spacing.md) {
                        Button {
                            lightHaptic()
                            showingFoldersSheet = true
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "folder.fill")
                                    .font(.system(size: 13, weight: .medium))
                                Text(folderChipTitle)
                                    .font(DesignSystem.Typography.headline)
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundColor(DesignSystem.Colors.textTertiary)
                            }
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                            .padding(.horizontal, DesignSystem.Spacing.lg)
                            .padding(.vertical, 10)
                            .background(DesignSystem.Colors.surface)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(DesignSystem.Colors.border, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Choose folder")

                        Button {
                            lightHaptic()
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.78)) {
                                showingDeletedNotes = true
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "trash")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("Deleted")
                                    .font(DesignSystem.Typography.headline)
                            }
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .padding(.horizontal, DesignSystem.Spacing.lg)
                            .padding(.vertical, 10)
                            .background(DesignSystem.Colors.surface)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(DesignSystem.Colors.border, lineWidth: 1))
                        }
                        .buttonStyle(.plain)

                        NotesFilterPill(
                            title: "Pinned",
                            icon: "pin.fill",
                            isOn: showPinnedOnly
                        ) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showPinnedOnly.toggle()
                            }
                        }

                        if let activeTag = selectedTagFilter {
                            Button {
                                lightHaptic()
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    selectedTagFilter = nil
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "tag.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                    Text(activeTag)
                                        .font(DesignSystem.Typography.headline)
                                        .lineLimit(1)
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                .foregroundColor(DesignSystem.Colors.textInverse)
                                .padding(.horizontal, DesignSystem.Spacing.lg)
                                .padding(.vertical, 10)
                                .background(DesignSystem.Colors.accent)
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear tag filter \(activeTag)")
                        } else if !allTags.isEmpty {
                            Menu {
                                ForEach(allTags) { tag in
                                    let name = (tag.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !name.isEmpty {
                                        Button {
                                            selectedTagFilter = name
                                        } label: {
                                            Label(name, systemImage: "tag")
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "tag")
                                        .font(.system(size: 12, weight: .semibold))
                                    Text("Tag")
                                        .font(DesignSystem.Typography.headline)
                                }
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                                .padding(.horizontal, DesignSystem.Spacing.lg)
                                .padding(.vertical, 10)
                                .background(DesignSystem.Colors.surface)
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(DesignSystem.Colors.border, lineWidth: 1))
                            }
                        }

                        Menu {
                            Section("Sort by") {
                                Button { sortBy = .modificationDate } label: {
                                    sortMenuLabel("Modified", isSelected: sortBy == .modificationDate)
                                }
                                Button { sortBy = .creationDate } label: {
                                    sortMenuLabel("Created", isSelected: sortBy == .creationDate)
                                }
                                Button { sortBy = .title } label: {
                                    sortMenuLabel("Title", isSelected: sortBy == .title)
                                }
                                Button { sortBy = .pin } label: {
                                    sortMenuLabel("Pin", isSelected: sortBy == .pin)
                                }
                            }
                            Section("Order") {
                                Button { sortDirection = .ascending } label: {
                                    sortMenuLabel("Ascending", isSelected: sortDirection == .ascending)
                                }
                                Button { sortDirection = .descending } label: {
                                    sortMenuLabel("Descending", isSelected: sortDirection == .descending)
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.up.arrow.down")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("Sort")
                                    .font(DesignSystem.Typography.headline)
                            }
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .padding(.horizontal, DesignSystem.Spacing.lg)
                            .padding(.vertical, 10)
                            .background(DesignSystem.Colors.surface)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(DesignSystem.Colors.border, lineWidth: 1))
                        }
                    }
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                }
            }
        }
        .padding(.bottom, DesignSystem.Spacing.sm)
    }

    @ViewBuilder
    private func sortMenuLabel(_ title: String, isSelected: Bool) -> some View {
        if isSelected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }
    
    private var folderChipTitle: String {
        selectedProject?.name ?? "All notes"
    }
    
    private var hasActiveListFilter: Bool {
        !searchQuery.isEmpty || showPinnedOnly || selectedTagFilter != nil
    }

    private var notesEmptyState: some View {
        VStack(spacing: DesignSystem.Spacing.xl) {
            ZStack {
                Circle()
                    .fill(DesignSystem.Colors.backgroundSecondary)
                    .frame(width: 88, height: 88)
                Image(systemName: showingDeletedNotes ? "trash" : "note.text")
                    .font(.system(size: 32, weight: .light))
                    .foregroundColor(DesignSystem.Colors.textTertiary)
            }
            VStack(spacing: DesignSystem.Spacing.sm) {
                Text(showingDeletedNotes ? "Trash is empty" : (hasActiveListFilter ? "Nothing matches" : "No notes yet"))
                    .font(DesignSystem.Typography.title2)
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                Text(showingDeletedNotes ? "Deleted notes appear here." : (hasActiveListFilter ? "Try a different search, tag, or folder." : "Start with a new note — tap the + button above."))
                    .font(DesignSystem.Typography.callout)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, DesignSystem.Spacing.xxl)
            }
            if !showingDeletedNotes && !hasActiveListFilter {
                Button {
                    mediumHaptic()
                    showingNewNoteSheet = true
                } label: {
                    Text("New note")
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.textInverse)
                        .padding(.horizontal, DesignSystem.Spacing.xxl)
                        .padding(.vertical, DesignSystem.Spacing.md)
                        .background(DesignSystem.Colors.accent)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, 40)
    }

    private var notesListView: some View {
        List {
            if showingDeletedNotes {
                Section { trashHeaderView }
            }

            ForEach(displayNoteSections) { section in
                if let header = section.header {
                    Section(header: Text(header)) {
                        ForEach(section.notes, id: \.objectID) { note in
                            noteListRow(note)
                        }
                    }
                } else {
                    ForEach(section.notes, id: \.objectID) { note in
                        noteListRow(note)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .transaction { transaction in
            transaction.animation = nil
        }
        .padding(.bottom, 88)
    }

    private var trashHeaderView: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            HStack(alignment: .top, spacing: DesignSystem.Spacing.md) {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundColor(DesignSystem.Colors.warning)
                Text("Notes are permanently deleted after 30 days.")
                    .font(DesignSystem.Typography.callout)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
            }
            Button(role: .destructive) {
                showingEmptyTrashAlert = true
            } label: {
                HStack {
                    Image(systemName: "trash.slash")
                    Text("Empty trash")
                }
                .font(DesignSystem.Typography.button)
                .frame(maxWidth: .infinity)
                .padding(.vertical, DesignSystem.Spacing.md)
            }
            .buttonStyle(.bordered)
            .tint(DesignSystem.Colors.error)
            .alert("Empty Trash", isPresented: $showingEmptyTrashAlert) {
                Button("Cancel", role: .cancel) {}
                Button("Delete All", role: .destructive) { emptyTrash() }
            } message: {
                Text("All notes in Recently Deleted will be permanently removed. This action cannot be undone.")
            }
        }
        .padding(DesignSystem.Spacing.lg)
        .background(DesignSystem.Colors.surface)
        .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                .stroke(DesignSystem.Colors.border, lineWidth: 1)
        )
        .listRowInsets(EdgeInsets(
            top: 8,
            leading: DesignSystem.Spacing.lg,
            bottom: 8,
            trailing: DesignSystem.Spacing.lg
        ))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private var loadingOverlay: some View {
        ZStack {
            Color.black.opacity(0.25).ignoresSafeArea()
            VStack(spacing: DesignSystem.Spacing.lg) {
                ProgressView()
                    .scaleEffect(1.15)
                    .tint(DesignSystem.Colors.accent)
                Text("Working…")
                    .font(DesignSystem.Typography.callout)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
            }
            .padding(DesignSystem.Spacing.xxl)
            .background(DesignSystem.Colors.surface)
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl, style: .continuous)
                    .stroke(DesignSystem.Colors.border, lineWidth: 1)
            )
            .shadow(color: DesignSystem.Shadows.medium.opacity(0.4), radius: 20, x: 0, y: 10)
        }
    }

    private func softDelete(_ note: Notes) {
        mediumHaptic()

        if selectedNote?.objectID == note.objectID { selectedNote = nil }

        note.isMarkedDeleted = true
        note.deletedDate = Date()
        note.modifiedDate = Date()

        if !viewContext.inkSlateSave(module: "Notes") {
            note.isMarkedDeleted = false
            note.deletedDate = nil
            errorMessage = "Failed to delete note."
            showingError = true
        }
    }

    private func restoreNote(_ note: Notes) {
        lightHaptic()

        note.isMarkedDeleted = false
        note.deletedDate = nil
        note.modifiedDate = Date()

        saveOrAlert("Failed to restore note")
    }

    private func permanentlyDelete(_ note: Notes) {
        heavyHaptic()

        if selectedNote?.objectID == note.objectID {
            selectedNote = nil
        }
        let noteUUID = note.id
        let photoRecordNames = NotePhotoRefCollector.allRecordNames(content: note.content, imageUrlsJSON: note.imageUrls)
        let attachmentRefs = Self.extractAttachmentLocalRefs(from: note.attachments)

        viewContext.delete(note)
        if viewContext.inkSlateSave(module: "Notes") {
            // Only remove local and CloudKit assets once the note is really gone.
            NotePhotoCloudHydrator.discardLocalCopies(recordNames: photoRecordNames)
            CloudKitAssetService.discardCachedNoteAttachments(recordNames: attachmentRefs.recordNames)
            Self.discardPendingShareImportFiles(relativePaths: attachmentRefs.relativePaths)
            if let noteUUID {
                PersistenceController.shared.cleanUpCloudAssets(forNoteIDs: [noteUUID])
            }
        } else {
            viewContext.refresh(note, mergeChanges: false)
            errorMessage = "Failed to permanently delete note."
            showingError = true
        }
    }

    private static func extractAttachmentLocalRefs(from json: String?) -> (recordNames: [String], relativePaths: [String]) {
        guard let json,
              let data = json.data(using: .utf8),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else {
            return ([], [])
        }
        var recordNames: [String] = []
        var relativePaths: [String] = []
        for entry in entries {
            if let recordName = entry["recordName"], !recordName.isEmpty {
                recordNames.append(recordName)
            }
            if let relativePath = entry["relativePath"], !relativePath.isEmpty {
                relativePaths.append(relativePath)
            }
        }
        return (recordNames, relativePaths)
    }

    private static func discardPendingShareImportFiles(relativePaths: [String]) {
        guard !relativePaths.isEmpty,
              let groupURL = FileManager.default.containerURL(
                  forSecurityApplicationGroupIdentifier: SharedImportManager.appGroupID
              ) else {
            return
        }
        let shareAttachmentsDir = groupURL
            .appendingPathComponent("share-import-attachments", isDirectory: true)
            .standardizedFileURL
        let allowedPrefix = shareAttachmentsDir.path.hasSuffix("/")
            ? shareAttachmentsDir.path
            : shareAttachmentsDir.path + "/"
        let fm = FileManager.default
        for relativePath in Set(relativePaths) {
            let candidate = groupURL.appendingPathComponent(relativePath, isDirectory: false).standardizedFileURL
            guard candidate.path.hasPrefix(allowedPrefix) else { continue }
            if fm.fileExists(atPath: candidate.path) {
                try? fm.removeItem(at: candidate)
            }
        }
    }

    private func emptyTrash() {
        withAnimation(.easeInOut) { isLoading = true }
        let persistence = PersistenceController.shared
        let bg = persistence.backgroundContext()
        bg.perform {
            do {
                let doomedIDs = try persistence.deleteNotes(
                    matching: NSPredicate(format: "isMarkedDeleted == YES"),
                    in: bg
                )
                persistence.cleanUpCloudAssets(forNoteIDs: doomedIDs)
                DispatchQueue.main.async {
                    selectedNote = nil
                    withAnimation(.easeInOut) { isLoading = false }
                }
            } catch {
                DispatchQueue.main.async {
                    errorMessage = "Failed to empty trash: \(error.localizedDescription)"
                    showingError = true
                    withAnimation(.easeInOut) { isLoading = false }
                }
            }
        }
    }

    private func togglePin(_ note: Notes) {
        mediumHaptic()

        note.isPinned.toggle()
        note.modifiedDate = Date()

        saveOrAlert("Failed to toggle pin")
    }

    private func purgeOldDeletedNotes() {
        let persistence = PersistenceController.shared
        let bg = persistence.backgroundContext()
        bg.perform {
            let cutoffDate = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
            let deletedPred = NSPredicate(format: "isMarkedDeleted == YES AND deletedDate != nil AND deletedDate < %@", cutoffDate as NSDate)
            let legacyPred = NSPredicate(format: "isMarkedDeleted == YES AND deletedDate == nil AND modifiedDate < %@", cutoffDate as NSDate)
            do {
                let doomedIDs = try persistence.deleteNotes(
                    matching: NSCompoundPredicate(orPredicateWithSubpredicates: [deletedPred, legacyPred]),
                    in: bg
                )
                persistence.cleanUpCloudAssets(forNoteIDs: doomedIDs)
                guard !doomedIDs.isEmpty else { return }
                DispatchQueue.main.async {
                    clearSelectedNoteIfPurgedOrInvalid()
                }
            } catch {
                DispatchQueue.main.async {
                    errorMessage = "Failed to remove old deleted notes: \(error.localizedDescription)"
                    showingError = true
                }
            }
        }
    }

    private func clearSelectedNoteIfPurgedOrInvalid() {
        guard let sn = selectedNote else { return }
        if sn.isDeleted {
            selectedNote = nil
            return
        }
        do {
            _ = try viewContext.existingObject(with: sn.objectID)
        } catch {
            selectedNote = nil
        }
    }

    private func saveOrAlert(_ prefix: String) {
        if !viewContext.inkSlateSave(module: "Notes") {
            errorMessage = "\(prefix)."
            showingError = true
        }
    }
    
    /// Cheap per-render filter: drops notes deleted since the last refresh instead of fetching again.
    private var filteredNotes: [Notes] {
        resolvedNotes.filter { !$0.isDeleted && $0.managedObjectContext != nil }
    }
    
    private var rowDisplaySettings: (showCreated: Bool, showModified: Bool, showPreview: Bool, showTags: Bool) {
        guard let s = selectedProject?.settings else {
            return (true, true, true, true)
        }
        return (s.showCreatedDate, s.showModifiedDate, s.showPreview, s.showTags)
    }
    
    private static func note(_ note: Notes, hasExactTag tagName: String) -> Bool {
        let trimmedTarget = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty else { return true }
        return (note.tags ?? "")
            .components(separatedBy: ",")
            .contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(trimmedTarget) == .orderedSame }
    }

    private func refreshFilteredNotes() {
        let folderSettings = (!showingDeletedNotes) ? selectedProject?.settings : nil
        let query = searchDebouncer.debouncedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedProjectID = selectedProject?.objectID
        // Toolbar sort & pinned controls always take effect (initialized from folder settings on folder switch).
        let effectiveSortBy = sortBy
        let ascending = (sortDirection == .ascending)
        let effectivePinnedOnly = showPinnedOnly
        let folderUnpinnedOnly = (!showPinnedOnly && !showingDeletedNotes && folderSettings?.filterBy == "unpinned")
        let activeTagFilter = (!showingDeletedNotes) ? selectedTagFilter?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let scope = folderSettings?.searchScope ?? "titleAndContent"
        let isDeletedView = showingDeletedNotes

        filterGeneration += 1
        let generation = filterGeneration
        let bg = PersistenceController.shared.backgroundContext()
        bg.perform {
            var basePredicates: [NSPredicate] = [
                NSPredicate(format: "isMarkedDeleted == %@", NSNumber(value: isDeletedView))
            ]

            if let selectedProjectID, !isDeletedView {
                if let bgProject = try? bg.existingObject(with: selectedProjectID) as? FSProject, !bgProject.isDeleted {
                    basePredicates.append(NSPredicate(format: "project == %@", bgProject))
                } else {
                    DispatchQueue.main.async {
                        guard generation == filterGeneration else { return }
                        if selectedProject?.objectID == selectedProjectID {
                            selectedProject = nil
                        }
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            resolvedNotes = []
                            didLoadNoteList = true
                        }
                    }
                    return
                }
            }

            if !isDeletedView {
                if effectivePinnedOnly {
                    basePredicates.append(NSPredicate(format: "isPinned == YES"))
                } else if folderUnpinnedOnly {
                    basePredicates.append(NSPredicate(format: "isPinned == NO"))
                }
                if let tag = activeTagFilter, !tag.isEmpty {
                    basePredicates.append(NSPredicate(format: "tags != nil AND tags CONTAINS[cd] %@", tag))
                }
            }

            let sortDescriptors: [NSSortDescriptor]
            switch effectiveSortBy {
            case .title:
                sortDescriptors = [NSSortDescriptor(key: "title", ascending: ascending, selector: #selector(NSString.localizedCaseInsensitiveCompare(_:)))]
            case .creationDate:
                sortDescriptors = [NSSortDescriptor(key: "createdDate", ascending: ascending)]
            case .modificationDate:
                sortDescriptors = [NSSortDescriptor(key: "modifiedDate", ascending: ascending)]
            case .pin:
                sortDescriptors = [NSSortDescriptor(key: "modifiedDate", ascending: false)]
            }

            let finalSortDescriptors: [NSSortDescriptor] = effectiveSortBy == .pin
                ? ([NSSortDescriptor(key: "isPinned", ascending: ascending)] + sortDescriptors)
                : ([NSSortDescriptor(key: "isPinned", ascending: false)] + sortDescriptors)

            let ids: [NSManagedObjectID]
            if query.isEmpty {
                if let tag = activeTagFilter, !tag.isEmpty {
                    let tagFetch = NSFetchRequest<Notes>(entityName: "Notes")
                    tagFetch.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: basePredicates)
                    tagFetch.sortDescriptors = finalSortDescriptors
                    tagFetch.fetchBatchSize = 50
                    let candidates = (try? bg.fetch(tagFetch)) ?? []
                    var matched: [NSManagedObjectID] = []
                    for note in candidates {
                        autoreleasepool {
                            if Self.note(note, hasExactTag: tag) {
                                matched.append(note.objectID)
                            }
                            bg.refresh(note, mergeChanges: false)
                        }
                    }
                    ids = matched
                } else {
                    let fetch = NSFetchRequest<NSManagedObjectID>(entityName: "Notes")
                    fetch.resultType = .managedObjectIDResultType
                    fetch.fetchBatchSize = 80
                    fetch.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: basePredicates)
                    fetch.sortDescriptors = finalSortDescriptors
                    ids = (try? bg.fetch(fetch)) ?? []
                }
            } else if scope == "title" {
                var titlePreds = basePredicates
                titlePreds.append(NSPredicate(format: "title CONTAINS[cd] %@", query))
                if let tag = activeTagFilter, !tag.isEmpty {
                    let noteFetch = NSFetchRequest<Notes>(entityName: "Notes")
                    noteFetch.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: titlePreds)
                    noteFetch.sortDescriptors = finalSortDescriptors
                    noteFetch.fetchBatchSize = 50
                    let candidates = (try? bg.fetch(noteFetch)) ?? []
                    var matched: [NSManagedObjectID] = []
                    for note in candidates {
                        autoreleasepool {
                            if Self.note(note, hasExactTag: tag) {
                                matched.append(note.objectID)
                            }
                            bg.refresh(note, mergeChanges: false)
                        }
                    }
                    ids = matched
                } else {
                    let fetch = NSFetchRequest<NSManagedObjectID>(entityName: "Notes")
                    fetch.resultType = .managedObjectIDResultType
                    fetch.fetchBatchSize = 80
                    fetch.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: titlePreds)
                    fetch.sortDescriptors = finalSortDescriptors
                    ids = (try? bg.fetch(fetch)) ?? []
                }
            } else {
                // Step 1: Fast SQLite metadata search on title/preview/tags (never scans base64 `content` blobs in SQLite).
                let titlePred = NSPredicate(format: "title CONTAINS[cd] %@", query)
                let previewPred = NSPredicate(format: "preview CONTAINS[cd] %@", query)
                let tagsPred = NSPredicate(format: "tags CONTAINS[cd] %@", query)
                let metadataOr: NSPredicate = (scope == "content")
                    ? NSCompoundPredicate(orPredicateWithSubpredicates: [previewPred, tagsPred])
                    : NSCompoundPredicate(orPredicateWithSubpredicates: [titlePred, previewPred, tagsPred])

                let metaFetch = NSFetchRequest<NSManagedObjectID>(entityName: "Notes")
                metaFetch.resultType = .managedObjectIDResultType
                metaFetch.fetchBatchSize = 80
                metaFetch.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: basePredicates + [metadataOr])
                var matchedIDSet = Set<NSManagedObjectID>((try? bg.fetch(metaFetch)) ?? [])

                // Step 2: Check decoded plain text of remaining notes inside autoreleasepool, releasing faults immediately.
                var remainingPreds = basePredicates
                remainingPreds.append(NSPredicate(format: "content != nil AND content != ''"))
                if !matchedIDSet.isEmpty {
                    remainingPreds.append(NSPredicate(format: "NOT (SELF IN %@)", Array(matchedIDSet)))
                }
                let contentFetch = NSFetchRequest<Notes>(entityName: "Notes")
                contentFetch.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: remainingPreds)
                contentFetch.fetchBatchSize = 50
                let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

                if let candidates = try? bg.fetch(contentFetch) {
                    for note in candidates {
                        autoreleasepool {
                            if let content = note.content, !content.isEmpty {
                                let plain = MarkdownSerialization.searchablePlainText(from: content)
                                if plain.range(of: query, options: opts) != nil {
                                    if let tag = activeTagFilter, !tag.isEmpty {
                                        if Self.note(note, hasExactTag: tag) {
                                            matchedIDSet.insert(note.objectID)
                                        }
                                    } else {
                                        matchedIDSet.insert(note.objectID)
                                    }
                                }
                            }
                            bg.refresh(note, mergeChanges: false)
                        }
                    }
                }

                // If an active tag filter is set, verify exact tag match on metadata hits too.
                if let tag = activeTagFilter, !tag.isEmpty, !matchedIDSet.isEmpty {
                    let verifyFetch = NSFetchRequest<Notes>(entityName: "Notes")
                    verifyFetch.predicate = NSPredicate(format: "SELF IN %@", Array(matchedIDSet))
                    verifyFetch.sortDescriptors = finalSortDescriptors
                    verifyFetch.fetchBatchSize = 50
                    var verifiedIDs: [NSManagedObjectID] = []
                    if let hits = try? bg.fetch(verifyFetch) {
                        for note in hits {
                            autoreleasepool {
                                if Self.note(note, hasExactTag: tag) {
                                    verifiedIDs.append(note.objectID)
                                }
                                bg.refresh(note, mergeChanges: false)
                            }
                        }
                    }
                    ids = verifiedIDs
                } else if matchedIDSet.isEmpty {
                    ids = []
                } else {
                    // Step 3: Fetch final sorted object IDs in SQLite order.
                    let sortedFetch = NSFetchRequest<NSManagedObjectID>(entityName: "Notes")
                    sortedFetch.resultType = .managedObjectIDResultType
                    sortedFetch.predicate = NSPredicate(format: "SELF IN %@", Array(matchedIDSet))
                    sortedFetch.sortDescriptors = finalSortDescriptors
                    ids = (try? bg.fetch(sortedFetch)) ?? []
                }
            }

            DispatchQueue.main.async {
                guard generation == filterGeneration else { return }
                let resolved: [Notes]
                if ids.isEmpty {
                    resolved = []
                } else {
                    let batchRequest = NSFetchRequest<Notes>(entityName: "Notes")
                    batchRequest.predicate = NSPredicate(format: "SELF IN %@", ids)
                    batchRequest.fetchBatchSize = 40
                    batchRequest.relationshipKeyPathsForPrefetching = ["project"]
                    let fetched = (try? viewContext.fetch(batchRequest)) ?? []
                    let byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.objectID, $0) })
                    resolved = ids.compactMap { byID[$0] }
                }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    resolvedNotes = resolved
                    didLoadNoteList = true
                }
            }
        }
    }

    /// Debounces expensive "fetch IDs on a background context" filtering work
    @MainActor
    private func scheduleRefreshFilteredNotes(debounce: TimeInterval) {
        refreshWorkItem?.cancel()
        let item = DispatchWorkItem { refreshFilteredNotes() }
        refreshWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce, execute: item)
    }

    private struct NotesListSectionModel: Identifiable {
        let id: String
        let header: String?
        let notes: [Notes]
    }

    private static let noteDaySectionFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    private var displayNoteSections: [NotesListSectionModel] {
        let notes = filteredNotes
        let groupBy = (!showingDeletedNotes) ? (selectedProject?.settings?.groupBy ?? "none") : "none"
        guard groupBy != "none" else {
            return [NotesListSectionModel(id: "all", header: nil, notes: notes)]
        }
        if groupBy == "tag" {
            var buckets: [String: [Notes]] = [:]
            for n in notes {
                let key = firstTagToken(from: n.tags) ?? "Untagged"
                buckets[key, default: []].append(n)
            }
            let keys = buckets.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            return keys.map { k in
                NotesListSectionModel(id: "tag:\(k)", header: k, notes: buckets[k] ?? [])
            }
        }
        if groupBy == "date" {
            let cal = Calendar.current
            let pinned = notes.filter { $0.isPinned }
            let unpinned = notes.filter { !$0.isPinned }
            var sections: [NotesListSectionModel] = []
            if !pinned.isEmpty {
                sections.append(NotesListSectionModel(id: "pinned", header: "Pinned", notes: pinned))
            }
            var buckets: [Date: [Notes]] = [:]
            for n in unpinned {
                let targetDate: Date = (sortBy == .creationDate)
                    ? (n.createdDate ?? n.modifiedDate ?? .distantPast)
                    : (n.modifiedDate ?? n.createdDate ?? .distantPast)
                let day = cal.startOfDay(for: targetDate)
                buckets[day, default: []].append(n)
            }
            let ascending = (sortDirection == .ascending)
            let keys = buckets.keys.sorted { ascending ? ($0 < $1) : ($0 > $1) }
            sections.append(contentsOf: keys.map { day in
                NotesListSectionModel(
                    id: "day:\(day.timeIntervalSince1970)",
                    header: Self.noteDaySectionFormatter.string(from: day),
                    notes: buckets[day] ?? []
                )
            })
            return sections
        }
        return [NotesListSectionModel(id: "all", header: nil, notes: notes)]
    }

    private func firstTagToken(from raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let first = raw.split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let t = first, !t.isEmpty else { return nil }
        return t
    }

    @ViewBuilder
    private func noteListRow(_ note: Notes) -> some View {
        NoteRowView(
            note: note,
            tagColorByLowercasedName: tagColorByLowercasedName,
            showCreatedDate: rowDisplaySettings.showCreated,
            showModifiedDate: rowDisplaySettings.showModified,
            showPreview: rowDisplaySettings.showPreview,
            showTagsRow: rowDisplaySettings.showTags,
            showFolderBadge: !showingDeletedNotes,
            onFilterByTag: showingDeletedNotes ? nil : { tagName in
                withAnimation(.easeInOut(duration: 0.2)) {
                    selectedTagFilter = tagName
                }
            }
        ) {
            if !showingDeletedNotes { selectedNote = note }
        }
        .listRowInsets(EdgeInsets(
            top: 6,
            leading: DesignSystem.Spacing.lg,
            bottom: 6,
            trailing: DesignSystem.Spacing.lg
        ))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if showingDeletedNotes {
                Button {
                    restoreNote(note)
                } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                }
                .tint(.green)

                Button(role: .destructive) {
                    noteToPermanentlyDelete = note
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            } else {
                Button(role: .destructive) {
                    softDelete(note)
                } label: {
                    Label("Delete", systemImage: "trash")
                }

                Button {
                    togglePin(note)
                } label: {
                    Label(note.isPinned ? "Unpin" : "Pin",
                          systemImage: note.isPinned ? "pin.slash" : "pin")
                }
                .tint(.blue)

                Button {
                    noteToMove = note
                } label: {
                    Label("Move", systemImage: "folder")
                }
                .tint(.orange)
            }
        }
        .contextMenu {
            if showingDeletedNotes {
                Button {
                    restoreNote(note)
                } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                }
                Button {
                    noteForDetails = note
                    showingNoteDetails = true
                } label: {
                    Label("Dates", systemImage: "calendar")
                }
                Button(role: .destructive) {
                    noteToPermanentlyDelete = note
                } label: {
                    Label("Delete Permanently", systemImage: "trash")
                }
            } else {
                Button {
                    selectedNote = note
                } label: {
                    Label("Open", systemImage: "doc.text")
                }
                Button {
                    noteToMove = note
                } label: {
                    Label("Move to Folder", systemImage: "folder")
                }
                Button {
                    togglePin(note)
                } label: {
                    Label(note.isPinned ? "Unpin" : "Pin", systemImage: note.isPinned ? "pin.slash" : "pin")
                }
                Button {
                    noteForDetails = note
                    showingNoteDetails = true
                } label: {
                    Label("Dates", systemImage: "calendar")
                }
                Button(role: .destructive) {
                    softDelete(note)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }
}

// MARK: - Notes filter pill (minimalist)
private struct NotesFilterPill: View {
    let title: String
    let icon: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(DesignSystem.Typography.headline)
            }
            .foregroundColor(isOn ? DesignSystem.Colors.textInverse : DesignSystem.Colors.textSecondary)
            .padding(.horizontal, DesignSystem.Spacing.lg)
            .padding(.vertical, 10)
            .background(isOn ? DesignSystem.Colors.accent : DesignSystem.Colors.surface)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(DesignSystem.Colors.border, lineWidth: isOn ? 0 : 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

// MARK: - Note list preview text
extension Notes {
    func rowPreviewLineText() -> String {
        let trimmed = (preview ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let raw = content ?? ""
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        return String(MarkdownSerialization.searchablePlainText(from: raw).prefix(160))
    }
}

// MARK: - Tag chip quick actions (from note list / row)
private struct NoteTagChipActionToken: Identifiable {
    var id: String { name.lowercased() }
    let name: String
}

private struct NoteTagChipActionsSheet: View {
    let token: NoteTagChipActionToken
    var onFilterByTag: ((String) -> Void)? = nil
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss

    @FetchRequest private var matches: FetchedResults<FSTag>
    @State private var tagToEdit: FSTag?
    @State private var showingEditTag = false
    @State private var tagForColorPick: FSTag?
    @State private var showingDeleteConfirm = false
    @State private var errorMessage = ""
    @State private var showingError = false

    private let palette: [String] = ["#007AFF", "#FF3B30", "#34C759", "#FF9500", "#5856D6", "#FF2D55", "#5AC8FA", "#AF52DE"]

    init(token: NoteTagChipActionToken, onFilterByTag: ((String) -> Void)? = nil) {
        self.token = token
        self.onFilterByTag = onFilterByTag
        let trimmed = token.name.trimmingCharacters(in: .whitespacesAndNewlines)
        _matches = FetchRequest(
            sortDescriptors: [NSSortDescriptor(keyPath: \FSTag.name, ascending: true)],
            predicate: NSPredicate(format: "name ==[cd] %@", trimmed)
        )
    }

    private var resolvedTag: FSTag? {
        matches.first
    }

    var body: some View {
        NavigationStack {
            List {
                if let onFilterByTag {
                    Section {
                        Button {
                            onFilterByTag(token.name)
                            dismiss()
                        } label: {
                            Label("Filter notes by “\(token.name)”", systemImage: "line.3.horizontal.decrease.circle")
                        }
                    }
                }

                Section {
                    Button("Edit tag") {
                        if let t = resolvedTag, !t.isSystem {
                            tagToEdit = t
                            showingEditTag = true
                        } else if resolvedTag?.isSystem == true {
                            errorMessage = "System tags can’t be edited here."
                            showingError = true
                        } else {
                            errorMessage = "No saved tag named “\(token.name)”. Create it in Tags first."
                            showingError = true
                        }
                    }

                    Button("Switch color") {
                        if let t = resolvedTag, !t.isSystem {
                            tagForColorPick = t
                        } else if resolvedTag?.isSystem == true {
                            errorMessage = "System tag colors can’t be changed."
                            showingError = true
                        } else {
                            errorMessage = "No saved tag named “\(token.name)”. Create it in Tags first."
                            showingError = true
                        }
                    }

                    Button("Delete tag", role: .destructive) {
                        if resolvedTag != nil {
                            showingDeleteConfirm = true
                        } else {
                            errorMessage = "No saved tag named “\(token.name)”."
                            showingError = true
                        }
                    }
                } footer: {
                    Text("Applies to the tag “\(token.name)” across your library.")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                }
            }
            .navigationTitle(token.name)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .inkSlateSheet(isPresented: $showingEditTag) {
                if let t = tagToEdit {
                    EditTagView(tag: t)
                }
            }
            .inkSlateSheet(isPresented: Binding(
                get: { tagForColorPick != nil },
                set: { if !$0 { tagForColorPick = nil } }
            )) {
                if let t = tagForColorPick {
                    TagColorPickSheet(tag: t, colors: palette)
                }
            }
            .alert("Delete tag?", isPresented: $showingDeleteConfirm) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) {
                    if let t = resolvedTag, deleteTag(t) {
                        dismiss()
                    }
                }
            } message: {
                Text("This removes the tag from all notes and deletes the tag definition.")
            }
            .alert("Error", isPresented: $showingError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage)
            }
        }
    }

    @discardableResult
    private func deleteTag(_ tag: FSTag) -> Bool {
        let tagName = (tag.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var modifiedNotes: [Notes] = []
        if !tagName.isEmpty {
            let request = NSFetchRequest<Notes>(entityName: "Notes")
            request.predicate = NSPredicate(format: "tags != nil AND tags CONTAINS[cd] %@", tagName)
            request.fetchBatchSize = 50
            if let notes = try? viewContext.fetch(request) {
                for note in notes {
                    var parts = (note.tags ?? "")
                        .components(separatedBy: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    let before = parts.count
                    parts.removeAll { $0.caseInsensitiveCompare(tagName) == .orderedSame }
                    if parts.count != before {
                        note.tags = parts.isEmpty ? nil : parts.joined(separator: ",")
                        note.modifiedDate = Date()
                        modifiedNotes.append(note)
                    }
                }
            }
        }
        viewContext.delete(tag)
        if viewContext.inkSlateSave(module: "Notes") {
            return true
        } else {
            viewContext.refresh(tag, mergeChanges: false)
            for note in modifiedNotes {
                viewContext.refresh(note, mergeChanges: false)
            }
            errorMessage = "Failed to delete tag."
            showingError = true
            return false
        }
    }
}

private struct TagColorPickSheet: View {
    @ObservedObject var tag: FSTag
    let colors: [String]
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss
    @State private var selectedHex: String = ""
    @State private var showingError = false
    @State private var errorMessage = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: DesignSystem.Spacing.lg) {
                    ForEach(colors, id: \.self) { hex in
                        Button {
                            selectedHex = hex
                            let previousColor = tag.color
                            tag.color = hex
                            tag.modifiedDate = Date()
                            if viewContext.inkSlateSave(module: "Notes") {
                                dismiss()
                            } else {
                                tag.color = previousColor
                                viewContext.refresh(tag, mergeChanges: false)
                                errorMessage = "Failed to save tag color."
                                showingError = true
                            }
                        } label: {
                            Circle()
                                .fill(Color(hex: hex) ?? DesignSystem.Colors.accent)
                                .frame(width: 44, height: 44)
                                .overlay(
                                    Circle()
                                        .stroke(
                                            (selectedHex == hex || (selectedHex.isEmpty && (tag.color ?? "") == hex))
                                                ? DesignSystem.Colors.textPrimary
                                                : Color.clear,
                                            lineWidth: 3
                                        )
                                )
                                .scaleEffect((selectedHex == hex || (selectedHex.isEmpty && (tag.color ?? "") == hex)) ? 1.08 : 1.0)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(DesignSystem.Spacing.lg)
            }
            .background(DesignSystem.Colors.background.ignoresSafeArea())
            .navigationTitle("Tag color")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                selectedHex = (tag.color ?? "#007AFF").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .alert("Error", isPresented: $showingError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage)
            }
        }
    }
}

// MARK: - Note Row View
struct NoteRowView: View {
    @ObservedObject var note: Notes
    let tagColorByLowercasedName: [String: String]
    var showCreatedDate: Bool = true
    var showModifiedDate: Bool = true
    var showPreview: Bool = true
    var showTagsRow: Bool = true
    var showFolderBadge: Bool = true
    var onFilterByTag: ((String) -> Void)? = nil
    let onTap: () -> Void

    @State private var tagChipActionToken: NoteTagChipActionToken?

    @ViewBuilder
    private var previewSnippet: some View {
        // Reserve a fixed two lines so every card has the same height.
        Text(note.rowPreviewLineText())
            .font(DesignSystem.Typography.body)
            .foregroundColor(DesignSystem.Colors.textSecondary)
            .lineLimit(2, reservesSpace: true)
            .multilineTextAlignment(.leading)
            .lineSpacing(2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: DesignSystem.Spacing.sm) {
                Text((note.title?.isEmpty ?? true) ? "Untitled" : (note.title ?? "Untitled"))
                    .font(DesignSystem.Typography.title3)
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .lineLimit(1)
                    .multilineTextAlignment(.leading)

                Spacer(minLength: 8)

                if note.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(DesignSystem.Colors.accent)
                }
            }

            if showPreview {
                previewSnippet
            }

            HStack(alignment: .center, spacing: DesignSystem.Spacing.md) {
                if showModifiedDate {
                    Text((note.modifiedDate ?? note.createdDate ?? Date()).formatted(.dateTime.month(.abbreviated).day().year(.defaultDigits)))
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                }
                if showCreatedDate {
                    let createdStr = (note.createdDate ?? Date()).formatted(.dateTime.month(.abbreviated).day().year(.defaultDigits))
                    Text(showModifiedDate ? "Created \(createdStr)" : createdStr)
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                        .lineLimit(1)
                }
                if showFolderBadge, let project = note.project, let name = project.name, !name.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 10, weight: .medium))
                        Text(name)
                            .font(DesignSystem.Typography.caption)
                            .lineLimit(1)
                    }
                    .foregroundColor(DesignSystem.Colors.textTertiary)
                }
                Spacer(minLength: 0)
                if showTagsRow, !(note.tags?.isEmpty ?? true) {
                    let tokens = tagTokens(from: note.tags)
                    HStack(spacing: 6) {
                        ForEach(Array(tokens.prefix(3).enumerated()), id: \.offset) { _, trimmed in
                            let colorHex = tagColorByLowercasedName[trimmed.lowercased()] ?? "#007AFF"
                            Button {
                                tagChipActionToken = NoteTagChipActionToken(name: trimmed)
                            } label: {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(Color(hex: colorHex) ?? DesignSystem.Colors.accent)
                                        .frame(width: 8, height: 8)
                                    Text(trimmed)
                                        .font(DesignSystem.Typography.caption)
                                        .foregroundColor(DesignSystem.Colors.textSecondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(DesignSystem.Colors.backgroundTertiary)
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        if tokens.count > 3 {
                            Text("+\(tokens.count - 3)")
                                .font(DesignSystem.Typography.caption)
                                .foregroundColor(DesignSystem.Colors.textTertiary)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .padding(.vertical, DesignSystem.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignSystem.Colors.surface)
        .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                .stroke(DesignSystem.Colors.border, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .inkSlateSheet(item: $tagChipActionToken) { token in
            NoteTagChipActionsSheet(token: token, onFilterByTag: onFilterByTag)
        }
    }

    private func tagTokens(from raw: String?) -> [String] {
        (raw ?? "")
            .components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

// MARK: - Search Bar
struct SearchBar: View {
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding? = nil

    var body: some View {
        HStack(spacing: DesignSystem.Spacing.md) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(DesignSystem.Colors.textTertiary)
            searchTextField
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .padding(.vertical, 12)
        .background(DesignSystem.Colors.surface)
        .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl, style: .continuous)
                .stroke(DesignSystem.Colors.border, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var searchTextField: some View {
        if let isFocused {
            TextField("Search notes…", text: $text)
                .textFieldStyle(.plain)
                .font(DesignSystem.Typography.body)
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .focused(isFocused)
        } else {
            TextField("Search notes…", text: $text)
                .textFieldStyle(.plain)
                .font(DesignSystem.Typography.body)
                .foregroundColor(DesignSystem.Colors.textPrimary)
        }
    }
}

// MARK: - Note Editor View

private struct NoteEditorFormattingBar: View {
    @ObservedObject var coordinatorRef: MarkdownEditorCoordinatingRef

    var body: some View {
        MarkdownToolbarView(coordinator: coordinatorRef.value)
            .padding(.vertical, DesignSystem.Spacing.sm)
            .background(DesignSystem.Colors.surface)
            .overlay(
                Rectangle()
                    .frame(height: 1)
                    .foregroundColor(DesignSystem.Colors.border),
                alignment: .bottom
            )
    }
}

private extension View {
    @ViewBuilder
    func noteEditorToolbarVisible() -> some View {
        #if os(macOS)
        self.toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        #else
        self.toolbarBackgroundVisibility(.visible, for: .navigationBar)
        #endif
    }
}

struct TextEditorView: View {
    private static var recentConflictSignatures: [String: Date] = [:]

    @ObservedObject var note: Notes
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let tagColorByLowercasedName: [String: String]

    @State private var showingMarkdownPreview = false
    @State private var showingTagEditor = false
    @State private var showingExportOptions = false

    @State private var showingError = false
    @State private var errorMessage = ""

    @State private var hasUnsavedChanges = false
    @State private var photoDeletionsSafeToCommit = false
    @State private var autoSaveTimer: Timer?
    @State private var isSaving = false
    
    @State private var selectedRange = NSRange(location: 0, length: 0)
    @StateObject private var coordinatorRef = MarkdownEditorCoordinatingRef()
    @State private var showingRemoteContentConflict = false
    @State private var pendingRemoteContent: String?
    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                VStack(spacing: 0) {
                    NoteEditorFormattingBar(coordinatorRef: coordinatorRef)
                    titleSection
                    NoteAttachmentsSection(note: note)
                    contentSection
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .task(id: note.objectID) {
                let names = NotePhotoRefCollector.recordNamesForPrefetch(
                    imageUrlsJSON: note.imageUrls,
                    content: note.content
                )
                await NotePhotoSync.flushPendingUploads()
                await NotePhotoCloudHydrator.prefetchToCaches(recordNames: names)
            }
            .navigationTitle((note.title?.isEmpty ?? true) ? "Note" : (note.title ?? "Note"))
            .inlineNavigationTitle()
            .toolbarBackgroundForNavigationBar(DesignSystem.Colors.background)
            .noteEditorToolbarVisible()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { saveAndDismiss() }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                }
                ToolbarItem(placement: .primaryAction) {
                    if isSaving {
                        ProgressView()
                            .scaleEffect(0.85)
                            .tint(DesignSystem.Colors.accent)
                    } else if hasUnsavedChanges {
                        Text("Unsaved")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.warning)
                    }
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        togglePin()
                    } label: {
                        Image(systemName: note.isPinned ? "pin.fill" : "pin")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundColor(note.isPinned ? DesignSystem.Colors.accent : DesignSystem.Colors.textTertiary)
                    }
                    .accessibilityLabel(note.isPinned ? "Unpin" : "Pin")

                    Button("Tags") { showingTagEditor = true }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.textPrimary)

                    Button { showingExportOptions = true } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                    }
                    .accessibilityLabel("Share or export")
                }
            }
            .inkSlateSheet(isPresented: $showingTagEditor) {
                NoteTagEditorView(note: note, onSave: { saveNote() })
            }
            .inkSlateSheet(isPresented: $showingExportOptions) { ExportOptionsView(note: note) }
            .fullScreenCoverIfAvailable(isPresented: $showingMarkdownPreview) {
                NotePreviewScreen(note: note, isPresented: $showingMarkdownPreview)
            }
            .alert("This note changed on another device", isPresented: $showingRemoteContentConflict) {
                Button("Keep Mine", role: .destructive) {
                    overwriteRemoteWithLocalEditor()
                    pendingRemoteContent = nil
                }
                Button("Use Cloud Version") {
                    applyCloudVersionFromConflict()
                }
                Button("Save Both") {
                    saveBothFromRemoteConflict()
                }
            } message: {
                Text("A synced update arrived while you were editing. Choose whether to keep your version, load the cloud version, or save both as separate notes.")
            }
            .alert("Error", isPresented: $showingError) { Button("OK") {} } message: { Text(errorMessage) }
            .interactiveDismissDisabled(hasUnsavedChanges)
            .onChange(of: scenePhase) { _, phase in
                if phase == .inactive || phase == .background {
                    flushEditorToNote()
                    if hasUnsavedChanges { saveNote() }
                }
            }
            .onDisappear {
                stopAutoSave()
                flushEditorToNote()
                if hasUnsavedChanges, note.managedObjectContext != nil, !note.isDeleted {
                    saveNote()
                }
                // Purge photos removed from the text only after the final successful save
                // (a save conflict rolls the note back, so its photos must stay).
                if photoDeletionsSafeToCommit, !hasUnsavedChanges {
                    coordinatorRef.value?.commitPendingPhotoDeletions()
                }
            }
        }
    }

    private func reloadEditorFromNoteContent() {
        coordinatorRef.value?.applyExternalSerializedContent(note.content ?? "")
        hasUnsavedChanges = false
    }

    private func applyCloudVersionFromConflict() {
        photoDeletionsSafeToCommit = false
        coordinatorRef.value?.cancelPendingPhotoDeletions()
        if let remote = pendingRemoteContent {
            note.content = remote
            reloadEditorFromNoteContent()
        }
        pendingRemoteContent = nil
        hasUnsavedChanges = false
    }

    private func saveBothFromRemoteConflict() {
        let localSerialized = coordinatorRef.value?.currentSerializedContent() ?? note.content ?? ""
        let localImageUrls = coordinatorRef.value?.currentImageUrlsJSON() ?? note.imageUrls
        let localPlain = MarkdownSerialization.searchablePlainText(from: localSerialized)
        let localPreview = String(localPlain.prefix(100))
        let baseTitle = (note.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? note.title!.trimmingCharacters(in: .whitespacesAndNewlines)
            : "Untitled"
        let copyTitle = baseTitle + " (Local Copy)"
        let capturedTags = note.tags
        let capturedIsPinned = note.isPinned
        let capturedAttachments = note.attachments
        let capturedProjectID = note.project?.objectID

        let bg = PersistenceController.shared.backgroundContext()
        bg.perform {
            let copy = Notes(context: bg)
            copy.id = UUID()
            copy.createdDate = Date()
            copy.modifiedDate = Date()
            if let capturedProjectID,
               let bgProject = try? bg.existingObject(with: capturedProjectID) as? FSProject,
               !bgProject.isDeleted {
                copy.project = bgProject
            }
            copy.title = copyTitle
            copy.content = localSerialized
            copy.preview = localPreview
            copy.tags = capturedTags
            copy.isPinned = capturedIsPinned
            copy.imageUrls = localImageUrls
            copy.attachments = capturedAttachments
            copy.isMarkedDeleted = false
            copy.ensureCloudKitMetadata()

            do {
                try bg.save()
                PersistenceController.shared.pingSyncToPeers()
                DispatchQueue.main.async {
                    applyCloudVersionFromConflict()
                }
            } catch {
                bg.rollback()
                DispatchQueue.main.async {
                    stopAutoSave()
                    errorMessage = "Couldn't save a separate local copy: \(error.localizedDescription)"
                    showingError = true
                }
            }
        }
    }

    private func overwriteRemoteWithLocalEditor() {
        guard let coordinator = coordinatorRef.value,
              let serialized = coordinator.currentSerializedContent() else { return }
        photoDeletionsSafeToCommit = false
        note.content = serialized
        note.imageUrls = coordinator.currentImageUrlsJSON()
            ?? MarkdownSerialization.deserialize(serialized, maxWidth: 400).map { NotePhotoRefCollector.jsonIndex(for: $0.0) }
            ?? nil
        let plain = MarkdownSerialization.searchablePlainText(from: serialized)
        note.preview = String(plain.prefix(100))
        note.modifiedDate = Date()
        hasUnsavedChanges = true
        scheduleAutoSave()
    }

    private var titleSection: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            Text("Title")
                .font(DesignSystem.Typography.caption)
                .foregroundColor(DesignSystem.Colors.textTertiary)
                .textCase(.uppercase)
                .tracking(0.6)
            TextField("Note title", text: Binding(
                get: { note.title ?? "" },
                set: { note.title = $0 }
            ))
                .font(DesignSystem.Typography.title2)
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .textFieldStyle(.plain)
                .onChange(of: note.title) { _, _ in
                    markMetadataChanged()
                }
            
            HStack {
                Text("Folder")
                    .font(DesignSystem.Typography.caption)
                    .foregroundColor(DesignSystem.Colors.textTertiary)
                    .textCase(.uppercase)
                    .tracking(0.6)
                Spacer()
                ProjectPickerView(selectedProject: Binding(
                    get: { note.project },
                    set: { note.project = $0; markMetadataChanged() }
                ))
            }
            
            if !(note.tags?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tagTokens(from: note.tags), id: \.self) { tagName in
                            let colorHex = tagColorByLowercasedName[tagName.lowercased()] ?? "#007AFF"
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color(hex: colorHex) ?? DesignSystem.Colors.accent)
                                    .frame(width: 8, height: 8)
                                Text(tagName)
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(DesignSystem.Colors.backgroundTertiary)
                            .clipShape(Capsule())
                        }
                    }
                }
            }
        }
        .padding(DesignSystem.Spacing.lg)
        .background(DesignSystem.Colors.surface)
        .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                .stroke(DesignSystem.Colors.border, lineWidth: 1)
        )
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .padding(.top, DesignSystem.Spacing.md)
    }
    
    private struct ProjectPickerView: View {
        @Environment(\.managedObjectContext) private var viewContext
        @FetchRequest(
            sortDescriptors: [NSSortDescriptor(keyPath: \FSProject.name, ascending: true)]
        ) private var projects: FetchedResults<FSProject>
        
        @Binding var selectedProject: FSProject?
        
        var body: some View {
            Picker("Folder", selection: $selectedProject) {
                Text("None").tag(FSProject?.none)
                ForEach(projects) { project in
                    Text(project.name ?? "Unnamed Folder").tag(FSProject?.some(project))
                }
            }
            .pickerStyle(.menu)
            .tint(DesignSystem.Colors.accent)
        }
    }
    
    private func tagTokens(from raw: String?) -> [String] {
        (raw ?? "")
            .components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private var contentSection: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            HStack {
                Text("Content")
                    .font(DesignSystem.Typography.caption)
                    .foregroundColor(DesignSystem.Colors.textTertiary)
                    .textCase(.uppercase)
                    .tracking(0.6)
                Spacer()
                Button("Preview") {
                    flushEditorToNote()
                    showingMarkdownPreview = true
                }
                .font(DesignSystem.Typography.button)
                .foregroundColor(DesignSystem.Colors.accent)
            }
            .padding(.horizontal, DesignSystem.Spacing.lg)
            .padding(.top, DesignSystem.Spacing.md)

            MarkdownEditorView(
                text: Binding(
                    get: { note.content ?? "" },
                    set: { note.content = $0 }
                ),
                selectedRange: $selectedRange,
                coordinatorRef: coordinatorRef,
                noteCloudKitID: note.id,
                notePhotosDisabled: false,
                onPhotoIndexChanged: { json in
                    photoDeletionsSafeToCommit = false
                    note.imageUrls = json
                    hasUnsavedChanges = true
                    note.modifiedDate = Date()
                    scheduleAutoSave()
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DesignSystem.Colors.surface)
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                    .stroke(DesignSystem.Colors.border, lineWidth: 1)
            )
            .padding(.horizontal, DesignSystem.Spacing.lg)
            .padding(.bottom, DesignSystem.Spacing.lg)
            .onChange(of: note.content) { _, newValue in
                handleNoteContentChanged(to: newValue ?? "")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func handleNoteContentChanged(to newValue: String) {
        #if os(iOS)
        if let tv = (coordinatorRef.value as? MarkdownEditor.Coordinator)?.textView,
           NotePhotoCloudHydrator.isHydrating(tv) { return }
        #elseif os(macOS)
        if let tv = (coordinatorRef.value as? MarkdownEditorMac.Coordinator)?.textView,
           NotePhotoCloudHydrator.isHydrating(tv) { return }
        #endif
        if let coordinator = coordinatorRef.value, coordinator.lastPublishedSerialized == newValue {
            if coordinator.consumePendingUserEdit() {
                markAsChanged(fromAlreadySerializedContent: newValue)
            }
            return
        }
        if let coordinator = coordinatorRef.value, let local = coordinator.currentSerializedContent(), newValue != local {
            // Real remote sync while the user has local edits -> ask. Otherwise just load it.
            // (Photo hydrate must never write note.content; if it did, this used to false-alarm.)
            if hasUnsavedChanges || coordinator.consumePendingUserEdit() {
                pendingRemoteContent = newValue
                showingRemoteContentConflict = true
                return
            }
            coordinator.applyExternalSerializedContent(newValue)
            return
        }
        markAsChanged(fromAlreadySerializedContent: newValue)
    }

    /// Lightweight dirty marker for title / folder edits — avoids synchronous NSKeyedArchiver serialization on every keystroke.
    private func markMetadataChanged() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [self] in
                self.markMetadataChanged()
            }
            return
        }
        photoDeletionsSafeToCommit = false
        hasUnsavedChanges = true
        note.modifiedDate = Date()
        scheduleAutoSave()
    }

    private func markAsChanged(fromAlreadySerializedContent serialized: String? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [self] in
                self.markAsChanged(fromAlreadySerializedContent: serialized)
            }
            return
        }

        photoDeletionsSafeToCommit = false
        hasUnsavedChanges = true
        note.modifiedDate = Date()

        let effectiveContent = serialized ?? note.content
        if let content = effectiveContent {
            let plain = MarkdownSerialization.searchablePlainText(from: content)
            note.preview = String(plain.prefix(100))
        }

        scheduleAutoSave()
    }

    private func togglePin() {
        mediumHaptic()
        note.isPinned.toggle()
        saveNote()
    }

    private func startAutoSave() {
    }

    private func stopAutoSave() {
        autoSaveTimer?.invalidate()
        autoSaveTimer = nil
    }

    private func scheduleAutoSave() {
        autoSaveTimer?.invalidate()
        // ~1.5s debounce after typing stops.
        let timer = Timer(timeInterval: 1.5, repeats: false) { _ in
            if hasUnsavedChanges { saveNote() }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoSaveTimer = timer
    }

    /// Pushes the latest editor content into the note right before saving, previewing, or backgrounding.
    private func flushEditorToNote() {
        coordinatorRef.value?.flushPendingEditsToParent()
        if let coordinator = coordinatorRef.value, coordinator.consumePendingUserEdit() {
            if let serialized = coordinator.currentSerializedContent() {
                note.content = serialized
                note.imageUrls = coordinator.currentImageUrlsJSON()
                let plain = MarkdownSerialization.searchablePlainText(from: serialized)
                note.preview = String(plain.prefix(100))
            }
            photoDeletionsSafeToCommit = false
            hasUnsavedChanges = true
            note.modifiedDate = Date()
        }
    }

    private func saveNote() {
        guard !isSaving else { return }
        guard note.managedObjectContext != nil, !note.isDeleted else { return }
        flushEditorToNote()
        isSaving = true
        note.modifiedDate = Date()

        let capturedTitle = note.title
        let capturedContent = note.content
        let capturedPreview = note.preview
        let capturedProjectID = note.project?.objectID
        let capturedTags = note.tags
        let capturedIsPinned = note.isPinned
        let capturedImageUrls = note.imageUrls
        let capturedAttachments = note.attachments

        defer { isSaving = false }

        do {
            try viewContext.save()
            PersistenceController.shared.pingSyncToPeers()
            hasUnsavedChanges = false
            // Photo purges are deferred until the editor closes so undo can still bring a photo back.
            photoDeletionsSafeToCommit = true
        } catch let error as NSError {
            stopAutoSave()
            photoDeletionsSafeToCommit = false
            if error.domain == NSCocoaErrorDomain {
                if error.code == 133020 || error.userInfo[NSPersistentStoreSaveConflictsErrorKey] != nil {
                    // Throttle conflict-copy creation when auto-save races CloudKit.
                    let signature = [
                        note.objectID.uriRepresentation().absoluteString,
                        capturedTitle ?? "",
                        capturedContent ?? ""
                    ].joined(separator: "|")
                    let now = Date()
                    TextEditorView.recentConflictSignatures = TextEditorView.recentConflictSignatures
                        .filter { now.timeIntervalSince($0.value) < 120 }
                    if let last = TextEditorView.recentConflictSignatures[signature], now.timeIntervalSince(last) < 60 {
                        // Refresh ONLY this note — never roll back unrelated changes in viewContext.
                        viewContext.refresh(note, mergeChanges: false)
                        coordinatorRef.value?.cancelPendingPhotoDeletions()
                        reloadEditorFromNoteContent()
                        hasUnsavedChanges = false
                        errorMessage = "Sync conflict detected while saving. The latest synced version was loaded to prevent duplicate conflict copies."
                        showingError = true
                        return
                    }
                    TextEditorView.recentConflictSignatures[signature] = now

                    // Refresh ONLY the conflicting note on viewContext, then persist the conflict copy
                    // on an isolated background context (never wiping unrelated dirty state with rollback()).
                    viewContext.refresh(note, mergeChanges: false)
                    coordinatorRef.value?.cancelPendingPhotoDeletions()
                    reloadEditorFromNoteContent()
                    hasUnsavedChanges = false

                    let copyTitle = ((capturedTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                        ? capturedTitle!.trimmingCharacters(in: .whitespacesAndNewlines)
                        : "Untitled") + " (Conflict Copy)"

                    let bg = PersistenceController.shared.backgroundContext()
                    bg.perform {
                        let conflictCopy = Notes(context: bg)
                        conflictCopy.id = UUID()
                        conflictCopy.createdDate = Date()
                        conflictCopy.modifiedDate = Date()
                        if let capturedProjectID,
                           let bgProject = try? bg.existingObject(with: capturedProjectID) as? FSProject,
                           !bgProject.isDeleted {
                            conflictCopy.project = bgProject
                        }
                        conflictCopy.title = copyTitle
                        conflictCopy.content = capturedContent
                        conflictCopy.preview = capturedPreview
                        conflictCopy.tags = capturedTags
                        conflictCopy.isPinned = capturedIsPinned
                        conflictCopy.imageUrls = capturedImageUrls
                        conflictCopy.attachments = capturedAttachments
                        conflictCopy.isMarkedDeleted = false
                        conflictCopy.ensureCloudKitMetadata()

                        do {
                            try bg.save()
                            PersistenceController.shared.pingSyncToPeers()
                            DispatchQueue.main.async {
                                errorMessage = "Sync conflict detected. Your changes were saved as a separate note: \"\(copyTitle)\"."
                                showingError = true
                                if !PersistenceController.shared.syncStatus.isAvailable {
                                    ErrorHandlingService.shared.reportSyncWarning(
                                        "This note was saved as a conflict copy, but iCloud isn't available — open Settings → iCloud Sync."
                                    )
                                }
                            }
                        } catch {
                            bg.rollback()
                            DispatchQueue.main.async {
                                errorMessage = "Sync conflict detected, but saving a conflict copy failed: \(error.localizedDescription)"
                                showingError = true
                                ErrorHandlingService.shared.reportSaveFailure(error, module: "Notes", retry: { [self] in saveNote() })
                            }
                        }
                    }
                } else if error.code >= 1610 && error.code <= 1620 {
                    errorMessage = "Invalid data: \(error.localizedDescription)"
                    showingError = true
                    ErrorHandlingService.shared.reportSaveFailure(error, module: "Notes")
                } else {
                    errorMessage = "Save failed: \(error.localizedDescription)"
                    showingError = true
                    ErrorHandlingService.shared.reportSaveFailure(error, module: "Notes", retry: { [self] in saveNote() })
                }
            } else {
                errorMessage = "Failed to save: \(error.localizedDescription)"
                showingError = true
                ErrorHandlingService.shared.reportSaveFailure(error, module: "Notes", retry: { [self] in saveNote() })
            }
        }
    }

    private func saveAndDismiss() {
        flushEditorToNote()
        if hasUnsavedChanges {
            saveNote()
            if showingError { return }
        }
        dismiss()
    }
}

private struct NoteAttachmentEntry: Identifiable {
    let id: String
    let recordName: String?
    let relativePath: String?
    let filename: String
    let kind: String
    let uploadError: String?
}

/// Lists a note's share-import attachments (both synced CloudKit records and local pending App Group copies)
/// and opens or downloads them on demand.
private struct NoteAttachmentsSection: View {
    @ObservedObject var note: Notes
    @State private var downloadingIDs: Set<String> = []
    @State private var shareItems: [Any] = []
    @State private var showingShareSheet = false
    @State private var errorMessage: String?
    @State private var showingError = false

    private var entries: [NoteAttachmentEntry] {
        Self.parse(note.attachments)
    }

    var body: some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                Text("Attachments")
                    .font(DesignSystem.Typography.caption)
                    .foregroundColor(DesignSystem.Colors.textTertiary)
                    .textCase(.uppercase)
                    .tracking(0.6)
                ForEach(entries) { entry in
                    Button {
                        open(entry)
                    } label: {
                        HStack(spacing: DesignSystem.Spacing.sm) {
                            Image(systemName: entry.kind == "image" ? "photo" : "doc")
                                .foregroundColor(DesignSystem.Colors.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.filename)
                                    .font(DesignSystem.Typography.body)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                                    .lineLimit(1)
                                if entry.recordName == nil {
                                    Text(entry.uploadError == "tooLarge" ? "Stored locally (>20 MB)" : "Waiting to upload")
                                        .font(DesignSystem.Typography.caption)
                                        .foregroundColor(DesignSystem.Colors.textTertiary)
                                }
                            }
                            Spacer()
                            if downloadingIDs.contains(entry.id) {
                                ProgressView().scaleEffect(0.8)
                            } else if entry.recordName == nil {
                                Image(systemName: entry.uploadError == "tooLarge" ? "externaldrive" : "icloud.and.arrow.up")
                                    .foregroundColor(DesignSystem.Colors.textTertiary)
                            } else {
                                Image(systemName: "arrow.down.circle")
                                    .foregroundColor(DesignSystem.Colors.textTertiary)
                            }
                        }
                        .contentShape(Rectangle())
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, DesignSystem.Spacing.lg)
            .padding(.top, DesignSystem.Spacing.sm)
            .sheet(isPresented: $showingShareSheet) {
                PlatformShareSheet(items: shareItems)
            }
            .alert("Attachment", isPresented: $showingError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "Couldn't open this attachment.")
            }
        }
    }

    private func localPendingURL(for relativePath: String) -> URL? {
        guard let groupURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: SharedImportManager.appGroupID
        ) else {
            return nil
        }
        let shareDir = groupURL
            .appendingPathComponent("share-import-attachments", isDirectory: true)
            .standardizedFileURL
        let allowedPrefix = shareDir.path.hasSuffix("/") ? shareDir.path : shareDir.path + "/"
        let candidate = groupURL.appendingPathComponent(relativePath, isDirectory: false).standardizedFileURL
        guard candidate.path.hasPrefix(allowedPrefix),
              FileManager.default.fileExists(atPath: candidate.path) else {
            return nil
        }
        return candidate
    }

    private func open(_ entry: NoteAttachmentEntry) {
        if let relativePath = entry.relativePath,
           let localURL = localPendingURL(for: relativePath) {
            shareItems = [localURL]
            showingShareSheet = true
            return
        }

        guard let recordName = entry.recordName, !recordName.isEmpty else {
            errorMessage = "This attachment isn't available on this device yet."
            showingError = true
            return
        }

        let cached = CloudKitAssetService.cachedNoteAttachmentURL(recordName: recordName, filename: entry.filename)
        if FileManager.default.fileExists(atPath: cached.path) {
            shareItems = [cached]
            showingShareSheet = true
            return
        }
        guard !downloadingIDs.contains(entry.id) else { return }
        downloadingIDs.insert(entry.id)
        Task {
            do {
                let url = try await CloudKitAssetService.shared.downloadNoteAttachment(recordName: recordName)
                await MainActor.run {
                    downloadingIDs.remove(entry.id)
                    if let url {
                        shareItems = [url]
                        showingShareSheet = true
                    } else {
                        errorMessage = "This attachment couldn't be found in iCloud."
                        showingError = true
                    }
                }
            } catch {
                await MainActor.run {
                    downloadingIDs.remove(entry.id)
                    errorMessage = "Couldn't download attachment: \(error.localizedDescription)"
                    showingError = true
                }
            }
        }
    }

    static func parse(_ json: String?) -> [NoteAttachmentEntry] {
        guard let json, let data = json.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else {
            return []
        }
        var seen = Set<String>()
        var result: [NoteAttachmentEntry] = []
        for dict in arr {
            let recordName = dict["recordName"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let relativePath = dict["relativePath"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let validRecord = (recordName?.isEmpty == false) ? recordName : nil
            let validRel = (relativePath?.isEmpty == false) ? relativePath : nil
            guard validRecord != nil || validRel != nil else { continue }
            let entryID = validRecord ?? dict["attachmentID"] ?? validRel ?? UUID().uuidString
            guard seen.insert(entryID).inserted else { continue }
            result.append(NoteAttachmentEntry(
                id: entryID,
                recordName: validRecord,
                relativePath: validRel,
                filename: dict["filename"] ?? "Attachment",
                kind: dict["kind"] ?? "file",
                uploadError: dict["uploadError"]
            ))
        }
        return result
    }
}

struct NotePreviewScreen: View {
    @ObservedObject var note: Notes
    @Binding var isPresented: Bool
    
    private var displayContent: String {
        note.content ?? ""
    }
    
    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                MarkdownPreviewContainer(content: displayContent)
            }
            .navigationTitle((note.title?.isEmpty ?? true) ? "Preview" : (note.title ?? "Preview"))
            .inlineNavigationTitle()
            .toolbarBackgroundForNavigationBar(DesignSystem.Colors.background)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { isPresented = false }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                }
            }
        }
    }
}

private struct MarkdownPreviewContainer: View {
    let content: String

    var body: some View {
        GeometryReader { geo in
            let horizontalPad = DesignSystem.Spacing.xxl * 2
            let column = max(80, geo.size.width - horizontalPad)
            ScrollView {
                MarkdownPreviewView(content: content, preferredColumnWidth: column)
                    .frame(width: column, alignment: .leading)
                    .padding(.vertical, DesignSystem.Spacing.xxl)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, DesignSystem.Spacing.xxl)
        }
        .background(DesignSystem.Colors.background)
    }
}

// MARK: - New Note View
struct NewNoteView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss
    
    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \FSProject.name, ascending: true)]
    ) private var projects: FetchedResults<FSProject>
    
    let selectedProject: FSProject?

    @State private var title: String = ""
    @State private var content: String = ""
    @State private var draftNoteCloudID = UUID()
    @State private var didSaveDraft = false
    @State private var didInitializeProject = false
    @State private var hasEditorContent = false
    @State private var project: FSProject?
    @State private var showingError = false
    @State private var errorMessage = ""
    @State private var isSaving = false
    @StateObject private var coordinatorRef = MarkdownEditorCoordinatingRef()
    @State private var selectedRange: NSRange = NSRange(location: 0, length: 0)

    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                VStack(spacing: 0) {
                    NoteEditorFormattingBar(coordinatorRef: coordinatorRef)
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                        Text("Title")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textTertiary)
                            .textCase(.uppercase)
                            .tracking(0.6)
                        TextField("Note title", text: $title)
                            .font(DesignSystem.Typography.title2)
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                            .textFieldStyle(.plain)
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .background(DesignSystem.Colors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                            .stroke(DesignSystem.Colors.border, lineWidth: 1)
                    )
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                    .padding(.top, DesignSystem.Spacing.md)
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                        Text("Folder")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textTertiary)
                            .textCase(.uppercase)
                            .tracking(0.6)
                        Picker("Folder", selection: $project) {
                            Text("None").tag(FSProject?.none)
                            ForEach(projects) { proj in
                                Text(proj.name ?? "Unnamed Folder").tag(FSProject?.some(proj))
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(DesignSystem.Colors.accent)
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .background(DesignSystem.Colors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                            .stroke(DesignSystem.Colors.border, lineWidth: 1)
                    )
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                    .padding(.top, DesignSystem.Spacing.md)
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                        Text("Content")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textTertiary)
                            .textCase(.uppercase)
                            .tracking(0.6)
                            .padding(.horizontal, DesignSystem.Spacing.lg)
                            .padding(.top, DesignSystem.Spacing.md)
                        MarkdownEditorView(text: $content, selectedRange: $selectedRange, coordinatorRef: coordinatorRef, autoFocusOnAppear: true, noteCloudKitID: draftNoteCloudID, notePhotosDisabled: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(DesignSystem.Colors.surface)
                            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                                    .stroke(DesignSystem.Colors.border, lineWidth: 1)
                            )
                            .padding(.horizontal, DesignSystem.Spacing.lg)
                            .padding(.bottom, DesignSystem.Spacing.lg)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .navigationTitle("New note")
            .inlineNavigationTitle()
            .toolbarBackgroundForNavigationBar(DesignSystem.Colors.background)
            .noteEditorToolbarVisible()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        discardDraftPhotos()
                        dismiss()
                    }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveNote() }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.accent)
                        .disabled(isSaving || (title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasEditorContent))
                }
            }
            .alert("Error", isPresented: $showingError) { Button("OK") {} } message: { Text(errorMessage) }
            .onAppear {
                if !didInitializeProject {
                    project = selectedProject
                    didInitializeProject = true
                }
            }
            .onChange(of: selectedRange) { _, _ in
                hasEditorContent = !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (coordinatorRef.value?.hasNonEmptyContent == true)
            }
            .onChange(of: content) { _, newValue in
                hasEditorContent = !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (coordinatorRef.value?.hasNonEmptyContent == true)
            }
            // A swipe-down skipped Cancel, so the draft's already-uploaded photos were orphaned (and the
            // typed text silently lost). Once there is anything to lose, Save or Cancel must be chosen.
            .interactiveDismissDisabled(!didSaveDraft && (!title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasEditorContent))
        }
    }

    /// Cancelling a draft must not leave its uploaded photos behind (CloudKit + on-device copies).
    private func discardDraftPhotos() {
        guard !didSaveDraft else { return }
        let names = coordinatorRef.value?.allTrackedPhotoRecordNames() ?? []
        guard !names.isEmpty else { return }
        NotePhotoCloudHydrator.discardLocalCopies(recordNames: Array(names))
        PersistenceController.shared.cleanUpCloudAssets(forNoteIDs: [draftNoteCloudID])
    }

    private func saveNote() {
        guard !isSaving else { return }
        coordinatorRef.value?.flushPendingEditsToParent()
        var finalContent = content
        if let coordinator = coordinatorRef.value, let serialized = coordinator.currentSerializedContent() {
            finalContent = serialized
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let plainContent = MarkdownSerialization.searchablePlainText(from: finalContent).trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPhotos = !(coordinatorRef.value?.allTrackedPhotoRecordNames().isEmpty ?? true)
        guard !trimmedTitle.isEmpty || !plainContent.isEmpty || hasPhotos else {
            errorMessage = "Please enter a title or some content before saving."
            showingError = true
            return
        }

        isSaving = true

        let newNote = Notes(context: viewContext)
        newNote.id = draftNoteCloudID
        newNote.title = trimmedTitle.isEmpty ? "Untitled" : trimmedTitle
        newNote.content = finalContent
        if let coordinator = coordinatorRef.value {
            newNote.imageUrls = coordinator.currentImageUrlsJSON()
        } else if let (attr, _) = MarkdownSerialization.deserialize(finalContent, maxWidth: 400) {
            newNote.imageUrls = NotePhotoRefCollector.jsonIndex(for: attr)
        } else {
            newNote.imageUrls = nil
        }

        newNote.isMarkedDeleted = false
        newNote.createdDate = Date()
        newNote.modifiedDate = Date()
        newNote.project = project

        newNote.preview = String(plainContent.prefix(100))

        if viewContext.inkSlateSave(module: "Notes") {
            didSaveDraft = true
            coordinatorRef.value?.commitPendingPhotoDeletions()
            dismiss()
        } else {
            viewContext.delete(newNote)
            errorMessage = "Failed to save note."
            showingError = true
            isSaving = false
        }
    }
}

// MARK: - New Folder View
struct NewProjectView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var isDefault: Bool = false
    @State private var showingError = false
    @State private var errorMessage = ""
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                Form {
                    Section {
                        TextField("Folder name", text: $name)
                            #if os(iOS)
                            .textInputAutocapitalization(.words)
                            #endif
                    } header: {
                        Text("Folder Details")
                    }

                    Section {
                        Toggle("Set as default folder", isOn: $isDefault)
                    } footer: {
                        Text("Default folder will be selected automatically when viewing notes.")
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("New folder")
            .inlineNavigationTitle()
            .toolbarBackgroundForNavigationBar(DesignSystem.Colors.background)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { saveProject() }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.accent)
                        .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert("Error", isPresented: $showingError) { Button("OK") {} } message: { Text(errorMessage) }
        }
    }

    private func saveProject() {
        guard !isSaving else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Folder name can't be blank."
            showingError = true
            return
        }
        if trimmed.contains(",") {
            errorMessage = "Folder names can't contain commas."
            showingError = true
            return
        }

        let dupRequest = NSFetchRequest<FSProject>(entityName: "FSProject")
        dupRequest.predicate = NSPredicate(format: "name ==[cd] %@", trimmed)
        dupRequest.fetchLimit = 1
        if ((try? viewContext.count(for: dupRequest)) ?? 0) > 0 {
            errorMessage = "A folder named “\(trimmed)” already exists."
            showingError = true
            return
        }

        isSaving = true

        var clearedDefaults: [FSProject] = []
        if isDefault {
            let fetchRequest = NSFetchRequest<FSProject>(entityName: "FSProject")
            fetchRequest.predicate = NSPredicate(format: "isDefault == YES")
            if let existingProjects = try? viewContext.fetch(fetchRequest) {
                for project in existingProjects {
                    project.isDefault = false
                    clearedDefaults.append(project)
                }
            }
        }

        let newProject = FSProject(context: viewContext)
        newProject.name = trimmed
        newProject.isDefault = isDefault
        newProject.id = UUID()
        newProject.createdDate = Date()
        newProject.modifiedDate = Date()

        let settings = ProjectSettings(context: viewContext)
        settings.id = UUID()
        settings.project = newProject
        settings.filterBy = "all"
        settings.groupBy = "none"
        settings.searchScope = "titleAndContent"
        settings.sortBy = "modifiedDate"
        settings.sortOrder = "descending"
        settings.showCreatedDate = true
        settings.showModifiedDate = true
        settings.showPreview = true
        settings.showTags = true

        if viewContext.inkSlateSave(module: "Notes") {
            dismiss()
        } else {
            viewContext.delete(settings)
            viewContext.delete(newProject)
            for existing in clearedDefaults {
                viewContext.refresh(existing, mergeChanges: false)
            }
            errorMessage = "Failed to create folder."
            showingError = true
            isSaving = false
        }
    }
}

// MARK: - Folder Settings View
struct ProjectSettingsView: View {
    @ObservedObject var project: FSProject
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss

    @State private var folderName: String = ""
    @State private var settings: ProjectSettings?
    @State private var filterBy: String = "all"
    @State private var groupBy: String = "none"
    @State private var searchScope: String = "titleAndContent"
    @State private var sortBy: String = "modifiedDate"
    @State private var sortOrder: String = "descending"
    @State private var showCreatedDate: Bool = true
    @State private var showModifiedDate: Bool = true
    @State private var showPreview: Bool = true
    @State private var showTags: Bool = true
    @State private var showingError = false
    @State private var errorMessage = ""

    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                Form {
                    Section("Folder Name") {
                        TextField("Folder name", text: $folderName)
                            #if os(iOS)
                            .textInputAutocapitalization(.words)
                            #endif
                    }

                    Section("Display Options") {
                        Toggle("Show Created Date", isOn: $showCreatedDate)
                        Toggle("Show Modified Date", isOn: $showModifiedDate)
                        Toggle("Show Preview", isOn: $showPreview)
                        Toggle("Show Tags", isOn: $showTags)
                    }

                    Section("Sorting") {
                        Picker("Sort By", selection: $sortBy) {
                            Text("Modified Date").tag("modifiedDate")
                            Text("Created Date").tag("creationDate")
                            Text("Title").tag("title")
                            Text("Pin Status").tag("pin")
                        }

                        Picker("Sort Order", selection: $sortOrder) {
                            Text("Ascending").tag("ascending")
                            Text("Descending").tag("descending")
                        }
                    }

                    Section("Search") {
                        Picker("Search Scope", selection: $searchScope) {
                            Text("Title & Content").tag("titleAndContent")
                            Text("Title Only").tag("title")
                            Text("Content Only").tag("content")
                        }
                    }

                    Section("Filtering") {
                        Picker("Filter By", selection: $filterBy) {
                            Text("All").tag("all")
                            Text("Pinned").tag("pinned")
                            Text("Unpinned").tag("unpinned")
                        }

                        Picker("Group By", selection: $groupBy) {
                            Text("None").tag("none")
                            Text("Date").tag("date")
                            Text("Tag").tag("tag")
                        }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Folder settings")
            .inlineNavigationTitle()
            .toolbarBackgroundForNavigationBar(DesignSystem.Colors.background)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveSettings() }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.accent)
                        .disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert("Error", isPresented: $showingError) { Button("OK") {} } message: { Text(errorMessage) }
            .onAppear {
                loadSettings()
            }
        }
    }

    private func loadSettings() {
        folderName = (project.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let existingSettings = project.settings {
            settings = existingSettings
            filterBy = existingSettings.filterBy ?? "all"
            groupBy = existingSettings.groupBy ?? "none"
            searchScope = existingSettings.searchScope ?? "titleAndContent"
            let rawSortBy = existingSettings.sortBy ?? "modifiedDate"
            sortBy = (rawSortBy == "createdDate") ? "creationDate" : rawSortBy
            sortOrder = existingSettings.sortOrder ?? "descending"
            showCreatedDate = existingSettings.showCreatedDate
            showModifiedDate = existingSettings.showModifiedDate
            showPreview = existingSettings.showPreview
            showTags = existingSettings.showTags
        } else {
            settings = nil
        }
    }

    private func saveSettings() {
        let trimmedName = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "Folder name can't be blank."
            showingError = true
            return
        }
        if trimmedName.contains(",") {
            errorMessage = "Folder names can't contain commas."
            showingError = true
            return
        }
        let dupRequest = NSFetchRequest<FSProject>(entityName: "FSProject")
        dupRequest.predicate = NSPredicate(format: "name ==[cd] %@ AND SELF != %@", trimmedName, project)
        dupRequest.fetchLimit = 1
        if ((try? viewContext.count(for: dupRequest)) ?? 0) > 0 {
            errorMessage = "A folder named “\(trimmedName)” already exists."
            showingError = true
            return
        }

        let targetSettings: ProjectSettings
        let createdNew: Bool
        if let existing = settings ?? project.settings {
            targetSettings = existing
            createdNew = false
        } else {
            let newSettings = ProjectSettings(context: viewContext)
            newSettings.id = UUID()
            newSettings.project = project
            targetSettings = newSettings
            createdNew = true
        }

        if project.name != trimmedName {
            project.name = trimmedName
            project.modifiedDate = Date()
        }
        targetSettings.filterBy = filterBy
        targetSettings.groupBy = groupBy
        targetSettings.searchScope = searchScope
        targetSettings.sortBy = sortBy
        targetSettings.sortOrder = sortOrder
        targetSettings.showCreatedDate = showCreatedDate
        targetSettings.showModifiedDate = showModifiedDate
        targetSettings.showPreview = showPreview
        targetSettings.showTags = showTags

        if viewContext.inkSlateSave(module: "Notes") {
            settings = targetSettings
            dismiss()
        } else {
            if createdNew {
                project.settings = nil
                viewContext.delete(targetSettings)
            } else {
                viewContext.refresh(targetSettings, mergeChanges: false)
            }
            viewContext.refresh(project, mergeChanges: false)
            errorMessage = "Failed to save settings."
            showingError = true
        }
    }
}

// MARK: - Tag Manager View
struct TagManagerView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss
    
    @FetchRequest(
        sortDescriptors: [
            NSSortDescriptor(keyPath: \FSTag.isSystem, ascending: false),
            NSSortDescriptor(keyPath: \FSTag.name, ascending: true)
        ]
    ) private var tags: FetchedResults<FSTag>
    
    @State private var showingNewTag = false
    @State private var selectedTag: FSTag?
    @State private var showingEditTag = false
    @State private var showingError = false
    @State private var errorMessage = ""
    
    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                List {
                if tags.isEmpty {
                    Section {
                        VStack(spacing: DesignSystem.Spacing.lg) {
                            Image(systemName: "tag")
                                .font(.system(size: 40, weight: .light))
                                .foregroundColor(DesignSystem.Colors.textTertiary)
                            Text("No tags yet")
                                .font(DesignSystem.Typography.title2)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                            Text("Create tags to organize your notes")
                                .font(DesignSystem.Typography.callout)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    }
                } else {
                    let systemTags = tags.filter { $0.isSystem }
                    let customTags = tags.filter { !$0.isSystem }
                    
                    if !systemTags.isEmpty {
                        Section("System Tags") {
                            ForEach(systemTags) { tag in
                                TagRowView(tag: tag)
                            }
                        }
                    }
                    
                    if !customTags.isEmpty {
                        Section("Custom Tags") {
                            ForEach(customTags) { tag in
                                TagRowView(tag: tag)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        selectedTag = tag
                                        showingEditTag = true
                                    }
                                    .swipeActions(edge: .trailing) {
                                        Button(role: .destructive) {
                                            deleteTag(tag)
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                    }
                                    .contextMenu {
                                        Button(role: .destructive) {
                                            deleteTag(tag)
                                        } label: {
                                            Label("Delete Tag", systemImage: "trash")
                                        }
                                    }
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            }
            .navigationTitle("Tags")
            .inlineNavigationTitle()
            .toolbarBackgroundForNavigationBar(DesignSystem.Colors.background)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingNewTag = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                    }
                }
            }
            .inkSlateSheet(isPresented: $showingNewTag) {
                NewTagView()
            }
            .inkSlateSheet(isPresented: $showingEditTag) {
                if let selectedTag {
                    EditTagView(tag: selectedTag)
                }
            }
            .alert("Error", isPresented: $showingError) {
                Button("OK") {}
            } message: {
                Text(errorMessage)
            }
        }
    }
    
    private func deleteTag(_ tag: FSTag) {
        mediumHaptic()

        let tagName = (tag.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var modifiedNotes: [Notes] = []
        if !tagName.isEmpty {
            let request = NSFetchRequest<Notes>(entityName: "Notes")
            request.predicate = NSPredicate(format: "tags != nil AND tags CONTAINS[cd] %@", tagName)
            request.fetchBatchSize = 50
            if let notes = try? viewContext.fetch(request) {
                for note in notes {
                    var parts = (note.tags ?? "")
                        .components(separatedBy: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    let before = parts.count
                    parts.removeAll { $0.caseInsensitiveCompare(tagName) == .orderedSame }
                    if parts.count != before {
                        note.tags = parts.isEmpty ? nil : parts.joined(separator: ",")
                        note.modifiedDate = Date()
                        modifiedNotes.append(note)
                    }
                }
            }
        }

        viewContext.delete(tag)

        if !viewContext.inkSlateSave(module: "Notes") {
            viewContext.refresh(tag, mergeChanges: false)
            for note in modifiedNotes {
                viewContext.refresh(note, mergeChanges: false)
            }
            errorMessage = "Failed to delete tag."
            showingError = true
        }
    }
}

// MARK: - Tag Row View
struct TagRowView: View {
    @ObservedObject var tag: FSTag
    
    var body: some View {
        HStack {
            Circle()
                .fill(Color(hex: tag.color ?? "#007AFF") ?? .blue)
                .frame(width: 12, height: 12)
            
            Text(tag.name ?? "Unnamed Tag")
                .font(.body)
            
            if tag.isSystem {
                Spacer()
                Text("System")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.adaptiveSystemGray)
                    .cornerRadius(4)
            }
        }
    }
}

// MARK: - New Tag View
struct NewTagView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss
    
    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \FSTag.name, ascending: true)]
    ) private var allTags: FetchedResults<FSTag>
    
    @State private var name: String = ""
    @State private var color: String = "#007AFF"
    @State private var parentTag: FSTag?
    @State private var showingError = false
    @State private var errorMessage = ""
    @State private var isSaving = false
    
    let colors: [String] = ["#007AFF", "#FF3B30", "#34C759", "#FF9500", "#5856D6", "#FF2D55", "#5AC8FA", "#AF52DE"]
    
    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                Form {
                Section {
                    TextField("Tag name", text: $name)
                        .textFieldStyle(.plain)
                        .font(DesignSystem.Typography.body)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                } header: {
                    Text("Tag details")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                
                Section {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: DesignSystem.Spacing.lg) {
                        ForEach(colors, id: \.self) { colorHex in
                            Button {
                                color = colorHex
                            } label: {
                                Circle()
                                    .fill(Color(hex: colorHex) ?? DesignSystem.Colors.accent)
                                    .frame(width: 40, height: 40)
                                    .overlay(
                                        Circle()
                                            .stroke(color == colorHex ? DesignSystem.Colors.textPrimary : Color.clear, lineWidth: 3)
                                    )
                                    .scaleEffect(color == colorHex ? 1.08 : 1.0)
                            }
                        }
                    }
                } header: {
                    Text("Color")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                
                Section {
                    Picker("Parent tag", selection: $parentTag) {
                        Text("None").tag(FSTag?.none)
                        ForEach(allTags) { tag in
                            Text(tag.name ?? "Unnamed").tag(FSTag?.some(tag))
                        }
                    }
                    .font(DesignSystem.Typography.body)
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                } header: {
                    Text("Parent tag")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                } footer: {
                    Text("Select a parent tag to create a hierarchical tag structure.")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                }
            }
            .scrollContentBackground(.hidden)
            }
            .navigationTitle("New tag")
            .inlineNavigationTitle()
            .toolbarBackgroundForNavigationBar(DesignSystem.Colors.background)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveTag() }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.accent)
                        .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert("Error", isPresented: $showingError) { Button("OK") {} } message: { Text(errorMessage) }
        }
    }

    private func saveTag() {
        guard !isSaving else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Tag name can't be blank."
            showingError = true
            return
        }
        if trimmed.contains(",") {
            errorMessage = "Tag names can't contain commas."
            showingError = true
            return
        }
        let isDuplicate = allTags.contains { existing in
            (existing.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(trimmed) == .orderedSame
        }
        if isDuplicate {
            errorMessage = "A tag named “\(trimmed)” already exists."
            showingError = true
            return
        }

        isSaving = true

        let newTag = FSTag(context: viewContext)
        newTag.name = trimmed
        newTag.color = color
        newTag.parentTag = parentTag
        newTag.isSystem = false
        newTag.id = UUID()
        newTag.createdDate = Date()
        newTag.modifiedDate = Date()

        if viewContext.inkSlateSave(module: "Notes") {
            dismiss()
        } else {
            viewContext.delete(newTag)
            errorMessage = "Failed to save tag."
            showingError = true
            isSaving = false
        }
    }
}

// MARK: - Edit Tag View
struct EditTagView: View {
    @ObservedObject var tag: FSTag
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss
    
    @State private var name: String = ""
    @State private var selectedColorHex: String = "#007AFF"
    @State private var showingError = false
    @State private var errorMessage = ""
    
    private let colors: [String] = ["#007AFF", "#FF3B30", "#34C759", "#FF9500", "#5856D6", "#FF2D55", "#5AC8FA", "#AF52DE"]
    
    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                Form {
                    Section("Tag details") {
                        TextField("Tag name", text: $name)
                            .disabled(tag.isSystem)
                    }
                    
                    Section {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: DesignSystem.Spacing.lg) {
                            ForEach(colors, id: \.self) { colorHex in
                                Button {
                                    selectedColorHex = colorHex
                                } label: {
                                    Circle()
                                        .fill(Color(hex: colorHex) ?? DesignSystem.Colors.accent)
                                        .frame(width: 40, height: 40)
                                        .overlay(
                                            Circle()
                                                .stroke(
                                                    selectedColorHex.caseInsensitiveCompare(colorHex) == .orderedSame
                                                        ? DesignSystem.Colors.textPrimary
                                                        : Color.clear,
                                                    lineWidth: 3
                                                )
                                        )
                                        .scaleEffect(selectedColorHex.caseInsensitiveCompare(colorHex) == .orderedSame ? 1.08 : 1.0)
                                }
                                .buttonStyle(.plain)
                                .disabled(tag.isSystem)
                            }
                        }
                    } header: {
                        Text("Color")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    
                    if tag.isSystem {
                        Section {
                            Text("System tags can’t be edited.")
                                .font(DesignSystem.Typography.caption)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                        }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Edit tag")
            .inlineNavigationTitle()
            .toolbarBackgroundForNavigationBar(DesignSystem.Colors.background)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .font(DesignSystem.Typography.button)
                        .foregroundColor(DesignSystem.Colors.accent)
                        .disabled(tag.isSystem || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                name = (tag.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                selectedColorHex = (tag.color ?? "#007AFF").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .alert("Error", isPresented: $showingError) { Button("OK") {} } message: { Text(errorMessage) }
        }
    }
    
    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Tag name can't be blank."
            showingError = true
            return
        }
        if trimmed.contains(",") {
            errorMessage = "Tag names can't contain commas."
            showingError = true
            return
        }

        let dupRequest = NSFetchRequest<FSTag>(entityName: "FSTag")
        dupRequest.predicate = NSPredicate(format: "name ==[cd] %@ AND SELF != %@", trimmed, tag)
        dupRequest.fetchLimit = 1
        if ((try? viewContext.count(for: dupRequest)) ?? 0) > 0 {
            errorMessage = "A tag named “\(trimmed)” already exists."
            showingError = true
            return
        }

        let oldName = (tag.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        tag.name = trimmed
        tag.color = selectedColorHex
        tag.modifiedDate = Date()

        var modifiedNotes: [Notes] = []
        if !oldName.isEmpty, oldName != trimmed {
            let request = NSFetchRequest<Notes>(entityName: "Notes")
            request.predicate = NSPredicate(format: "tags != nil AND tags CONTAINS[cd] %@", oldName)
            request.fetchBatchSize = 50
            if let notes = try? viewContext.fetch(request) {
                for note in notes {
                    let parts = (note.tags ?? "")
                        .components(separatedBy: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    var changed = false
                    var updated: [String] = []
                    var seenLower = Set<String>()
                    for part in parts {
                        let token: String
                        if part.caseInsensitiveCompare(oldName) == .orderedSame {
                            token = trimmed
                            if part != trimmed { changed = true }
                        } else {
                            token = part
                        }
                        let lower = token.lowercased()
                        if seenLower.insert(lower).inserted {
                            updated.append(token)
                        } else {
                            changed = true
                        }
                    }
                    if changed {
                        note.tags = updated.isEmpty ? nil : updated.joined(separator: ",")
                        note.modifiedDate = Date()
                        modifiedNotes.append(note)
                    }
                }
            }
        }

        if viewContext.inkSlateSave(module: "Notes") {
            dismiss()
        } else {
            viewContext.refresh(tag, mergeChanges: false)
            for note in modifiedNotes {
                viewContext.refresh(note, mergeChanges: false)
            }
            errorMessage = "Failed to update tag."
            showingError = true
        }
    }
}

// MARK: - Note Tag Editor View
struct NoteTagEditorView: View {
    @ObservedObject var note: Notes
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss
    
    @FetchRequest(
        sortDescriptors: [
            NSSortDescriptor(keyPath: \FSTag.isSystem, ascending: false),
            NSSortDescriptor(keyPath: \FSTag.name, ascending: true)
        ]
    ) private var allTags: FetchedResults<FSTag>
    
    @State private var showingError = false
    @State private var errorMessage = ""
    
    let onSave: () -> Void
    
    private var noteTagNames: Set<String> {
        let names = (note.tags ?? "").components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return Set(names)
    }
    
    private var noteTagNamesLowercased: Set<String> {
        Set(noteTagNames.map { $0.lowercased() })
    }
    
    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                List {
                if allTags.isEmpty {
                    ContentUnavailableView {
                        Label {
                            Text("No tags")
                                .font(DesignSystem.Typography.title2)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                        } icon: {
                            Image(systemName: "tag")
                                .foregroundColor(DesignSystem.Colors.textTertiary)
                        }
                    } description: {
                        Text("Create tags in the Tags manager to organize your notes.")
                            .font(DesignSystem.Typography.callout)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(allTags) { tag in
                        let tagName = tag.name ?? "Unnamed"
                        let isSelected = noteTagNamesLowercased.contains(tagName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                        Button {
                            toggleTag(tagName, isSelected: isSelected)
                        } label: {
                            HStack(spacing: DesignSystem.Spacing.md) {
                                Circle()
                                    .fill(Color(hex: tag.color ?? "#007AFF") ?? DesignSystem.Colors.accent)
                                    .frame(width: 12, height: 12)
                                Text(tagName)
                                    .font(DesignSystem.Typography.body)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(DesignSystem.Colors.accent)
                                        .font(.system(size: 18))
                                }
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            }
            .navigationTitle("Tags")
            .inlineNavigationTitle()
            .toolbarBackgroundForNavigationBar(DesignSystem.Colors.background)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        onSave()
                        dismiss()
                    }
                    .font(DesignSystem.Typography.button)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                }
            }
            .alert("Error", isPresented: $showingError) {
                Button("OK") {}
            } message: {
                Text(errorMessage)
            }
        }
    }
    
    private func toggleTag(_ tagName: String, isSelected: Bool) {
        let trimmed = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        
        var currentTags = (note.tags ?? "")
            .components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        
        if isSelected {
            currentTags.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        } else {
            let exists = currentTags.contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
            if !exists { currentTags.append(trimmed) }
        }
        
        note.tags = currentTags.isEmpty ? nil : currentTags.joined(separator: ",")
        note.modifiedDate = Date()
        if !viewContext.inkSlateSave(module: "Notes") {
            errorMessage = "Failed to update tags."
            showingError = true
        }
    }
}

// MARK: - Move to Folder View
struct MoveToFolderView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss

    @ObservedObject var note: Notes
    let onDismiss: () -> Void

    @State private var folderCountsByID: [NSManagedObjectID: Int] = [:]
    @State private var showingError = false
    @State private var errorMessage = ""

    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \FSProject.name, ascending: true)]
    ) private var projects: FetchedResults<FSProject>

    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()
                Form {
                Section {
                    Button {
                        moveNoteToFolder(nil)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 20))
                                .foregroundColor(DesignSystem.Colors.accent)
                                .frame(width: 24)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("All Notes")
                                    .font(DesignSystem.Typography.title3)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                                Text("Remove from folder")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                            }

                            Spacer()

                            if note.project == nil {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(DesignSystem.Colors.accent)
                                    .font(.system(size: 18))
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }

                Section("Folders") {
                    if projects.isEmpty {
                        VStack(spacing: DesignSystem.Spacing.lg) {
                            Image(systemName: "folder")
                                .font(.system(size: 40, weight: .light))
                                .foregroundColor(DesignSystem.Colors.textTertiary)
                            Text("No folders yet")
                                .font(DesignSystem.Typography.title2)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                            Text("Create a folder to organize your notes")
                                .font(DesignSystem.Typography.callout)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                    } else {
                        ForEach(projects) { project in
                            Button {
                                moveNoteToFolder(project)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder.fill")
                                        .font(.system(size: 20))
                                        .foregroundColor(DesignSystem.Colors.accent)
                                        .frame(width: 24)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(project.name ?? "Unnamed Folder")
                                            .font(DesignSystem.Typography.title3)
                                            .foregroundColor(DesignSystem.Colors.textPrimary)
                                        let count = folderCountsByID[project.objectID] ?? 0
                                        Text(count == 1 ? "1 note" : "\(count) notes")
                                            .font(DesignSystem.Typography.caption)
                                            .foregroundColor(DesignSystem.Colors.textSecondary)
                                    }

                                    Spacer()

                                    if note.project?.objectID == project.objectID {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(DesignSystem.Colors.accent)
                                            .font(.system(size: 18))
                                    }
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            }
            .navigationTitle("Move to folder")
            .inlineNavigationTitle()
            .toolbarBackgroundForNavigationBar(DesignSystem.Colors.background)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onDismiss()
                        dismiss()
                    }
                    .font(DesignSystem.Typography.button)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                }
            }
            .onAppear {
                folderCountsByID = NotesFolderCountQuery.fetchCounts(in: viewContext).byProjectID
            }
            .alert("Error", isPresented: $showingError) {
                Button("OK") {}
            } message: {
                Text(errorMessage)
            }
        }
    }

    private func moveNoteToFolder(_ folder: FSProject?) {
        lightHaptic()

        note.project = folder
        note.modifiedDate = Date()

        if viewContext.inkSlateSave(module: "Notes") {
            onDismiss()
            dismiss()
        } else {
            viewContext.refresh(note, mergeChanges: false)
            errorMessage = "Failed to move note."
            showingError = true
        }
    }
}

// MARK: - Placeholder Views