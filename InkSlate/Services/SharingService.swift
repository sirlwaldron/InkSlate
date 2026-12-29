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
        let html = """
        <!DOCTYPE html>
        <html>
        <head>
            <meta charset="UTF-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <title>\(titleEsc)</title>
            <style>
                body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif; line-height: 1.6; max-width: 800px; margin: 0 auto; padding: 20px; }
                h1, h2, h3 { color: #333; }
                code { background: #f4f4f4; padding: 2px 4px; border-radius: 3px; }
                pre { background: #f4f4f4; padding: 10px; border-radius: 5px; overflow-x: auto; }
                blockquote { border-left: 4px solid #ddd; margin: 0; padding-left: 20px; color: #666; }
                blockquote p { margin: 0; }
            </style>
        </head>
        <body>
            <h1>\(titleEsc)</h1>
            \(markdownToHTML(plainBody(of: note)))
        </body>
        </html>
        """

        return html
    }

    func exportAsMarkdown(_ note: Notes) -> String {
        return "# \(note.title ?? "")\n\n\(plainBody(of: note))"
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
        // One PDF page per rendered page; only drawing page 0 used to cut long notes off.
        let pageCount = max(1, renderer.numberOfPages)
        renderer.prepare(forDrawingPages: NSRange(location: 0, length: pageCount))
        for page in 0..<pageCount {
            UIGraphicsBeginPDFPage()
            renderer.drawPage(at: page, in: UIGraphicsGetPDFContextBounds())
        }
        UIGraphicsEndPDFContext()
        return pdfData as Data
        #elseif canImport(AppKit)
        let html = exportAsHTML(note)
        let attributed = NSAttributedString(
            html: Data(html.utf8),
            options: [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue
            ],
            documentAttributes: nil
        ) ?? NSAttributedString(string: plainBody(of: note))
        let pdfData = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return nil
        }
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let path = CGPath(rect: mediaBox.insetBy(dx: 36, dy: 36), transform: nil)
        // Lay text out page by page; a single frame used to cut long notes off after page one.
        var location = 0
        repeat {
            context.beginPDFPage(nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: 0), path, nil)
            CTFrameDraw(frame, context)
            context.endPDFPage()
            let visible = CTFrameGetVisibleStringRange(frame)
            if visible.length == 0 { break }
            location += visible.length
        } while location < attributed.length
        context.closePDF()
        return pdfData as Data
        #else
        return nil
        #endif
    }

    func exportPDFToTemporaryFile(_ note: Notes) -> URL? {
        guard let data = exportAsPDF(note) else { return nil }

        let safeTitle = (note.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? (note.title ?? "Note")
            : "Note"

        let fileName = safeTitle
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\n", with: " ")
            .prefix(80)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(String(fileName))
            .appendingPathExtension("pdf")

        do {
            try data.write(to: url, options: [.atomic])
            return url
        } catch {
            return nil
        }
    }

    private func escapingHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func markdownToHTML(_ markdown: String) -> String {
        var html = escapingHTML(markdown)

        let tokenPrefix = "INKSLATECODE\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var placeholders: [(token: String, replacement: String)] = []

        func extractCode(pattern: String, wrap: (String) -> String) {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return }
            let nsString = html as NSString
            let matches = regex.matches(in: html, range: NSRange(location: 0, length: nsString.length))
            var mutable = html as NSString
            for match in matches.reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                let inner = mutable.substring(with: match.range(at: 1))
                let token = "\(tokenPrefix)_\(placeholders.count)_END"
                placeholders.append((token: token, replacement: wrap(inner)))
                mutable = mutable.replacingCharacters(in: match.range, with: token) as NSString
            }
            html = mutable as String
        }

        // Extract fenced code blocks and inline code before markdown/newline formatting
        // so code contents are never mangled by emphasis or <br> substitution.
        extractCode(pattern: "```([\\s\\S]*?)```") { "<pre><code>\($0)</code></pre>" }
        extractCode(pattern: "`([^`]+)`") { "<code>\($0)</code>" }

        html = html.replacingOccurrences(of: "(?m)^### (.+)$", with: "<h3>$1</h3>", options: .regularExpression)
        html = html.replacingOccurrences(of: "(?m)^## (.+)$", with: "<h2>$1</h2>", options: .regularExpression)
        html = html.replacingOccurrences(of: "(?m)^# (.+)$", with: "<h1>$1</h1>", options: .regularExpression)
        html = html.replacingOccurrences(of: "\\*\\*(.+?)\\*\\*", with: "<strong>$1</strong>", options: .regularExpression)
        html = html.replacingOccurrences(of: "\\*(.+?)\\*", with: "<em>$1</em>", options: .regularExpression)

        if let linkRegex = try? NSRegularExpression(pattern: "\\[([^\\]]+)\\]\\(([^\\)]+)\\)", options: []) {
            var mutable = html as NSString
            let matches = linkRegex.matches(in: html, range: NSRange(location: 0, length: mutable.length))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 3 else { continue }
                let label = mutable.substring(with: match.range(at: 1))
                let rawURL = mutable.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = rawURL.lowercased()
                let isAllowedScheme = lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("mailto:")
                let hasUnsafeWhitespace = rawURL.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
                let replacement: String
                if isAllowedScheme && !hasUnsafeWhitespace {
                    replacement = "<a href=\"\(rawURL)\">\(label)</a>"
                } else {
                    replacement = label
                }
                mutable = mutable.replacingCharacters(in: match.range, with: replacement) as NSString
            }
            html = mutable as String
        }

        html = html.replacingOccurrences(of: "\n", with: "<br>")

        for placeholder in placeholders {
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
        MacShareSheetRepresentable(items: shareableItems) {
            dismiss()
        }
        .frame(width: 1, height: 1)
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
        NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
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
                picker.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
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
                        let html = SharingService.shared.exportAsHTML(note)
                        shareItems = [html]
                        showingShareSheet = true
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)

                    Button("Export as Markdown") {
                        let markdown = SharingService.shared.exportAsMarkdown(note)
                        shareItems = [markdown]
                        showingShareSheet = true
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
            .inkSlateSheet(isPresented: $showingShareSheet) {
                PlatformShareSheet(items: shareItems)
            }
        }
    }
}
