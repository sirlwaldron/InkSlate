import SwiftUI
import Foundation
import Combine
import os
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Profile Service
@MainActor
final class ProfileService: ObservableObject {
    static let shared = ProfileService()

    @Published var userName: String = "User"
    @Published var userIcon: String = "person.circle.fill"
    @Published var userImage: PlatformImage?

    @Published var homeBackgroundImage: PlatformImage?
    @Published var homeBackgroundScale: Double = 1.0
    @Published var homeBackgroundOffsetX: Double = 0
    @Published var homeBackgroundOffsetY: Double = 0

    private let userDefaults = UserDefaults.standard
    private let cloudStore = NSUbiquitousKeyValueStore.default
    private let userNameKey = "profileUserName"
    private let userIconKey = "profileUserIcon"
    private let userImageKey = "profileUserImage"
    /// Timestamp of the last profile-photo change/removal, kept in both stores so a removal on one
    /// device wins over a stale copy on another instead of being "restored" from the local cache.
    private let userImageModifiedKey = "profileUserImageModified"
    private let homeBackgroundScaleKey = "homeBackgroundScale"
    /// Offsets are stored as FRACTIONS of the displayed frame (new keys). The old keys held absolute
    /// points from the editor's frame, which looked different on every screen size.
    private let homeBackgroundOffsetXKey = "homeBackgroundRelativeOffsetX"
    private let homeBackgroundOffsetYKey = "homeBackgroundRelativeOffsetY"
    private let legacyHomeBackgroundOffsetXKey = "homeBackgroundOffsetX"
    private let legacyHomeBackgroundOffsetYKey = "homeBackgroundOffsetY"
    /// Rough editor frame the legacy point offsets were measured in (used once to convert them).
    private let legacyOffsetReferenceSize = CGSize(width: 360, height: 520)
    private static let imageFileName = "profile-user-image.jpg"
    private static let homeBackgroundFileName = "home-background.jpg"
    /// Keep avatar JPEG compact (<= 120 KB, max 256×256) so it never cannibalizes the 1 MB iCloud KV quota.
    private static let maxCloudProfileImageBytes = 120_000
    private static let log = Logger(subsystem: "com.lucas.InkSlateNew", category: "Profile")

    private var cloudStoreObserver: NSObjectProtocol?
    private var profileImageGeneration: UInt64 = 0
    private var homeBgGeneration: UInt64 = 0

    let availableIcons = [
        "person.circle.fill",
        "person.crop.circle.fill",
        "person.2.circle.fill",
        "person.3.circle.fill",
        "star.circle.fill",
        "heart.circle.fill",
        "flame.circle.fill",
        "leaf.circle.fill",
        "moon.circle.fill",
        "sun.max.circle.fill",
        "cloud.circle.fill",
        "bolt.circle.fill",
        "sparkles.circle.fill",
        "crown.circle.fill",
        "diamond.circle.fill"
    ]

    init() {
        setupCloudStoreObserver()
        loadProfile()
    }

    deinit {
        if let cloudStoreObserver {
            NotificationCenter.default.removeObserver(cloudStoreObserver)
        }
    }

