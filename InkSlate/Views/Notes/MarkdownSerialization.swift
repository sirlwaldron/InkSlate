import Foundation
import os.log

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum EditorTheme {
    #if canImport(UIKit)
    static var baseFont: UIFont { UIFont.preferredFont(forTextStyle: .body) }
    static func font(size: CGFloat, weight: UIFont.Weight = .regular, italic: Bool = false) -> UIFont {
        var f = UIFont.systemFont(ofSize: size, weight: weight)
        if italic {
            let traits = f.fontDescriptor.symbolicTraits.union(.traitItalic)
            if let d = f.fontDescriptor.withSymbolicTraits(traits) {
                f = UIFont(descriptor: d, size: size)
            }
        }
        return f
    }
    static var textColor: UIColor { .label }
    static var linkColor: UIColor { .systemBlue }
    #elseif canImport(AppKit)
    static var baseFont: NSFont { NSFont.preferredFont(forTextStyle: .body) }
    static func font(size: CGFloat, weight: NSFont.Weight = .regular, italic: Bool = false) -> NSFont {
        var f = NSFont.systemFont(ofSize: size, weight: weight)
        if italic {
            let traits = f.fontDescriptor.symbolicTraits.union(.italic)
            let descriptor = f.fontDescriptor.withSymbolicTraits(traits)
            f = NSFont(descriptor: descriptor, size: size) ?? f
        }
        return f
    }
    static var textColor: NSColor { .labelColor }
    static var linkColor: NSColor { .linkColor }
    #endif
}

struct EditorContentParser {
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func deserialize(_ text: String, maxWidth: CGFloat) -> NSAttributedString {
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: EditorTheme.baseFont,
            .foregroundColor: EditorTheme.textColor
        ]
        let m = NSMutableAttributedString(string: text, attributes: baseAttrs)

        if let detector = linkDetector {
            let ns = text as NSString
            let full = NSRange(location: 0, length: ns.length)
            detector.enumerateMatches(in: text, options: [], range: full) { result, _, _ in
                guard let result, let url = result.url, result.range.length > 0 else { return }
                m.addAttribute(.link, value: url, range: result.range)
                m.addAttribute(.foregroundColor, value: EditorTheme.linkColor, range: result.range)
                m.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: result.range)
            }
        }

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        m.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: m.length))
        return m
    }
}


extension NSAttributedString.Key {
    static let inkSlateFontTraits = NSAttributedString.Key("inkSlateFontTraits")
    static let inkSlateFontSize = NSAttributedString.Key("inkSlateFontSize")
    static let inkSlateFontWeight = NSAttributedString.Key("inkSlateFontWeight")
    static let inkSlateFontScale = NSAttributedString.Key("inkSlateFontScale")
    static let inkSlateHeadingLevel = NSAttributedString.Key("inkSlateHeadingLevel")
    static let inkSlateFontSemibold = NSAttributedString.Key("inkSlateFontSemibold")
}

struct MarkdownSerialization {
    private static let attrPrefix = "⟪ATTR⟫"
    private static let attrSuffix = "⟪/ATTR⟫"
    /// Keep serialized base64 payload comfortably below CloudKit's 1 MB CKRecord limit.
    private static let maxArchiveEncodedBytes = 750 * 1024
    private static let serializationLog = Logger(subsystem: "com.lucas.InkSlateNew", category: "MarkdownSerialization")

    /// Platform-only or unsafe attributes stripped before cross-platform NSSecureCoding archiving.
    private static let platformStrippedKeys: [NSAttributedString.Key] = [
        .foregroundColor,
        .backgroundColor,
        .underlineColor,
        .strikethroughColor,
        .strokeColor,
        .shadow,
        .textEffect
    ]

    static var allowedUnarchiveClasses: [AnyClass] {
        var classes: [AnyClass] = [
            NSAttributedString.self,
            NSMutableAttributedString.self,
            NSURL.self,
            NSData.self,
            NSDictionary.self,
            NSMutableDictionary.self,
            NSString.self,
            NSNumber.self,
            NSParagraphStyle.self,
            NSMutableParagraphStyle.self,
            NSTextTab.self,
            NSTextList.self,
            NSShadow.self,
            NSTextAttachment.self,
            NSValue.self,
            NSArray.self,
            NSMutableArray.self
        ]
        #if canImport(UIKit)
        classes += [UIColor.self, UIFont.self, UIFontDescriptor.self, UIImage.self]
        #elseif canImport(AppKit)
        classes += [NSColor.self, NSFont.self, NSFontDescriptor.self, NSImage.self]
        #endif
        return classes
    }

