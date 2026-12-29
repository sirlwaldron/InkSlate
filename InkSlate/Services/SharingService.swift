import SwiftUI
import UniformTypeIdentifiers
import Combine

#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
import CoreText
#endif

// MARK: - Sharing Service
class SharingService: ObservableObject {
    static let shared = SharingService()

    private init() {}

    #if canImport(UIKit)
    func shareNote(_ note: Notes, from view: UIViewController) {
        let activityViewController = UIActivityViewController(
            activityItems: [plainBody(of: note)],
            applicationActivities: nil
        )
        if let popover = activityViewController.popoverPresentationController {
            popover.sourceView = view.view
            popover.sourceRect = CGRect(x: view.view.bounds.midX, y: view.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        view.present(activityViewController, animated: true)
    }
    #endif

    /// `Notes.content` is an archived rich-text payload (`⟪ATTR⟫<base64>⟪/ATTR⟫plain text`).
    /// Exports must use the plain text, otherwise the base64 blob ends up in the shared file.
    func plainBody(of note: Notes) -> String {
        MarkdownSerialization.plainText(from: note.content ?? "")
    }

    func exportAsHTML(_ note: Notes) -> String {
        let titleEsc = escapingHTML(note.title ?? "Untitled Note")
        let bodyHTML: String
        if let rich = deserializedRichBody(of: note) {
            bodyHTML = attributedStringToHTML(rich)
        } else {
            bodyHTML = markdownToHTML(plainBody(of: note))
        }
        return """
        <!DOCTYPE html>
        <html>
        <head>
            <meta charset="UTF-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <title>\(titleEsc)</title>
            <style>
                body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif; line-height: 1.6; max-width: 800px; margin: 0 auto; padding: 20px; color: #1c1c1e; }
                h1, h2, h3 { color: #111; margin-top: 1.2em; margin-bottom: 0.4em; }
                p { margin: 0.6em 0; }
                ul, ol { margin: 0.6em 0; padding-left: 1.6em; }
                li { margin: 0.25em 0; }
                code { background: #f4f4f4; padding: 2px 4px; border-radius: 3px; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
                pre { background: #f4f4f4; padding: 12px; border-radius: 6px; overflow-x: auto; }
                pre code { background: transparent; padding: 0; }
                blockquote { border-left: 4px solid #ddd; margin: 0.8em 0; padding-left: 16px; color: #555; }
                blockquote p { margin: 0.25em 0; }
                a { color: #007aff; }
            </style>
        </head>
        <body>
            <h1>\(titleEsc)</h1>
            \(bodyHTML)
        </body>
        </html>
        """
    }

    func exportAsMarkdown(_ note: Notes) -> String {
        let title = note.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bodyMarkdown: String
        if let rich = deserializedRichBody(of: note) {
            bodyMarkdown = attributedStringToMarkdown(rich)
        } else {
            bodyMarkdown = plainBody(of: note)
        }
        if title.isEmpty {
            return bodyMarkdown
        }
        if bodyMarkdown.isEmpty {
            return "# \(title)"
        }
        return "# \(title)\n\n\(bodyMarkdown)"
    }

    func exportHTMLToTemporaryFile(_ note: Notes) -> URL? {
        let html = exportAsHTML(note)
        return writeTemporaryExport(Data(html.utf8), for: note, fileExtension: "html", label: "HTML")
    }

    func exportMarkdownToTemporaryFile(_ note: Notes) -> URL? {
        let markdown = exportAsMarkdown(note)
        return writeTemporaryExport(Data(markdown.utf8), for: note, fileExtension: "md", label: "Markdown")
    }

    func exportAsPDF(_ note: Notes) -> Data? {
        #if canImport(UIKit)
        let html = exportAsHTML(note)
        let printFormatter = UIMarkupTextPrintFormatter(markupText: html)
        let renderer = UIPrintPageRenderer()
        renderer.addPrintFormatter(printFormatter, startingAtPageAt: 0)
        let paperRect = CGRect(x: 0, y: 0, width: 595, height: 842)
        let printableRect = paperRect.insetBy(dx: 36, dy: 36)
        renderer.setValue(NSValue(cgRect: paperRect), forKey: "paperRect")
        renderer.setValue(NSValue(cgRect: printableRect), forKey: "printableRect")
        let pdfData = NSMutableData()
        UIGraphicsBeginPDFContextToData(pdfData, paperRect, nil)
        let pageCount = max(1, renderer.numberOfPages)
        renderer.prepare(forDrawingPages: NSRange(location: 0, length: pageCount))
        for page in 0..<pageCount {
            UIGraphicsBeginPDFPage()
            renderer.drawPage(at: page, in: UIGraphicsGetPDFContextBounds())
        }
        UIGraphicsEndPDFContext()
        guard pdfData.length > 0 else {
            ErrorHandlingService.shared.reportOperationFailure(
                module: "Notes",
                detail: "Couldn't render PDF for export."
            )
            return nil
        }
        return pdfData as Data
        #elseif canImport(AppKit)
        let html = exportAsHTML(note)
        let attributed: NSAttributedString
        if Thread.isMainThread,
           let parsed = NSAttributedString(
               html: Data(html.utf8),
               options: [
                   .documentType: NSAttributedString.DocumentType.html,
                   .characterEncoding: String.Encoding.utf8.rawValue
               ],
               documentAttributes: nil
           ) {
            attributed = parsed
        } else {
            let fallbackText = [note.title ?? "", plainBody(of: note)]
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
            attributed = NSAttributedString(
                string: fallbackText,
                attributes: [
                    .font: EditorTheme.baseFont,
                    .foregroundColor: NSColor.black
                ]
            )
        }

        let pdfData = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            ErrorHandlingService.shared.reportOperationFailure(
                module: "Notes",
                detail: "Couldn't create PDF graphics context."
            )
            return nil
        }
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let path = CGPath(rect: mediaBox.insetBy(dx: 36, dy: 36), transform: nil)
        if attributed.length == 0 {
            context.beginPDFPage(nil)
            context.endPDFPage()
        } else {
            var location = 0
            while location < attributed.length {
                context.beginPDFPage(nil)
                let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: 0), path, nil)
                let visible = CTFrameGetVisibleStringRange(frame)
                if visible.length <= 0 {
                    context.endPDFPage()
                    break
                }
                CTFrameDraw(frame, context)
                context.endPDFPage()
                location += visible.length
            }
        }
        context.closePDF()
        guard pdfData.length > 0 else {
            ErrorHandlingService.shared.reportOperationFailure(
                module: "Notes",
                detail: "Generated PDF was empty."
            )
            return nil
        }
        return pdfData as Data
        #else
        ErrorHandlingService.shared.reportOperationFailure(
            module: "Notes",
            detail: "PDF export is not supported on this platform."
        )
        return nil
        #endif
    }

    func exportPDFToTemporaryFile(_ note: Notes) -> URL? {
        guard let data = exportAsPDF(note) else { return nil }
        return writeTemporaryExport(data, for: note, fileExtension: "pdf", label: "PDF")
    }

    private func writeTemporaryExport(_ data: Data, for note: Notes, fileExtension: String, label: String) -> URL? {
        let safeTitle = (note.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? (note.title ?? "Note")
            : "Note"

        let sanitized = safeTitle
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let baseName = String((sanitized.isEmpty ? "Note" : sanitized).prefix(80))
        let exportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("InkSlateExports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
            let url = exportDir
                .appendingPathComponent(baseName)
                .appendingPathExtension(fileExtension)
            try data.write(to: url, options: [.atomic])
            return url
        } catch {
            ErrorHandlingService.shared.reportOperationFailure(
                module: "Notes",
                detail: "Couldn't export \(label) file: \(error.localizedDescription)"
            )
            return nil
        }
    }

    // MARK: - Rich Note Conversion Helpers

    private func deserializedRichBody(of note: Notes) -> NSAttributedString? {
        guard let raw = note.content, !raw.isEmpty else { return nil }
        return MarkdownSerialization.deserialize(raw, maxWidth: 600)?.0
    }

    private func headingLevel(for attrs: [NSAttributedString.Key: Any]) -> Int? {
        let base = EditorTheme.baseFont.pointSize
        let pt: CGFloat
        #if canImport(UIKit)
        if let font = attrs[.font] as? UIFont {
            pt = font.pointSize
        } else if let sizeNum = attrs[.inkSlateFontSize] as? NSNumber {
            pt = CGFloat(sizeNum.floatValue)
        } else {
            return nil
        }
        #elseif canImport(AppKit)
        if let font = attrs[.font] as? NSFont {
            pt = font.pointSize
        } else if let sizeNum = attrs[.inkSlateFontSize] as? NSNumber {
            pt = CGFloat(sizeNum.floatValue)
        } else {
            return nil
        }
        #else
        return nil
        #endif
        if pt >= base * 1.45 { return 1 }
        if pt >= base * 1.25 { return 2 }
        if pt >= base * 1.08 { return 3 }
        return nil
    }

    private func runStyleFlags(for attrs: [NSAttributedString.Key: Any]) -> (bold: Bool, italic: Bool, underline: Bool, strike: Bool, link: String?) {
        var isBold = false
        var isItalic = false

        #if canImport(UIKit)
        if let font = attrs[.font] as? UIFont {
            let traits = font.fontDescriptor.symbolicTraits
            isBold = traits.contains(.traitBold)
            isItalic = traits.contains(.traitItalic)
            if !isBold,
               let traitsDict = font.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any],
               let weight = traitsDict[.weight] as? CGFloat,
               weight >= UIFont.Weight.semibold.rawValue {
                isBold = true
            }
        }
        #elseif canImport(AppKit)
        if let font = attrs[.font] as? NSFont {
            let traits = font.fontDescriptor.symbolicTraits
            isBold = traits.contains(.bold)
            isItalic = traits.contains(.italic)
            if !isBold,
               let traitsDict = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any],
               let weight = traitsDict[.weight] as? CGFloat,
               weight >= NSFont.Weight.semibold.rawValue {
                isBold = true
            }
        }
        #endif

        let underline = ((attrs[.underlineStyle] as? NSNumber)?.intValue ?? 0) != 0
        let strike = ((attrs[.strikethroughStyle] as? NSNumber)?.intValue ?? 0) != 0

        var safeLink: String?
        if let url = attrs[.link] as? URL, isAllowedURLString(url.absoluteString) {
            safeLink = url.absoluteString
        } else if let str = attrs[.link] as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if isAllowedURLString(trimmed) {
                safeLink = trimmed
            }
        }

        return (isBold, isItalic, underline, strike, safeLink)
    }

    private func isAllowedURLString(_ rawURL: String) -> Bool {
        let lower = rawURL.lowercased()
        let allowed = lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("mailto:")
        return allowed && rawURL.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    private func attributedStringToMarkdown(_ attributed: NSAttributedString) -> String {
        guard attributed.length > 0 else { return "" }
        let full = attributed.string as NSString
        var lines: [String] = []
        var idx = 0
        var orderedCounter = 0

        while idx < attributed.length {
            let paraRange = full.paragraphRange(for: NSRange(location: idx, length: 0))
            idx = paraRange.location + paraRange.length

            // Exclude trailing newline(s) from the run enumeration range.
            var contentLen = paraRange.length
            while contentLen > 0 {
                let ch = full.character(at: paraRange.location + contentLen - 1)
                if ch == 10 || ch == 13 {
                    contentLen -= 1
                } else {
                    break
                }
            }
            let contentRange = NSRange(location: paraRange.location, length: contentLen)

            let rawLine = full.substring(with: contentRange).replacingOccurrences(of: "\u{FFFC}", with: "")
            if rawLine.trimmingCharacters(in: .whitespaces).isEmpty {
                orderedCounter = 0
                lines.append("")
                continue
            }

            // Detect heading level from first non-whitespace character in the paragraph.
            var heading: Int?
            for offset in 0..<contentRange.length {
                let ch = full.character(at: contentRange.location + offset)
                if ch != 32 && ch != 9 && ch != 0xFFFC {
                    let attrs = attributed.attributes(at: contentRange.location + offset, effectiveRange: nil)
                    heading = headingLevel(for: attrs)
                    break
                }
            }

            var listPrefix = ""
            if let ps = attributed.attribute(.paragraphStyle, at: paraRange.location, effectiveRange: nil) as? NSParagraphStyle,
               let deepest = ps.textLists.last {
                if deepest.markerFormat == .decimal {
                    orderedCounter += 1
                    listPrefix = "\(orderedCounter). "
                } else {
                    orderedCounter = 0
                    listPrefix = "- "
                }
            } else {
                orderedCounter = 0
            }

            var rendered = ""
            attributed.enumerateAttributes(in: contentRange, options: []) { attrs, runRange, _ in
                let segment = full.substring(with: runRange).replacingOccurrences(of: "\u{FFFC}", with: "")
                guard !segment.isEmpty else { return }

                let style = runStyleFlags(for: attrs)
                // Preserve leading/trailing whitespace outside inline markdown markers.
                let leadingSpaces = String(segment.prefix(while: { $0 == " " || $0 == "\t" }))
                let withoutLeading = segment.dropFirst(leadingSpaces.count)
                let trailingSpaces = String(withoutLeading.reversed().prefix(while: { $0 == " " || $0 == "\t" }).reversed())
                let core = String(withoutLeading.dropLast(trailingSpaces.count))

                guard !core.isEmpty else {
                    rendered += segment
                    return
                }

                var formatted = core
                let applyBold = style.bold && heading == nil
                if applyBold && style.italic {
                    formatted = "***\(formatted)***"
                } else if applyBold {
                    formatted = "**\(formatted)**"
                } else if style.italic {
                    formatted = "*\(formatted)*"
                }
                if style.strike {
                    formatted = "~~\(formatted)~~"
                }
                if let link = style.link {
                    formatted = "[\(formatted)](\(link))"
                }
                rendered += leadingSpaces + formatted + trailingSpaces
            }

            if let heading {
                let hashes = String(repeating: "#", count: heading)
                lines.append("\(hashes) \(rendered)")
            } else if !listPrefix.isEmpty {
                lines.append("\(listPrefix)\(rendered)")
            } else {
                lines.append(rendered)
            }
        }

        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    private func attributedStringToHTML(_ attributed: NSAttributedString) -> String {
        guard attributed.length > 0 else { return "" }
        let full = attributed.string as NSString
        var output: [String] = []
        var activeListTag: String? // "ul" or "ol"
        var idx = 0

        func closeListIfNeeded() {
            if let tag = activeListTag {
                output.append("</\(tag)>")
                activeListTag = nil
            }
        }

        while idx < attributed.length {
            let paraRange = full.paragraphRange(for: NSRange(location: idx, length: 0))
            idx = paraRange.location + paraRange.length

            var contentLen = paraRange.length
            while contentLen > 0 {
                let ch = full.character(at: paraRange.location + contentLen - 1)
                if ch == 10 || ch == 13 {
                    contentLen -= 1
                } else {
                    break
                }
            }
            let contentRange = NSRange(location: paraRange.location, length: contentLen)
            let rawLine = full.substring(with: contentRange).replacingOccurrences(of: "\u{FFFC}", with: "")

            if rawLine.trimmingCharacters(in: .whitespaces).isEmpty {
                closeListIfNeeded()
                continue
            }

            var heading: Int?
            for offset in 0..<contentRange.length {
                let ch = full.character(at: contentRange.location + offset)
                if ch != 32 && ch != 9 && ch != 0xFFFC {
                    let attrs = attributed.attributes(at: contentRange.location + offset, effectiveRange: nil)
                    heading = headingLevel(for: attrs)
                    break
                }
            }

            // Detect NSTextList OR literal list markers ("• ", "◦ ", "▪ ", "1. ") stored by the editor.
            var detectedListTag: String?
            var stripPrefixUTF16Length = 0
            if let ps = attributed.attribute(.paragraphStyle, at: paraRange.location, effectiveRange: nil) as? NSParagraphStyle,
               let deepest = ps.textLists.last {
                detectedListTag = deepest.markerFormat == .decimal ? "ol" : "ul"
            } else if heading == nil {
                let trimmedStart = rawLine.drop(while: { $0 == " " || $0 == "\t" })
                let indentCount = rawLine.count - trimmedStart.count
                if trimmedStart.hasPrefix("• ") || trimmedStart.hasPrefix("◦ ") || trimmedStart.hasPrefix("▪ ") || trimmedStart.hasPrefix("- ") {
                    detectedListTag = "ul"
                    let prefixStr = String(rawLine.prefix(indentCount + 2))
                    stripPrefixUTF16Length = (prefixStr as NSString).length
                } else if let regex = try? NSRegularExpression(pattern: "^[ \\t]*\\d+\\.\\s+"),
                          let match = regex.firstMatch(in: rawLine, range: NSRange(location: 0, length: (rawLine as NSString).length)) {
                    detectedListTag = "ol"
                    stripPrefixUTF16Length = match.range.length
                }
            }

            let effectiveRange: NSRange
            if stripPrefixUTF16Length > 0 && stripPrefixUTF16Length < contentRange.length {
                effectiveRange = NSRange(
                    location: contentRange.location + stripPrefixUTF16Length,
                    length: contentRange.length - stripPrefixUTF16Length
                )
            } else {
                effectiveRange = contentRange
            }

            var innerHTML = ""
            attributed.enumerateAttributes(in: effectiveRange, options: []) { attrs, runRange, _ in
                let segment = full.substring(with: runRange).replacingOccurrences(of: "\u{FFFC}", with: "")
                guard !segment.isEmpty else { return }
                let style = runStyleFlags(for: attrs)
                var chunk = escapingHTML(segment)
                if style.bold && heading == nil { chunk = "<strong>\(chunk)</strong>" }
                if style.italic { chunk = "<em>\(chunk)</em>" }
                if style.underline && style.link == nil { chunk = "<u>\(chunk)</u>" }
                if style.strike { chunk = "<s>\(chunk)</s>" }
                if let link = style.link {
                    chunk = "<a href=\"\(escapingHTML(link))\">\(chunk)</a>"
                }
                innerHTML += chunk
            }

            if let listTag = detectedListTag {
                if activeListTag != listTag {
                    closeListIfNeeded()
                    output.append("<\(listTag)>")
                    activeListTag = listTag
                }
                output.append("<li>\(innerHTML)</li>")
            } else {
                closeListIfNeeded()
                if let heading {
                    output.append("<h\(heading)>\(innerHTML)</h\(heading)>")
                } else {
                    output.append("<p>\(innerHTML)</p>")
                }
            }
        }

        closeListIfNeeded()
        return output.joined(separator: "\n")
    }

    private func escapingHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private func markdownToHTML(_ markdown: String) -> String {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var working = escapingHTML(normalized)

        let tokenPrefix = "INKSLATECODE\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var blockPlaceholders: [(token: String, replacement: String)] = []
        var inlinePlaceholders: [(token: String, replacement: String)] = []

        // Extract fenced code blocks first (optional language identifier on opening fence line).
        if let fenceRegex = try? NSRegularExpression(pattern: "```[A-Za-z0-9_+.-]*[ \\t]*\\n?([\\s\\S]*?)```", options: []) {
            var mutable = working as NSString
            let matches = fenceRegex.matches(in: working, range: NSRange(location: 0, length: mutable.length))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                var inner = mutable.substring(with: match.range(at: 1))
                if inner.hasSuffix("\n") { inner.removeLast() }
                let token = "\(tokenPrefix)_BLOCK_\(blockPlaceholders.count)_END"
                blockPlaceholders.append((token: token, replacement: "<pre><code>\(inner)</code></pre>"))
                mutable = mutable.replacingCharacters(in: match.range, with: "\n\(token)\n") as NSString
            }
            working = mutable as String
        }

        // Extract inline code before emphasis/link parsing.
        if let codeRegex = try? NSRegularExpression(pattern: "`([^`\\n]+)`", options: []) {
            var mutable = working as NSString
            let matches = codeRegex.matches(in: working, range: NSRange(location: 0, length: mutable.length))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                let inner = mutable.substring(with: match.range(at: 1))
                let token = "\(tokenPrefix)_INLINE_\(inlinePlaceholders.count)_END"
                inlinePlaceholders.append((token: token, replacement: "<code>\(inner)</code>"))
                mutable = mutable.replacingCharacters(in: match.range, with: token) as NSString
            }
            working = mutable as String
        }

        func formatInline(_ line: String) -> String {
            var out = line
            // Links: [label](url) with safe scheme validation.
            if let linkRegex = try? NSRegularExpression(pattern: "\\[([^\\]]+)\\]\\(([^\\)]+)\\)", options: []) {
                var mutable = out as NSString
                let matches = linkRegex.matches(in: out, range: NSRange(location: 0, length: mutable.length))
                for match in matches.reversed() {
                    guard match.numberOfRanges >= 3 else { continue }
                    let label = mutable.substring(with: match.range(at: 1))
                    let rawURL = mutable.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                    let replacement = isAllowedURLString(rawURL) ? "<a href=\"\(rawURL)\">\(label)</a>" : label
                    mutable = mutable.replacingCharacters(in: match.range, with: replacement) as NSString
                }
                out = mutable as String
            }
            // Bold (**text**) without grabbing whitespace-bounded expressions.
            out = out.replacingOccurrences(
                of: "\\*\\*(?!\\s)(.+?)(?<!\\s)\\*\\*",
                with: "<strong>$1</strong>",
                options: .regularExpression
            )
            // Italic (*text*): require non-whitespace boundaries and avoid matching math like `2 * 3 * 4`.
            out = out.replacingOccurrences(
                of: "(?<!\\*)\\*(?!\\s)(.+?)(?<!\\s)\\*(?!\\*)",
                with: "<em>$1</em>",
                options: .regularExpression
            )
            // Strikethrough (~~text~~).
            out = out.replacingOccurrences(
                of: "~~(?!\\s)(.+?)(?<!\\s)~~",
                with: "<s>$1</s>",
                options: .regularExpression
            )
            return out
        }

        let blockTokenSet = Set(blockPlaceholders.map(\.token))
        let rawLines = working.components(separatedBy: "\n")
        var htmlBlocks: [String] = []
        var paragraphLines: [String] = []
        var blockquoteLines: [String] = []
        var activeListTag: String? // "ul" or "ol"

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            htmlBlocks.append("<p>\(paragraphLines.joined(separator: "<br>"))</p>")
            paragraphLines.removeAll()
        }

        func flushBlockquote() {
            guard !blockquoteLines.isEmpty else { return }
            htmlBlocks.append("<blockquote><p>\(blockquoteLines.joined(separator: "<br>"))</p></blockquote>")
            blockquoteLines.removeAll()
        }

        func closeList() {
            if let tag = activeListTag {
                htmlBlocks.append("</\(tag)>")
                activeListTag = nil
            }
        }

        let orderedRegex = try? NSRegularExpression(pattern: "^\\s*\\d+\\.\\s+(.+)$")

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                flushParagraph()
                flushBlockquote()
                closeList()
                continue
            }

            if blockTokenSet.contains(trimmed) {
                flushParagraph()
                flushBlockquote()
                closeList()
                htmlBlocks.append(trimmed)
                continue
            }

            // Headings
            if trimmed.hasPrefix("### ") {
                flushParagraph(); flushBlockquote(); closeList()
                htmlBlocks.append("<h3>\(formatInline(String(trimmed.dropFirst(4))))</h3>")
                continue
            }
            if trimmed.hasPrefix("## ") {
                flushParagraph(); flushBlockquote(); closeList()
                htmlBlocks.append("<h2>\(formatInline(String(trimmed.dropFirst(3))))</h2>")
                continue
            }
            if trimmed.hasPrefix("# ") {
                flushParagraph(); flushBlockquote(); closeList()
                htmlBlocks.append("<h1>\(formatInline(String(trimmed.dropFirst(2))))</h1>")
                continue
            }

            // Blockquote (`>` was HTML-escaped to `&gt;`)
            if trimmed.hasPrefix("&gt; ") || trimmed == "&gt;" {
                flushParagraph(); closeList()
                let quoteBody = trimmed == "&gt;" ? "" : String(trimmed.dropFirst(5))
                blockquoteLines.append(formatInline(quoteBody))
                continue
            }

            // Unordered list (`- `, `* `, `• `)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushParagraph(); flushBlockquote()
                if activeListTag != "ul" {
                    closeList()
                    htmlBlocks.append("<ul>")
                    activeListTag = "ul"
                }
                htmlBlocks.append("<li>\(formatInline(String(trimmed.dropFirst(2))))</li>")
                continue
            }

            // Ordered list (`1. ...`)
            if let orderedRegex,
               let match = orderedRegex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)),
               match.numberOfRanges >= 2 {
                flushParagraph(); flushBlockquote()
                if activeListTag != "ol" {
                    closeList()
                    htmlBlocks.append("<ol>")
                    activeListTag = "ol"
                }
                let itemText = (line as NSString).substring(with: match.range(at: 1))
                htmlBlocks.append("<li>\(formatInline(itemText))</li>")
                continue
            }

            flushBlockquote()
            closeList()
            paragraphLines.append(formatInline(line))
        }

        flushParagraph()
        flushBlockquote()
        closeList()

        var html = htmlBlocks.joined(separator: "\n")
        for placeholder in inlinePlaceholders {
            html = html.replacingOccurrences(of: placeholder.token, with: placeholder.replacement)
        }
        for placeholder in blockPlaceholders {
            html = html.replacingOccurrences(of: placeholder.token, with: placeholder.replacement)
        }
        return html
    }
}

