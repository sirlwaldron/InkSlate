#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MarkdownEditorMac: NSViewRepresentable {
    @Binding var text: String
    @Binding var selectedRange: NSRange
    @Binding var coordinatorRef: Coordinator?
    var autoFocusOnAppear: Bool = false
    var noteCloudKitID: UUID? = nil
    var notePhotosDisabled: Bool = false
    var onPhotoIndexChanged: ((String?) -> Void)? = nil

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        let textView = MacEditorTextView()
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 10, height: 13)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: scrollView.contentSize.width, height: .greatestFiniteMagnitude)
        textView.linkTextAttributes = [
            .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        textView.delegate = context.coordinator
        textView.owningCoordinator = context.coordinator

        scrollView.documentView = textView
        context.coordinator.textView = textView

        let attributed = context.coordinator.deserializeContent(text)
        textView.textStorage?.setAttributedString(attributed)
        context.coordinator.refreshKnownPhotoRecordNames(from: textView.attributedString())
        context.coordinator.lastPublishedSerialized = text
        NotePhotoCloudHydrator.hydrate(textView: textView)
        context.coordinator.applyTypingAttributes(in: textView)

        if autoFocusOnAppear {
            DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        }

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? MacEditorTextView else { return }
        context.coordinator.parent = self
        context.coordinator.textView = textView
        guard textView.window?.firstResponder !== textView else { return }

        if context.coordinator.lastPublishedSerialized == text {
            return
        }

        let latest = context.coordinator.serializeContent(from: textView.attributedString())
        if latest == text {
            context.coordinator.lastPublishedSerialized = text
            return
        }

        if NotePhotoAttachment.hasHydratedPhotos(in: textView.attributedString()) {
            let incomingPlain = MarkdownSerialization.searchablePlainText(from: text)
            let currentPlain = MarkdownSerialization.searchablePlainText(from: latest)
            let incomingPhotos = Set(NotePhotoRefCollector.recordNames(fromSerialized: text))
            let currentPhotos = NotePhotoRefCollector.recordNames(in: textView.attributedString())
            if incomingPlain == currentPlain && incomingPhotos == currentPhotos {
                context.coordinator.lastPublishedSerialized = text
                return
            }
        }

        DispatchQueue.main.async {
            guard textView.window?.firstResponder !== textView else { return }
            if context.coordinator.lastPublishedSerialized == text { return }
            let range = textView.selectedRange()
            let attributed = context.coordinator.deserializeContent(text)
            textView.textStorage?.setAttributedString(attributed)
            context.coordinator.refreshKnownPhotoRecordNames(from: textView.attributedString())
            context.coordinator.lastPublishedSerialized = text
            NotePhotoCloudHydrator.hydrate(textView: textView)
            let len = textView.attributedString().length
            if len == 0 {
                textView.setSelectedRange(NSRange(location: 0, length: 0))
            } else {
                let maxR = NSMaxRange(range)
                if maxR <= len {
                    textView.setSelectedRange(range)
                } else {
                    let loc = min(range.location, len)
                    let end = min(maxR, len)
                    textView.setSelectedRange(NSRange(location: loc, length: max(0, end - loc)))
                }
            }
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        if coordinator.hasUnpublishedTyping {
            coordinator.flushPendingEditsToParent()
        }
    }

    func makeCoordinator() -> Coordinator {
        let coord = Coordinator(self)
        coordinatorRef = coord
        return coord
    }

    final class Coordinator: NSObject, NSTextViewDelegate, MarkdownEditorCoordinating {
        var parent: MarkdownEditorMac
        weak var textView: MacEditorTextView?
        private var isProgrammaticChange = false
        var lastPublishedSerialized: String?
        private var hasPendingUserEdit = false
        /// Typing is serialized/published after a short pause (like iOS) instead of on every keystroke.
        private(set) var hasUnpublishedTyping = false
        private var saveWorkItem: DispatchWorkItem?
        private var serializeToken = 0
        /// True while this coordinator itself is editing the storage through shouldChangeText/didChangeText
        /// (list helpers), so its own delegate hooks don't react to those edits again.
        private var isPerformingEdit = false
        private var isRenumbering = false
        private var renumberWorkItem: DispatchWorkItem?
        private(set) var lastKnownPhotoRecordNames: Set<String> = []
        private var pendingPhotoDeletions: Set<String> = []
        private var notePhotoCachesWarmedObserver: NSObjectProtocol?
        fileprivate var typingModes = Set<MarkdownAction>()

        init(_ parent: MarkdownEditorMac) {
            self.parent = parent
            super.init()
            notePhotoCachesWarmedObserver = NotificationCenter.default.addObserver(
                forName: .inkSlateNotePhotoCachesWarmed,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let tv = self?.textView else { return }
                NotePhotoCloudHydrator.hydrate(textView: tv)
            }
        }

        deinit {
            if let notePhotoCachesWarmedObserver {
                NotificationCenter.default.removeObserver(notePhotoCachesWarmedObserver)
            }
            saveWorkItem?.cancel()
            renumberWorkItem?.cancel()
        }

        fileprivate func withPerformingEdit(_ work: () -> Void) {
            let prev = isPerformingEdit
            isPerformingEdit = true
            defer { isPerformingEdit = prev }
            work()
        }

        var hasNonEmptyContent: Bool {
            (textView?.attributedString().length ?? 0) > 0
        }

        var editorUndoManager: UndoManager? { textView?.undoManager }

        var canUseNotePhotos: Bool {
            parent.noteCloudKitID != nil && !parent.notePhotosDisabled
        }

        func deserializeContent(_ text: String) -> NSAttributedString {
            let width = textView.map { NotePhotoAttachment.textColumnWidth(for: $0) } ?? 320
            if let (attr, _) = MarkdownSerialization.deserialize(text, maxWidth: width) {
                let mutable = NSMutableAttributedString(attributedString: attr)
                NotePhotoAttachment.repairAttachmentBounds(in: mutable, columnWidth: width)
                return mutable
            }
            return EditorContentParser.deserialize(text, maxWidth: width)
        }

        func serializeContent(from attributed: NSAttributedString) -> String {
            MarkdownSerialization.serialize(attributed)
        }

        func refreshKnownPhotoRecordNames(from attributed: NSAttributedString) {
            lastKnownPhotoRecordNames = NotePhotoRefCollector.recordNames(in: attributed)
        }

        func consumePendingUserEdit() -> Bool {
            let pending = hasPendingUserEdit
            hasPendingUserEdit = false
            return pending
        }

        func flushPendingEditsToParent() {
            guard let tv = textView else { return }
            cancelPendingPublish()
            let serialized = serializeContent(from: tv.attributedString())
            lastPublishedSerialized = serialized
            parent.text = serialized
            parent.selectedRange = tv.selectedRange()
            trackRemovedPhotos(in: tv.attributedString())
        }

        /// Drops any queued/in-flight debounced publish (a newer, synchronous publish supersedes it).
        private func cancelPendingPublish() {
            saveWorkItem?.cancel()
            saveWorkItem = nil
            serializeToken &+= 1
            hasUnpublishedTyping = false
        }

        func applyExternalSerializedContent(_ text: String) {
            guard let tv = textView else { return }
            isProgrammaticChange = true
            defer { isProgrammaticChange = false }
            cancelPendingPublish()
            let attributed = deserializeContent(text)
            tv.textStorage?.setAttributedString(attributed)
            refreshKnownPhotoRecordNames(from: tv.attributedString())
            pendingPhotoDeletions.subtract(lastKnownPhotoRecordNames)
            lastPublishedSerialized = text
            NotePhotoCloudHydrator.hydrate(textView: tv)
            applyTypingAttributes(in: tv)
            postStyleChange(in: tv)
        }

        func allTrackedPhotoRecordNames() -> Set<String> {
            var names = lastKnownPhotoRecordNames.union(pendingPhotoDeletions)
            if let tv = textView {
                names.formUnion(NotePhotoRefCollector.recordNames(in: tv.attributedString()))
            }
            return names
        }

        /// Photos removed from the text are purged (disk + CloudKit) when the note is saved.
        private func trackRemovedPhotos(in attributed: NSAttributedString) {
            let newSet = NotePhotoRefCollector.recordNames(in: attributed)
            let removed = lastKnownPhotoRecordNames.subtracting(newSet)
            lastKnownPhotoRecordNames = newSet
            pendingPhotoDeletions.formUnion(removed)
            pendingPhotoDeletions.subtract(newSet)
        }

        func commitPendingPhotoDeletions() {
            let pending = pendingPhotoDeletions
            pendingPhotoDeletions.removeAll()
            guard !pending.isEmpty else { return }
            Task {
                for name in pending {
                    NotePhotoDiskCache.remove(recordName: name)
                    NotePhotoSync.dequeuePending(recordName: name)
                    try? await CloudKitAssetService.shared.deleteNotePhoto(recordName: name)
                }
            }
        }

        func cancelPendingPhotoDeletions() {
            pendingPhotoDeletions.removeAll()
        }

        func currentSerializedContent() -> String? {
            guard let tv = textView else { return nil }
            return serializeContent(from: tv.attributedString())
        }

        func currentImageUrlsJSON() -> String? {
            guard let tv = textView else { return nil }
            return NotePhotoRefCollector.jsonIndex(for: tv.attributedString())
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticChange, let tv = textView, !NotePhotoCloudHydrator.isHydrating(tv) else { return }
            hasPendingUserEdit = true
            parent.selectedRange = tv.selectedRange()

            if tv.undoManager?.isUndoing == true || tv.undoManager?.isRedoing == true {
                flushPendingEditsToParent()
            } else {
                hasUnpublishedTyping = true
                saveWorkItem?.cancel()
                let item = DispatchWorkItem { [weak self] in
                    guard let self = self, let tv = self.textView else { return }
                    self.trackRemovedPhotos(in: tv.attributedString())
                    let snapshot = NotePhotoAttachment.stripHeavyImagesForPersistence(tv.attributedString())
                    self.serializeToken &+= 1
                    let token = self.serializeToken
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        let serialized = MarkdownSerialization.serialize(snapshot)
                        DispatchQueue.main.async { [weak self] in
                            guard let self = self, token == self.serializeToken else { return }
                            self.hasUnpublishedTyping = false
                            self.lastPublishedSerialized = serialized
                            self.parent.text = serialized
                        }
                    }
                }
                saveWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
            }
            scheduleRenumber(in: tv)
            postStyleChange(in: tv)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = textView else { return }
            parent.selectedRange = tv.selectedRange()
            postStyleChange(in: tv)
        }

        func handleMarkdownAction(_ action: MarkdownAction) {
            guard let tv = textView else { return }

            switch action {
            case .undo:
                tv.undoManager?.undo()
                syncFromTextView(tv)
                return
            case .redo:
                tv.undoManager?.redo()
                syncFromTextView(tv)
                return
            default:
                break
            }

            isProgrammaticChange = true
            defer { isProgrammaticChange = false }
            MacWysiwygActionHandler.apply(action, to: tv, coordinator: self)
            syncFromTextView(tv)

            if action == .link {
                promptForLink(tv)
            }
        }
        
        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            guard let string = replacementString else { return true }
            if isPerformingEdit || isRenumbering || textView.hasMarkedText() { return true }

            // Return: continue the list (or end it on an empty item), like iOS.
            if string == "\n", affectedCharRange.length == 0, handleListReturn(in: textView) {
                return false
            }
            // Backspace at the start of an item's text removes the marker, like iOS.
            if string.isEmpty, affectedCharRange.length == 1, handleListBackspace(in: textView, deleting: affectedCharRange) {
                return false
            }

            if string == " ", affectedCharRange.length == 0 {
                let full = textView.attributedString().string as NSString
                if affectedCharRange.location <= full.length {
                    let lineR = full.lineRange(for: NSRange(location: affectedCharRange.location, length: 0))
                    let textBeforeCursor = full.substring(with: NSRange(location: lineR.location, length: affectedCharRange.location - lineR.location))
                    if textBeforeCursor.range(of: "^[ \t]*[-*+]$", options: .regularExpression) != nil {
                        let action: MarkdownAction = .bulletList
                        let prefixRange = NSRange(location: lineR.location, length: affectedCharRange.location - lineR.location)
                        isProgrammaticChange = true
                        defer { isProgrammaticChange = false }
                        let um = textView.undoManager
                        um?.beginUndoGrouping()
                        performEdit(in: textView, range: prefixRange, with: "", selection: NSRange(location: lineR.location, length: 0))
                        MacWysiwygActionHandler.apply(action, to: textView, coordinator: self)
                        um?.endUndoGrouping()
                        syncFromTextView(textView)
                        return false
                    } else if textBeforeCursor.range(of: "^[ \t]*\\d+\\.$", options: .regularExpression) != nil {
                        let action: MarkdownAction = .numberedList
                        let prefixRange = NSRange(location: lineR.location, length: affectedCharRange.location - lineR.location)
                        isProgrammaticChange = true
                        defer { isProgrammaticChange = false }
                        let um = textView.undoManager
                        um?.beginUndoGrouping()
                        performEdit(in: textView, range: prefixRange, with: "", selection: NSRange(location: lineR.location, length: 0))
                        MacWysiwygActionHandler.apply(action, to: textView, coordinator: self)
                        um?.endUndoGrouping()
                        syncFromTextView(textView)
                        return false
                    }
                }
            }
            return true
        }

        // MARK: List editing (parity with the iOS editor)

        /// Replaces `range` through NSTextView's own change pipeline so undo/redo and delegate
        /// notifications (textDidChange -> serialization) work like a typed edit.
        private func performEdit(in tv: NSTextView, range: NSRange, with string: String, selection: NSRange) {
            guard let storage = tv.textStorage, NSMaxRange(range) <= storage.length else { return }
            isPerformingEdit = true
            defer { isPerformingEdit = false }
            guard tv.shouldChangeText(in: range, replacementString: string) else { return }
            storage.replaceCharacters(in: range, with: string)
            tv.setSelectedRange(NSRange(location: min(selection.location, storage.length), length: 0))
            tv.didChangeText()
        }

        private func lineIndex(of location: Int, in ns: NSString) -> Int {
            var count = 0
            let end = min(location, ns.length)
            var i = 0
            while i < end {
                if ns.character(at: i) == 0x0A { count += 1 }
                i += 1
            }
            return count
        }

        private func handleListReturn(in tv: NSTextView) -> Bool {
            let sel = tv.selectedRange()
            guard sel.length == 0 else { return false }
            let ns = tv.string as NSString
            guard sel.location <= ns.length else { return false }
            let lineR = ns.lineRange(for: NSRange(location: sel.location, length: 0))
            let line = ns.substring(with: lineR)
            let outcome = ListEditingLogic.returnOutcome(
                line: line,
                caretInLine: sel.location - lineR.location,
                lineIndex: lineIndex(of: lineR.location, in: ns),
                docLines: ns.components(separatedBy: "\n")
            )
            switch outcome {
            case .defaultBehavior:
                return false
            case .insert(let text):
                isPerformingEdit = true
                tv.insertText(text, replacementRange: sel)
                isPerformingEdit = false
                return true
            case .clearMarker:
                // Remove only the marker/indent; keep the line break so following paragraphs don't move up.
                let contentLength = line.hasSuffix("\n") ? lineR.length - 1 : lineR.length
                performEdit(
                    in: tv,
                    range: NSRange(location: lineR.location, length: contentLength),
                    with: "",
                    selection: NSRange(location: lineR.location, length: 0)
                )
                return true
            }
        }

        private func handleListBackspace(in tv: NSTextView, deleting range: NSRange) -> Bool {
            guard tv.selectedRange().length == 0 else { return false }
            let ns = tv.string as NSString
            guard NSMaxRange(range) <= ns.length else { return false }
            let lineR = ns.lineRange(for: NSRange(location: range.location, length: 0))
            let raw = ns.substring(with: lineR)
            let line = raw.hasSuffix("\n") ? String(raw.dropLast()) : raw
            guard let prefix = WysiwygActionHandler.listMarkerPrefixUTF16Length(line),
                  prefix > 0,
                  NSMaxRange(range) == lineR.location + prefix else { return false }
            performEdit(
                in: tv,
                range: NSRange(location: lineR.location, length: prefix),
                with: "",
                selection: NSRange(location: lineR.location, length: 0)
            )
            return true
        }

        /// Tab indents list lines and multi-line selections; on plain text it keeps inserting a tab.
        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if commandSelector == #selector(NSResponder.insertTab(_:)) {
                let ns = textView.string as NSString
                let lrs = WysiwygActionHandler.lineRangesCoveredBySelection(ns, textView.selectedRange())
                guard let first = lrs.first else { return false }
                if lrs.count == 1 && !ListEditingLogic.isListLine(ns.substring(with: first)) { return false }
                applyIndent(outdent: false, in: textView)
                return true
            }
            if commandSelector == #selector(NSResponder.insertBacktab(_:)) {
                applyIndent(outdent: true, in: textView)
                return true
            }
            return false
        }

        /// Indent/outdent every selected line by one level (4 spaces), re-leveling list markers.
        /// Only the changed line heads are replaced, so formatting inside the lines is kept.
        fileprivate func applyIndent(outdent: Bool, in tv: NSTextView) {
            guard let storage = tv.textStorage else { return }
            let sel = tv.selectedRange()
            let full = storage.string as NSString
            let lrs = WysiwygActionHandler.lineRangesCoveredBySelection(full, sel)
            guard !lrs.isEmpty else { return }
            let docLines = full.components(separatedBy: "\n")

            var edits: [(range: NSRange, text: String)] = []
            var totalDelta = 0
            for lr in lrs {
                let raw = full.substring(with: lr)
                let line = raw.hasSuffix("\n") ? String(raw.dropLast()) : raw
                let newLine = ListEditingLogic.indentOrOutdent(
                    line, outdent: outdent, allDocumentLines: docLines, lineIndex: lineIndex(of: lr.location, in: full)
                )
                if newLine == line { continue }
                let o = Array(line.utf16)
                let n = Array(newLine.utf16)
                var suffix = 0
                while suffix < min(o.count, n.count), o[o.count - 1 - suffix] == n[n.count - 1 - suffix] { suffix += 1 }
                let newHead = Array(n[0..<(n.count - suffix)])
                edits.append((
                    NSRange(location: lr.location, length: o.count - suffix),
                    String(decoding: newHead, as: UTF16.self)
                ))
                totalDelta += n.count - o.count
            }
            guard !edits.isEmpty else { return }

            let um = tv.undoManager
            um?.beginUndoGrouping()
            isPerformingEdit = true
            for edit in edits.reversed() where NSMaxRange(edit.range) <= storage.length {
                if tv.shouldChangeText(in: edit.range, replacementString: edit.text) {
                    storage.replaceCharacters(in: edit.range, with: edit.text)
                    tv.didChangeText()
                }
            }
            isPerformingEdit = false
            um?.endUndoGrouping()

            let newSel: NSRange
            if lrs.count > 1, let last = lrs.last {
                let lastRaw = full.substring(with: last)
                let lastEnd = NSMaxRange(last) - (lastRaw.hasSuffix("\n") ? 1 : 0)
                let start = lrs[0].location
                newSel = NSRange(location: start, length: max(0, lastEnd + totalDelta - start))
            } else {
                newSel = NSRange(location: max(lrs[0].location, sel.location + totalDelta), length: sel.length)
            }
            let len = storage.length
            let loc = min(newSel.location, len)
            tv.setSelectedRange(NSRange(location: loc, length: min(newSel.length, len - loc)))
        }

        // MARK: Numbered-list renumbering

        private func scheduleRenumber(in tv: NSTextView) {
            guard !isRenumbering else { return }
            if tv.undoManager?.isUndoing == true || tv.undoManager?.isRedoing == true { return }
            renumberWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self, let tv = self.textView else { return }
                self.renumberDecimalLists(in: tv)
            }
            renumberWorkItem = item
            DispatchQueue.main.async(execute: item)
        }

        /// Keeps "1. 2. 3." blocks consecutive after edits (insert/delete/move of items).
        private func renumberDecimalLists(in tv: NSTextView) {
            guard tv.undoManager?.isUndoing != true, tv.undoManager?.isRedoing != true,
                  !tv.hasMarkedText(), let storage = tv.textStorage else { return }
            let changes = ListEditingLogic.decimalRenumberChanges(in: storage.string)
            guard !changes.isEmpty else { return }
            let sel = tv.selectedRange()

            isRenumbering = true
            defer { isRenumbering = false }
            let um = tv.undoManager
            um?.beginUndoGrouping()
            for change in changes.reversed() where NSMaxRange(change.range) <= storage.length {
                if tv.shouldChangeText(in: change.range, replacementString: change.newMarker) {
                    storage.replaceCharacters(in: change.range, with: change.newMarker)
                    tv.didChangeText()
                }
            }
            um?.endUndoGrouping()

            /// Maps an offset in the old text to the new text (changes are ascending, in old coordinates).
            func adjusted(_ position: Int) -> Int {
                var shift = 0
                for change in changes {
                    let newLen = (change.newMarker as NSString).length
                    if NSMaxRange(change.range) <= position {
                        shift += newLen - change.range.length
                    } else if change.range.location < position {
                        return change.range.location + shift + newLen   // caret was inside the marker
                    } else {
                        break
                    }
                }
                return position + shift
            }
            let len = storage.length
            let start = max(0, min(adjusted(sel.location), len))
            let end = max(start, min(adjusted(NSMaxRange(sel)), len))
            tv.setSelectedRange(NSRange(location: start, length: end - start))
        }

        private func syncFromTextView(_ tv: NSTextView) {
            cancelPendingPublish()
            let serialized = serializeContent(from: tv.attributedString())
            // Keep lastPublishedSerialized in sync (else this looks like a remote change) and note a
            // pending user edit only if the content really changed.
            if serialized != parent.text { hasPendingUserEdit = true }
            lastPublishedSerialized = serialized
            parent.text = serialized
            parent.selectedRange = tv.selectedRange()
            postStyleChange(in: tv)
        }

        private func postStyleChange(in tv: NSTextView) {
            NotificationCenter.default.post(
                name: .editorActiveStylesDidChange,
                object: self,
                userInfo: ["styles": currentActiveStyles(in: tv)]
            )
        }

        func currentActiveStyles(in tv: NSTextView) -> Set<MarkdownAction> {
            var styles = typingModes
            let range = tv.selectedRange()
            guard tv.attributedString().length > 0 else { return styles }
            let idx = max(0, min(range.location, tv.attributedString().length - 1))
            let attrs = tv.attributedString().attributes(at: idx, effectiveRange: nil)
            if let font = attrs[.font] as? NSFont {
                let traits = font.fontDescriptor.symbolicTraits
                if traits.contains(.bold) { styles.insert(.bold) }
                if traits.contains(.italic) { styles.insert(.italic) }
            }
            if let ul = attrs[.underlineStyle] as? Int, ul == NSUnderlineStyle.single.rawValue {
                styles.insert(.underline)
            }
            if let st = attrs[.strikethroughStyle] as? Int, st == NSUnderlineStyle.single.rawValue {
                styles.insert(.strikethrough)
            }
            return styles
        }

        func toggleTypingMode(_ action: MarkdownAction) {
            typingModes.formSymmetricDifference([action])
            if let tv = textView { applyTypingAttributes(in: tv) }
        }

        func clearTypingModes() {
            typingModes.removeAll()
            if let tv = textView { applyTypingAttributes(in: tv) }
        }

        func applyTypingAttributes(in tv: NSTextView) {
            // Keep the size of the text at the caret (e.g. a heading). Rebuilding from the body font made
            // bold/italic toggled inside a heading type at body size.
            let caretSize = (tv.typingAttributes[.font] as? NSFont)?.pointSize ?? EditorTheme.baseFont.pointSize
            var attrs: [NSAttributedString.Key: Any] = [
                .font: EditorTheme.font(size: caretSize, weight: .regular),
                .foregroundColor: EditorTheme.textColor
            ]
            // Preserve the paragraph style (alignment) of the caret's paragraph as well.
            if let style = tv.typingAttributes[.paragraphStyle] {
                attrs[.paragraphStyle] = style
            }
            if typingModes.contains(.bold) {
                attrs[.font] = EditorTheme.font(size: caretSize, weight: .bold)
            }
            if typingModes.contains(.italic), let f = attrs[.font] as? NSFont {
                let traits = f.fontDescriptor.symbolicTraits.union(.italic)
                let d = f.fontDescriptor.withSymbolicTraits(traits)
                attrs[.font] = NSFont(descriptor: d, size: f.pointSize) ?? f
            }
            if typingModes.contains(.underline) {
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if typingModes.contains(.strikethrough) {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            tv.typingAttributes = attrs
        }

        func toolbarAlignmentSystemImage() -> String {
            guard let tv = textView else { return "text.alignleft" }
            let range = tv.selectedRange()
            guard tv.attributedString().length > 0 else { return "text.alignleft" }
            let idx = max(0, min(range.location, tv.attributedString().length - 1))
            let ps = tv.attributedString().attribute(.paragraphStyle, at: idx, effectiveRange: nil) as? NSParagraphStyle
            switch ps?.alignment {
            case .center: return "text.aligncenter"
            case .right: return "text.alignright"
            default: return "text.alignleft"
            }
        }

        func toolbarHeadingLevel() -> Int? {
            guard let tv = textView else { return nil }
            let range = tv.selectedRange()
            guard tv.attributedString().length > 0 else { return nil }
            let idx = max(0, min(range.location, tv.attributedString().length - 1))
            guard let font = tv.attributedString().attribute(.font, at: idx, effectiveRange: nil) as? NSFont else { return nil }
            let base = EditorTheme.baseFont.pointSize
            let size = font.pointSize
            if size >= base * 1.45 { return 1 }
            if size >= base * 1.25 { return 2 }
            if size >= base * 1.1 { return 3 }
            return nil
        }

        func presentNotePhotoPicker() {
            guard canUseNotePhotos, let tv = textView else { return }
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            panel.begin { response in
                guard response == .OK, let url = panel.url,
                      let image = NSImage(contentsOf: url) else { return }
                Task { @MainActor in
                    await self.uploadAndInsertPhoto(image, in: tv)
                }
            }
        }

        @MainActor
        private func uploadAndInsertPhoto(_ image: NSImage, in tv: NSTextView) async {
            guard let noteID = parent.noteCloudKitID else { return }

            let attachmentID = UUID()
            let recordName = "NotePhoto-\(attachmentID.uuidString)"
            guard let prepared = await NotePhotoAttachment.prepareAndSave(image, recordName: recordName) else {
                ErrorHandlingService.shared.reportOperationFailure(
                    module: "Notes",
                    detail: "That photo couldn't be prepared. Try a smaller image."
                )
                return
            }
            let uploadImage = prepared.image
            NotePhotoCloudHydrator.storeInMemoryCache(uploadImage, recordName: recordName)

            let width = NotePhotoAttachment.textColumnWidth(for: tv)
            let sz = NotePhotoAttachment.displaySize(for: uploadImage, width: width)
            let att = NSTextAttachment()
            att.image = NotePhotoAttachment.displayImageForInlineEditor(uploadImage)
            att.bounds = CGRect(origin: .zero, size: sz)
            let meta: [AnyHashable: Any] = [
                NotePhotoAttachment.dictRecordKey: recordName,
                NotePhotoAttachment.dictWidthKey: NSNumber(value: Double(width))
            ]
            let attachmentString = NSAttributedString(attachment: att)
            let mutable = NSMutableAttributedString(attributedString: attachmentString)
            mutable.addAttribute(.inkSlateNotePhoto, value: meta, range: NSRange(location: 0, length: mutable.length))
            let storageLen = tv.textStorage?.length ?? 0
            let insertLoc = min(max(0, tv.selectedRange().location), storageLen)
            let insertRange = NSRange(location: insertLoc, length: 0)
            isProgrammaticChange = true
            withPerformingEdit {
                if tv.shouldChangeText(in: insertRange, replacementString: mutable.string) {
                    tv.textStorage?.beginEditing()
                    tv.textStorage?.replaceCharacters(in: insertRange, with: mutable)
                    tv.textStorage?.endEditing()
                    let newLoc = min(insertLoc + mutable.length, tv.textStorage?.length ?? 0)
                    tv.setSelectedRange(NSRange(location: newLoc, length: 0))
                    tv.didChangeText()
                }
            }
            isProgrammaticChange = false
            refreshKnownPhotoRecordNames(from: tv.attributedString())
            syncFromTextView(tv)
            parent.onPhotoIndexChanged?(NotePhotoRefCollector.jsonIndex(for: tv.attributedString()))

            do {
                _ = try await CloudKitAssetService.shared.uploadNotePhoto(
                    jpegData: prepared.jpegData,
                    noteID: noteID,
                    attachmentID: attachmentID
                )
                NotePhotoSync.dequeuePending(recordName: recordName)
            } catch {
                NotePhotoSync.enqueuePending(recordName: recordName, noteID: noteID)
                ErrorHandlingService.shared.reportOperationFailure(
                    module: "Notes",
                    detail: "Photo added on this device, but iCloud sync failed. It will retry automatically."
                )
            }
        }

        private func promptForLink(_ tv: NSTextView) {
            let alert = NSAlert()
            alert.messageText = "Add Link"
            alert.informativeText = "Enter a URL"
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            input.placeholderString = "https://example.com"
            alert.accessoryView = input
            alert.addButton(withTitle: "Add")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                var urlString = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !urlString.isEmpty && !urlString.contains("://") { urlString = "https://" + urlString }
                guard !urlString.isEmpty, let url = URL(string: urlString), url.scheme != nil else { return }
                let range = tv.selectedRange()
                let storageLen = tv.textStorage?.length ?? 0
                let baseLinkAttributes: [NSAttributedString.Key: Any] = [
                    .link: url,
                    .foregroundColor: EditorTheme.linkColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue
                ]
                withPerformingEdit {
                    if range.length > 0, NSMaxRange(range) <= storageLen {
                        if tv.shouldChangeText(in: range, replacementString: nil) {
                            tv.textStorage?.beginEditing()
                            tv.textStorage?.addAttributes(baseLinkAttributes, range: range)
                            tv.textStorage?.endEditing()
                            tv.didChangeText()
                        }
                    } else {
                        // No selection: insert the host (or the URL itself) as linked text, like iOS.
                        let linkText = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host ?? urlString
                        var insertionAttrs = baseLinkAttributes
                        insertionAttrs[.font] = (tv.typingAttributes[.font] as? NSFont) ?? EditorTheme.baseFont
                        let insertion = NSAttributedString(string: linkText, attributes: insertionAttrs)
                        let insertLoc = min(max(0, range.location), storageLen)
                        let insertRange = NSRange(location: insertLoc, length: 0)
                        if tv.shouldChangeText(in: insertRange, replacementString: linkText) {
                            tv.textStorage?.beginEditing()
                            tv.textStorage?.replaceCharacters(in: insertRange, with: insertion)
                            tv.textStorage?.endEditing()
                            let newLoc = min(insertLoc + insertion.length, tv.textStorage?.length ?? 0)
                            tv.setSelectedRange(NSRange(location: newLoc, length: 0))
                            tv.didChangeText()
                        }
                    }
                }
                syncFromTextView(tv)
            }
        }
    }
}

