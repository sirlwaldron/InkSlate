import CloudKit
import Foundation
#if canImport(UIKit)
import UIKit
#endif
import os.log

// MARK: - Dedicated zones for large binary CK assets (places, notes)

private actor PrivatePhotoZoneGate {
    private var ensuredZoneNames = Set<String>()

    func reset() {
        ensuredZoneNames.removeAll()
    }

    func invalidate(zoneName: String) {
        ensuredZoneNames.remove(zoneName)
    }

    func ensureExists(database: CKDatabase, zoneName: String, logger: Logger) async throws {
        if ensuredZoneNames.contains(zoneName) { return }
        let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
        do {
            _ = try await database.recordZone(for: zoneID)
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            let zone = CKRecordZone(zoneName: zoneName)
            do {
                try await Self.saveRecordZones(database: database, zonesToSave: [zone])
            } catch {
                do {
                    _ = try await database.recordZone(for: zoneID)
                } catch {
                    logger.error("CloudKit: failed to create or verify zone \(zoneName): \(error.localizedDescription)")
                    throw error
                }
            }
        }
        ensuredZoneNames.insert(zoneName)
    }

    private static func saveRecordZones(database: CKDatabase, zonesToSave: [CKRecordZone]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let operation = CKModifyRecordZonesOperation(recordZonesToSave: zonesToSave, recordZoneIDsToDelete: nil)
            operation.modifyRecordZonesResultBlock = { result in
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
            database.add(operation)
        }
    }
}

private final class LockedArray<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []

    func append(_ element: Element) {
        lock.lock()
        storage.append(element)
        lock.unlock()
    }

    var elements: [Element] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Manages CloudKit assets for Place photos, Recipe photos, inline Note photos, and Note attachments.
final class CloudKitAssetService {
    static let shared = CloudKitAssetService()

    private let container: CKContainer
    private let logger = Logger(subsystem: "com.lucas.InkSlateNew", category: "CloudKitAssets")
    private let zoneGate = PrivatePhotoZoneGate()
    private var accountChangeToken: NSObjectProtocol?

    private static let placePhotosZoneName = "InkSlatePlacePhotos"

