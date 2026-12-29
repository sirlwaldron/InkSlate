import Foundation
import CoreData
#if canImport(UIKit)
import UIKit
#endif

enum SharedImportManager {
    static let appGroupID = "group.com.lucas.InkSlateNew"
    private static let pendingPayloadDirectoryName = "pending-share-imports"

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

    static func importDroppedText(_ text: String, title: String? = nil, in context: NSManagedObjectContext) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        context.perform {
            let projectFetch = NSFetchRequest<FSProject>(entityName: "FSProject")
            projectFetch.fetchLimit = 1
            projectFetch.predicate = NSPredicate(format: "isDefault == YES")
            let defaultProject = (try? context.fetch(projectFetch))?.first

            let anyProjectFetch = NSFetchRequest<FSProject>(entityName: "FSProject")
            anyProjectFetch.fetchLimit = 1
            let fallbackProject = (try? context.fetch(anyProjectFetch))?.first

            let newNote = Notes(context: context)
            newNote.id = UUID()
            newNote.title = (title?.isEmpty == false) ? title! : "Imported"
            newNote.content = trimmed
            newNote.project = defaultProject ?? fallbackProject
            newNote.isMarkedDeleted = false
            newNote.createdDate = Date()
            newNote.modifiedDate = Date()
            let plain = MarkdownSerialization.plainText(from: trimmed)
            newNote.preview = String(plain.prefix(100))
            newNote.ensureCloudKitMetadata()
            do {
                try context.save()
                PersistenceController.shared.pingSyncToPeers()
            } catch {
                // Don't leave an unsaved note behind to be saved with a later, unrelated change.
                context.delete(newNote)
            }
        }
    }

    static func importDroppedFileURL(_ url: URL, in context: NSManagedObjectContext) {
        guard url.isFileURL else { return }
        if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
            importDroppedText(text, title: url.deletingPathExtension().lastPathComponent, in: context)
            return
        }
        if let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8), !text.isEmpty {
            importDroppedText(text, title: url.deletingPathExtension().lastPathComponent, in: context)
        }
    }

    static func importPendingPayload(in context: NSManagedObjectContext) {
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else {
            return
        }

        // Attachments whose upload failed earlier (offline, iCloud unavailable) are retried here.
        retryPendingAttachmentUploads(containerURL: containerURL, in: context)

        let pendingDir = containerURL.appendingPathComponent(pendingPayloadDirectoryName, isDirectory: true)
        
        // Backwards compatibility for the old single file
        let legacyPayloadURL = containerURL.appendingPathComponent("pending-share-import.json", isDirectory: false)
        var fileURLs: [URL] = []
        if FileManager.default.fileExists(atPath: legacyPayloadURL.path) {
            fileURLs.append(legacyPayloadURL)
        }
        
        if let contents = try? FileManager.default.contentsOfDirectory(at: pendingDir, includingPropertiesForKeys: nil) {
            fileURLs.append(contentsOf: contents.filter { $0.pathExtension == "json" })
        }
        
        guard !fileURLs.isEmpty else { return }

        context.perform {
            let decoder = JSONDecoder()
            var lastImportedNoteID: NSManagedObjectID?
            for payloadURL in fileURLs {
                guard let data = try? Data(contentsOf: payloadURL) else { continue }
                
                let payloadV2 = try? decoder.decode(PayloadV2.self, from: data)
                let payloadV1 = payloadV2 == nil ? (try? decoder.decode(Payload.self, from: data)) : nil
                guard payloadV2 != nil || payloadV1 != nil else { continue }

            let projectFetch = NSFetchRequest<FSProject>(entityName: "FSProject")
            projectFetch.fetchLimit = 1
            projectFetch.predicate = NSPredicate(format: "isDefault == YES")
            let defaultProject = (try? context.fetch(projectFetch))?.first

            let anyProjectFetch = NSFetchRequest<FSProject>(entityName: "FSProject")
            anyProjectFetch.fetchLimit = 1
            let fallbackProject = (try? context.fetch(anyProjectFetch))?.first

            let newNote = Notes(context: context)
            newNote.id = UUID()
            
            let title: String? = {
                if let v2 = payloadV2 { return v2.title }
                return payloadV1?.title
            }()
            let createdAt: Date = {
                if let v2 = payloadV2 { return v2.createdAt }
                return payloadV1?.createdAt ?? Date()
            }()
            
            newNote.title = (title?.isEmpty == false) ? title! : "Imported"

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
                        // Rich body archived by the share extension: store it in the
                        // editor's native attributed format so formatting survives.
                        var handled = false
                        if let relativePath = item.relativePath {
                            let fileURL = containerURL.appendingPathComponent(relativePath, isDirectory: false)
                            if let data = try? Data(contentsOf: fileURL),
                               let attributed = (try? NSKeyedUnarchiver.unarchivedObject(
                                   ofClasses: MarkdownSerialization.allowedUnarchiveClasses,
                                   from: data
                               )) as? NSAttributedString,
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
            newNote.project = defaultProject ?? fallbackProject
            newNote.isMarkedDeleted = false
            newNote.createdDate = createdAt
            newNote.modifiedDate = Date()

            if !attachmentMetas.isEmpty, let json = try? JSONSerialization.data(withJSONObject: attachmentMetas, options: []) {
                newNote.attachments = String(data: json, encoding: .utf8)
            }
            
            let plain = MarkdownSerialization.plainText(from: newNote.content ?? "")
            newNote.preview = String(plain.prefix(100))

            var didSave = false
            do {
                if context.hasChanges {
                    for object in context.insertedObjects {
                        object.ensureCloudKitMetadata()
                    }
                    try context.save()
                }
                PersistenceController.shared.pingSyncToPeers()
                didSave = true
            } catch {
                didSave = false
                // Drop the unsaved note. Otherwise it stays inserted, the payload file is retried on the
                // next import, and both copies get saved together (duplicate notes).
                context.delete(newNote)
            }
            if didSave {
                    try? FileManager.default.removeItem(at: payloadURL)
                    for fileURL in richArchiveFileURLs {
                        try? FileManager.default.removeItem(at: fileURL)
                    }
                    lastImportedNoteID = newNote.objectID
                    
                    // Upload any share-import attachments to CloudKit so they sync across devices.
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

            // Bring the user straight to the note they just shared.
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

    /// Re-attempts uploads for share-import attachments that are still only stored in the app group
    /// (their note entry has a `relativePath` but no `recordName`). Without this, an image shared while
    /// offline was never attached to the note and its file stayed in the app group forever.
    static func retryPendingAttachmentUploads(containerURL: URL, in context: NSManagedObjectContext) {
        context.perform {
            let request = NSFetchRequest<Notes>(entityName: "Notes")
            request.predicate = NSPredicate(format: "attachments CONTAINS %@", "relativePath")
            request.sortDescriptors = [NSSortDescriptor(keyPath: \Notes.modifiedDate, ascending: false)]
            guard let notes = try? context.fetch(request) else { return }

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

    static func uploadShareImportAttachments(
        containerURL: URL,
        noteObjectID: NSManagedObjectID,
        noteID: UUID,
        items: [(attachmentID: UUID, relativePath: String, filename: String, uti: String?, kind: String)]
    ) async {
// Upload using CloudKit; update Core Data afterwards on a background context.
        var uploaded: [[String: String]] = []

        // Skip attachments another upload (first attempt or a retry) is already handling.
        let items = items.filter { claimUpload($0.attachmentID) }
        defer { items.forEach { releaseUpload($0.attachmentID) } }
        
        for item in items {
            let sourceURL = containerURL.appendingPathComponent(item.relativePath, isDirectory: false)
            guard FileManager.default.fileExists(atPath: sourceURL.path) else { continue }
            
            var uploadURL = sourceURL
            var uploadFilename = item.filename
            var tempUploadURLToDelete: URL?
            
            #if canImport(UIKit)
            if item.kind == "image" {
                let maxBytes = 5 * 1024 * 1024
                if let img = UIImage(contentsOfFile: sourceURL.path),
                   let jpeg = img.inkSlateJPEGDataFitting(maxBytes: maxBytes) {
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString)
                        .appendingPathExtension("jpg")
                    do {
                        try jpeg.write(to: tmp, options: .atomic)
                        uploadURL = tmp
                        tempUploadURLToDelete = tmp
                        uploadFilename = uploadFilename.isEmpty ? "Image.jpg" : uploadFilename
                        if (uploadFilename as NSString).pathExtension.isEmpty {
                            uploadFilename += ".jpg"
                        }
                    } catch {
                    }
                }
            }
            #endif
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
                uploaded.append(meta)
                
                if let tmp = tempUploadURLToDelete {
                    try? FileManager.default.removeItem(at: tmp)
                }
                try? FileManager.default.removeItem(at: sourceURL)
            } catch {
                if let tmp = tempUploadURLToDelete {
                    try? FileManager.default.removeItem(at: tmp)
                }
                continue
            }
        }
        
        guard !uploaded.isEmpty else { return }
        
        let ctx = PersistenceController.shared.backgroundContext()
        await ctx.perform {
            guard let note = try? ctx.existingObject(with: noteObjectID) as? Notes else { return }
            
            var merged: [[String: String]] = []
            if let existing = note.attachments,
               let data = existing.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] {
                merged.append(contentsOf: arr)
            }
            // Replace the pending entry (local path only) with the uploaded one instead of appending, so
            // a note doesn't keep a stale "pending" entry that would be retried forever.
            for entry in uploaded {
                if let id = entry["attachmentID"],
                   let index = merged.firstIndex(where: { $0["attachmentID"] == id }) {
                    merged[index] = entry
                } else {
                    merged.append(entry)
                }
            }
            
            if let data = try? JSONSerialization.data(withJSONObject: merged, options: []),
               let s = String(data: data, encoding: .utf8) {
                note.attachments = s
                note.modifiedDate = Date()
                if ctx.hasChanges {
                    for object in ctx.insertedObjects {
                        object.ensureCloudKitMetadata()
                    }
                    try? ctx.save()
                }
            }
        }
    }
}

