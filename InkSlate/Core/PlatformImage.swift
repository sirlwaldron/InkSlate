import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

#if canImport(UIKit)
import UIKit
public typealias PlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
public typealias PlatformImage = NSImage
#endif

// MARK: - Screen Metrics & Image Decoding

@MainActor
var platformScreenWidth: CGFloat {
    #if canImport(UIKit)
    // UIScreen.main is deprecated; use the active window scene's screen instead.
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    return scene?.screen.bounds.width ?? 390
    #elseif canImport(AppKit)
    return NSScreen.main?.visibleFrame.width ?? 800
    #else
    return 800
    #endif
}

func platformImage(from data: Data) -> PlatformImage? {
    #if canImport(UIKit)
    return UIImage(data: data)
    #elseif canImport(AppKit)
    return NSImage(data: data)
    #else
    return nil
    #endif
}

/// Decodes a downsampled image from raw image bytes using ImageIO without decoding the full bitmap into memory.
func inkSlateDownsampledImage(from data: Data, maxPixelSize: CGFloat) -> PlatformImage? {
    guard maxPixelSize.isFinite, maxPixelSize > 0 else { return nil }
    let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
        return nil
    }
    return inkSlateCreateDownsampledImage(from: source, maxPixelSize: maxPixelSize)
}

/// Decodes a downsampled image directly from a file URL using ImageIO without decoding the full bitmap into memory.
func inkSlateDownsampledImage(at url: URL, maxPixelSize: CGFloat) -> PlatformImage? {
    guard maxPixelSize.isFinite, maxPixelSize > 0 else { return nil }
    let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
        return nil
    }
    return inkSlateCreateDownsampledImage(from: source, maxPixelSize: maxPixelSize)
}

private func inkSlateCreateDownsampledImage(from source: CGImageSource, maxPixelSize: CGFloat) -> PlatformImage? {
    let downsampleOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: max(1, Int(ceil(maxPixelSize)))
    ]
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, downsampleOptions as CFDictionary) else {
        return nil
    }
    #if canImport(UIKit)
    return UIImage(cgImage: cgImage)
    #elseif canImport(AppKit)
    return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    #else
    return nil
    #endif
}

// MARK: - SwiftUI Image from PlatformImage

extension Image {
    init(platformImage: PlatformImage) {
        #if canImport(UIKit)
        self.init(uiImage: platformImage)
        #elseif canImport(AppKit)
        self.init(nsImage: platformImage)
        #else
        self.init(systemName: "photo")
        #endif
    }
}

// MARK: - Shared CoreGraphics / ImageIO JPEG Pipeline

private func inkSlateCGImageHasAlpha(_ cgImage: CGImage) -> Bool {
    switch cgImage.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast:
        return false
    default:
        return true
    }
}

private func inkSlateOutputColorSpace(for cgImage: CGImage) -> CGColorSpace {
    if let space = cgImage.colorSpace, space.model == .rgb, space.supportsOutput {
        return space
    }
    return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
}

/// Produces an opaque (alpha flattened onto white) CGImage scaled so its largest pixel dimension
/// does not exceed `maxDimension`, preserving RGB/Display P3 color profiles when supported.
private func inkSlatePrepareOpaqueCGImage(_ cgImage: CGImage, maxDimension: CGFloat) -> CGImage? {
    guard maxDimension.isFinite, maxDimension > 0 else { return nil }
    let srcWidth = cgImage.width
    let srcHeight = cgImage.height
    guard srcWidth > 0, srcHeight > 0 else { return nil }

    let maxSrcDim = CGFloat(max(srcWidth, srcHeight))
    let needsResize = maxSrcDim > maxDimension
    let needsFlatten = inkSlateCGImageHasAlpha(cgImage)

    if !needsResize && !needsFlatten {
        return cgImage
    }

    let scale = needsResize ? (maxDimension / maxSrcDim) : 1.0
    let targetWidth = max(1, Int(floor(CGFloat(srcWidth) * scale)))
    let targetHeight = max(1, Int(floor(CGFloat(srcHeight) * scale)))

    let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
    let preferredSpace = inkSlateOutputColorSpace(for: cgImage)
    let fallbackSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    let context = CGContext(
        data: nil,
        width: targetWidth,
        height: targetHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: preferredSpace,
        bitmapInfo: bitmapInfo
    ) ?? CGContext(
        data: nil,
        width: targetWidth,
        height: targetHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: fallbackSpace,
        bitmapInfo: bitmapInfo
    )

    guard let ctx = context else { return nil }
    ctx.interpolationQuality = .high
    let rect = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
    ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    ctx.fill(rect)
    ctx.draw(cgImage, in: rect)
    return ctx.makeImage()
}

