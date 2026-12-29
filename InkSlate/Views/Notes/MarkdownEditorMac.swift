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
        textView.postsFrameChangedNotifications = true
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: scrollView.contentSize.width, height: .greatestFiniteMagnitude)
        textView.linkTextAttributes = [
            .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        textView.delegate = context.coordinator
        textView.owningCoordinator = context.coordinator

        scrollView.documentView = textView
        context.coordinator.attachTextView(textView)

        let attributed = context.coordinator.deserializeContent(text)
        textView.textStorage?.setAttributedString(attributed)
        context.coordinator.refreshKnownPhotoRecordNames(from: textView.attributedString())
        context.coordinator.lastPublishedSerialized = text
        NotePhotoCloudHydrator.hydrate(textView: textView)
        context.coordinator.applyTypingAttributes(in: textView)
        context.coordinator.syncToolbarActiveStyles()

        if autoFocusOnAppear {
            DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        }

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? MacEditorTextView else { return }
        context.coordinator.parent = self
        context.coordinator.attachTextView(textView)
        guard textView.window?.firstResponder !== textView,
              !context.coordinator.hasUnpublishedTyping else { return }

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

        context.coordinator.updateGeneration &+= 1
        let generation = context.coordinator.updateGeneration
        let targetText = text

        DispatchQueue.main.async {
            guard textView.window?.firstResponder !== textView,
                  !context.coordinator.hasUnpublishedTyping,
                  context.coordinator.updateGeneration == generation else { return }
            if context.coordinator.lastPublishedSerialized == targetText { return }
            let range = textView.selectedRange()
            let attributed = context.coordinator.deserializeContent(targetText)
            context.coordinator.clearUndoHistory()
            textView.textStorage?.setAttributedString(attributed)
            context.coordinator.refreshKnownPhotoRecordNames(from: textView.attributedString())
            context.coordinator.lastPublishedSerialized = targetText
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
            context.coordinator.syncToolbarActiveStyles()
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        if coordinator.hasUnpublishedTyping {
            coordinator.flushPendingEditsToParent()
        }
        coordinator.clearUndoHistory()
    }

    func makeCoordinator() -> Coordinator {
        let coord = Coordinator(self)
        coordinatorRef = coord
        return coord
    }

    final class Coordinator: NSObject, NSTextViewDelegate, MarkdownEditorCoordinating {
        var parent: MarkdownEditorMac
        weak var textView: MacEditorTextView?
        /// Isolated undo manager so note undo history never leaks across window fields or other notes.
        private let editorUndo = UndoManager()
        private var isProgrammaticChange = false
        var lastPublishedSerialized: String?
        private var hasPendingUserEdit = false
        /// Typing is serialized/published after a short pause (like iOS) instead of on every keystroke.
        private(set) var hasUnpublishedTyping = false
        private var saveWorkItem: DispatchWorkItem?
        private var serializeToken = 0
        /// Monotonic token invalidating stale queued `updateNSView` async replacements.
        fileprivate var updateGeneration = 0
        /// True while this coordinator itself is editing the storage through shouldChangeText/didChangeText
        /// (list helpers), so its own delegate hooks don't react to those edits again.
        private var isPerformingEdit = false
        private var isRenumbering = false
        private var renumberWorkItem: DispatchWorkItem?
        private(set) var lastKnownPhotoRecordNames: Set<String> = []
        private var pendingPhotoDeletions: Set<String> = []
        private var notePhotoCachesWarmedObserver: NSObjectProtocol?
        private var frameChangeObserver: NSObjectProtocol?
        private var lastObservedColumnWidth: CGFloat = 0
        private var lastSelectionForModeSync: NSRange?
        private var hasExplicitTypingModeOverride = false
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
            if let frameChangeObserver {
                NotificationCenter.default.removeObserver(frameChangeObserver)
            }
            saveWorkItem?.cancel()
            renumberWorkItem?.cancel()
        }

        func attachTextView(_ tv: MacEditorTextView) {
            if textView === tv && frameChangeObserver != nil { return }
            if let frameChangeObserver {
                NotificationCenter.default.removeObserver(frameChangeObserver)
                self.frameChangeObserver = nil
            }
            textView = tv
            lastObservedColumnWidth = NotePhotoAttachment.textColumnWidth(for: tv)
            frameChangeObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: tv,
                queue: .main
            ) { [weak self, weak tv] _ in
                guard let self, let tv, let storage = tv.textStorage else { return }
                let col = NotePhotoAttachment.textColumnWidth(for: tv)
                guard abs(col - self.lastObservedColumnWidth) > 4 else { return }
                self.lastObservedColumnWidth = col
                guard storage.length > 0 else { return }
                let hasPhotos = !NotePhotoRefCollector.recordNames(in: storage).isEmpty
                guard hasPhotos else { return }
                let fullRange = NSRange(location: 0, length: storage.length)
                let prevProg = self.isProgrammaticChange
                self.isProgrammaticChange = true
                storage.beginEditing()
                NotePhotoAttachment.repairAttachmentBounds(in: storage, columnWidth: col)
                storage.edited(.editedAttributes, range: fullRange, changeInLength: 0)
                storage.endEditing()
                self.isProgrammaticChange = prevProg
                NotePhotoAttachment.invalidateLayout(
                    for: fullRange,
                    in: storage,
                    textLayoutManager: tv.textLayoutManager
                )
                tv.needsLayout = true
                tv.needsDisplay = true
                NotePhotoCloudHydrator.hydrate(textView: tv, overrideColumnWidth: col)
            }
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            editorUndo
        }

        func clearUndoHistory() {
            editorUndo.removeAllActions()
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

        var editorUndoManager: UndoManager? { editorUndo }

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
            updateGeneration &+= 1
            let serialized = serializeContent(from: tv.attributedString())
            lastPublishedSerialized = serialized
            parent.text = serialized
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
            renumberWorkItem?.cancel()
            isProgrammaticChange = true
            defer { isProgrammaticChange = false }
            cancelPendingPublish()
            updateGeneration &+= 1
            clearUndoHistory()
            let attributed = deserializeContent(text)
            tv.textStorage?.setAttributedString(attributed)
            refreshKnownPhotoRecordNames(from: tv.attributedString())
            pendingPhotoDeletions.subtract(lastKnownPhotoRecordNames)
            lastPublishedSerialized = text
            parent.text = text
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

        func syncToolbarActiveStyles() {
            guard let tv = textView else { return }
            postStyleChange(in: tv)
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticChange,
                  let tv = textView,
                  !NotePhotoCloudHydrator.isHydrating(tv),
                  !tv.hasMarkedText() else { return }
            hasPendingUserEdit = true
            updateGeneration &+= 1

            if editorUndo.isUndoing || editorUndo.isRedoing {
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
                        let serialized = MarkdownSerialization.serialize(snapshot, alreadyStripped: true)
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
            let sel = tv.selectedRange()

            if hasExplicitTypingModeOverride, sel == lastSelectionForModeSync {
                postStyleChange(in: tv)
                return
            }
            hasExplicitTypingModeOverride = false
            lastSelectionForModeSync = sel

            let attrs = inspectionAttributes(in: tv)
            setTypingModesFromAttributes(attrs, in: tv)
            postStyleChange(in: tv)
        }

        private func inspectionAttributes(in tv: NSTextView) -> [NSAttributedString.Key: Any] {
            let attrStr = tv.attributedString()
            let len = attrStr.length
            let sel = tv.selectedRange()
            let caret = sel.location

            if len == 0 || (sel.length == 0 && caret >= len) {
                return tv.typingAttributes
            }
            if sel.length > 0 {
                let idx = max(0, min(caret, len - 1))
                return attrStr.attributes(at: idx, effectiveRange: nil)
            }
            if caret > 0 {
                let ns = attrStr.string as NSString
                let prevIsNewline = ns.character(at: caret - 1) == 0x0A
                let currIsNewline = caret < len && ns.character(at: caret) == 0x0A
                if prevIsNewline && currIsNewline {
                    return tv.typingAttributes
                } else if prevIsNewline && caret < len {
                    return attrStr.attributes(at: caret, effectiveRange: nil)
                }
                let idx = max(0, min(caret - 1, len - 1))
                return attrStr.attributes(at: idx, effectiveRange: nil)
            }
            return attrStr.attributes(at: 0, effectiveRange: nil)
        }

        func setTypingModesFromAttributes(_ attrs: [NSAttributedString.Key: Any], in tv: NSTextView) {
            var newModes = Set<MarkdownAction>()
            if let f = attrs[.font] as? NSFont {
                var ta = tv.typingAttributes
                ta[.font] = f
                ta.removeValue(forKey: .link)
                tv.typingAttributes = ta
                let traits = f.fontDescriptor.symbolicTraits
                if traits.contains(.bold) { newModes.insert(.bold) }
                if traits.contains(.italic) { newModes.insert(.italic) }
            }
            if (attrs[.underlineStyle] as? Int) == NSUnderlineStyle.single.rawValue {
                newModes.insert(.underline)
            }
            if (attrs[.strikethroughStyle] as? Int) == NSUnderlineStyle.single.rawValue {
                newModes.insert(.strikethrough)
            }
            typingModes = newModes
        }

        func handleMarkdownAction(_ action: MarkdownAction) {
            guard let tv = textView else { return }

            switch action {
            case .undo:
                guard editorUndo.canUndo else { return }
                renumberWorkItem?.cancel()
                flushPendingEditsToParent()
                isProgrammaticChange = true
                defer { isProgrammaticChange = false }
                editorUndo.undo()
                setTypingModesFromAttributes(inspectionAttributes(in: tv), in: tv)
                syncFromTextView(tv)
                return
            case .redo:
                guard editorUndo.canRedo else { return }
                renumberWorkItem?.cancel()
                flushPendingEditsToParent()
                isProgrammaticChange = true
                defer { isProgrammaticChange = false }
                editorUndo.redo()
                setTypingModesFromAttributes(inspectionAttributes(in: tv), in: tv)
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

        private func isHeadingLine(_ tv: NSTextView, lineRange: NSRange) -> Bool {
            let attrStr = tv.attributedString()
            guard attrStr.length > 0, lineRange.location < attrStr.length else { return false }
            let idx = max(0, min(lineRange.location, attrStr.length - 1))
            let attrs = attrStr.attributes(at: idx, effectiveRange: nil)
            guard let font = attrs[.font] as? NSFont else { return false }
            let base = EditorTheme.baseFont.pointSize
            guard font.pointSize >= base * 1.07 else { return false }
            guard let p = attrs[.paragraphStyle] as? NSParagraphStyle else { return false }
            return p.paragraphSpacingBefore >= 2 && p.lineSpacing > 0
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            guard let string = replacementString else { return true }
            if isPerformingEdit || isRenumbering || textView.hasMarkedText() { return true }

            // Return: continue/outdent/end list, or exit heading / underline / strikethrough / link.
            if string == "\n", affectedCharRange.length == 0 {
                if handleListReturn(in: textView) {
                    return false
                }
                let ns = textView.string as NSString
                let clampedLoc = min(max(0, affectedCharRange.location), ns.length)
                let lineR = ns.lineRange(for: NSRange(location: clampedLoc, length: 0))
                if isHeadingLine(textView, lineRange: lineR) {
                    editorUndo.beginUndoGrouping()
                    isPerformingEdit = true
                    textView.insertText("\n", replacementRange: affectedCharRange)
                    isPerformingEdit = false
                    var ta = textView.typingAttributes
                    let existingAlign = (ta[.paragraphStyle] as? NSParagraphStyle)?.alignment ?? .natural
                    ta[.font] = EditorTheme.baseFont
                    ta[.foregroundColor] = EditorTheme.textColor
                    ta[.paragraphStyle] = MacWysiwygActionHandler.bodyParagraphStyle(preservingAlignment: existingAlign)
                    ta.removeValue(forKey: .underlineStyle)
                    ta.removeValue(forKey: .strikethroughStyle)
                    ta.removeValue(forKey: .link)
                    textView.typingAttributes = ta
                    setTypingModesFromAttributes(ta, in: textView)
                    editorUndo.endUndoGrouping()
                    syncFromTextView(textView)
                    return false
                }
                let hasUnderline = (textView.typingAttributes[.underlineStyle] as? Int) == NSUnderlineStyle.single.rawValue
                let hasStrike = (textView.typingAttributes[.strikethroughStyle] as? Int) == NSUnderlineStyle.single.rawValue
                let hasLink = textView.typingAttributes[.link] != nil
                if hasUnderline || hasStrike || hasLink {
                    editorUndo.beginUndoGrouping()
                    isPerformingEdit = true
                    textView.insertText("\n", replacementRange: affectedCharRange)
                    isPerformingEdit = false
                    var ta = textView.typingAttributes
                    ta.removeValue(forKey: .underlineStyle)
                    ta.removeValue(forKey: .strikethroughStyle)
                    ta.removeValue(forKey: .link)
                    ta[.foregroundColor] = EditorTheme.textColor
                    textView.typingAttributes = ta
                    setTypingModesFromAttributes(ta, in: textView)
                    editorUndo.endUndoGrouping()
                    syncFromTextView(textView)
                    return false
                }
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
                    let matchedAction: MarkdownAction?
                    if textBeforeCursor.range(of: "^[ \t]*[-*+]$", options: .regularExpression) != nil {
                        matchedAction = .bulletList
                    } else if textBeforeCursor.range(of: "^[ \t]*\\d+\\.$", options: .regularExpression) != nil {
                        matchedAction = .numberedList
                    } else {
                        matchedAction = nil
                    }
                    if let action = matchedAction {
                        // Preserve leading indent before the typed trigger ("-", "*", "+", "1.").
                        let lead = WordListLineKind.leadingPrefix(textBeforeCursor)
                        let markerStart = lineR.location + (lead as NSString).length
                        let triggerRange = NSRange(location: markerStart, length: max(0, affectedCharRange.location - markerStart))
                        isProgrammaticChange = true
                        defer { isProgrammaticChange = false }
                        editorUndo.beginUndoGrouping()
                        performEdit(in: textView, range: triggerRange, with: "", selection: NSRange(location: markerStart, length: 0))
                        MacWysiwygActionHandler.apply(action, to: textView, coordinator: self)
                        editorUndo.endUndoGrouping()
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
            storage.beginEditing()
            storage.replaceCharacters(in: range, with: string)
            storage.endEditing()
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
            let contentLength = line.hasSuffix("\n") ? lineR.length - 1 : lineR.length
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
                performEdit(
                    in: tv,
                    range: NSRange(location: lineR.location, length: contentLength),
                    with: "",
                    selection: NSRange(location: lineR.location, length: 0)
                )
                return true
            case .replaceLine(let outdented):
                // Empty indented list item: outdent one level instead of clearing the whole list.
                let newCaret = lineR.location + (outdented as NSString).length
                performEdit(
                    in: tv,
                    range: NSRange(location: lineR.location, length: contentLength),
                    with: outdented,
                    selection: NSRange(location: newCaret, length: 0)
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
        /// Wrapped in a single `beginEditing`/`endEditing` with a single `didChangeText()` after the loop.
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

            let prevProg = isProgrammaticChange
            isProgrammaticChange = true
            isPerformingEdit = true
            editorUndo.beginUndoGrouping()
            storage.beginEditing()
            var didModify = false
            for edit in edits.reversed() where NSMaxRange(edit.range) <= storage.length {
                if tv.shouldChangeText(in: edit.range, replacementString: edit.text) {
                    storage.replaceCharacters(in: edit.range, with: edit.text)
                    didModify = true
                }
            }
            storage.endEditing()
            editorUndo.endUndoGrouping()
            isPerformingEdit = false
            isProgrammaticChange = prevProg
            if didModify {
                tv.didChangeText()
            }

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
            if editorUndo.isUndoing || editorUndo.isRedoing { return }
            renumberWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self, let tv = self.textView else { return }
                self.renumberDecimalLists(in: tv)
            }
            renumberWorkItem = item
            DispatchQueue.main.async(execute: item)
        }

        /// Keeps "1. 2. 3." blocks consecutive after edits (insert/delete/move of items)
        /// in a single editing transaction without adding an extra undo step.
        private func renumberDecimalLists(in tv: NSTextView) {
            guard !editorUndo.isUndoing, !editorUndo.isRedoing,
                  !tv.hasMarkedText(), let storage = tv.textStorage else { return }
            let changes = ListEditingLogic.decimalRenumberChanges(in: storage.string)
            guard !changes.isEmpty else { return }
            let sel = tv.selectedRange()

            let prevProg = isProgrammaticChange
            isProgrammaticChange = true
            isRenumbering = true
            defer {
                isRenumbering = false
                isProgrammaticChange = prevProg
            }

            let hadUndoEnabled = editorUndo.isUndoRegistrationEnabled
            if hadUndoEnabled { editorUndo.disableUndoRegistration() }
            storage.beginEditing()
            for change in changes.reversed() where NSMaxRange(change.range) <= storage.length {
                storage.replaceCharacters(in: change.range, with: change.newMarker)
            }
            storage.endEditing()
            if hadUndoEnabled { editorUndo.enableUndoRegistration() }
            tv.didChangeText()

            func adjusted(_ position: Int) -> Int {
                var shift = 0
                for change in changes {
                    let newLen = (change.newMarker as NSString).length
                    if NSMaxRange(change.range) <= position {
                        shift += newLen - change.range.length
                    } else if change.range.location < position {
                        return change.range.location + shift + newLen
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

            cancelPendingPublish()
            updateGeneration &+= 1
            let serialized = serializeContent(from: tv.attributedString())
            lastPublishedSerialized = serialized
            parent.text = serialized
        }

        fileprivate func syncFromTextView(_ tv: NSTextView) {
            cancelPendingPublish()
            updateGeneration &+= 1
            let serialized = serializeContent(from: tv.attributedString())
            if serialized != parent.text { hasPendingUserEdit = true }
            lastPublishedSerialized = serialized
            parent.text = serialized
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
            let attrStr = tv.attributedString()
            let attrs: [NSAttributedString.Key: Any] = (attrStr.length == 0 || range.length == 0)
                ? tv.typingAttributes
                : inspectionAttributes(in: tv)

            if let font = attrs[.font] as? NSFont {
                let traits = font.fontDescriptor.symbolicTraits
                if traits.contains(.bold) { styles.insert(.bold) } else { styles.remove(.bold) }
                if traits.contains(.italic) { styles.insert(.italic) } else { styles.remove(.italic) }
            }
            if (attrs[.underlineStyle] as? Int) == NSUnderlineStyle.single.rawValue {
                styles.insert(.underline)
            } else {
                styles.remove(.underline)
            }
            if (attrs[.strikethroughStyle] as? Int) == NSUnderlineStyle.single.rawValue {
                styles.insert(.strikethrough)
            } else {
                styles.remove(.strikethrough)
            }

            let paragraphStyle: NSParagraphStyle? = {
                if let p = attrs[.paragraphStyle] as? NSParagraphStyle { return p }
                guard attrStr.length > 0 else { return nil }
                let rawIdx = (range.length == 0 && range.location > 0) ? range.location - 1 : range.location
                let idx = max(0, min(rawIdx, attrStr.length - 1))
                return attrStr.attribute(.paragraphStyle, at: idx, effectiveRange: nil) as? NSParagraphStyle
            }()

            switch paragraphStyle?.alignment {
            case .center:
                styles.insert(.alignCenter)
                styles.remove(.alignLeft)
                styles.remove(.alignRight)
            case .right:
                styles.insert(.alignRight)
                styles.remove(.alignLeft)
                styles.remove(.alignCenter)
            default:
                styles.insert(.alignLeft)
                styles.remove(.alignCenter)
                styles.remove(.alignRight)
            }

            let ns = attrStr.string as NSString
            let clampedLoc = min(max(0, range.location), ns.length)
            let lineR = ns.length > 0 ? ns.lineRange(for: NSRange(location: clampedLoc, length: 0)) : NSRange(location: 0, length: 0)
            let currentLine = lineR.length > 0 ? ns.substring(with: lineR) : ""
            let lineNSRange = NSRange(currentLine.startIndex..., in: currentLine)
            if WordListLineKind.detectBullet(in: currentLine, lineNSRange) != nil {
                styles.insert(.bulletList)
            } else {
                styles.remove(.bulletList)
            }
            if WordListLineKind.detectNumbered(in: currentLine, lineNSRange) != nil {
                styles.insert(.numberedList)
            } else {
                styles.remove(.numberedList)
            }

            return styles
        }

        func toggleTypingMode(_ action: MarkdownAction) {
            typingModes.formSymmetricDifference([action])
            hasExplicitTypingModeOverride = true
            lastSelectionForModeSync = textView?.selectedRange()
            if let tv = textView { applyTypingAttributes(in: tv) }
        }

        func clearTypingModes() {
            typingModes.removeAll()
            hasExplicitTypingModeOverride = true
            lastSelectionForModeSync = textView?.selectedRange()
            if let tv = textView { applyTypingAttributes(in: tv) }
        }

        func applyTypingAttributes(in tv: NSTextView) {
            let currentFont = (tv.typingAttributes[.font] as? NSFont) ?? EditorTheme.baseFont
            let caretSize = currentFont.pointSize
            let traitsDict = currentFont.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
            let rawWeight = (traitsDict?[.weight] as? CGFloat) ?? NSFont.Weight.regular.rawValue
            let wantBold = typingModes.contains(.bold)
            let wantItalic = typingModes.contains(.italic)

            let effectiveWeight: NSFont.Weight
            if wantBold {
                effectiveWeight = .bold
            } else if currentFont.fontDescriptor.symbolicTraits.contains(.bold) || rawWeight >= NSFont.Weight.bold.rawValue {
                effectiveWeight = .regular
            } else {
                effectiveWeight = NSFont.Weight(rawValue: rawWeight)
            }

            var attrs: [NSAttributedString.Key: Any] = [
                .font: EditorTheme.font(size: caretSize, weight: effectiveWeight, italic: wantItalic),
                .foregroundColor: EditorTheme.textColor
            ]
            if let style = tv.typingAttributes[.paragraphStyle] {
                attrs[.paragraphStyle] = style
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
            let styles = currentActiveStyles(in: tv)
            if styles.contains(.alignCenter) { return "text.aligncenter" }
            if styles.contains(.alignRight) { return "text.alignright" }
            return "text.alignleft"
        }

        func toolbarHeadingLevel() -> Int? {
            guard let tv = textView else { return nil }
            let attrStr = tv.attributedString()
            let len = attrStr.length
            let sel = tv.selectedRange()
            let font: NSFont?
            if len == 0 {
                font = tv.typingAttributes[.font] as? NSFont
            } else if sel.length > 0 {
                let idx = max(0, min(sel.location, len - 1))
                font = attrStr.attribute(.font, at: idx, effectiveRange: nil) as? NSFont
            } else {
                let ns = attrStr.string as NSString
                let clampedLoc = min(max(0, sel.location), ns.length)
                let lineR = ns.lineRange(for: NSRange(location: clampedLoc, length: 0))
                let lineContent = ns.substring(with: lineR).trimmingCharacters(in: .newlines)
                if lineContent.isEmpty || sel.location >= len {
                    font = tv.typingAttributes[.font] as? NSFont
                } else if let taFont = tv.typingAttributes[.font] as? NSFont {
                    font = taFont
                } else {
                    font = inspectionAttributes(in: tv)[.font] as? NSFont
                }
            }
            guard let font else { return nil }
            let base = EditorTheme.baseFont.pointSize
            let size = font.pointSize
            if size >= base * 1.42 { return 1 }
            if size >= base * 1.22 { return 2 }
            if size >= base * 1.07 { return 3 }
            return nil
        }

        func resizeNotePhoto(at range: NSRange, width: CGFloat) {
            guard let tv = textView, let storage = tv.textStorage, !parent.notePhotosDisabled else { return }
            isProgrammaticChange = true
            editorUndo.beginUndoGrouping()
            NotePhotoAttachment.updateWidth(
                in: storage,
                range: range,
                width: width,
                textView: tv,
                undoManager: editorUndo,
                onUndoApplied: { [weak self, weak tv] in
                    guard let self, let tv else { return }
                    self.syncFromTextView(tv)
                }
            )
            editorUndo.endUndoGrouping()
            isProgrammaticChange = false
            syncFromTextView(tv)
        }

        func handlePastedImage(_ image: NSImage) {
            guard canUseNotePhotos, let tv = textView else { return }
            Task { @MainActor [weak self, weak tv] in
                guard let self, let tv else { return }
                await self.uploadAndInsertPhoto(image, in: tv)
            }
        }

        func presentNotePhotoPicker() {
            guard canUseNotePhotos, let tv = textView else { return }
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            panel.begin { [weak self, weak tv] response in
                guard response == .OK, let url = panel.url,
                      let image = NSImage(contentsOf: url) else { return }
                Task { @MainActor [weak self, weak tv] in
                    guard let self, let tv else { return }
                    await self.uploadAndInsertPhoto(image, in: tv)
                }
            }
        }

        @MainActor
        private func uploadAndInsertPhoto(_ image: NSImage, in tv: NSTextView) async {
            guard let noteID = parent.noteCloudKitID, !parent.notePhotosDisabled else { return }
            weak var weakTV = tv

            let attachmentID = UUID()
            let recordName = "NotePhoto-\(attachmentID.uuidString)"
            guard let prepared = await NotePhotoAttachment.prepareAndSave(image, recordName: recordName) else {
                ErrorHandlingService.shared.reportOperationFailure(
                    module: "Notes",
                    detail: "That photo couldn't be prepared. Try a smaller image."
                )
                return
            }

            // If the note/editor was dismissed while preparing, discard the local copy and avoid uploading an orphan.
            guard let liveTV = weakTV, liveTV.window != nil, self.textView === liveTV else {
                NotePhotoDiskCache.remove(recordName: recordName)
                return
            }

            NotePhotoCloudHydrator.storeInMemoryCache(prepared.displayImage, recordName: recordName)

            let column = NotePhotoAttachment.textColumnWidth(for: liveTV)
            let width = NotePhotoAttachment.preferredLayoutWidth(storedPoints: nil, columnWidth: column)
            let sz = NotePhotoAttachment.displaySize(for: prepared.displayImage, width: width)
            let att = NSTextAttachment()
            att.image = prepared.displayImage
            att.bounds = CGRect(origin: .zero, size: sz)
            let meta: [AnyHashable: Any] = [
                NotePhotoAttachment.dictRecordKey: recordName,
                NotePhotoAttachment.dictWidthKey: NSNumber(value: Double(width))
            ]
            let mutable = NSMutableAttributedString(attachment: att)
            mutable.addAttribute(.inkSlateNotePhoto, value: meta, range: NSRange(location: 0, length: mutable.length))
            let ps = NSMutableParagraphStyle()
            ps.paragraphSpacing = 10
            mutable.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: mutable.length))
            mutable.append(NSAttributedString(string: "\n", attributes: [
                .font: EditorTheme.baseFont,
                .foregroundColor: EditorTheme.textColor
            ]))

            let storageLen = liveTV.textStorage?.length ?? 0
            let rawRange = liveTV.selectedRange()
            let insertLoc = min(max(0, rawRange.location), storageLen)
            let insertLen = min(max(0, rawRange.length), storageLen - insertLoc)
            let insertRange = NSRange(location: insertLoc, length: insertLen)

            isProgrammaticChange = true
            withPerformingEdit {
                if liveTV.shouldChangeText(in: insertRange, replacementString: mutable.string) {
                    liveTV.textStorage?.beginEditing()
                    liveTV.textStorage?.replaceCharacters(in: insertRange, with: mutable)
                    liveTV.textStorage?.endEditing()
                    let newLoc = min(insertLoc + mutable.length, liveTV.textStorage?.length ?? 0)
                    let newSel = NSRange(location: newLoc, length: 0)
                    liveTV.setSelectedRange(newSel)
                    liveTV.scrollRangeToVisible(newSel)
                    liveTV.didChangeText()
                }
            }
            isProgrammaticChange = false
            refreshKnownPhotoRecordNames(from: liveTV.attributedString())
            syncFromTextView(liveTV)
            parent.onPhotoIndexChanged?(NotePhotoRefCollector.jsonIndex(for: liveTV.attributedString()))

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
                isProgrammaticChange = true
                withPerformingEdit {
                    if range.length > 0, NSMaxRange(range) <= storageLen {
                        if tv.shouldChangeText(in: range, replacementString: nil) {
                            tv.textStorage?.beginEditing()
                            tv.textStorage?.addAttributes(baseLinkAttributes, range: range)
                            tv.textStorage?.endEditing()
                            tv.didChangeText()
                        }
                    } else {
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
                            let newSel = NSRange(location: newLoc, length: 0)
                            tv.setSelectedRange(newSel)
                            tv.scrollRangeToVisible(newSel)
                            tv.didChangeText()
                        }
                    }
                }
                isProgrammaticChange = false
                // Clear .link from typingAttributes so subsequent typing doesn't extend the link.
                var ta = tv.typingAttributes
                ta.removeValue(forKey: .link)
                ta.removeValue(forKey: .underlineStyle)
                ta[.foregroundColor] = EditorTheme.textColor
                tv.typingAttributes = ta
                typingModes.remove(.underline)
                syncFromTextView(tv)
            }
        }
    }
}

final class MacEditorTextView: NSTextView {
    weak var owningCoordinator: MarkdownEditorMac.Coordinator?

    private struct PhotoResizeTarget {
        let range: NSRange
        let width: CGFloat
    }

    private var pendingResizeTargets: [PhotoResizeTarget] = []

    // MARK: - Paste sanitization (strip RTF colors/fonts/raw images)

    override func paste(_ sender: Any?) {
        let pboard = NSPasteboard.general
        if let raw = pboard.string(forType: .string) {
            let normalized = raw
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let sel = selectedRange()
            var attrs = typingAttributes
            if attrs[.font] == nil { attrs[.font] = EditorTheme.baseFont }
            if attrs[.foregroundColor] == nil { attrs[.foregroundColor] = EditorTheme.textColor }
            attrs.removeValue(forKey: .attachment)
            attrs.removeValue(forKey: .inkSlateNotePhoto)
            attrs.removeValue(forKey: .link)
            attrs.removeValue(forKey: .backgroundColor)
            let styled = NSAttributedString(string: normalized, attributes: attrs)
            if shouldChangeText(in: sel, replacementString: normalized) {
                textStorage?.beginEditing()
                textStorage?.replaceCharacters(in: sel, with: styled)
                textStorage?.endEditing()
                let newLoc = min(sel.location + styled.length, textStorage?.length ?? 0)
                setSelectedRange(NSRange(location: newLoc, length: 0))
                didChangeText()
            }
            return
        }
        if let image = NSImage(pasteboard: pboard), owningCoordinator?.canUseNotePhotos == true {
            owningCoordinator?.handlePastedImage(image)
            return
        }
        // Ignore raw binary / unsupported pasteboard formats so un-uploaded attachments never enter storage.
    }

    override func pasteAsRichText(_ sender: Any?) {
        paste(sender)
    }

    // MARK: - Keyboard shortcuts (Cmd+B/I/U/K, Cmd+Shift+8/7)

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isEditable, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if flags == [.command] {
            switch key {
            case "b":
                owningCoordinator?.handleMarkdownAction(.bold)
                return true
            case "i":
                owningCoordinator?.handleMarkdownAction(.italic)
                return true
            case "u":
                owningCoordinator?.handleMarkdownAction(.underline)
                return true
            case "k":
                owningCoordinator?.handleMarkdownAction(.link)
                return true
            default:
                break
            }
        } else if flags == [.command, .shift] {
            switch key {
            case "8", "*":
                owningCoordinator?.handleMarkdownAction(.bulletList)
                return true
            case "7", "&":
                owningCoordinator?.handleMarkdownAction(.numberedList)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - Photo resize context menu

    private func photoAttachmentRange(at viewPoint: NSPoint) -> NSRange? {
        guard let storage = textStorage, storage.length > 0 else { return nil }
        let containerPoint = NSPoint(
            x: viewPoint.x - textContainerOrigin.x,
            y: viewPoint.y - textContainerOrigin.y
        )

        var candidateCharIndex: Int?
        if let tlm = textLayoutManager, let contentManager = tlm.textContentManager {
            if let fragment = tlm.textLayoutFragment(for: containerPoint),
               fragment.layoutFragmentFrame.insetBy(dx: -4, dy: -4).contains(containerPoint) {
                let targetRange = fragment.textElement?.elementRange ?? fragment.rangeInElement
                let fragOffset = contentManager.offset(from: contentManager.documentRange.location, to: targetRange.location)
                let fragLen = contentManager.offset(from: targetRange.location, to: targetRange.endLocation)
                let safeLoc = max(0, min(fragOffset, storage.length))
                let safeLen = max(0, min(fragLen, storage.length - safeLoc))
                if safeLen > 0 {
                    storage.enumerateAttribute(.inkSlateNotePhoto, in: NSRange(location: safeLoc, length: safeLen), options: []) { value, range, stop in
                        guard value != nil, range.length > 0 else { return }
                        candidateCharIndex = range.location
                        stop.pointee = true
                    }
                }
            }
        } else if let lm = layoutManager, let tc = textContainer, lm.numberOfGlyphs > 0 {
            let glyphIndex = lm.glyphIndex(for: containerPoint, in: tc, fractionOfDistanceThroughGlyph: nil)
            if glyphIndex < lm.numberOfGlyphs {
                let rect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: tc)
                if rect.insetBy(dx: -4, dy: -4).contains(containerPoint) {
                    candidateCharIndex = lm.characterIndexForGlyph(at: glyphIndex)
                }
            }
        }

        guard let charIndex = candidateCharIndex, charIndex < storage.length else { return nil }
        var eff = NSRange()
        guard storage.attribute(.inkSlateNotePhoto, at: charIndex, effectiveRange: &eff) != nil, eff.length > 0 else {
            return nil
        }
        return eff
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let baseMenu = super.menu(for: event) ?? NSMenu()
        guard isEditable,
              let coord = owningCoordinator,
              !coord.parent.notePhotosDisabled else {
            return baseMenu
        }
        let localPt = convert(event.locationInWindow, from: nil)
        guard let photoRange = photoAttachmentRange(at: localPt),
              let storage = textStorage,
              photoRange.location < storage.length else {
            return baseMenu
        }

        let maxW = max(80, min(900, NotePhotoAttachment.textColumnWidth(for: self)))
        let meta = storage.attribute(.inkSlateNotePhoto, at: photoRange.location, effectiveRange: nil) as? [AnyHashable: Any]
        let currentW = max(80, min(900, CGFloat((meta?[NotePhotoAttachment.dictWidthKey] as? NSNumber)?.doubleValue ?? 280)))

        let presets: [(title: String, width: CGFloat)] = [
            ("Extra Small", min(maxW, max(80, min(100, (maxW * 0.30).rounded())))),
            ("Small", min(maxW, max(80, min(160, (maxW * 0.46).rounded())))),
            ("Medium", min(maxW, max(80, min(240, (maxW * 0.66).rounded())))),
            ("Large", maxW.rounded())
        ]
        let nearestIdx = presets.enumerated().min(by: {
            abs($0.element.width - currentW) < abs($1.element.width - currentW)
        })?.offset

        pendingResizeTargets = presets.map { PhotoResizeTarget(range: photoRange, width: $0.width) }
        let submenu = NSMenu(title: "Image Size")
        for (idx, preset) in presets.enumerated() {
            let item = NSMenuItem(title: preset.title, action: #selector(handlePhotoResizeMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = idx
            item.state = (idx == nearestIdx) ? .on : .off
            submenu.addItem(item)
        }

        let parentItem = NSMenuItem(title: "Image Size", action: nil, keyEquivalent: "")
        parentItem.submenu = submenu
        baseMenu.insertItem(NSMenuItem.separator(), at: 0)
        baseMenu.insertItem(parentItem, at: 0)
        return baseMenu
    }

    @objc private func handlePhotoResizeMenuItem(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx >= 0, idx < pendingResizeTargets.count else { return }
        let target = pendingResizeTargets[idx]
        owningCoordinator?.resizeNotePhoto(at: target.range, width: target.width)
    }
}

enum MacWysiwygActionHandler {
    private static let headerLineSpacing: CGFloat = 6
    private static let headerParagraphBefore: CGFloat = 8
    private static let headerParagraphAfter: CGFloat = 8

    static func bodyParagraphStyle(preservingAlignment align: NSTextAlignment = .natural) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 0
        style.paragraphSpacingBefore = 0
        style.paragraphSpacing = 0
        style.alignment = align
        return style
    }

    private static func headerSpec(_ action: MarkdownAction) -> (size: CGFloat, weight: NSFont.Weight) {
        let base = EditorTheme.baseFont.pointSize
        switch action {
        case .header1: return (round(base * 1.55), .bold)
        case .header2: return (round(base * 1.30), .semibold)
        case .header3: return (round(base * 1.12), .semibold)
        default: return (base, .regular)
        }
    }

    private static func isSameHeadingLine(storage: NSTextStorage, lineR: NSRange, as action: MarkdownAction) -> Bool {
        guard lineR.length > 0, NSMaxRange(lineR) <= storage.length else { return false }
        let s = headerSpec(action)
        guard let font = storage.attribute(.font, at: lineR.location, effectiveRange: nil) as? NSFont,
              abs(font.pointSize - s.size) < 0.85 else { return false }
        guard let p = storage.attribute(.paragraphStyle, at: lineR.location, effectiveRange: nil) as? NSParagraphStyle,
              p.paragraphSpacingBefore >= 2, p.lineSpacing > 0 else { return false }
        return true
    }

    private static func allRunsHaveFontTrait(_ storage: NSTextStorage, range: NSRange, trait: NSFontDescriptor.SymbolicTraits) -> Bool {
        var all = true
        var saw = false
        storage.enumerateAttribute(.font, in: range, options: []) { value, r, _ in
            guard r.length > 0 else { return }
            saw = true
            let font = (value as? NSFont) ?? EditorTheme.baseFont
            if !font.fontDescriptor.symbolicTraits.contains(trait) { all = false }
        }
        return saw && all
    }

    private static func allRunsHaveStyleKey(_ storage: NSTextStorage, range: NSRange, key: NSAttributedString.Key) -> Bool {
        var all = true
        var saw = false
        storage.enumerateAttribute(key, in: range, options: []) { value, r, _ in
            guard r.length > 0 else { return }
            saw = true
            if (value as? Int) != NSUnderlineStyle.single.rawValue { all = false }
        }
        return saw && all
    }

    static func apply(_ action: MarkdownAction, to textView: NSTextView, coordinator: MarkdownEditorMac.Coordinator) {
        let range = textView.selectedRange()
        guard let storage = textView.textStorage else { return }

        switch action {
        case .bold, .italic, .underline, .strikethrough:
            guard range.length > 0, NSMaxRange(range) <= storage.length else {
                coordinator.toggleTypingMode(action)
                return
            }
            coordinator.withPerformingEdit {
                guard textView.shouldChangeText(in: range, replacementString: nil) else { return }
                storage.beginEditing()
                switch action {
                case .bold:
                    let enable = !allRunsHaveFontTrait(storage, range: range, trait: .bold)
                    storage.enumerateAttribute(.font, in: range, options: []) { value, r, _ in
                        guard r.length > 0 else { return }
                        let base = (value as? NSFont) ?? EditorTheme.baseFont
                        let isItalic = base.fontDescriptor.symbolicTraits.contains(.italic)
                        let newFont = EditorTheme.font(size: base.pointSize, weight: enable ? .bold : .regular, italic: isItalic)
                        storage.addAttribute(.font, value: newFont, range: r)
                    }
                case .italic:
                    let enable = !allRunsHaveFontTrait(storage, range: range, trait: .italic)
                    storage.enumerateAttribute(.font, in: range, options: []) { value, r, _ in
                        guard r.length > 0 else { return }
                        let base = (value as? NSFont) ?? EditorTheme.baseFont
                        let traitsDict = base.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
                        let rawWeight = (traitsDict?[.weight] as? CGFloat) ?? NSFont.Weight.regular.rawValue
                        let weight: NSFont.Weight = base.fontDescriptor.symbolicTraits.contains(.bold)
                            ? .bold
                            : (rawWeight >= 0.23 ? .semibold : NSFont.Weight(rawValue: rawWeight))
                        let newFont = EditorTheme.font(size: base.pointSize, weight: weight, italic: enable)
                        storage.addAttribute(.font, value: newFont, range: r)
                    }
                case .underline:
                    if allRunsHaveStyleKey(storage, range: range, key: .underlineStyle) {
                        storage.removeAttribute(.underlineStyle, range: range)
                    } else {
                        storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
                    }
                case .strikethrough:
                    if allRunsHaveStyleKey(storage, range: range, key: .strikethroughStyle) {
                        storage.removeAttribute(.strikethroughStyle, range: range)
                    } else {
                        storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
                    }
                default:
                    break
                }
                storage.endEditing()
                textView.didChangeText()
            }
            let len = storage.length
            if len > 0 {
                let idx = max(0, min(NSMaxRange(range) - 1, len - 1))
                coordinator.setTypingModesFromAttributes(storage.attributes(at: idx, effectiveRange: nil), in: textView)
            }

        case .removeFormat:
            // With no selection, only reset typing attributes (matches iOS; never wipe the whole note).
            if range.length > 0, NSMaxRange(range) <= storage.length {
                let ns = storage.string as NSString
                let paraRange = ns.paragraphRange(for: range)
                coordinator.withPerformingEdit {
                    guard textView.shouldChangeText(in: paraRange, replacementString: nil) else { return }
                    var preserved: [(range: NSRange, attrs: [NSAttributedString.Key: Any])] = []
                    let keepKeys: [NSAttributedString.Key] = [.attachment, .inkSlateNotePhoto, .link]
                    storage.enumerateAttributes(in: paraRange, options: []) { attrs, r, _ in
                        var kept: [NSAttributedString.Key: Any] = [:]
                        for k in keepKeys { if let v = attrs[k] { kept[k] = v } }
                        if !kept.isEmpty { preserved.append((r, kept)) }
                    }
                    storage.beginEditing()
                    storage.setAttributes([
                        .font: EditorTheme.baseFont,
                        .foregroundColor: EditorTheme.textColor,
                        .paragraphStyle: bodyParagraphStyle()
                    ], range: paraRange)
                    for run in preserved { storage.addAttributes(run.attrs, range: run.range) }
                    storage.endEditing()
                    textView.didChangeText()
                }
            }
            var ta = textView.typingAttributes
            ta[.font] = EditorTheme.baseFont
            ta[.foregroundColor] = EditorTheme.textColor
            ta[.paragraphStyle] = bodyParagraphStyle()
            ta.removeValue(forKey: .underlineStyle)
            ta.removeValue(forKey: .strikethroughStyle)
            ta.removeValue(forKey: .link)
            textView.typingAttributes = ta
            coordinator.clearTypingModes()

        case .header1, .header2, .header3:
            let spec = headerSpec(action)
            let headingFont = EditorTheme.font(size: spec.size, weight: spec.weight)
            let full = storage.string as NSString
            let lrs = WysiwygActionHandler.lineRangesCoveredBySelection(full, range)
            let nonEmptyLines = lrs.filter { $0.length > 0 && $0.location < storage.length }

            guard storage.length > 0, !nonEmptyLines.isEmpty else {
                var ta = textView.typingAttributes
                let existingFont = ta[.font] as? NSFont
                let existingStyle = ta[.paragraphStyle] as? NSParagraphStyle
                let alreadySame = existingFont.map { abs($0.pointSize - spec.size) < 0.85 } == true
                    && (existingStyle?.paragraphSpacingBefore ?? 0) >= 2
                if alreadySame {
                    let align = existingStyle?.alignment ?? .natural
                    ta[.font] = EditorTheme.baseFont
                    ta[.paragraphStyle] = bodyParagraphStyle(preservingAlignment: align)
                } else {
                    ta[.font] = headingFont
                    let style = (existingStyle?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                    style.lineSpacing = headerLineSpacing
                    style.paragraphSpacingBefore = headerParagraphBefore
                    style.paragraphSpacing = headerParagraphAfter
                    ta[.paragraphStyle] = style
                }
                textView.typingAttributes = ta
                return
            }

            let turnToBody = nonEmptyLines.allSatisfy { isSameHeadingLine(storage: storage, lineR: $0, as: action) }
            if let br = WysiwygActionHandler.blockRangeForLineRanges(nonEmptyLines), NSMaxRange(br) <= storage.length {
                coordinator.withPerformingEdit {
                    guard textView.shouldChangeText(in: br, replacementString: nil) else { return }
                    storage.beginEditing()
                    for lr in nonEmptyLines {
                        let safeRange = NSRange(location: lr.location, length: min(lr.length, storage.length - lr.location))
                        guard safeRange.length > 0 else { continue }
                        let existingStyle = storage.attribute(.paragraphStyle, at: safeRange.location, effectiveRange: nil) as? NSParagraphStyle
                        if turnToBody {
                            let align = existingStyle?.alignment ?? .natural
                            storage.addAttributes([
                                .font: EditorTheme.baseFont,
                                .paragraphStyle: bodyParagraphStyle(preservingAlignment: align)
                            ], range: safeRange)
                        } else {
                            let style = (existingStyle?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                            style.lineSpacing = headerLineSpacing
                            style.paragraphSpacingBefore = headerParagraphBefore
                            style.paragraphSpacing = headerParagraphAfter
                            storage.addAttributes([
                                .font: headingFont,
                                .paragraphStyle: style
                            ], range: safeRange)
                        }
                    }
                    storage.endEditing()
                    textView.didChangeText()
                }
            }

            var ta = textView.typingAttributes
            let existingAlign = (ta[.paragraphStyle] as? NSParagraphStyle)?.alignment ?? .natural
            if turnToBody {
                ta[.font] = EditorTheme.baseFont
                ta[.paragraphStyle] = bodyParagraphStyle(preservingAlignment: existingAlign)
            } else {
                ta[.font] = headingFont
                let style = (ta[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                style.lineSpacing = headerLineSpacing
                style.paragraphSpacingBefore = headerParagraphBefore
                style.paragraphSpacing = headerParagraphAfter
                ta[.paragraphStyle] = style
            }
            textView.typingAttributes = ta

        case .alignLeft, .alignCenter, .alignRight:
            let alignment: NSTextAlignment = action == .alignLeft ? .left : (action == .alignCenter ? .center : .right)
            if storage.length > 0 {
                let ns = storage.string as NSString
                let lrs = WysiwygActionHandler.lineRangesCoveredBySelection(ns, range)
                var uniqueParas: [NSRange] = []
                var seen = Set<String>()
                for lr in lrs {
                    let loc = min(lr.location, max(0, storage.length - 1))
                    let pr = ns.paragraphRange(for: NSRange(location: loc, length: 0))
                    if pr.length > 0, NSMaxRange(pr) <= storage.length {
                        let key = "\(pr.location)|\(pr.length)"
                        if seen.insert(key).inserted {
                            uniqueParas.append(pr)
                        }
                    }
                }
                if let first = uniqueParas.first, let last = uniqueParas.last {
                    let unionRange = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
                    coordinator.withPerformingEdit {
                        guard textView.shouldChangeText(in: unionRange, replacementString: nil) else { return }
                        storage.beginEditing()
                        for pr in uniqueParas {
                            let existing = storage.attribute(.paragraphStyle, at: pr.location, effectiveRange: nil) as? NSParagraphStyle
                            let style = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                            style.alignment = alignment
                            storage.addAttribute(.paragraphStyle, value: style, range: pr)
                        }
                        storage.endEditing()
                        textView.didChangeText()
                    }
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

            // Replace only the changed prefix of each line (in reverse order) in a single editing transaction
            // so trailing newlines, inline formatting, and inline photos are preserved.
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
            var didModify = false
            coordinator.withPerformingEdit {
                storage.beginEditing()
                for edit in edits.reversed() where NSMaxRange(edit.range) <= storage.length {
                    if textView.shouldChangeText(in: edit.range, replacementString: edit.text) {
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
                        didModify = true
                    }
                }
                storage.endEditing()
                if didModify {
                    textView.didChangeText()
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
        let column = max(60, preferredColumnWidth)
        textView.textContainer?.containerSize = NSSize(width: column, height: .greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        context.coordinator.textView = textView
        context.coordinator.lastContent = content
        context.coordinator.lastWidth = column
        applyContent(content, column: column, to: textView)
        scrollView.documentView = textView
        return scrollView
    }

    private func applyContent(_ content: String, column: CGFloat, to textView: NSTextView) {
        textView.textContainer?.containerSize = NSSize(width: column, height: .greatestFiniteMagnitude)
        if let (attr, _) = MarkdownSerialization.deserialize(content, maxWidth: column) {
            let mutable = NSMutableAttributedString(attributedString: attr)
            NotePhotoAttachment.repairAttachmentBounds(in: mutable, columnWidth: column)
            textView.textStorage?.setAttributedString(mutable)
            if let storage = textView.textStorage, storage.length > 0 {
                NotePhotoAttachment.invalidateLayout(
                    for: NSRange(location: 0, length: storage.length),
                    in: storage,
                    textLayoutManager: textView.textLayoutManager
                )
            }
            NotePhotoCloudHydrator.hydrate(textView: textView, overrideColumnWidth: column)
            DispatchQueue.main.async { [weak textView] in
                guard let textView else { return }
                NotePhotoCloudHydrator.hydrate(textView: textView, overrideColumnWidth: column)
            }
        } else {
            textView.string = content
        }
    }

    /// Remembers what is currently shown so unrelated SwiftUI updates don't rebuild the whole note,
    /// and re-hydrates automatically when photo caches finish warming.
    final class Coordinator {
        weak var textView: NSTextView?
        var lastContent: String?
        var lastWidth: CGFloat = 0
        private var cacheWarmedObserver: NSObjectProtocol?

        init() {
            cacheWarmedObserver = NotificationCenter.default.addObserver(
                forName: .inkSlateNotePhotoCachesWarmed,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, let tv = self.textView else { return }
                let col = self.lastWidth > 0 ? self.lastWidth : NotePhotoAttachment.textColumnWidth(for: tv)
                NotePhotoCloudHydrator.hydrate(textView: tv, overrideColumnWidth: col)
            }
        }

        deinit {
            if let cacheWarmedObserver {
                NotificationCenter.default.removeObserver(cacheWarmedObserver)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? NSTextView else { return }
        context.coordinator.textView = textView
        let column = max(60, preferredColumnWidth)
        if context.coordinator.lastContent == content, context.coordinator.lastWidth == column {
            NotePhotoCloudHydrator.hydrate(textView: textView, overrideColumnWidth: column)
            return
        }
        context.coordinator.lastContent = content
        context.coordinator.lastWidth = column
        applyContent(content, column: column, to: textView)
    }
}

enum WysiwygActionHandler {
    static func nextTopLevelDecimal(before lineIndex: Int, lines: [String]) -> Int {
        WordListLineKind.nextTopLevelDecimal(before: lineIndex, lines: lines)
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
        let sp = leadingSpacePrefix(line)
        let level = WordListLineKind.listLevel(leading: sp)
        let after = String(line.dropFirst(sp.count))
        let a = after as NSString
        for p in ["^\\d+\\. ", "^\\d+\\) ", "^[a-z]\\) "] {
            let r = a.range(of: p, options: .regularExpression)
            if r.location != NSNotFound {
                return sp + WordListLineKind.bulletMark(forLevel: level) + a.substring(from: r.location + r.length)
            }
        }
        return line
    }

    static func convertBulletLineToNumberedLine(_ line: String) -> String {
        let sp = leadingSpacePrefix(line)
        let level = WordListLineKind.listLevel(leading: sp)
        let rest = String(line.dropFirst(sp.count))
        if let b = rest.range(of: "^[•◦▪] ", options: .regularExpression) {
            let marker = level == 0 ? "1. " : (level == 1 ? "a) " : "1) ")
            return sp + marker + String(rest[b.upperBound...])
        }
        return line
    }

    static func addListMarkerToPlainLine(_ line: String, numbered: Bool) -> String {
        let sp = leadingSpacePrefix(line)
        let level = WordListLineKind.listLevel(leading: sp)
        let core = String(line.dropFirst(sp.count))
        if numbered {
            let marker = level == 0 ? "1. " : (level == 1 ? "a) " : "1) ")
            return sp + marker + core
        }
        return sp + WordListLineKind.bulletMark(forLevel: level) + core
    }

    static func transformListLine(_ line: String, action: MarkdownAction) -> String {
        let rNS = NSRange(line.startIndex..<line.endIndex, in: line)
        let hasNumber = WordListLineKind.detectNumbered(in: line, rNS) != nil
        let hasBullet = WordListLineKind.detectBullet(in: line, rNS) != nil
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
        ListEditingLogic.listMarkerPrefixUTF16Length(line)
    }

    static func leadingSpacePrefix(_ line: String) -> String {
        WordListLineKind.leadingPrefix(line)
    }

    static func removeListMarkerForToggle(_ line: String, bullet: Bool) -> String {
        ListEditingLogic.removingListMarker(from: line, bullet: bullet)
    }

    static func newCursorInLineAfterListEdit(oldLine: String, newLine: String, cursorInLine: Int, pOld: Int, pNew: Int) -> Int {
        ListEditingLogic.newCursorInLineAfterListEdit(
            oldLine: oldLine,
            newLine: newLine,
            cursorInLine: cursorInLine,
            pOld: pOld,
            pNew: pNew
        )
    }
}
#endif
