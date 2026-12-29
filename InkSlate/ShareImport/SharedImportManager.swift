import Foundation
import CoreData
import os
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum SharedImportManager {
    static let appGroupID = "group.com.lucas.InkSlateNew"
    private static let pendingPayloadDirectoryName = "pending-share-imports"
    private static let maxDroppedTextFileBytes = 10 * 1024 * 1024
    private static let log = Logger(subsystem: "com.lucas.InkSlateNew", category: "SharedImport")

    struct Payload: Codable {
        var title: String?
        var content: String
        var createdAt: Date
    }

    struct AttachmentItem: Codable {
        enum Kind: String, Codable {
            case text
            case url
            case file
            case image
            case rich
        }

        var kind: Kind
        var text: String?
        var relativePath: String?
        var filename: String?
        var uti: String?
    }

    struct PayloadV2: Codable {
        var title: String?
        var createdAt: Date
        var items: [AttachmentItem]
    }

    static func handleIncomingURL(_ url: URL, in context: NSManagedObjectContext) {
        guard url.scheme == "inksln" else { return }
        guard url.host == "import" else { return }
        importPendingPayload(in: context)
    }

    static func importDroppedText(
        _ text: String,
        title: String? = nil,
        projectObjectID: NSManagedObjectID? = nil,
        in context: NSManagedObjectContext
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let bgContext = makeBackgroundContext(from: context)
        bgContext.perform {
            let targetProject: FSProject? = {
                guard let projectObjectID,
                      let project = try? bgContext.existingObject(with: projectObjectID) as? FSProject,
                      !project.isDeleted else {
                    return nil
                }
                return project
            }()

            let newNote = Notes(context: bgContext)
            newNote.id = UUID()
            let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            newNote.title = (trimmedTitle?.isEmpty == false) ? trimmedTitle! : "Imported"
            newNote.content = trimmed
            newNote.project = targetProject
            newNote.isMarkedDeleted = false
            newNote.createdDate = Date()
            newNote.modifiedDate = Date()
            let plain = MarkdownSerialization.plainText(from: trimmed)
            newNote.preview = String(plain.prefix(100))
            newNote.ensureCloudKitMetadata()
            do {
                try bgContext.save()
                PersistenceController.shared.pingSyncToPeers()
            } catch {
                bgContext.rollback()
                log.error("Failed to save dropped text note: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    static func importDroppedFileURL(
        _ url: URL,
        projectObjectID: NSManagedObjectID? = nil,
        in context: NSManagedObjectContext
    ) {
        guard url.isFileURL else { return }
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        if let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]) {
            if values.isRegularFile == false { return }
            if let size = values.fileSize, size > maxDroppedTextFileBytes {
                log.warning("Skipping dropped file exceeding size cap: \(url.lastPathComponent, privacy: .public)")
                return
            }
        }

        let title = url.deletingPathExtension().lastPathComponent
        if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
            importDroppedText(text, title: title, projectObjectID: projectObjectID, in: context)
            return
        }
        if let data = try? Data(contentsOf: url),
           data.count <= maxDroppedTextFileBytes,
           let text = String(data: data, encoding: .utf8),
           !text.isEmpty {
            importDroppedText(text, title: title, projectObjectID: projectObjectID, in: context)
        }
    }

    static func importPendingPayload(in context: NSManagedObjectContext) {
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else {
            return
        }

        // Attachments whose upload failed earlier (offline, iCloud unavailable) are retried here.
        retryPendingAttachmentUploads(containerURL: containerURL, in: context)

        let bgContext = makeBackgroundContext(from: context)
        bgContext.perform {
            let fileURLs = pendingPayloadURLsSortedByCreation(in: containerURL)
            guard !fileURLs.isEmpty else { return }

            let decoder = JSONDecoder()
            var lastImportedNoteID: NSManagedObjectID?

            let projectFetch = NSFetchRequest<FSProject>(entityName: "FSProject")
            projectFetch.fetchLimit = 1
            projectFetch.predicate = NSPredicate(format: "isDefault == YES")
            let defaultProject = (try? bgContext.fetch(projectFetch))?.first

            for payloadURL in fileURLs {
                guard let data = coordinatedReadData(at: payloadURL) else { continue }

                if data.isEmpty {
                    log.warning("Removing empty share-import payload: \(payloadURL.lastPathComponent, privacy: .public)")
                    coordinatedRemoveItem(at: payloadURL)
                    continue
                }

                let payloadV2 = try? decoder.decode(PayloadV2.self, from: data)
                let payloadV1 = payloadV2 == nil ? (try? decoder.decode(Payload.self, from: data)) : nil
                guard payloadV2 != nil || payloadV1 != nil else {
                    log.error("Removing corrupted undecodable share-import payload: \(payloadURL.lastPathComponent, privacy: .public)")
                    coordinatedRemoveItem(at: payloadURL)
                    continue
                }

                let newNote = Notes(context: bgContext)
                newNote.id = UUID()

                let rawTitle: String? = {
                    if let v2 = payloadV2 { return v2.title }
                    return payloadV1?.title
                }()
                let trimmedTitle = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                let createdAt: Date = {
                    if let v2 = payloadV2 { return v2.createdAt }
                    return payloadV1?.createdAt ?? Date()
                }()

                newNote.title = (trimmedTitle?.isEmpty == false) ? trimmedTitle! : "Imported"

                var contentParts: [String] = []
                var richAttributed: NSMutableAttributedString?
                var richArchiveFileURLs: [URL] = []
                var attachmentMetas: [[String: String]] = []
                var attachmentFileCandidates: [(attachmentID: UUID, relativePath: String, filename: String, uti: String?, kind: String)] = []

                if let v2 = payloadV2 {
                    for item in v2.items {
                        switch item.kind {
                        case .text:
                            if let text = item.text, !text.isEmpty {
                                contentParts.append(text)
                            }
                        case .rich:
                            // Rich body archived by the share extension with NSSecureCoding
                            // and portable font keys so it unarchives cleanly on iOS and macOS.
                            var handled = false
                            if let relativePath = item.relativePath {
                                let fileURL = containerURL.appendingPathComponent(relativePath, isDirectory: false)
                                if let archiveData = coordinatedReadData(at: fileURL),
                                   let attributed = unarchiveRichAttributedString(from: archiveData),
                                   attributed.length > 0 {
                                    if let existingRich = richAttributed {
                                        existingRich.append(NSAttributedString(string: "\n\n"))
                                        existingRich.append(attributed)
                                    } else {
                                        richAttributed = NSMutableAttributedString(attributedString: attributed)
                                    }
                                    richArchiveFileURLs.append(fileURL)
                                    handled = true
                                }
                            }
                            if !handled, let text = item.text, !text.isEmpty {
                                contentParts.append(text)
                            }
                        case .url:
                            if let url = item.text, !url.isEmpty {
                                contentParts.append(url)
                            }
                        case .image, .file:
                            if let relativePath = item.relativePath {
                                let filename = item.filename ?? "Attachment"
                                let attachmentID = UUID()
                                contentParts.append("[Attachment: \(filename)]")
                                var meta: [String: String] = [
                                    "relativePath": relativePath,
                                    "filename": filename,
                                    "attachmentID": attachmentID.uuidString
                                ]
                                if let uti = item.uti { meta["uti"] = uti }
                                meta["kind"] = item.kind.rawValue
                                attachmentMetas.append(meta)
                                attachmentFileCandidates.append(
                                    (attachmentID: attachmentID, relativePath: relativePath, filename: filename, uti: item.uti, kind: item.kind.rawValue)
                                )
                            }
                        }
                    }
                } else if let v1 = payloadV1 {
                    contentParts.append(v1.content)
                }

                if let combinedRich = richAttributed {
                    if !contentParts.isEmpty {
                        let suffixText = "\n\n" + contentParts.joined(separator: "\n\n")
                        let suffixAttrs: [NSAttributedString.Key: Any] = [
                            .font: EditorTheme.baseFont,
                            .foregroundColor: EditorTheme.textColor
                        ]
                        combinedRich.append(NSAttributedString(string: suffixText, attributes: suffixAttrs))
                    }
                    newNote.content = MarkdownSerialization.serialize(combinedRich)
                } else {
                    newNote.content = contentParts.joined(separator: "\n\n")
                }

                // Target the user's explicit default folder if set, otherwise "All Notes" (nil).
                newNote.project = defaultProject
                newNote.isMarkedDeleted = false
                newNote.createdDate = createdAt
                newNote.modifiedDate = Date()

                if !attachmentMetas.isEmpty,
                   let json = try? JSONSerialization.data(withJSONObject: attachmentMetas, options: []) {
                    newNote.attachments = String(data: json, encoding: .utf8)
                }

                let plain = MarkdownSerialization.plainText(from: newNote.content ?? "")
                newNote.preview = String(plain.prefix(100))

                var didSave = false
                do {
                    if bgContext.hasChanges {
                        for object in bgContext.insertedObjects {
                            object.ensureCloudKitMetadata()
                        }
                        try bgContext.save()
                    }
                    PersistenceController.shared.pingSyncToPeers()
                    didSave = true
                } catch {
                    didSave = false
                    bgContext.rollback()
                    log.error("Failed to save share-imported note: \(error.localizedDescription, privacy: .public)")
                }

                if didSave {
                    coordinatedRemoveItem(at: payloadURL)
                    for fileURL in richArchiveFileURLs {
                        coordinatedRemoveItem(at: fileURL)
                    }
                    lastImportedNoteID = newNote.objectID

                    if let noteID = newNote.id, !attachmentFileCandidates.isEmpty {
                        let noteObjectID = newNote.objectID
                        Task {
                            await uploadShareImportAttachments(
                                containerURL: containerURL,
                                noteObjectID: noteObjectID,
                                noteID: noteID,
                                items: attachmentFileCandidates
                            )
                        }
                    }
                }
            }

            if let noteID = lastImportedNoteID {
                Task { @MainActor in
                    SharedStateManager.shared.requestOpenMenu(.notes)
                    SharedStateManager.shared.pendingOpenNoteID = noteID
                }
            }
        }
    }
}

