import CoreData
import CloudKit
import Combine
import os.log
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

// MARK: - PersistenceController

final class PersistenceController: ObservableObject {
    static let shared = PersistenceController()

    let container: NSPersistentCloudKitContainer
    private let logger = Logger(subsystem: "com.lucas.InkSlateNew", category: "CloudKit")
    private var cancellables = Set<AnyCancellable>()
    private var dailyJournalEnsureWorkItem: DispatchWorkItem?
    private var isRunningDailyJournalEnsure = false
    private var lastRemoteDailyEnsureDay: Date?
    private var isRunningSchemaFixups = false
    
    @Published private(set) var syncStatus: CloudKitStatus = .unknown
    @Published private(set) var isSyncing = false
    /// When true, the SQLite store failed to load; the app should show a blocking error instead of normal UI
    @Published private(set) var persistentStoreLoadFailed = false
    @Published private(set) var lastSyncDate: Date? {
        didSet {
            if let date = lastSyncDate {
                UserDefaults.standard.set(date, forKey: "lastSyncDate")
            }
        }
    }

    init(inMemory: Bool = false) {
        container = NSPersistentCloudKitContainer(name: "InkSlate")

        let description: NSPersistentStoreDescription
        if let existing = container.persistentStoreDescriptions.first {
            description = existing
        } else {
            logger.error("InkSlate: Missing persistent store description; creating a default description.")
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            let storeURL = (appSupport ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent("InkSlate.sqlite", isDirectory: false)
            description = NSPersistentStoreDescription(url: storeURL)
            container.persistentStoreDescriptions = [description]
            DispatchQueue.main.async {
                self.persistentStoreLoadFailed = true
            }
        }

        if inMemory {
            description.url = URL(fileURLWithPath: "/dev/null")
        } else {
            description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
            description.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
            
            #if os(iOS)
            description.setOption(FileProtectionType.completeUntilFirstUserAuthentication as NSObject, forKey: NSPersistentStoreFileProtectionKey)
            #endif

            description.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(
                containerIdentifier: "iCloud.com.lucas.InkSlateNew"
            )
            
            description.shouldMigrateStoreAutomatically = true
            description.shouldInferMappingModelAutomatically = true
            
        }

        container.loadPersistentStores { storeDescription, error in
            if let error = error as NSError? {
                self.logger.error("Failed to load store: \(error.localizedDescription)")
                if error.domain == CKErrorDomain {
                    self.logger.error("CloudKit error details: \(error.userInfo)")
                }
                DispatchQueue.main.async {
                    self.persistentStoreLoadFailed = true
                }
                return
            }
            DispatchQueue.main.async {
                self.persistentStoreLoadFailed = false
            }

            DispatchQueue.main.async {
                self.ensureDailyJournalBooksConfiguredAfterPersistentStoreLoad()
            }
            
            // Defer migrations ~2s so CloudKit schema init is not blocked.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self.migrateWantToWatchItemsIfNeeded()
                self.migrateInkSlateSchemaFixupsIfNeeded()
            }

            // Geocode coordinates for places saved before the map feature (rate-limited, background).
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) {
                PlaceGeocodingBackfill.run(container: self.container)
            }
        }

        container.viewContext.automaticallyMergesChangesFromParent = true
        // Property-level merge: local edits win; notes editor adds explicit save-time conflict handling.
        container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        // Unpinned viewContext so CloudKit imports appear in fetches (pinning hides remote rows).
        
        lastSyncDate = UserDefaults.standard.object(forKey: "lastSyncDate") as? Date

