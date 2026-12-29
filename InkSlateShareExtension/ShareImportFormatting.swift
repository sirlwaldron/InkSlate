import Foundation
import UIKit
import UniformTypeIdentifiers

private extension NSAttributedString.Key {
    /// Must match `MarkdownSerialization` attribute keys in the main app target.
    static let inkSlateFontTraits = NSAttributedString.Key("inkSlateFontTraits")
    static let inkSlateFontSize = NSAttributedString.Key("inkSlateFontSize")
    static let inkSlateFontWeight = NSAttributedString.Key("inkSlateFontWeight")
}

/// Converts shared rich text (Apple Notes, Safari, etc.) into the attributed-string
/// conventions InkSlate's note editor uses: literal list markers ("• ", "1. "),
/// system fonts that keep size/bold/italic, and plain link/underline/strikethrough
/// attributes that survive `NSSecureCoding` archiving into the app group payload.
enum ShareImportFormatting {

    private static let maxRichDataBytes = 10 * 1024 * 1024

    static func attributedString(from data: Data, typeIdentifier: String) -> NSAttributedString? {
        guard !data.isEmpty, data.count <= maxRichDataBytes else { return nil }
        let type = UTType(typeIdentifier)

        if type == .html {
            // Never use NSAttributedString(.html) in a Share Extension: WebKit HTML parsing runs
            // on the main thread, risks blowing the 120 MB memory cap, and can trigger remote loads.
            return parseHTMLToAttributedString(from: data)
        }

        let options: [NSAttributedString.DocumentReadingOptionKey: Any] = {
            if type == .rtf {
                return [.documentType: NSAttributedString.DocumentType.rtf]
            }
            if type == .rtfd || typeIdentifier == "com.apple.flat-rtfd" {
                return [.documentType: NSAttributedString.DocumentType.rtfd]
            }
            return [:]
        }()

        guard !options.isEmpty else { return nil }
        return try? NSAttributedString(data: data, options: options, documentAttributes: nil)
    }

    /// Rebuilds the shared text using only attributes InkSlate's editor understands.
    /// List paragraphs (NSTextList) become literal "• " / "1. " markers, matching how
    /// the editor stores lists. Exotic fonts and private attributes from the source
    /// app are dropped so the result archives and unarchives cleanly.
    static func editorAttributedString(from attributed: NSAttributedString) -> NSAttributedString {
        guard attributed.length > 0 else { return NSAttributedString() }

        let result = NSMutableAttributedString()
        let full = attributed.string as NSString
        var index = 0
        var orderedCounters: [Int: Int] = [:]

        while index < attributed.length {
            let paragraphRange = full.paragraphRange(for: NSRange(location: index, length: 0))
            index = paragraphRange.location + paragraphRange.length

            let style = attributed.attribute(.paragraphStyle, at: paragraphRange.location, effectiveRange: nil) as? NSParagraphStyle
            let lists = style?.textLists ?? []
            if lists.isEmpty { orderedCounters.removeAll() }

            var marker = ""
            if let deepest = lists.last {
                let level = max(0, lists.count - 1)
                // Reset any deeper nested list counters when returning to an outer indent level.
                orderedCounters = orderedCounters.filter { $0.key <= level }
                let indent = String(repeating: "    ", count: level)
                if deepest.markerFormat == .decimal {
                    let next = (orderedCounters[level] ?? 0) + 1
                    orderedCounters[level] = next
                    marker = indent + "\(next). "
                } else {
                    orderedCounters.removeValue(forKey: level)
                    marker = indent + bulletMarker(forLevel: level)
                }
            }

            let paragraph = sanitizedParagraph(from: attributed, range: paragraphRange)

            if !marker.isEmpty {
                let markerFont = (paragraph.length > 0 ? paragraph.attribute(.font, at: 0, effectiveRange: nil) as? UIFont : nil)
                    ?? UIFont.preferredFont(forTextStyle: .body)
                result.append(NSAttributedString(string: marker, attributes: [.font: markerFont]))
            }
            result.append(paragraph)
        }

        return result
    }

