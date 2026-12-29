import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private let appGroupID = "group.com.lucas.InkSlateNew"
    private let pendingPayloadDirectoryName = "pending-share-imports"
    private let attachmentsFolderName = "share-import-attachments"
    private let maxAttachmentBytes = 20 * 1024 * 1024
    private let maxDirectImageCopyBytes = 5 * 1024 * 1024
    private let maxImagePixelDimension: CGFloat = 3000

    private var hasHandledShare = false
    private var didCommitPayload = false
    private var stagedContainerURL: URL?
    private var stagedAttachmentPaths: [String] = []
    private let stagingLock = NSLock()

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

    private struct PayloadV2: Codable {
        var title: String?
        var createdAt: Date
        var items: [AttachmentItem]
    }

    deinit {
        cleanupStagedAttachmentsIfUncommitted()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasHandledShare else { return }
        hasHandledShare = true

        Task { @MainActor in
            await handleShare()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !didCommitPayload && (isBeingDismissed || isMovingFromParent || navigationController?.isBeingDismissed == true) {
            cleanupStagedAttachmentsIfUncommitted()
        }
    }

    private func recordStagedAttachment(relativePath: String, containerURL: URL) {
        stagingLock.lock()
        stagedContainerURL = containerURL
        stagedAttachmentPaths.append(relativePath)
        stagingLock.unlock()
    }

    private func cleanupStagedAttachmentsIfUncommitted() {
        stagingLock.lock()
        guard !didCommitPayload, let containerURL = stagedContainerURL else {
            stagingLock.unlock()
            return
        }
        let paths = stagedAttachmentPaths
        stagedAttachmentPaths.removeAll()
        stagingLock.unlock()

        for relativePath in paths {
            guard relativePath.hasPrefix("\(attachmentsFolderName)/") else { continue }
            let target = containerURL.appendingPathComponent(relativePath, isDirectory: false)
            try? FileManager.default.removeItem(at: target)
        }
    }

    @MainActor
    private func handleShare() async {
        guard let extensionItems = extensionContext?.inputItems as? [NSExtensionItem] else {
            finish()
            return
        }

        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else {
            finish()
            return
        }
        stagedContainerURL = containerURL

        var title = extensionTitle(from: extensionItems)

        let providers = extensionItems.flatMap { $0.attachments ?? [] }
        var consumedMediaProviders = Set<ObjectIdentifier>()

        // Prefer rich attributed content so formatting (bullets, bold, headings)
        // survives all the way into InkSlate's editor.
        var richSource = extensionItems.compactMap(\.attributedContentText).first { $0.length > 0 }
        if richSource == nil, let loadedRich = await loadFirstAttributedContent(from: providers) {
            richSource = loadedRich.attributed
            consumedMediaProviders.insert(ObjectIdentifier(loadedRich.provider))
        }

        var editorBody: NSAttributedString? = richSource.map { ShareImportFormatting.editorAttributedString(from: $0) }
        if let converted = editorBody, converted.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            editorBody = nil
        }

        var body: String? = editorBody?.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if body == nil {
            if let loadedText = await loadFirstText(from: providers) {
                body = loadedText.text
                consumedMediaProviders.insert(ObjectIdentifier(loadedText.provider))
            }
        }

        // Always inspect shared web URLs even when text/rich text is also present (e.g. Safari/News shares).
        var extraURLString: String?
        if let loadedURL = await loadFirstURLString(from: providers) {
            let urlStr = loadedURL.urlString
            if body == nil {
                body = urlStr
            } else if let existingBody = body, !existingBody.contains(urlStr) {
                extraURLString = urlStr
            }
            // Don't mark a provider as consumed if it ALSO carries an image/file attachment.
            if !loadedURL.provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
               !loadedURL.provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
               !loadedURL.provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
                consumedMediaProviders.insert(ObjectIdentifier(loadedURL.provider))
            }
        }

        // Always import shared photos/files from remaining providers (even when text/URL is also present).
        var savedAttachments: [AttachmentItem] = []
        var skippedOversizedCount = 0
        for provider in providers {
            guard !consumedMediaProviders.contains(ObjectIdentifier(provider)) else { continue }
            let imageResult = await saveFirstImage(from: provider, containerURL: containerURL)
            switch imageResult {
            case .saved(let image):
                savedAttachments.append(image)
                continue
            case .tooLarge:
                skippedOversizedCount += 1
                continue
            case .none:
                break
            }

            let fileResult = await saveFirstFile(from: provider, containerURL: containerURL)
            switch fileResult {
            case .saved(let file):
                savedAttachments.append(file)
            case .tooLarge:
                skippedOversizedCount += 1
            case .none:
                break
            }
        }

        if body == nil && extraURLString == nil {
            if !savedAttachments.isEmpty || skippedOversizedCount > 0 {
                await presentSharePreview(
                    containerURL: containerURL,
                    title: title,
                    initialContent: "",
                    extraURLString: nil,
                    items: savedAttachments,
                    richBody: nil,
                    skippedOversizedCount: skippedOversizedCount
                )
                return
            }
            finish()
            return
        }

        if var currentBody = body {
            if title == nil {
                if let inferred = inferredTitle(from: currentBody) {
                    title = inferred
                    // Strip the inferred title line from body so single-line or first-line titles are never duplicated.
                    if let rich = editorBody {
                        let stripped = strippingLeadingTitle(inferred, from: rich)
                        editorBody = stripped.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : stripped
                        currentBody = stripped.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else {
                        currentBody = stripLeadingTitle(inferred, from: currentBody)
                    }
                }
            } else if let title, bodyHasLeadingTitle(title, in: currentBody) {
                if let rich = editorBody {
                    let stripped = strippingLeadingTitle(title, from: rich)
                    editorBody = stripped.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : stripped
                    currentBody = stripped.string.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    currentBody = stripLeadingTitle(title, from: currentBody)
                }
            }
            body = currentBody
        }

        var previewContent = body ?? ""
        if let extraURL = extraURLString {
            if previewContent.isEmpty {
                previewContent = extraURL
            } else if !previewContent.contains(extraURL) {
                previewContent += "\n\n" + extraURL
            }
        }

        var combinedItems: [AttachmentItem] = []
        if !previewContent.isEmpty {
            combinedItems.append(AttachmentItem(
                kind: .text,
                text: previewContent,
                relativePath: nil,
                filename: nil,
                uti: UTType.plainText.identifier
            ))
        }
        combinedItems.append(contentsOf: savedAttachments)

        await presentSharePreview(
            containerURL: containerURL,
            title: title,
            initialContent: previewContent,
            extraURLString: extraURLString,
            items: combinedItems,
            richBody: editorBody,
            skippedOversizedCount: skippedOversizedCount
        )
    }

    private func extensionTitle(from items: [NSExtensionItem]) -> String? {
        for item in items {
            if let title = item.attributedTitle?.string.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                return title
            }
        }
        return nil
    }

    private func inferredTitle(from body: String) -> String? {
        let lines = body.components(separatedBy: .newlines)
        guard let first = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines), !first.isEmpty else {
            return nil
        }
        guard first.count <= 120, !first.contains("\n") else { return nil }
        let lower = first.lowercased()
        // Do not infer a bare URL as the note title.
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") {
            return nil
        }
        if first.hasPrefix("#") {
            let cleaned = first.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            return cleaned.isEmpty ? nil : cleaned
        }
        return first
    }

    private func bodyHasLeadingTitle(_ title: String, in body: String) -> Bool {
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmedBody.components(separatedBy: .newlines).first ?? ""
        let normalizedFirst = firstLine.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespacesAndNewlines))
        return normalizedFirst == title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func stripLeadingTitle(_ title: String, from body: String) -> String {
        var remainder = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if bodyHasLeadingTitle(title, in: remainder) {
            var lines = remainder.components(separatedBy: .newlines)
            lines.removeFirst()
            remainder = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return remainder
    }

    private func strippingLeadingTitle(_ title: String, from attributed: NSAttributedString) -> NSAttributedString {
        let full = attributed.string as NSString
        guard full.length > 0 else { return attributed }
        let firstParagraphRange = full.paragraphRange(for: NSRange(location: 0, length: 0))
        let firstLine = full.substring(with: firstParagraphRange)
            .trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespacesAndNewlines))
        guard firstLine == title.trimmingCharacters(in: .whitespacesAndNewlines) else { return attributed }

        let mutable = NSMutableAttributedString(attributedString: attributed)
        mutable.deleteCharacters(in: firstParagraphRange)
        while mutable.string.hasPrefix("\n") {
            mutable.deleteCharacters(in: NSRange(location: 0, length: 1))
        }
        return mutable
    }

    private func loadFirstAttributedContent(from providers: [NSItemProvider]) async -> (attributed: NSAttributedString, provider: NSItemProvider)? {
        let richTypes: [UTType] = [
            .rtf,
            .rtfd,
            .html,
            UTType("com.apple.flat-rtfd") ?? .rtfd
        ]

        for provider in providers {
            for type in richTypes {
                guard provider.hasItemConformingToTypeIdentifier(type.identifier) else { continue }
                if let attributed = await loadAttributedItem(from: provider, typeIdentifier: type.identifier) {
                    return (attributed, provider)
                }
            }
        }
        return nil
    }

    private func loadAttributedItem(from provider: NSItemProvider, typeIdentifier: String) async -> NSAttributedString? {
        do {
            let item = try await provider.loadItem(forTypeIdentifier: typeIdentifier)

            if let data = item as? Data,
               let attributed = ShareImportFormatting.attributedString(from: data, typeIdentifier: typeIdentifier) {
                return attributed
            }

            if let url = item as? URL {
                let didAccess = url.startAccessingSecurityScopedResource()
                defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

                if let data = try? Data(contentsOf: url),
                   let attributed = ShareImportFormatting.attributedString(from: data, typeIdentifier: typeIdentifier) {
                    return attributed
                }
            }
        } catch {
            return nil
        }
        return nil
    }

    private func loadFirstText(from providers: [NSItemProvider]) async -> (text: String, provider: NSItemProvider)? {
        for provider in providers {
            for type in [UTType.plainText, UTType.text] {
                guard provider.hasItemConformingToTypeIdentifier(type.identifier) else { continue }
                do {
                    let item = try await provider.loadItem(forTypeIdentifier: type.identifier)
                    if let string = item as? String {
                        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { return (trimmed, provider) }
                    }
                    if let url = item as? URL {
                        let didAccess = url.startAccessingSecurityScopedResource()
                        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

                        if let string = try? String(contentsOf: url, encoding: .utf8) {
                            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty { return (trimmed, provider) }
                        }
                    }
                } catch {
                    continue
                }
            }
        }
        return nil
    }

    private func loadFirstURLString(from providers: [NSItemProvider]) async -> (urlString: String, provider: NSItemProvider)? {
        for provider in providers {
            guard provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) else { continue }
            // Skip providers that are strictly local file URLs (not web URLs).
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                && !provider.registeredTypeIdentifiers.contains(UTType.url.identifier) {
                continue
            }
            do {
                let item = try await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
                if let url = item as? URL {
                    guard !url.isFileURL else { continue }
                    return (url.absoluteString, provider)
                }
                if let string = item as? String {
                    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    if let parsed = URL(string: trimmed), parsed.isFileURL { continue }
                    if trimmed.lowercased().hasPrefix("file://") { continue }
                    return (trimmed, provider)
                }
            } catch {
                continue
            }
        }
        return nil
    }

    private func safeFilename(_ filename: String) -> String {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return UUID().uuidString }
        return trimmed
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private func ensureAttachmentsDirectory(containerURL: URL) throws -> URL {
        let dir = containerURL.appendingPathComponent(attachmentsFolderName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func uniqueAttachmentFilename(base: String, fileExtension: String?) -> String {
        let id = UUID().uuidString
        let baseName = safeFilename(base)
        if let fileExtension, !fileExtension.isEmpty {
            return "\(baseName)-\(id).\(fileExtension)"
        }
        return "\(baseName)-\(id)"
    }

    private func saveDataToAttachments(
        data: Data,
        preferredFilename: String,
        fileExtension: String?,
        containerURL: URL
    ) throws -> (relativePath: String, filename: String) {
        let attachmentsDir = try ensureAttachmentsDirectory(containerURL: containerURL)
        let filename = uniqueAttachmentFilename(base: preferredFilename, fileExtension: fileExtension)
        let fileURL = attachmentsDir.appendingPathComponent(filename, isDirectory: false)
        try data.write(to: fileURL, options: [.atomic])
        let relativePath = "\(attachmentsFolderName)/\(filename)"
        recordStagedAttachment(relativePath: relativePath, containerURL: containerURL)
        return (relativePath: relativePath, filename: filename)
    }

    private enum AttachmentSaveOutcome {
        case saved(AttachmentItem)
        case tooLarge
        case none
    }

    /// Streams an image directly from its file representation via ImageIO downsampling inside an
    /// autoreleasepool so large photos (e.g. 48 MP ProRAW/HEIC) never exceed the 120 MB extension cap.
    private func saveFirstImage(from provider: NSItemProvider, containerURL: URL) async -> AttachmentSaveOutcome {
        guard provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { return .none }

        let fileOutcome: AttachmentSaveOutcome = await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] tempURL, _ in
                guard let self, let tempURL else {
                    continuation.resume(returning: .none)
                    return
                }
                let outcome: AttachmentSaveOutcome = autoreleasepool {
                    self.persistImageFileWithImageIO(at: tempURL, suggestedName: provider.suggestedName, containerURL: containerURL)
                }
                continuation.resume(returning: outcome)
            }
        }

        if case .none = fileOutcome {
            // Fallback for providers that only vend in-memory image data.
            return await withCheckedContinuation { continuation in
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, _ in
                    guard let self, let data, !data.isEmpty else {
                        continuation.resume(returning: .none)
                        return
                    }
                    let outcome: AttachmentSaveOutcome = autoreleasepool {
                        self.persistImageDataWithImageIO(data, suggestedName: provider.suggestedName, containerURL: containerURL)
                    }
                    continuation.resume(returning: outcome)
                }
            }
        }
        return fileOutcome
    }

    private func persistImageFileWithImageIO(
        at sourceURL: URL,
        suggestedName: String?,
        containerURL: URL
    ) -> AttachmentSaveOutcome {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer { if didAccess { sourceURL.stopAccessingSecurityScopedResource() } }

        let baseName = {
            let candidate = suggestedName ?? sourceURL.deletingPathExtension().lastPathComponent
            return candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Image" : candidate
        }()

        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let imageSource = CGImageSourceCreateWithURL(sourceURL as CFURL, sourceOptions as CFDictionary) else {
            return .none
        }

        let fileSize = (try? sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
        let props = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]
        let pixelWidth = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let pixelHeight = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let maxDim = max(pixelWidth, pixelHeight)

        let sourceTypeID = CGImageSourceGetType(imageSource) as String?
        let sourceUTType = sourceTypeID.flatMap { UTType($0) }
        let preferredExt = resolvedImageExtension(sourceURL: sourceURL, utType: sourceUTType)

        // Small, already-bounded JPEG/PNG/HEIC/GIF/WebP files can be copied directly without re-encoding.
        if fileSize <= maxDirectImageCopyBytes,
           maxDim > 0,
           maxDim <= Double(maxImagePixelDimension),
           let attachmentsDir = try? ensureAttachmentsDirectory(containerURL: containerURL) {
            let filename = uniqueAttachmentFilename(base: baseName, fileExtension: preferredExt)
            let destURL = attachmentsDir.appendingPathComponent(filename, isDirectory: false)
            do {
                try FileManager.default.copyItem(at: sourceURL, to: destURL)
                let relativePath = "\(attachmentsFolderName)/\(filename)"
                recordStagedAttachment(relativePath: relativePath, containerURL: containerURL)
                let uti = sourceUTType?.identifier ?? UTType.jpeg.identifier
                return .saved(AttachmentItem(
                    kind: .image,
                    text: nil,
                    relativePath: relativePath,
                    filename: filename,
                    uti: uti
                ))
            } catch {
                try? FileManager.default.removeItem(at: destURL)
            }
        }

        // Downsample and re-encode directly to disk via ImageIO without holding a full-res UIImage in RAM.
        return writeDownsampledJPEG(from: imageSource, baseName: baseName, containerURL: containerURL)
    }

    private func persistImageDataWithImageIO(
        _ data: Data,
        suggestedName: String?,
        containerURL: URL
    ) -> AttachmentSaveOutcome {
        guard data.count <= maxAttachmentBytes * 2 else { return .tooLarge }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let imageSource = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return .none
        }
        let baseName = (suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? suggestedName!
            : "Image"
        return writeDownsampledJPEG(from: imageSource, baseName: baseName, containerURL: containerURL)
    }

    private func writeDownsampledJPEG(
        from imageSource: CGImageSource,
        baseName: String,
        containerURL: URL
    ) -> AttachmentSaveOutcome {
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxImagePixelDimension)
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, thumbOptions as CFDictionary),
              let attachmentsDir = try? ensureAttachmentsDirectory(containerURL: containerURL) else {
            return .none
        }

        let filename = uniqueAttachmentFilename(base: baseName, fileExtension: "jpg")
        let destURL = attachmentsDir.appendingPathComponent(filename, isDirectory: false)

        for quality in [0.85, 0.65, 0.45] {
            try? FileManager.default.removeItem(at: destURL)
            guard let destination = CGImageDestinationCreateWithURL(
                destURL as CFURL,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                continue
            }
            let destProps: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
            CGImageDestinationAddImage(destination, cgImage, destProps as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { continue }

            let size = (try? destURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
            if size <= maxAttachmentBytes {
                let relativePath = "\(attachmentsFolderName)/\(filename)"
                recordStagedAttachment(relativePath: relativePath, containerURL: containerURL)
                return .saved(AttachmentItem(
                    kind: .image,
                    text: nil,
                    relativePath: relativePath,
                    filename: filename,
                    uti: UTType.jpeg.identifier
                ))
            }
        }

        try? FileManager.default.removeItem(at: destURL)
        return .tooLarge
    }

    private func resolvedImageExtension(sourceURL: URL, utType: UTType?) -> String {
        let allowedExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp"]
        let urlExt = sourceURL.pathExtension.lowercased()
        if allowedExtensions.contains(urlExt) {
            return urlExt == "jpeg" ? "jpg" : urlExt
        }
        if let preferred = utType?.preferredFilenameExtension?.lowercased(), allowedExtensions.contains(preferred) {
            return preferred == "jpeg" ? "jpg" : preferred
        }
        return "jpg"
    }

    /// Streams non-image files (PDFs, documents) directly from disk via `loadFileRepresentation`
    /// with a 20 MB cap so large shared files never load into extension memory.
    private func saveFirstFile(from provider: NSItemProvider, containerURL: URL) async -> AttachmentSaveOutcome {
        let typeToLoad: UTType?
        if provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
            typeToLoad = .pdf
        } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            typeToLoad = .fileURL
        } else {
            typeToLoad = nil
        }
        guard let typeToLoad else { return .none }

        return await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeToLoad.identifier) { [weak self] tempURL, _ in
                guard let self, let tempURL else {
                    continuation.resume(returning: .none)
                    return
                }
                let outcome: AttachmentSaveOutcome = autoreleasepool {
                    self.copyFileWithSizeCap(
                        at: tempURL,
                        suggestedName: provider.suggestedName,
                        fallbackExtension: typeToLoad == .pdf ? "pdf" : nil,
                        uti: typeToLoad.identifier,
                        containerURL: containerURL
                    )
                }
                continuation.resume(returning: outcome)
            }
        }
    }

    private func copyFileWithSizeCap(
        at sourceURL: URL,
        suggestedName: String?,
        fallbackExtension: String?,
        uti: String,
        containerURL: URL
    ) -> AttachmentSaveOutcome {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer { if didAccess { sourceURL.stopAccessingSecurityScopedResource() } }

        guard let values = try? sourceURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile != false,
              let fileSize = values.fileSize else {
            return .none
        }
        guard fileSize <= maxAttachmentBytes else {
            return .tooLarge
        }

        guard let attachmentsDir = try? ensureAttachmentsDirectory(containerURL: containerURL) else {
            return .none
        }

        let ext = sourceURL.pathExtension.isEmpty ? fallbackExtension : sourceURL.pathExtension
        let rawBase = suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName: String
        if let rawBase, !rawBase.isEmpty {
            baseName = (rawBase as NSString).deletingPathExtension
        } else {
            let fromURL = sourceURL.deletingPathExtension().lastPathComponent
            baseName = fromURL.isEmpty ? "Document" : fromURL
        }

        let filename = uniqueAttachmentFilename(base: baseName, fileExtension: ext)
        let destURL = attachmentsDir.appendingPathComponent(filename, isDirectory: false)
        do {
            try? FileManager.default.removeItem(at: destURL)
            try FileManager.default.copyItem(at: sourceURL, to: destURL)
            let relativePath = "\(attachmentsFolderName)/\(filename)"
            recordStagedAttachment(relativePath: relativePath, containerURL: containerURL)
            return .saved(AttachmentItem(
                kind: .file,
                text: nil,
                relativePath: relativePath,
                filename: filename,
                uti: uti
            ))
        } catch {
            try? FileManager.default.removeItem(at: destURL)
            return .none
        }
    }

    @MainActor
    private func presentSharePreview(
        containerURL: URL,
        title: String?,
        initialContent: String,
        extraURLString: String?,
        items: [AttachmentItem],
        richBody: NSAttributedString?,
        skippedOversizedCount: Int
    ) async {
        let view = SharePreviewView(
            initialTitle: title ?? "",
            initialContent: initialContent,
            containerURL: containerURL,
            items: items,
            skippedOversizedCount: skippedOversizedCount,
            onSave: { [weak self] finalTitle, finalContent in
                guard let self else { return }

                // If the user didn't edit the body, preserve the rich version with NSSecureCoding
                // and keep any accompanying shared URL as a dedicated `.url` item without duplication.
                var finalItems = items
                var content: String? = finalContent
                if let richBody,
                   finalContent.trimmingCharacters(in: .whitespacesAndNewlines) == initialContent.trimmingCharacters(in: .whitespacesAndNewlines),
                   let saved = try? self.archiveRichBody(richBody, containerURL: containerURL) {
                    finalItems.removeAll { $0.kind == .text || $0.kind == .url }
                    finalItems.insert(
                        AttachmentItem(kind: .rich, text: richBody.string, relativePath: saved.relativePath, filename: saved.filename, uti: nil),
                        at: 0
                    )
                    if let extraURL = extraURLString, !richBody.string.contains(extraURL) {
                        finalItems.insert(
                            AttachmentItem(kind: .url, text: extraURL, relativePath: nil, filename: nil, uti: UTType.url.identifier),
                            at: 1
                        )
                    }
                    content = nil
                }
                self.writePayloadAndFinish(containerURL: containerURL, title: finalTitle, content: content, items: finalItems)
            },
            onCancel: { [weak self] in
                self?.cleanupStagedAttachmentsIfUncommitted()
                self?.finish()
            }
        )

        let hostingController = UIHostingController(rootView: view)
        hostingController.view.backgroundColor = .clear

        self.addChild(hostingController)
        hostingController.view.frame = self.view.bounds
        hostingController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.view.addSubview(hostingController.view)
        hostingController.didMove(toParent: self)
    }

    private func archiveRichBody(_ attributed: NSAttributedString, containerURL: URL) throws -> (relativePath: String, filename: String) {
        let portable = ShareImportFormatting.prepareForSecureArchive(attributed)
        let data = try NSKeyedArchiver.archivedData(withRootObject: portable, requiringSecureCoding: true)
        return try saveDataToAttachments(data: data, preferredFilename: "RichNote", fileExtension: "richnote", containerURL: containerURL)
    }

    private func writePayloadAndFinish(containerURL: URL, title: String?, content: String?, items: [AttachmentItem]) {
        var finalItems = items
        if let textIndex = finalItems.firstIndex(where: { $0.kind == .text }) {
            if let content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finalItems[textIndex].text = content
            } else {
                finalItems.remove(at: textIndex)
            }
        } else if let content = content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalItems.append(AttachmentItem(kind: .text, text: content, relativePath: nil, filename: nil, uti: UTType.plainText.identifier))
        }

        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = PayloadV2(
            title: (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil,
            createdAt: Date(),
            items: finalItems
        )
        let dir = containerURL.appendingPathComponent(pendingPayloadDirectoryName, isDirectory: true)

        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let payloadURL = dir.appendingPathComponent(UUID().uuidString + ".json", isDirectory: false)

        do {
            let data = try JSONEncoder().encode(payload)
            let coordinator = NSFileCoordinator()
            var coordError: NSError?
            var writeError: Error?
            coordinator.coordinate(writingItemAt: payloadURL, options: .forReplacing, error: &coordError) { url in
                do {
                    try data.write(to: url, options: [.atomic])
                } catch {
                    writeError = error
                }
            }
            if let err = writeError ?? coordError {
                throw err
            }
            stagingLock.lock()
            didCommitPayload = true
            stagedAttachmentPaths.removeAll()
            stagingLock.unlock()
        } catch {
            cleanupStagedAttachmentsIfUncommitted()
            presentWriteFailure(error)
            return
        }

        openHostAppAndFinish()
    }

    /// Requests the system to open InkSlate if supported by the extension context, then completes cleanly.
    /// Avoids private responder-chain selectors (App Store 2.5.1 compliant); the main app also imports
    /// all pending App Group payloads automatically on launch and foreground.
    private func openHostAppAndFinish() {
        guard let url = URL(string: "inksln://import"), let context = extensionContext else {
            finish()
            return
        }

        context.open(url) { [weak self] _ in
            DispatchQueue.main.async {
                self?.finish()
            }
        }
    }

    private func presentWriteFailure(_ error: Error) {
        let alert = UIAlertController(
            title: "Couldn't save to InkSlate",
            message: "The shared content wasn't saved (\(error.localizedDescription)). Please try again.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in
            self?.finish()
        })
        present(alert, animated: true)
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}