final class MacEditorTextView: NSTextView {
    weak var owningCoordinator: MarkdownEditorMac.Coordinator?
}

enum MacWysiwygActionHandler {
    static func apply(_ action: MarkdownAction, to textView: NSTextView, coordinator: MarkdownEditorMac.Coordinator) {
        let range = textView.selectedRange()
        let storage = textView.textStorage
        guard let storage else { return }

        switch action {
        case .bold, .italic, .underline, .strikethrough:
            guard range.length > 0, NSMaxRange(range) <= storage.length else {
                coordinator.toggleTypingMode(action)
                return
            }
            coordinator.withPerformingEdit {
                guard textView.shouldChangeText(in: range, replacementString: nil) else { return }
                storage.beginEditing()
                storage.enumerateAttributes(in: range, options: []) { attrs, r, _ in
                    var newAttrs = attrs
                    switch action {
                    case .bold:
                        if let font = attrs[.font] as? NSFont {
                            var traits = font.fontDescriptor.symbolicTraits
                            if traits.contains(.bold) { traits.remove(.bold) } else { traits.insert(.bold) }
                            let d = font.fontDescriptor.withSymbolicTraits(traits)
                            newAttrs[.font] = NSFont(descriptor: d, size: font.pointSize) ?? font
                        }
                    case .italic:
                        if let font = attrs[.font] as? NSFont {
                            var traits = font.fontDescriptor.symbolicTraits
                            if traits.contains(.italic) { traits.remove(.italic) } else { traits.insert(.italic) }
                            let d = font.fontDescriptor.withSymbolicTraits(traits)
                            newAttrs[.font] = NSFont(descriptor: d, size: font.pointSize) ?? font
                        }
                    case .underline:
                        let current = (attrs[.underlineStyle] as? Int) == NSUnderlineStyle.single.rawValue
                        newAttrs[.underlineStyle] = current ? 0 : NSUnderlineStyle.single.rawValue
                    case .strikethrough:
                        let current = (attrs[.strikethroughStyle] as? Int) == NSUnderlineStyle.single.rawValue
                        newAttrs[.strikethroughStyle] = current ? 0 : NSUnderlineStyle.single.rawValue
                    default: break
                    }
                    storage.setAttributes(newAttrs, range: r)
                }
                storage.endEditing()
                textView.didChangeText()
            }
        case .removeFormat:
            // With no selection, only reset typing attributes (matches iOS; never wipe the whole note).
            if range.length > 0, NSMaxRange(range) <= storage.length {
                coordinator.withPerformingEdit {
                    guard textView.shouldChangeText(in: range, replacementString: nil) else { return }
                    var preserved: [(range: NSRange, attrs: [NSAttributedString.Key: Any])] = []
                    let keepKeys: [NSAttributedString.Key] = [.attachment, .inkSlateNotePhoto, .link]
                    storage.enumerateAttributes(in: range, options: []) { attrs, r, _ in
                        var kept: [NSAttributedString.Key: Any] = [:]
                        for k in keepKeys { if let v = attrs[k] { kept[k] = v } }
                        if !kept.isEmpty { preserved.append((r, kept)) }
                    }
                    storage.beginEditing()
                    storage.setAttributes([
                        .font: EditorTheme.baseFont,
                        .foregroundColor: EditorTheme.textColor
                    ], range: range)
                    for run in preserved { storage.addAttributes(run.attrs, range: run.range) }
                    storage.endEditing()
                    textView.didChangeText()
                }
            }
            coordinator.clearTypingModes()
        case .header1, .header2, .header3:
            let size: CGFloat
            switch action {
            case .header1: size = EditorTheme.baseFont.pointSize * 1.5
            case .header2: size = EditorTheme.baseFont.pointSize * 1.3
            case .header3: size = EditorTheme.baseFont.pointSize * 1.15
            default: size = EditorTheme.baseFont.pointSize
            }
            let headingFont = EditorTheme.font(size: size, weight: .bold)
            let clampedLoc = min(max(0, range.location), storage.length)
            let clampedLen = min(range.length, storage.length - clampedLoc)
            let para = (storage.string as NSString).paragraphRange(for: NSRange(location: clampedLoc, length: clampedLen))
            if para.length > 0, NSMaxRange(para) <= storage.length {
                coordinator.withPerformingEdit {
                    guard textView.shouldChangeText(in: para, replacementString: nil) else { return }
                    storage.beginEditing()
                    storage.addAttribute(.font, value: headingFont, range: para)
                    storage.endEditing()
                    textView.didChangeText()
                }
            } else {
                var ta = textView.typingAttributes
                ta[.font] = headingFont
                textView.typingAttributes = ta
            }
        case .alignLeft, .alignCenter, .alignRight:
            let alignment: NSTextAlignment = action == .alignLeft ? .left : (action == .alignCenter ? .center : .right)
            let clampedLoc = min(max(0, range.location), storage.length)
            let clampedLen = min(range.length, storage.length - clampedLoc)
            let para = (storage.string as NSString).paragraphRange(for: NSRange(location: clampedLoc, length: clampedLen))
            if para.length > 0, para.location < storage.length, NSMaxRange(para) <= storage.length {
                let existing = storage.attribute(.paragraphStyle, at: para.location, effectiveRange: nil) as? NSParagraphStyle
                let style = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                style.alignment = alignment
                coordinator.withPerformingEdit {
                    guard textView.shouldChangeText(in: para, replacementString: nil) else { return }
                    storage.beginEditing()
                    storage.addAttribute(.paragraphStyle, value: style, range: para)
                    storage.endEditing()
                    textView.didChangeText()
                }
            }
            var ta = textView.typingAttributes
            let existingTA = ta[.paragraphStyle] as? NSParagraphStyle
            let taStyle = (existingTA?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            taStyle.alignment = alignment
            ta[.paragraphStyle] = taStyle
            textView.typingAttributes = ta
        case .indent:
            coordinator.applyIndent(outdent: false, in: textView)
        case .outdent:
            coordinator.applyIndent(outdent: true, in: textView)
        case .bulletList, .numberedList:
            let full = storage.string as NSString
            let lrs = WysiwygActionHandler.lineRangesCoveredBySelection(full, range)
            guard !lrs.isEmpty else { return }

            let rawLines = WysiwygActionHandler.stringLinesFromBlock(full, lrs)
            var newLines = rawLines.map { WysiwygActionHandler.transformListLine($0, action: action) }
            if lrs.count > 1, action == .numberedList, let br = WysiwygActionHandler.blockRangeForLineRanges(lrs) {
                let docLines = full.components(separatedBy: "\n")
                let startLineIdx = full.substring(to: min(br.location, full.length)).filter { $0 == "\n" }.count
                var nextNumberByIndent: [String: Int] = [
                    "": WysiwygActionHandler.nextTopLevelDecimal(before: startLineIdx, lines: docLines)
                ]
                func renumberDecimalLineIfNeeded(_ line: String) -> String {
                    let indent = WysiwygActionHandler.leadingSpacePrefix(line)
                    let afterIndent = String(line.dropFirst(indent.count))
                    let nsAfter = afterIndent as NSString
                    let decRange = nsAfter.range(of: "^\\d+\\. ", options: .regularExpression)
                    guard decRange.location != NSNotFound else { return line }
                    let current = nextNumberByIndent[indent] ?? 1
                    nextNumberByIndent[indent] = current + 1
                    let rest = nsAfter.substring(from: decRange.location + decRange.length)
                    return indent + "\(current). " + rest
                }
                newLines = newLines.map(renumberDecimalLineIfNeeded)
            }

            // Replace only the changed prefix of each line (in reverse order) so trailing newlines,
            // inline formatting (bold/italic/links/headings), and inline photos are preserved.
            var edits: [(range: NSRange, text: String)] = []
            var totalDelta = 0
            for (lr, pair) in zip(lrs, zip(rawLines, newLines)) {
                let (oldLine, newLine) = pair
                if newLine == oldLine { continue }
                let o = Array(oldLine.utf16)
                let n = Array(newLine.utf16)
                var suffix = 0
                while suffix < min(o.count, n.count), o[o.count - 1 - suffix] == n[n.count - 1 - suffix] { suffix += 1 }
                let oldHeadLen = o.count - suffix
                let newHead = String(decoding: n[0..<(n.count - suffix)], as: UTF16.self)
                edits.append((NSRange(location: lr.location, length: oldHeadLen), newHead))
                totalDelta += n.count - o.count
            }
            guard !edits.isEmpty else { return }

            let um = textView.undoManager
            um?.beginUndoGrouping()
            coordinator.withPerformingEdit {
                for edit in edits.reversed() where NSMaxRange(edit.range) <= storage.length {
                    if textView.shouldChangeText(in: edit.range, replacementString: edit.text) {
                        storage.beginEditing()
                        storage.replaceCharacters(in: edit.range, with: edit.text)
                        let insertedLen = (edit.text as NSString).length
                        if insertedLen > 0, edit.range.location + insertedLen <= storage.length {
                            let insertedRange = NSRange(location: edit.range.location, length: insertedLen)
                            storage.removeAttribute(.attachment, range: insertedRange)
                            storage.removeAttribute(.inkSlateNotePhoto, range: insertedRange)
                            if storage.attribute(.link, at: insertedRange.location, effectiveRange: nil) != nil {
                                storage.removeAttribute(.link, range: insertedRange)
                                storage.removeAttribute(.underlineStyle, range: insertedRange)
                                storage.addAttribute(.foregroundColor, value: EditorTheme.textColor, range: insertedRange)
                            }
                        }
                        storage.endEditing()
                        textView.didChangeText()
                    }
                }
            }
            um?.endUndoGrouping()

            if lrs.count > 1, let last = lrs.last {
                let lastRaw = full.substring(with: last)
                let lastEnd = NSMaxRange(last) - (lastRaw.hasSuffix("\n") ? 1 : 0)
                let start = lrs[0].location
                let len = storage.length
                let selLoc = min(start, len)
                let selLen = min(max(0, lastEnd + totalDelta - start), len - selLoc)
                textView.setSelectedRange(NSRange(location: selLoc, length: selLen))
            } else {
                let lineRange = lrs[0]
                let raw = full.substring(with: lineRange) as String
                let hadTrailingNewline = raw.hasSuffix("\n")
                let oldLine = rawLines[0]
                let newCore = newLines[0]
                var cursorInLine = max(0, range.location - lineRange.location)
                cursorInLine = min(cursorInLine, (oldLine as NSString).length)
                if hadTrailingNewline, range.location >= lineRange.location + (oldLine as NSString).length {
                    cursorInLine = (oldLine as NSString).length
                }
                let pOld = WysiwygActionHandler.listMarkerPrefixUTF16Length(oldLine) ?? 0
                let pNew = WysiwygActionHandler.listMarkerPrefixUTF16Length(newCore) ?? 0
                let newCursorInLine = WysiwygActionHandler.newCursorInLineAfterListEdit(
                    oldLine: oldLine, newLine: newCore, cursorInLine: cursorInLine, pOld: pOld, pNew: pNew
                )
                let nCore = (newCore as NSString).length
                let clamped = min(max(0, newCursorInLine), nCore)
                textView.setSelectedRange(NSRange(location: min(lineRange.location + clamped, storage.length), length: 0))
            }
        default:
            break
        }
    }
}

struct MarkdownPreviewTextViewMac: NSViewRepresentable {
    let content: String
    var preferredColumnWidth: CGFloat

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainer?.containerSize = NSSize(width: preferredColumnWidth, height: .greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        let column = max(60, preferredColumnWidth)
        context.coordinator.lastContent = content
        context.coordinator.lastWidth = column
        if let (attr, _) = MarkdownSerialization.deserialize(content, maxWidth: column) {
            let mutable = NSMutableAttributedString(attributedString: attr)
            NotePhotoAttachment.repairAttachmentBounds(in: mutable, columnWidth: column)
            textView.textStorage?.setAttributedString(mutable)
            NotePhotoCloudHydrator.hydrate(textView: textView, overrideColumnWidth: column)
            DispatchQueue.main.async {
                NotePhotoCloudHydrator.hydrate(textView: textView, overrideColumnWidth: column)
            }
        } else {
            textView.string = content
        }
        scrollView.documentView = textView
        return scrollView
    }

