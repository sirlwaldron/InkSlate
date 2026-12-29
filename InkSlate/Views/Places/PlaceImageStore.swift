#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import Foundation
import CoreData

/// Local disk cache + CloudKit display helper for place cover photos.
enum PlaceImageStore {
    private static let folderName = "PlaceImages"
    private static let cacheKeyLock = NSLock()
    private static var cachedKeysByPath: [String: Set<String>] = [:]

    private static let imageCache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = 80
        cache.totalCostLimit = 60 * 1024 * 1024 // 60 MB decoded pixel budget
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            cache.removeAllObjects()
            cacheKeyLock.lock()
            cachedKeysByPath.removeAll()
            cacheKeyLock.unlock()
        }
        #endif
        return cache
    }()

    @MainActor private static var isMigrating = false

    static func clearCache() {
        imageCache.removeAllObjects()
        cacheKeyLock.lock()
        cachedKeysByPath.removeAll()
        cacheKeyLock.unlock()
    }

    static func isCloudRecordName(_ path: String) -> Bool {
        path.hasPrefix("PlacePhoto-")
    }

    static func normalizedJPEGData(from image: PlatformImage, maxBytes: Int = 5 * 1024 * 1024) -> Data? {
        if let fitted = image.inkSlateJPEGDataFitting(maxBytes: maxBytes) {
            return fitted
        }
        return image.jpegData(compressionQuality: 0.7)
    }

    private static func cacheKey(for path: String, maxPixelSize: CGFloat?) -> String {
        guard let maxPixelSize, maxPixelSize.isFinite, maxPixelSize > 0 else {
            return path
        }
        return "\(path)#\(Int(maxPixelSize.rounded()))"
    }

    private static func pixelByteCost(for image: PlatformImage) -> Int {
        #if canImport(UIKit)
        if let cg = image.cgImage {
            return max(1, cg.bytesPerRow * cg.height)
        }
        let width = max(1, Int((image.size.width * image.scale).rounded()))
        let height = max(1, Int((image.size.height * image.scale).rounded()))
        return max(1, width * height * 4)
        #elseif canImport(AppKit)
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return max(1, cg.bytesPerRow * cg.height)
        }
        let width = max(1, Int(image.size.width.rounded()))
        let height = max(1, Int(image.size.height.rounded()))
        return max(1, width * height * 4)
        #else
        return 1
        #endif
    }

    private static func storeInCache(_ image: PlatformImage, path: String, maxPixelSize: CGFloat?) {
        let key = cacheKey(for: path, maxPixelSize: maxPixelSize)
        imageCache.setObject(image, forKey: key as NSString, cost: pixelByteCost(for: image))
        cacheKeyLock.lock()
        cachedKeysByPath[path, default: []].insert(key)
        cacheKeyLock.unlock()
    }

    private static func removeFromCache(path: String) {
        cacheKeyLock.lock()
        let keys = cachedKeysByPath.removeValue(forKey: path) ?? []
        cacheKeyLock.unlock()
        imageCache.removeObject(forKey: path as NSString)
        for key in keys {
            imageCache.removeObject(forKey: key as NSString)
        }
    }

    private static func decodeImage(from data: Data, maxPixelSize: CGFloat?) -> PlatformImage? {
        if let maxPixelSize, maxPixelSize.isFinite, maxPixelSize > 0 {
            if let downsampled = inkSlateDownsampledImage(from: data, maxPixelSize: maxPixelSize) {
                return downsampled
            }
        }
        return platformImage(from: data)
    }

    private static func decodeImage(at url: URL, maxPixelSize: CGFloat?) -> PlatformImage? {
        if let maxPixelSize, maxPixelSize.isFinite, maxPixelSize > 0 {
            if let downsampled = inkSlateDownsampledImage(at: url, maxPixelSize: maxPixelSize) {
                return downsampled
            }
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return platformImage(from: data)
    }

    private static func writeDiskData(_ data: Data, to fileURL: URL) throws {
        try data.write(to: fileURL, options: .atomic)
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [FileAttributeKey.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: fileURL.path
        )
        #endif
    }

    static func saveImage(_ image: PlatformImage, for placeID: UUID, replacing existingPath: String?) throws -> String {
        guard let data = normalizedJPEGData(from: image), !data.isEmpty else {
            throw PlaceImageStoreError.invalidData
        }
        return try saveEncodedData(data, previewImage: image, for: placeID, replacing: existingPath)
    }

    /// Encodes and saves a picked place photo off `@MainActor`.
    static func saveImageAsync(_ image: PlatformImage, for placeID: UUID, replacing existingPath: String?) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            try saveImage(image, for: placeID, replacing: existingPath)
        }.value
    }

    private static func saveEncodedData(
        _ data: Data,
        previewImage: PlatformImage?,
        for placeID: UUID,
        replacing existingPath: String?
    ) throws -> String {
        if let path = existingPath, !path.isEmpty, !isCloudRecordName(path), !path.hasPrefix("http") {
            deleteImage(at: path)
        }

        let directoryURL = try imagesDirectoryURL()
        let fileName = "\(placeID.uuidString)-\(UUID().uuidString.prefix(8)).jpg"
        let fileURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
        try writeDiskData(data, to: fileURL)

        if let preview = decodeImage(from: data, maxPixelSize: 1200) ?? previewImage {
            storeInCache(preview, path: fileName, maxPixelSize: 1200)
        }
        if let thumb = decodeImage(from: data, maxPixelSize: 240) {
            storeInCache(thumb, path: fileName, maxPixelSize: 240)
        }
        return fileName
    }

    static func cachedImage(path: String?, maxPixelSize: CGFloat? = nil) -> PlatformImage? {
        guard let path, !path.isEmpty else { return nil }
        let key = cacheKey(for: path, maxPixelSize: maxPixelSize)
        return imageCache.object(forKey: key as NSString)
    }

    static func loadImage(path: String?, maxPixelSize: CGFloat? = nil) async -> PlatformImage? {
        guard let path, !path.isEmpty else { return nil }
        if let cached = cachedImage(path: path, maxPixelSize: maxPixelSize) {
            return cached
        }
        return await loadImageFromDisk(path: path, maxPixelSize: maxPixelSize)
    }

    static func loadDisplayImage(path: String?, maxPixelSize: CGFloat? = nil) async -> PlatformImage? {
        guard let path, !path.isEmpty else { return nil }
        if path.hasPrefix("http") { return nil }

        if let cached = cachedImage(path: path, maxPixelSize: maxPixelSize) {
            return cached
        }

        if let disk = await loadImageFromDisk(path: path, maxPixelSize: maxPixelSize) {
            return disk
        }

        guard isCloudRecordName(path) else {
            return nil
        }

        guard let rawData = try? await CloudKitAssetService.shared.downloadPhotoData(recordName: path),
              !rawData.isEmpty else {
            return nil
        }

        return await Task.detached(priority: .userInitiated) {
            if let directoryURL = try? imagesDirectoryURL() {
                let fileURL = diskFileURL(for: path, in: directoryURL)
                try? writeDiskData(rawData, to: fileURL)
            }
            guard let decoded = decodeImage(from: rawData, maxPixelSize: maxPixelSize) else {
                return nil
            }
            storeInCache(decoded, path: path, maxPixelSize: maxPixelSize)
            return decoded
        }.value
    }

    /// Writes a CloudKit photo into Documents/PlaceImages off the main thread so reopen does not hit the network.
    static func cacheSyncedImage(_ image: PlatformImage, recordName: String) {
        Task.detached(priority: .utility) {
            await cacheSyncedImageAsync(image, recordName: recordName)
        }
    }

    static func cacheSyncedImageAsync(_ image: PlatformImage, recordName: String) async {
        await Task.detached(priority: .utility) {
            guard let data = normalizedJPEGData(from: image), !data.isEmpty else {
                storeInCache(image, path: recordName, maxPixelSize: nil)
                return
            }
            if let directoryURL = try? imagesDirectoryURL() {
                let fileURL = diskFileURL(for: recordName, in: directoryURL)
                try? writeDiskData(data, to: fileURL)
            }
            if let display = decodeImage(from: data, maxPixelSize: 1200) {
                storeInCache(display, path: recordName, maxPixelSize: 1200)
            }
            if let thumb = decodeImage(from: data, maxPixelSize: 240) {
                storeInCache(thumb, path: recordName, maxPixelSize: 240)
            }
        }.value
    }

    private static func copyLocalFileToCloudCache(localPath: String, recordName: String) {
        guard let directoryURL = try? imagesDirectoryURL() else { return }
        let sourceCandidates = [
            diskFileURL(for: localPath, in: directoryURL),
            directoryURL.appendingPathComponent(localPath, isDirectory: false)
        ]
        guard let sourceURL = sourceCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            return
        }
        let destinationURL = diskFileURL(for: recordName, in: directoryURL)
        guard sourceURL.standardizedFileURL != destinationURL.standardizedFileURL else { return }
        if let data = try? Data(contentsOf: sourceURL) {
            try? writeDiskData(data, to: destinationURL)
        }
    }

    private static func diskFileURL(for path: String, in directoryURL: URL) -> URL {
        let lower = path.lowercased()
        if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".png") {
            return directoryURL.appendingPathComponent(path, isDirectory: false)
        }
        return directoryURL.appendingPathComponent(path + ".jpg", isDirectory: false)
    }

    private static func loadImageFromDisk(path: String, maxPixelSize: CGFloat?) async -> PlatformImage? {
        guard let directoryURL = try? imagesDirectoryURL() else { return nil }
        let primary = diskFileURL(for: path, in: directoryURL)
        let fallback = directoryURL.appendingPathComponent(path, isDirectory: false)
        let candidates = primary.path == fallback.path ? [primary] : [primary, fallback]

        return await Task.detached(priority: .userInitiated) {
            let fileManager = FileManager.default
            for fileURL in candidates {
                guard fileManager.fileExists(atPath: fileURL.path) else { continue }
                guard let image = decodeImage(at: fileURL, maxPixelSize: maxPixelSize) else { continue }
                storeInCache(image, path: path, maxPixelSize: maxPixelSize)
                return image
            }
            return nil
        }.value
    }

    /// Removes the CloudKit record and on-device copy of photos that belonged to deleted places.
    static func discardPhotos(paths: [String]) {
        let unique = Set(paths.filter { !$0.isEmpty })
        guard !unique.isEmpty else { return }
        Task.detached(priority: .utility) {
            for path in unique {
                if isCloudRecordName(path) {
                    try? await CloudKitAssetService.shared.deletePhoto(recordName: path)
                }
                deleteImage(at: path)
            }
        }
    }

    static func deleteImage(at path: String?) {
        guard let path, !path.isEmpty else { return }
        removeFromCache(path: path)
        guard let directoryURL = try? imagesDirectoryURL() else { return }
        let primary = diskFileURL(for: path, in: directoryURL)
        let fallback = directoryURL.appendingPathComponent(path, isDirectory: false)
        let candidates = primary.path == fallback.path ? [primary] : [primary, fallback]
        for fileURL in candidates {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    /// Uploads place covers that are still local-only on a dedicated background context so they sync across devices.
    @MainActor
    static func migrateLocalPhotosToCloudKit(in context: NSManagedObjectContext) async {
        guard !isMigrating else { return }
        guard let coordinator = context.persistentStoreCoordinator else { return }
        isMigrating = true
        defer { isMigrating = false }

        struct MigrationCandidate {
            let objectID: NSManagedObjectID
            let placeID: UUID
            let localPath: String
        }

        struct UploadedEntry {
            let localPath: String
            let recordName: String
        }

        let bg = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        bg.persistentStoreCoordinator = coordinator
        bg.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy

        let candidates: [MigrationCandidate] = await bg.perform {
            let request = Place.fetchRequest()
            request.predicate = NSPredicate(
                format: "photoURL != nil AND photoURL != '' AND NOT (photoURL BEGINSWITH %@) AND NOT (photoURL BEGINSWITH %@)",
                "PlacePhoto-",
                "http"
            )
            let places = (try? bg.fetch(request)) ?? []
            return places.compactMap { place in
                guard !place.isDeleted,
                      let placeID = place.id,
                      let path = place.photoURL,
                      !path.isEmpty else { return nil }
                return MigrationCandidate(objectID: place.objectID, placeID: placeID, localPath: path)
            }
        }

        guard !candidates.isEmpty else { return }

        var uploadedEntries: [UploadedEntry] = []

        for candidate in candidates {
            guard let image = await loadImage(path: candidate.localPath) else { continue }

            do {
                let recordName = try await CloudKitAssetService.shared.uploadPhoto(image, for: candidate.placeID)
                let attached: Bool = await bg.perform {
                    guard let place = try? bg.existingObject(with: candidate.objectID) as? Place,
                          !place.isDeleted,
                          place.photoURL == candidate.localPath else {
                        return false
                    }
                    place.photoURL = recordName
                    place.modifiedDate = Date()
                    return true
                }

                if attached {
                    uploadedEntries.append(UploadedEntry(localPath: candidate.localPath, recordName: recordName))
                } else {
                    try? await CloudKitAssetService.shared.deletePhoto(recordName: recordName)
                }
            } catch {
                // Keep local file; retry on a later visit.
            }
        }

        guard !uploadedEntries.isEmpty else { return }

        let saved: Bool = await bg.perform {
            guard bg.hasChanges else { return true }
            do {
                try bg.save()
                return true
            } catch {
                bg.rollback()
                return false
            }
        }

        if saved {
            await Task.detached(priority: .utility) {
                for entry in uploadedEntries {
                    copyLocalFileToCloudCache(localPath: entry.localPath, recordName: entry.recordName)
                    deleteImage(at: entry.localPath)
                }
            }.value
        } else {
            // Core Data save failed: remove newly uploaded CloudKit assets so no orphans remain.
            for entry in uploadedEntries {
                try? await CloudKitAssetService.shared.deletePhoto(recordName: entry.recordName)
            }
        }
    }

    private static func imagesDirectoryURL() throws -> URL {
        let fileManager = FileManager.default
        let baseURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var directoryURL = baseURL.appendingPathComponent(folderName, isDirectory: true)
        if !fileManager.fileExists(atPath: directoryURL.path) {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? directoryURL.setResourceValues(resourceValues)
        return directoryURL
    }
}

enum PlaceImageStoreError: LocalizedError {
    case invalidData

    var errorDescription: String? {
        switch self {
        case .invalidData:
            return "Invalid image data"
        }
    }
}