        setupCloudKitMonitoring()
        checkInitialCloudKitStatus()
    }

    // MARK: - CloudKit Monitoring

    private func setupCloudKitMonitoring() {
        NotificationCenter.default.publisher(for: NSPersistentCloudKitContainer.eventChangedNotification)
            .compactMap { $0.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey] as? NSPersistentCloudKitContainer.Event }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                self?.handleCloudKitEvent(event)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleRemoteChange()
            }
            .store(in: &cancellables)
        
        NotificationCenter.default.publisher(for: Notification.Name.CKAccountChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                Task { @MainActor in
                    await self.checkCloudKitStatus()
                }
            }
            .store(in: &cancellables)
        
    }

    private func handleCloudKitEvent(_ event: NSPersistentCloudKitContainer.Event) {
        switch event.type {
        case .import, .export:
            isSyncing = event.endDate == nil
        case .setup:
            break
        @unknown default:
            break
        }

        if let error = event.error {
            logger.error("CloudKit \(String(describing: event.type)) error: \(error.localizedDescription)")
            if let nsError = error as NSError?, nsError.domain == CKErrorDomain {
                logger.error("CloudKit error details: \(nsError.userInfo)")
            }
            // Ignore transient CloudKit errors (offline, throttling, token refresh) for sync banner state.
            if Self.isPersistentCloudKitError(error) {
                syncStatus = .error
            }
            isSyncing = false
        } else if event.endDate != nil {
            lastSyncDate = event.endDate
            isSyncing = false
            if syncStatus == .error {
                syncStatus = .available
            }
            if event.type == .import {
                migrateInkSlateSchemaFixupsIfNeeded()
            }
        }
    }

    /// True for CloudKit errors that indicate a real, persistent sync problem worth surfacing to the user as `.error`
    private static func isPersistentCloudKitError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == CKErrorDomain, let code = CKError.Code(rawValue: nsError.code) else {
            return true
        }
        switch code {
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited,
             .zoneBusy, .partialFailure, .batchRequestFailed, .changeTokenExpired,
             .serverRecordChanged, .unknownItem, .operationCancelled:
            return false
        default:
            return true
        }
    }

    private func handleRemoteChange() {
        // Advance query generation so newly imported CloudKit rows are visible in fetches.
        try? container.viewContext.setQueryGenerationFrom(.current)
        NotificationCenter.default.post(name: .cloudKitDataRefreshed, object: nil)
        // Throttle daily-journal ensure to once per day on this path (launch/bookshelf still run it).
        let now = Date()
        if let last = lastRemoteDailyEnsureDay, Calendar.current.isDate(last, inSameDayAs: now) {
            return
        }
        lastRemoteDailyEnsureDay = now
        runDailyJournalEnsure()
    }

    // MARK: - CloudKit Status

    private func checkInitialCloudKitStatus() {
        Task { await checkCloudKitStatus() }
    }

    @MainActor
    func checkCloudKitStatus() async {
        let container = CKContainer(identifier: "iCloud.com.lucas.InkSlateNew")
        do {
            let status = try await container.accountStatus()
            let newStatus = CloudKitStatus.from(accountStatus: status)
            if self.syncStatus != newStatus {
                self.syncStatus = newStatus
            }
        } catch {
            logger.error("Failed to check status: \(error.localizedDescription)")
            self.syncStatus = .error
        }
    }

    // MARK: - Core Data Operations

    func performBackgroundMaintenance(completion: (() -> Void)? = nil) {
        container.performBackgroundTask { context in
            context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
            context.automaticallyMergesChangesFromParent = true
            NotesEncryptionRemoval.migrateIfNeeded(in: context)
            self.purgeTrashedNotesOlderThan30Days(in: context, runCleanupImmediately: false)
            if context.hasChanges {
                try? context.save()
            }
            Task {
                await self.retryPendingCloudAssetCleanupsAsync()
                completion?()
            }
        }
    }

    func purgeTrashedNotesOlderThan30Days(in context: NSManagedObjectContext, runCleanupImmediately: Bool = true) {
        let cutoff = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
        let deletedPred = NSPredicate(format: "isMarkedDeleted == YES AND deletedDate != nil AND deletedDate < %@", cutoff as NSDate)
        let legacyPred = NSPredicate(format: "isMarkedDeleted == YES AND deletedDate == nil AND modifiedDate < %@", cutoff as NSDate)
        let predicate = NSCompoundPredicate(orPredicateWithSubpredicates: [deletedPred, legacyPred])

        do {
            let doomedIDs = try deleteNotes(matching: predicate, in: context)
            if runCleanupImmediately {
                cleanUpCloudAssets(forNoteIDs: doomedIDs)
            } else if !doomedIDs.isEmpty {
                PendingAssetCleanupQueue.add(doomedIDs)
            }
        } catch {
            logger.error("Purge trashed notes failed: \(error.localizedDescription)")
        }
    }

    /// Deletes the notes matching `predicate` one object at a time and saves. Unlike
    /// `NSBatchDeleteRequest`, per-object deletes go through the normal save path, so CloudKit
    /// mirroring is guaranteed to record each deletion and `viewContext` picks the changes up
    /// through `automaticallyMergesChangesFromParent`. Must be called on `context`'s queue.
    /// Returns the `id`s of the deleted notes; they are only returned after a successful save.
    func deleteNotes(matching predicate: NSPredicate, in context: NSManagedObjectContext) throws -> [UUID] {
        let fetch = NSFetchRequest<Notes>(entityName: "Notes")
        fetch.predicate = predicate
        let notes = try context.fetch(fetch)
        guard !notes.isEmpty else { return [] }
        let ids = notes.compactMap { $0.id }
        // Remember inline photo record names now; the notes are gone after the save.
        let photoRecordNames = notes.flatMap { NotePhotoRefCollector.allRecordNames(content: $0.content, imageUrlsJSON: $0.imageUrls) }
        notes.forEach(context.delete)
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        NotePhotoCloudHydrator.discardLocalCopies(recordNames: photoRecordNames)
        return ids
    }

    /// Removes CloudKit photos/attachments belonging to notes that were permanently deleted.
    /// The note IDs are remembered until cleanup succeeds, so an offline or failed attempt is
    /// retried on later launches (see `retryPendingCloudAssetCleanups`) instead of leaving orphans.
    func cleanUpCloudAssets(forNoteIDs ids: [UUID]) {
        guard !ids.isEmpty else { return }
        PendingAssetCleanupQueue.add(ids)
        runCloudAssetCleanup(for: ids)
    }

    /// Retries cleanups that failed earlier (bounded number of attempts per note).
    func retryPendingCloudAssetCleanups() {
        let ids = PendingAssetCleanupQueue.pendingIDs()
        guard !ids.isEmpty else { return }
        runCloudAssetCleanup(for: ids)
    }

    /// Async version used by background maintenance so BGProcessingTask stays alive until cleanups finish.
    func retryPendingCloudAssetCleanupsAsync() async {
        let ids = PendingAssetCleanupQueue.pendingIDs()
        guard !ids.isEmpty else { return }
        await runCloudAssetCleanupAsync(for: ids)
    }

    private func runCloudAssetCleanup(for ids: [UUID]) {
        Task {
            await self.runCloudAssetCleanupAsync(for: ids)
        }
    }

    private func runCloudAssetCleanupAsync(for ids: [UUID]) async {
        let logger = self.logger
        for uid in ids {
            guard PendingAssetCleanupQueue.beginRun(uid) else { continue }
            var succeeded = true
            do {
                try await CloudKitAssetService.shared.deleteNotePhotosForNote(noteID: uid)
            } catch {
                succeeded = false
                logger.error("Photo cleanup failed for deleted note \(uid.uuidString): \(error.localizedDescription)")
            }
            do {
                try await CloudKitAssetService.shared.deleteNoteAttachmentsForNote(noteID: uid)
            } catch {
                succeeded = false
                logger.error("Attachment cleanup failed for deleted note \(uid.uuidString): \(error.localizedDescription)")
            }
            PendingAssetCleanupQueue.endRun(uid, succeeded: succeeded)
        }
    }

    func save() {
        let context = container.viewContext
        guard context.hasChanges else { return }
        
        do {
            try context.save()
            pingSyncToPeers()
        } catch {
            logger.error("Save failed: \(error.localizedDescription)")
            ErrorHandlingService.shared.handleError(error, context: "Could not save your changes")
        }
    }
    
    /// Enhanced save that ensures CloudKit metadata is set and triggers sync
    func saveWithSync() {
        let context = container.viewContext
        
        for object in context.insertedObjects {
            object.ensureCloudKitMetadata()
        }
        
        for object in context.updatedObjects {
            if object.responds(to: Selector(("modifiedDate"))) {
                object.setValue(Date(), forKey: "modifiedDate")
            }
        }
        
        guard context.hasChanges else { return }
        
        do {
            try context.save()
            pingSyncToPeers()

            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .dataSaved, object: nil)
            }
        } catch {
            logger.error("Save failed: \(error.localizedDescription)")
            ErrorHandlingService.shared.handleError(error, context: "Could not save your changes (sync)")
        }
    }

    func refreshFromCloud() {
        let context = container.viewContext
        context.refreshAllObjects()
        try? context.setQueryGenerationFrom(.current)
    }

    /// Forces an immediate CloudKit sync cycle (e.g. when the app becomes active).
    func forceCloudKitSync() {
        forceCloudKitSyncWorkItem?.cancel()
        performForceCloudKitSync()
    }

    /// Coalesces rapid sync requests (KVS pings, silent pushes) into one cycle.
    func scheduleForceCloudKitSync() {
        forceCloudKitSyncWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.performForceCloudKitSync()
        }
        forceCloudKitSyncWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + forceCloudKitSyncDebounce, execute: item)
    }

    func pingSyncToPeers() {
        SyncPing.send()
    }

    /// Refreshes the view context query generation so changes imported by
    /// `NSPersistentCloudKitContainer` are immediately visible, without mutating
    /// user records or causing KVS ping-pong loops.
    private func performForceCloudKitSync() {
        let context = container.viewContext
        context.perform {
            try? context.setQueryGenerationFrom(.current)
        }
    }

    func backgroundContext() -> NSManagedObjectContext {
        let context = container.newBackgroundContext()
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        context.automaticallyMergesChangesFromParent = true
        return context
    }
    
    /// After the store loads: sync daily flags when data is already present; if the store is empty, defer creation briefly so CloudKit can impor...
    func ensureDailyJournalBooksConfiguredAfterPersistentStoreLoad() {
        scheduleDailyJournalEnsure(deferEmptyStoreCreate: true)
    }
    
    func ensureDailyJournalBooksConfiguredFromBookshelf() {
        // Same defer-when-empty behavior as store-load so we don't create a local
        // Daily Journal before CloudKit has a chance to import the real one.
        scheduleDailyJournalEnsure(deferEmptyStoreCreate: true)
    }
    
    private func scheduleDailyJournalEnsure(deferEmptyStoreCreate: Bool) {
        let context = container.viewContext
        var bookCount = 0
        context.performAndWait {
            bookCount = (try? context.count(for: JournalBook.fetchRequest())) ?? 0
        }
        dailyJournalEnsureWorkItem?.cancel()

        let delay: TimeInterval = (deferEmptyStoreCreate && bookCount == 0) ? 1.5 : 0.0
        let item = DispatchWorkItem { [weak self] in
            self?.runDailyJournalEnsure()
        }
        dailyJournalEnsureWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
    
    private func runDailyJournalEnsure() {
// Prevent concurrent ensures from racing and creating duplicates.
        guard !isRunningDailyJournalEnsure else { return }
        isRunningDailyJournalEnsure = true
        defer { isRunningDailyJournalEnsure = false }

        let context = container.viewContext
        let key = JournalDailyDefaults.bookIDUserDefaultsKey
        
        context.performAndWait {
            let fetchRequest: NSFetchRequest<JournalBook> = JournalBook.fetchRequest()
            fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \JournalBook.createdDate, ascending: true)]
            let books = (try? context.fetch(fetchRequest)) ?? []

            func isTitledDaily(_ book: JournalBook) -> Bool {
                book.title?.localizedCaseInsensitiveCompare("Daily Journal") == .orderedSame
            }

            var candidates = books.filter { $0.isDailyJournal || isTitledDaily($0) }
            // Include the locally remembered book (covers a renamed daily book whose flag
            // was clobbered by a sync from another device).
            if let stored = UserDefaults.standard.string(forKey: key),
               let uuid = UUID(uuidString: stored),
               let storedBook = books.first(where: { $0.id == uuid }),
               !candidates.contains(where: { $0.objectID == storedBook.objectID }) {
                candidates.append(storedBook)
            }

            if candidates.isEmpty {
                let j = JournalBook(context: context)
                j.title = "Daily Journal"
                j.color = "#2E7D32"
                j.id = UUID()
                j.createdDate = Date()
                j.modifiedDate = Date()
                j.isDailyJournal = true
                for b in books {
                    b.isDailyJournal = false
                }
                if context.hasChanges {
                    do {
                        try context.save()
                        if let id = j.id?.uuidString {
                            UserDefaults.standard.set(id, forKey: key)
                        }
                    } catch {
                        self.logger.error("runDailyJournalEnsure: save failed for new daily journal: \(error.localizedDescription)")
                        context.rollback()
                    }
                }
                return
            }

            // Pick the winner deterministically (oldest createdDate, tie-broken by UUID)
            // so every synced device converges on the same book instead of each device
            // flagging its own copy via its local UserDefaults.
            let chosen = candidates.min { a, b in
                let da = a.createdDate ?? .distantFuture
                let db = b.createdDate ?? .distantFuture
                if da != db { return da < db }
                return (a.id?.uuidString ?? "") < (b.id?.uuidString ?? "")
            }!

            // Merge duplicate "Daily Journal" books (created by sync races on other
            // devices or fresh installs) into the winner, then delete the duplicates.
            var mergedEntries = false
            for dupe in candidates where dupe.objectID != chosen.objectID && isTitledDaily(dupe) {
                if let entries = dupe.entries as? Set<JournalEntry> {
                    for entry in entries {
                        entry.book = chosen
                    }
                    mergedEntries = mergedEntries || !entries.isEmpty
                }
                context.delete(dupe)
            }

            for b in books where !b.isDeleted {
                let isDaily = (b.objectID == chosen.objectID)
                if b.isDailyJournal != isDaily {
                    b.isDailyJournal = isDaily
                    b.modifiedDate = Date()
                }
            }

            if context.hasChanges {
                do {
                    try context.save()
                } catch {
                    self.logger.error("runDailyJournalEnsure: save failed: \(error.localizedDescription)")
                    context.rollback()
                    return
                }
            }
            // Recompute only after the merge is saved: the streak query reads saved rows,
            // so before the save it still saw the moved entries under the deleted duplicate book.
            if mergedEntries {
                chosen.recomputeStreaks(in: context)
            }
            if let chosenID = chosen.id?.uuidString {
                UserDefaults.standard.set(chosenID, forKey: key)
            }
        }
    }
    
    /// Migrate existing WantToWatchItem records to set mediaCategory based on isMovie Runs on background context to avoid interfering with Cloud...
    private func migrateWantToWatchItemsIfNeeded() {
        let context = backgroundContext()
        context.perform {
            let fetchRequest: NSFetchRequest<WantToWatchItem> = WantToWatchItem.fetchRequest()
            
            fetchRequest.predicate = NSPredicate(format: "mediaCategory == nil OR mediaCategory == ''")
            
            do {
                let itemsToMigrate = try context.fetch(fetchRequest)
                
                if !itemsToMigrate.isEmpty {
                    for item in itemsToMigrate {
                        item.mediaCategory = item.isMovie ? "movie" : "tv"
                        item.modifiedDate = Date()
                    }
                    
                    if context.hasChanges {
                        try context.save()
                    }
                }
            } catch {
                self.logger.error("Failed to migrate WantToWatchItem records: \(error.localizedDescription)")
            }
        }
    }

    private static let schemaFixupsVersion = 1

    private func migrateInkSlateSchemaFixupsIfNeeded() {
        let guardKey = "migration.schemaFixups.version"
        let currentVersion = Self.schemaFixupsVersion
        if UserDefaults.standard.integer(forKey: guardKey) == currentVersion {
            return
        }
        guard !isRunningSchemaFixups else { return }
        isRunningSchemaFixups = true

        let context = backgroundContext()
        context.perform {
            defer {
                DispatchQueue.main.async {
                    self.isRunningSchemaFixups = false
                }
            }
            do {
                let totalRecords =
                    ((try? context.count(for: Recipe.fetchRequest())) ?? 0) +
                    ((try? context.count(for: BudgetItem.fetchRequest())) ?? 0) +
                    ((try? context.count(for: MindMapNode.fetchRequest())) ?? 0) +
                    ((try? context.count(for: Notes.fetchRequest())) ?? 0)
                // Don't mark migration complete on an empty fresh-install store before CloudKit imports.
                guard totalRecords > 0 else { return }

// Recipe: set isFavorite for legacy high ratings (threshold matches this migration).
                let favoriteThreshold: Int16 = 4
                let recipes: [Recipe] = try context.fetch(Recipe.fetchRequest())
                for recipe in recipes where recipe.isFavorite == false && recipe.rating >= favoriteThreshold {
                    recipe.isFavorite = true
                }

                let incomeName = "Monthly Income"
                let incomeFetch: NSFetchRequest<BudgetItem> = BudgetItem.fetchRequest()
                incomeFetch.predicate = NSPredicate(format: "name == %@ AND subcategory == nil", incomeName)
                for item in try context.fetch(incomeFetch) {
                    item.isIncome = true
                }

// Mind map: attach orphan nodes to their owning map for search.
                let orphanRequest: NSFetchRequest<MindMapNode> = MindMapNode.fetchRequest()
                orphanRequest.predicate = NSPredicate(format: "mindMap == nil")
                let orphanNodes = try context.fetch(orphanRequest)
                for node in orphanNodes {
                    var walk: MindMapNode? = node.parent
                    var owning: MindMap?
                    while let cur = walk {
                        if let m = cur.mindMap {
                            owning = m
                            break
                        }
                        walk = cur.parent
                    }
                    if let owning {
                        node.mindMap = owning
                    }
                }

                let trashedFetch: NSFetchRequest<Notes> = Notes.fetchRequest()
                trashedFetch.predicate = NSPredicate(format: "isMarkedDeleted == YES AND deletedDate == nil")
                for note in try context.fetch(trashedFetch) {
                    note.deletedDate = note.modifiedDate ?? note.createdDate ?? Date()
                }

// Notes: stable IDs for CloudKit NotePhoto and hydrator metadata.
                let notesMissingID: NSFetchRequest<Notes> = Notes.fetchRequest()
                notesMissingID.predicate = NSPredicate(format: "id == nil")
                for note in try context.fetch(notesMissingID) {
                    note.id = UUID()
                    if note.modifiedDate == nil { note.modifiedDate = Date() }
                }

                if context.hasChanges {
                    try context.save()
                }
                UserDefaults.standard.set(currentVersion, forKey: guardKey)
            } catch {
                self.logger.error("migrateInkSlateSchemaFixupsIfNeeded failed: \(error.localizedDescription)")
            }
        }
    }

    func saveInBackground() {
        let context = container.viewContext
        context.perform {
            guard context.hasChanges else { return }
            do {
                try context.save()
                self.pingSyncToPeers()
            } catch {
                self.logger.error("Background save failed: \(error.localizedDescription)")
            }
        }
    }
    
    func batchSave(debounceTime: TimeInterval = 2.0) {
        batchSaveWorkItem?.cancel()
        
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.saveInBackground()
        }
        batchSaveWorkItem = workItem
        
        DispatchQueue.main.asyncAfter(deadline: .now() + debounceTime, execute: workItem)
    }
    
    private var batchSaveWorkItem: DispatchWorkItem?
    private var forceCloudKitSyncWorkItem: DispatchWorkItem?
    private let forceCloudKitSyncDebounce: TimeInterval = 1.5

    // MARK: - Preview

    static var preview: PersistenceController = {
        PersistenceController(inMemory: true)
    }()
}

