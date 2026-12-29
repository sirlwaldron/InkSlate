#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif
import CoreData
import Darwin
import Foundation
import os

private let recipeImageStoreLog = Logger(subsystem: "com.lucas.InkSlateNew", category: "RecipeImageStore")

enum RecipeImageStoreError: LocalizedError {
    case invalidData
    case diskSpaceUnavailable
    case saveFailed(Error)
    case invalidURL
    case networkError(Error)
    
    var errorDescription: String? {
        switch self {
        case .invalidData:
            return "Invalid image data"
        case .diskSpaceUnavailable:
            return "Not enough disk space available"
        case .saveFailed(let error):
            return "Failed to save image: \(error.localizedDescription)"
        case .invalidURL:
            return "Invalid image URL"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        }
    }
}

final class RecipeImageStore {
    private static let folderName = "RecipeImages"
    private static let maxRemoteResponseBytes = 10 * 1024 * 1024
    private static let remoteRequestTimeout: TimeInterval = 10
    private static let orphanMinimumAgeSeconds: TimeInterval = 7 * 24 * 60 * 60

    private static let cacheKeyLock = NSLock()
    private static var cacheKeysByPath: [String: Set<String>] = [:]
    private static let backupExclusionLock = NSLock()
    private static var didMarkBackupExclusion = false

    @MainActor private static var isMigratingPhotos = false

