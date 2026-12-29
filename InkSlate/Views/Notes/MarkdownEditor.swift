import SwiftUI
import Foundation
import UniformTypeIdentifiers
import os.log

#if canImport(UIKit)
import UIKit
@preconcurrency import PhotosUI

// MARK: - Helpers

private extension UITextView {
    func tsBegin() { textStorage.beginEditing() }
    func tsEnd() { textStorage.endEditing() }

    func replace(range: NSRange, with attributed: NSAttributedString) {
        textStorage.beginEditing()
        textStorage.replaceCharacters(in: range, with: attributed)
        textStorage.endEditing()
    }

    func setAttributes(_ attrs: [NSAttributedString.Key: Any], range: NSRange) {
        textStorage.beginEditing()
        textStorage.setAttributes(attrs, range: range)
        textStorage.endEditing()
    }

    func setAttributedString(_ m: NSAttributedString, recordUndo: Bool) {
        if !recordUndo {
            textStorage.beginEditing()
            let fullRange = NSRange(location: 0, length: textStorage.length)
            textStorage.replaceCharacters(in: fullRange, with: m)
            textStorage.endEditing()
            undoManager?.removeAllActions()
            return
        }
        
        textStorage.beginEditing()
        let fullRange = NSRange(location: 0, length: textStorage.length)
        textStorage.replaceCharacters(in: fullRange, with: m)
        textStorage.endEditing()
    }
    func setAttributedStringForBindingSync(_ m: NSAttributedString) { setAttributedString(m, recordUndo: false) }
    func setAttributedStringUndoSafe(_ m: NSAttributedString) { setAttributedString(m, recordUndo: true) }
}

private extension UIViewController {
    func topMostViewController() -> UIViewController {
        if let presented = presentedViewController { return presented.topMostViewController() }
        if let nav = self as? UINavigationController { return nav.visibleViewController?.topMostViewController() ?? self }
        if let tab = self as? UITabBarController { return tab.selectedViewController?.topMostViewController() ?? self }
        return self
    }
}

private func currentTopVC(from view: UIView? = nil) -> UIViewController? {
    if let root = view?.window?.rootViewController {
        return root.topMostViewController()
    }
    if let scene = view?.window?.windowScene,
       let win = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first,
       let root = win.rootViewController {
        return root.topMostViewController()
    }
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    let win = activeScene?.windows.first(where: { $0.isKeyWindow }) ?? activeScene?.windows.first
    return win?.rootViewController?.topMostViewController()
}

// MARK: - UIViewRepresentable