// MARK: - CloudKitStatus

enum CloudKitStatus: Equatable {
    case available
    case noAccount
    case temporarilyUnavailable
    case restricted
    case couldNotDetermine
    case unknown
    case error

    var description: String {
        switch self {
        case .available: return "✅ Syncing with iCloud"
        case .noAccount: return "⚠️ No iCloud account"
        case .temporarilyUnavailable: return "⏸️ iCloud temporarily unavailable"
        case .restricted: return "🚫 iCloud account restricted"
        case .couldNotDetermine: return "❓ Cannot determine iCloud status"
        case .unknown: return "🔍 Checking iCloud status..."
        case .error: return "❌ iCloud error"
        }
    }

    var isAvailable: Bool { self == .available }

    /// True only when iCloud backup is *known* to be unavailable
    var isDefinitivelyUnavailable: Bool {
        switch self {
        case .noAccount, .temporarilyUnavailable, .restricted, .error:
            return true
        case .available, .unknown, .couldNotDetermine:
            return false
        }
    }
    
    var systemImage: String {
        switch self {
        case .available: return "icloud.fill"
        case .noAccount: return "icloud.slash"
        case .temporarilyUnavailable: return "icloud.and.arrow.down"
        case .restricted: return "exclamationmark.icloud"
        case .couldNotDetermine, .unknown: return "icloud"
        case .error: return "xmark.icloud"
        }
    }