private func inkSlateEncodeImage(_ cgImage: CGImage, typeIdentifier: CFString, quality: CGFloat? = nil) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        data as CFMutableData,
        typeIdentifier,
        1,
        nil
    ) else {
        return nil
    }
    if let quality {
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
    } else {
        CGImageDestinationAddImage(destination, cgImage, nil)
    }
    guard CGImageDestinationFinalize(destination) else {
        return nil
    }
    return data as Data
}

private func inkSlateEncodeJPEG(_ cgImage: CGImage, quality: CGFloat) -> Data? {
    inkSlateEncodeImage(cgImage, typeIdentifier: UTType.jpeg.identifier as CFString, quality: quality)
}

/// Fast JPEG encoder that fits within `maxBytes` using single-step pixel sizing and binary search
/// over quality / targeted area-ratio downscaling (at most ~6-7 encodes total).
private func inkSlateFitCGImageToJPEG(_ sourceCG: CGImage, maxBytes: Int) -> Data? {
    guard maxBytes > 0 else { return nil }
    let maxDimensionCap: CGFloat = 3600

    guard let baseCG = inkSlatePrepareOpaqueCGImage(sourceCG, maxDimension: maxDimensionCap) else {
        return nil
    }

    // Encode #1: High quality at capped pixel dimensions.
    let highQ: CGFloat = 0.82
    guard let highData = inkSlateEncodeJPEG(baseCG, quality: highQ) else { return nil }
    if highData.count <= maxBytes {
        return highData
    }

    // Encode #2: Check lower quality bound at current pixel dimensions.
    let lowQ: CGFloat = 0.36
    guard let lowData = inkSlateEncodeJPEG(baseCG, quality: lowQ) else { return nil }
    if lowData.count <= maxBytes {
        // Binary search quality in [lowQ, highQ] (4 iterations -> <= 6 encodes total).
        var lo = lowQ
        var hi = highQ
        var best = lowData
        for _ in 0..<4 {
            let mid = (lo + hi) * 0.5
            if let midData = inkSlateEncodeJPEG(baseCG, quality: mid), midData.count <= maxBytes {
                best = midData
                lo = mid
            } else {
                hi = mid
            }
        }
        return best
    }

    // Even at lowQ, base pixel dimensions exceed maxBytes: jump directly to estimated pixel scale.
    let baseMaxDim = CGFloat(max(baseCG.width, baseCG.height))
    let initialScale = min(0.85, max(0.15, sqrt(CGFloat(maxBytes) / CGFloat(max(1, lowData.count))) * 0.92))
    var targetMaxDim = max(256, floor(baseMaxDim * initialScale))

    for _ in 0..<2 {
        guard let scaledCG = inkSlatePrepareOpaqueCGImage(baseCG, maxDimension: targetMaxDim) else {
            break
        }
        if let d = inkSlateEncodeJPEG(scaledCG, quality: 0.68), d.count <= maxBytes {
            if let better = inkSlateEncodeJPEG(scaledCG, quality: 0.78), better.count <= maxBytes {
                return better
            }
            return d
        }
        if let d = inkSlateEncodeJPEG(scaledCG, quality: 0.42) {
            if d.count <= maxBytes {
                if let better = inkSlateEncodeJPEG(scaledCG, quality: 0.55), better.count <= maxBytes {
                    return better
                }
                return d
            }
            let refinedScale = min(0.75, max(0.25, sqrt(CGFloat(maxBytes) / CGFloat(max(1, d.count))) * 0.85))
            let nextDim = max(256, floor(targetMaxDim * refinedScale))
            if nextDim >= targetMaxDim { break }
            targetMaxDim = nextDim
        } else {
            break
        }
    }

    let finalDim = min(1600, targetMaxDim)
    if let tinyCG = inkSlatePrepareOpaqueCGImage(baseCG, maxDimension: finalDim),
       let tinyData = inkSlateEncodeJPEG(tinyCG, quality: 0.30),
       tinyData.count <= maxBytes {
        return tinyData
    }
    return nil
}