struct SharePreviewView: View {
    @State var initialTitle: String
    @State var initialContent: String
    @State private var isSaving = false
    let containerURL: URL
    let items: [ShareViewController.AttachmentItem]
    let skippedOversizedCount: Int

    let onSave: (String, String) -> Void
    let onCancel: () -> Void

    private var hasAttachment: Bool {
        items.contains(where: { $0.kind == .image || $0.kind == .file })
    }

    private var canSave: Bool {
        !isSaving && (
            !initialTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !initialContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || hasAttachment
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                if skippedOversizedCount > 0 {
                    Section {
                        Label(
                            skippedOversizedCount == 1
                                ? "1 attachment was skipped because it exceeds the 20 MB limit."
                                : "\(skippedOversizedCount) attachments were skipped because they exceed the 20 MB limit.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    }
                }

                Section(header: Text("Title")) {
                    TextField("Optional title", text: $initialTitle)
                        .font(.headline)
                }

                Section(header: Text("Note Content")) {
                    TextEditor(text: $initialContent)
                        .frame(minHeight: 200)
                        .font(.body)
                }

                if hasAttachment {
                    Section(header: Text("Attachments")) {
                        ForEach(items.filter { $0.kind == .image || $0.kind == .file }, id: \.relativePath) { item in
                            HStack {
                                Image(systemName: item.kind == .image ? "photo" : "doc")
                                Text(item.filename ?? "Attachment")
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Save to InkSlate")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isSaving)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onCancel()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard canSave else { return }
                        isSaving = true
                        onSave(initialTitle, initialContent)
                    }
                    .disabled(!canSave)
                    .fontWeight(.bold)
                }
            }
        }
    }
}