    private func setupCloudStoreObserver() {
        cloudStoreObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloudStore,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.loadProfile()
            }
        }
    }

    func loadProfile() {
        var wroteToCloud = false

        if let cloudName = cloudStore.string(forKey: userNameKey), !cloudName.isEmpty {
            userName = cloudName
        } else if let localName = userDefaults.string(forKey: userNameKey), !localName.isEmpty {
            userName = localName
            cloudStore.set(localName, forKey: userNameKey)
            wroteToCloud = true
        } else {
            userName = "User"
        }

        if let cloudIcon = cloudStore.string(forKey: userIconKey), !cloudIcon.isEmpty {
            userIcon = cloudIcon
        } else if let localIcon = userDefaults.string(forKey: userIconKey), !localIcon.isEmpty {
            userIcon = localIcon
            cloudStore.set(localIcon, forKey: userIconKey)
            wroteToCloud = true
        } else {
            userIcon = "person.circle.fill"
        }

        loadHomeBackgroundTransform()
        loadProfileImage()

        homeBgGeneration &+= 1
        let bgGeneration = homeBgGeneration
        Task { [weak self] in
            await self?.loadHomeBackgroundImage(generation: bgGeneration)
        }

        if wroteToCloud {
            cloudStore.synchronize()
        }
    }

    func updateProfile(name: String, icon: String) {
        userName = name
        userIcon = icon

        cloudStore.set(name, forKey: userNameKey)
        cloudStore.set(icon, forKey: userIconKey)

        userDefaults.set(name, forKey: userNameKey)
        userDefaults.set(icon, forKey: userIconKey)
    }

    func updateProfileImage(_ image: PlatformImage) {
        profileImageGeneration &+= 1
        let generation = profileImageGeneration
        let modified = Date().timeIntervalSince1970

        // Offload image resizing, JPEG encoding, and atomic disk I/O off the MainActor.
        Task.detached(priority: .userInitiated) { [weak self] in
            let processed = Self.processProfileImageForStorage(image)
            guard let imageData = Self.jpegDataFittingCloudLimit(for: processed) else {
                Self.log.error("Failed to encode profile image within cloud size limit.")
                return
            }
            Self.saveImageToDisk(imageData, fileName: Self.imageFileName)

            await MainActor.run {
                guard let self, self.profileImageGeneration == generation else { return }
                self.userImage = processed
                // Store avatar bytes only on disk + iCloud KVS (<= 120 KB), never in UserDefaults.
                self.userDefaults.removeObject(forKey: self.userImageKey)
                self.userDefaults.set(modified, forKey: self.userImageModifiedKey)
                self.cloudStore.set(imageData, forKey: self.userImageKey)
                self.cloudStore.set(modified, forKey: self.userImageModifiedKey)
            }
        }
    }

    func removeProfileImage() {
        profileImageGeneration &+= 1
        userImage = nil
        let modified = Date().timeIntervalSince1970

        Task.detached(priority: .utility) {
            Self.removeStoredImage(fileName: Self.imageFileName)
        }

        cloudStore.removeObject(forKey: userImageKey)
        cloudStore.set(modified, forKey: userImageModifiedKey)
        userDefaults.removeObject(forKey: userImageKey)
        userDefaults.set(modified, forKey: userImageModifiedKey)
    }

    func updateHomeBackgroundImage(_ image: PlatformImage) {
        homeBgGeneration &+= 1
        let generation = homeBgGeneration
        homeBackgroundScale = 1.0
        homeBackgroundOffsetX = 0
        homeBackgroundOffsetY = 0
        persistHomeBackgroundTransform()

        // Offload image downsampling, JPEG encoding, and disk write off MainActor.
        Task.detached(priority: .userInitiated) { [weak self] in
            let processed = Self.processHomeBackgroundImageForStorage(image)
            if let imageData = processed.jpegData(compressionQuality: 0.82)
                ?? processed.inkSlateJPEGDataFitting(maxBytes: 2_500_000) {
                Self.saveImageToDisk(imageData, fileName: Self.homeBackgroundFileName)
            } else {
                Self.log.error("Failed to encode home background image to JPEG.")
            }

            await MainActor.run {
                guard let self, self.homeBgGeneration == generation else { return }
                self.homeBackgroundImage = processed
            }
        }
    }

    func updateHomeBackgroundTransform(scale: Double, offsetX: Double, offsetY: Double) {
        homeBackgroundScale = max(1.0, min(scale, 4.0))
        homeBackgroundOffsetX = offsetX
        homeBackgroundOffsetY = offsetY
        persistHomeBackgroundTransform()
    }

    func removeHomeBackgroundImage() {
        homeBgGeneration &+= 1
        homeBackgroundImage = nil
        homeBackgroundScale = 1.0
        homeBackgroundOffsetX = 0
        homeBackgroundOffsetY = 0
        Task.detached(priority: .utility) {
            Self.removeStoredImage(fileName: Self.homeBackgroundFileName)
        }
        persistHomeBackgroundTransform()
    }

    func resetToDefaults() {
        updateProfile(
            name: "User",
            icon: "person.circle.fill"
        )
        removeProfileImage()
        removeHomeBackgroundImage()
    }

    /// Resets in-memory profile state ONLY, without writing defaults back into
    /// `UserDefaults` or `NSUbiquitousKeyValueStore` (used by Factory Reset).
    func clearInMemoryStateWithoutSync() {
        profileImageGeneration &+= 1
        homeBgGeneration &+= 1
        userName = "User"
        userIcon = "person.circle.fill"
        userImage = nil
        homeBackgroundImage = nil
        homeBackgroundScale = 1.0
        homeBackgroundOffsetX = 0
        homeBackgroundOffsetY = 0
    }

    // MARK: - Load Helpers

    private func loadProfileImage() {
        profileImageGeneration &+= 1
        let generation = profileImageGeneration

        let cloudModified = cloudStore.double(forKey: userImageModifiedKey)
        let localModified = userDefaults.double(forKey: userImageModifiedKey)
        let cloudData = cloudStore.data(forKey: userImageKey)

        // One-time cleanup: migrate any legacy UserDefaults binary JPEG blob to disk and purge it from UserDefaults.
        let legacyLocalData = userDefaults.data(forKey: userImageKey)
        if legacyLocalData != nil {
            userDefaults.removeObject(forKey: userImageKey)
        }

        if cloudModified > localModified {
            if let cloudData {
                userDefaults.set(cloudModified, forKey: userImageModifiedKey)
                Task.detached(priority: .utility) { [weak self] in
                    guard let image = platformImage(from: cloudData) else { return }
                    Self.saveImageToDisk(cloudData, fileName: Self.imageFileName)
                    await MainActor.run {
                        guard let self, self.profileImageGeneration == generation else { return }
                        self.userImage = image
                    }
                }
            } else {
                // Removed on another device.
                userImage = nil
                userDefaults.set(cloudModified, forKey: userImageModifiedKey)
                Task.detached(priority: .utility) {
                    Self.removeStoredImage(fileName: Self.imageFileName)
                }
            }
            return
        }

        if localModified > cloudModified {
            Task.detached(priority: .utility) { [weak self] in
                let diskData = Self.readImageDataFromDisk(fileName: Self.imageFileName) ?? legacyLocalData
                if let diskData, let image = platformImage(from: diskData) {
                    let compactData: Data
                    if diskData.count <= Self.maxCloudProfileImageBytes {
                        compactData = diskData
                    } else {
                        let resized = Self.processProfileImageForStorage(image)
                        compactData = Self.jpegDataFittingCloudLimit(for: resized) ?? diskData
                    }
                    Self.saveImageToDisk(compactData, fileName: Self.imageFileName)
                    await MainActor.run {
                        guard let self, self.profileImageGeneration == generation else { return }
                        self.userImage = image
                        if compactData.count <= Self.maxCloudProfileImageBytes {
                            self.cloudStore.set(compactData, forKey: self.userImageKey)
                        }
                        self.cloudStore.set(localModified, forKey: self.userImageModifiedKey)
                    }
                } else {
                    await MainActor.run {
                        guard let self, self.profileImageGeneration == generation else { return }
                        self.userImage = nil
                        self.cloudStore.removeObject(forKey: self.userImageKey)
                        self.cloudStore.set(localModified, forKey: self.userImageModifiedKey)
                    }
                }
            }
            return
        }

        if let cloudData {
            Task.detached(priority: .utility) { [weak self] in
                guard let image = platformImage(from: cloudData) else { return }
                Self.saveImageToDisk(cloudData, fileName: Self.imageFileName)
                await MainActor.run {
                    guard let self, self.profileImageGeneration == generation else { return }
                    self.userImage = image
                }
            }
            return
        }

        // Load from disk (or legacy migrated UserDefaults blob) asynchronously.
        Task.detached(priority: .utility) { [weak self] in
            let data = Self.readImageDataFromDisk(fileName: Self.imageFileName) ?? legacyLocalData
            guard let data, let storedImage = platformImage(from: data) else {
                await MainActor.run {
                    guard let self, self.profileImageGeneration == generation else { return }
                    self.userImage = nil
                }
                return
            }

            if legacyLocalData != nil && Self.readImageDataFromDisk(fileName: Self.imageFileName) == nil {
                Self.saveImageToDisk(data, fileName: Self.imageFileName)
            }

            let cloudBytes: Data?
            if data.count <= Self.maxCloudProfileImageBytes {
                cloudBytes = data
            } else {
                let resized = Self.processProfileImageForStorage(storedImage)
                cloudBytes = Self.jpegDataFittingCloudLimit(for: resized)
            }

            await MainActor.run {
                guard let self, self.profileImageGeneration == generation else { return }
                self.userImage = storedImage
                if let cloudBytes {
                    self.cloudStore.set(cloudBytes, forKey: self.userImageKey)
                }
            }
        }
    }

    private func loadHomeBackgroundImage(generation: UInt64) async {
        let storedImage = await Self.loadImageFromDiskAsync(fileName: Self.homeBackgroundFileName)
        guard homeBgGeneration == generation else { return }
        homeBackgroundImage = storedImage
    }

    private func loadHomeBackgroundTransform() {
        let scale = userDefaults.object(forKey: homeBackgroundScaleKey) as? Double ?? 1.0
        func legacy(_ key: String, reference: CGFloat) -> Double? {
            guard let points = userDefaults.object(forKey: key) as? Double else { return nil }
            return max(-1, min(1, points / Double(reference)))
        }
        let offsetX = userDefaults.object(forKey: homeBackgroundOffsetXKey) as? Double
            ?? legacy(legacyHomeBackgroundOffsetXKey, reference: legacyOffsetReferenceSize.width)
            ?? 0
        let offsetY = userDefaults.object(forKey: homeBackgroundOffsetYKey) as? Double
            ?? legacy(legacyHomeBackgroundOffsetYKey, reference: legacyOffsetReferenceSize.height)
            ?? 0

        homeBackgroundScale = max(1.0, min(scale, 4.0))
        homeBackgroundOffsetX = offsetX
        homeBackgroundOffsetY = offsetY
    }

    private func persistHomeBackgroundTransform() {
        userDefaults.set(homeBackgroundScale, forKey: homeBackgroundScaleKey)
        userDefaults.set(homeBackgroundOffsetX, forKey: homeBackgroundOffsetXKey)
        userDefaults.set(homeBackgroundOffsetY, forKey: homeBackgroundOffsetYKey)
    }

    // MARK: - Image Persistence Helpers (nonisolated for background I/O)

    private nonisolated static func imageFileURL(fileName: String) -> URL? {
        FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(fileName, isDirectory: false)
    }

    private nonisolated static func saveImageToDisk(_ data: Data, fileName: String) {
        guard let url = imageFileURL(fileName: fileName) else {
            log.error("Could not resolve Documents directory for \(fileName, privacy: .public)")
            return
        }
        do {
            try data.write(to: url, options: [.atomic])
            #if os(iOS)
            do {
                try FileManager.default.setAttributes(
                    [FileAttributeKey.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: url.path
                )
            } catch {
                log.error("Failed to apply file protection to \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            #endif
        } catch {
            log.error("Failed to write \(fileName, privacy: .public) to disk: \(error.localizedDescription, privacy: .public)")
        }
    }

    private nonisolated static func readImageDataFromDisk(fileName: String) -> Data? {
        guard let url = imageFileURL(fileName: fileName),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try Data(contentsOf: url)
        } catch {
            log.error("Failed to read \(fileName, privacy: .public) from disk: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private nonisolated static func loadImageFromDiskAsync(fileName: String) async -> PlatformImage? {
        await Task.detached(priority: .utility) {
            guard let data = readImageDataFromDisk(fileName: fileName),
                  let image = platformImage(from: data) else { return nil }
            return image
        }.value
    }

    private nonisolated static func removeStoredImage(fileName: String) {
        guard let url = imageFileURL(fileName: fileName),
              FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            log.error("Failed to remove \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private nonisolated static func jpegDataFittingCloudLimit(for image: PlatformImage) -> Data? {
        if let data = image.jpegData(compressionQuality: 0.72),
           data.count <= maxCloudProfileImageBytes {
            return data
        }
        return image.inkSlateJPEGDataFitting(maxBytes: maxCloudProfileImageBytes)
    }

    // MARK: - Image downsampling / compression (nonisolated & thread-safe)

    private nonisolated static func processProfileImageForStorage(_ image: PlatformImage) -> PlatformImage {
        guard image.size.width > 0 && image.size.height > 0 else { return image }
        let targetSide: CGFloat = 256
        let target = CGSize(width: targetSide, height: targetSide)

        #if canImport(UIKit)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: target))
            let scale = max(target.width / image.size.width, target.height / image.size.height)
            let scaledSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let origin = CGPoint(x: (target.width - scaledSize.width) / 2, y: (target.height - scaledSize.height) / 2)
            image.draw(in: CGRect(origin: origin, size: scaledSize))
        }
        #elseif canImport(AppKit)
        var proposedRect = NSRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil),
              cgImage.width > 0, cgImage.height > 0 else {
            return image
        }
        let targetPx = Int(targetSide)
        guard let ctx = CGContext(
            data: nil,
            width: targetPx,
            height: targetPx,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return image
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: targetSide, height: targetSide))
        ctx.interpolationQuality = .high
        let srcW = CGFloat(cgImage.width)
        let srcH = CGFloat(cgImage.height)
        let scale = max(targetSide / srcW, targetSide / srcH)
        let drawW = srcW * scale
        let drawH = srcH * scale
        let drawRect = CGRect(
            x: (targetSide - drawW) / 2,
            y: (targetSide - drawH) / 2,
            width: drawW,
            height: drawH
        )
        ctx.draw(cgImage, in: drawRect)
        guard let outputCG = ctx.makeImage() else { return image }
        return NSImage(cgImage: outputCG, size: NSSize(width: targetSide, height: targetSide))
        #else
        return image
        #endif
    }

    private nonisolated static func processHomeBackgroundImageForStorage(_ image: PlatformImage) -> PlatformImage {
        guard image.size.width > 0 && image.size.height > 0 else { return image }
        let maxDimension: CGFloat = 1600
        let longest = max(image.size.width, image.size.height)
        guard longest > maxDimension else { return image }
        let scale = maxDimension / longest
        let targetWidth = max(1, floor(image.size.width * scale))
        let targetHeight = max(1, floor(image.size.height * scale))

        #if canImport(UIKit)
        let target = CGSize(width: targetWidth, height: targetHeight)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: target))
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        #elseif canImport(AppKit)
        var proposedRect = NSRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            return image
        }
        let pxW = Int(targetWidth)
        let pxH = Int(targetHeight)
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return image
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let outputCG = ctx.makeImage() else { return image }
        return NSImage(cgImage: outputCG, size: NSSize(width: targetWidth, height: targetHeight))
        #else
        return image
        #endif
    }
}