    private static func isSecureCodableCrossPlatformValue(_ value: Any) -> Bool {
        #if canImport(UIKit)
        if value is UIColor || value is UIFont || value is UIFontDescriptor || value is UIImage {
            return false
        }
        #elseif canImport(AppKit)
        if value is NSColor || value is NSFont || value is NSFontDescriptor || value is NSImage {
            return false
        }
        #endif
        if let secureObj = value as? NSSecureCoding {
            return type(of: secureObj).supportsSecureCoding
        }
        if value is NSObject {
            return false
        }
        return true
    }

    private static func inferredHeadingLevel(scale: CGFloat, paragraphStyle: NSParagraphStyle?) -> Int? {
        let hasHeadingSpacing = (paragraphStyle?.paragraphSpacingBefore ?? 0) >= 2 && (paragraphStyle?.lineSpacing ?? 0) > 0
        if scale >= 1.42 { return 1 }
        if scale >= 1.22 { return 2 }
        if scale >= 1.07 && (hasHeadingSpacing || scale >= 1.09) { return 3 }
        return nil
    }

    static func prepareForArchiving(_ mutable: NSMutableAttributedString) {
        let range = NSRange(location: 0, length: mutable.length)
        let basePointSize = max(1, EditorTheme.baseFont.pointSize)

        mutable.enumerateAttributes(in: range, options: []) { attrs, r, _ in
            let paragraphStyle = attrs[.paragraphStyle] as? NSParagraphStyle

            #if canImport(UIKit)
            if let font = attrs[.font] as? UIFont {
                let symTraits = font.fontDescriptor.symbolicTraits
                let traits = symTraits.rawValue
                let scale = font.pointSize / basePointSize
                mutable.addAttribute(.inkSlateFontTraits, value: NSNumber(value: traits), range: r)
                mutable.addAttribute(.inkSlateFontSize, value: NSNumber(value: Float(font.pointSize)), range: r)
                mutable.addAttribute(.inkSlateFontScale, value: NSNumber(value: Double(scale)), range: r)

                let traitsDict = font.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
                let weightVal = traitsDict?[.weight] as? CGFloat
                if let weight = weightVal, abs(weight) > 0.005 {
                    mutable.addAttribute(.inkSlateFontWeight, value: NSNumber(value: Double(weight)), range: r)
                }
                if let weight = weightVal, !symTraits.contains(.traitBold), weight >= 0.23, weight < 0.36 {
                    mutable.addAttribute(.inkSlateFontSemibold, value: NSNumber(value: true), range: r)
                }
                if let heading = inferredHeadingLevel(scale: scale, paragraphStyle: paragraphStyle) {
                    mutable.addAttribute(.inkSlateHeadingLevel, value: NSNumber(value: heading), range: r)
                }
                mutable.removeAttribute(.font, range: r)
            }
            #elseif canImport(AppKit)
            if let font = attrs[.font] as? NSFont {
                let symTraits = font.fontDescriptor.symbolicTraits
                let traits = symTraits.rawValue
                let scale = font.pointSize / basePointSize
                mutable.addAttribute(.inkSlateFontTraits, value: NSNumber(value: traits), range: r)
                mutable.addAttribute(.inkSlateFontSize, value: NSNumber(value: Float(font.pointSize)), range: r)
                mutable.addAttribute(.inkSlateFontScale, value: NSNumber(value: Double(scale)), range: r)

                let traitsDict = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
                let weightVal = traitsDict?[.weight] as? CGFloat
                if let weight = weightVal, abs(weight) > 0.005 {
                    mutable.addAttribute(.inkSlateFontWeight, value: NSNumber(value: Double(weight)), range: r)
                }
                if let weight = weightVal, !symTraits.contains(.bold), weight >= 0.23, weight < 0.36 {
                    mutable.addAttribute(.inkSlateFontSemibold, value: NSNumber(value: true), range: r)
                }
                if let heading = inferredHeadingLevel(scale: scale, paragraphStyle: paragraphStyle) {
                    mutable.addAttribute(.inkSlateHeadingLevel, value: NSNumber(value: heading), range: r)
                }
                mutable.removeAttribute(.font, range: r)
            }
            #endif

            for key in platformStrippedKeys where attrs[key] != nil {
                mutable.removeAttribute(key, range: r)
            }

            if attrs[.attachment] != nil {
                if attrs[.inkSlateNotePhoto] == nil {
                    mutable.removeAttribute(.attachment, range: r)
                } else if let att = attrs[.attachment] as? NSTextAttachment,
                          att.image != nil || att.contents != nil || att.fileWrapper != nil {
                    let clean = NSTextAttachment()
                    clean.image = nil
                    clean.bounds = att.bounds
                    mutable.addAttribute(.attachment, value: clean, range: r)
                }
            }

            for (key, value) in attrs {
                if key == .font || platformStrippedKeys.contains(key) || key == .attachment {
                    continue
                }
                if !isSecureCodableCrossPlatformValue(value) {
                    mutable.removeAttribute(key, range: r)
                }
            }
        }
    }