// MARK: - NSImage JPEG/PNG helpers (macOS)

#if canImport(AppKit)
extension NSImage {
    func jpegData(compressionQuality: CGFloat) -> Data? {
        if let cgImage = cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let opaqueCG = inkSlatePrepareOpaqueCGImage(
                cgImage,
                maxDimension: CGFloat(max(cgImage.width, cgImage.height))
            ) ?? cgImage
            if let data = inkSlateEncodeJPEG(opaqueCG, quality: compressionQuality) {
                return data
            }
        }
        guard let tiff = tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: compressionQuality])
    }

    func pngData() -> Data? {
        if let cgImage = cgImage(forProposedRect: nil, context: nil, hints: nil),
           let data = inkSlateEncodeImage(cgImage, typeIdentifier: UTType.png.identifier as CFString) {
            return data
        }
        guard let tiff = tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }

    func inkSlateJPEGDataFitting(maxBytes: Int) -> Data? {
        guard let cgImage = cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        return inkSlateFitCGImageToJPEG(cgImage, maxBytes: maxBytes)
    }
}
#endif

// MARK: - UIImage JPEG helpers (iOS)

#if canImport(UIKit)
extension UIImage {
    /// Returns JPEG data that fits within `maxBytes` using true pixel dimensions,
    /// white-flattened alpha, and fast single-step sizing + quality binary search.
    func inkSlateJPEGDataFitting(maxBytes: Int) -> Data? {
        guard let orientedCG = inkSlateOrientedPixelCGImage(maxDimensionCap: 3600) else {
            return nil
        }
        return inkSlateFitCGImageToJPEG(orientedCG, maxBytes: maxBytes)
    }

    /// Resolves an `.up`-oriented CGImage in true pixel dimensions (capped at `maxDimensionCap`).
    private func inkSlateOrientedPixelCGImage(maxDimensionCap: CGFloat) -> CGImage? {
        if imageOrientation == .up, let cg = cgImage {
            return cg
        }

        let pixelWidth: CGFloat
        let pixelHeight: CGFloat
        if let cg = cgImage {
            switch imageOrientation {
            case .left, .leftMirrored, .right, .rightMirrored:
                pixelWidth = CGFloat(cg.height)
                pixelHeight = CGFloat(cg.width)
            default:
                pixelWidth = CGFloat(cg.width)
                pixelHeight = CGFloat(cg.height)
            }
        } else {
            pixelWidth = max(1, (size.width * scale).rounded())
            pixelHeight = max(1, (size.height * scale).rounded())
        }

        let maxDim = max(pixelWidth, pixelHeight)
        guard maxDim > 0 else { return nil }
        let ratio = maxDim > maxDimensionCap ? (maxDimensionCap / maxDim) : 1.0
        let targetSize = CGSize(
            width: max(1, floor(pixelWidth * ratio)),
            height: max(1, floor(pixelHeight * ratio))
        )

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: targetSize, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))
            draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.cgImage
    }
}
#endif