    /// Remembers what is currently shown so unrelated SwiftUI updates don't rebuild the whole note.
    final class Coordinator {
        var lastContent: String?
        var lastWidth: CGFloat = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? NSTextView else { return }
        let column = max(60, preferredColumnWidth)
        if context.coordinator.lastContent == content, context.coordinator.lastWidth == column {
            NotePhotoCloudHydrator.hydrate(textView: textView, overrideColumnWidth: column)
            return
        }
        context.coordinator.lastContent = content
        context.coordinator.lastWidth = column
        if let (attr, _) = MarkdownSerialization.deserialize(content, maxWidth: column) {
            let mutable = NSMutableAttributedString(attributedString: attr)
            NotePhotoAttachment.repairAttachmentBounds(in: mutable, columnWidth: column)
            textView.textStorage?.setAttributedString(mutable)
            NotePhotoCloudHydrator.hydrate(textView: textView, overrideColumnWidth: column)
            DispatchQueue.main.async {
                NotePhotoCloudHydrator.hydrate(textView: textView, overrideColumnWidth: column)
            }
        } else {
            textView.string = content
        }
    }
}

enum WysiwygActionHandler {
    static func nextTopLevelDecimal(before lineIndex: Int, lines: [String]) -> Int {
        let upper = min(lineIndex - 1, lines.count - 1)
        guard upper >= 0 else { return 1 }
        for i in stride(from: upper, through: 0, by: -1) {
            let raw = lines[i]
            if raw.first == " " { continue }
            if let r = raw.range(of: "^\\d+\\. ", options: .regularExpression) {
                if let n = Int(String(raw[r].dropLast(2))) { return n + 1 }
            }
        }
        return 1
    }

