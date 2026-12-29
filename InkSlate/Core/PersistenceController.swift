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
    private var activeCloudKitEventIDs: Set<UUID> = []
    private var dailyJournalEnsureWorkItem: DispatchWorkItem?
    private let dailyJournalEnsureLock = NSLock()
    private var isRunningDailyJournalEnsure = false
    private var lastRemoteDailyEnsureDay: Date?
    private var isRunningSchemaFixups = false
    private var lastSchemaFixupsRun: Date = .distantPast
    private var didRunPostStoreLoadSetup = false

    @Published private(set) var syncStatus: CloudKitStatus = .unknown
    @Published var lastSyncErrorMessage: String?
    @Published private(set) var isSyncing = false
    /// When true, the SQLite store failed to load; the app should show a blocking error instead of normal UI
    @Published private(set) var persistentStoreLoadFailed = false
    @Published private(set) var isReloadingPersistentStores = false
    @Published private(set) var lastStoreLoadErrorMessage: String?
    @Published private(set) var lastSyncDate: Date? {
        didSet {
            if let date = lastSyncDate {
                UserDefaults.standard.set(date, forKey: "lastSyncDate")
            } else {
                UserDefaults.standard.removeObject(forKey: "lastSyncDate")
            }
        }
    }

    @MainActor
    func clearSyncMetadataForReset() {
        lastSyncDate = nil
        lastSyncErrorMessage = nil
        activeCloudKitEventIDs.removeAll()
        isSyncing = false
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

        container.viewContext.automaticallyMergesChangesFromParent = true
        // Property-level merge: local edits win; notes editor adds explicit save-time conflict handling.
        container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        // Keep viewContext unpinned so CloudKit imports remain visible and WAL checkpoints are never stalled.

        lastSyncDate = UserDefaults.standard.object(forKey: "lastSyncDate") as? Date

        performLoadPersistentStores()
        setupCloudKitMonitoring()
        checkInitialCloudKitStatus()
    }

    /// Safely retries loading persistent stores after an earlier failure (e.g., pre-first-unlock on iOS).
    @MainActor
    func reloadPersistentStores() {
        guard persistentStoreLoadFailed, !isReloadingPersistentStores else { return }
        if !container.persistentStoreCoordinator.persistentStores.isEmpty {
            persistentStoreLoadFailed = false
            lastStoreLoadErrorMessage = nil
            runPostStoreLoadSetupIfNeeded()
            return
        }
        isReloadingPersistentStores = true
        lastStoreLoadErrorMessage = nil
        performLoadPersistentStores()
    }

    private func performLoadPersistentStores() {
        container.loadPersistentStores { [weak self] _, error in
            guard let self = self else { return }
            if let error = error as NSError? {
                self.logger.error("Failed to load store: \(error.localizedDescription)")
                if error.domain == CKErrorDomain {
                    self.logger.error("CloudKit error details: \(error.userInfo)")
                }
                DispatchQueue.main.async {
                    self.persistentStoreLoadFailed = true
                    self.isReloadingPersistentStores = false
                    self.lastStoreLoadErrorMessage = error.localizedDescription
                }
                return
            }
            DispatchQueue.main.async {
                self.persistentStoreLoadFailed = false
                self.isReloadingPersistentStores = false
                self.lastStoreLoadErrorMessage = nil
                self.runPostStoreLoadSetupIfNeeded()
            }
        }
    }

    private func runPostStoreLoadSetupIfNeeded() {
        guard !didRunPostStoreLoadSetup else { return }
        didRunPostStoreLoadSetup = true

        ensureDailyJournalBooksConfiguredAfterPersistentStoreLoad()

        // Defer migrations ~2s so CloudKit schema init is not blocked.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.migrateWantToWatchItemsIfNeeded()
            self?.migrateInkSlateSchemaFixupsIfNeeded()
        }

        // Geocode coordinates for places saved before the map feature (rate-limited, background).
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            guard let self = self else { return }
            Task { @MainActor in
                PlaceGeocodingBackfill.run(container: self.container)
            }
        }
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
        if event.endDate == nil && event.error == nil {
            activeCloudKitEventIDs.insert(event.identifier)
        } else {
            activeCloudKitEventIDs.remove(event.identifier)
        }
        isSyncing = !activeCloudKitEventIDs.isEmpty

        if let error = event.error {
            logger.error("CloudKit \(String(describing: event.type)) error: \(error.localizedDescription)")
            if let nsError = error as NSError?, nsError.domain == CKErrorDomain {
                logger.error("CloudKit error details: \(nsError.userInfo)")
            }
            // Ignore transient CloudKit errors (offline, throttling, token refresh) for sync banner state,
            // while recursively inspecting partial failures for persistent issues.
            if Self.isPersistentCloudKitError(error) {
                syncStatus = .error
                lastSyncErrorMessage = Self.persistentCloudKitErrorMessage(for: error) ?? error.localizedDescription
            }
        } else if event.endDate != nil {
            // Do not set lastSyncDate or clear `.error` on `.setup` events; only actual `.import`/`.export` completions count.
            switch event.type {
            case .import, .export:
                lastSyncDate = event.endDate
                if syncStatus == .error {
                    syncStatus = .available
                }
                lastSyncErrorMessage = nil
                if event.type == .import {
                    migrateWantToWatchItemsIfNeeded()
                    migrateInkSlateSchemaFixupsIfNeeded()
                    scheduleDailyJournalEnsureAfterImport()
                }
            case .setup:
                break
            @unknown default:
                break
            }
        }
    }

    /// True for CloudKit errors that indicate a real, persistent sync problem worth surfacing to the user as `.error`.
    private static func isPersistentCloudKitError(_ error: Error) -> Bool {
        persistentCloudKitErrorMessage(for: error) != nil
    }

    /// Recursively unwraps `CKError.partialFailure` and underlying errors, returning a human-readable message
    /// when a persistent CloudKit error is found, or `nil` for transient/ignorable errors.
    private static func persistentCloudKitErrorMessage(for error: Error, depth: Int = 0) -> String? {
        guard depth < 6 else { return nil }
        let nsError = error as NSError
        if nsError.domain == CKErrorDomain, let code = CKError.Code(rawValue: nsError.code) {
            switch code {
            case .partialFailure:
                if let partialErrors = nsError.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error] {
                    for childError in partialErrors.values {
                        if let message = persistentCloudKitErrorMessage(for: childError, depth: depth + 1) {
                            return message
                        }
                    }
                }
                return nil
            case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited,
                 .zoneBusy, .batchRequestFailed, .changeTokenExpired,
                 .serverRecordChanged, .unknownItem, .operationCancelled:
                return nil
            case .quotaExceeded:
                return "Your iCloud storage is full. Free up space or upgrade your iCloud storage plan to resume syncing."
            case .limitExceeded:
                return "A record exceeded iCloud's size limit and could not be synced."
            case .invalidArguments:
                return "iCloud rejected a sync request due to an invalid record field or schema mismatch."
            case .permissionFailure:
                return "iCloud denied permission to sync InkSlate data. Try signing out of iCloud and signing back in."
            case .notAuthenticated:
                return "You are not signed in to iCloud. Sign in with your Apple Account to enable sync."
            case .accountTemporarilyUnavailable:
                return "Your iCloud account is temporarily unavailable. Check your Apple Account settings."
            case .badContainer, .missingEntitlement:
                return "The iCloud container is unavailable for this build."
            case .incompatibleVersion:
                return "Please update InkSlate to the latest version to continue syncing with iCloud."
            default:
                return nsError.localizedDescription
            }
        }

        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return persistentCloudKitErrorMessage(for: underlying, depth: depth + 1)
        }

        if nsError.domain == NSURLErrorDomain {
            return nil
        }

        return nsError.localizedDescription
    }

    private func handleRemoteChange() {
        NotificationCenter.default.post(name: .cloudKitDataRefreshed, object: nil)
        // Throttle daily-journal ensure to once per day on this path (launch/bookshelf/import still run it).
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
        let ckContainer = CKContainer(identifier: "iCloud.com.lucas.InkSlateNew")
        do {
            let status = try await ckContainer.accountStatus()
            let newStatus = CloudKitStatus.from(accountStatus: status)
            // Do not overwrite an active mirroring `.error` just because the account itself is `.available`.
            if newStatus == .available && self.syncStatus == .error {
                return
            }
            if self.syncStatus != newStatus {
                self.syncStatus = newStatus
            }
            if newStatus == .available {
                self.lastSyncErrorMessage = nil
            }
        } catch {
            logger.error("Failed to check status: \(error.localizedDescription)")
            self.syncStatus = .error
            self.lastSyncErrorMessage = Self.persistentCloudKitErrorMessage(for: error) ?? error.localizedDescription
        }
    }

    /// Resets any displayed sync error, re-verifies iCloud account status, and refreshes contexts.
    @MainActor
    func retryCloudKitSync() {
        lastSyncErrorMessage = nil
        if syncStatus == .error {
            syncStatus = .unknown
        }
        Task { @MainActor in
            await checkCloudKitStatus()
            refreshFromCloud()
            if container.viewContext.hasChanges {
                save()
            }
            retryPendingCloudAssetCleanups()
            NotificationCenter.default.post(name: .cloudKitDataRefreshed, object: nil)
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
        // Remember inline photo & attachment references now; the notes are gone after the save.
        let photoRecordNames = notes.flatMap { NotePhotoRefCollector.allRecordNames(content: $0.content, imageUrlsJSON: $0.imageUrls) }
        let attachmentRefs = Self.extractNoteAttachmentLocalRefs(from: notes)
        notes.forEach(context.delete)
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        NotePhotoCloudHydrator.discardLocalCopies(recordNames: photoRecordNames)
        CloudKitAssetService.discardCachedNoteAttachments(recordNames: attachmentRefs.recordNames)
        Self.discardPendingShareImportFiles(relativePaths: attachmentRefs.relativePaths)
        return ids
    }

    private static func extractNoteAttachmentLocalRefs(from notes: [Notes]) -> (recordNames: [String], relativePaths: [String]) {
        var recordNames: [String] = []
        var relativePaths: [String] = []
        for note in notes {
            guard let json = note.attachments,
                  let data = json.data(using: .utf8),
                  let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else {
                continue
            }
            for entry in entries {
                if let recordName = entry["recordName"], !recordName.isEmpty {
                    recordNames.append(recordName)
                }
                if let relativePath = entry["relativePath"], !relativePath.isEmpty {
                    relativePaths.append(relativePath)
                }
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
            var hadNonTransientError = false
            do {
                try await CloudKitAssetService.shared.deleteNotePhotosForNote(noteID: uid)
            } catch {
                succeeded = false
                if !Self.isTransientCleanupError(error) {
                    hadNonTransientError = true
                }
                logger.error("Photo cleanup failed for deleted note \(uid.uuidString): \(error.localizedDescription)")
            }
            do {
                try await CloudKitAssetService.shared.deleteNoteAttachmentsForNote(noteID: uid)
            } catch {
                succeeded = false
                if !Self.isTransientCleanupError(error) {
                    hadNonTransientError = true
                }
                logger.error("Attachment cleanup failed for deleted note \(uid.uuidString): \(error.localizedDescription)")
            }
            PendingAssetCleanupQueue.endRun(
                uid,
                succeeded: succeeded,
                isTransientFailure: !succeeded && !hadNonTransientError
            )
        }
    }

    private static func isTransientCleanupError(_ error: Error, depth: Int = 0) -> Bool {
        guard depth < 6 else { return false }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return true
        }
        if nsError.domain == CKErrorDomain, let code = CKError.Code(rawValue: nsError.code) {
            switch code {
            case .networkUnavailable, .networkFailure, .serviceUnavailable,
                 .requestRateLimited, .zoneBusy, .notAuthenticated,
                 .accountTemporarilyUnavailable, .operationCancelled:
                return true
            case .partialFailure:
                if let partial = nsError.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error],
                   !partial.isEmpty {
                    return partial.values.allSatisfy { isTransientCleanupError($0, depth: depth + 1) }
                }
                return true
            default:
                return false
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isTransientCleanupError(underlying, depth: depth + 1)
        }
        return false
    }

    func save() {
        let context = container.viewContext
        guard context.hasChanges else { return }

        for object in context.insertedObjects {
            object.ensureCloudKitMetadata()
        }
        for object in context.updatedObjects {
            object.stampModifiedDateIfContentChanged()
        }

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
            object.stampModifiedDateIfContentChanged()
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
        context.perform {
            context.refreshAllObjects()
        }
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

    /// Refreshes viewContext objects so changes imported by `NSPersistentCloudKitContainer`
    /// are immediately reflected without pinning a query generation or causing KVS ping-pong loops.
    private func performForceCloudKitSync() {
        let context = container.viewContext
        context.perform {
            context.refreshAllObjects()
        }
        NotificationCenter.default.post(name: .cloudKitDataRefreshed, object: nil)
    }

    func backgroundContext() -> NSManagedObjectContext {
        let context = container.newBackgroundContext()
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        context.automaticallyMergesChangesFromParent = true
        return context
    }

    /// After the store loads: sync daily flags when data is already present; if the store is empty, defer creation briefly so CloudKit can import first.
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

        // Wait longer on an empty store so CloudKit initial import has time to deliver existing books.
        let delay: TimeInterval = (deferEmptyStoreCreate && bookCount == 0) ? 4.0 : 0.0
        let item = DispatchWorkItem { [weak self] in
            self?.runDailyJournalEnsure()
        }
        dailyJournalEnsureWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func scheduleDailyJournalEnsureAfterImport() {
        dailyJournalEnsureWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.runDailyJournalEnsure()
        }
        dailyJournalEnsureWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func runDailyJournalEnsure() {
        // Prevent concurrent ensures from racing and creating duplicates.
        dailyJournalEnsureLock.lock()
        guard !isRunningDailyJournalEnsure else {
            dailyJournalEnsureLock.unlock()
            return
        }
        isRunningDailyJournalEnsure = true
        dailyJournalEnsureLock.unlock()

        let context = backgroundContext()
        let key = JournalDailyDefaults.bookIDUserDefaultsKey

        context.perform { [weak self] in
            guard let self = self else { return }
            defer {
                self.dailyJournalEnsureLock.lock()
                self.isRunningDailyJournalEnsure = false
                self.dailyJournalEnsureLock.unlock()
            }

            let fetchRequest: NSFetchRequest<JournalBook> = JournalBook.fetchRequest()
            fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \JournalBook.createdDate, ascending: true)]
            let books = (try? context.fetch(fetchRequest)) ?? []

            func isTitledDaily(_ book: JournalBook) -> Bool {
                book.title?.localizedCaseInsensitiveCompare("Daily Journal") == .orderedSame
            }

            // Actual system daily journals explicitly flagged with `isDailyJournal == true`.
            let flaggedDailyBooks = books.filter { $0.isDailyJournal }

            // Locally remembered daily book (covers a renamed daily book whose flag was clobbered by sync).
            let storedDailyBook: JournalBook? = {
                guard let stored = UserDefaults.standard.string(forKey: key),
                      let uuid = UUID(uuidString: stored) else { return nil }
                return books.first(where: { $0.id == uuid })
            }()

            var systemCandidates = flaggedDailyBooks
            if let storedDailyBook,
               !systemCandidates.contains(where: { $0.objectID == storedDailyBook.objectID }) {
                systemCandidates.append(storedDailyBook)
            }

            if !systemCandidates.isEmpty {
                // Deterministic winner (prefer flagged books, oldest createdDate, tie-broken by UUID)
                // so every synced device converges on the same book.
                let winnerPool = flaggedDailyBooks.isEmpty ? systemCandidates : flaggedDailyBooks
                let chosen = winnerPool.min { a, b in
                    let da = a.createdDate ?? .distantFuture
                    let db = b.createdDate ?? .distantFuture
                    if da != db { return da < db }
                    return (a.id?.uuidString ?? "") < (b.id?.uuidString ?? "")
                }!

                // Only deduplicate actual system daily journals (`isDailyJournal == true`).
                // Never delete user-created custom books that merely share the title "Daily Journal".
                var mergedEntries = false
                for dupe in flaggedDailyBooks where dupe.objectID != chosen.objectID {
                    if let entries = dupe.entries as? Set<JournalEntry> {
                        for entry in entries {
                            entry.book = chosen
                        }
                        mergedEntries = mergedEntries || !entries.isEmpty
                    }
                    context.delete(dupe)
                }

                for b in books where !b.isDeleted {
                    let shouldBeDaily = (b.objectID == chosen.objectID)
                    if b.isDailyJournal != shouldBeDaily {
                        b.isDailyJournal = shouldBeDaily
                        b.modifiedDate = Date()
                    }
                }

                if context.hasChanges {
                    do {
                        try context.save()
                    } catch {
                        self.logger.error("runDailyJournalEnsure: save failed: \(error.localizedDescription)")
                        return
                    }
                }
                if mergedEntries {
                    chosen.recomputeStreaks(in: context)
                }
                if let chosenID = chosen.id?.uuidString {
                    UserDefaults.standard.set(chosenID, forKey: key)
                }
                return
            }

            // Legacy migration: no book has `isDailyJournal == true` yet; if an unmarked book is titled
            // "Daily Journal", adopt the oldest one without deleting any user-created books.
            if let legacyChosen = books.filter({ isTitledDaily($0) }).min(by: { a, b in
                let da = a.createdDate ?? .distantFuture
                let db = b.createdDate ?? .distantFuture
                if da != db { return da < db }
                return (a.id?.uuidString ?? "") < (b.id?.uuidString ?? "")
            }) {
                legacyChosen.isDailyJournal = true
                legacyChosen.modifiedDate = Date()
                if context.hasChanges {
                    do {
                        try context.save()
                    } catch {
                        self.logger.error("runDailyJournalEnsure: legacy migration save failed: \(error.localizedDescription)")
                        return
                    }
                }
                if let chosenID = legacyChosen.id?.uuidString {
                    UserDefaults.standard.set(chosenID, forKey: key)
                }
                return
            }

            // No daily journal exists yet — create one.
            let j = JournalBook(context: context)
            j.title = "Daily Journal"
            j.color = "#2E7D32"
            j.id = UUID()
            j.createdDate = Date()
            j.modifiedDate = Date()
            j.isDailyJournal = true
            do {
                try context.save()
                if let id = j.id?.uuidString {
                    UserDefaults.standard.set(id, forKey: key)
                }
            } catch {
                self.logger.error("runDailyJournalEnsure: save failed for new daily journal: \(error.localizedDescription)")
            }
        }
    }

    private static let wantToWatchMigrationKey = "migration.wantToWatch.mediaCategory.v1"

    /// Migrate existing WantToWatchItem records to set mediaCategory based on isMovie.
    /// Runs once on a background context once items exist so subsequent launches skip scanning.
    private func migrateWantToWatchItemsIfNeeded() {
        if UserDefaults.standard.bool(forKey: Self.wantToWatchMigrationKey) {
            return
        }
        let context = backgroundContext()
        context.perform {
            let totalCount = (try? context.count(for: WantToWatchItem.fetchRequest())) ?? 0
            guard totalCount > 0 else { return }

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
                UserDefaults.standard.set(true, forKey: Self.wantToWatchMigrationKey)
            } catch {
                self.logger.error("Failed to migrate WantToWatchItem records: \(error.localizedDescription)")
            }
        }
    }

    private static let schemaFixupsVersion = 1
    private static let recipeFavoritesMigrationKey = "migration.schemaFixups.recipeFavorites.v1"

    private func migrateInkSlateSchemaFixupsIfNeeded() {
        let now = Date()
        guard !isRunningSchemaFixups, now.timeIntervalSince(lastSchemaFixupsRun) >= 5.0 else { return }
        isRunningSchemaFixups = true
        lastSchemaFixupsRun = now

        let legacyGuardKey = "migration.schemaFixups.version"
        let alreadyRanRecipeFavoriteBackfill =
            UserDefaults.standard.bool(forKey: Self.recipeFavoritesMigrationKey)
            || UserDefaults.standard.integer(forKey: legacyGuardKey) >= Self.schemaFixupsVersion

        let context = backgroundContext()
        context.perform { [weak self] in
            guard let self = self else { return }
            defer {
                DispatchQueue.main.async {
                    self.isRunningSchemaFixups = false
                }
            }
            do {
                // One-time Recipe favorite backfill (run only once recipes exist so a user's manual
                // unfavoriting is never overwritten by later imports, and fetch with a tight predicate).
                if !alreadyRanRecipeFavoriteBackfill {
                    let recipeCount = (try? context.count(for: Recipe.fetchRequest())) ?? 0
                    if recipeCount > 0 {
                        let favoriteThreshold: Int16 = 4
                        let recipeFetch: NSFetchRequest<Recipe> = Recipe.fetchRequest()
                        recipeFetch.predicate = NSPredicate(format: "isFavorite == NO AND rating >= %d", favoriteThreshold)
                        for recipe in try context.fetch(recipeFetch) {
                            recipe.isFavorite = true
                        }
                        UserDefaults.standard.set(true, forKey: Self.recipeFavoritesMigrationKey)
                    }
                }

                // Idempotent structural fixups with tight predicates so multi-batch CloudKit imports
                // are never locked out after an initial partial batch.
                let incomeName = "Monthly Income"
                let incomeFetch: NSFetchRequest<BudgetItem> = BudgetItem.fetchRequest()
                incomeFetch.predicate = NSPredicate(format: "name == %@ AND subcategory == nil AND isIncome == NO", incomeName)
                for item in try context.fetch(incomeFetch) {
                    item.isIncome = true
                }

                // Mind map: attach orphan nodes to their owning map for search (cycle-guarded).
                let orphanRequest: NSFetchRequest<MindMapNode> = MindMapNode.fetchRequest()
                orphanRequest.predicate = NSPredicate(format: "mindMap == nil")
                let orphanNodes = try context.fetch(orphanRequest)
                for node in orphanNodes {
                    var visited = Set<NSManagedObjectID>([node.objectID])
                    var walk: MindMapNode? = node.parent
                    var owning: MindMap?
                    while let cur = walk {
                        if let m = cur.mindMap {
                            owning = m
                            break
                        }
                        guard visited.insert(cur.objectID).inserted else { break }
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
            } catch {
                self.logger.error("migrateInkSlateSchemaFixupsIfNeeded failed: \(error.localizedDescription)")
            }
        }
    }

    func saveInBackground() {
        let context = container.viewContext
        context.perform {
            guard context.hasChanges else { return }
            for object in context.insertedObjects {
                object.ensureCloudKitMetadata()
            }
            for object in context.updatedObjects {
                object.stampModifiedDateIfContentChanged()
            }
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

    var accessibilityDescription: String {
        switch self {
        case .available: return "Synced with iCloud"
        case .noAccount: return "No iCloud account"
        case .temporarilyUnavailable: return "iCloud temporarily unavailable"
        case .restricted: return "iCloud account restricted"
        case .couldNotDetermine: return "Cannot determine iCloud status"
        case .unknown: return "Checking iCloud status"
        case .error: return "iCloud sync error"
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
/// Stored as `[noteUUID: failedAttempts]` in UserDefaults; entries are dropped only after
/// `maxAttempts` non-transient failures (offline / unauthenticated / throttling errors do not burn attempts).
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

    static func endRun(_ id: UUID, succeeded: Bool, isTransientFailure: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        running.remove(id)
        var items = load()
        if succeeded {
            items.removeValue(forKey: id.uuidString)
        } else if isTransientFailure {
            // Preserve the job without incrementing the failure counter when offline/throttled/signed out.
            if items[id.uuidString] == nil {
                items[id.uuidString] = 0
            }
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
