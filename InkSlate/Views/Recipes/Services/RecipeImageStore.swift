#if canImport(UIKit)
import UIKit
#endif
import Foundation
import CoreData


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
    private static var imageCache: [String: PlatformImage] = [:]
    private static let cacheQueue = DispatchQueue(label: "com.inkslate.recipeImageCache", attributes: .concurrent)
    private static let maxCacheSize = 50
    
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
            
            if let image = platformImage(from: data) {
                cacheQueue.async(flags: .barrier) {
                    updateCache(key: fileName, image: image)
                }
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
    @MainActor
    static func migrateLocalPhotosToCloudKit(in context: NSManagedObjectContext) async {
        let request = Recipe.fetchRequest()
        request.predicate = NSPredicate(
            format: "imageUrl != nil AND imageUrl != '' AND NOT (imageUrl BEGINSWITH %@) AND NOT (imageUrl BEGINSWITH %@)",
            "RecipePhoto-",
            "http"
        )
        guard let recipes = try? context.fetch(request), !recipes.isEmpty else { return }

        var didChange = false
        var localPathsToDelete: [String] = []
        for recipe in recipes {
            guard let recipeID = recipe.id,
                  let path = recipe.imageUrl,
                  !path.isEmpty,
                  let image = await loadImage(path: path)
            else { continue }

            do {
                let recordName = try await CloudKitAssetService.shared.uploadRecipePhoto(image, for: recipeID)
                recipe.imageUrl = recordName
                RecipeImageStore.cacheSyncedImage(image, recordName: recordName)
                // Delete local file only after Core Data save succeeds so a kill mid-migrate
                // cannot leave imageUrl pointing at a removed path.
                localPathsToDelete.append(path)
                didChange = true
            } catch {
                // Keep the local file; retry on a later launch / save.
            }
        }

        if didChange {
            if context.inkSlateSave(module: "Recipes") {
                for path in localPathsToDelete {
                    deleteImage(at: path)
                }
            }
        }
    }
    
    // MARK: - Load Image
    
    static func cachedImage(path: String?) -> PlatformImage? {
        guard let path, !path.isEmpty else { return nil }
        
        if let cachedImage = getCachedImage(key: path) {
            return cachedImage
        }
        return nil
    }
    
    static func loadImage(path: String?) async -> PlatformImage? {
        guard let path, !path.isEmpty else { return nil }
        
        if let cached = cachedImage(path: path) {
            return cached
        }
        
        if path.hasPrefix("data:image"),
           let base64 = path.components(separatedBy: ",").last,
           let data = Data(base64Encoded: base64),
           let image = platformImage(from: data) {
            cacheQueue.async(flags: .barrier) { updateCache(key: path, image: image) }
            return image
        }
        
        if path.hasPrefix("http"), let url = URL(string: path) {
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let image = platformImage(from: data) else {
                    return nil
                }
                cacheQueue.async(flags: .barrier) { updateCache(key: url.absoluteString, image: image) }
                return image
            } catch {
                return nil
            }
        }
        
        guard let directoryURL = try? imagesDirectoryURL() else { return nil }
        let candidates = candidateFileURLs(for: path, in: directoryURL)
        guard !candidates.isEmpty else { return nil }
        
        return await Task.detached(priority: .utility) {
            for fileURL in candidates {
                guard let data = try? Data(contentsOf: fileURL),
                      let image = platformImage(from: data) else { continue }
                cacheQueue.async(flags: .barrier) { updateCache(key: path, image: image) }
                return image
            }
            return nil
        }.value
    }

    /// CloudKit record names for synced recipe cover images (`RecipePhoto-{uuid}` or `RecipePhoto-{uuid}-{token}`)
    static func isCloudRecordName(_ path: String) -> Bool {
        path.hasPrefix("RecipePhoto-")
    }

    /// Loads a recipe image from local disk or CloudKit (for cross-device sync).
    /// Local-first: memory → disk → CloudKit. CloudKit downloads are persisted so the next open is instant.
    static func loadDisplayImage(path: String?) async -> PlatformImage? {
        guard let path, !path.isEmpty else { return nil }
        if path.hasPrefix("http") { return nil }

        if let cached = getCachedImage(key: path) {
            return cached
        }

        if let disk = await loadImageFromDisk(path: path) {
            return disk
        }

        if isCloudRecordName(path) {
            guard let image = try? await CloudKitAssetService.shared.downloadRecipePhoto(recordName: path) else {
                return nil
            }
            persistDownloadedCloudImage(image, recordName: path)
            return image
        }

        return await loadImage(path: path)
    }

    /// Writes a CloudKit photo into Documents/RecipeImages so reopen does not hit the network.
    static func cacheSyncedImage(_ image: PlatformImage, recordName: String) {
        persistDownloadedCloudImage(image, recordName: recordName)
    }

    private static func persistDownloadedCloudImage(_ image: PlatformImage, recordName: String) {
        cacheQueue.async(flags: .barrier) {
            updateCache(key: recordName, image: image)
        }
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

    private static func loadImageFromDisk(path: String) async -> PlatformImage? {
        guard let directoryURL = try? imagesDirectoryURL() else { return nil }
        let candidates = candidateFileURLs(for: path, in: directoryURL)
        guard !candidates.isEmpty else { return nil }
        return await Task.detached(priority: .userInitiated) {
            for fileURL in candidates {
                guard let data = try? Data(contentsOf: fileURL),
                      let image = platformImage(from: data) else { continue }
                cacheQueue.async(flags: .barrier) { updateCache(key: path, image: image) }
                return image
            }
            return nil
        }.value
    }
    
    /// URL of the image file only if it exists on disk. Synced photos are stored as `<recordName>.jpg`,
    /// so `fileURL(path:)` (no extension) pointed at a file that doesn't exist and sharing lost the photo.
    static func existingFileURL(path: String?) -> URL? {
        guard let path, !path.isEmpty,
              !path.hasPrefix("http"), !path.hasPrefix("data:image"),
              let directoryURL = try? imagesDirectoryURL() else { return nil }
        let candidates = candidateFileURLs(for: path, in: directoryURL)
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func fileURL(path: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        guard !path.hasPrefix("http"), !path.hasPrefix("data:image") else { return nil }
        guard let directoryURL = try? imagesDirectoryURL() else { return nil }
        return safeFileURL(for: path, in: directoryURL)
    }
    
    // MARK: - Delete Image
    
    static func deleteImage(at path: String?) {
        guard let path, !path.isEmpty else { return }
        
        cacheQueue.async(flags: .barrier) {
            imageCache.removeValue(forKey: path)
        }
        
        guard let directoryURL = try? imagesDirectoryURL() else { return }
        let candidates = candidateFileURLs(for: path, in: directoryURL)
        for fileURL in candidates {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
    
    // MARK: - Cleanup Orphaned Images
    
    static func cleanupOrphanedImages(validRecipeIDs: Set<UUID>, validImagePaths: Set<String>? = nil) {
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
        
        do {
            let files = try FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)
            
            for fileURL in files {
                let fileName = fileURL.lastPathComponent
                guard let fileRecipeID = extractRecipeID(from: fileName) else { continue }

                let isOrphanRecipe = !validRecipeIDs.contains(fileRecipeID)
                let isStaleVersion = validFileNames.map { !$0.contains(fileName) } ?? false

                if isOrphanRecipe || isStaleVersion {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            }
        } catch {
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
        cacheQueue.async(flags: .barrier) {
            imageCache.removeAll()
        }
    }
    
    // MARK: - Private Helpers
    
    private static func imagesDirectoryURL() throws -> URL {
        let fileManager = FileManager.default
        let baseURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directoryURL = baseURL.appendingPathComponent(folderName, isDirectory: true)
        
        if !fileManager.fileExists(atPath: directoryURL.path) {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
        
        return directoryURL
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
    
    private static func getCachedImage(key: String) -> PlatformImage? {
        return cacheQueue.sync {
            imageCache[key]
        }
    }
    
    private static func updateCache(key: String, image: PlatformImage) {
        if imageCache.count >= maxCacheSize {
            if let firstKey = imageCache.keys.first {
                imageCache.removeValue(forKey: firstKey)
            }
        }
        
        imageCache[key] = image
    }
}