    static func lineRangesCoveredBySelection(_ full: NSString, _ sel: NSRange) -> [NSRange] {
        guard full.length > 0 else { return [NSRange(location: 0, length: 0)] }
        if sel.length == 0 {
            let pos = min(max(0, sel.location), full.length)
            return [full.lineRange(for: NSRange(location: pos, length: 0))]
        }
        let endChar = min(max(0, NSMaxRange(sel) - 1), max(0, full.length - 1))
        let a = min(max(0, sel.location), endChar)
        let firstL = full.lineRange(for: NSRange(location: a, length: 0))
        let lastL = full.lineRange(for: NSRange(location: endChar, length: 0))
        let endBound = NSMaxRange(lastL)
        var r: [NSRange] = []
        var c = firstL.location
        var safety = 0
        while c < endBound, safety < 20_000 {
            safety += 1
            let lr = full.lineRange(for: NSRange(location: c, length: 0))
            r.append(lr)
            let n = NSMaxRange(lr)
            if n <= c { break }
            c = n
        }
        return r
    }

    static func blockRangeForLineRanges(_ lrs: [NSRange]) -> NSRange? {
        guard let f = lrs.first, let l = lrs.last else { return nil }
        return NSRange(location: f.location, length: NSMaxRange(l) - f.location)
    }