private extension SharedImportManager {
    static let uploadClaimLock = NSLock()
    static var uploadsInFlight = Set<UUID>()

    static func makeBackgroundContext(from context: NSManagedObjectContext) -> NSManagedObjectContext {
        if let coordinator = context.persistentStoreCoordinator {
            let bg = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            bg.persistentStoreCoordinator = coordinator
            bg.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
            bg.automaticallyMergesChangesFromParent = true
            return bg
        }
        return PersistenceController.shared.backgroundContext()
    }

    static func claimUpload(_ id: UUID) -> Bool {
        uploadClaimLock.lock()
        defer { uploadClaimLock.unlock() }
        return uploadsInFlight.insert(id).inserted
    }

    static func releaseUpload(_ id: UUID) {
        uploadClaimLock.lock()
        uploadsInFlight.remove(id)
        uploadClaimLock.unlock()
    }

    static func unarchiveRichAttributedString(from data: Data) -> NSAttributedString? {
        if let attributed = (try? NSKeyedUnarchiver.unarchivedObject(
            ofClasses: MarkdownSerialization.allowedUnarchiveClasses,
            from: data
        )) as? NSAttributedString {
            return attributed
        }
        return nil
    }

    static func pendingPayloadURLsSortedByCreation(in containerURL: URL) -> [URL] {
        let pendingDir = containerURL.appendingPathComponent(pendingPayloadDirectoryName, isDirectory: true)
        let legacyPayloadURL = containerURL.appendingPathComponent("pending-share-import.json", isDirectory: false)
        var discovered: [(url: URL, date: Date)] = []

        if FileManager.default.fileExists(atPath: legacyPayloadURL.path) {
            let date = creationOrModDate(of: legacyPayloadURL)
            discovered.append((legacyPayloadURL, date))
        }

        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        var dirEntries: [URL] = []
        coordinator.coordinate(readingItemAt: pendingDir, options: [], error: &coordError) { url in
            if let contents = try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) {
                dirEntries = contents.filter { $0.pathExtension.lowercased() == "json" }
            }
        }
        for url in dirEntries {
            discovered.append((url, creationOrModDate(of: url)))
        }