#if canImport(UIKit)
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

struct PlatformShareSheet: View {
    let items: [Any]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if canImport(UIKit)
        ShareSheet(items: items)
        #elseif canImport(AppKit)
        VStack(spacing: 12) {
            MacShareSheetRepresentable(items: shareableItems) {
                dismiss()
            }
            .frame(width: 220, height: 24)

            Text("Choose a sharing option")
                .font(.headline)

            Button("Cancel") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(20)
        .frame(width: 260, height: 112)
        .presentationSizing(.fitted)
        #else
        EmptyView()
        #endif
    }

    #if canImport(AppKit)
    private var shareableItems: [Any] {
        items.map { item in
            if let url = item as? URL { return url as Any }
            if let string = item as? String { return string as Any }
            return item
        }
    }
    #endif
}

#if canImport(AppKit)
private struct MacShareSheetRepresentable: NSViewRepresentable {
    let items: [Any]
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onDismiss: onDismiss)
    }

    func makeNSView(context: Context) -> NSView {
        NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onDismiss = onDismiss
        context.coordinator.presentIfNeeded(items: items, in: nsView)
    }

    final class Coordinator: NSObject, NSSharingServicePickerDelegate {
        var onDismiss: () -> Void
        private var hasPresented = false
        private var activePicker: NSSharingServicePicker?

        init(onDismiss: @escaping () -> Void) {
            self.onDismiss = onDismiss
        }

        func presentIfNeeded(items: [Any], in view: NSView) {
            guard !hasPresented else { return }
            hasPresented = true
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self else { return }
                guard let anchorView = (view?.window != nil ? view : NSApp.keyWindow?.contentView) else {
                    self.onDismiss()
                    return
                }
                let picker = NSSharingServicePicker(items: items)
                picker.delegate = self
                self.activePicker = picker
                let anchorRect = NSRect(x: anchorView.bounds.midX, y: anchorView.bounds.midY, width: 1, height: 1)
                picker.show(relativeTo: anchorRect, of: anchorView, preferredEdge: .minY)
            }
        }

        func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
            activePicker = nil
            DispatchQueue.main.async { [weak self] in
                self?.onDismiss()
            }
        }
    }
}
#endif