    private static func slimArchiveAttributesIfNeeded(_ mutable: NSMutableAttributedString) {
        let range = NSRange(location: 0, length: mutable.length)
        mutable.enumerateAttributes(in: range, options: []) { attrs, r, _ in
            if let traitsNum = attrs[.inkSlateFontTraits] as? NSNumber, traitsNum.uint32Value == 0 {
                mutable.removeAttribute(.inkSlateFontTraits, range: r)
            }
            if let scaleNum = attrs[.inkSlateFontScale] as? NSNumber,
               abs(scaleNum.doubleValue - 1.0) < 0.04,
               attrs[.inkSlateHeadingLevel] == nil,
               attrs[.inkSlateFontWeight] == nil,
               attrs[.inkSlateFontSemibold] == nil {
                mutable.removeAttribute(.inkSlateFontScale, range: r)
                mutable.removeAttribute(.inkSlateFontSize, range: r)
            }
            if let ps = attrs[.paragraphStyle] as? NSParagraphStyle,
               ps.alignment == .natural || ps.alignment == .left,
               ps.lineSpacing == 0,
               ps.paragraphSpacingBefore == 0,
               ps.paragraphSpacing == 0,
               ps.textLists.isEmpty {
                mutable.removeAttribute(.paragraphStyle, range: r)
            }
        }
    }

    static func serialize(_ attributed: NSAttributedString, alreadyStripped: Bool = false) -> String {
        let forArchive: NSMutableAttributedString
        if alreadyStripped {
            forArchive = NSMutableAttributedString(attributedString: attributed)
        } else {
            forArchive = NSMutableAttributedString(attributedString: NotePhotoAttachment.stripHeavyImagesForPersistence(attributed))
        }
        prepareForArchiving(forArchive)
        let plain = plainTextRepresentation(of: attributed)

        do {
            var data = try NSKeyedArchiver.archivedData(withRootObject: forArchive, requiringSecureCoding: true)
            var encoded = data.base64EncodedString()
            if encoded.utf8.count > maxArchiveEncodedBytes {
                slimArchiveAttributesIfNeeded(forArchive)
                data = try NSKeyedArchiver.archivedData(withRootObject: forArchive, requiringSecureCoding: true)
                encoded = data.base64EncodedString()
            }
            if encoded.utf8.count > maxArchiveEncodedBytes {
                serializationLog.error("Rich note archive exceeded 750 KB limit (\(encoded.utf8.count, privacy: .public) bytes); falling back to plain text.")
                return plain
            }
            return attrPrefix + encoded + attrSuffix + plain
        } catch {
            serializationLog.error("Rich note serialize failed; falling back to plain text. \(error.localizedDescription, privacy: .public)")
            return plain
        }
    }

    static func deserialize(_ text: String, maxWidth: CGFloat) -> (NSAttributedString, String)? {
        guard let components = components(from: text) else {
            return nil
        }

        let base64 = components.base64
        let plainText = components.plainText
        guard let data = Data(base64Encoded: base64) else {
            return (EditorContentParser.deserialize(plainText, maxWidth: maxWidth), plainText)
        }

        do {
            guard let attributed = try NSKeyedUnarchiver.unarchivedObject(ofClasses: allowedUnarchiveClasses, from: data) as? NSAttributedString else {
                return (EditorContentParser.deserialize(plainText, maxWidth: maxWidth), plainText)
            }

            let mutable = NSMutableAttributedString(attributedString: attributed)
            restoreFontAttributes(in: mutable)
            let fullRange = NSRange(location: 0, length: mutable.length)
            mutable.enumerateAttribute(.inkSlateNotePhoto, in: fullRange, options: []) { value, range, _ in
                guard value != nil, range.length > 0,
                      let att = mutable.attribute(.attachment, at: range.location, effectiveRange: nil) as? NSTextAttachment
                else { return }
                if att.image == nil {
                    att.image = NotePhotoAttachment.placeholderImage
                }
            }
            return (mutable, plainText)
        } catch {
            serializationLog.error("Rich note deserialize failed; falling back to plain text. \(error.localizedDescription, privacy: .public)")
            return (EditorContentParser.deserialize(plainText, maxWidth: maxWidth), plainText)
        }
    }