    private static let imageCache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.totalCostLimit = 60 * 1024 * 1024
        cache.countLimit = 80
        #if canImport(UIKit)
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { _ in
            clearCache()
        }
        #endif
        return cache
    }()
    
    // MARK: - Save Image
    
    static func saveImage(data: Data, for recipeID: UUID, replacing existingPath: String?) throws -> String {
        guard !data.isEmpty else {
            throw RecipeImageStoreError.invalidData
        }
        
        let requiredSpace = Int64(data.count * 2)
        if let availableSpace = try? availableDiskSpace(), availableSpace < requiredSpace {
            throw RecipeImageStoreError.diskSpaceUnavailable
        }
        
        let directoryURL = try imagesDirectoryURL()
        
        let uniqueToken = UUID().uuidString.prefix(8)
        let fileName = "\(recipeID.uuidString)-\(uniqueToken).jpg"
        guard let fileURL = safeFileURL(for: fileName, in: directoryURL) else {
            throw RecipeImageStoreError.invalidURL
        }
        
        do {
            try data.write(to: fileURL, options: .atomic)
            #if os(iOS)
            try? FileManager.default.setAttributes(
                [FileAttributeKey.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: fileURL.path
            )
            #endif
            
            if let image = inkSlateDownsampledImage(from: data, maxPixelSize: 1400) ?? platformImage(from: data) {
                storeInCache(image, forPath: fileName, maxPixelSize: nil)
            }

            if let path = existingPath, !path.isEmpty, path != fileName, !isCloudRecordName(path), !path.hasPrefix("http") {
                deleteImage(at: path)
            }
            
            return fileName
        } catch {
            throw RecipeImageStoreError.saveFailed(error)
        }
    }

    /// Compresses picker/camera data into a JPEG that fits CloudKit + validation limits.
    static func normalizedJPEGData(from data: Data, maxBytes: Int = Int(RecipeConstants.maxImageSize)) -> Data? {
        guard let image = platformImage(from: data) else { return nil }
        return normalizedJPEGData(from: image, maxBytes: maxBytes)
    }

    static func normalizedJPEGData(from image: PlatformImage, maxBytes: Int = Int(RecipeConstants.maxImageSize)) -> Data? {
        if let fitted = image.inkSlateJPEGDataFitting(maxBytes: min(maxBytes, 5 * 1024 * 1024)) {
            return fitted
        }
        return image.jpegData(compressionQuality: 0.7)
    }

    /// Uploads any recipe covers still stored only as local files so they sync across devices.
    /// Uses an in-flight guard and a dedicated background context, cleaning up uploaded CloudKit
    /// records if Core Data save fails.
    @MainActor
    static func migrateLocalPhotosToCloudKit(in _: NSManagedObjectContext) async {
        guard !isMigratingPhotos else { return }
        isMigratingPhotos = true
        defer { isMigratingPhotos = false }

        let bgContext = PersistenceController.shared.backgroundContext()
        let candidates: [(objectID: NSManagedObjectID, recipeID: UUID, localPath: String)] = await bgContext.perform {
            let request = Recipe.fetchRequest()
            request.predicate = NSPredicate(
                format: "imageUrl != nil AND imageUrl != '' AND NOT (imageUrl BEGINSWITH %@) AND NOT (imageUrl BEGINSWITH %@)",
                "RecipePhoto-",
                "http"
            )
            guard let recipes = try? bgContext.fetch(request), !recipes.isEmpty else { return [] }
            return recipes.compactMap { recipe in
                guard let recipeID = recipe.id,
                      let path = recipe.imageUrl,
                      !path.isEmpty else { return nil }
                return (recipe.objectID, recipeID, path)
            }
        }

        guard !candidates.isEmpty else { return }

        struct UploadedMigration {
            let objectID: NSManagedObjectID
            let oldPath: String
            let recordName: String
            let rawData: Data?
            let image: PlatformImage
        }

        var uploaded: [UploadedMigration] = []
        for candidate in candidates {
            let diskData: Data? = await Task.detached(priority: .utility) {
                guard let url = existingFileURL(path: candidate.localPath) else { return nil }
                return try? Data(contentsOf: url)
            }.value

            guard let image = await loadImage(path: candidate.localPath) else { continue }

            do {
                let recordName = try await CloudKitAssetService.shared.uploadRecipePhoto(image, for: candidate.recipeID)
                uploaded.append(
                    UploadedMigration(
                        objectID: candidate.objectID,
                        oldPath: candidate.localPath,
                        recordName: recordName,
                        rawData: diskData,
                        image: image
                    )
                )
            } catch {
                // Keep local file; retry on a later launch / save.
            }
        }

        guard !uploaded.isEmpty else { return }

        let saveSucceeded: Bool = await bgContext.perform {
            var didMutate = false
            let now = Date()
            for item in uploaded {
                guard let recipe = (try? bgContext.existingObject(with: item.objectID)) as? Recipe,
                      !recipe.isDeleted,
                      recipe.imageUrl == item.oldPath else {
                    continue
                }
                recipe.imageUrl = item.recordName
                recipe.modifiedDate = now
                didMutate = true
            }
            guard didMutate else { return false }
            do {
                try bgContext.save()
                return true
            } catch {
                bgContext.rollback()
                recipeImageStoreLog.error("Failed to save migrated recipe photo URLs: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }

        if saveSucceeded {
            for item in uploaded {
                if let rawData = item.rawData {
                    cacheSyncedImageData(rawData, recordName: item.recordName, decodedImage: item.image)
                } else {
                    cacheSyncedImage(item.image, recordName: item.recordName)
                }
                if item.oldPath != item.recordName {
                    deleteImage(at: item.oldPath)
                }
            }
            PersistenceController.shared.pingSyncToPeers()
        } else {
            // Core Data save failed or raced: clean up uploaded CloudKit records to avoid orphans.
            for item in uploaded {
                try? await CloudKitAssetService.shared.deleteRecipePhoto(recordName: item.recordName)
            }
        }
    }
    
    // MARK: - Load Image
    
    static func cachedImage(path: String?, maxPixelSize: CGFloat? = nil) -> PlatformImage? {
        guard let path, !path.isEmpty else { return nil }
        if let maxPixelSize {
            let key = cacheKey(for: path, maxPixelSize: maxPixelSize)
            if let hit = imageCache.object(forKey: key as NSString) {
                return hit
            }
        }
        return imageCache.object(forKey: path as NSString)
    }
    
    static func loadImage(path: String?, maxPixelSize: CGFloat? = nil) async -> PlatformImage? {
        guard let path, !path.isEmpty else { return nil }
        
        if let cached = cachedImage(path: path, maxPixelSize: maxPixelSize) {
            return cached
        }
        
        if path.hasPrefix("data:image") {
            return await Task.detached(priority: .userInitiated) {
                guard let base64 = path.components(separatedBy: ",").last,
                      let data = Data(base64Encoded: base64),
                      data.count <= maxRemoteResponseBytes,
                      let image = decodeImage(from: data, maxPixelSize: maxPixelSize) else {
                    return nil
                }
                storeInCache(image, forPath: path, maxPixelSize: maxPixelSize)
                return image
            }.value
        }
        
        if path.lowercased().hasPrefix("http") {
            guard let url = URL(string: path), isAllowedRemoteImageURL(url) else {
                return nil
            }
            do {
                guard let data = try await fetchRemoteImageData(from: url) else {
                    return nil
                }
                return await Task.detached(priority: .userInitiated) {
                    guard let image = decodeImage(from: data, maxPixelSize: maxPixelSize) else {
                        return nil
                    }
                    storeInCache(image, forPath: path, maxPixelSize: maxPixelSize)
                    return image
                }.value
            } catch {
                return nil
            }
        }
        
        return await loadImageFromDisk(path: path, maxPixelSize: maxPixelSize)
    }

    /// CloudKit record names for synced recipe cover images (`RecipePhoto-{uuid}` or `RecipePhoto-{uuid}-{token}`).
    static func isCloudRecordName(_ path: String) -> Bool {
        path.hasPrefix("RecipePhoto-")
    }

    /// Validates that a remote image URL is strictly HTTPS and does not target loopback or private networks.
    static func isAllowedRemoteImageURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawHost.isEmpty else {
            return false
        }

        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost"
            || host == "localhost.localdomain"
            || host.hasSuffix(".local")
            || host.hasSuffix(".localhost")
            || host.hasSuffix(".internal") {
            return false
        }

        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let ip = UInt32(bigEndian: ipv4.s_addr)
            let first = (ip >> 24) & 0xFF
            let second = (ip >> 16) & 0xFF
            if first == 0 || first == 10 || first == 127 { return false }
            if first == 100 && (second >= 64 && second <= 127) { return false } // CGNAT 100.64.0.0/10
            if first == 169 && second == 254 { return false } // Link-local
            if first == 172 && (second >= 16 && second <= 31) { return false } // Private 172.16.0.0/12
            if first == 192 && second == 168 { return false } // Private 192.168.0.0/16
            if first >= 224 { return false } // Multicast / reserved
            return true
        }

        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
            if bytes.count == 16 {
                let isUnspecified = bytes.allSatisfy { $0 == 0 }
                let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
                let isUniqueLocal = (bytes[0] & 0xFE) == 0xFC // fc00::/7
                let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 // fe80::/10
                let isMulticast = bytes[0] == 0xFF
                let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
                if isUnspecified || isLoopback || isUniqueLocal || isLinkLocal || isMulticast {
                    return false
                }
                if isIPv4Mapped {
                    let first = bytes[12]
                    let second = bytes[13]
                    if first == 0 || first == 10 || first == 127
                        || (first == 100 && second >= 64 && second <= 127)
                        || (first == 169 && second == 254)
                        || (first == 172 && second >= 16 && second <= 31)
                        || (first == 192 && second == 168)
                        || first >= 224 {
                        return false
                    }
                }
            }
            return true
        }

        return true
    }

    private static func fetchRemoteImageData(from url: URL) async throws -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = remoteRequestTimeout
        request.cachePolicy = .returnCacheDataElseLoad

        let (asyncBytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        if http.expectedContentLength > Int64(maxRemoteResponseBytes) {
            return nil
        }

        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(min(Int(http.expectedContentLength), maxRemoteResponseBytes))
        }
        for try await byte in asyncBytes {
            if data.count >= maxRemoteResponseBytes {
                return nil
            }
            data.append(byte)
        }
        return data.isEmpty ? nil : data
    }

    /// Loads a recipe image from local disk or CloudKit (for cross-device sync),
    /// optionally downsampling off the main thread for grid thumbnails.
    /// Local-first: memory → disk → CloudKit. CloudKit downloads persist raw bytes directly to disk.
    static func loadDisplayImage(path: String?, maxPixelSize: CGFloat? = nil) async -> PlatformImage? {
        guard let path, !path.isEmpty else { return nil }
        if path.lowercased().hasPrefix("http") { return nil }

        if let cached = cachedImage(path: path, maxPixelSize: maxPixelSize) {
            return cached
        }

        if let disk = await loadImageFromDisk(path: path, maxPixelSize: maxPixelSize) {
            return disk
        }

        if isCloudRecordName(path) {
            guard let data = try? await CloudKitAssetService.shared.downloadRecipePhotoData(recordName: path),
                  !data.isEmpty else {
                return nil
            }
            persistRawCloudImageData(data, recordName: path)
            return await Task.detached(priority: .userInitiated) {
                guard let image = decodeImage(from: data, maxPixelSize: maxPixelSize) else {
                    return nil
                }
                storeInCache(image, forPath: path, maxPixelSize: maxPixelSize)
                return image
            }.value
        }

        return await loadImage(path: path, maxPixelSize: maxPixelSize)
    }

    /// Writes already-encoded CloudKit photo bytes directly into Documents/RecipeImages without re-encoding.
    static func cacheSyncedImageData(_ data: Data, recordName: String, decodedImage: PlatformImage? = nil) {
        if let decodedImage {
            storeInCache(decodedImage, forPath: recordName, maxPixelSize: nil)
        }
        persistRawCloudImageData(data, recordName: recordName)
    }

    /// Writes a CloudKit photo into Documents/RecipeImages so reopen does not hit the network.
    static func cacheSyncedImage(_ image: PlatformImage, recordName: String) {
        storeInCache(image, forPath: recordName, maxPixelSize: nil)
        guard let directoryURL = try? imagesDirectoryURL(),
              let fileURL = diskFileURL(for: recordName, in: directoryURL) else { return }
        Task.detached(priority: .utility) {
            guard let data = normalizedJPEGData(from: image) else { return }
            try? data.write(to: fileURL, options: .atomic)
            #if os(iOS)
            try? FileManager.default.setAttributes(
                [FileAttributeKey.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: fileURL.path
            )
            #endif
        }
    }

    private static func persistRawCloudImageData(_ data: Data, recordName: String) {
        guard let directoryURL = try? imagesDirectoryURL(),
              let fileURL = diskFileURL(for: recordName, in: directoryURL) else { return }
        Task.detached(priority: .utility) {
            try? data.write(to: fileURL, options: .atomic)
            #if os(iOS)
            try? FileManager.default.setAttributes(
                [FileAttributeKey.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: fileURL.path
            )
            #endif
        }
    }

    private static func sanitizedFileName(from path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        let component = URL(fileURLWithPath: trimmed).lastPathComponent
        guard !component.isEmpty,
              component != ".",
              component != "..",
              component != "/",
              !component.contains("/") else {
            return nil
        }
        return component
    }

    private static func safeFileURL(for fileName: String, in directoryURL: URL) -> URL? {
        guard let sanitized = sanitizedFileName(from: fileName) else { return nil }
        let candidate = directoryURL.appendingPathComponent(sanitized, isDirectory: false)
        let dirPath = directoryURL.standardizedFileURL.path
        let expectedPrefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        guard candidate.standardizedFileURL.path.hasPrefix(expectedPrefix) else {
            return nil
        }
        return candidate
    }

    private static func diskFileURL(for path: String, in directoryURL: URL) -> URL? {
        guard let sanitized = sanitizedFileName(from: path) else { return nil }
        let lower = sanitized.lowercased()
        let finalName: String
        if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".png") {
            finalName = sanitized
        } else {
            finalName = sanitized + ".jpg"
        }
        return safeFileURL(for: finalName, in: directoryURL)
    }

    private static func candidateFileURLs(for path: String, in directoryURL: URL) -> [URL] {
        var urls: [URL] = []
        if let withExt = diskFileURL(for: path, in: directoryURL) {
            urls.append(withExt)
        }
        if let raw = safeFileURL(for: path, in: directoryURL), !urls.contains(raw) {
            urls.append(raw)
        }
        return urls
    }

    private static func loadImageFromDisk(path: String, maxPixelSize: CGFloat?) async -> PlatformImage? {
        guard let directoryURL = try? imagesDirectoryURL() else { return nil }
        let candidates = candidateFileURLs(for: path, in: directoryURL)
        guard !candidates.isEmpty else { return nil }
        return await Task.detached(priority: .userInitiated) {
            for fileURL in candidates {
                guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
                let decoded: PlatformImage?
                if let maxPixelSize {
                    decoded = inkSlateDownsampledImage(at: fileURL, maxPixelSize: maxPixelSize)
                } else if let data = try? Data(contentsOf: fileURL) {
                    decoded = platformImage(from: data)
                } else {
                    decoded = nil
                }
                if let image = decoded {
                    storeInCache(image, forPath: path, maxPixelSize: maxPixelSize)
                    return image
                }
            }
            return nil
        }.value
    }

    private static func decodeImage(from data: Data, maxPixelSize: CGFloat?) -> PlatformImage? {
        if let maxPixelSize {
            return inkSlateDownsampledImage(from: data, maxPixelSize: maxPixelSize)
        }
        return platformImage(from: data)
    }
    
    /// URL of the image file only if it exists on disk. Synced photos are stored as `<recordName>.jpg`,
    /// so `fileURL(path:)` (no extension) pointed at a file that doesn't exist and sharing lost the photo.
    static func existingFileURL(path: String?) -> URL? {
        guard let path, !path.isEmpty,
              !path.lowercased().hasPrefix("http"), !path.hasPrefix("data:image"),
              let directoryURL = try? imagesDirectoryURL() else { return nil }
        let candidates = candidateFileURLs(for: path, in: directoryURL)
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func fileURL(path: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        guard !path.lowercased().hasPrefix("http"), !path.hasPrefix("data:image") else { return nil }
        guard let directoryURL = try? imagesDirectoryURL() else { return nil }
        return safeFileURL(for: path, in: directoryURL)
    }
    
    // MARK: - Delete Image
    
    static func deleteImage(at path: String?) {
        guard let path, !path.isEmpty else { return }
        removeFromCache(path: path)
        
        guard let directoryURL = try? imagesDirectoryURL() else { return }
        let candidates = candidateFileURLs(for: path, in: directoryURL)
        for fileURL in candidates {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
    
    // MARK: - Cleanup Orphaned Images
    
    /// Runs orphan cleanup off the main thread only when CloudKit is not actively syncing,
    /// preserving any files younger than 7 days to avoid racing with in-flight imports or edits.
    @MainActor
    static func cleanupOrphanedImages(validRecipeIDs: Set<UUID>, validImagePaths: Set<String>? = nil) {
        guard !PersistenceController.shared.isSyncing else { return }
        guard !validRecipeIDs.isEmpty else { return }

        Task.detached(priority: .background) {
            guard let directoryURL = try? imagesDirectoryURL() else { return }

            let validFileNames: Set<String>? = validImagePaths.map { paths in
                var names: Set<String> = []
                for path in paths {
                    for url in candidateFileURLs(for: path, in: directoryURL) {
                        names.insert(url.lastPathComponent)
                    }
                }
                return names
            }

            let cutoffDate = Date().addingTimeInterval(-orphanMinimumAgeSeconds)
            let resourceKeys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey]

            do {
                let files = try FileManager.default.contentsOfDirectory(
                    at: directoryURL,
                    includingPropertiesForKeys: resourceKeys
                )
                
                for fileURL in files {
                    let fileName = fileURL.lastPathComponent
                    guard let fileRecipeID = extractRecipeID(from: fileName) else { continue }

                    let isOrphanRecipe = !validRecipeIDs.contains(fileRecipeID)
                    let isStaleVersion = validFileNames.map { !$0.contains(fileName) } ?? false
                    guard isOrphanRecipe || isStaleVersion else { continue }

                    // Skip files younger than 7 days (or with unreadable timestamps).
                    let values = try? fileURL.resourceValues(forKeys: Set(resourceKeys))
                    guard let fileDate = values?.contentModificationDate ?? values?.creationDate,
                          fileDate < cutoffDate else {
                        continue
                    }

                    try? FileManager.default.removeItem(at: fileURL)
                }
            } catch {
                recipeImageStoreLog.error("Orphan image cleanup failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func extractRecipeID(from fileName: String) -> UUID? {
        var stem = fileName
        let lower = stem.lowercased()
        for ext in [".jpg", ".jpeg", ".png"] {
            if lower.hasSuffix(ext) {
                stem = String(stem.dropLast(ext.count))
                break
            }
        }
        if stem.hasPrefix("RecipePhoto-") {
            stem = String(stem.dropFirst("RecipePhoto-".count))
        }
        if let exactID = UUID(uuidString: stem) {
            return exactID
        }
        // Format: <36-char-UUID>-<uniqueToken>
        if stem.count > 36 {
            let splitIndex = stem.index(stem.startIndex, offsetBy: 36)
            if stem[splitIndex] == "-" {
                let uuidPart = String(stem[..<splitIndex])
                if let parsedID = UUID(uuidString: uuidPart) {
                    return parsedID
                }
            }
        }
        return nil
    }
    
    // MARK: - Clear Cache
    
    static func clearCache() {
        imageCache.removeAllObjects()
        cacheKeyLock.lock()
        cacheKeysByPath.removeAll()
        cacheKeyLock.unlock()
    }
    
    // MARK: - Private Helpers
    
    private static func imagesDirectoryURL() throws -> URL {
        let fileManager = FileManager.default
        let baseURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var directoryURL = baseURL.appendingPathComponent(folderName, isDirectory: true)
        
        if !fileManager.fileExists(atPath: directoryURL.path) {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            markExcludedFromBackup(&directoryURL)
        } else {
            backupExclusionLock.lock()
            let needsMark = !didMarkBackupExclusion
            backupExclusionLock.unlock()
            if needsMark {
                markExcludedFromBackup(&directoryURL)
            }
        }
        
        return directoryURL
    }

    private static func markExcludedFromBackup(_ directoryURL: inout URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try directoryURL.setResourceValues(values)
            backupExclusionLock.lock()
            didMarkBackupExclusion = true
            backupExclusionLock.unlock()
        } catch {
            recipeImageStoreLog.error("Failed to exclude RecipeImages from iCloud backup: \(error.localizedDescription, privacy: .public)")
        }
    }
    
    private static func availableDiskSpace() throws -> Int64 {
        let fileManager = FileManager.default
        let baseURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        
        let attributes = try fileManager.attributesOfFileSystem(forPath: baseURL.path)
        if let freeSize = attributes[.systemFreeSize] as? Int64 {
            return freeSize
        }
        
        throw RecipeImageStoreError.diskSpaceUnavailable
    }

    private static func cacheKey(for path: String, maxPixelSize: CGFloat?) -> String {
        if let maxPixelSize {
            return "\(path)#px\(max(1, Int(ceil(maxPixelSize))))"
        }
        return path
    }

    private static func estimatedMemoryCost(for image: PlatformImage) -> Int {
        #if canImport(UIKit)
        if let cg = image.cgImage {
            return max(1, cg.bytesPerRow * cg.height)
        }
        let pixels = Int(image.size.width * image.scale) * Int(image.size.height * image.scale)
        return max(1, pixels * 4)
        #elseif canImport(AppKit)
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return max(1, cg.bytesPerRow * cg.height)
        }
        let pixels = Int(image.size.width) * Int(image.size.height)
        return max(1, pixels * 4)
        #else
        return 1
        #endif
    }

    private static func storeInCache(_ image: PlatformImage, forPath path: String, maxPixelSize: CGFloat?) {
        let key = cacheKey(for: path, maxPixelSize: maxPixelSize)
        let cost = estimatedMemoryCost(for: image)
        imageCache.setObject(image, forKey: key as NSString, cost: cost)
        cacheKeyLock.lock()
        cacheKeysByPath[path, default: []].insert(key)
        cacheKeyLock.unlock()
    }

    private static func removeFromCache(path: String) {
        imageCache.removeObject(forKey: path as NSString)
        cacheKeyLock.lock()
        let keys = cacheKeysByPath.removeValue(forKey: path) ?? []
        cacheKeyLock.unlock()
        for key in keys {
            imageCache.removeObject(forKey: key as NSString)
        }
    }
}
