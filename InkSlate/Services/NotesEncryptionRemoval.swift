import CoreData
import os

/// Removes legacy note encryption flags and safely preserves any remaining legacy ciphertext
/// without blocking later CloudKit imports or racing concurrent startup callers.
enum NotesEncryptionRemoval {
    private static let encPrefix = "⟪ENC⟫"
    private static let enc2Prefix = "⟪ENC2⟫"
    private static let log = Logger(subsystem: "com.lucas.InkSlateNew", category: "NotesEncryptionRemoval")

    private static let stateLock = NSLock()
    private static var isMigrating = false
    private static var didClearLegacyDefaults = false
    private static var lastScheduledRun: Date = .distantPast

    /// Stable sentinel prefix shared with earlier recovery headers so already-migrated notes
    /// (including notes synced from older app builds) are never double-wrapped.
    private static let recoverySentinelPrefix = "Note locking was removed from InkSlate."
    private static let recoveryDivider = "——— Original encrypted data ———"

    private static let recoveryHeader = """
    Note locking was removed from InkSlate. This note was previously encrypted and could not be decrypted automatically.

    To recover the original text, restore from an iCloud or device backup created before note locking was removed. The original encrypted payload is preserved verbatim below the divider.

    ——— Original encrypted data ———

    """

    /// Schedules an off-main-thread migration pass (safe to call from UI lifecycle or CloudKit import events).
    static func scheduleMigrationIfNeeded() {
        stateLock.lock()
        let now = Date()
        if isMigrating || now.timeIntervalSince(lastScheduledRun) < 2.0 {
            stateLock.unlock()
            return
        }
        lastScheduledRun = now
        stateLock.unlock()

        let bg = PersistenceController.shared.backgroundContext()
        bg.perform {
            migrateIfNeeded(in: bg)
        }
    }

    static func migrateIfNeeded(in context: NSManagedObjectContext) {
        stateLock.lock()
        guard !isMigrating else {
            stateLock.unlock()
            return
        }
        isMigrating = true
        let shouldClearDefaults = !didClearLegacyDefaults
        didClearLegacyDefaults = true
        stateLock.unlock()

        defer {
            stateLock.lock()
            isMigrating = false
            stateLock.unlock()
        }

        if shouldClearDefaults {
            UserDefaults.standard.removeObject(forKey: "inkslate.encryption.failedAttempts")
            UserDefaults.standard.removeObject(forKey: "inkslate.encryption.lockoutUntil")
        }

        context.performAndWait {
            let request = NSFetchRequest<Notes>(entityName: "Notes")
            request.predicate = NSPredicate(
                format: "isEncrypted == YES OR content BEGINSWITH %@ OR content BEGINSWITH %@",
                encPrefix,
                enc2Prefix
            )
            request.fetchBatchSize = 50
            request.includesPropertyValues = true

            do {
                let candidates = try context.fetch(request)
                guard !candidates.isEmpty else { return }

                var changed = 0
                for note in candidates {
                    autoreleasepool {
                        guard needsMigration(note) else { return }
                        applyRemoval(to: note)
                        changed += 1
                    }
                }
                if context.hasChanges {
                    try context.save()
                }
                if changed > 0 {
                    log.info("Cleared legacy encryption state from \(changed) note(s)")
                }
            } catch {
                log.error("Encryption removal migration failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func hasLegacyCiphertextPrefix(_ content: String) -> Bool {
        content.hasPrefix(encPrefix) || content.hasPrefix(enc2Prefix)
    }

    private static func isAlreadyRecovered(_ content: String) -> Bool {
        content.hasPrefix(recoveryHeader)
            || (content.hasPrefix(recoverySentinelPrefix) && content.contains(recoveryDivider))
    }

    private static func needsMigration(_ note: Notes) -> Bool {
        if note.isEncrypted { return true }
        let content = note.content ?? ""
        if isAlreadyRecovered(content) { return false }
        return hasLegacyCiphertextPrefix(content)
    }

    /// Clears `isEncrypted` and preserves any legacy ciphertext verbatim under a clear explanation
    /// without ever double-wrapping already-migrated notes or mutating normal notes.
    private static func applyRemoval(to note: Notes) {
        let content = note.content ?? ""
        let alreadyRecovered = isAlreadyRecovered(content)
        let hasCiphertext = !alreadyRecovered && hasLegacyCiphertextPrefix(content)

        note.isEncrypted = false
        note.containerType = "none"

        if alreadyRecovered {
            if (note.preview ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                note.preview = String(recoverySentinelPrefix.prefix(100))
            }
        } else if hasCiphertext {
            note.content = recoveryHeader + content
            note.preview = String(recoverySentinelPrefix.prefix(100))
        } else if !content.isEmpty {
            let plain = MarkdownSerialization.searchablePlainText(from: content)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            note.preview = plain.isEmpty ? nil : String(plain.prefix(100))
        } else {
            note.preview = nil
        }
        note.modifiedDate = Date()
    }
}