    static func plainText(from serialized: String) -> String {
        if let components = components(from: serialized) {
            return components.plainText
        }
        return serialized
            .replacingOccurrences(of: "\u{FFFC}", with: " ")
            .trimmingCharacters(in: .newlines)
    }

    /// Cheap plain-text extraction for search: skips the base64 archive so queries
    /// never match encoded formatting data. Legacy (unserialized) content is returned as-is.
    static func searchablePlainText(from serialized: String) -> String {
        components(from: serialized)?.plainText ?? serialized
    }

    static func archiveBase64(from text: String) -> String? {
        components(from: text)?.base64
    }

    private static func components(from text: String) -> (base64: String, plainText: String)? {
        guard text.hasPrefix(attrPrefix) else { return nil }
        let bodyStart = text.index(text.startIndex, offsetBy: attrPrefix.count)
        guard let suffixRange = text.range(of: attrSuffix, range: bodyStart..<text.endIndex) else {
            return nil
        }

        let base64 = String(text[bodyStart..<suffixRange.lowerBound])
        let plain = String(text[suffixRange.upperBound...])
        return (base64, plain)
    }

    static func plainTextRepresentation(of attributed: NSAttributedString) -> String {
        guard attributed.length > 0 else { return "" }
        let full = attributed.string as NSString
        var result = ""
        var idx = 0
        var orderedCounter = 0
        while idx < attributed.length {
            let paraRange = full.paragraphRange(for: NSRange(location: idx, length: 0))
            let rawParagraph = full.substring(with: paraRange)
            let lineContent = rawParagraph
                .replacingOccurrences(of: "\u{FFFC}", with: " ")
                .trimmingCharacters(in: .newlines)
            let ps = attributed.attribute(.paragraphStyle, at: paraRange.location, effectiveRange: nil) as? NSParagraphStyle
            if let lists = ps?.textLists, let deepest = lists.last {
                let isOrdered = deepest.markerFormat == .decimal
                if isOrdered {
                    orderedCounter += 1
                    result += "\(orderedCounter). " + lineContent + "\n"
                } else {
                    orderedCounter = 0
                    result += "• " + lineContent + "\n"
                }
            } else {
                orderedCounter = 0
                result += rawParagraph.replacingOccurrences(of: "\u{FFFC}", with: " ")
            }
            idx = paraRange.location + paraRange.length
        }
        return result.trimmingCharacters(in: .newlines)
    }

    private static func headingPointSize(for level: Int, base: CGFloat) -> CGFloat {
        switch level {
        case 1: return round(base * 1.55)
        case 2: return round(base * 1.30)
        case 3: return round(base * 1.12)
        default: return base
        }
    }