// MARK: - Export Options View
struct ExportOptionsView: View {
    let note: Notes
    @Environment(\.dismiss) var dismiss
    @State private var showingShareSheet = false
    @State private var shareItems: [Any] = []

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text("Export Note")
                    .font(.headline)

                Text("Choose how you want to export this note.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                VStack(spacing: 16) {
                    Button("Share as Text") {
                        shareItems = [SharingService.shared.plainBody(of: note)]
                        showingShareSheet = true
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)

                    Button("Export as HTML") {
                        if let htmlURL = SharingService.shared.exportHTMLToTemporaryFile(note) {
                            shareItems = [htmlURL]
                            showingShareSheet = true
                        }
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)

                    Button("Export as Markdown") {
                        if let markdownURL = SharingService.shared.exportMarkdownToTemporaryFile(note) {
                            shareItems = [markdownURL]
                            showingShareSheet = true
                        }
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)

                    Button("Export as PDF") {
                        if let pdfURL = SharingService.shared.exportPDFToTemporaryFile(note) {
                            shareItems = [pdfURL]
                            showingShareSheet = true
                        }
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                }

                Spacer()
            }
            .padding()
            .navigationTitle("Export")
            #if os(iOS)
            .inlineNavigationTitle()
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showingShareSheet) {
                PlatformShareSheet(items: shareItems)
            }
        }
    }
}