struct MarkdownEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var selectedRange: NSRange
    @Binding var coordinatorRef: Coordinator?
    var autoFocusOnAppear: Bool = false
    /// Stable Core Data `Notes.id` used as CloudKit `noteID` on `NotePhoto` records (draft notes should pass a fixed UUID before insert)
    var noteCloudKitID: UUID? = nil
    /// When true, inline photos are disabled (e.g
    var notePhotosDisabled: Bool = false
    var onPhotoIndexChanged: ((String?) -> Void)? = nil
    
    func makeUIView(context: Context) -> EditorTextView {
        let textView = EditorTextView()

        textView.backgroundColor = .systemBackground
        textView.textContainerInset = UIEdgeInsets(top: 13, left: 10, bottom: 13, right: 10)
        textView.alwaysBounceVertical = true
        textView.keyboardDismissMode = .interactive
        textView.adjustsFontForContentSizeCategory = true
        textView.layoutManager.allowsNonContiguousLayout = true
        textView.allowsEditingTextAttributes = true
        textView.dataDetectorTypes = []
        textView.isScrollEnabled = true
        textView.isUserInteractionEnabled = true
        textView.textContainer.widthTracksTextView = true

        textView.linkTextAttributes = [
            .foregroundColor: EditorTheme.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]

        textView.delegate = context.coordinator
        textView.pasteDelegate = context.coordinator
        textView.owningCoordinator = context.coordinator

        let photoTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(MarkdownEditor.Coordinator.handleNotePhotoTap(_:)))
        photoTap.name = MarkdownEditor.Coordinator.notePhotoSizingTapGestureName
        photoTap.delegate = context.coordinator
        photoTap.cancelsTouchesInView = true
        textView.addGestureRecognizer(photoTap)

        context.coordinator.textView = textView

        let attributed = context.coordinator.deserializeContent(text)
        textView.setAttributedStringForBindingSync(attributed)
        context.coordinator.refreshKnownPhotoRecordNames(from: textView.attributedText)
        // Keep lastPublished tied to the Core Data archive — hydrate is display-only and must
        // not rewrite `note.content` (that falsely triggers "changed on another device").
        context.coordinator.lastPublishedSerialized = text
        NotePhotoCloudHydrator.hydrate(textView: textView)
        context.coordinator.scheduleHydrateNotePhotos()

        context.coordinator.applyTypingAttributes(in: textView)
        NotificationCenter.default.post(name: .editorActiveStylesDidChange, object: context.coordinator,
                                        userInfo: ["styles": context.coordinator.currentActiveStyles(in: textView)])

        if autoFocusOnAppear {
            DispatchQueue.main.async { textView.becomeFirstResponder() }
        }
        
        return textView
    }
    
    func updateUIView(_ uiView: EditorTextView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.textView = uiView
        guard !uiView.isFirstResponder, !context.coordinator.hasUnpublishedTyping else { return }

        // Already applied this exact archive — don't re-deserialize (wipes hydrated photos).
        if context.coordinator.lastPublishedSerialized == text {
            return
        }

        let latest = context.coordinator.serializeContent(from: uiView.attributedText)
        if latest == text {
            context.coordinator.lastPublishedSerialized = text
            return
        }

        // Hydrate only swaps placeholder bitmaps for on-disk/CloudKit images. That changes
        // serialize() output, but it is NOT a content edit — never write it back into the
        // SwiftUI/Core Data binding or we get false "changed on another device" alerts.
        // Only skip re-applying when logical content (plain text + photo refs) matches;
        // otherwise fall through so remote edits still render.
        if NotePhotoAttachment.hasHydratedPhotos(in: uiView.attributedText) {
            let incomingPlain = MarkdownSerialization.searchablePlainText(from: text)
            let currentPlain = MarkdownSerialization.searchablePlainText(from: latest)
            let incomingPhotos = Set(NotePhotoRefCollector.recordNames(fromSerialized: text))
            let currentPhotos = NotePhotoRefCollector.recordNames(in: uiView.attributedText)
            if incomingPlain == currentPlain && incomingPhotos == currentPhotos {
                context.coordinator.lastPublishedSerialized = text
                return
            }
        }

        context.coordinator.updateGeneration &+= 1
        let generation = context.coordinator.updateGeneration
        let targetText = text

        DispatchQueue.main.async {
            guard !uiView.isFirstResponder,
                  !context.coordinator.hasUnpublishedTyping,
                  context.coordinator.updateGeneration == generation else { return }
            if context.coordinator.lastPublishedSerialized == targetText { return }
            let range = uiView.selectedRange
            let attributed = context.coordinator.deserializeContent(targetText)
            uiView.setAttributedStringForBindingSync(attributed)
            context.coordinator.refreshKnownPhotoRecordNames(from: uiView.attributedText)
            context.coordinator.lastPublishedSerialized = targetText
            NotePhotoCloudHydrator.hydrate(textView: uiView)
            let len = uiView.attributedText.length
            let maxR = NSMaxRange(range)
            if len == 0 {
                uiView.selectedRange = NSRange(location: 0, length: 0)
            } else if maxR <= len {
                uiView.selectedRange = range
            } else {
                let loc = min(range.location, len)
                let end = min(maxR, len)
                uiView.selectedRange = NSRange(location: loc, length: max(0, end - loc))
            }
        }
    }

    static func dismantleUIView(_ uiView: EditorTextView, coordinator: Coordinator) {
        // The coordinator's debounce is cancelled on deinit; don't lose the last keystrokes if the
        // editor is torn down before they were published.
        if coordinator.hasUnpublishedTyping {
            coordinator.flushPendingEditsToParent()
        }
        uiView.undoManager?.removeAllActions()
    }

    func makeCoordinator() -> Coordinator { 
        let coord = Coordinator(self)
        self.coordinatorRef = coord
        return coord
    }
    
    // MARK: - Coordinator

    class Coordinator: NSObject, UITextViewDelegate, UITextPasteDelegate {
        var parent: MarkdownEditor
        weak var textView: EditorTextView?
        private var isProgrammaticChange = false
        var lastPublishedSerialized: String?

        private var hasPendingUserEdit = false

        func consumePendingUserEdit() -> Bool {
            let pending = hasPendingUserEdit
            hasPendingUserEdit = false
            return pending
        }
        
        private static func withUndoGroup(in tv: UITextView, _ work: () -> Void) {
            guard let um = tv.undoManager else {
                work()
                return
            }
            let startLevel = um.groupingLevel
            um.beginUndoGrouping()
            work()
            if um.groupingLevel > startLevel { um.endUndoGrouping() }
        }

        private var saveWorkItem: DispatchWorkItem?
        /// True while typed text has not yet been published to `parent.text` (debounce/background
        /// serialization in flight). Used to flush on teardown so the last keystrokes aren't lost.
        private(set) var hasUnpublishedTyping = false
        /// Monotonic token guarding background serialization
        private var serializeToken = 0
        /// Monotonic token invalidating stale queued `updateUIView` async replacements.
        fileprivate var updateGeneration = 0
        private var styleCalculationWorkItem: DispatchWorkItem?
        private var renumberListWorkItem: DispatchWorkItem?
        private var hydrateNotePhotosWorkItem: DispatchWorkItem?
        private(set) var lastKnownPhotoRecordNames: Set<String> = []
        private var pendingPhotoDeletions: Set<String> = []
        private var notePhotoCachesWarmedObserver: NSObjectProtocol?
        private var keyboardChangeObserver: NSObjectProtocol?
        private var keyboardHideObserver: NSObjectProtocol?
        private var lastSelectionForModeSync: NSRange?
        private var hasExplicitTypingModeOverride = false
        
        fileprivate var typingModes = Set<MarkdownAction>()

        init(_ parent: MarkdownEditor) {
            self.parent = parent
            super.init()
            notePhotoCachesWarmedObserver = NotificationCenter.default.addObserver(
                forName: .inkSlateNotePhotoCachesWarmed,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.scheduleHydrateNotePhotos()
            }
            keyboardChangeObserver = NotificationCenter.default.addObserver(
                forName: UIResponder.keyboardWillChangeFrameNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                self?.handleKeyboardNotification(notification)
            }
            keyboardHideObserver = NotificationCenter.default.addObserver(
                forName: UIResponder.keyboardWillHideNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                self?.handleKeyboardNotification(notification)
            }
        }
        
        deinit {
            if let notePhotoCachesWarmedObserver {
                NotificationCenter.default.removeObserver(notePhotoCachesWarmedObserver)
            }
            if let keyboardChangeObserver {
                NotificationCenter.default.removeObserver(keyboardChangeObserver)
            }
            if let keyboardHideObserver {
                NotificationCenter.default.removeObserver(keyboardHideObserver)
            }
            saveWorkItem?.cancel()
            styleCalculationWorkItem?.cancel()
            renumberListWorkItem?.cancel()
            hydrateNotePhotosWorkItem?.cancel()
            fontCache.removeAll()
        }

        private func handleKeyboardNotification(_ notification: Notification) {
            guard let tv = textView, let window = tv.window else { return }
            if notification.name == UIResponder.keyboardWillHideNotification {
                if tv.contentInset.bottom != 0 {
                    tv.contentInset.bottom = 0
                    tv.verticalScrollIndicatorInsets.bottom = 0
                }
                return
            }
            guard let endFrameValue = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue else { return }
            let kbFrameInWindow = window.convert(endFrameValue.cgRectValue, from: nil)
            let tvFrameInWindow = tv.convert(tv.bounds, to: window)
            let overlap = max(0, tvFrameInWindow.maxY - kbFrameInWindow.minY)
            let bottomInset = max(0, overlap - tv.safeAreaInsets.bottom)
            if abs(tv.contentInset.bottom - bottomInset) > 0.5 {
                tv.contentInset.bottom = bottomInset
                tv.verticalScrollIndicatorInsets.bottom = bottomInset
            }
            if tv.isFirstResponder && bottomInset > 0 {
                tv.scrollRangeToVisible(tv.selectedRange)
            }
        }

        func applyExternalSerializedContent(_ text: String) {
            guard let tv = textView else { return }
            renumberListWorkItem?.cancel()
            saveWorkItem?.cancel()
            serializeToken &+= 1
            updateGeneration &+= 1
            hasUnpublishedTyping = false
            isProgrammaticChange = true
            defer { isProgrammaticChange = false }
            let attributed = deserializeContent(text)
            tv.setAttributedStringForBindingSync(attributed)
            refreshKnownPhotoRecordNames(from: tv.attributedText)
            // Reloaded content may contain photos that were pending removal; they are back in use.
            pendingPhotoDeletions.subtract(lastKnownPhotoRecordNames)
            scheduleHydrateNotePhotos()
            lastPublishedSerialized = text
            parent.text = text
            applyTypingAttributes(in: tv)
            NotificationCenter.default.post(
                name: .editorActiveStylesDidChange,
                object: self,
                userInfo: ["styles": currentActiveStyles(in: tv)]
            )
        }

        /// Pushes the live `textView` into the SwiftUI `text` binding and cancels debounced updates
        func flushPendingEditsToParent() {
            saveWorkItem?.cancel()
            styleCalculationWorkItem?.cancel()
            renumberListWorkItem?.cancel()
            guard let textView = textView else { return }
            syncRemovedNotePhotosFromCloud(currentAttributed: textView.attributedText)
            serializeToken &+= 1
            updateGeneration &+= 1
            let serialized = serializeContent(from: textView.attributedText)

            hasUnpublishedTyping = false
            lastPublishedSerialized = serialized
            parent.text = serialized
        }

        /// Publishes the live text view into the binding after a toolbar action, undo or redo.
        /// Cancels the typing debounce and bumps the serialize token so a stale in-flight background
        /// serialization can't overwrite this newer state, keeps `lastPublishedSerialized` in sync
        /// (otherwise the editor looks like a remote change), and records a pending user edit only
        /// if the content actually changed.
        fileprivate func publishAfterToolbarChange(from tv: UITextView) {
            saveWorkItem?.cancel()
            serializeToken &+= 1
            updateGeneration &+= 1
            let serialized = serializeContent(from: tv.attributedText)
            let changed = serialized != parent.text
            hasUnpublishedTyping = false
            lastPublishedSerialized = serialized
            parent.text = serialized
            if changed { hasPendingUserEdit = true }
        }
        
        // MARK: Serialization
        
        func serializeContent(from attributed: NSAttributedString) -> String {
            let mutable = attributed as? NSMutableAttributedString ?? NSMutableAttributedString(attributedString: attributed)
            return MarkdownSerialization.serialize(mutable)
        }
        
        func deserializeContent(_ text: String) -> NSAttributedString {
            let column: CGFloat
            if let tv = textView {
                column = NotePhotoAttachment.textColumnWidth(for: tv)
            } else {
                column = 320 // no text view yet; same fallback width as NotePhotoAttachment.textColumnWidth
            }
            let availableWidth = max(column, 60)
            if let (attr, _) = MarkdownSerialization.deserialize(text, maxWidth: availableWidth) {
                let m = NSMutableAttributedString(attributedString: attr)
                NotePhotoAttachment.repairAttachmentBounds(in: m, columnWidth: column)
                return m
            }
            return EditorContentParser.deserialize(text, maxWidth: availableWidth)
        }

        // MARK: Text changes
        
        func textViewDidChange(_ textView: UITextView) {
            guard !isProgrammaticChange,
                  !NotePhotoCloudHydrator.isHydrating(textView),
                  textView.markedTextRange == nil else { return }
            hasPendingUserEdit = true
            updateGeneration &+= 1
            saveWorkItem?.cancel()

            if textView.undoManager?.isUndoing == true || textView.undoManager?.isRedoing == true {
                self.syncRemovedNotePhotosFromCloud(currentAttributed: textView.attributedText)
                self.serializeToken &+= 1
                let serialized = self.serializeContent(from: textView.attributedText)
                self.hasUnpublishedTyping = false
                self.lastPublishedSerialized = serialized
                self.parent.text = serialized
            } else {
                hasUnpublishedTyping = true
                // Debounced typing path: snapshot stripped attributed string on main thread, archive off-main.
                let item = DispatchWorkItem { [weak self] in
                    guard let self = self, let textView = self.textView else { return }
                    self.syncRemovedNotePhotosFromCloud(currentAttributed: textView.attributedText)
                    let snapshot = NotePhotoAttachment.stripHeavyImagesForPersistence(textView.attributedText)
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

            // Word-style: renumber "1. / 2." lists after edits; defer cleanly via cancellable work item.
            renumberListWorkItem?.cancel()
            if textView.undoManager?.isUndoing != true, textView.undoManager?.isRedoing != true {
                let item = DispatchWorkItem { [weak self, weak textView] in
                    guard let self, let textView else { return }
                    guard textView.markedTextRange == nil,
                          textView.undoManager?.isUndoing != true,
                          textView.undoManager?.isRedoing != true else { return }
                    self.maybeRenumberDecimalNumberedLists(in: textView)
                }
                renumberListWorkItem = item
                DispatchQueue.main.async(execute: item)
            }
            updateActiveStylesAsync(textView)
        }

        private func updateActiveStylesAsync(_ textView: UITextView) {
            styleCalculationWorkItem?.cancel()
            styleCalculationWorkItem = DispatchWorkItem { [weak self] in
                guard let strongSelf = self else { return }
                let styles = strongSelf.currentActiveStyles(in: textView)
                NotificationCenter.default.post(name: .editorActiveStylesDidChange,
                                                object: strongSelf, userInfo: ["styles": styles])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: styleCalculationWorkItem!)
        }
        
        func textViewDidChangeSelection(_ textView: UITextView) {
            let sel = textView.selectedRange
            (textView as? EditorTextView)?.registerLinkMenuItems()

            if hasExplicitTypingModeOverride, sel == lastSelectionForModeSync {
                NotificationCenter.default.post(name: .editorActiveStylesDidChange, object: self,
                                                userInfo: ["styles": currentActiveStyles(in: textView)])
                return
            }
            hasExplicitTypingModeOverride = false
            lastSelectionForModeSync = sel

            let len = textView.attributedText.length
            let caret = sel.location
            let attrs: [NSAttributedString.Key: Any]
            if len == 0 || (sel.length == 0 && caret >= len) {
                attrs = textView.typingAttributes
            } else if sel.length > 0 {
                let idx = max(0, min(caret, len - 1))
                attrs = textView.attributedText.attributes(at: idx, effectiveRange: nil)
            } else if caret > 0 {
                let ns = textView.attributedText.string as NSString
                let prevIsNewline = ns.character(at: caret - 1) == 0x0A
                let currIsNewline = caret < len && ns.character(at: caret) == 0x0A
                if prevIsNewline && currIsNewline {
                    // Empty line in the middle of the document: keep typingAttributes (e.g. after heading Return).
                    attrs = textView.typingAttributes
                } else if prevIsNewline && caret < len {
                    // Caret at the start of a non-empty line: inspect the line's first character.
                    attrs = textView.attributedText.attributes(at: caret, effectiveRange: nil)
                } else {
                    // Caret mid-line: inspect the character just before the caret (standard rich-text semantics).
                    let idx = min(caret - 1, len - 1)
                    attrs = textView.attributedText.attributes(at: idx, effectiveRange: nil)
                }
            } else {
                attrs = textView.attributedText.attributes(at: 0, effectiveRange: nil)
            }
            setTypingModesFromAttributes(attrs, in: textView)

            NotificationCenter.default.post(name: .editorActiveStylesDidChange, object: self,
                                            userInfo: ["styles": currentActiveStyles(in: textView)])
        }

        func textView(_ tv: UITextView, shouldChangeTextIn range: NSRange, replacementText string: String) -> Bool {
            // Never intercept IME / CJK / dictation composition while marked text is active.
            if tv.markedTextRange != nil { return true }

            if string == "\n" {
                if range.length == 0, let etv = tv as? EditorTextView {
                    var handled = false
                    Self.withUndoGroup(in: tv) { handled = WysiwygActionHandler.handleReturn(in: etv) }
                    if handled {
                        serializeAfterAttributeChange(in: tv)
                        return false
                    }
                }
                
                if range.length == 0, let etv = tv as? EditorTextView {
                    let lineR = etv.currentLineRange()
                    if isHeadingLine(tv, lineRange: lineR) {
                        Self.withUndoGroup(in: tv) {
                            tv.insertText("\n")
                            var ta = tv.typingAttributes
                            let existingAlign = (ta[.paragraphStyle] as? NSParagraphStyle)?.alignment ?? .natural
                            ta[.font] = EditorTheme.baseFont
                            ta[.foregroundColor] = EditorTheme.textColor
                            ta[.paragraphStyle] = WysiwygActionHandler.bodyParagraphStyle(preservingAlignment: existingAlign)
                            ta[.underlineStyle] = nil
                            ta[.strikethroughStyle] = nil
                            ta[.link] = nil
                            tv.typingAttributes = ta
                            setTypingModesFromAttributes(ta, in: tv)
                        }
                        serializeAfterAttributeChange(in: tv)
                        return false
                    }
                }

                if range.length == 0 {
                    let hasUnderline = (tv.typingAttributes[.underlineStyle] as? Int) == NSUnderlineStyle.single.rawValue
                    let hasStrike = (tv.typingAttributes[.strikethroughStyle] as? Int) == NSUnderlineStyle.single.rawValue
                    let hasLink = tv.typingAttributes[.link] != nil
                    if hasUnderline || hasStrike || hasLink {
                        Self.withUndoGroup(in: tv) {
                            tv.insertText("\n")
                            var ta = tv.typingAttributes
                            ta[.underlineStyle] = nil
                            ta[.strikethroughStyle] = nil
                            ta[.link] = nil
                            ta[.foregroundColor] = EditorTheme.textColor
                            tv.typingAttributes = ta
                            setTypingModesFromAttributes(ta, in: tv)
                        }
                        serializeAfterAttributeChange(in: tv)
                        return false
                    }
                }
            }
            if string == "\t" {
                if let etv = tv as? EditorTextView {
                    let ns = tv.textStorage.string as NSString
                    let lrs = WysiwygActionHandler.lineRangesCoveredBySelection(ns, range)
                    let shouldIntercept = lrs.count > 1 || ListEditingLogic.isListLine(etv.currentLineString())
                    if shouldIntercept {
                        Self.withUndoGroup(in: tv) { WysiwygActionHandler.apply(.indent, to: etv, coordinator: self) }
                        serializeAfterAttributeChange(in: tv)
                        return false
                    }
                }
            }
            
            if string == " ", range.length == 0, let etv = tv as? EditorTextView {
                let full = tv.attributedText.string as NSString
                let clampedLoc = min(max(0, range.location), full.length)
                let lineR = full.lineRange(for: NSRange(location: clampedLoc, length: 0))
                if range.location >= lineR.location, range.location <= full.length {
                    let textBeforeCursor = full.substring(with: NSRange(location: lineR.location, length: range.location - lineR.location))
                    let matchedAction: MarkdownAction?
                    if textBeforeCursor.range(of: "^[ \t]*[-*+]$", options: .regularExpression) != nil {
                        matchedAction = .bulletList
                    } else if textBeforeCursor.range(of: "^[ \t]*\\d+\\.$", options: .regularExpression) != nil {
                        matchedAction = .numberedList
                    } else {
                        matchedAction = nil
                    }
                    if let action = matchedAction {
                        // Preserve any leading indent before the typed "-" / "1." trigger.
                        let lead = WordListLineKind.leadingPrefix(textBeforeCursor)
                        let markerStartOffset = lineR.location + (lead as NSString).length
                        if markerStartOffset < range.location,
                           let start = tv.position(from: tv.beginningOfDocument, offset: markerStartOffset),
                           let end = tv.position(from: tv.beginningOfDocument, offset: range.location),
                           let textRange = tv.textRange(from: start, to: end) {
                            Self.withUndoGroup(in: tv) {
                                tv.replace(textRange, withText: "")
                                WysiwygActionHandler.apply(action, to: etv, coordinator: self)
                            }
                            serializeAfterAttributeChange(in: tv)
                            return false
                        }
                    }
                }
            }
            
            if string.isEmpty, range.length == 1, let etv = tv as? EditorTextView {
                let lineR = etv.currentLineRange()
                let full = tv.attributedText.string as NSString
                let raw = full.substring(with: lineR)
                let hadTrailingNewline = raw.hasSuffix("\n")
                let line = hadTrailingNewline ? String(raw.dropLast()) : raw
                
                if let pfx = WysiwygActionHandler.listMarkerPrefixUTF16Length(line), pfx > 0 {
                    let lineStart = lineR.location
                    let contentStart = lineStart + pfx
                    if NSMaxRange(range) == contentStart {
                        let markerRange = NSRange(location: lineStart, length: pfx)
                        Self.withUndoGroup(in: tv) {
                            WysiwygActionHandler.replaceRegisteringUndo(in: etv, range: markerRange, with: "")
                            etv.selectedRange = NSRange(location: lineStart, length: 0)
                        }
                        serializeAfterAttributeChange(in: tv)
                        return false
                    }
                }
            }

            if string.contains("\n") || string.contains("\r"), let etv = tv as? EditorTextView {
                let normalized = string
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                let lineR = etv.currentLineRange()
                let full = tv.attributedText.string as NSString
                if normalized.contains("\n"), lineR.location < full.length {
                    let raw = full.substring(with: lineR)
                    let hadTrailingNewline = raw.hasSuffix("\n")
                    let line = hadTrailingNewline ? String(raw.dropLast()) : raw
                    let r = NSRange(line.startIndex..<line.endIndex, in: line)
                    let lead = WordListLineKind.leadingPrefix(line)
                    let L = WordListLineKind.listLevel(leading: lead)
                    let afterLead = String(line.dropFirst(lead.count))

                    let isBullet = WordListLineKind.detectBullet(in: line, r) != nil
                    let afterLeadNS = afterLead as NSString
                    let decRange = afterLeadNS.range(
                        of: #"^\d+\. "#,
                        options: .regularExpression,
                        range: NSRange(afterLead.startIndex..<afterLead.endIndex, in: afterLead)
                    )
                    let isDecimal = decRange.location != NSNotFound
                    let currentDecimal: Int? = {
                        guard isDecimal else { return nil }
                        let prefix = afterLeadNS.substring(with: NSRange(location: 0, length: max(0, decRange.length)))
                        let trimmed = prefix.trimmingCharacters(in: .whitespaces)
                        let digits = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                        return Int(digits)
                    }()

                    if isBullet || isDecimal {
                        var nextDecimal = (currentDecimal ?? 0) + 1
                        func markerForNewLine() -> String {
                            if isBullet { return WordListLineKind.bulletMark(forLevel: L) }
                            let m = "\(nextDecimal). "
                            nextDecimal += 1
                            return m
                        }
                        let parts = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                        if parts.count > 1 {
                            let existingPrefixLen = ListEditingLogic.listMarkerPrefixUTF16Length(line) ?? 0
                            let caretAtMarkerEnd = (range.location == lineR.location + existingPrefixLen)
                            var firstPart = parts[0]
                            if caretAtMarkerEnd && ListEditingLogic.isListLine(firstPart) {
                                firstPart = ListEditingLogic.removingListMarker(from: firstPart)
                            }
                            var rebuilt = firstPart
                            for i in 1..<parts.count {
                                let part = parts[i]
                                if i == parts.count - 1, part.isEmpty {
                                    rebuilt += "\n"
                                } else if ListEditingLogic.isListLine(part) {
                                    // Preserve incoming list markers instead of doubling them.
                                    rebuilt += "\n\(part)"
                                } else {
                                    rebuilt += "\n\(lead)\(markerForNewLine())\(part)"
                                }
                            }
                            var pasteAttrs = tv.typingAttributes
                            if pasteAttrs[.font] == nil { pasteAttrs[.font] = EditorTheme.baseFont }
                            if pasteAttrs[.foregroundColor] == nil { pasteAttrs[.foregroundColor] = EditorTheme.textColor }
                            pasteAttrs[.attachment] = nil
                            pasteAttrs[.inkSlateNotePhoto] = nil
                            pasteAttrs[.link] = nil
                            pasteAttrs[.backgroundColor] = nil
                            let styled = NSAttributedString(string: rebuilt, attributes: pasteAttrs)
                            Self.withUndoGroup(in: tv) {
                                WysiwygActionHandler.replaceRegisteringUndo(in: tv, range: range, with: styled)
                            }
                            let endLoc = min(range.location + styled.length, tv.textStorage.length)
                            tv.selectedRange = NSRange(location: endLoc, length: 0)
                            serializeAfterAttributeChange(in: tv)
                            return false
                        }
                    }
                }
                if normalized != string {
                    var pasteAttrs = tv.typingAttributes
                    if pasteAttrs[.font] == nil { pasteAttrs[.font] = EditorTheme.baseFont }
                    if pasteAttrs[.foregroundColor] == nil { pasteAttrs[.foregroundColor] = EditorTheme.textColor }
                    pasteAttrs[.attachment] = nil
                    pasteAttrs[.inkSlateNotePhoto] = nil
                    pasteAttrs[.link] = nil
                    pasteAttrs[.backgroundColor] = nil
                    let styled = NSAttributedString(string: normalized, attributes: pasteAttrs)
                    Self.withUndoGroup(in: tv) {
                        WysiwygActionHandler.replaceRegisteringUndo(in: tv, range: range, with: styled)
                    }
                    let endLoc = min(range.location + styled.length, tv.textStorage.length)
                    tv.selectedRange = NSRange(location: endLoc, length: 0)
                    serializeAfterAttributeChange(in: tv)
                    return false
                }
            }
            return true
        }

        // MARK: Link interaction (Word-style: tap places caret in edit mode; never opens URL)
        @available(iOS, deprecated: 17.0, message: "Use UITextViewDelegate text-item callbacks (iOS 17+) instead.")
        func textView(_ textView: UITextView, shouldInteractWith URL: URL, in characterRange: NSRange) -> Bool {
            if textView.isEditable {
                textView.selectedRange = NSRange(location: characterRange.location, length: 0)
                NotificationCenter.default.post(name: .editorActiveStylesDidChange, object: self,
                                                userInfo: ["styles": currentActiveStyles(in: textView)])
                return false
            }
            return true
        }

        @available(iOS 17.0, *)
        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .link = textItem.content else { return defaultAction }

            if textView.isEditable {
                let loc = textItem.range.location
                return UIAction { [weak self, weak textView] _ in
                    guard let self, let textView else { return }
                    if loc != NSNotFound, loc <= textView.textStorage.length {
                        textView.selectedRange = NSRange(location: loc, length: 0)
                    }
                    NotificationCenter.default.post(
                        name: .editorActiveStylesDidChange,
                        object: self,
                        userInfo: ["styles": self.currentActiveStyles(in: textView)]
                    )
                }
            }

            return defaultAction
        }

        @available(iOS 17.0, *)
        func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            guard case .link = textItem.content else { return .init(menu: defaultMenu) }

            if textView.isEditable {
                return nil
            }
            return .init(menu: defaultMenu)
        }

        @available(iOS 16.0, *)
        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard textView.isEditable,
                  let editor = textView as? EditorTextView,
                  editor.currentLinkRange() != nil else {
                return nil
            }
            let edit = UIAction(title: "Edit Link") { [weak editor] _ in editor?.editLink() }
            let remove = UIAction(title: "Remove Link", attributes: .destructive) { [weak editor] _ in editor?.removeLink() }
            var elements = suggestedActions
            elements.append(UIMenu(title: "", options: .displayInline, children: [edit, remove]))
            return UIMenu(children: elements)
        }

        // MARK: Paste sanitization
        func textPasteConfigurationSupporting(_ textPasteConfigurationSupporting: UITextPasteConfigurationSupporting, transform item: UITextPasteItem) {
            let provider = item.itemProvider
            if provider.canLoadObject(ofClass: NSString.self) {
                _ = provider.loadObject(ofClass: NSString.self) { obj, _ in
                    DispatchQueue.main.async {
                        if let raw = obj as? String {
                            let normalized = raw
                                .replacingOccurrences(of: "\r\n", with: "\n")
                                .replacingOccurrences(of: "\r", with: "\n")
                            item.setResult(string: normalized)
                        } else {
                            item.setNoResult()
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { obj, _ in
                    DispatchQueue.main.async {
                        if let raw = obj as? String {
                            let normalized = raw
                                .replacingOccurrences(of: "\r\n", with: "\n")
                                .replacingOccurrences(of: "\r", with: "\n")
                            item.setResult(string: normalized)
                        } else if let data = obj as? Data, let raw = String(data: data, encoding: .utf8) {
                            let normalized = raw
                                .replacingOccurrences(of: "\r\n", with: "\n")
                                .replacingOccurrences(of: "\r", with: "\n")
                            item.setResult(string: normalized)
                        } else {
                            item.setNoResult()
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.text.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.text.identifier, options: nil) { obj, _ in
                    DispatchQueue.main.async {
                        if let raw = obj as? String {
                            let normalized = raw
                                .replacingOccurrences(of: "\r\n", with: "\n")
                                .replacingOccurrences(of: "\r", with: "\n")
                            item.setResult(string: normalized)
                        } else {
                            item.setNoResult()
                        }
                    }
                }
            } else if provider.canLoadObject(ofClass: UIImage.self), canUseNotePhotos {
                // Route pasted images through the CloudKit note-photo pipeline instead of letting raw UIImage
                // attachments sneak into the archived attributed string.
                _ = provider.loadObject(ofClass: UIImage.self) { [weak self] obj, _ in
                    DispatchQueue.main.async {
                        item.setNoResult()
                        guard let self, let image = obj as? UIImage else { return }
                        Task { @MainActor [weak self] in
                            await self?.uploadAndInsertPhoto(image)
                        }
                    }
                }
            } else {
                item.setNoResult()
            }
        }

        // MARK: Actions routing
        
        func handleMarkdownAction(_ action: MarkdownAction) {
            guard let tv = textView else { return }

            switch action {
            case .undo:
                guard let um = tv.undoManager, um.canUndo else { return }
                renumberListWorkItem?.cancel()
                flushPendingEditsToParent()
                isProgrammaticChange = true
                defer { isProgrammaticChange = false }
                um.undo()
                let len = tv.attributedText.length
                let caret = tv.selectedRange.location
                let idx = len == 0 ? 0 : max(0, min(max(0, caret - 1), len - 1))
                let attrs = len == 0 ? tv.typingAttributes : tv.attributedText.attributes(at: idx, effectiveRange: nil)
                setTypingModesFromAttributes(attrs, in: tv)
                DispatchQueue.main.async {
                    self.publishAfterToolbarChange(from: tv)
                    NotificationCenter.default.post(name: .editorActiveStylesDidChange,
                                                    object: self,
                                                    userInfo: ["styles": self.currentActiveStyles(in: tv)])
                }
                return
            case .redo:
                guard let um = tv.undoManager, um.canRedo else { return }
                renumberListWorkItem?.cancel()
                flushPendingEditsToParent()
                isProgrammaticChange = true
                defer { isProgrammaticChange = false }
                um.redo()
                let len = tv.attributedText.length
                let caret = tv.selectedRange.location
                let idx = len == 0 ? 0 : max(0, min(max(0, caret - 1), len - 1))
                let attrs = len == 0 ? tv.typingAttributes : tv.attributedText.attributes(at: idx, effectiveRange: nil)
                setTypingModesFromAttributes(attrs, in: tv)
                DispatchQueue.main.async {
                    self.publishAfterToolbarChange(from: tv)
                    NotificationCenter.default.post(name: .editorActiveStylesDidChange,
                                                    object: self,
                                                    userInfo: ["styles": self.currentActiveStyles(in: tv)])
                }
                return
            default: break
            }

            if action == .removeFormat {
                typingModes.removeAll()
                applyTypingAttributes(in: tv)
            }

            isProgrammaticChange = true
            defer { isProgrammaticChange = false }
            Self.withUndoGroup(in: tv) { WysiwygActionHandler.apply(action, to: tv, coordinator: self) }

            publishAfterToolbarChange(from: tv)
            NotificationCenter.default.post(name: .editorActiveStylesDidChange, object: self,
                                            userInfo: ["styles": currentActiveStyles(in: tv)])
            
            if action == .link {
                promptForLink(tv)
            }
        }
        
        // MARK: - Word parity helpers
        
        private func isHeadingLine(_ tv: UITextView, lineRange: NSRange) -> Bool {
            guard tv.attributedText.length > 0, lineRange.location < tv.attributedText.length else { return false }
            let idx = max(0, min(lineRange.location, tv.attributedText.length - 1))
            let attrs = tv.attributedText.attributes(at: idx, effectiveRange: nil)
            guard let font = attrs[.font] as? UIFont else { return false }
            let base = EditorTheme.baseFont.pointSize
            guard font.pointSize >= base * 1.08 else { return false }
            guard let p = attrs[.paragraphStyle] as? NSParagraphStyle else { return false }
            return p.paragraphSpacingBefore >= 2 && p.lineSpacing > 0
        }
        
        private func maybeRenumberDecimalNumberedLists(in tv: UITextView) {
            guard tv.markedTextRange == nil,
                  tv.undoManager?.isUndoing != true,
                  tv.undoManager?.isRedoing != true else { return }

            let changes = ListEditingLogic.decimalRenumberChanges(in: tv.textStorage.string)
            guard !changes.isEmpty else { return }

            let sel = tv.selectedRange

            isProgrammaticChange = true
            defer { isProgrammaticChange = false }

            // Avoid creating an extra standalone undo step for automatic list renumbering.
            let um = tv.undoManager
            let hadUndoEnabled = um?.isUndoRegistrationEnabled ?? false
            if hadUndoEnabled { um?.disableUndoRegistration() }
            tv.textStorage.beginEditing()
            for change in changes.reversed() where NSMaxRange(change.range) <= tv.textStorage.length {
                tv.textStorage.replaceCharacters(in: change.range, with: change.newMarker)
            }
            tv.textStorage.endEditing()
            if hadUndoEnabled { um?.enableUndoRegistration() }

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

            let maxLen = tv.attributedText.length
            let newStart = max(0, min(adjusted(sel.location), maxLen))
            let newEnd = max(newStart, min(adjusted(NSMaxRange(sel)), maxLen))
            tv.selectedRange = NSRange(location: newStart, length: newEnd - newStart)

            saveWorkItem?.cancel()
            serializeToken &+= 1
            updateGeneration &+= 1
            let serialized = serializeContent(from: tv.attributedText)
            hasUnpublishedTyping = false
            lastPublishedSerialized = serialized
            parent.text = serialized
        }
        
        func topViewController() -> UIViewController? { currentTopVC(from: textView) }

        // MARK: Link prompt

        func promptForLink(_ textView: UITextView) {
            let alert = UIAlertController(title: "Add Link", message: nil, preferredStyle: .alert)
            alert.addTextField {
                $0.placeholder = "https://example.com"
                $0.keyboardType = .URL
                $0.autocorrectionType = .no
                $0.autocapitalizationType = .none
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self, weak textView] _ in
                guard let strongSelf = self, let textView = textView else { return }
                var urlString = alert.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !urlString.isEmpty && !urlString.contains("://") { urlString = "https://" + urlString }
                guard !urlString.isEmpty, let url = URL(string: urlString), url.scheme != nil else { return }
                
                let storageLen = textView.textStorage.length
                let rawSel = textView.selectedRange
                let clampedLoc = min(max(0, rawSel.location), storageLen)
                let clampedLen = min(max(0, rawSel.length), storageLen - clampedLoc)
                let sel = NSRange(location: clampedLoc, length: clampedLen)

                Self.withUndoGroup(in: textView) {
                    if sel.length == 0 {
                        let linkText = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host ?? urlString
                        let font = (textView.typingAttributes[.font] as? UIFont) ?? EditorTheme.baseFont
                        let insertion = NSAttributedString(string: linkText, attributes: [
                            .font: font,
                            .link: url,
                            .foregroundColor: EditorTheme.linkColor,
                            .underlineStyle: NSUnderlineStyle.single.rawValue
                        ])
                        WysiwygActionHandler.replaceRegisteringUndo(
                            in: textView,
                            range: NSRange(location: sel.location, length: 0),
                            with: insertion
                        )
                        let newLoc = min(sel.location + insertion.length, textView.textStorage.length)
                        textView.selectedRange = NSRange(location: newLoc, length: 0)
                    } else {
                        WysiwygActionHandler.registerAttributeUndo(in: textView, range: sel)
                        textView.textStorage.beginEditing()
                        textView.textStorage.addAttribute(.link, value: url, range: sel)
                        textView.textStorage.addAttribute(.foregroundColor, value: EditorTheme.linkColor, range: sel)
                        textView.textStorage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: sel)
                        textView.textStorage.endEditing()
                        textView.selectedRange = sel
                    }
                }
                // Clear .link from typingAttributes so subsequent typing doesn't extend the link.
                var ta = textView.typingAttributes
                ta.removeValue(forKey: .link)
                ta.removeValue(forKey: .underlineStyle)
                ta[.foregroundColor] = EditorTheme.textColor
                textView.typingAttributes = ta
                strongSelf.typingModes.remove(.underline)
                textView.scrollRangeToVisible(textView.selectedRange)
                strongSelf.serializeAfterAttributeChange(in: textView)
            })
            guard let topVC = currentTopVC(from: textView) else {
                return
            }
            topVC.present(alert, animated: true)
        }


        // MARK: Helpers
        
        fileprivate func serializeAfterAttributeChange(in tv: UITextView) {
            saveWorkItem?.cancel()
            serializeToken &+= 1
            updateGeneration &+= 1
            let serialized = serializeContent(from: tv.attributedText)
            hasPendingUserEdit = true
            hasUnpublishedTyping = false
            lastPublishedSerialized = serialized
            parent.text = serialized
            NotificationCenter.default.post(
                name: .editorActiveStylesDidChange,
                object: self,
                userInfo: ["styles": currentActiveStyles(in: tv)]
            )
        }

        // MARK: - Inline note photos (CloudKit)

        var canUseNotePhotos: Bool {
            parent.noteCloudKitID != nil && !parent.notePhotosDisabled
        }

        func refreshKnownPhotoRecordNames(from attributed: NSAttributedString) {
            lastKnownPhotoRecordNames = NotePhotoRefCollector.recordNames(in: attributed)
        }

        func scheduleHydrateNotePhotos() {
            hydrateNotePhotosWorkItem?.cancel()
            // Apply memory/disk hits immediately so opening a note isn't blank until focus.
            if let tv = textView {
                NotePhotoCloudHydrator.hydrate(textView: tv)
            }
            let item = DispatchWorkItem { [weak self] in
                guard let self, let tv = self.textView else { return }
                NotePhotoCloudHydrator.hydrate(textView: tv)
            }
            hydrateNotePhotosWorkItem = item
            // Short delay only to coalesce CloudKit download completions / cache-warmed posts.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: item)
        }

        private func syncRemovedNotePhotosFromCloud(currentAttributed: NSAttributedString) {
            let newSet = NotePhotoRefCollector.recordNames(in: currentAttributed)
            let removed = lastKnownPhotoRecordNames.subtracting(newSet)
            lastKnownPhotoRecordNames = newSet
            // Defer CloudKit photo deletes until note save (not on every debounced keystroke).
            pendingPhotoDeletions.formUnion(removed)
            if !pendingPhotoDeletions.isEmpty {
                pendingPhotoDeletions.subtract(newSet)
            }
        }

        func allTrackedPhotoRecordNames() -> Set<String> {
            var names = lastKnownPhotoRecordNames.union(pendingPhotoDeletions)
            if let tv = textView {
                names.formUnion(NotePhotoRefCollector.recordNames(in: tv.attributedText))
            }
            return names
        }

        func commitPendingPhotoDeletions() {
            let toDelete = pendingPhotoDeletions
            pendingPhotoDeletions.removeAll()
            guard !toDelete.isEmpty else { return }
            Task {
                for rk in toDelete {
                    NotePhotoDiskCache.remove(recordName: rk)
                    NotePhotoSync.dequeuePending(recordName: rk)
                    try? await CloudKitAssetService.shared.deleteNotePhoto(recordName: rk)
                }
            }
        }

        func cancelPendingPhotoDeletions() {
            pendingPhotoDeletions.removeAll()
        }

        var hasNonEmptyContent: Bool {
            (textView?.attributedText.length ?? 0) > 0
        }

        func presentNotePhotoPicker() {
            guard canUseNotePhotos, let top = currentTopVC(from: textView) else { return }
            var cfg = PHPickerConfiguration()
            cfg.filter = .images
            cfg.selectionLimit = 1
            let picker = PHPickerViewController(configuration: cfg)
            picker.delegate = self
            picker.modalPresentationStyle = .formSheet
            top.present(picker, animated: true)
        }

        fileprivate static let notePhotoSizingTapGestureName = "inkSlateNotePhotoSizingTap"

        private static func photoAttachmentRange(at point: CGPoint, in tv: UITextView) -> NSRange? {
            guard tv.textStorage.length > 0 else { return nil }
            let layout = tv.layoutManager
            let container = tv.textContainer
            let glyphCount = layout.numberOfGlyphs
            guard glyphCount > 0 else { return nil }
            var loc = point
            loc.x -= tv.textContainerInset.left
            loc.y -= tv.textContainerInset.top
            let glyphIndex = layout.glyphIndex(for: loc, in: container, fractionOfDistanceThroughGlyph: nil)
            guard glyphIndex < glyphCount else { return nil }
            let boundingRect = layout.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: container)
            guard boundingRect.insetBy(dx: -4, dy: -4).contains(loc) else { return nil }
            let charIndex = layout.characterIndexForGlyph(at: glyphIndex)
            guard charIndex < tv.textStorage.length else { return nil }
            var eff = NSRange()
            guard tv.textStorage.attribute(.inkSlateNotePhoto, at: charIndex, effectiveRange: &eff) != nil, eff.length > 0 else { return nil }
            return eff
        }

        @objc func handleNotePhotoTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let tv = textView else { return }
            let pt = gesture.location(in: tv)
            guard let range = Self.photoAttachmentRange(at: pt, in: tv) else { return }
            presentPhotoSizeMenu(photoRange: range, in: tv)
        }

        private func presentPhotoSizeMenu(photoRange range: NSRange, in tv: UITextView) {
            guard !parent.notePhotosDisabled else { return }
            let maxW = NotePhotoAttachment.textColumnWidth(for: tv)
            let meta = tv.textStorage.attribute(.inkSlateNotePhoto, at: range.location, effectiveRange: nil) as? [AnyHashable: Any]
            let currentW = CGFloat((meta?[NotePhotoAttachment.dictWidthKey] as? NSNumber)?.doubleValue ?? 280)

            final class DismissAnchor {
                weak var viewController: UIViewController?
            }
            let dismissBox = DismissAnchor()

            let root = NotePhotoSizePickerSheet(
                maxLayoutWidth: maxW,
                currentWidth: currentW,
                onPick: { [weak self, weak tv] width in
                    guard let self, let tv else { return }
                    Self.withUndoGroup(in: tv) {
                        NotePhotoAttachment.updateWidth(
                            in: tv.textStorage,
                            range: range,
                            width: width,
                            textView: tv,
                            undoManager: tv.undoManager,
                            onUndoApplied: { [weak self, weak tv] in
                                guard let self, let tv else { return }
                                self.serializeAfterAttributeChange(in: tv)
                            }
                        )
                    }
                    self.serializeAfterAttributeChange(in: tv)
                },
                onDone: {
                    dismissBox.viewController?.dismiss(animated: true)
                }
            )

            let hosting = UIHostingController(rootView: root)
            dismissBox.viewController = hosting
            hosting.modalPresentationStyle = .pageSheet
            if let sheet = hosting.sheetPresentationController {
                sheet.detents = [.medium()]
                sheet.prefersGrabberVisible = true
                sheet.preferredCornerRadius = DesignSystem.CornerRadius.xxl
            }
            currentTopVC(from: tv)?.present(hosting, animated: true)
        }

        @MainActor
        fileprivate func uploadAndInsertPhoto(_ image: UIImage) async {
            guard let tv = textView, let noteID = parent.noteCloudKitID else { return }
            guard !parent.notePhotosDisabled else { return }
            weak var weakTV = tv

            let attachmentID = UUID()
            let recordName = "NotePhoto-\(attachmentID.uuidString)"

            // Encode once (off the main thread) and keep the photo on-device first,
            // so a CloudKit blip never drops it from the note.
            guard let prepared = await NotePhotoAttachment.prepareAndSave(image, recordName: recordName) else {
                ErrorHandlingService.shared.reportOperationFailure(
                    module: "Notes",
                    detail: "That photo couldn't be prepared. Try a smaller image."
                )
                return
            }

            // If the note/editor was dismissed while preparing, discard the local copy and do not upload an orphan.
            guard let liveTV = weakTV, liveTV.window != nil, self.textView === liveTV else {
                NotePhotoDiskCache.remove(recordName: recordName)
                return
            }

            NotePhotoCloudHydrator.storeInMemoryCache(prepared.displayImage, recordName: recordName)

            let column = NotePhotoAttachment.textColumnWidth(for: liveTV)
            let width = NotePhotoAttachment.preferredLayoutWidth(storedPoints: nil, columnWidth: column)
            insertPhotoAttachment(displayImage: prepared.displayImage, recordName: recordName, width: width, in: liveTV)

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

        private func insertPhotoAttachment(displayImage: UIImage, recordName: String, width: CGFloat, in tv: UITextView) {
            let attachment = NSTextAttachment()
            attachment.image = displayImage
            let sz = NotePhotoAttachment.displaySize(for: displayImage, width: width)
            attachment.bounds = CGRect(origin: .zero, size: sz)
            let insert = NSMutableAttributedString(attachment: attachment)
            let dict: [AnyHashable: Any] = [
                NotePhotoAttachment.dictRecordKey: recordName,
                NotePhotoAttachment.dictWidthKey: NSNumber(value: Double(width))
            ]
            insert.addAttribute(.inkSlateNotePhoto, value: dict, range: NSRange(location: 0, length: insert.length))
            let ps = NSMutableParagraphStyle()
            ps.paragraphSpacing = 10
            insert.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: insert.length))

            let trailing = NSAttributedString(string: "\n", attributes: [
                .font: EditorTheme.baseFont,
                .foregroundColor: EditorTheme.textColor
            ])
            insert.append(trailing)

            let rawRange = tv.selectedRange
            let storageLen = tv.textStorage.length
            let safeLoc = min(max(0, rawRange.location), storageLen)
            let safeLen = min(max(0, rawRange.length), storageLen - safeLoc)
            let replaceRange = NSRange(location: safeLoc, length: safeLen)
            Self.withUndoGroup(in: tv) {
                WysiwygActionHandler.replaceRegisteringUndo(in: tv, range: replaceRange, with: insert)
            }
            let newSel = NSRange(location: min(replaceRange.location + insert.length, tv.textStorage.length), length: 0)
            tv.selectedRange = newSel
            tv.scrollRangeToVisible(newSel)
            DispatchQueue.main.async { [weak tv] in
                guard let tv else { return }
                tv.scrollRangeToVisible(tv.selectedRange)
            }
            refreshKnownPhotoRecordNames(from: tv.attributedText)
            serializeAfterAttributeChange(in: tv)
            parent.onPhotoIndexChanged?(NotePhotoRefCollector.jsonIndex(for: tv.attributedText))
            scheduleHydrateNotePhotos()
        }

        fileprivate func setTypingMode(_ action: MarkdownAction, enabled: Bool, in tv: UITextView) {
            if enabled { typingModes.insert(action) } else { typingModes.remove(action) }
            hasExplicitTypingModeOverride = true
            lastSelectionForModeSync = tv.selectedRange
            applyTypingAttributes(in: tv)
        }

        private var fontCache: [String: UIFont] = [:]
        private var fontCacheOrder: [String] = []
        
        fileprivate func applyTypingAttributes(in tv: UITextView) {
            var attrs = tv.typingAttributes
            if attrs[.font] == nil { attrs[.font] = EditorTheme.baseFont }
            if attrs[.foregroundColor] == nil { attrs[.foregroundColor] = EditorTheme.textColor }

            let currentFont = (attrs[.font] as? UIFont) ?? EditorTheme.baseFont
            let size = currentFont.pointSize
            let currentTraits = currentFont.fontDescriptor.symbolicTraits
            let traitsDict = currentFont.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
            let rawWeight = (traitsDict?[.weight] as? CGFloat) ?? UIFont.Weight.regular.rawValue

            let wantBold = typingModes.contains(.bold)
            let wantItalic = typingModes.contains(.italic)

            let effectiveWeight: UIFont.Weight
            if wantBold {
                effectiveWeight = .bold
            } else if currentTraits.contains(.traitBold) || rawWeight >= UIFont.Weight.bold.rawValue {
                effectiveWeight = .regular
            } else {
                effectiveWeight = UIFont.Weight(rawValue: rawWeight)
            }

            let traitMask = (wantBold ? 1 : 0) | (wantItalic ? 2 : 0)
            let sizeKey = Int((size * 100).rounded())
            let weightKey = Int((effectiveWeight.rawValue * 1000).rounded())
            let cacheKey = "\(sizeKey)_\(weightKey)_\(traitMask)"
            
            if let cachedFont = fontCache[cacheKey] {
                attrs[.font] = cachedFont
                if let idx = fontCacheOrder.firstIndex(of: cacheKey) {
                    fontCacheOrder.remove(at: idx)
                    fontCacheOrder.append(cacheKey)
                }
            } else {
                let cleanBase = UIFont.systemFont(ofSize: size, weight: effectiveWeight)
                var traits: UIFontDescriptor.SymbolicTraits = []
                if wantBold { traits.insert(.traitBold) }
                if wantItalic { traits.insert(.traitItalic) }
                
                let newFont: UIFont
                if traits.isEmpty {
                    newFont = cleanBase
                } else if let descriptor = cleanBase.fontDescriptor.withSymbolicTraits(traits) {
                    newFont = UIFont(descriptor: descriptor, size: size)
                } else {
                    newFont = cleanBase
                }
                if fontCache.count >= 50 {
                    let evictCount = max(1, fontCache.count - 49)
                    for _ in 0..<evictCount {
                        if let oldest = fontCacheOrder.first {
                            fontCacheOrder.removeFirst()
                            fontCache.removeValue(forKey: oldest)
                        }
                    }
                }
                fontCache[cacheKey] = newFont
                if let idx = fontCacheOrder.firstIndex(of: cacheKey) { fontCacheOrder.remove(at: idx) }
                fontCacheOrder.append(cacheKey)
                attrs[.font] = newFont
            }

            attrs[.underlineStyle] = typingModes.contains(.underline) ? NSUnderlineStyle.single.rawValue : nil
            attrs[.strikethroughStyle] = typingModes.contains(.strikethrough) ? NSUnderlineStyle.single.rawValue : nil

            attrs[.backgroundColor] = nil

            tv.typingAttributes = attrs
        }
        

        fileprivate func currentActiveStyles(in tv: UITextView) -> Set<MarkdownAction> {
            EditorStyleState.activeStyles(
                typingModes: typingModes,
                attributedText: tv.attributedText,
                selectedRange: tv.selectedRange,
                typingAttributes: tv.typingAttributes,
                currentLine: (tv as? EditorTextView)?.currentLineString() ?? ""
            )
        }
        
        fileprivate func setTypingModesFromAttributes(_ attrs: [NSAttributedString.Key: Any], in tv: UITextView) {
            var newModes = Set<MarkdownAction>()
            if let f = (attrs[.font] as? UIFont) {
                var ta = tv.typingAttributes
                ta[.font] = f
                tv.typingAttributes = ta
                let traits = f.fontDescriptor.symbolicTraits
                if traits.contains(.traitBold) { newModes.insert(.bold) }
                if traits.contains(.traitItalic) { newModes.insert(.italic) }
            }
            if (attrs[.underlineStyle] as? Int) == NSUnderlineStyle.single.rawValue { newModes.insert(.underline) }
            if (attrs[.strikethroughStyle] as? Int) == NSUnderlineStyle.single.rawValue { newModes.insert(.strikethrough) }
            typingModes = newModes
            applyTypingAttributes(in: tv)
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
            let len = tv.attributedText.length
            let sel = tv.selectedRange
            let font: UIFont?
            if len == 0 {
                font = tv.typingAttributes[.font] as? UIFont
            } else if sel.length > 0 {
                let idx = max(0, min(sel.location, len - 1))
                font = tv.attributedText.attribute(.font, at: idx, effectiveRange: nil) as? UIFont
            } else {
                let currentLine = (tv as? EditorTextView)?.currentLineString() ?? ""
                let lineContent = currentLine.trimmingCharacters(in: .newlines)
                if lineContent.isEmpty || sel.location >= len {
                    font = tv.typingAttributes[.font] as? UIFont
                } else if let taFont = tv.typingAttributes[.font] as? UIFont {
                    font = taFont
                } else {
                    let idx = max(0, min(sel.location, len - 1))
                    font = tv.attributedText.attribute(.font, at: idx, effectiveRange: nil) as? UIFont
                }
            }
            guard let font else { return nil }
            let base = EditorTheme.baseFont.pointSize
            let pt = font.pointSize
            if pt >= base * 1.42 { return 1 }
            if pt >= base * 1.22 { return 2 }
            if pt >= base * 1.07 { return 3 }
            return nil
        }

        func syncToolbarActiveStyles() {
            guard let tv = textView else { return }
            NotificationCenter.default.post(
                name: .editorActiveStylesDidChange,
                object: self,
                userInfo: ["styles": currentActiveStyles(in: tv)]
            )
        }
    }
}