    static func from(accountStatus: CKAccountStatus) -> CloudKitStatus {
        switch accountStatus {
        case .available: return .available
        case .noAccount: return .noAccount
        case .temporarilyUnavailable: return .temporarilyUnavailable
        case .restricted: return .restricted
        case .couldNotDetermine: return .couldNotDetermine
        @unknown default: return .unknown
        }
    }
}

// MARK: - Notifications

extension Notification.Name {
    static let cloudKitDataRefreshed = Notification.Name("cloudKitDataRefreshed")
    static let dataSaved = Notification.Name("dataSaved")
}

// MARK: - Pending CloudKit asset cleanup

/// Note IDs whose CloudKit photo/attachment cleanup has not succeeded yet.
/// Stored as `[noteUUID: failedAttempts]` in UserDefaults; entries are dropped after `maxAttempts` failures.
private enum PendingAssetCleanupQueue {
    private static let key = "InkSlate.PendingNoteAssetCleanups"
    private static let maxAttempts = 5
    private static let lock = NSLock()
    private static var running = Set<UUID>()

    private static func load() -> [String: Int] {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: Int]) ?? [:]
    }

    private static func save(_ items: [String: Int]) {
        if items.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(items, forKey: key)
        }
    }

    static func add(_ ids: [UUID]) {
        lock.lock(); defer { lock.unlock() }
        var items = load()
        for id in ids where items[id.uuidString] == nil { items[id.uuidString] = 0 }
        save(items)
    }

    static func pendingIDs() -> [UUID] {
        lock.lock(); defer { lock.unlock() }
        return load().keys.compactMap(UUID.init(uuidString:))
    }

    /// Returns false when a cleanup for this note is already running.
    static func beginRun(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running.insert(id).inserted
    }

    static func endRun(_ id: UUID, succeeded: Bool) {
        lock.lock(); defer { lock.unlock() }
        running.remove(id)
        var items = load()
        if succeeded {
            items.removeValue(forKey: id.uuidString)
        } else if let attempts = items[id.uuidString] {
            if attempts + 1 >= maxAttempts {
                items.removeValue(forKey: id.uuidString)
            } else {
                items[id.uuidString] = attempts + 1
            }
        }
        save(items)
    }
}