    /// Strips UIKit-specific classes (`UIFont`, `UIColor`) into InkSlate's platform-neutral
    /// `NSNumber` font keys so the attributed string archives with `requiringSecureCoding: true`
    /// and unarchives cleanly on both iOS and macOS.
    static func prepareForSecureArchive(_ attributed: NSAttributedString) -> NSAttributedString {
        let clean = NSMutableAttributedString(string: attributed.string)
        let fullRange = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
            var portable: [NSAttributedString.Key: Any] = [:]

            if let font = attrs[.font] as? UIFont {
                let traits = font.fontDescriptor.symbolicTraits.rawValue
                portable[.inkSlateFontTraits] = NSNumber(value: traits)
                portable[.inkSlateFontSize] = NSNumber(value: Float(font.pointSize))
                let traitsDict = font.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
                if let weight = traitsDict?[.weight] as? CGFloat, weight != 0 {
                    portable[.inkSlateFontWeight] = NSNumber(value: Double(weight))
                }
            } else {
                if let traits = attrs[.inkSlateFontTraits] as? NSNumber {
                    portable[.inkSlateFontTraits] = traits
                }
                if let size = attrs[.inkSlateFontSize] as? NSNumber {
                    portable[.inkSlateFontSize] = size
                }
                if let weight = attrs[.inkSlateFontWeight] as? NSNumber {
                    portable[.inkSlateFontWeight] = weight
                }
            }

            if let link = attrs[.link] as? URL, isAllowedLinkURL(link) {
                portable[.link] = link
            } else if let linkStr = attrs[.link] as? String,
                      let url = URL(string: linkStr),
                      isAllowedLinkURL(url) {
                portable[.link] = url
            }

            if let underline = attrs[.underlineStyle] as? NSNumber, underline.intValue != 0 {
                portable[.underlineStyle] = underline
            }
            if let strike = attrs[.strikethroughStyle] as? NSNumber, strike.intValue != 0 {
                portable[.strikethroughStyle] = strike
            }

            if !portable.isEmpty {
                clean.setAttributes(portable, range: range)
            }
        }
        return clean
    }

    private static func isAllowedLinkURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https" || scheme == "mailto"
    }

    private static func bulletMarker(forLevel level: Int) -> String {
        if level <= 0 { return "• " }
        if level == 1 { return "◦ " }
        return "▪ "
    }

    private static func sanitizedParagraph(from attributed: NSAttributedString, range: NSRange) -> NSAttributedString {
        let out = NSMutableAttributedString()
        attributed.enumerateAttributes(in: range, options: []) { attrs, runRange, _ in
            let raw = (attributed.string as NSString).substring(with: runRange)
            let text = raw.replacingOccurrences(of: "\u{FFFC}", with: "")
            guard !text.isEmpty else { return }
            out.append(NSAttributedString(string: text, attributes: sanitizedAttributes(attrs)))
        }
        return out
    }

    private static func sanitizedAttributes(_ attrs: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        var clean: [NSAttributedString.Key: Any] = [:]

        let sourceFont = attrs[.font] as? UIFont
        let size = sourceFont?.pointSize ?? UIFont.preferredFont(forTextStyle: .body).pointSize
        var font = UIFont.systemFont(ofSize: size)
        if let sourceFont {
            var symbolic: UIFontDescriptor.SymbolicTraits = []
            let traits = sourceFont.fontDescriptor.symbolicTraits
            if traits.contains(.traitBold) || sourceFont.weight >= .semibold {
                symbolic.insert(.traitBold)
            }
            if traits.contains(.traitItalic) {
                symbolic.insert(.traitItalic)
            }
            if !symbolic.isEmpty, let descriptor = font.fontDescriptor.withSymbolicTraits(symbolic) {
                font = UIFont(descriptor: descriptor, size: size)
            }
        }
        clean[.font] = font

        if let link = attrs[.link] {
            if let url = link as? URL, isAllowedLinkURL(url) {
                clean[.link] = url
            } else if let string = link as? String, let url = URL(string: string), isAllowedLinkURL(url) {
                clean[.link] = url
            }
        }
        if let underline = attrs[.underlineStyle] as? NSNumber, underline.intValue != 0 {
            clean[.underlineStyle] = underline
        }
        if let strike = attrs[.strikethroughStyle] as? NSNumber, strike.intValue != 0 {
            clean[.strikethroughStyle] = strike
        }

        return clean
    }

    // MARK: - Lightweight Off-Main-Thread Safe HTML Parser (No WebKit)

    private struct HTMLStyleState {
        var boldDepth = 0
        var italicDepth = 0
        var underlineDepth = 0
        var strikeDepth = 0
        var headingLevel = 0
        var activeLink: URL?

        func makeAttributes(baseSize: CGFloat) -> [NSAttributedString.Key: Any] {
            let size: CGFloat
            var isBold = boldDepth > 0
            switch headingLevel {
            case 1:
                size = round(baseSize * 1.55)
                isBold = true
            case 2:
                size = round(baseSize * 1.30)
                isBold = true
            case 3:
                size = round(baseSize * 1.10)
                isBold = true
            default:
                size = baseSize
            }

            var font = UIFont.systemFont(ofSize: size)
            var symbolic: UIFontDescriptor.SymbolicTraits = []
            if isBold { symbolic.insert(.traitBold) }
            if italicDepth > 0 { symbolic.insert(.traitItalic) }
            if !symbolic.isEmpty, let desc = font.fontDescriptor.withSymbolicTraits(symbolic) {
                font = UIFont(descriptor: desc, size: size)
            }

            var attrs: [NSAttributedString.Key: Any] = [.font: font]
            if let link = activeLink {
                attrs[.link] = link
            }
            if underlineDepth > 0 {
                attrs[.underlineStyle] = NSNumber(value: NSUnderlineStyle.single.rawValue)
            }
            if strikeDepth > 0 {
                attrs[.strikethroughStyle] = NSNumber(value: NSUnderlineStyle.single.rawValue)
            }
            return attrs
        }
    }

    private struct ListContext {
        let ordered: Bool
        var counter: Int
    }

    private static func parseHTMLToAttributedString(from data: Data) -> NSAttributedString? {
        let rawHTML = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .isoLatin1)
        guard var html = rawHTML, !html.isEmpty else { return nil }

        // Remove non-content blocks and HTML comments before tokenizing.
        let stripPatterns = [
            "(?is)<!--.*?-->",
            "(?is)<script\\b[^>]*>.*?</script>",
            "(?is)<style\\b[^>]*>.*?</style>",
            "(?is)<head\\b[^>]*>.*?</head>",
            "(?is)<noscript\\b[^>]*>.*?</noscript>"
        ]
        for pattern in stripPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let ns = html as NSString
                html = regex.stringByReplacingMatches(in: html, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: "")
            }
        }

        let baseSize = UIFont.preferredFont(forTextStyle: .body).pointSize
        let result = NSMutableAttributedString()
        var state = HTMLStyleState()
        var listStack: [ListContext] = []
        var preformattedDepth = 0

        func ensureNewline(double: Bool = false) {
            let current = result.string
            guard !current.isEmpty else { return }
            if double {
                if current.hasSuffix("\n\n") { return }
                let add = current.hasSuffix("\n") ? "\n" : "\n\n"
                result.append(NSAttributedString(string: add, attributes: [.font: UIFont.systemFont(ofSize: baseSize)]))
            } else {
                if current.hasSuffix("\n") { return }
                result.append(NSAttributedString(string: "\n", attributes: [.font: UIFont.systemFont(ofSize: baseSize)]))
            }
        }

        func appendText(_ rawFragment: String) {
            let decoded = decodeHTMLEntities(rawFragment)
            let normalized: String
            if preformattedDepth > 0 {
                normalized = decoded.replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
            } else {
                let collapsed = decoded
                    .replacingOccurrences(of: "[\\r\\n\\t ]+", with: " ", options: .regularExpression)
                if collapsed == " " && (result.string.isEmpty || result.string.hasSuffix("\n") || result.string.hasSuffix(" ")) {
                    return
                }
                if (result.string.isEmpty || result.string.hasSuffix("\n")) && collapsed.hasPrefix(" ") {
                    normalized = String(collapsed.dropFirst())
                } else {
                    normalized = collapsed
                }
            }
            guard !normalized.isEmpty else { return }
            result.append(NSAttributedString(string: normalized, attributes: state.makeAttributes(baseSize: baseSize)))
        }

        let nsHTML = html as NSString
        var cursor = 0
        let length = nsHTML.length

        while cursor < length {
            let openRange = nsHTML.range(of: "<", options: [], range: NSRange(location: cursor, length: length - cursor))
            if openRange.location == NSNotFound {
                appendText(nsHTML.substring(from: cursor))
                break
            }

            if openRange.location > cursor {
                appendText(nsHTML.substring(with: NSRange(location: cursor, length: openRange.location - cursor)))
            }

            let closeRange = nsHTML.range(of: ">", options: [], range: NSRange(location: openRange.location + 1, length: length - (openRange.location + 1)))
            if closeRange.location == NSNotFound {
                appendText(nsHTML.substring(from: openRange.location))
                break
            }

            let tagInner = nsHTML.substring(with: NSRange(
                location: openRange.location + 1,
                length: closeRange.location - openRange.location - 1
            )).trimmingCharacters(in: .whitespacesAndNewlines)
            cursor = closeRange.location + 1

            guard !tagInner.isEmpty, !tagInner.hasPrefix("!") else { continue }

            let isClosing = tagInner.hasPrefix("/")
            let bodyTag = isClosing ? String(tagInner.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) : tagInner
            let tagName = bodyTag.split(whereSeparator: { $0.isWhitespace || $0 == "/" }).first.map { String($0).lowercased() } ?? ""

            switch tagName {
            case "br":
                result.append(NSAttributedString(string: "\n", attributes: [.font: UIFont.systemFont(ofSize: baseSize)]))
            case "p", "div", "section", "article", "blockquote", "tr":
                ensureNewline(double: tagName == "p" || tagName == "blockquote")
            case "h1":
                if isClosing {
                    state.headingLevel = 0
                    ensureNewline(double: true)
                } else {
                    ensureNewline(double: true)
                    state.headingLevel = 1
                }
            case "h2":
                if isClosing {
                    state.headingLevel = 0
                    ensureNewline(double: true)
                } else {
                    ensureNewline(double: true)
                    state.headingLevel = 2
                }
            case "h3", "h4", "h5", "h6":
                if isClosing {
                    state.headingLevel = 0
                    ensureNewline(double: true)
                } else {
                    ensureNewline(double: true)
                    state.headingLevel = 3
                }
            case "b", "strong":
                state.boldDepth = max(0, state.boldDepth + (isClosing ? -1 : 1))
            case "i", "em":
                state.italicDepth = max(0, state.italicDepth + (isClosing ? -1 : 1))
            case "u":
                state.underlineDepth = max(0, state.underlineDepth + (isClosing ? -1 : 1))
            case "s", "del", "strike":
                state.strikeDepth = max(0, state.strikeDepth + (isClosing ? -1 : 1))
            case "pre":
                preformattedDepth = max(0, preformattedDepth + (isClosing ? -1 : 1))
                ensureNewline(double: true)
            case "a":
                if isClosing {
                    state.activeLink = nil
                } else if let href = extractHref(from: bodyTag),
                          let url = URL(string: href),
                          isAllowedLinkURL(url) {
                    state.activeLink = url
                }
            case "ul":
                if isClosing {
                    if !listStack.isEmpty { listStack.removeLast() }
                    ensureNewline(double: listStack.isEmpty)
                } else {
                    ensureNewline(double: listStack.isEmpty)
                    listStack.append(ListContext(ordered: false, counter: 0))
                }
            case "ol":
                if isClosing {
                    if !listStack.isEmpty { listStack.removeLast() }
                    ensureNewline(double: listStack.isEmpty)
                } else {
                    ensureNewline(double: listStack.isEmpty)
                    listStack.append(ListContext(ordered: true, counter: 0))
                }
            case "li":
                if isClosing {
                    ensureNewline(double: false)
                } else {
                    ensureNewline(double: false)
                    let level = max(0, listStack.count - 1)
                    let indent = String(repeating: "    ", count: level)
                    let marker: String
                    if !listStack.isEmpty, listStack[listStack.count - 1].ordered {
                        listStack[listStack.count - 1].counter += 1
                        marker = indent + "\(listStack[listStack.count - 1].counter). "
                    } else {
                        marker = indent + bulletMarker(forLevel: level)
                    }
                    result.append(NSAttributedString(string: marker, attributes: [.font: UIFont.systemFont(ofSize: baseSize)]))
                }
            default:
                break
            }
        }

        // Trim leading/trailing blank lines.
        while result.string.hasPrefix("\n") || result.string.hasPrefix(" ") {
            result.deleteCharacters(in: NSRange(location: 0, length: 1))
        }
        while result.string.hasSuffix("\n") || result.string.hasSuffix(" ") {
            result.deleteCharacters(in: NSRange(location: result.length - 1, length: 1))
        }

        return result.length > 0 ? result : nil
    }

    private static func extractHref(from tagContent: String) -> String? {
        let pattern = "(?i)\\bhref\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'>]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = tagContent as NSString
        guard let match = regex.firstMatch(in: tagContent, options: [], range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        for group in 1...3 {
            let r = match.range(at: group)
            if r.location != NSNotFound, r.length > 0 {
                let raw = ns.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines)
                return decodeHTMLEntities(raw)
            }
        }
        return nil
    }

    private static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var output = input
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&mdash;", with: "—")
            .replacingOccurrences(of: "&ndash;", with: "–")
            .replacingOccurrences(of: "&hellip;", with: "…")

        // Numeric entities: decimal (&#123;) and hex (&#x1F600;).
        if let regex = try? NSRegularExpression(pattern: "&#(x[0-9A-Fa-f]+|[0-9]+);", options: []) {
            var ns = output as NSString
            let matches = regex.matches(in: output, options: [], range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                let token = ns.substring(with: match.range(at: 1))
                let codePoint: UInt32?
                if token.hasPrefix("x") || token.hasPrefix("X") {
                    codePoint = UInt32(token.dropFirst(), radix: 16)
                } else {
                    codePoint = UInt32(token, radix: 10)
                }
                if let cp = codePoint, let scalar = UnicodeScalar(cp) {
                    ns = ns.replacingCharacters(in: match.range, with: String(scalar)) as NSString
                }
            }
            output = ns as String
        }

        // Decode &amp; last so double-encoded entities like &amp;lt; decode cleanly once.
        return output.replacingOccurrences(of: "&amp;", with: "&")
    }
}

private extension UIFont {
    var weight: UIFont.Weight {
        let traits = fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
        guard let value = traits?[.weight] as? CGFloat else { return .regular }
        return UIFont.Weight(value)
    }
}