        return discovered
            .sorted { $0.date < $1.date }
            .map(\.url)
    }

    static func creationOrModDate(of url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate ?? .distantPast
    }

    static func coordinatedReadData(at fileURL: URL) -> Data? {
        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        var result: Data?
        coordinator.coordinate(readingItemAt: fileURL, options: [], error: &coordError) { url in
            result = try? Data(contentsOf: url)
        }
        return result
    }

    static func coordinatedRemoveItem(at fileURL: URL) {
        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        coordinator.coordinate(writingItemAt: fileURL, options: .forDeleting, error: &coordError) { url in
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Re-attempts uploads for share-import attachments that are still only stored in the app group
    /// (their note entry has a `relativePath` but no `recordName` and isn't permanently marked `tooLarge`).
    static func retryPendingAttachmentUploads(containerURL: URL, in context: NSManagedObjectContext) {
        let bgContext = makeBackgroundContext(from: context)
        bgContext.perform {
            let request = NSFetchRequest<Notes>(entityName: "Notes")
            request.predicate = NSPredicate(format: "attachments CONTAINS %@ AND isMarkedDeleted == NO", "relativePath")
            request.sortDescriptors = [NSSortDescriptor(keyPath: \Notes.modifiedDate, ascending: false)]
            request.fetchBatchSize = 50
            guard let notes = try? bgContext.fetch(request) else { return }

            let maxUploadsPerPass = 20
            var launchedCount = 0

            for note in notes {
                guard launchedCount < maxUploadsPerPass else { break }
                guard let noteID = note.id,
                      let json = note.attachments,
                      let data = json.data(using: .utf8),
                      let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else { continue }

                var candidates: [(attachmentID: UUID, relativePath: String, filename: String, uti: String?, kind: String)] = []
                for entry in entries {
                    guard entry["recordName"] == nil,
                          entry["uploadError"] != "tooLarge",
                          let relativePath = entry["relativePath"],
                          let idString = entry["attachmentID"],
                          let attachmentID = UUID(uuidString: idString) else { continue }
                    let fileURL = containerURL.appendingPathComponent(relativePath, isDirectory: false)
                    guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
                    candidates.append((
                        attachmentID: attachmentID,
                        relativePath: relativePath,
                        filename: entry["filename"] ?? "Attachment",
                        uti: entry["uti"],
                        kind: entry["kind"] ?? "file"
                    ))
                }
                guard !candidates.isEmpty else { continue }

                launchedCount += 1
                let noteObjectID = note.objectID
                Task {
                    await uploadShareImportAttachments(
                        containerURL: containerURL,
                        noteObjectID: noteObjectID,
                        noteID: noteID,
                        items: candidates
                    )
                }
            }
        }
    }

    static func prepareDownscaledImageTempFileIfNeeded(sourceURL: URL, filename: String) -> (uploadURL: URL, uploadFilename: String, tempURL: URL?) {
        let maxBytes = 5 * 1024 * 1024
        let image: PlatformImage? = inkSlateDownsampledImage(at: sourceURL, maxPixelSize: 3600) ?? {
            #if canImport(UIKit)
            return UIImage(contentsOfFile: sourceURL.path)
            #elseif canImport(AppKit)
            return NSImage(contentsOf: sourceURL)
            #else
            return nil
            #endif
        }()

        guard let image, let jpeg = image.inkSlateJPEGDataFitting(maxBytes: maxBytes) else {
            return (sourceURL, filename, nil)
        }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("jpg")
        do {
            try jpeg.write(to: tmp, options: .atomic)
            var adjustedName = filename.isEmpty ? "Image.jpg" : filename
            if (adjustedName as NSString).pathExtension.isEmpty {
                adjustedName += ".jpg"
            }
            return (tmp, adjustedName, tmp)
        } catch {
            return (sourceURL, filename, nil)
        }
    }

    static func uploadShareImportAttachments(
        containerURL: URL,
        noteObjectID: NSManagedObjectID,
        noteID: UUID,
        items: [(attachmentID: UUID, relativePath: String, filename: String, uti: String?, kind: String)]
    ) async {
        // Skip attachments another upload (first attempt or a retry) is already handling.
        let claimedItems = items.filter { claimUpload($0.attachmentID) }
        defer { claimedItems.forEach { releaseUpload($0.attachmentID) } }
        guard !claimedItems.isEmpty else { return }

        var uploaded: [(meta: [String: String], sourceURL: URL)] = []
        var tooLargeIDs = Set<String>()

        for item in claimedItems {
            let sourceURL = containerURL.appendingPathComponent(item.relativePath, isDirectory: false)
            guard FileManager.default.fileExists(atPath: sourceURL.path) else { continue }

            var uploadURL = sourceURL
            var uploadFilename = item.filename
            var tempUploadURLToDelete: URL?

            if item.kind == "image" {
                let prepared = prepareDownscaledImageTempFileIfNeeded(sourceURL: sourceURL, filename: item.filename)
                uploadURL = prepared.uploadURL
                uploadFilename = prepared.uploadFilename
                tempUploadURLToDelete = prepared.tempURL
            }

            defer {
                if let tmp = tempUploadURLToDelete {
                    try? FileManager.default.removeItem(at: tmp)
                }
            }

            do {
                let rk = try await CloudKitAssetService.shared.uploadNoteAttachment(
                    fileURL: uploadURL,
                    noteID: noteID,
                    attachmentID: item.attachmentID,
                    filename: uploadFilename,
                    uti: item.uti,
                    kind: item.kind
                )
                var meta: [String: String] = [
                    "recordName": rk,
                    "filename": uploadFilename,
                    "attachmentID": item.attachmentID.uuidString,
                    "kind": item.kind
                ]
                if let uti = item.uti { meta["uti"] = uti }
                // Do NOT delete sourceURL yet — persist recordName to Core Data FIRST.
                uploaded.append((meta: meta, sourceURL: sourceURL))
            } catch CloudKitAssetError.fileTooLarge {
                // Keep the local App Group copy openable, and stop retrying on every foreground pass.
                tooLargeIDs.insert(item.attachmentID.uuidString)
            } catch {
                continue
            }
        }

        guard !uploaded.isEmpty || !tooLargeIDs.isEmpty else { return }

        let ctx = PersistenceController.shared.backgroundContext()
        let savedSuccessfully: Bool = await ctx.perform {
            guard let note = try? ctx.existingObject(with: noteObjectID) as? Notes, !note.isDeleted else {
                return false
            }

            var merged: [[String: String]] = []
            if let existing = note.attachments,
               let data = existing.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] {
                merged.append(contentsOf: arr)
            }

            // Replace pending local-only entries with uploaded CloudKit entries.
            for item in uploaded {
                let entry = item.meta
                if let id = entry["attachmentID"],
                   let index = merged.firstIndex(where: { $0["attachmentID"] == id }) {
                    merged[index] = entry
                } else {
                    merged.append(entry)
                }
            }

            // Mark >20 MB attachments so they stay locally accessible without infinite retry loops.
            for tooLargeID in tooLargeIDs {
                if let index = merged.firstIndex(where: { $0["attachmentID"] == tooLargeID }) {
                    merged[index]["uploadError"] = "tooLarge"
                }
            }

            guard let data = try? JSONSerialization.data(withJSONObject: merged, options: []),
                  let s = String(data: data, encoding: .utf8) else {
                return false
            }

            note.attachments = s
            note.modifiedDate = Date()
            if ctx.hasChanges {
                for object in ctx.insertedObjects {
                    object.ensureCloudKitMetadata()
                }
                do {
                    try ctx.save()
                    return true
                } catch {
                    ctx.rollback()
                    log.error("Failed to persist uploaded attachment metadata: \(error.localizedDescription, privacy: .public)")
                    return false
                }
            }
            return true
        }

        // Only remove local App Group copies AFTER Core Data has durably saved the CloudKit record names.
        if savedSuccessfully {
            for item in uploaded {
                coordinatedRemoveItem(at: item.sourceURL)
            }
        }
    }
}