// MARK: - Active style calculation (shared + testable)
enum EditorStyleState {
    static func activeStyles(
        typingModes: Set<MarkdownAction>,
        attributedText: NSAttributedString,
        selectedRange: NSRange,
        typingAttributes: [NSAttributedString.Key: Any],
        currentLine: String
    ) -> Set<MarkdownAction> {
        var set = typingModes
        
        let attrs: [NSAttributedString.Key: Any] = {
            if attributedText.length == 0 || selectedRange.length == 0 {
                return typingAttributes
            }
            let idx = max(0, min(selectedRange.location, attributedText.length - 1))
            return attributedText.attributes(at: idx, effectiveRange: nil)
        }()
        
        if let f = (attrs[.font] as? UIFont) {
            let traits = f.fontDescriptor.symbolicTraits
            if traits.contains(.traitBold) { set.insert(.bold) } else { set.remove(.bold) }
            if traits.contains(.traitItalic) { set.insert(.italic) } else { set.remove(.italic) }
        }
        if (attrs[.underlineStyle] as? Int) == NSUnderlineStyle.single.rawValue { set.insert(.underline) } else { set.remove(.underline) }
        if (attrs[.strikethroughStyle] as? Int) == NSUnderlineStyle.single.rawValue { set.insert(.strikethrough) } else { set.remove(.strikethrough) }

        let paragraphStyle: NSParagraphStyle? = {
            if let p = attrs[.paragraphStyle] as? NSParagraphStyle { return p }
            guard attributedText.length > 0 else { return nil }
            let rawIdx = (selectedRange.length == 0 && selectedRange.location > 0)
                ? selectedRange.location - 1
                : selectedRange.location
            let idx = max(0, min(rawIdx, attributedText.length - 1))
            return attributedText.attribute(.paragraphStyle, at: idx, effectiveRange: nil) as? NSParagraphStyle
        }()

        if let p = paragraphStyle {
            switch p.alignment {
            case .center:
                set.insert(.alignCenter)
                set.remove(.alignLeft)
                set.remove(.alignRight)
            case .right:
                set.insert(.alignRight)
                set.remove(.alignLeft)
                set.remove(.alignCenter)
            default:
                set.insert(.alignLeft)
                set.remove(.alignCenter)
                set.remove(.alignRight)
            }
        } else {
            set.insert(.alignLeft)
            set.remove(.alignCenter)
            set.remove(.alignRight)
        }
        
        let lineRange = NSRange(currentLine.startIndex..., in: currentLine)
        if WordListLineKind.detectBullet(in: currentLine, lineRange) != nil {
            set.insert(.bulletList)
        } else {
            set.remove(.bulletList)
        }
        if WordListLineKind.detectNumbered(in: currentLine, lineRange) != nil {
            set.insert(.numberedList)
        } else {
            set.remove(.numberedList)
        }
        
        return set
    }
}