    private static func restoreFontAttributes(in mutable: NSMutableAttributedString) {
        let range = NSRange(location: 0, length: mutable.length)
        let basePointSize = EditorTheme.baseFont.pointSize

        mutable.enumerateAttributes(in: range, options: []) { attrs, r, _ in
            var restoredFont: Any? = nil
            var restoredColor: Any? = EditorTheme.textColor

            if attrs[.link] != nil {
                restoredColor = EditorTheme.linkColor
            }

            let headingLevel = (attrs[.inkSlateHeadingLevel] as? NSNumber)?.intValue
            let scaleNum = attrs[.inkSlateFontScale] as? NSNumber
            let sizeNum = attrs[.inkSlateFontSize] as? NSNumber
            let weightNum = attrs[.inkSlateFontWeight] as? NSNumber
            let semiboldFlag = (attrs[.inkSlateFontSemibold] as? NSNumber)?.boolValue == true
            let traitsRaw = (attrs[.inkSlateFontTraits] as? NSNumber)?.uint32Value ?? 0

            let hasFontMetadata = headingLevel != nil || scaleNum != nil || sizeNum != nil
                || weightNum != nil || semiboldFlag || attrs[.inkSlateFontTraits] != nil

            if hasFontMetadata {
                let targetSize: CGFloat
                if let h = headingLevel, h >= 1, h <= 3 {
                    targetSize = headingPointSize(for: h, base: basePointSize)
                } else if let scaleNum {
                    let scale = CGFloat(scaleNum.doubleValue)
                    if abs(scale - 1.0) < 0.04 {
                        targetSize = basePointSize
                    } else {
                        targetSize = max(10, round(basePointSize * scale))
                    }
                } else if let sizeNum {
                    let legacySize = CGFloat(sizeNum.floatValue)
                    let ps = attrs[.paragraphStyle] as? NSParagraphStyle
                    let hasHeadingSpacing = (ps?.paragraphSpacingBefore ?? 0) >= 2 && (ps?.lineSpacing ?? 0) > 0
                    // Legacy iOS archives saved 17pt body text without a relative scale key; avoid
                    // misinterpreting iOS body text as an H2 heading on macOS (13pt base).
                    if !hasHeadingSpacing && abs(legacySize - 17.0) < 0.6 && basePointSize < 15.0 {
                        targetSize = basePointSize
                    } else {
                        targetSize = max(10, legacySize)
                    }
                } else {
                    targetSize = basePointSize
                }

                #if canImport(UIKit)
                let symTraits = UIFontDescriptor.SymbolicTraits(rawValue: traitsRaw)
                let isBold = symTraits.contains(.traitBold)
                let isItalic = symTraits.contains(.traitItalic)
                let weight: UIFont.Weight
                if isBold {
                    weight = .bold
                } else if semiboldFlag {
                    weight = .semibold
                } else if let weightNum {
                    let rawW = CGFloat(weightNum.doubleValue)
                    if rawW >= 0.36 {
                        weight = .bold
                    } else if rawW >= 0.23 {
                        weight = .semibold
                    } else if rawW >= 0.12 {
                        weight = .medium
                    } else {
                        weight = UIFont.Weight(rawValue: rawW)
                    }
                } else if headingLevel == 1 {
                    weight = .bold
                } else if headingLevel == 2 || headingLevel == 3 {
                    weight = .semibold
                } else {
                    weight = .regular
                }

                if !isBold && !isItalic && weight == .regular && abs(targetSize - basePointSize) < 0.01 {
                    restoredFont = EditorTheme.baseFont
                } else {
                    restoredFont = EditorTheme.font(size: targetSize, weight: weight, italic: isItalic)
                }
                #elseif canImport(AppKit)
                let symTraits = NSFontDescriptor.SymbolicTraits(rawValue: traitsRaw)
                let isBold = symTraits.contains(.bold)
                let isItalic = symTraits.contains(.italic)
                let weight: NSFont.Weight
                if isBold {
                    weight = .bold
                } else if semiboldFlag {
                    weight = .semibold
                } else if let weightNum {
                    let rawW = CGFloat(weightNum.doubleValue)
                    if rawW >= 0.36 {
                        weight = .bold
                    } else if rawW >= 0.23 {
                        weight = .semibold
                    } else if rawW >= 0.12 {
                        weight = .medium
                    } else {
                        weight = NSFont.Weight(rawValue: rawW)
                    }
                } else if headingLevel == 1 {
                    weight = .bold
                } else if headingLevel == 2 || headingLevel == 3 {
                    weight = .semibold
                } else {
                    weight = .regular
                }

                if !isBold && !isItalic && weight == .regular && abs(targetSize - basePointSize) < 0.01 {
                    restoredFont = EditorTheme.baseFont
                } else {
                    restoredFont = EditorTheme.font(size: targetSize, weight: weight, italic: isItalic)
                }
                #endif
            }

            if let rf = restoredFont {
                mutable.addAttribute(.font, value: rf, range: r)
                mutable.removeAttribute(.inkSlateFontTraits, range: r)
                mutable.removeAttribute(.inkSlateFontSize, range: r)
                mutable.removeAttribute(.inkSlateFontWeight, range: r)
                mutable.removeAttribute(.inkSlateFontScale, range: r)
                mutable.removeAttribute(.inkSlateHeadingLevel, range: r)
                mutable.removeAttribute(.inkSlateFontSemibold, range: r)
            } else {
                #if canImport(UIKit)
                if attrs[.font] as? UIFont == nil {
                    mutable.addAttribute(.font, value: EditorTheme.baseFont, range: r)
                }
                #elseif canImport(AppKit)
                if attrs[.font] as? NSFont == nil {
                    mutable.addAttribute(.font, value: EditorTheme.baseFont, range: r)
                }
                #endif
            }

            if let rc = restoredColor {
                mutable.addAttribute(.foregroundColor, value: rc, range: r)
            }
        }
    }
}
