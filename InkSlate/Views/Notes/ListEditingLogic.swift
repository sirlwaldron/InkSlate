import Foundation

// Platform-neutral list-editing logic shared by the iOS and macOS note editors.

// MARK: - Word-style multi-level list (•/◦/▪, 1., a), 1) …)

enum WordListLineKind {
    private static let indentU = 4

    // Precompiled regular expressions (zero per-keystroke compilation).
    private static let bulletPrefixRegex = try! NSRegularExpression(pattern: #"^[ \t]*[•◦▪] "#)
    private static let decimalPrefixRegex = try! NSRegularExpression(pattern: #"^[ \t]*\d+\. "#)
    private static let letterParenPrefixRegex = try! NSRegularExpression(pattern: #"^[ \t]*[a-z]\) "#)
    private static let parenNumberPrefixRegex = try! NSRegularExpression(pattern: #"^[ \t]*\d+\) "#)
    private static let topLevelDecimalRegex = try! NSRegularExpression(pattern: #"^(\d+)\. "#)
    private static let startDecimalRegex = try! NSRegularExpression(pattern: #"^(\d+)\. "#)
    private static let startLetterParenRegex = try! NSRegularExpression(pattern: #"^[a-z]\) "#)
    private static let startParenNumberRegex = try! NSRegularExpression(pattern: #"^\d+\) "#)

    /// Counts horizontal indent columns where each space is 1 column and each tab is 4 columns.
    static func visualIndentColumns(_ leading: String) -> Int {
        var cols = 0
        for ch in leading {
            if ch == "\t" {
                cols += indentU
            } else if ch == " " {
                cols += 1
            } else {
                break
            }
        }
        return cols
    }

    static func listLevel(leading: String) -> Int {
        visualIndentColumns(leading) / indentU
    }

    static func leadingPrefix(_ line: String) -> String {
        String(line.prefix(while: { $0 == " " || $0 == "\t" }))
    }

    static func detectBullet(in line: String, _ r: NSRange) -> NSRange? {
        guard let m = bulletPrefixRegex.firstMatch(in: line, options: [], range: r),
              m.range.location != NSNotFound else { return nil }
        return m.range
    }

    static func detectNumbered(in line: String, _ r: NSRange) -> NSRange? {
        if decimalPrefixRegex.firstMatch(in: line, options: [], range: r) != nil { return r }
        if letterParenPrefixRegex.firstMatch(in: line, options: [], range: r) != nil { return r }
        if parenNumberPrefixRegex.firstMatch(in: line, options: [], range: r) != nil { return r }
        return nil
    }

    static func bulletMark(forLevel l: Int) -> String {
        if l <= 0 { return "• " }
        if l == 1 { return "◦ " }
        return "▪ "
    }

    static func nextTopLevelDecimal(before lineIndex: Int, lines: [String]) -> Int {
        let upper = min(lineIndex - 1, lines.count - 1)
        guard upper >= 0 else { return 1 }
        for i in stride(from: upper, through: 0, by: -1) {
            let raw = lines[i]
            // Blank line ends any previous numbered list block.
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                break
            }
            // Indented child line belongs to the active list block; keep scanning upward for its parent.
            if raw.first == " " || raw.first == "\t" {
                continue
            }
            let ns = raw as NSString
            if let m = topLevelDecimalRegex.firstMatch(in: raw, options: [], range: NSRange(location: 0, length: ns.length)),
               let n = Int(ns.substring(with: m.range(at: 1))) {
                return n + 1
            }
            // Any non-decimal top-level paragraph (plain text or top-level bullet) ends the block.
            break
        }
        return 1
    }

    static func relevelLineAfterIndent(_ line: String) -> String? {
        let sp = leadingPrefix(line)
        let L = listLevel(leading: sp)
        if L == 0 { return nil }
        let c = String(line.dropFirst(sp.count))
        let cNS = c as NSString
        let cRange = NSRange(location: 0, length: cNS.length)

        if let m = startDecimalRegex.firstMatch(in: c, options: [], range: cRange) {
            let rest = cNS.substring(from: m.range.length)
            if L == 1 { return sp + "a) " + rest }
            if L >= 2 { return sp + "1) " + rest }
        }
        if L >= 2, let m = startLetterParenRegex.firstMatch(in: c, options: [], range: cRange) {
            return sp + "1) " + cNS.substring(from: m.range.length)
        }
        if c.hasPrefix("• ") || c.hasPrefix("◦ ") || c.hasPrefix("▪ ") {
            let expected = bulletMark(forLevel: L)
            if !c.hasPrefix(expected) {
                return sp + expected + String(c.dropFirst(2))
            }
            return nil
        }
        return nil
    }

    static func relevelLineAfterOutdent(_ line: String, allLines: [String], myIndex: Int) -> String? {
        let sp = leadingPrefix(line)
        let level = listLevel(leading: sp)
        let c = String(line.dropFirst(sp.count))
        let cNS = c as NSString
        let cRange = NSRange(location: 0, length: cNS.length)

        if let m = startLetterParenRegex.firstMatch(in: c, options: [], range: cRange) {
            if level == 0 {
                let n = nextTopLevelDecimal(before: myIndex, lines: allLines)
                return sp + "\(n). " + cNS.substring(from: m.range.length)
            }
            return nil
        }
        if let m = startParenNumberRegex.firstMatch(in: c, options: [], range: cRange) {
            let rest = cNS.substring(from: m.range.length)
            if level == 0 {
                let n = nextTopLevelDecimal(before: myIndex, lines: allLines)
                return sp + "\(n). " + rest
            }
            if level == 1 {
                return sp + "a) " + rest
            }
            return nil
        }
        if c.hasPrefix("• ") || c.hasPrefix("◦ ") || c.hasPrefix("▪ ") {
            let expected = bulletMark(forLevel: level)
            if !c.hasPrefix(expected) {
                return sp + expected + String(c.dropFirst(2))
            }
        }
        return nil
    }
}

// MARK: - Pure list-editing decisions (shared by iOS & macOS editors; string in, decision out)

enum ListEditingLogic {
    private static let anyMarkerRegex = try! NSRegularExpression(pattern: #"^[ \t]*([•◦▪] |\d+\. |\d+\) |[a-z]\) )"#)
    private static let afterBulletRegex = try! NSRegularExpression(pattern: #"^[•◦▪] "#)
    private static let afterParenNumberRegex = try! NSRegularExpression(pattern: #"^(\d+)\)\s"#)
    private static let afterLetterParenRegex = try! NSRegularExpression(pattern: #"^([a-z])\)\s"#)
    private static let afterDecimalRegex = try! NSRegularExpression(pattern: #"^(\d+)\.\s"#)
    private static let decimalLinePrefixRegex = try! NSRegularExpression(pattern: #"^[ \t]*\d+\. "#)
    private static let multilineDecimalRegex = try! NSRegularExpression(pattern: #"^[ \t]*\d+\. "#, options: [.anchorsMatchLines])
    private static let bulletOnlyRegex = try! NSRegularExpression(pattern: #"^[ \t]*[•◦▪] "#)
    private static let numberedOnlyRegex = try! NSRegularExpression(pattern: #"^[ \t]*(\d+\. |\d+\) |[a-z]\) )"#)

    enum ReturnOutcome: Equatable {
        /// Not a list line (or caret not after the marker): let the text view insert a normal newline.
        case defaultBehavior
        /// Empty top-level list item: remove the marker/indent, keep the line break.
        case clearMarker
        /// Empty indented list item: outdent one level (replacing the line content, keeping the line break).
        case replaceLine(String)
        /// Insert this text (starts with "\n") instead of a plain newline.
        case insert(String)
    }

    /// Computes Return behavior on a list line. `rawLine` is the caret's line (a trailing "\n" is ignored),
    /// `caretInLine` is the caret offset in UTF-16 units from the line start.
    static func returnOutcome(line rawLine: String, caretInLine: Int, lineIndex: Int, docLines: [String]) -> ReturnOutcome {
        let line = rawLine.hasSuffix("\n") ? String(rawLine.dropLast()) : rawLine
        let ns = line as NSString
        // Caret at the line start or inside the marker: plain newline (else the marker would double up).
        guard let markerMatch = anyMarkerRegex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: ns.length)) else {
            return .defaultBehavior
        }
        if caretInLine < NSMaxRange(markerMatch.range) { return .defaultBehavior }

        let lead = WordListLineKind.leadingPrefix(line)
        let level = WordListLineKind.listLevel(leading: lead)
        let after = String(line.dropFirst(lead.count))
        let afterNS = after as NSString
        let afterRange = NSRange(location: 0, length: afterNS.length)

        func rest(_ m: NSTextCheckingResult) -> String {
            afterNS.substring(from: m.range.length).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func emptyItemOutcome() -> ReturnOutcome {
            if level > 0 {
                let outdented = indentOrOutdent(line, outdent: true, allDocumentLines: docLines, lineIndex: lineIndex)
                return .replaceLine(outdented)
            }
            return .clearMarker
        }

        if let m = afterBulletRegex.firstMatch(in: after, options: [], range: afterRange) {
            if rest(m).isEmpty { return emptyItemOutcome() }
            return .insert("\n\(lead)\(WordListLineKind.bulletMark(forLevel: level))")
        }
        if let m = afterParenNumberRegex.firstMatch(in: after, options: [], range: afterRange),
           let d = Int(afterNS.substring(with: m.range(at: 1))) {
            if rest(m).isEmpty { return emptyItemOutcome() }
            return .insert("\n\(lead)\(d + 1)) ")
        }
        if let m = afterLetterParenRegex.firstMatch(in: after, options: [], range: afterRange) {
            if rest(m).isEmpty { return emptyItemOutcome() }
            if level == 0 {
                let n = WordListLineKind.nextTopLevelDecimal(before: lineIndex, lines: docLines)
                return .insert("\n\(n). ")
            }
            let ch = afterNS.substring(with: m.range(at: 1)).unicodeScalars.first?.value ?? 97
            let next = ch < 122 ? ch + 1 : 97
            let nextCh = Character(UnicodeScalar(next) ?? "a")
            return .insert("\n\(lead)\(nextCh)) ")
        }
        if let m = afterDecimalRegex.firstMatch(in: after, options: [], range: afterRange),
           let n0 = Int(afterNS.substring(with: m.range(at: 1))) {
            if rest(m).isEmpty { return emptyItemOutcome() }
            if level == 0 { return .insert("\n\(lead)\(n0 + 1). ") }
            let u = max(0, n0 - 1) % 26
            let nextCode = 97 + u
            let nextCh = Character(UnicodeScalar(UInt8(nextCode)))
            return .insert("\n\(lead)\(nextCh)) ")
        }
        return .defaultBehavior
    }

    /// Removes the leading indent and list marker (any kind), or returns the line unchanged.
    static func removingListMarker(from line: String) -> String {
        let n = line as NSString
        guard let m = anyMarkerRegex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: n.length)) else {
            return line
        }
        return n.replacingCharacters(in: m.range, with: "")
    }

    static func removingListMarker(from line: String, bullet: Bool) -> String {
        let n = line as NSString
        let regex = bullet ? bulletOnlyRegex : numberedOnlyRegex
        guard let m = regex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: n.length)) else {
            return line
        }
        return n.replacingCharacters(in: m.range, with: "")
    }

    static func isListLine(_ line: String) -> Bool {
        let ns = line as NSString
        return anyMarkerRegex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: ns.length)) != nil
    }

    static func listMarkerPrefixUTF16Length(_ line: String) -> Int? {
        let ns = line as NSString
        guard let m = anyMarkerRegex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return m.range.length
    }

    /// Computes a safe cursor offset within `newLine` after toggling or transforming a list marker
    /// without trapping the caret inside the marker prefix.
    static func newCursorInLineAfterListEdit(
        oldLine: String,
        newLine: String,
        cursorInLine: Int,
        pOld: Int,
        pNew: Int
    ) -> Int {
        let oLen = (oldLine as NSString).length
        let nLen = (newLine as NSString).length
        let raw: Int
        if cursorInLine <= pOld {
            raw = pNew
        } else {
            raw = cursorInLine + (nLen - oLen)
        }
        let floorPos = pNew > 0 ? pNew : 0
        return min(max(floorPos, raw), nLen)
    }

    /// Drops one indent level (1 tab or up to 4 spaces) from the start of `line`.
    private static func dropOneIndentLevel(from line: String) -> String {
        if line.first == "\t" {
            return String(line.dropFirst(1))
        }
        var idx = line.startIndex
        var cols = 0
        while idx < line.endIndex && cols < 4 {
            let ch = line[idx]
            if ch == " " {
                cols += 1
                idx = line.index(after: idx)
            } else if ch == "\t" {
                // Consume the tab up to the next 4-column stop.
                idx = line.index(after: idx)
                break
            } else {
                break
            }
        }
        return String(line[idx...])
    }

    /// One indent level = 4 spaces (or 1 tab). Outdenting a non-indented list line removes its marker.
    static func indentOrOutdent(_ line: String, outdent: Bool, allDocumentLines: [String], lineIndex: Int) -> String {
        if outdent {
            let lead = WordListLineKind.leadingPrefix(line)
            if lead.isEmpty {
                return isListLine(line) ? removingListMarker(from: line) : line
            }
            let t = dropOneIndentLevel(from: line)
            return WordListLineKind.relevelLineAfterOutdent(t, allLines: allDocumentLines, myIndex: lineIndex) ?? t
        }
        let t = String(repeating: " ", count: 4) + line
        return WordListLineKind.relevelLineAfterIndent(t) ?? t
    }

    /// Marker rewrites needed so every "N. " block counts 1, 2, 3 … per indent level (blank lines and
    /// non-list lines end a block). Ranges are absolute UTF-16 ranges in `text`.
    static func decimalRenumberChanges(in text: String) -> [(range: NSRange, newMarker: String)] {
        let fullNS = text as NSString
        guard multilineDecimalRegex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: fullNS.length)) != nil else {
            return []
        }
        let lines = fullNS.components(separatedBy: "\n")
        var nextByDepth: [Int: Int] = [:]
        var inBlock: Set<Int> = []
        var changes: [(range: NSRange, newMarker: String)] = []
        var pos = 0
        for line in lines {
            let nsLine = line as NSString
            let len = nsLine.length
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                inBlock.removeAll()
            } else {
                let ind = WordListLineKind.leadingPrefix(line)
                let depth = WordListLineKind.visualIndentColumns(ind)
                inBlock = inBlock.filter { $0 <= depth }
                if let match = decimalLinePrefixRegex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: len)) {
                    let markerRange = match.range
                    if !inBlock.contains(depth) {
                        inBlock.insert(depth)
                        nextByDepth[depth] = 1
                    }
                    let n = nextByDepth[depth] ?? 1
                    let correct = ind + "\(n). "
                    if correct != nsLine.substring(with: markerRange) {
                        changes.append((NSRange(location: pos + markerRange.location, length: markerRange.length), correct))
                    }
                    nextByDepth[depth] = n + 1
                } else {
                    inBlock.remove(depth)
                }
            }
            pos += len + 1
        }
        return changes
    }
}