    static func stringLinesFromBlock(_ full: NSString, _ lrs: [NSRange]) -> [String] {
        lrs.map { r in
            var s = full.substring(with: r) as String
            if s.hasSuffix("\n") { s = String(s.dropLast()) }
            return s
        }
    }

    static func convertNumberedLineToBulletLine(_ line: String) -> String {
        let n = line as NSString
        let r1 = n.range(of: "^\\s*\\d+\\. ", options: .regularExpression)
        if r1.location != NSNotFound { return n.replacingCharacters(in: r1, with: leadingSpacePrefix(line) + "• ") }
        let r2 = n.range(of: "^\\s*\\d+\\) ", options: .regularExpression)
        if r2.location != NSNotFound { return n.replacingCharacters(in: r2, with: leadingSpacePrefix(line) + "• ") }
        let r3 = n.range(of: "^\\s*[a-z]\\) ", options: .regularExpression)
        if r3.location != NSNotFound { return n.replacingCharacters(in: r3, with: leadingSpacePrefix(line) + "◦ ") }
        return line
    }

    static func convertBulletLineToNumberedLine(_ line: String) -> String {
        let n = line as NSString
        let r1 = n.range(of: "^\\s*• ", options: .regularExpression)
        if r1.location != NSNotFound { return n.replacingCharacters(in: r1, with: leadingSpacePrefix(line) + "1. ") }
        let r2 = n.range(of: "^\\s*◦ ", options: .regularExpression)
        if r2.location != NSNotFound { return n.replacingCharacters(in: r2, with: leadingSpacePrefix(line) + "a) ") }
        let r3 = n.range(of: "^\\s*▪ ", options: .regularExpression)
        if r3.location != NSNotFound { return n.replacingCharacters(in: r3, with: leadingSpacePrefix(line) + "1) ") }
        return line
    }