// MARK: - Custom UITextView

final class EditorTextView: UITextView {
    weak var owningCoordinator: MarkdownEditor.Coordinator?
    
    // MARK: - Undo/Redo like a normal iOS notes app
    @objc func undo(_ sender: Any?) {
        if let owningCoordinator {
            owningCoordinator.handleMarkdownAction(.undo)
        } else {
            undoManager?.undo()
        }
    }
    
    @objc func redo(_ sender: Any?) {
        if let owningCoordinator {
            owningCoordinator.handleMarkdownAction(.redo)
        } else {
            undoManager?.redo()
        }
    }

    // MARK: - Hardware keyboard shortcuts (Word-style)
    private lazy var cachedBaseKeyCommands: [UIKeyCommand] = {
        func cmd(_ input: String, _ flags: UIKeyModifierFlags, _ action: Selector, _ title: String) -> UIKeyCommand {
            let c = UIKeyCommand(input: input, modifierFlags: flags, action: action)
            c.discoverabilityTitle = title
            c.wantsPriorityOverSystemBehavior = true
            return c
        }
        return [
            cmd("b", .command, #selector(cmdBold), "Bold"),
            cmd("i", .command, #selector(cmdItalic), "Italic"),
            cmd("u", .command, #selector(cmdUnderline), "Underline"),
            cmd("k", .command, #selector(cmdLink), "Add Link"),
            cmd("8", [.command, .shift], #selector(cmdBulletList), "Bullet List"),
            cmd("7", [.command, .shift], #selector(cmdNumberedList), "Numbered List"),
            cmd("z", .command, #selector(undo(_:)), "Undo"),
            cmd("z", [.command, .shift], #selector(redo(_:)), "Redo")
        ]
    }()

    private lazy var cachedListTabKeyCommands: [UIKeyCommand] = {
        func cmd(_ input: String, _ flags: UIKeyModifierFlags, _ action: Selector, _ title: String) -> UIKeyCommand {
            let c = UIKeyCommand(input: input, modifierFlags: flags, action: action)
            c.discoverabilityTitle = title
            c.wantsPriorityOverSystemBehavior = true
            return c
        }
        return [
            cmd("\t", [], #selector(cmdIndent), "Indent"),
            cmd("\t", .shift, #selector(cmdOutdent), "Outdent")
        ]
    }()

    private var shouldInterceptTabKeyCommands: Bool {
        let ns = textStorage.string as NSString
        let lrs = WysiwygActionHandler.lineRangesCoveredBySelection(ns, selectedRange)
        if lrs.count > 1 { return true }
        return ListEditingLogic.isListLine(currentLineString())
    }

    override var keyCommands: [UIKeyCommand]? {
        guard isEditable else { return super.keyCommands }
        if shouldInterceptTabKeyCommands {
            return cachedBaseKeyCommands + cachedListTabKeyCommands
        }
        return cachedBaseKeyCommands
    }

    @objc private func cmdBold() { owningCoordinator?.handleMarkdownAction(.bold) }
    @objc private func cmdItalic() { owningCoordinator?.handleMarkdownAction(.italic) }
    @objc private func cmdUnderline() { owningCoordinator?.handleMarkdownAction(.underline) }
    @objc private func cmdLink() { owningCoordinator?.handleMarkdownAction(.link) }
    @objc private func cmdBulletList() { owningCoordinator?.handleMarkdownAction(.bulletList) }
    @objc private func cmdNumberedList() { owningCoordinator?.handleMarkdownAction(.numberedList) }
    @objc private func cmdIndent() { owningCoordinator?.handleMarkdownAction(.indent) }
    @objc private func cmdOutdent() { owningCoordinator?.handleMarkdownAction(.outdent) }
    
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(editLink) || action == #selector(removeLink) { return currentLinkRange() != nil }
        if action == #selector(undo(_:)) { return undoManager?.canUndo ?? false }
        if action == #selector(redo(_:)) { return undoManager?.canRedo ?? false }
        return super.canPerformAction(action, withSender: sender)
    }

    @objc func editLink() {
        guard let r = currentLinkRange(),
              let url = attributedText.attribute(.link, at: r.location, effectiveRange: nil) as? URL else { return }
        let alert = UIAlertController(title: "Edit Link", message: nil, preferredStyle: .alert)
        alert.addTextField { tf in
            tf.text = url.absoluteString
            tf.keyboardType = .URL
            tf.autocorrectionType = .no
            tf.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self] _ in
            guard let strongSelf = self else { return }
            var urlString = alert.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !urlString.isEmpty && !urlString.contains("://") { urlString = "https://" + urlString }
            guard !urlString.isEmpty, let newURL = URL(string: urlString), newURL.scheme != nil else { return }
            guard r.location >= 0, r.length > 0, NSMaxRange(r) <= strongSelf.textStorage.length else { return }
            WysiwygActionHandler.registerAttributeUndo(in: strongSelf, range: r)
            strongSelf.textStorage.beginEditing()
            strongSelf.textStorage.addAttribute(.link, value: newURL, range: r)
            strongSelf.textStorage.endEditing()
            strongSelf.owningCoordinator?.serializeAfterAttributeChange(in: strongSelf)
        })
        currentTopVC(from: self)?.present(alert, animated: true)
    }

    @objc func removeLink() {
        guard let r = currentLinkRange(), r.location >= 0, r.length > 0, NSMaxRange(r) <= textStorage.length else { return }
        WysiwygActionHandler.registerAttributeUndo(in: self, range: r)
        textStorage.beginEditing()
        textStorage.removeAttribute(.link, range: r)
        textStorage.removeAttribute(.underlineStyle, range: r)
        textStorage.addAttribute(.foregroundColor, value: EditorTheme.textColor, range: r)
        textStorage.endEditing()
        owningCoordinator?.serializeAfterAttributeChange(in: self)
    }

    private static var hasRegisteredMenuItems = false
    
    func registerLinkMenuItems() {
        if #available(iOS 16.0, *) {
        } else {
            guard !Self.hasRegisteredMenuItems else { return }
            Self.hasRegisteredMenuItems = true
            UIMenuController.shared.menuItems = [
                UIMenuItem(title: "Edit Link", action: #selector(editLink)),
                UIMenuItem(title: "Remove Link", action: #selector(removeLink))
            ]
        }
    }

    func currentLinkRange() -> NSRange? {
        let len = attributedText.length
        guard len > 0 else { return nil }
        let candidates: [Int]
        if selectedRange.length > 0 {
            candidates = [min(selectedRange.location, len - 1)]
        } else {
            candidates = [min(selectedRange.location, len - 1), max(0, selectedRange.location - 1)]
        }
        for idx in candidates {
            var r = NSRange(location: 0, length: 0)
            if attributedText.attribute(.link, at: idx, effectiveRange: &r) != nil { return r }
        }
        return nil
    }

    func currentLineRange() -> NSRange {
        let ns = attributedText.string as NSString
        let idx = min(selectedRange.location, ns.length)
        return ns.lineRange(for: NSRange(location: idx, length: 0))
    }
    func currentLineString() -> String {
        let ns = attributedText.string as NSString
        return ns.substring(with: currentLineRange())
    }
}

// MARK: - WYSIWYG Action Handler

class WysiwygActionHandler {
    private typealias AttributeRunSnapshot = [(range: NSRange, attrs: [NSAttributedString.Key: Any])]
    
    private static func snapshotAttributes(in storage: NSTextStorage, range: NSRange) -> AttributeRunSnapshot {
        guard storage.length > 0, range.length > 0, range.location < storage.length else { return [] }
        let safeLen = min(range.length, storage.length - range.location)
        let safe = NSRange(location: range.location, length: safeLen)
        var runs: AttributeRunSnapshot = []
        storage.enumerateAttributes(in: safe, options: []) { attrs, r, _ in
            if r.length > 0 { runs.append((r, attrs)) }
        }
        return runs
    }
    
    private static func unionRange(of snapshot: AttributeRunSnapshot) -> NSRange {
        guard let first = snapshot.first?.range else { return NSRange(location: 0, length: 0) }
        var minLoc = first.location
        var maxEnd = first.location + first.length
        for run in snapshot.dropFirst() {
            minLoc = min(minLoc, run.range.location)
            maxEnd = max(maxEnd, run.range.location + run.range.length)
        }
        return NSRange(location: minLoc, length: max(0, maxEnd - minLoc))
    }
    
    private static func applySnapshot(
        _ snapshot: AttributeRunSnapshot,
        to textView: UITextView,
        restoringSelection selection: NSRange
    ) {
        let storage = textView.textStorage
        let current = snapshot.isEmpty ? [] : snapshotAttributes(in: storage, range: unionRange(of: snapshot))
        if let um = textView.undoManager {
            um.registerUndo(withTarget: textView) { tv in
                applySnapshot(current, to: tv, restoringSelection: selection)
            }
        }
        
        storage.beginEditing()
        for (r, attrs) in snapshot {
            let maxLen = storage.length
            guard r.location < maxLen else { continue }
            let safeLen = min(r.length, maxLen - r.location)
            guard safeLen > 0 else { continue }
            let safeRange = NSRange(location: r.location, length: safeLen)
            // Preserve live hydrated photo attachments and their bounds/metadata so formatting undo
            // never reverts a hydrated photo back to an unhydrated placeholder.
            var livePhotos: [(range: NSRange, attachment: Any?, photoMeta: Any)] = []
            storage.enumerateAttribute(.inkSlateNotePhoto, in: safeRange, options: []) { value, pr, _ in
                guard let value, pr.length > 0 else { return }
                let liveAtt = storage.attribute(.attachment, at: pr.location, effectiveRange: nil)
                livePhotos.append((pr, liveAtt, value))
            }
            storage.setAttributes(attrs, range: safeRange)
            for live in livePhotos {
                storage.addAttribute(.inkSlateNotePhoto, value: live.photoMeta, range: live.range)
                if let att = live.attachment {
                    storage.addAttribute(.attachment, value: att, range: live.range)
                }
            }
        }
        storage.endEditing()
        let len = storage.length
        let loc = min(max(0, selection.location), len)
        let clampedLen = min(max(0, selection.length), len - loc)
        textView.selectedRange = NSRange(location: loc, length: clampedLen)
    }
    
    static func registerAttributeUndo(in tv: UITextView, range: NSRange) {
        let before = snapshotAttributes(in: tv.textStorage, range: range)
        if let um = tv.undoManager, !before.isEmpty {
            let sel = tv.selectedRange
            um.registerUndo(withTarget: tv) { textView in
                applySnapshot(before, to: textView, restoringSelection: sel)
            }
        }
    }

    // MARK: Undo-aware text replacement
    // Direct NSTextStorage edits are invisible to UITextView's undo manager, so list toggles, indent,
    // and Return-on-empty-item/Backspace-at-marker could not be undone (and undo of earlier
    // typing then applied to shifted text). These helpers perform the same edit and register the inverse.

    static func replaceRegisteringUndo(in tv: UITextView, range: NSRange, with string: String) {
        let storage = tv.textStorage
        guard range.location >= 0, NSMaxRange(range) <= storage.length else { return }
        let old = storage.attributedSubstring(from: range)
        let selectionBefore = tv.selectedRange
        storage.beginEditing()
        storage.replaceCharacters(in: range, with: string)
        storage.endEditing()
        let newRange = NSRange(location: range.location, length: (string as NSString).length)
        tv.undoManager?.registerUndo(withTarget: tv) { tv in
            restoreRegisteringUndo(in: tv, range: newRange, with: old, selection: selectionBefore)
        }
    }

    static func replaceRegisteringUndo(in tv: UITextView, range: NSRange, with attributed: NSAttributedString) {
        let storage = tv.textStorage
        guard range.location >= 0, NSMaxRange(range) <= storage.length else { return }
        let old = storage.attributedSubstring(from: range)
        let selectionBefore = tv.selectedRange
        storage.beginEditing()
        storage.replaceCharacters(in: range, with: attributed)
        storage.endEditing()
        let newRange = NSRange(location: range.location, length: attributed.length)
        tv.undoManager?.registerUndo(withTarget: tv) { tv in
            restoreRegisteringUndo(in: tv, range: newRange, with: old, selection: selectionBefore)
        }
    }

    private static func restoreRegisteringUndo(
        in tv: UITextView, range: NSRange, with attributed: NSAttributedString, selection: NSRange
    ) {
        let storage = tv.textStorage
        guard range.location >= 0, NSMaxRange(range) <= storage.length else { return }
        let current = storage.attributedSubstring(from: range)
        let selectionNow = tv.selectedRange
        storage.beginEditing()
        storage.replaceCharacters(in: range, with: attributed)
        storage.endEditing()
        let restoredRange = NSRange(location: range.location, length: attributed.length)
        // Registering while undoing records the redo; while redoing, it records the undo again.
        tv.undoManager?.registerUndo(withTarget: tv) { tv in
            restoreRegisteringUndo(in: tv, range: restoredRange, with: current, selection: selectionNow)
        }
        let len = storage.length
        let loc = min(max(0, selection.location), len)
        tv.selectedRange = NSRange(location: loc, length: min(selection.length, len - loc))
    }

    static func handleReturn(in textView: EditorTextView) -> Bool {
        let caret = textView.selectedRange
        guard caret.length == 0 else { return false }
        let lineR = textView.currentLineRange()
        let ns = textView.attributedText.string as NSString
        guard caret.location <= ns.length else { return false }
        let line = ns.substring(with: lineR)
        let lineIndex = ns.substring(to: min(lineR.location, ns.length)).filter { $0 == "\n" }.count
        let docLines = ns.components(separatedBy: "\n")

        let outcome = ListEditingLogic.returnOutcome(
            line: line,
            caretInLine: caret.location - lineR.location,
            lineIndex: lineIndex,
            docLines: docLines
        )
        let contentLength = line.hasSuffix("\n") ? lineR.length - 1 : lineR.length
        switch outcome {
        case .defaultBehavior:
            return false
        case .insert(let text):
            textView.insertText(text)
            return true
        case .clearMarker:
            // Remove only the list marker; keep the line break so following paragraphs don't move up.
            replaceRegisteringUndo(in: textView, range: NSRange(location: lineR.location, length: contentLength), with: "")
            textView.selectedRange = NSRange(location: lineR.location, length: 0)
            return true
        case .replaceLine(let outdented):
            // Empty indented list item: outdent by one level instead of clearing the whole list.
            var attrs = textView.typingAttributes
            if attrs[.font] == nil { attrs[.font] = EditorTheme.baseFont }
            if attrs[.foregroundColor] == nil { attrs[.foregroundColor] = EditorTheme.textColor }
            attrs[.attachment] = nil
            attrs[.inkSlateNotePhoto] = nil
            attrs[.link] = nil
            let styled = NSAttributedString(string: outdented, attributes: attrs)
            replaceRegisteringUndo(
                in: textView,
                range: NSRange(location: lineR.location, length: contentLength),
                with: styled
            )
            let newLoc = min(lineR.location + styled.length, textView.textStorage.length)
            textView.selectedRange = NSRange(location: newLoc, length: 0)
            return true
        }
    }
    
    static func apply(_ action: MarkdownAction, to textView: UITextView, coordinator coord: MarkdownEditor.Coordinator) {
        let range = textView.selectedRange
        let hasSelection = range.length > 0

        if action == .bulletList || action == .numberedList {
            applyListAction(action, tv: textView)
            return
        }

        if action == .indent || action == .outdent {
            applyIndentAction(action, tv: textView)
            return
        }

        if action == .header1 || action == .header2 || action == .header3 {
            applyHeader(action, tv: textView)
            return
        }

        if hasSelection {
            let ns = textView.textStorage.string as NSString
            let affectedRange: NSRange = {
                switch action {
                case .removeFormat:
                    return ns.paragraphRange(for: range)
                case .alignLeft, .alignCenter, .alignRight:
                    return ns.paragraphRange(for: range)
                default:
                    return range
                }
            }()
            let before = snapshotAttributes(in: textView.textStorage, range: affectedRange)
            if let um = textView.undoManager, !before.isEmpty {
                let sel = range
                um.registerUndo(withTarget: textView) { tv in
                    applySnapshot(before, to: tv, restoringSelection: sel)
                }
            }
            
            let storage = textView.textStorage
            storage.beginEditing()
            switch action {
            case .bold: toggleFontTraitWordStyle(.traitBold, in: storage, range: range)
            case .italic: toggleFontTraitWordStyle(.traitItalic, in: storage, range: range)
            case .underline: toggleKeyWordStyle(.underlineStyle, value: NSUnderlineStyle.single.rawValue, in: storage, range: range, isSet: { ($0 as? Int) == NSUnderlineStyle.single.rawValue })
            case .strikethrough: toggleKeyWordStyle(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, in: storage, range: range, isSet: { ($0 as? Int) == NSUnderlineStyle.single.rawValue })
            case .removeFormat:
                removeAllFormatting(in: storage, range: range)
                coord.typingModes.removeAll()
            case .alignLeft, .alignCenter, .alignRight:
                let a: NSTextAlignment = (action == .alignLeft) ? .left : (action == .alignCenter ? .center : .right)
                setTextAlignmentForAllLinesCovered(storage: storage, fullSelectedRange: range, alignment: a)
            default: break
            }
            storage.endEditing()
            textView.selectedRange = range
            
            let caretLocation = range.location + range.length
            let len = textView.attributedText.length
            let idx = max(0, min(max(0, caretLocation - 1), max(0, len - 1)))
            let caretAttrs = len > 0 ? textView.attributedText.attributes(at: idx, effectiveRange: nil) : textView.typingAttributes
            coord.setTypingModesFromAttributes(caretAttrs, in: textView)
        } else {
            switch action {
            case .bold, .italic, .underline, .strikethrough:
                let shouldEnable = !coord.typingModes.contains(action)
                coord.setTypingMode(action, enabled: shouldEnable, in: textView)
            case .alignLeft: applyAlignmentToCurrentLine(.left, tv: textView)
            case .alignCenter: applyAlignmentToCurrentLine(.center, tv: textView)
            case .alignRight: applyAlignmentToCurrentLine(.right, tv: textView)
            default: break
            }
        }
    }
    
    private static func applyAlignmentToCurrentLine(_ alignment: NSTextAlignment, tv: UITextView) {
        let storage = tv.textStorage
        let ns = storage.string as NSString
        let rawLineR = (tv as? EditorTextView)?.currentLineRange() ?? tv.selectedRange
        let clampedLoc = min(max(0, rawLineR.location), ns.length)
        let clampedLen = min(max(0, rawLineR.length), ns.length - clampedLoc)
        let para = ns.paragraphRange(for: NSRange(location: clampedLoc, length: clampedLen))
        if para.length > 0, para.location < storage.length {
            let before = snapshotAttributes(in: storage, range: para)
            if let um = tv.undoManager, !before.isEmpty {
                let sel = tv.selectedRange
                um.registerUndo(withTarget: tv) { textView in
                    applySnapshot(before, to: textView, restoringSelection: sel)
                }
            }
            storage.beginEditing()
            setTextAlignment(alignment, in: storage, range: para)
            storage.endEditing()
        }
        setCaretAlignment(alignment, in: tv)
    }
    
    // MARK: - Multiline selection (Word: apply to every selected line)
    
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
    
    private static func indentOrOutdentLineString(
        _ line: String, outdent: Bool, allDocumentLines: [String], lineIndex: Int
    ) -> String {
        ListEditingLogic.indentOrOutdent(
            line,
            outdent: outdent,
            allDocumentLines: allDocumentLines,
            lineIndex: lineIndex
        )
    }
    
    private static func setTextAlignmentForAllLinesCovered(
        m: NSMutableAttributedString, fullSelectedRange: NSRange, alignment: NSTextAlignment
    ) {
        guard m.length > 0 else { return }
        let ns = m.string as NSString
        let lrs = lineRangesCoveredBySelection(ns, fullSelectedRange)
        var seen = Set<String>()
        for lr in lrs {
            let loc = min(lr.location, max(0, m.length - 1))
            let pr = ns.paragraphRange(for: NSRange(location: loc, length: 0))
            let key = "\(pr.location)|\(pr.length)"
            if seen.insert(key).inserted {
                setTextAlignment(alignment, in: m, range: pr)
            }
        }
    }
    
    private static func setTextAlignmentForAllLinesCovered(
        storage: NSTextStorage, fullSelectedRange: NSRange, alignment: NSTextAlignment
    ) {
        guard storage.length > 0 else { return }
        let ns = storage.string as NSString
        let lrs = lineRangesCoveredBySelection(ns, fullSelectedRange)
        var seen = Set<String>()
        for lr in lrs {
            let loc = min(lr.location, max(0, storage.length - 1))
            let pr = ns.paragraphRange(for: NSRange(location: loc, length: 0))
            let key = "\(pr.location)|\(pr.length)"
            if seen.insert(key).inserted {
                setTextAlignment(alignment, in: storage, range: pr)
            }
        }
    }

    // MARK: Headers (Word-style: same heading again reverts the line to body text)
    
    private static func headerSpec(_ action: MarkdownAction) -> (size: CGFloat, weight: UIFont.Weight) {
        let base = EditorTheme.baseFont.pointSize
        switch action {
        case .header1: return (round(base * 1.55), .bold)
        case .header2: return (round(base * 1.30), .semibold)
        case .header3: return (round(base * 1.12), .semibold)
        default: return (base, .regular)
        }
    }
    
    private static let headerLineSpacing: CGFloat = 6
    private static let headerParagraphBefore: CGFloat = 8
    private static let headerParagraphAfter: CGFloat = 8
    
    private static func isSameHeadingLine(
        m: NSAttributedString,
        lineR: NSRange,
        as action: MarkdownAction
    ) -> Bool {
        guard lineR.length > 0, lineR.location + lineR.length <= m.length else { return false }
        let s = headerSpec(action)
        guard let font = m.attribute(.font, at: lineR.location, effectiveRange: nil) as? UIFont,
              abs(font.pointSize - s.size) < 0.85
        else { return false }
        guard let p = m.attribute(.paragraphStyle, at: lineR.location, effectiveRange: nil) as? NSParagraphStyle,
              p.paragraphSpacingBefore >= 2, p.lineSpacing > 0
        else { return false }
        return true
    }
    
    fileprivate static func bodyParagraphStyle(preservingAlignment align: NSTextAlignment = .natural) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 0
        style.paragraphSpacingBefore = 0
        style.paragraphSpacing = 0
        style.alignment = align
        return style
    }

    // MARK: Headers (implementation)

    private static func applyHeader(_ action: MarkdownAction, tv: UITextView) {
        let spec = headerSpec(action)
        let sel = tv.selectedRange
        let storage = tv.textStorage
        let full = storage.string as NSString
        let lrs = lineRangesCoveredBySelection(full, sel)
        guard !lrs.isEmpty else { return }

        let nonEmptyLines = lrs.filter { $0.length > 0 && $0.location < storage.length }

        // Empty document or trailing newline with no characters on the line: toggle typingAttributes only.
        guard storage.length > 0, !nonEmptyLines.isEmpty else {
            var attrs = tv.typingAttributes
            let existingFont = attrs[.font] as? UIFont
            let existingStyle = attrs[.paragraphStyle] as? NSParagraphStyle
            let alreadySameHeading = existingFont.map { abs($0.pointSize - spec.size) < 0.85 } == true
                && (existingStyle?.paragraphSpacingBefore ?? 0) >= 2
            if alreadySameHeading {
                let align = existingStyle?.alignment ?? .natural
                attrs[.font] = EditorTheme.baseFont
                attrs[.paragraphStyle] = bodyParagraphStyle(preservingAlignment: align)
            } else {
                attrs[.font] = UIFont.systemFont(ofSize: spec.size, weight: spec.weight)
                let style = (existingStyle?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                style.lineSpacing = headerLineSpacing
                style.paragraphSpacingBefore = headerParagraphBefore
                style.paragraphSpacing = headerParagraphAfter
                attrs[.paragraphStyle] = style
            }
            tv.typingAttributes = attrs
            return
        }

        if let br = blockRangeForLineRanges(nonEmptyLines), br.length > 0 {
            registerAttributeUndo(in: tv, range: br)
        }

        let turnToBody = nonEmptyLines.allSatisfy { isSameHeadingLine(m: storage, lineR: $0, as: action) }
        let headingFont = UIFont.systemFont(ofSize: spec.size, weight: spec.weight)

        storage.beginEditing()
        for lr in nonEmptyLines {
            guard lr.length > 0, lr.location < storage.length else { continue }
            let safeRange = NSRange(location: lr.location, length: min(lr.length, storage.length - lr.location))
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
                // Only update .font and .paragraphStyle so per-run links, photos, colors, and inline styles survive.
                storage.addAttributes([
                    .font: headingFont,
                    .paragraphStyle: style
                ], range: safeRange)
            }
            storage.enumerateAttributes(in: safeRange, options: []) { attrs, runRange, _ in
                if attrs[.foregroundColor] == nil, attrs[.link] == nil {
                    storage.addAttribute(.foregroundColor, value: EditorTheme.textColor, range: runRange)
                }
            }
        }
        storage.endEditing()

        var ta = tv.typingAttributes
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
        tv.typingAttributes = ta

        if lrs.count > 1 || sel.length > 0 {
            if let br = blockRangeForLineRanges(lrs), br.location + br.length <= storage.length {
                tv.selectedRange = NSRange(location: br.location, length: br.length)
            } else {
                let clampedLoc = min(sel.location, storage.length)
                let clampedLen = min(sel.length, storage.length - clampedLoc)
                tv.selectedRange = NSRange(location: clampedLoc, length: clampedLen)
            }
        } else {
            // Preserve the caret position on single-line heading toggle instead of jumping to line start.
            let clampedLoc = min(max(0, sel.location), storage.length)
            tv.selectedRange = NSRange(location: clampedLoc, length: 0)
        }
    }

    // MARK: Lists (Word-style: same control swaps list type or toggles; never stack markers)
    
    static func listMarkerPrefixUTF16Length(_ line: String) -> Int? {
        ListEditingLogic.listMarkerPrefixUTF16Length(line)
    }
    
    static func leadingSpacePrefix(_ line: String) -> String {
        WordListLineKind.leadingPrefix(line)
    }
    
    static func removeListMarkerForToggle(_ line: String, bullet: Bool) -> String {
        ListEditingLogic.removingListMarker(from: line, bullet: bullet)
    }
    
    static func addListMarkerToPlainLine(_ line: String, numbered: Bool) -> String {
        let indent = leadingSpacePrefix(line)
        let level = WordListLineKind.listLevel(leading: indent)
        let indLen = indent.count
        let rest = indLen > 0 ? String(line.dropFirst(indLen)) : line
        let marker: String
        if numbered {
            marker = level == 0 ? "1. " : (level == 1 ? "a) " : "1) ")
        } else {
            marker = WordListLineKind.bulletMark(forLevel: level)
        }
        if rest.isEmpty { return indent + marker }
        return indent + marker + rest
    }
    
    static func convertNumberedLineToBulletLine(_ line: String) -> String {
        let indent = leadingSpacePrefix(line)
        let level = WordListLineKind.listLevel(leading: indent)
        let indLen = indent.count
        let after = indLen > 0 ? String(line.dropFirst(indLen)) : line
        let a = after as NSString
        for p in ["^\\d+\\. ", "^\\d+\\) ", "^[a-z]\\) "] {
            let m = a.range(of: p, options: .regularExpression)
            if m.location != NSNotFound {
                return indent + WordListLineKind.bulletMark(forLevel: level) + a.substring(from: m.location + m.length)
            }
        }
        return line
    }
    
    static func convertBulletLineToNumberedLine(_ line: String) -> String {
        let indent = leadingSpacePrefix(line)
        let level = WordListLineKind.listLevel(leading: indent)
        let indLen = indent.count
        let rest = indLen > 0 ? String(line.dropFirst(indLen)) : line
        if let b = rest.range(of: "^[•◦▪] ", options: .regularExpression) {
            let marker = level == 0 ? "1. " : (level == 1 ? "a) " : "1) ")
            return indent + marker + String(rest[b.upperBound...])
        }
        return line
    }
    
    static func newCursorInLineAfterListEdit(
        oldLine: String,
        newLine: String,
        cursorInLine: Int,
        pOld: Int,
        pNew: Int
    ) -> Int {
        ListEditingLogic.newCursorInLineAfterListEdit(
            oldLine: oldLine,
            newLine: newLine,
            cursorInLine: cursorInLine,
            pOld: pOld,
            pNew: pNew
        )
    }

    /// Computes per-line prefix edits (without touching trailing newlines or line bodies) and applies
    /// them in reverse order with Undo support so inline formatting and photos are preserved.
    private static func applyLinePrefixEdits(
        in tv: UITextView,
        lineRanges lrs: [NSRange],
        oldLines: [String],
        newLines: [String]
    ) -> (changed: Bool, totalDelta: Int) {
        let storage = tv.textStorage
        var edits: [(range: NSRange, text: String)] = []
        var totalDelta = 0
        for (lr, pair) in zip(lrs, zip(oldLines, newLines)) {
            let (oldLine, newLine) = pair
            if newLine == oldLine { continue }
            let o = Array(oldLine.utf16)
            let n = Array(newLine.utf16)
            var suffix = 0
            while suffix < min(o.count, n.count), o[o.count - 1 - suffix] == n[n.count - 1 - suffix] {
                suffix += 1
            }
            let oldHeadLen = o.count - suffix
            let newHead = String(decoding: n[0..<(n.count - suffix)], as: UTF16.self)
            edits.append((NSRange(location: lr.location, length: oldHeadLen), newHead))
            totalDelta += n.count - o.count
        }
        guard !edits.isEmpty else { return (false, 0) }

        storage.beginEditing()
        for edit in edits.reversed() where NSMaxRange(edit.range) <= storage.length {
            if edit.text.isEmpty {
                replaceRegisteringUndo(in: tv, range: edit.range, with: "")
            } else {
                var prefixAttrs: [NSAttributedString.Key: Any] = [
                    .font: EditorTheme.baseFont,
                    .foregroundColor: EditorTheme.textColor
                ]
                let sampleAttrs: [NSAttributedString.Key: Any]
                if edit.range.location < storage.length {
                    sampleAttrs = storage.attributes(at: edit.range.location, effectiveRange: nil)
                } else {
                    sampleAttrs = tv.typingAttributes
                }
                if let font = sampleAttrs[.font] as? UIFont { prefixAttrs[.font] = font }
                if let ps = sampleAttrs[.paragraphStyle] as? NSParagraphStyle { prefixAttrs[.paragraphStyle] = ps }
                if sampleAttrs[.link] == nil, let color = sampleAttrs[.foregroundColor] as? UIColor {
                    prefixAttrs[.foregroundColor] = color
                }
                let attrPrefix = NSAttributedString(string: edit.text, attributes: prefixAttrs)
                replaceRegisteringUndo(in: tv, range: edit.range, with: attrPrefix)
            }
        }
        storage.endEditing()
        return (true, totalDelta)
    }

    private static func applyListAction(_ action: MarkdownAction, tv: UITextView) {
        let range = tv.selectedRange
        let storage = tv.textStorage
        let full = storage.string as NSString
        let lrs = lineRangesCoveredBySelection(full, range)
        guard !lrs.isEmpty else { return }

        let rawLines = stringLinesFromBlock(full, lrs)
        var newLines = rawLines.map { transformListLine($0, action: action) }

        if lrs.count > 1, action == .numberedList, let br = blockRangeForLineRanges(lrs) {
            let docLines = full.components(separatedBy: "\n")
            let startLineIdx = full.substring(to: min(br.location, full.length)).filter { $0 == "\n" }.count
            var nextNumberByIndent: [String: Int] = [
                "": WordListLineKind.nextTopLevelDecimal(before: startLineIdx, lines: docLines)
            ]
            func renumberDecimalLineIfNeeded(_ line: String) -> String {
                let indent = leadingSpacePrefix(line)
                let afterIndent = String(line.dropFirst(indent.count))
                let nsAfter = afterIndent as NSString
                let decRange = nsAfter.range(of: #"^\d+\. "#, options: .regularExpression)
                guard decRange.location != NSNotFound else { return line }
                let current = nextNumberByIndent[indent] ?? 1
                nextNumberByIndent[indent] = current + 1
                let rest = nsAfter.substring(from: decRange.location + decRange.length)
                return indent + "\(current). " + rest
            }
            newLines = newLines.map(renumberDecimalLineIfNeeded)
        }

        let result = applyLinePrefixEdits(in: tv, lineRanges: lrs, oldLines: rawLines, newLines: newLines)
        guard result.changed else { return }

        if lrs.count > 1, let last = lrs.last {
            let lastRaw = full.substring(with: last)
            let lastEnd = NSMaxRange(last) - (lastRaw.hasSuffix("\n") ? 1 : 0)
            let start = lrs[0].location
            let len = storage.length
            let selLoc = min(start, len)
            let selLen = min(max(0, lastEnd + result.totalDelta - start), len - selLoc)
            tv.selectedRange = NSRange(location: selLoc, length: selLen)
            return
        }

        let lineRange = lrs[0]
        let raw = full.substring(with: lineRange) as String
        let hadTrailingNewline = raw.hasSuffix("\n")
        let line = rawLines[0]
        let newCore = newLines[0]
        var cursorInLine = max(0, range.location - lineRange.location)
        cursorInLine = min(cursorInLine, (line as NSString).length)
        if hadTrailingNewline, range.location >= lineRange.location + (line as NSString).length {
            cursorInLine = (line as NSString).length
        }
        let pOld = listMarkerPrefixUTF16Length(line) ?? 0
        let pNew = listMarkerPrefixUTF16Length(newCore) ?? 0
        let newCursorInLine = newCursorInLineAfterListEdit(
            oldLine: line, newLine: newCore, cursorInLine: cursorInLine, pOld: pOld, pNew: pNew
        )
        let nCore = (newCore as NSString).length
        let clamped = min(max(0, newCursorInLine), nCore)
        tv.selectedRange = NSRange(location: min(lineRange.location + clamped, storage.length), length: 0)
    }

    // MARK: Indent/Outdent (Word-style: work on any line, not only lists; 4 spaces = one level)

    private static func applyIndentAction(_ action: MarkdownAction, tv: UITextView) {
        let range = tv.selectedRange
        let storage = tv.textStorage
        let full = storage.string as NSString
        let lrs = lineRangesCoveredBySelection(full, range)
        guard !lrs.isEmpty else { return }
        let outdent = (action == .outdent)
        let docLines = full.components(separatedBy: "\n")

        let rawLines = stringLinesFromBlock(full, lrs)
        let startIdx = full.substring(to: min(lrs[0].location, full.length)).filter { $0 == "\n" }.count
        let newLines = rawLines.enumerated().map { (i, line) in
            indentOrOutdentLineString(
                line, outdent: outdent, allDocumentLines: docLines, lineIndex: startIdx + i
            )
        }

        let result = applyLinePrefixEdits(in: tv, lineRanges: lrs, oldLines: rawLines, newLines: newLines)
        guard result.changed else { return }

        if lrs.count > 1, let last = lrs.last {
            let lastRaw = full.substring(with: last)
            let lastEnd = NSMaxRange(last) - (lastRaw.hasSuffix("\n") ? 1 : 0)
            let start = lrs[0].location
            let len = storage.length
            let selLoc = min(start, len)
            let selLen = min(max(0, lastEnd + result.totalDelta - start), len - selLoc)
            tv.selectedRange = NSRange(location: selLoc, length: selLen)
            return
        }

        let lineRange = lrs[0]
        let newLoc = min(max(lineRange.location, range.location + result.totalDelta), storage.length)
        tv.selectedRange = NSRange(location: newLoc, length: 0)
    }

    // MARK: Alignment

    private static func setTextAlignment(_ alignment: NSTextAlignment, in m: NSMutableAttributedString, range: NSRange) {
        guard m.length > 0 else { return }
        let ns = m.string as NSString
        let loc = min(max(0, range.location), ns.length)
        let len = min(max(0, range.length), ns.length - loc)
        let paraRange = ns.paragraphRange(for: NSRange(location: loc, length: len))
        guard paraRange.length > 0, paraRange.location < m.length else { return }
        
        let existingStyle = m.attribute(.paragraphStyle, at: paraRange.location, effectiveRange: nil) as? NSParagraphStyle
        let style = (existingStyle?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.alignment = alignment
        m.addAttribute(.paragraphStyle, value: style, range: paraRange)
    }

    private static func setTextAlignment(_ alignment: NSTextAlignment, in storage: NSTextStorage, range: NSRange) {
        guard storage.length > 0 else { return }
        let ns = storage.string as NSString
        let loc = min(max(0, range.location), ns.length)
        let len = min(max(0, range.length), ns.length - loc)
        let paraRange = ns.paragraphRange(for: NSRange(location: loc, length: len))
        guard paraRange.length > 0, paraRange.location < storage.length else { return }
        
        let existingStyle = storage.attribute(.paragraphStyle, at: paraRange.location, effectiveRange: nil) as? NSParagraphStyle
        let style = (existingStyle?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.alignment = alignment
        storage.addAttribute(.paragraphStyle, value: style, range: paraRange)
    }
    
    private static func setCaretAlignment(_ alignment: NSTextAlignment, in tv: UITextView) {
        var attrs = tv.typingAttributes
        let existingStyle = attrs[.paragraphStyle] as? NSParagraphStyle
        let style = (existingStyle?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.alignment = alignment
        attrs[.paragraphStyle] = style
        tv.typingAttributes = attrs
    }

    // MARK: Font traits (Word: whole selection is bold or not; not per-run flips on mixed)

    private static func allRunsInRangeHaveFontTrait(
        _ m: NSAttributedString, range: NSRange, trait: UIFontDescriptor.SymbolicTraits
    ) -> Bool {
        var all = true
        var saw = false
        m.enumerateAttribute(.font, in: range, options: []) { f, r, _ in
            if r.length == 0 { return }
            saw = true
            let uif = (f as? UIFont) ?? EditorTheme.baseFont
            if !uif.fontDescriptor.symbolicTraits.contains(trait) { all = false }
        }
        return saw && all
    }

    private static func toggleFontTraitWordStyle(
        _ trait: UIFontDescriptor.SymbolicTraits, in m: NSMutableAttributedString, range: NSRange
    ) {
        let allHave = allRunsInRangeHaveFontTrait(m, range: range, trait: trait)
        let enable = !allHave
        m.enumerateAttribute(.font, in: range, options: []) { f, r, _ in
            if r.length == 0 { return }
            let base = (f as? UIFont) ?? EditorTheme.baseFont
            var t = base.fontDescriptor.symbolicTraits
            if enable { t.insert(trait) } else { t.remove(trait) }
            let newFont: UIFont
            if let descriptor = base.fontDescriptor.withSymbolicTraits(t) {
                newFont = UIFont(descriptor: descriptor, size: base.pointSize)
            } else {
                newFont = base
            }
            m.addAttribute(.font, value: newFont, range: r)
        }
    }
    
    private static func toggleFontTraitWordStyle(
        _ trait: UIFontDescriptor.SymbolicTraits,
        in storage: NSTextStorage,
        range: NSRange
    ) {
        let allHave = allRunsInRangeHaveFontTrait(storage, range: range, trait: trait)
        let enable = !allHave
        storage.enumerateAttribute(.font, in: range, options: []) { f, r, _ in
            if r.length == 0 { return }
            let base = (f as? UIFont) ?? EditorTheme.baseFont
            var t = base.fontDescriptor.symbolicTraits
            if enable { t.insert(trait) } else { t.remove(trait) }
            let newFont: UIFont
            if let descriptor = base.fontDescriptor.withSymbolicTraits(t) {
                newFont = UIFont(descriptor: descriptor, size: base.pointSize)
            } else {
                newFont = base
            }
            storage.addAttribute(.font, value: newFont, range: r)
        }
    }

    private static func toggleKeyWordStyle(
        _ key: NSAttributedString.Key,
        value: Int,
        in m: NSMutableAttributedString,
        range: NSRange,
        isSet: (Any?) -> Bool
    ) {
        var all = true
        m.enumerateAttribute(key, in: range, options: []) { existing, r, _ in
            if r.length == 0 { return }
            if !isSet(existing) { all = false }
        }
        if all { m.removeAttribute(key, range: range) } else { m.addAttribute(key, value: value, range: range) }
    }
    
    private static func toggleKeyWordStyle(
        _ key: NSAttributedString.Key,
        value: Int,
        in storage: NSTextStorage,
        range: NSRange,
        isSet: (Any?) -> Bool
    ) {
        var all = true
        storage.enumerateAttribute(key, in: range, options: []) { existing, r, _ in
            if r.length == 0 { return }
            if !isSet(existing) { all = false }
        }
        if all {
            storage.removeAttribute(key, range: range)
        } else {
            storage.addAttribute(key, value: value, range: range)
        }
    }


    /// "Clear formatting" must not strip inline photos (attachment + photo ref) or links;
    /// removing those attributes would silently delete the photo from the note.
    private static func attributesToPreserveWhenClearing(
        in text: NSAttributedString, range: NSRange
    ) -> [(range: NSRange, attrs: [NSAttributedString.Key: Any])] {
        guard text.length > 0, range.length > 0, range.location < text.length else { return [] }
        let safe = NSRange(location: range.location, length: min(range.length, text.length - range.location))
        let keys: [NSAttributedString.Key] = [.attachment, .inkSlateNotePhoto, .link]
        var runs: [(range: NSRange, attrs: [NSAttributedString.Key: Any])] = []
        text.enumerateAttributes(in: safe, options: []) { attrs, r, _ in
            var kept: [NSAttributedString.Key: Any] = [:]
            for key in keys { if let value = attrs[key] { kept[key] = value } }
            if !kept.isEmpty { runs.append((r, kept)) }
        }
        return runs
    }

    private static func removeAllFormatting(in m: NSMutableAttributedString, range: NSRange) {
        let ns = m.string as NSString
        let paraRange = ns.paragraphRange(for: range)
        let preserved = attributesToPreserveWhenClearing(in: m, range: paraRange)
        
        m.setAttributes([
            .font: EditorTheme.baseFont,
            .foregroundColor: EditorTheme.textColor
        ], range: paraRange)
        
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 0
        style.paragraphSpacingBefore = 0
        style.paragraphSpacing = 0
        style.alignment = .natural
        m.addAttribute(.paragraphStyle, value: style, range: paraRange)
        for run in preserved { m.addAttributes(run.attrs, range: run.range) }
    }
    
    private static func removeAllFormatting(in storage: NSTextStorage, range: NSRange) {
        let ns = storage.string as NSString
        let paraRange = ns.paragraphRange(for: range)
        let preserved = attributesToPreserveWhenClearing(in: storage, range: paraRange)
        
        storage.setAttributes([
            .font: EditorTheme.baseFont,
            .foregroundColor: EditorTheme.textColor
        ], range: paraRange)
        
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 0
        style.paragraphSpacingBefore = 0
        style.paragraphSpacing = 0
        style.alignment = .natural
        storage.addAttribute(.paragraphStyle, value: style, range: paraRange)
        for run in preserved { storage.addAttributes(run.attrs, range: run.range) }
    }

}

#endif

// MARK: - SwiftUI Toolbar (Cleaner Layout)

struct MarkdownToolbarView: View {
    var coordinator: (any MarkdownEditorCoordinating)?
    @State private var alignmentMenuIcon = "text.alignleft"
    @State private var headingMenuTitle = "H"

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    toolbarButton("B", .bold, label: "Bold", hint: "Toggles bold on the selection or next typing")
                    toolbarButton("I", .italic, label: "Italic", hint: "Toggles italic on the selection or next typing")
                    toolbarButton("U", .underline, label: "Underline", hint: "Toggles underline on the selection or next typing")
                    toolbarButton("S", .strikethrough, label: "Strikethrough", hint: "Toggles strikethrough on the selection or next typing")
                    toolbarButton("⦸", .removeFormat, label: "Remove formatting", hint: "Clears character styles in the selection")
                }
                
                Rectangle()
                    .fill(DesignSystem.Colors.border)
                    .frame(width: 1, height: 24)
                
                Menu {
                    Button {
                        coordinator?.handleMarkdownAction(.header1)
                    } label: {
                        Label("Header 1", systemImage: coordinator?.toolbarHeadingLevel() == 1 ? "checkmark.circle.fill" : "circle")
                    }
                    Button {
                        coordinator?.handleMarkdownAction(.header2)
                    } label: {
                        Label("Header 2", systemImage: coordinator?.toolbarHeadingLevel() == 2 ? "checkmark.circle.fill" : "circle")
                    }
                    Button {
                        coordinator?.handleMarkdownAction(.header3)
                    } label: {
                        Label("Header 3", systemImage: coordinator?.toolbarHeadingLevel() == 3 ? "checkmark.circle.fill" : "circle")
                    }
                } label: {
                    Text(headingMenuTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 32, height: 32)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .background(DesignSystem.Colors.backgroundTertiary)
                        .cornerRadius(DesignSystem.CornerRadius.sm)
                }
                .accessibilityLabel("Headings")
                .accessibilityHint("Choose heading level for the current line")
                
                Rectangle()
                    .fill(DesignSystem.Colors.border)
                    .frame(width: 1, height: 24)
                
                HStack(spacing: 6) {
                    toolbarButton("•", .bulletList, label: "Bullet list", hint: "Starts or continues a bullet list")
                    toolbarButton("1.", .numberedList, label: "Numbered list", hint: "Starts or continues a numbered list")
                    toolbarButton("→", .indent, label: "Indent", hint: "Indents the current list item")
                    toolbarButton("←", .outdent, label: "Outdent", hint: "Outdents the current list item")
                }
                
                Rectangle()
                    .fill(DesignSystem.Colors.border)
                    .frame(width: 1, height: 24)
                
                Menu {
                    Button(action: { coordinator?.handleMarkdownAction(.alignLeft) }) {
                        Label("Align Left", systemImage: "text.alignleft")
                    }
                    Button(action: { coordinator?.handleMarkdownAction(.alignCenter) }) {
                        Label("Align Center", systemImage: "text.aligncenter")
                    }
                    Button(action: { coordinator?.handleMarkdownAction(.alignRight) }) {
                        Label("Align Right", systemImage: "text.alignright")
                    }
                } label: {
                    Image(systemName: alignmentMenuIcon)
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 32, height: 32)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .background(DesignSystem.Colors.backgroundTertiary)
                        .cornerRadius(DesignSystem.CornerRadius.sm)
                }
                .accessibilityLabel("Text alignment")
                .accessibilityHint("Opens alignment options for the current paragraph")
                
                Rectangle()
                    .fill(DesignSystem.Colors.border)
                    .frame(width: 1, height: 24)
                
                Menu {
                    if coordinator?.canUseNotePhotos == true {
                        Button(action: { coordinator?.presentNotePhotoPicker() }) {
                            Label("Photo", systemImage: "photo")
                        }
                    }
                    Button(action: { coordinator?.handleMarkdownAction(.link) }) {
                        Label("Link", systemImage: "link")
                    }
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 32, height: 32)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .background(DesignSystem.Colors.backgroundTertiary)
                        .cornerRadius(DesignSystem.CornerRadius.sm)
                }
                
                Rectangle()
                    .fill(DesignSystem.Colors.border)
                    .frame(width: 1, height: 24)
                
                HStack(spacing: 6) {
                    toolbarButton("↶", .undo, label: "Undo", hint: "Undoes the last edit")
                    toolbarButton("↷", .redo, label: "Redo", hint: "Redoes the last undo")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
        .frame(height: 44)
        .background(DesignSystem.Colors.surface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Formatting toolbar")
        .accessibilityHint("Use to format text with bold, italic, lists, and more")
        .onAppear {
            refreshToolbarChrome()
            DispatchQueue.main.async {
                coordinator?.syncToolbarActiveStyles()
            }
        }
        .onChange(of: coordinator.map { ObjectIdentifier($0 as AnyObject) }) { _, _ in
            refreshToolbarChrome()
            DispatchQueue.main.async {
                coordinator?.syncToolbarActiveStyles()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .editorActiveStylesDidChange)) { output in
            guard let c = coordinator, (output.object as AnyObject?) === (c as AnyObject?) else { return }
            refreshToolbarChrome()
        }
    }

    private func refreshToolbarChrome() {
        alignmentMenuIcon = coordinator?.toolbarAlignmentSystemImage() ?? "text.alignleft"
        if let level = coordinator?.toolbarHeadingLevel() {
            headingMenuTitle = "H\(level)"
        } else {
            headingMenuTitle = "H"
        }
    }
    
    private func toolbarButton(_ title: String, _ action: MarkdownAction, label: String, hint: String) -> some View {
        ToolbarButton(title: title, action: action, coordinator: coordinator, accessibilityLabel: label, accessibilityHint: hint)
    }
}

struct ToolbarButton: View {
    let title: String
    let action: MarkdownAction
    var coordinator: (any MarkdownEditorCoordinating)?
    @State private var isSelected = false
    @State private var isEnabled = true
    var accessibilityLabel: String
    var accessibilityHint: String?

    private var combinedAccessibilityLabel: String {
        if let hint = accessibilityHint, !hint.isEmpty {
            return "\(accessibilityLabel). \(hint)"
        }
        return accessibilityLabel
    }
    
    var body: some View {
        Button {
            coordinator?.handleMarkdownAction(action)  
        } label: {
            Text(title)
                .font(.system(size: 16, weight: .medium))
                .frame(width: 32, height: 32)
                .foregroundColor(foregroundColor)
                .background(backgroundColor)
                .cornerRadius(DesignSystem.CornerRadius.sm)
        }
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityLabel(combinedAccessibilityLabel)
        .accessibilityAddTraits(.isButton)
        .onAppear { refreshEnabledState() }
        .onReceive(NotificationCenter.default.publisher(for: .editorActiveStylesDidChange)) { output in
            guard let c = coordinator, (output.object as AnyObject?) === (c as AnyObject?) else { return }
            if let set = output.userInfo?["styles"] as? Set<MarkdownAction> {
                isSelected = set.contains(action)
            } else if action != .undo && action != .redo {
                isSelected = false
            }
            refreshEnabledState()
        }
    }

    private var foregroundColor: Color {
        if isSelected { return DesignSystem.Colors.textInverse }
        return DesignSystem.Colors.textPrimary
    }

    private var backgroundColor: Color {
        if isSelected { return DesignSystem.Colors.accent }
        return DesignSystem.Colors.backgroundTertiary
    }

    private func refreshEnabledState() {
        guard action == .undo || action == .redo else {
            isEnabled = true
            return
        }
        guard let um = coordinator?.editorUndoManager else {
            isEnabled = false
            return
        }
        isEnabled = (action == .undo) ? um.canUndo : um.canRedo
    }
}

#if canImport(UIKit)
// MARK: - PHPicker (note photos)

extension MarkdownEditor.Coordinator: MarkdownEditorCoordinating {
    var editorUndoManager: UndoManager? { textView?.undoManager }

    func currentSerializedContent() -> String? {
        guard let tv = textView else { return nil }
        return serializeContent(from: tv.attributedText)
    }

    func currentImageUrlsJSON() -> String? {
        guard let tv = textView else { return nil }
        return NotePhotoRefCollector.jsonIndex(for: tv.attributedText)
    }
}

extension MarkdownEditor.Coordinator: PHPickerViewControllerDelegate, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer.name == Self.notePhotoSizingTapGestureName, let tv = textView else { return true }
        let pt = touch.location(in: tv)
        return Self.photoAttachmentRange(at: pt, in: tv) != nil
    }

    nonisolated func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        let firstResult = results.first
        DispatchQueue.main.async { [weak self] in
            picker.dismiss(animated: true)
            guard let self, let r = firstResult else { return }
            if r.itemProvider.canLoadObject(ofClass: UIImage.self) {
                r.itemProvider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
                    guard let self else { return }
                    guard let image = object as? UIImage else {
                        Self.loadPickerImageData(from: r.itemProvider) { [weak self] image in
                            guard let self else { return }
                            guard let image else {
                                ErrorHandlingService.shared.reportOperationFailure(
                                    module: "Notes",
                                    detail: "Couldn't read that photo. If it's in iCloud, download it on this device and try again."
                                )
                                return
                            }
                            Task { @MainActor [weak self] in
                                await self?.uploadAndInsertPhoto(image)
                            }
                        }
                        return
                    }
                    Task { @MainActor [weak self] in
                        await self?.uploadAndInsertPhoto(image)
                    }
                }
            } else {
                Self.loadPickerImageData(from: r.itemProvider) { [weak self] image in
                    guard let self else { return }
                    guard let image else {
                        ErrorHandlingService.shared.reportOperationFailure(
                            module: "Notes",
                            detail: "Couldn't read that photo. If it's in iCloud, download it on this device and try again."
                        )
                        return
                    }
                    Task { @MainActor [weak self] in
                        await self?.uploadAndInsertPhoto(image)
                    }
                }
            }
        }
    }

    private static func loadPickerImageData(from provider: NSItemProvider, completion: @escaping (UIImage?) -> Void) {
        let typeId = UTType.image.identifier
        guard provider.hasItemConformingToTypeIdentifier(typeId) else {
            completion(nil)
            return
        }
        provider.loadDataRepresentation(forTypeIdentifier: typeId) { data, _ in
            let image = data.flatMap { UIImage(data: $0) }
            DispatchQueue.main.async {
                completion(image)
            }
        }
    }
}

#endif