    private var placePhotosZoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: Self.placePhotosZoneName, ownerName: CKCurrentUserDefaultName)
    }

    private static let notePhotosZoneName = "InkSlateNotePhotos"

    private var notePhotosZoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: Self.notePhotosZoneName, ownerName: CKCurrentUserDefaultName)
    }

    private static let noteAttachmentsZoneName = "InkSlateNoteAttachments"

    private var noteAttachmentsZoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: Self.noteAttachmentsZoneName, ownerName: CKCurrentUserDefaultName)
    }

    private static let recipePhotosZoneName = "InkSlateRecipePhotos"

    private var recipePhotosZoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: Self.recipePhotosZoneName, ownerName: CKCurrentUserDefaultName)
    }

    private init() {
        container = CKContainer(identifier: "iCloud.com.lucas.InkSlateNew")
        accountChangeToken = NotificationCenter.default.addObserver(
            forName: .CKAccountChanged,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.zoneGate.reset() }
        }
    }

    deinit {
        if let accountChangeToken {
            NotificationCenter.default.removeObserver(accountChangeToken)
        }
    }

    // MARK: - Retry & Error Unwrapping Helpers

    private static func isOnlyAcceptableErrors(
        _ error: Error,
        acceptable: Set<CKError.Code>,
        depth: Int = 0
    ) -> Bool {
        guard depth < 6 else { return false }
        guard let ckError = error as? CKError else { return false }
        if acceptable.contains(ckError.code) {
            return true
        }
        if ckError.code == .partialFailure,
           let partial = ckError.partialErrorsByItemID,
           !partial.isEmpty {
            return partial.values.allSatisfy {
                isOnlyAcceptableErrors($0, acceptable: acceptable, depth: depth + 1)
            }
        }
        return false
    }

    private static func containsQuotaExceeded(_ error: Error, depth: Int = 0) -> Bool {
        guard depth < 6 else { return false }
        guard let ckError = error as? CKError else { return false }
        if ckError.code == .quotaExceeded {
            return true
        }
        if ckError.code == .partialFailure, let partial = ckError.partialErrorsByItemID {
            return partial.values.contains { containsQuotaExceeded($0, depth: depth + 1) }
        }
        return false
    }

    private static func retryDelaySeconds(for error: Error, attempt: Int, depth: Int = 0) -> Double? {
        guard depth < 6 else { return nil }
        guard let ckError = error as? CKError else { return nil }
        switch ckError.code {
        case .requestRateLimited, .serviceUnavailable, .zoneBusy, .serverRecordChanged:
            if let retryAfter = ckError.retryAfterSeconds, retryAfter.isFinite, retryAfter > 0 {
                return min(max(retryAfter, 0.25), 30.0)
            }
            return min(0.5 * pow(2.0, Double(max(0, attempt - 1))), 8.0)
        case .partialFailure:
            guard let partial = ckError.partialErrorsByItemID, !partial.isEmpty else { return nil }
            var maxDelay: Double?
            for child in partial.values {
                if let childDelay = retryDelaySeconds(for: child, attempt: attempt, depth: depth + 1) {
                    maxDelay = max(maxDelay ?? 0, childDelay)
                }
            }
            return maxDelay
        default:
            return nil
        }
    }

    /// Bounded retry (up to 3 attempts) honoring `CKError.retryAfterSeconds` for rate limiting,
    /// transient availability, zone busy, and server record conflicts, plus friendly quota error mapping.
    private func withCloudKitRetry<T>(
        maxAttempts: Int = 3,
        operation: () async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await operation()
            } catch {
                if Self.containsQuotaExceeded(error) {
                    throw CloudKitAssetError.quotaExceeded
                }
                attempt += 1
                guard attempt < maxAttempts,
                      let delay = Self.retryDelaySeconds(for: error, attempt: attempt) else {
                    throw error
                }
                logger.warning("CloudKit retry \(attempt + 1)/\(maxAttempts) in \(String(format: "%.2f", delay))s after error: \(error.localizedDescription)")
                let nanos = UInt64(delay * 1_000_000_000)
                try await Task.sleep(nanoseconds: nanos)
            }
        }
    }

    /// Runs a CloudKit operation against `zoneName`, recreating the zone and retrying once if
    /// CloudKit reports `.zoneNotFound` or `.userDeletedZone`, with bounded transient retries.
    private func withZoneRetry<T>(
        zoneName: String,
        operation: () async throws -> T
    ) async throws -> T {
        let database = container.privateCloudDatabase
        return try await withCloudKitRetry {
            try await zoneGate.ensureExists(database: database, zoneName: zoneName, logger: logger)
            do {
                return try await operation()
            } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
                logger.warning("CloudKit zone \(zoneName) missing (\(error.code.rawValue)); recreating and retrying once")
                await zoneGate.invalidate(zoneName: zoneName)
                try await zoneGate.ensureExists(database: database, zoneName: zoneName, logger: logger)
                return try await operation()
            }
        }
    }

    private func writeTemporaryFile(data: Data, fileExtension: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension(fileExtension)
                do {
                    try data.write(to: url)
                    continuation.resume(returning: url)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func encodeImageToTemporaryJPEG(_ image: PlatformImage, maxSize: Int) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let imageData = image.inkSlateJPEGDataFitting(maxBytes: maxSize) else {
                    continuation.resume(throwing: CloudKitAssetError.imageTooLarge)
                    return
                }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension("jpg")
                do {
                    try imageData.write(to: url)
                    continuation.resume(returning: url)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Place photos

    /// Uploads an image to CloudKit as an asset and returns the record name.
    func uploadPhoto(_ image: PlatformImage, for placeID: UUID) async throws -> String {
        let tempURL = try await encodeImageToTemporaryJPEG(image, maxSize: 5 * 1024 * 1024)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            let database = container.privateCloudDatabase
            // Unique record name per upload so replaced photos invalidate caches across devices.
            let recordName = "PlacePhoto-\(placeID.uuidString)-\(UUID().uuidString.prefix(8))"
            let recordID = CKRecord.ID(recordName: recordName, zoneID: placePhotosZoneID)

            _ = try await withZoneRetry(zoneName: Self.placePhotosZoneName) {
                let record = try await fetchOrCreateRecord(
                    database: database,
                    recordID: recordID,
                    recordType: "PlacePhoto"
                )
                record["photo"] = CKAsset(fileURL: tempURL)
                record["placeID"] = placeID.uuidString
                return try await database.save(record)
            }

            return recordName
        } catch {
            logger.error("Failed to upload photo: \(error.localizedDescription)")
            throw error
        }
    }

    /// Downloads raw photo bytes from CloudKit so callers can persist them without lossy re-encoding.
    func downloadPhotoData(recordName: String) async throws -> Data? {
        let database = container.privateCloudDatabase

        do {
            return try await withZoneRetry(zoneName: Self.placePhotosZoneName) {
                let dedicatedID = CKRecord.ID(recordName: recordName, zoneID: placePhotosZoneID)
                do {
                    let record = try await database.record(for: dedicatedID)
                    return try assetDataFromRecord(record)
                } catch let err as CKError where err.code == .unknownItem {
                    let legacyID = CKRecord.ID(recordName: recordName)
                    let record = try await database.record(for: legacyID)
                    return try assetDataFromRecord(record)
                }
            }
        } catch {
            logger.error("Failed to download photo: \(error.localizedDescription)")
            throw error
        }
    }

    /// Downloads an image from CloudKit using the stored record name.
    func downloadPhoto(recordName: String) async throws -> PlatformImage? {
        guard let data = try await downloadPhotoData(recordName: recordName) else { return nil }
        guard let image = platformImage(from: data) else {
            throw CloudKitAssetError.imageLoadFailed
        }
        return image
    }

    /// Deletes a photo from CloudKit.
    func deletePhoto(recordName: String) async throws {
        let database = container.privateCloudDatabase

        do {
            try await withZoneRetry(zoneName: Self.placePhotosZoneName) {
                let dedicatedID = CKRecord.ID(recordName: recordName, zoneID: placePhotosZoneID)
                do {
                    try await database.deleteRecord(withID: dedicatedID)
                    return
                } catch let err as CKError where err.code == .unknownItem {
                    let legacyID = CKRecord.ID(recordName: recordName)
                    do {
                        try await database.deleteRecord(withID: legacyID)
                    } catch let legacyErr as CKError where legacyErr.code == .unknownItem {
                    } catch let legacyFailure {
                        throw legacyFailure
                    }
                    return
                }
            }
        } catch {
            logger.error("Failed to delete photo: \(error.localizedDescription)")
            throw error
        }
    }

    /// Deletes all PlacePhoto records from CloudKit (for factory reset) by removing the dedicated custom zone.
    func deleteAllPlacePhotos() async throws {
        try await deleteZone(zoneName: Self.placePhotosZoneName)
    }

    // MARK: - Recipe photos

    /// Uploads a recipe cover image to CloudKit; returns the record name (`RecipePhoto-{recipeID}-{suffix}`).
    func uploadRecipePhoto(_ image: PlatformImage, for recipeID: UUID) async throws -> String {
        let tempURL = try await encodeImageToTemporaryJPEG(image, maxSize: 5 * 1024 * 1024)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            let database = container.privateCloudDatabase
            // Unique record name per upload so replaced cover photos invalidate caches across devices.
            let recordName = "RecipePhoto-\(recipeID.uuidString)-\(UUID().uuidString.prefix(8))"
            let recordID = CKRecord.ID(recordName: recordName, zoneID: recipePhotosZoneID)

            try await withZoneRetry(zoneName: Self.recipePhotosZoneName) {
                let record = try await fetchOrCreateRecord(
                    database: database,
                    recordID: recordID,
                    recordType: "RecipePhoto"
                )
                record["photo"] = CKAsset(fileURL: tempURL)
                record["recipeID"] = recipeID.uuidString
                _ = try await database.save(record)
            }
            return recordName
        } catch {
            logger.error("Failed to upload recipe photo: \(error.localizedDescription)")
            throw error
        }
    }

    /// Downloads raw recipe cover photo bytes from CloudKit without lossy re-encoding.
    func downloadRecipePhotoData(recordName: String) async throws -> Data? {
        let database = container.privateCloudDatabase
        do {
            return try await withZoneRetry(zoneName: Self.recipePhotosZoneName) {
                let dedicatedID = CKRecord.ID(recordName: recordName, zoneID: recipePhotosZoneID)
                do {
                    let record = try await database.record(for: dedicatedID)
                    return try assetDataFromRecord(record)
                } catch let err as CKError where err.code == .unknownItem {
                    let legacyID = CKRecord.ID(recordName: recordName)
                    let record = try await database.record(for: legacyID)
                    return try assetDataFromRecord(record)
                }
            }
        } catch {
            logger.error("Failed to download recipe photo: \(error.localizedDescription)")
            throw error
        }
    }

    /// Downloads a recipe cover image from CloudKit using the stored record name.
    func downloadRecipePhoto(recordName: String) async throws -> PlatformImage? {
        guard let data = try await downloadRecipePhotoData(recordName: recordName) else { return nil }
        guard let image = platformImage(from: data) else {
            throw CloudKitAssetError.imageLoadFailed
        }
        return image
    }

    /// Deletes a recipe cover photo from CloudKit.
    func deleteRecipePhoto(recordName: String) async throws {
        let database = container.privateCloudDatabase
        do {
            try await withZoneRetry(zoneName: Self.recipePhotosZoneName) {
                let dedicatedID = CKRecord.ID(recordName: recordName, zoneID: recipePhotosZoneID)
                do {
                    try await database.deleteRecord(withID: dedicatedID)
                    return
                } catch let err as CKError where err.code == .unknownItem {
                    let legacyID = CKRecord.ID(recordName: recordName)
                    do {
                        try await database.deleteRecord(withID: legacyID)
                    } catch let legacyErr as CKError where legacyErr.code == .unknownItem {
                    } catch let legacyFailure {
                        throw legacyFailure
                    }
                    return
                }
            }
        } catch {
            logger.error("Failed to delete recipe photo: \(error.localizedDescription)")
            throw error
        }
    }

    /// Deletes all RecipePhoto records from CloudKit (factory reset).
    func deleteAllRecipePhotos() async throws {
        try await deleteZone(zoneName: Self.recipePhotosZoneName)
    }

    private func deleteZone(zoneName: String) async throws {
        let database = container.privateCloudDatabase
        let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
        do {
            try await withCloudKitRetry {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let operation = CKModifyRecordZonesOperation(recordZonesToSave: nil, recordZoneIDsToDelete: [zoneID])
                    operation.modifyRecordZonesResultBlock = { result in
                        switch result {
                        case .success:
                            continuation.resume()
                        case .failure(let error):
                            continuation.resume(throwing: error)
                        }
                    }
                    database.add(operation)
                }
            }
        } catch where Self.isOnlyAcceptableErrors(error, acceptable: [.zoneNotFound, .userDeletedZone]) {
            // Zone is already absent (directly or inside a CKError.partialFailure).
        } catch {
            logger.error("Failed to delete zone \(zoneName): \(error.localizedDescription)")
            throw error
        }
        await zoneGate.invalidate(zoneName: zoneName)
    }

    /// Deletes all CloudKit photo & attachment assets across dedicated custom zones and legacy default zone.
    func deleteAllCloudAssetsForFactoryReset() async throws {
        var failures: [String] = []
        do {
            try await deleteAllPlacePhotos()
        } catch {
            failures.append("place photos: \(error.localizedDescription)")
        }
        do {
            try await deleteAllRecipePhotos()
        } catch {
            failures.append("recipe photos: \(error.localizedDescription)")
        }
        do {
            try await deleteAllNotePhotos()
        } catch {
            failures.append("note photos: \(error.localizedDescription)")
        }
        do {
            try await deleteAllNoteAttachments()
        } catch {
            failures.append("note attachments: \(error.localizedDescription)")
        }

        // Purge any legacy default-zone asset records created prior to dedicated custom zones.
        let legacyRecordTypes: [(recordType: String, indexedField: String, label: String)] = [
            ("PlacePhoto", "placeID", "legacy place photos"),
            ("RecipePhoto", "recipeID", "legacy recipe photos"),
            ("NotePhoto", "noteID", "legacy note photos"),
            ("NoteAttachment", "noteID", "legacy note attachments")
        ]
        for entry in legacyRecordTypes {
            do {
                try await deleteAllLegacyDefaultZoneRecords(
                    recordType: entry.recordType,
                    indexedField: entry.indexedField
                )
            } catch {
                failures.append("\(entry.label): \(error.localizedDescription)")
            }
        }

        if !failures.isEmpty {
            throw NSError(
                domain: "InkSlate.CloudKitAssets",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: failures.joined(separator: "; ")]
            )
        }
    }

    // MARK: - Note inline photos

    /// Uploads a JPEG for an inline note image; returns the CloudKit record name (`NotePhoto-{uuid}`).
    func uploadNotePhoto(_ image: PlatformImage, noteID: UUID, attachmentID: UUID) async throws -> String {
        let imageData: Data = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let data = image.inkSlateJPEGDataFitting(maxBytes: 5 * 1024 * 1024) else {
                    continuation.resume(throwing: CloudKitAssetError.imageTooLarge)
                    return
                }
                continuation.resume(returning: data)
            }
        }
        return try await uploadNotePhoto(jpegData: imageData, noteID: noteID, attachmentID: attachmentID)
    }

    /// Uploads already-encoded JPEG bytes (avoids re-encoding a photo that was just normalized).
    func uploadNotePhoto(jpegData imageData: Data, noteID: UUID, attachmentID: UUID) async throws -> String {
        guard imageData.count <= 5 * 1024 * 1024 else { throw CloudKitAssetError.imageTooLarge }
        let tempURL = try await writeTemporaryFile(data: imageData, fileExtension: "jpg")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let recordName = "NotePhoto-\(attachmentID.uuidString)"

        do {
            let database = container.privateCloudDatabase
            let recordID = CKRecord.ID(recordName: recordName, zoneID: notePhotosZoneID)

            try await withZoneRetry(zoneName: Self.notePhotosZoneName) {
                let record = try await fetchOrCreateRecord(
                    database: database,
                    recordID: recordID,
                    recordType: "NotePhoto"
                )
                record["photo"] = CKAsset(fileURL: tempURL)
                record["noteID"] = noteID.uuidString
                _ = try await database.save(record)
            }
            return recordName
        } catch {
            logger.error("Failed to upload note photo: \(error.localizedDescription)")
            throw error
        }
    }

    /// Downloads raw inline note photo bytes from CloudKit without lossy re-encoding.
    func downloadNotePhotoData(recordName: String) async throws -> Data? {
        let database = container.privateCloudDatabase
        do {
            return try await withZoneRetry(zoneName: Self.notePhotosZoneName) {
                let dedicatedID = CKRecord.ID(recordName: recordName, zoneID: notePhotosZoneID)
                do {
                    let record = try await database.record(for: dedicatedID)
                    return try assetDataFromRecord(record)
                } catch let err as CKError where err.code == .unknownItem {
                    let legacyID = CKRecord.ID(recordName: recordName)
                    let record = try await database.record(for: legacyID)
                    return try assetDataFromRecord(record)
                }
            }
        } catch {
            logger.error("Failed to download note photo: \(error.localizedDescription)")
            throw error
        }
    }

    func downloadNotePhoto(recordName: String) async throws -> PlatformImage? {
        guard let data = try await downloadNotePhotoData(recordName: recordName) else { return nil }
        guard let image = platformImage(from: data) else {
            throw CloudKitAssetError.imageLoadFailed
        }
        return image
    }

    func deleteNotePhoto(recordName: String) async throws {
        let database = container.privateCloudDatabase
        do {
            try await withZoneRetry(zoneName: Self.notePhotosZoneName) {
                let dedicatedID = CKRecord.ID(recordName: recordName, zoneID: notePhotosZoneID)
                do {
                    try await database.deleteRecord(withID: dedicatedID)
                    return
                } catch let err as CKError where err.code == .unknownItem {
                    let legacyID = CKRecord.ID(recordName: recordName)
                    do {
                        try await database.deleteRecord(withID: legacyID)
                    } catch let legacyErr as CKError where legacyErr.code == .unknownItem {
                    } catch let legacyFailure {
                        throw legacyFailure
                    }
                    return
                }
            }
        } catch {
            logger.error("Failed to delete note photo: \(error.localizedDescription)")
            throw error
        }
    }

    func deleteNotePhotosForNote(noteID: UUID) async throws {
        let predicate = NSPredicate(format: "noteID == %@", noteID.uuidString as NSString)
        do {
            try await withZoneRetry(zoneName: Self.notePhotosZoneName) {
                try await queryAndDeleteRecords(
                    recordType: "NotePhoto",
                    predicate: predicate,
                    zoneID: notePhotosZoneID
                )
            }
        } catch let error as CKError where error.code == .unknownItem {
            // Record type does not yet exist in a fresh iCloud schema.
        }

        // Also purge any legacy default-zone NotePhoto records for this note.
        do {
            try await withCloudKitRetry {
                try await queryAndDeleteRecords(
                    recordType: "NotePhoto",
                    predicate: predicate,
                    zoneID: CKRecordZone.default().zoneID
                )
            }
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            // Nothing in legacy default zone.
        }
    }

    /// Deletes all `NotePhoto` records (factory reset) by removing the dedicated custom zone.
    func deleteAllNotePhotos() async throws {
        try await deleteZone(zoneName: Self.notePhotosZoneName)
    }

    // MARK: - Note attachments (share import)

    /// Uploads a file as a CloudKit asset tied to a note; returns the record name (`NoteAttachment-{uuid}`).
    func uploadNoteAttachment(
        fileURL: URL,
        noteID: UUID,
        attachmentID: UUID,
        filename: String,
        uti: String?,
        kind: String
    ) async throws -> String {
        let maxSize = 20 * 1024 * 1024
        // Fail closed: require readable file size metadata before uploading.
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile != false, let fileSize = values.fileSize else {
            throw CloudKitAssetError.fileReadFailed
        }
        guard fileSize <= maxSize else {
            throw CloudKitAssetError.fileTooLarge
        }

        let recordName = "NoteAttachment-\(attachmentID.uuidString)"
        let database = container.privateCloudDatabase
        let recordID = CKRecord.ID(recordName: recordName, zoneID: noteAttachmentsZoneID)

        try await withZoneRetry(zoneName: Self.noteAttachmentsZoneName) {
            // Reuse an existing record: if an earlier upload succeeded but the note was never updated, saving
            // a brand-new CKRecord with the same ID fails with serverRecordChanged on every retry.
            let record = try await fetchOrCreateRecord(database: database, recordID: recordID, recordType: "NoteAttachment")
            record["file"] = CKAsset(fileURL: fileURL)
            record["noteID"] = noteID.uuidString
            record["filename"] = filename
            record["uti"] = uti
            record["kind"] = kind
            _ = try await database.save(record)
        }
        return recordName
    }

    static func noteAttachmentsCacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("InkSlateNoteAttachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func sanitizedAttachmentFilename(_ filename: String) -> String {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastComponent = URL(fileURLWithPath: trimmed).lastPathComponent
        let cleaned = lastComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "..", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == "_" {
            return "Attachment"
        }
        return cleaned
    }

    static func cachedNoteAttachmentURL(recordName: String, filename: String) -> URL {
        let safeRecordDir = sanitizedAttachmentFilename(recordName)
        let safeName = sanitizedAttachmentFilename(filename)
        let dir = noteAttachmentsCacheDirectory().appendingPathComponent(safeRecordDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(safeName, isDirectory: false)
    }

    /// Removes locally cached attachment files for the given CloudKit record names.
    static func discardCachedNoteAttachments(recordNames: [String]) {
        guard !recordNames.isEmpty else { return }
        let baseDir = noteAttachmentsCacheDirectory()
        let fm = FileManager.default
        for recordName in Set(recordNames) {
            let safeRecordDir = sanitizedAttachmentFilename(recordName)
            let dir = baseDir.appendingPathComponent(safeRecordDir, isDirectory: true)
            if fm.fileExists(atPath: dir.path) {
                try? fm.removeItem(at: dir)
            }
        }
    }

    private static func persistDownloadedAttachment(from assetURL: URL, recordName: String, filename: String) -> URL? {
        let dest = cachedNoteAttachmentURL(recordName: recordName, filename: filename)
        let fm = FileManager.default
        let tempURL = dest.deletingLastPathComponent()
            .appendingPathComponent(".tmp-\(UUID().uuidString)-\(dest.lastPathComponent)", isDirectory: false)
        do {
            try fm.copyItem(at: assetURL, to: tempURL)
            if fm.fileExists(atPath: dest.path) {
                let replaced = try fm.replaceItemAt(dest, withItemAt: tempURL, backupItemName: nil, options: [])
                return replaced ?? dest
            } else {
                do {
                    try fm.moveItem(at: tempURL, to: dest)
                    return dest
                } catch let moveError as NSError where moveError.domain == NSCocoaErrorDomain && moveError.code == NSFileWriteFileExistsError {
                    let replaced = try fm.replaceItemAt(dest, withItemAt: tempURL, backupItemName: nil, options: [])
                    return replaced ?? dest
                }
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            return nil
        }
    }

    /// Downloads a previously uploaded note attachment and copies it into durable on-device storage.
    func downloadNoteAttachment(recordName: String) async throws -> URL? {
        let database = container.privateCloudDatabase
        let record: CKRecord = try await withZoneRetry(zoneName: Self.noteAttachmentsZoneName) {
            let dedicatedID = CKRecord.ID(recordName: recordName, zoneID: noteAttachmentsZoneID)
            do {
                return try await database.record(for: dedicatedID)
            } catch let err as CKError where err.code == .unknownItem {
                let legacyID = CKRecord.ID(recordName: recordName)
                return try await database.record(for: legacyID)
            }
        }
        guard let assetURL = (record["file"] as? CKAsset)?.fileURL else { return nil }
        let filename = (record["filename"] as? String) ?? "Attachment"
        return Self.persistDownloadedAttachment(from: assetURL, recordName: recordName, filename: filename)
    }

    func deleteNoteAttachment(recordName: String) async throws {
        let database = container.privateCloudDatabase
        try await withZoneRetry(zoneName: Self.noteAttachmentsZoneName) {
            let dedicatedID = CKRecord.ID(recordName: recordName, zoneID: noteAttachmentsZoneID)
            do {
                try await database.deleteRecord(withID: dedicatedID)
                return
            } catch let err as CKError where err.code == .unknownItem {
                let legacyID = CKRecord.ID(recordName: recordName)
                do {
                    try await database.deleteRecord(withID: legacyID)
                } catch let legacyErr as CKError where legacyErr.code == .unknownItem {
                } catch let legacyFailure {
                    throw legacyFailure
                }
            }
        }
    }

    func deleteNoteAttachmentsForNote(noteID: UUID) async throws {
        let predicate = NSPredicate(format: "noteID == %@", noteID.uuidString as NSString)
        do {
            try await withZoneRetry(zoneName: Self.noteAttachmentsZoneName) {
                try await queryAndDeleteRecords(
                    recordType: "NoteAttachment",
                    predicate: predicate,
                    zoneID: noteAttachmentsZoneID
                )
            }
        } catch let error as CKError where error.code == .unknownItem {
            // Record type does not yet exist in a fresh iCloud schema.
        }

        // Also purge any legacy default-zone NoteAttachment records for this note.
        do {
            try await withCloudKitRetry {
                try await queryAndDeleteRecords(
                    recordType: "NoteAttachment",
                    predicate: predicate,
                    zoneID: CKRecordZone.default().zoneID
                )
            }
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            // Nothing in legacy default zone.
        }
    }

    /// Deletes all `NoteAttachment` records (factory reset) by removing the dedicated custom zone.
    func deleteAllNoteAttachments() async throws {
        try await deleteZone(zoneName: Self.noteAttachmentsZoneName)
    }

    // MARK: - Shared Query & Batch Delete Helpers

    private func deleteAllLegacyDefaultZoneRecords(recordType: String, indexedField: String) async throws {
        let defaultZoneID = CKRecordZone.default().zoneID
        let indexedPredicate = NSPredicate(format: "%K >= %@", indexedField, "")
        do {
            try await withCloudKitRetry {
                try await queryAndDeleteRecords(
                    recordType: recordType,
                    predicate: indexedPredicate,
                    zoneID: defaultZoneID
                )
            }
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            return
        } catch let error as CKError where error.code == .invalidArguments {
            // Fallback in case the indexed field wasn't marked sortable in an older schema.
            do {
                try await withCloudKitRetry {
                    try await queryAndDeleteRecords(
                        recordType: recordType,
                        predicate: NSPredicate(value: true),
                        zoneID: defaultZoneID
                    )
                }
            } catch let fallbackError as CKError where fallbackError.code == .unknownItem
                || fallbackError.code == .invalidArguments
                || fallbackError.code == .zoneNotFound {
                return
            }
        }
    }

    private func queryAndDeleteRecords(
        recordType: String,
        predicate: NSPredicate,
        zoneID: CKRecordZone.ID
    ) async throws {
        let database = container.privateCloudDatabase
        let query = CKQuery(recordType: recordType, predicate: predicate)
        let recordIDsBox = LockedArray<CKRecord.ID>()
        var cursor: CKQueryOperation.Cursor?
        repeat {
            let operation: CKQueryOperation
            if let cursor {
                operation = CKQueryOperation(cursor: cursor)
            } else {
                operation = CKQueryOperation(query: query)
                operation.zoneID = zoneID
            }
            // Only record IDs are needed; without this CloudKit downloads every asset just to delete it.
            operation.desiredKeys = []
            operation.resultsLimit = 200
            let nextCursor: CKQueryOperation.Cursor? = try await withCheckedThrowingContinuation { continuation in
                operation.recordMatchedBlock = { _, result in
                    if case .success(let record) = result {
                        recordIDsBox.append(record.recordID)
                    }
                }
                operation.queryResultBlock = { result in
                    switch result {
                    case .success(let newCursor):
                        continuation.resume(returning: newCursor)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
                database.add(operation)
            }
            cursor = nextCursor
        } while cursor != nil

        let recordIDs = recordIDsBox.elements
        guard !recordIDs.isEmpty else { return }
        let batchSize = 200
        for batchStart in stride(from: 0, to: recordIDs.count, by: batchSize) {
            let batch = Array(recordIDs[batchStart..<min(batchStart + batchSize, recordIDs.count)])
            try await deleteRecords(database: database, recordIDs: batch)
        }
    }

    private func deleteRecords(database: CKDatabase, recordIDs: [CKRecord.ID]) async throws {
        do {
            try await withCloudKitRetry {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let operation = CKModifyRecordsOperation(recordsToSave: nil, recordIDsToDelete: recordIDs)
                    operation.isAtomic = false
                    operation.modifyRecordsResultBlock = { result in
                        switch result {
                        case .success:
                            continuation.resume()
                        case .failure(let error):
                            continuation.resume(throwing: error)
                        }
                    }
                    database.add(operation)
                }
            }
        } catch where Self.isOnlyAcceptableErrors(error, acceptable: [.unknownItem]) {
            // Every failed record in the batch (including inside CKError.partialFailure) was already deleted.
        }
    }

    private func assetDataFromRecord(_ record: CKRecord) throws -> Data {
        guard let photoAsset = record["photo"] as? CKAsset,
              let fileURL = photoAsset.fileURL,
              let imageData = try? Data(contentsOf: fileURL),
              !imageData.isEmpty else {
            throw CloudKitAssetError.imageLoadFailed
        }
        return imageData
    }

    /// Fetches an existing record for update, or creates a new one when missing.
    private func fetchOrCreateRecord(
        database: CKDatabase,
        recordID: CKRecord.ID,
        recordType: String
    ) async throws -> CKRecord {
        do {
            return try await database.record(for: recordID)
        } catch let error as CKError where error.code == .unknownItem {
            return CKRecord(recordType: recordType, recordID: recordID)
        }
    }
}

enum CloudKitAssetError: LocalizedError {
    case imageConversionFailed
    case imageTooLarge
    case imageLoadFailed
    case fileTooLarge
    case fileReadFailed
    case quotaExceeded

    var errorDescription: String? {
        switch self {
        case .imageConversionFailed:
            return "Failed to convert image to data"
        case .imageTooLarge:
            return "Image is too large (maximum 5MB)"
        case .imageLoadFailed:
            return "Failed to load image from CloudKit"
        case .fileTooLarge:
            return "File is too large (maximum 20MB)"
        case .fileReadFailed:
            return "Could not read attachment file size"
        case .quotaExceeded:
            return "Your iCloud storage is full. Free up iCloud storage or upgrade your plan to upload photos and attachments."
        }
    }
}