    static func addListMarkerToPlainLine(_ line: String, numbered: Bool) -> String {
        let sp = leadingSpacePrefix(line)
        let core = String(line.dropFirst(sp.count))
        if numbered { return sp + "1. " + core }
        return sp + "• " + core
    }

    static func transformListLine(_ line: String, action: MarkdownAction) -> String {
        let n = line as NSString
        let r = line.startIndex..<line.endIndex
        let rNS = NSRange(r, in: line)
        let hasNumber = n.range(of: "^\\s*\\d+\\. ", options: .regularExpression, range: rNS).location != NSNotFound
            || n.range(of: "^\\s*\\d+\\) ", options: .regularExpression, range: rNS).location != NSNotFound
            || n.range(of: "^\\s*[a-z]\\) ", options: .regularExpression, range: rNS).location != NSNotFound
        let hasBullet = n.range(of: "^\\s*[•◦▪] ", options: .regularExpression, range: rNS).location != NSNotFound
        switch action {
        case .bulletList:
            if hasNumber { return convertNumberedLineToBulletLine(line) }
            if hasBullet { return removeListMarkerForToggle(line, bullet: true) }
            return addListMarkerToPlainLine(line, numbered: false)
        case .numberedList:
            if hasNumber { return removeListMarkerForToggle(line, bullet: false) }
            if hasBullet { return convertBulletLineToNumberedLine(line) }
            return addListMarkerToPlainLine(line, numbered: true)
        default: return line
        }
    }

    static func listMarkerPrefixUTF16Length(_ line: String) -> Int? {
        let n = line as NSString
        let paren = n.range(of: "^\\s*\\d+\\) ", options: .regularExpression)
        if paren.location != NSNotFound { return paren.length }
        let letter = n.range(of: "^\\s*[a-z]\\) ", options: .regularExpression)
        if letter.location != NSNotFound { return letter.length }
        let numbered = n.range(of: "^\\s*\\d+\\. ", options: .regularExpression)
        if numbered.location != NSNotFound { return numbered.length }
        let bullet = n.range(of: "^\\s*[•◦▪] ", options: .regularExpression)
        if bullet.location != NSNotFound { return bullet.length }
        return nil
    }

    static func leadingSpacePrefix(_ line: String) -> String {
        String(line.prefix(while: { $0 == " " }))
    }

    static func removeListMarkerForToggle(_ line: String, bullet: Bool) -> String {
        let n = line as NSString
        if bullet {
            for p in ["^\\s*• ", "^\\s*◦ ", "^\\s*▪ "] {
                let r = n.range(of: p, options: .regularExpression)
                if r.location != NSNotFound { return n.replacingCharacters(in: r, with: "") }
            }
            return line
        } else {
            for p in ["^\\s*\\d+\\. ", "^\\s*\\d+\\) ", "^\\s*[a-z]\\) "] {
                let r = n.range(of: p, options: .regularExpression)
                if r.location != NSNotFound { return n.replacingCharacters(in: r, with: "") }
            }
            return line
        }
    }

    static func newCursorInLineAfterListEdit(oldLine: String, newLine: String, cursorInLine: Int, pOld: Int, pNew: Int) -> Int {
        if cursorInLine < pOld {
            return min(cursorInLine, pNew)
        }
        let diff = pNew - pOld
        return cursorInLine + diff
    }
}
#endif
