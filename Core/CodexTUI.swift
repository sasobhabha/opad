// MIT License — OPad Native ARM64 ANSI Codex TUI Engine (Pure Foundation)
import Foundation

// MARK: - Display Width & ANSI Helpers

enum CodexTUIWidth {
    /// Returns terminal display cell width (0, 1, or 2) for a single Unicode scalar.
    static func scalarWidth(_ scalar: UnicodeScalar) -> Int {
        let v = scalar.value
        if v == 0 || v < 0x20 || (v >= 0x7F && v < 0xA0) { return 0 }
        // Combining diacritical & zero-width marks / variation selectors / ZWJ
        if (v >= 0x0300 && v <= 0x036F)
            || (v >= 0x1AB0 && v <= 0x1AFF)
            || (v >= 0x1DC0 && v <= 0x1DFF)
            || (v >= 0x200B && v <= 0x200F)
            || (v >= 0x20D0 && v <= 0x20FF)
            || (v >= 0xFE00 && v <= 0xFE0F)
            || (v >= 0xFE20 && v <= 0xFE2F)
            || (v >= 0xE0100 && v <= 0xE01EF) {
            return 0
        }
        // Wide East Asian, Fullwidth, and Emoji blocks
        if (v >= 0x1100 && v <= 0x115F)
            || v == 0x2329 || v == 0x232A
            || (v >= 0x2E80 && v <= 0x303E)
            || (v >= 0x3040 && v <= 0xA4CF)
            || (v >= 0xAC00 && v <= 0xD7A3)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0xFE10 && v <= 0xFE19)
            || (v >= 0xFE30 && v <= 0xFE6F)
            || (v >= 0xFF00 && v <= 0xFF60)
            || (v >= 0xFFE0 && v <= 0xFFE6)
            || (v >= 0x1F300 && v <= 0x1FAFF)
            || (v >= 0x20000 && v <= 0x3FFFD) {
            return 2
        }
        return 1
    }

    /// Strips CSI, OSC (BEL or ST terminated), and 2-byte ESC sequences.
    static func stripANSI(_ s: String) -> String {
        guard s.contains("\u{1B}") else { return s }
        var out = String()
        out.reserveCapacity(s.count)
        let bytes = Array(s.utf8)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x1B {
                i += 1
                guard i < bytes.count else { break }
                if bytes[i] == 0x5B { // CSI: ESC [ ... final(@-~)
                    i += 1
                    while i < bytes.count {
                        let b = bytes[i]
                        i += 1
                        if b >= 0x40 && b <= 0x7E { break }
                    }
                } else if bytes[i] == 0x5D { // OSC: ESC ] ... (BEL | ESC \)
                    i += 1
                    while i < bytes.count {
                        if bytes[i] == 0x07 { i += 1; break }
                        if bytes[i] == 0x1B && i + 1 < bytes.count && bytes[i + 1] == 0x5C {
                            i += 2; break
                        }
                        i += 1
                    }
                } else {
                    i += 1
                }
            } else {
                let start = i
                i += 1
                while i < bytes.count && bytes[i] != 0x1B { i += 1 }
                out += String(decoding: bytes[start..<i], as: UTF8.self)
            }
        }
        return out
    }

    static func displayWidth(_ s: String) -> Int {
        let plain = stripANSI(s)
        var total = 0
        for sc in plain.unicodeScalars {
            total += scalarWidth(sc)
        }
        return total
    }

    /// Word-wraps plain text to at most `width` display columns (hard-breaking overlong words).
    static func wrapPlain(_ text: String, width: Int) -> [String] {
        let w = max(1, width)
        let editorRows = CodexTUIEditor.layout(value: text, width: w)
        let scalars = Array(text.unicodeScalars)
        return editorRows.map { r in
            var line = String(String.UnicodeScalarView(scalars[r.start..<r.end]))
            if !r.hard && line.hasSuffix(" ") {
                line.removeLast()
            }
            return line
        }
    }

    /// Word-wraps ANSI-styled text to at most `width` display columns while preserving active SGR state across wraps.
    static func wrapANSI(_ text: String, width: Int) -> [String] {
        let w = max(1, width)
        var result: [String] = []
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            result.append(contentsOf: wrapSingleANSILine(String(rawLine), width: w))
        }
        return result.isEmpty ? [""] : result
    }

    private static func wrapSingleANSILine(_ line: String, width: Int) -> [String] {
        if displayWidth(line) <= width { return [line] }
        struct Token {
            var ansiPrefix: String
            var text: String
            var width: Int
            var isSpace: Bool
        }
        var tokens: [Token] = []
        var pendingANSI = ""
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            if chars[i] == "\u{1B}" {
                var seq = "\u{1B}"
                i += 1
                if i < chars.count && chars[i] == "[" {
                    seq.append(chars[i]); i += 1
                    while i < chars.count {
                        let ch = chars[i]; seq.append(ch); i += 1
                        if let a = ch.asciiValue, a >= 0x40 && a <= 0x7E { break }
                    }
                } else if i < chars.count && chars[i] == "]" {
                    seq.append(chars[i]); i += 1
                    while i < chars.count {
                        let ch = chars[i]; seq.append(ch); i += 1
                        if ch == "\u{07}" { break }
                        if ch == "\u{1B}" && i < chars.count && chars[i] == "\\" {
                            seq.append(chars[i]); i += 1; break
                        }
                    }
                } else if i < chars.count {
                    seq.append(chars[i]); i += 1
                }
                pendingANSI += seq
                continue
            }
            let ch = chars[i]
            let s = String(ch)
            let cw = s.unicodeScalars.reduce(0) { $0 + scalarWidth($1) }
            tokens.append(Token(ansiPrefix: pendingANSI, text: s, width: cw, isSpace: ch == " "))
            pendingANSI = ""
            i += 1
        }
        if tokens.isEmpty { return [line] }

        var lines: [String] = []
        var activeSGR = ""
        var rowStart = 0
        while rowStart < tokens.count {
            var used = 0
            var lastSpaceEnd = -1
            var k = rowStart
            while k < tokens.count {
                let tw = tokens[k].width
                if used + tw > width && k > rowStart { break }
                used += tw
                if tokens[k].isSpace { lastSpaceEnd = k + 1 }
                k += 1
            }
            let rowEnd: Int
            if k >= tokens.count {
                rowEnd = tokens.count
            } else if tokens[k].isSpace {
                rowEnd = k + 1
            } else if lastSpaceEnd > rowStart {
                rowEnd = lastSpaceEnd
            } else {
                rowEnd = max(rowStart + 1, k)
            }

            var built = activeSGR
            for j in rowStart..<rowEnd {
                let tok = tokens[j]
                if !tok.ansiPrefix.isEmpty {
                    built += tok.ansiPrefix
                    if tok.ansiPrefix.contains("\u{1B}[0m") {
                        activeSGR = ""
                    } else if tok.ansiPrefix.hasSuffix("m") {
                        activeSGR += tok.ansiPrefix
                    }
                }
                if j == rowEnd - 1 && rowEnd < tokens.count && tok.isSpace {
                    continue
                }
                built += tok.text
            }
            if rowEnd >= tokens.count && !pendingANSI.isEmpty {
                built += pendingANSI
            }
            if !activeSGR.isEmpty {
                built += "\u{1B}[0m"
            }
            lines.append(built)
            rowStart = rowEnd
        }
        return lines
    }
}

// MARK: - Theme-Derived Soft ANSI Tints

struct CodexTUITints: Equatable, Sendable {
    /// 24-bit RGB (0xRRGGBB) soft tint for user prompt bands; nil falls back to 16-color `┃ `.
    var bandBG: UInt32?
    var diffAddBG: UInt32?
    var diffDelBG: UInt32?
    var isLight: Bool
    var shaderPalette: SetupShaderPalette

    static let ansi16 = CodexTUITints(bandBG: nil, diffAddBG: nil, diffDelBG: nil, isLight: false, shaderPalette: .default)

    init(
        bandBG: UInt32?,
        diffAddBG: UInt32?,
        diffDelBG: UInt32?,
        isLight: Bool,
        shaderPalette: SetupShaderPalette = .default
    ) {
        self.bandBG = bandBG
        self.diffAddBG = diffAddBG
        self.diffDelBG = diffDelBG
        self.isLight = isLight
        self.shaderPalette = shaderPalette
    }

    init(palette: OmarchyPalette?) {
        guard let p = palette,
              let bg = p.values["background"],
              let fg = p.values["foreground"] else {
            self = .ansi16
            return
        }
        let accent = UInt32(max(0, p.legibleAccentRGB))
        let green = p.values["green"] ?? 0x4EC978
        let red = p.values["red"] ?? 0xE06C75
        let surface = p.values["lighter_background"] ?? Self.blend(bg, fg, alpha: p.light ? 0.06 : 0.08)
        let band = Self.blend(surface, accent, alpha: p.light ? 0.09 : 0.11)
        let addBG = Self.blend(bg, green, alpha: p.light ? 0.12 : 0.14)
        let delBG = Self.blend(bg, red, alpha: p.light ? 0.12 : 0.14)
        self.init(
            bandBG: band,
            diffAddBG: addBG,
            diffDelBG: delBG,
            isLight: p.light,
            shaderPalette: SetupShaderPalette(palette: p)
        )
    }

    static func blend(_ base: UInt32, _ over: UInt32, alpha: Double) -> UInt32 {
        let a = min(1.0, max(0.0, alpha))
        let r = UInt32((Double((base >> 16) & 0xFF) * (1 - a) + Double((over >> 16) & 0xFF) * a).rounded())
        let g = UInt32((Double((base >> 8) & 0xFF) * (1 - a) + Double((over >> 8) & 0xFF) * a).rounded())
        let b = UInt32((Double(base & 0xFF) * (1 - a) + Double(over & 0xFF) * a).rounded())
        return (r << 16) | (g << 8) | b
    }

    static func sgrBG(_ rgb: UInt32) -> String {
        "\u{1B}[48;2;\((rgb >> 16) & 0xFF);\((rgb >> 8) & 0xFF);\(rgb & 0xFF)m"
    }
}

// MARK: - Visual-Row Wrapped Multi-Line Editor

struct CodexTUIEditor: Equatable, Sendable {
    struct Row: Equatable, Sendable {
        /// Scalar offsets into `value.unicodeScalars`.
        var start: Int
        var end: Int
        /// True when terminated by `\n` or end of text; false for soft word-wrap.
        var hard: Bool
    }

    struct VisibleLayout: Equatable, Sendable {
        var allRows: [Row]
        var visibleRows: [Row]
        var viewTop: Int
        /// 0-based visual row inside `visibleRows`.
        var cursorRow: Int
        /// 0-based display cell column from the start of the visible row.
        var cursorCol: Int
    }

    private(set) var value: String = ""
    /// Current cursor offset in `value.unicodeScalars` (`0...scalarCount`).
    private(set) var cursor: Int = 0
    /// Selection anchor offset, or nil when no selection is active.
    private(set) var anchor: Int? = nil
    /// Remembered target display column across consecutive Up/Down moves.
    private(set) var goalCol: Int? = nil
    private(set) var history: [String] = []
    private(set) var historyIndex: Int? = nil
    private var savedDraft: String = ""
    private(set) var viewTop: Int = 0

    var isEmpty: Bool { value.isEmpty }
    var scalarCount: Int { value.unicodeScalars.count }

    // MARK: Pure Layout Functions (exact visual-row model)

    static func layout(value: String, width: Int) -> [Row] {
        let w = max(1, width)
        let scalars = Array(value.unicodeScalars)
        let n = scalars.count
        var rows: [Row] = []
        var lineStart = 0

        while true {
            var nl = lineStart
            while nl < n && scalars[nl] != "\n" { nl += 1 }
            let lineEnd = nl

            var start = lineStart
            while true {
                var used = 0
                var lastSpace = -1
                var k = start
                while k < lineEnd {
                    let cw = CodexTUIWidth.scalarWidth(scalars[k])
                    if used + cw > w { break }
                    used += cw
                    if scalars[k] == " " { lastSpace = k + 1 }
                    k += 1
                }
                if k >= lineEnd {
                    rows.append(Row(start: start, end: lineEnd, hard: true))
                    break
                }
                let end: Int
                if scalars[k] == " " {
                    end = k + 1
                } else if lastSpace > start {
                    end = lastSpace
                } else if k > start {
                    end = k
                } else {
                    end = start + 1
                }
                rows.append(Row(start: start, end: end, hard: false))
                start = end
                if start >= lineEnd {
                    rows.append(Row(start: lineEnd, end: lineEnd, hard: true))
                    break
                }
            }

            if nl >= n { break }
            lineStart = nl + 1
        }
        return rows
    }

    static func posOf(rows: [Row], value: String, at: Int) -> (row: Int, col: Int) {
        let scalars = Array(value.unicodeScalars)
        let clamped = max(0, min(scalars.count, at))
        var r = 0
        for i in rows.indices where rows[i].start <= clamped {
            r = i
        }
        let end = min(clamped, rows[r].end)
        var col = 0
        if rows[r].start < end {
            for idx in rows[r].start..<end {
                col += CodexTUIWidth.scalarWidth(scalars[idx])
            }
        }
        return (r, col)
    }

    static func offsetAt(rows: [Row], value: String, row: Int, col: Int) -> Int {
        let scalars = Array(value.unicodeScalars)
        let r = rows[max(0, min(rows.count - 1, row))]
        let last = r.hard ? r.end : max(r.start, r.end - 1)
        var used = 0
        var idx = r.start
        while idx < r.end {
            let cw = CodexTUIWidth.scalarWidth(scalars[idx])
            if used + cw > col || idx >= last {
                return min(idx, last)
            }
            used += cw
            idx += 1
        }
        return min(r.end, last)
    }

    static func moveVertical(value: String, width: Int, at: Int, dir: Int, goal: Int?) -> (at: Int, goal: Int)? {
        let rows = layout(value: value, width: width)
        let p = posOf(rows: rows, value: value, at: at)
        let g = goal ?? p.col
        let next = p.row + dir
        guard next >= 0 && next < rows.count else { return nil }
        return (offsetAt(rows: rows, value: value, row: next, col: g), g)
    }

    static func rowEdges(value: String, width: Int, at: Int) -> (Int, Int) {
        let rows = layout(value: value, width: width)
        let rowIdx = posOf(rows: rows, value: value, at: at).row
        let r = rows[rowIdx]
        let end = r.hard ? r.end : offsetAt(rows: rows, value: value, row: rowIdx, col: Int.max / 4)
        return (r.start, end)
    }

    private static func isWordScalar(_ sc: UnicodeScalar) -> Bool {
        CharacterSet.alphanumerics.contains(sc) || sc == "_"
    }

    static func wordLeft(value: String, at: Int) -> Int {
        let scalars = Array(value.unicodeScalars)
        var i = max(0, min(scalars.count, at))
        while i > 0 && !isWordScalar(scalars[i - 1]) { i -= 1 }
        while i > 0 && isWordScalar(scalars[i - 1]) { i -= 1 }
        return i
    }

    static func wordRight(value: String, at: Int) -> Int {
        let scalars = Array(value.unicodeScalars)
        var i = max(0, min(scalars.count, at))
        while i < scalars.count && !isWordScalar(scalars[i]) { i += 1 }
        while i < scalars.count && isWordScalar(scalars[i]) { i += 1 }
        return i
    }

    static func span(anchor: Int?, at: Int) -> (Int, Int)? {
        guard let anchor, anchor != at else { return nil }
        return anchor < at ? (anchor, at) : (at, anchor)
    }

    static func slice(_ value: String, from: Int, to: Int) -> String {
        let scalars = Array(value.unicodeScalars)
        let a = max(0, min(scalars.count, from))
        let b = max(a, min(scalars.count, to))
        return String(String.UnicodeScalarView(scalars[a..<b]))
    }

    // MARK: Stateful Editing Operations

    var selectionSpan: (Int, Int)? {
        Self.span(anchor: anchor, at: cursor)
    }

    func selectedText() -> String? {
        guard let (a, b) = selectionSpan else { return nil }
        return Self.slice(value, from: a, to: b)
    }

    mutating func setText(_ text: String, cursorAtEnd: Bool = true) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        value = normalized
        cursor = cursorAtEnd ? normalized.unicodeScalars.count : 0
        anchor = nil
        goalCol = nil
    }

    mutating func clear() {
        value = ""
        cursor = 0
        anchor = nil
        goalCol = nil
        historyIndex = nil
        savedDraft = ""
        viewTop = 0
    }

    mutating func commitToHistory(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if history.last != trimmed {
            history.append(trimmed)
            if history.count > 200 {
                history.removeFirst(history.count - 200)
            }
        }
        historyIndex = nil
        savedDraft = ""
    }

    private mutating func replaceRange(_ from: Int, _ to: Int, with text: String) {
        let scalars = Array(value.unicodeScalars)
        let a = max(0, min(scalars.count, from))
        let b = max(a, min(scalars.count, to))
        let insertScalars = Array(text.unicodeScalars)
        var next = [UnicodeScalar]()
        next.reserveCapacity(scalars.count - (b - a) + insertScalars.count)
        next.append(contentsOf: scalars[0..<a])
        next.append(contentsOf: insertScalars)
        next.append(contentsOf: scalars[b..<scalars.count])
        value = String(String.UnicodeScalarView(next))
        cursor = a + insertScalars.count
        anchor = nil
        goalCol = nil
    }

    mutating func insert(_ text: String) {
        guard !text.isEmpty else { return }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let (a, b) = selectionSpan ?? (cursor, cursor)
        replaceRange(a, b, with: normalized)
        historyIndex = nil
    }

    mutating func insertNewline() {
        insert("\n")
    }

    mutating func backspace() {
        if let (a, b) = selectionSpan {
            replaceRange(a, b, with: "")
            return
        }
        guard cursor > 0 else { return }
        replaceRange(cursor - 1, cursor, with: "")
    }

    mutating func deleteForward() {
        if let (a, b) = selectionSpan {
            replaceRange(a, b, with: "")
            return
        }
        guard cursor < scalarCount else { return }
        replaceRange(cursor, cursor + 1, with: "")
    }

    mutating func deleteWordLeft() {
        if let (a, b) = selectionSpan {
            replaceRange(a, b, with: "")
            return
        }
        let target = Self.wordLeft(value: value, at: cursor)
        guard target < cursor else { return }
        replaceRange(target, cursor, with: "")
    }

    mutating func killToStart(width: Int) {
        if let (a, b) = selectionSpan {
            replaceRange(a, b, with: "")
            return
        }
        let (start, _) = Self.rowEdges(value: value, width: width, at: cursor)
        let target = cursor > start ? start : 0
        guard target < cursor else { return }
        replaceRange(target, cursor, with: "")
    }

    mutating func killToEnd(width: Int) {
        if let (a, b) = selectionSpan {
            replaceRange(a, b, with: "")
            return
        }
        let (_, end) = Self.rowEdges(value: value, width: width, at: cursor)
        let target = cursor < end ? end : scalarCount
        guard target > cursor else { return }
        replaceRange(cursor, target, with: "")
    }

    mutating func cutSelection() -> String? {
        guard let (a, b) = selectionSpan else { return nil }
        let text = Self.slice(value, from: a, to: b)
        replaceRange(a, b, with: "")
        return text
    }

    mutating func selectAll() {
        guard !value.isEmpty else { return }
        anchor = 0
        cursor = scalarCount
        goalCol = nil
    }

    private mutating func moveCursor(to target: Int, select: Bool, keepGoal: Bool = false) {
        let clamped = max(0, min(scalarCount, target))
        if select {
            if anchor == nil { anchor = cursor }
        } else {
            anchor = nil
        }
        cursor = clamped
        if !keepGoal { goalCol = nil }
    }

    mutating func moveLeft(select: Bool) {
        if !select, let (a, _) = selectionSpan {
            moveCursor(to: a, select: false)
            return
        }
        moveCursor(to: cursor - 1, select: select)
    }

    mutating func moveRight(select: Bool) {
        if !select, let (_, b) = selectionSpan {
            moveCursor(to: b, select: false)
            return
        }
        moveCursor(to: cursor + 1, select: select)
    }

    mutating func moveWordLeft(select: Bool) {
        moveCursor(to: Self.wordLeft(value: value, at: cursor), select: select)
    }

    mutating func moveWordRight(select: Bool) {
        moveCursor(to: Self.wordRight(value: value, at: cursor), select: select)
    }

    mutating func moveRowStart(select: Bool, width: Int) {
        let (start, _) = Self.rowEdges(value: value, width: width, at: cursor)
        moveCursor(to: start, select: select)
    }

    mutating func moveRowEnd(select: Bool, width: Int) {
        let (_, end) = Self.rowEdges(value: value, width: width, at: cursor)
        moveCursor(to: end, select: select)
    }

    mutating func moveUp(select: Bool, width: Int) {
        if let moved = Self.moveVertical(value: value, width: width, at: cursor, dir: -1, goal: goalCol) {
            goalCol = moved.goal
            moveCursor(to: moved.at, select: select, keepGoal: true)
            return
        }
        guard !select, !history.isEmpty else { return }
        if let idx = historyIndex {
            let nextIdx = max(0, idx - 1)
            historyIndex = nextIdx
            setText(history[nextIdx], cursorAtEnd: true)
        } else {
            savedDraft = value
            let nextIdx = history.count - 1
            historyIndex = nextIdx
            setText(history[nextIdx], cursorAtEnd: true)
        }
    }

    mutating func moveDown(select: Bool, width: Int) {
        if let moved = Self.moveVertical(value: value, width: width, at: cursor, dir: 1, goal: goalCol) {
            goalCol = moved.goal
            moveCursor(to: moved.at, select: select, keepGoal: true)
            return
        }
        guard !select, let idx = historyIndex else { return }
        if idx + 1 < history.count {
            let nextIdx = idx + 1
            historyIndex = nextIdx
            setText(history[nextIdx], cursorAtEnd: true)
        } else {
            historyIndex = nil
            setText(savedDraft, cursorAtEnd: true)
        }
    }

    /// Computes wrapped visual rows, updates `viewTop` to keep cursor visible within `maxRows`, and returns layout.
    mutating func visibleLayout(width: Int, maxRows: Int) -> VisibleLayout {
        let rows = Self.layout(value: value, width: width)
        let cap = max(1, maxRows)
        let pos = Self.posOf(rows: rows, value: value, at: cursor)
        if pos.row < viewTop {
            viewTop = pos.row
        } else if pos.row >= viewTop + cap {
            viewTop = pos.row - cap + 1
        }
        let maxTop = max(0, rows.count - cap)
        viewTop = max(0, min(viewTop, maxTop))
        let sliceEnd = min(rows.count, viewTop + cap)
        let visible = Array(rows[viewTop..<sliceEnd])
        return VisibleLayout(
            allRows: rows,
            visibleRows: visible,
            viewTop: viewTop,
            cursorRow: pos.row - viewTop,
            cursorCol: pos.col
        )
    }
}

// MARK: - Segment & Rounded Card Drawing Kit

struct CodexTUISeg: Equatable, Sendable {
    enum Color: Equatable, Sendable {
        case accent   // magenta (ANSI 35)
        case cyan     // ANSI 36
        case green    // ANSI 32
        case yellow   // ANSI 33
        case red      // ANSI 31
        case blue     // ANSI 34
        case magenta  // ANSI 35
    }

    var text: String
    var color: Color? = nil
    var bold: Bool = false
    var dim: Bool = false
    var italic: Bool = false
    var underline: Bool = false
    var inverse: Bool = false
    var bgRGB: UInt32? = nil

    static func s(
        _ text: String,
        color: Color? = nil,
        bold: Bool = false,
        dim: Bool = false,
        italic: Bool = false,
        underline: Bool = false,
        inverse: Bool = false,
        bgRGB: UInt32? = nil
    ) -> CodexTUISeg {
        CodexTUISeg(text: text, color: color, bold: bold, dim: dim, italic: italic, underline: underline, inverse: inverse, bgRGB: bgRGB)
    }
}

typealias CodexTUILine = [CodexTUISeg]

enum CodexTUICard {
    /// Replaces CR/LF/TAB and ASCII control scalars with spaces while preserving intentional spacing/padding,
    /// guaranteeing NO styled card/live line can ever break borders or corrupt `liveLineCount`.
    static func sanitizeSegmentText(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return text
        }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                out.append(" ")
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// Collapses newlines, tabs, control chars, and repeated whitespace into a clean single-line summary.
    static func collapseInline(_ text: String) -> String {
        sanitizeSegmentText(text)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    static func lineWidth(_ line: CodexTUILine) -> Int {
        line.reduce(0) { $0 + CodexTUIWidth.displayWidth(sanitizeSegmentText($1.text)) }
    }

    static func spaces(_ count: Int, bgRGB: UInt32? = nil) -> CodexTUISeg {
        .s(String(repeating: " ", count: max(0, count)), bgRGB: bgRGB)
    }

    /// Cuts a styled line to at most `n` columns, appending a dim `…` when truncated.
    static func cut(_ line: CodexTUILine, to n: Int) -> CodexTUILine {
        guard n > 0 else { return [] }
        let cleanLine: CodexTUILine = line.map { seg in
            var copy = seg
            copy.text = sanitizeSegmentText(seg.text)
            return copy
        }
        if lineWidth(cleanLine) <= n { return cleanLine }
        if n == 1 { return [.s("…", dim: true)] }
        var out: CodexTUILine = []
        var left = n - 1
        for seg in cleanLine {
            let w = CodexTUIWidth.displayWidth(seg.text)
            if w <= left {
                out.append(seg)
                left -= w
                continue
            }
            var kept = ""
            for sc in seg.text.unicodeScalars {
                let cw = CodexTUIWidth.scalarWidth(sc)
                if cw > left { break }
                kept.unicodeScalars.append(sc)
                left -= cw
            }
            if !kept.isEmpty {
                var copy = seg
                copy.text = kept
                out.append(copy)
            }
            break
        }
        out.append(.s("…", dim: true))
        return out
    }

    /// Cuts or pads a line to exactly `n` columns; optional `bgRGB` paints the full band including padding.
    static func pad(_ line: CodexTUILine, to n: Int, bgRGB: UInt32? = nil) -> CodexTUILine {
        let clipped = cut(line, to: n)
        var out = clipped
        let rem = n - lineWidth(clipped)
        if rem > 0 { out.append(spaces(rem, bgRGB: bgRGB)) }
        if let bgRGB {
            return out.map { seg in
                var copy = seg
                if copy.bgRGB == nil { copy.bgRGB = bgRGB }
                return copy
            }
        }
        return out
    }

    /// Places `left` and `right` on a single row of `n` columns; `left` yields first, and on narrow rows `right` drops.
    static func lr(_ left: CodexTUILine, _ right: CodexTUILine, width n: Int) -> CodexTUILine {
        let rw = lineWidth(right)
        if rw == 0 { return cut(left, to: n) }
        if rw >= n - 4 { return cut(left, to: n) }
        let l = cut(left, to: n - rw - 1)
        let gap = max(1, n - lineWidth(l) - rw)
        return l + [spaces(gap)] + right
    }

    /// Renders a single open-terminal Omarchy hairline (`── <left> ─────── <right> ──`) of exact width `w`.
    static func hairline(
        left: CodexTUILine,
        right: CodexTUILine? = nil,
        width w: Int,
        ruleColor: CodexTUISeg.Color? = nil,
        ruleDim: Bool = true
    ) -> CodexTUILine {
        let safeW = max(6, w)
        let prefix: CodexTUILine = [.s("── ", color: ruleColor, dim: ruleDim)]
        var L = left
        var R: CodexTUILine = (right?.isEmpty == false) ? [.s(" ")] + right! + [.s(" ──", color: ruleColor, dim: ruleDim)] : []
        let minRule = R.isEmpty ? 2 : 1
        let maxContent = max(1, safeW - 3 - minRule)
        let rw = lineWidth(R)
        if rw > 0 && lineWidth(L) + 1 + rw > maxContent {
            if safeW < 42 || rw > maxContent / 2 {
                R = []
            } else {
                L = cut(L, to: max(1, maxContent - rw - 1))
            }
        }
        let maxLeft = max(1, safeW - 3 - lineWidth(R) - (R.isEmpty ? 1 : 2))
        if lineWidth(L) > maxLeft {
            L = cut(L, to: maxLeft)
        }
        var out = prefix + L
        let trailingSep = R.isEmpty ? 1 : 0
        let remaining = max(0, safeW - lineWidth(out) - lineWidth(R))
        if remaining > 0 {
            if remaining >= 2 && trailingSep == 1 {
                out.append(.s(" "))
                out.append(.s(String(repeating: "─", count: remaining - 1), color: ruleColor, dim: ruleDim))
            } else if !R.isEmpty && remaining >= 2 {
                out.append(.s(" "))
                out.append(.s(String(repeating: "─", count: remaining - 1), color: ruleColor, dim: ruleDim))
            } else {
                out.append(.s(String(repeating: "─", count: remaining), color: ruleColor, dim: ruleDim))
            }
        }
        out.append(contentsOf: R)
        return cut(out, to: safeW)
    }

    /// Renders a top (`┌─ ... ─┐`) or bottom (`└─ ... ─┘`) sharp Omarchy card edge of exact width `w`.
    static func edge(
        top: Bool,
        width w: Int,
        color: CodexTUISeg.Color? = nil,
        dim: Bool = true,
        left: CodexTUILine? = nil,
        right: CodexTUILine? = nil
    ) -> CodexTUILine {
        let safeW = max(6, w)
        let a = top ? "┌" : "└"
        let b = top ? "┐" : "┘"
        let inner = max(0, safeW - 4)
        var L: CodexTUILine = (left?.isEmpty == false) ? [spaces(1)] + left! + [spaces(1)] : []
        var R: CodexTUILine = (right?.isEmpty == false) ? [spaces(1)] + right! + [spaces(1)] : []
        let lw = lineWidth(L)
        let rw = lineWidth(R)
        if lw + rw > inner {
            let keepL = min(lw, Int(ceil(Double(inner) * 0.55)))
            let roomR = max(0, inner - keepL)
            if rw > roomR {
                if roomR >= 6 && R.count >= 2 {
                    let trimmedR = Array(R.dropLast())
                    R = cut(trimmedR, to: roomR - 1) + [spaces(1)]
                } else {
                    R = []
                }
            }
            L = cut(L, to: max(0, inner - lineWidth(R)))
        }
        let fill = max(0, inner - lineWidth(L) - lineWidth(R))
        var out: CodexTUILine = [.s(a + "─", color: color, dim: dim)]
        out.append(contentsOf: L)
        if fill > 0 {
            out.append(.s(String(repeating: "─", count: fill), color: color, dim: dim))
        }
        out.append(contentsOf: R)
        out.append(.s("─" + b, color: color, dim: dim))
        return out
    }

    /// Renders a full rounded card of exact width `width` (`body` rows padded/clamped to `width - 4`).
    static func renderCard(
        width: Int,
        color: CodexTUISeg.Color? = nil,
        dim: Bool = true,
        title: CodexTUILine? = nil,
        right: CodexTUILine? = nil,
        foot: CodexTUILine? = nil,
        footR: CodexTUILine? = nil,
        body: [CodexTUILine],
        leftMargin: String = " "
    ) -> [String] {
        let w = max(8, width)
        let iw = max(2, w - 4)
        var out: [String] = []
        out.append(leftMargin + serialize(edge(top: true, width: w, color: color, dim: dim, left: title, right: right)))
        let side = serialize([.s("│", color: color, dim: dim)])
        for row in body {
            let padded = pad(row, to: iw)
            out.append("\(leftMargin)\(side) \(serialize(padded)) \(side)")
        }
        out.append(leftMargin + serialize(edge(top: false, width: w, color: color, dim: dim, left: foot, right: footR)))
        return out
    }

    static func serialize(_ line: CodexTUILine) -> String {
        var out = ""
        for seg in line {
            let safeText = sanitizeSegmentText(seg.text)
            guard !safeText.isEmpty else { continue }
            var codes: [String] = []
            if seg.bold { codes.append("1") }
            if seg.dim { codes.append("2") }
            if seg.italic { codes.append("3") }
            if seg.underline { codes.append("4") }
            if seg.inverse { codes.append("7") }
            if let c = seg.color {
                switch c {
                case .red: codes.append("31")
                case .green: codes.append("32")
                case .yellow: codes.append("33")
                case .blue: codes.append("34")
                case .accent, .magenta: codes.append("35")
                case .cyan: codes.append("36")
                }
            }
            let bgSeq = seg.bgRGB.map(CodexTUITints.sgrBG) ?? ""
            if codes.isEmpty && bgSeq.isEmpty {
                out += safeText
            } else {
                let sgr = codes.isEmpty ? "" : "\u{1B}[\(codes.joined(separator: ";"))m"
                out += sgr + bgSeq + safeText + "\u{1B}[0m"
            }
        }
        return out
    }
}

// MARK: - 16-Color ANSI Markdown + Code Block & Link Extractor

enum CodexTUIMarkdown {
    struct ExtractedCodeBlock: Equatable, Sendable {
        var number: Int
        var lang: String
        var code: String
    }

    struct ExtractedLink: Equatable, Sendable {
        var number: Int
        var label: String
        var url: String
    }

    struct RenderResult: Equatable, Sendable {
        var text: String
        var codeBlocks: [ExtractedCodeBlock]
        var links: [ExtractedLink]
    }

    private static let E = "\u{1B}["
    private static func bold(_ s: String) -> String { "\(E)1m\(s)\(E)22m" }
    private static func dim(_ s: String) -> String { "\(E)2m\(s)\(E)22m" }
    private static func italic(_ s: String) -> String { "\(E)3m\(s)\(E)23m" }
    private static func under(_ s: String) -> String { "\(E)4m\(s)\(E)24m" }
    private static func cyan(_ s: String) -> String { "\(E)36m\(s)\(E)39m" }
    private static func magenta(_ s: String) -> String { "\(E)35m\(s)\(E)39m" }
    private static func green(_ s: String) -> String { "\(E)32m\(s)\(E)39m" }
    private static func red(_ s: String) -> String { "\(E)31m\(s)\(E)39m" }

    static func render(
        _ markdown: String,
        blockBase: Int = 0,
        linkBase: Int = 0,
        tints: CodexTUITints = .ansi16
    ) -> RenderResult {
        var out: [String] = []
        var blocks: [ExtractedCodeBlock] = []
        var links: [ExtractedLink] = []
        var nextBlock = blockBase
        var nextLink = linkBase

        var openFence: String? = nil
        var currentLang = ""
        var currentCodeLines: [String] = []

        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for line in lines {
            if let fenceMatch = matchFence(line) {
                if openFence == nil {
                    openFence = fenceMatch.fence
                    currentLang = fenceMatch.info
                    currentCodeLines = []
                    nextBlock += 1
                    let langPrefix = currentLang.isEmpty ? "" : "\(currentLang) · "
                    let header = "\(dim("\(langPrefix)\(nextBlock)"))   \(magenta("[ copy ]"))"
                    out.append(header)
                } else if line.trimmingCharacters(in: .whitespaces).hasPrefix(openFence!) {
                    blocks.append(ExtractedCodeBlock(
                        number: nextBlock,
                        lang: currentLang,
                        code: currentCodeLines.joined(separator: "\n")
                    ))
                    openFence = nil
                    currentLang = ""
                    currentCodeLines = []
                } else {
                    currentCodeLines.append(line)
                    out.append(styleCodeLine(line, lang: currentLang, tints: tints))
                }
                continue
            }

            if openFence != nil {
                currentCodeLines.append(line)
                out.append(styleCodeLine(line, lang: currentLang, tints: tints))
                continue
            }

            if let heading = matchHeading(line) {
                out.append(bold(renderInline(heading, nextLink: &nextLink, links: &links)))
                continue
            }
            if isHorizontalRule(line) {
                out.append(dim(String(repeating: "─", count: 24)))
                continue
            }
            if let bullet = matchBullet(line) {
                out.append("\(bullet.indent)• \(renderInline(bullet.body, nextLink: &nextLink, links: &links))")
                continue
            }
            if let quote = matchBlockquote(line) {
                out.append(dim("│ ") + italic(renderInline(quote, nextLink: &nextLink, links: &links)))
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("|") && trimmed.hasSuffix("|") && trimmed.count >= 2 {
                if isTableSeparator(trimmed) { continue }
                let cells = trimmed.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false).map {
                    renderInline(String($0).trimmingCharacters(in: .whitespaces), nextLink: &nextLink, links: &links)
                }
                out.append(cells.joined(separator: dim("  │  ")))
                continue
            }

            out.append(renderInline(line, nextLink: &nextLink, links: &links))
        }

        if openFence != nil {
            blocks.append(ExtractedCodeBlock(
                number: nextBlock,
                lang: currentLang,
                code: currentCodeLines.joined(separator: "\n")
            ))
        }

        while let last = out.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            out.removeLast()
        }
        return RenderResult(text: out.joined(separator: "\n"), codeBlocks: blocks, links: links)
    }

    private static func styleCodeLine(_ line: String, lang: String, tints: CodexTUITints) -> String {
        let isDiff = lang.lowercased() == "diff" || lang.lowercased() == "patch"
        if isDiff {
            if line.hasPrefix("+") && !line.hasPrefix("+++") {
                let bg = tints.diffAddBG.map(CodexTUITints.sgrBG) ?? ""
                return "  " + bg + green(line) + (bg.isEmpty ? "" : "\u{1B}[0m")
            }
            if line.hasPrefix("-") && !line.hasPrefix("---") {
                let bg = tints.diffDelBG.map(CodexTUITints.sgrBG) ?? ""
                return "  " + bg + red(line) + (bg.isEmpty ? "" : "\u{1B}[0m")
            }
            if line.hasPrefix("@@") {
                return "  " + magenta(line)
            }
        }
        return "  " + cyan(line)
    }

    private static func renderInline(_ s: String, nextLink: inout Int, links: inout [ExtractedLink]) -> String {
        var held: [String] = []
        func hold(_ rendered: String) -> String {
            let idx = held.count
            held.append(rendered)
            return "\u{0000}\(idx)\u{0000}"
        }

        var t = s
        t = replaceRegex(t, pattern: #"`([^`]+)`"#) { match in
            hold(cyan(match[1]))
        }
        t = replaceRegex(t, pattern: #"\[([^\]]+)\]\((https?://[^)\s]+)\)"#) { match in
            let label = match[1]
            let url = match[2]
            nextLink += 1
            links.append(ExtractedLink(number: nextLink, label: label, url: url))
            return hold("\(under(label)) \(dim("[\(nextLink)]"))")
        }
        t = replaceRegex(t, pattern: #"https?://[^\s<>)"']+"#) { match in
            var url = match[0]
            var trailing = ""
            while let last = url.last, ".,;:!?".contains(last) {
                trailing = String(url.removeLast()) + trailing
            }
            nextLink += 1
            links.append(ExtractedLink(number: nextLink, label: url, url: url))
            return hold("\(under(url)) \(dim("[\(nextLink)]"))") + trailing
        }
        t = replaceRegex(t, pattern: #"\*\*([^*]+)\*\*"#) { bold($0[1]) }
        t = replaceRegex(t, pattern: #"__([^_]+)__"#) { bold($0[1]) }
        t = replaceRegex(t, pattern: #"(^|[^*\w])\*([^*\s][^*]*?)\*(?!\w)"#) { $0[1] + italic($0[2]) }
        t = replaceRegex(t, pattern: #"\u0000(\d+)\u0000"#) { match in
            guard let i = Int(match[1]), i < held.count else { return "" }
            return held[i]
        }
        return t
    }

    private static func replaceRegex(_ s: String, pattern: String, transform: ([String]) -> String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        let matches = regex.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return s }
        var out = ""
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            }
            var groups: [String] = []
            for g in 0..<m.numberOfRanges {
                let r = m.range(at: g)
                groups.append(r.location == NSNotFound ? "" : ns.substring(with: r))
            }
            out += transform(groups)
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            out += ns.substring(from: cursor)
        }
        return out
    }

    private static func matchFence(_ line: String) -> (fence: String, info: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") else { return nil }
        let ch = trimmed.first!
        var count = 0
        for c in trimmed {
            if c == ch { count += 1 } else { break }
        }
        let fence = String(repeating: ch, count: count)
        let info = trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
        return (fence, info)
    }

    private static func matchHeading(_ line: String) -> String? {
        guard line.hasPrefix("#") else { return nil }
        var count = 0
        for c in line {
            if c == "#" { count += 1 } else { break }
        }
        guard count >= 1 && count <= 6 else { return nil }
        let rest = line.dropFirst(count)
        guard rest.first == " " else { return nil }
        return String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
    }

    private static func isHorizontalRule(_ line: String) -> Bool {
        let compact = line.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3 else { return false }
        return compact.allSatisfy { $0 == "-" } || compact.allSatisfy { $0 == "*" } || compact.allSatisfy { $0 == "_" }
    }

    private static func matchBullet(_ line: String) -> (indent: String, body: String)? {
        var indent = ""
        var rest = line[...]
        while let first = rest.first, first == " " {
            indent.append(first)
            rest = rest.dropFirst()
        }
        guard let first = rest.first, first == "-" || first == "*" || first == "+" else { return nil }
        let after = rest.dropFirst()
        guard after.first == " " else { return nil }
        return (indent, String(after.dropFirst()))
    }

    private static func matchBlockquote(_ line: String) -> String? {
        let trimmed = line.drop(while: { $0 == " " })
        guard trimmed.first == ">" else { return nil }
        let after = trimmed.dropFirst()
        return after.first == " " ? String(after.dropFirst()) : String(after)
    }

    private static func isTableSeparator(_ trimmed: String) -> Bool {
        let inner = trimmed.dropFirst().dropLast()
        return !inner.isEmpty && inner.allSatisfy { " -:|".contains($0) }
    }
}

// MARK: - Slash Command Palette Catalog

struct CodexTUISlashSpec: Equatable, Sendable {
    var name: String
    var usage: String
    var summary: String
    var aliases: [String] = []
}

enum CodexTUISlashCatalog {
    static let commands: [CodexTUISlashSpec] = [
        CodexTUISlashSpec(name: "/new", usage: "/new", summary: "Start a fresh conversation thread"),
        CodexTUISlashSpec(name: "/resume", usage: "/resume", summary: "Pick a recent local Codex session"),
        CodexTUISlashSpec(name: "/model", usage: "/model [slug]", summary: "Pick model & reasoning effort"),
        CodexTUISlashSpec(name: "/effort", usage: "/effort [lvl]", summary: "Set reasoning effort (low/medium/high/xhigh/max/persistent)"),
        CodexTUISlashSpec(name: "/login", usage: "/login", summary: "Sign in with ChatGPT device code"),
        CodexTUISlashSpec(name: "/copy", usage: "/copy [N]", summary: "Copy code block N (or last reply)"),
        CodexTUISlashSpec(name: "/shot", usage: "/shot", summary: "Capture full scrollable screenshot", aliases: ["/screenshot"]),
        CodexTUISlashSpec(name: "/open", usage: "/open [N]", summary: "Open link N in an OPad browser tile"),
        CodexTUISlashSpec(name: "/stop", usage: "/stop", summary: "Stop the running Codex turn"),
        CodexTUISlashSpec(name: "/clear", usage: "/clear", summary: "Clear screen and redraw thread"),
        CodexTUISlashSpec(name: "/help", usage: "/help", summary: "Show keyboard shortcuts and commands"),
        CodexTUISlashSpec(name: "/exit", usage: "/exit", summary: "Return cleanly to shell", aliases: ["/quit", "/q"]),
    ]

    /// Returns matching commands when the composer holds a single-line `/...` prefix (and not `//...`).
    static func matches(for draft: String) -> [CodexTUISlashSpec] {
        guard draft.hasPrefix("/"), !draft.hasPrefix("//"), !draft.contains("\n") else { return [] }
        if draft.contains(" ") { return [] }
        let q = draft.lowercased()
        if q == "/" { return commands }
        return commands.filter { spec in
            spec.name.hasPrefix(q) || spec.aliases.contains(where: { $0.hasPrefix(q) })
        }
    }
}

// MARK: - Raw Terminal Keystroke Decoder

enum CodexTUIKey: Equatable, Sendable {
    case text(String)
    case paste(String)
    case enter
    case shiftEnter
    case backspace
    case deleteForward
    case tab
    case escape
    case up(shift: Bool)
    case down(shift: Bool)
    case left(shift: Bool, word: Bool)
    case right(shift: Bool, word: Bool)
    case home(shift: Bool)
    case end(shift: Bool)
    case ctrlA
    case ctrlC
    case ctrlD
    case ctrlE
    case ctrlK
    case ctrlL
    case ctrlO
    case ctrlU
    case ctrlW
    case ctrlX
}

struct CodexTUIKeyDecoder: Sendable {
    private var inBracketedPaste = false
    private var pasteBuffer = Data()
    private static let pasteStart = Data("\u{1B}[200~".utf8)
    private static let pasteEnd = Data("\u{1B}[201~".utf8)

    mutating func decode(_ data: Data) -> [CodexTUIKey] {
        guard !data.isEmpty else { return [] }
        var keys: [CodexTUIKey] = []
        var remaining = data

        while !remaining.isEmpty {
            if inBracketedPaste {
                if let endRange = remaining.range(of: Self.pasteEnd) {
                    pasteBuffer.append(remaining[remaining.startIndex..<endRange.lowerBound])
                    let text = String(decoding: pasteBuffer, as: UTF8.self)
                    pasteBuffer.removeAll(keepingCapacity: false)
                    inBracketedPaste = false
                    if !text.isEmpty { keys.append(.paste(text)) }
                    remaining = remaining[endRange.upperBound...]
                } else {
                    pasteBuffer.append(remaining)
                    break
                }
                continue
            }

            if let startRange = remaining.range(of: Self.pasteStart) {
                let prefix = remaining[remaining.startIndex..<startRange.lowerBound]
                if !prefix.isEmpty {
                    keys.append(contentsOf: decodeNonPaste(Data(prefix)))
                }
                inBracketedPaste = true
                pasteBuffer.removeAll(keepingCapacity: true)
                remaining = remaining[startRange.upperBound...]
                continue
            }

            keys.append(contentsOf: decodeNonPaste(remaining))
            break
        }
        return keys
    }

    private func decodeNonPaste(_ data: Data) -> [CodexTUIKey] {
        let bytes = Array(data)
        var out: [CodexTUIKey] = []
        var i = 0

        while i < bytes.count {
            let b = bytes[i]
            if b == 0x1B {
                if i + 1 >= bytes.count {
                    out.append(.escape)
                    i += 1
                    continue
                }
                let next = bytes[i + 1]
                if next == 0x0D || next == 0x0A {
                    out.append(.shiftEnter)
                    i += 2
                    continue
                }
                if next == 0x62 { // ESC b
                    out.append(.left(shift: false, word: true))
                    i += 2
                    continue
                }
                if next == 0x66 { // ESC f
                    out.append(.right(shift: false, word: true))
                    i += 2
                    continue
                }
                if next == 0x7F || next == 0x08 {
                    out.append(.ctrlW)
                    i += 2
                    continue
                }
                if next == 0x4F && i + 2 < bytes.count {
                    switch bytes[i + 2] {
                    case 0x41: out.append(.up(shift: false))
                    case 0x42: out.append(.down(shift: false))
                    case 0x43: out.append(.right(shift: false, word: false))
                    case 0x44: out.append(.left(shift: false, word: false))
                    case 0x48: out.append(.home(shift: false))
                    case 0x46: out.append(.end(shift: false))
                    default: break
                    }
                    i += 3
                    continue
                }
                if next == 0x5B {
                    var j = i + 2
                    while j < bytes.count && !(bytes[j] >= 0x40 && bytes[j] <= 0x7E) {
                        j += 1
                    }
                    if j < bytes.count {
                        let params = String(decoding: bytes[(i + 2)..<j], as: UTF8.self)
                        let finalByte = bytes[j]
                        if let key = parseCSI(params: params, finalByte: finalByte) {
                            out.append(key)
                        }
                        i = j + 1
                        continue
                    }
                }
                out.append(.escape)
                i += 1
                continue
            }

            switch b {
            case 0x01: out.append(.ctrlA); i += 1
            case 0x03: out.append(.ctrlC); i += 1
            case 0x04: out.append(.ctrlD); i += 1
            case 0x05: out.append(.ctrlE); i += 1
            case 0x08, 0x7F: out.append(.backspace); i += 1
            case 0x09: out.append(.tab); i += 1
            case 0x0A:
                if bytes.count > 1 {
                    out.append(.shiftEnter)
                } else {
                    out.append(.enter)
                }
                i += 1
            case 0x0B: out.append(.ctrlK); i += 1
            case 0x0C: out.append(.ctrlL); i += 1
            case 0x0D: out.append(.enter); i += 1
            case 0x0F: out.append(.ctrlO); i += 1
            case 0x15: out.append(.ctrlU); i += 1
            case 0x17: out.append(.ctrlW); i += 1
            case 0x18: out.append(.ctrlX); i += 1
            default:
                if b < 0x20 {
                    i += 1
                    continue
                }
                let start = i
                i += 1
                while i < bytes.count && bytes[i] >= 0x20 && bytes[i] != 0x7F && bytes[i] != 0x1B {
                    i += 1
                }
                let text = String(decoding: bytes[start..<i], as: UTF8.self)
                if !text.isEmpty { out.append(.text(text)) }
            }
        }
        return out
    }

    private func parseCSI(params: String, finalByte: UInt8) -> CodexTUIKey? {
        let parts = params.split(separator: ";").compactMap { Int($0) }
        let mod = parts.count >= 2 ? parts[1] : 1
        let modMask = max(0, mod - 1)
        let shift = (modMask & 1) != 0
        let word = (modMask & 2) != 0 || (modMask & 4) != 0

        switch finalByte {
        case 0x41: return .up(shift: shift)
        case 0x42: return .down(shift: shift)
        case 0x43: return .right(shift: shift, word: word)
        case 0x44: return .left(shift: shift, word: word)
        case 0x48: return .home(shift: shift)
        case 0x46: return .end(shift: shift)
        case 0x75:
            if parts.first == 13 && (shift || word) { return .shiftEnter }
            return nil
        case 0x7E:
            switch parts.first {
            case 1, 7: return .home(shift: shift)
            case 3: return .deleteForward
            case 4, 8: return .end(shift: shift)
            case 27:
                if parts.count >= 3 && parts[2] == 13 { return .shiftEnter }
                return nil
            default: return nil
            }
        default:
            return nil
        }
    }
}

// MARK: - Codex ANSI TUI Pure State Machine & Main-Screen Renderer

struct CodexTUIFrame: Equatable, Sendable {
    /// Complete ANSI byte string to feed atomically into SwiftTerm (`view.feed(text:)`).
    var ansiOutput: String
    /// Side-effect actions requested by user input or turn transitions.
    var actions: [CodexTUIAction] = []
    /// Pinned bottom live pane ANSI stream when `splitLivePane == true` (empty in single-pane mode).
    var livePaneANSI: String = ""
    /// Exact visible row count of the pinned bottom live pane when `splitLivePane == true`.
    var livePaneRows: Int = 0
    /// Signals the host terminal view to snap scrollback to the bottom (prompt submit, `/new`, `/clear`).
    var scrollTranscriptToBottom: Bool = false
}

enum CodexTUIAction: Equatable, Sendable {
    case sendPrompt(text: String, interruptActive: Bool)
    case stopActiveTurn
    case newThread
    case startLogin
    case openURL(String)
    case copyText(String, notice: String)
    case requestResumeList
    case selectResumeThread(id: String)
    case selectModel(slug: String, effort: String?)
    case requestModelCatalogRefresh
    case captureLongScreenshot
    case exitToShell
}

struct CodexTUISessionEntry: Equatable, Sendable {
    var id: String
    var title: String
    var updatedLabel: String
}

struct CodexTUIState: Sendable {
    struct ToolStep: Equatable, Sendable {
        var id: String
        var tool: String
        var arg: String
        var output: String
        var failed: Bool
        var startedAt: TimeInterval
        var durationMs: Int?
    }

    struct TurnReceipt: Equatable, Sendable {
        var durationSec: Double
        var steps: Int
        var files: Int
        var tools: [String]
        var tokens: Int?
        var spark: [Int]
        var stopped: Bool
        var failed: Bool
        var modelName: String? = nil
    }

    enum TranscriptItem: Equatable, Sendable {
        case header(cwd: String, phase: Double)
        case user(text: String)
        case assistant(text: String, blockBase: Int, linkBase: Int)
        case fold(steps: [ToolStep], turnFailed: Bool = false)
        case receipt(TurnReceipt)
        case badge(String)
        case note(String)
        case error(String)
    }

    struct QueuedPrompt: Equatable, Sendable {
        var id: UUID = UUID()
        var text: String
        var queuedAt: TimeInterval
        var sendingNow: Bool = false
    }

    enum Overlay: Equatable, Sendable {
        case none
        case login(url: String, code: String?, running: Bool)
        case resumePicker(sessions: [CodexTUISessionEntry], selected: Int)
        case modelPicker(selected: Int, scrollTop: Int, draftEffort: String?)
    }

    // Geometry & Appearance
    var cols: Int
    var rows: Int
    var cwd: String
    var modelCatalog: CodexModelCatalog = .fallback
    var modelSlug: String
    var reasoningEffort: String? = nil
    var modelName: String { CodexPathFormatter.displayModel(modelSlug, catalog: modelCatalog.models) }
    var tints: CodexTUITints
    var threadId: String? = nil
    /// When true, renders scrollable transcript into `ansiOutput` and pinned live chrome/composer into `livePaneANSI`.
    var splitLivePane: Bool = false

    // Transcript & Live Turn
    private(set) var items: [TranscriptItem] = []
    private(set) var emittedItemCount: Int = 0
    private(set) var staticLineCount: Int = 0
    private(set) var liveLineCount: Int = 0
    /// Sticky minimum live-region height so shrinking overlays/composer/turns
    /// never leave the bottom-anchored composer floating mid-screen with blank rows underneath.
    private(set) var liveFloor: Int = 0
    private(set) var cursorParked: Bool = false
    private(set) var lastParkedCursor: (row: Int, col: Int)? = nil
    private var lastTopLiveLines: [String] = []

    // Code block & link registries for /copy [N] and /open [N]
    private(set) var codeBlocks: [CodexTUIMarkdown.ExtractedCodeBlock] = []
    private(set) var links: [CodexTUIMarkdown.ExtractedLink] = []
    private(set) var lastAssistantPlainText: String? = nil

    // Live Turn Streaming State
    private(set) var isRunningTurn: Bool = false
    private(set) var turnStartedAt: TimeInterval? = nil
    /// Tracks the last failure message emitted for the current/just-finished turn so Codex's paired
    /// `error` + `turn.failed` JSONL events never render two duplicate red error lines & receipts.
    private var lastTurnFailureMessage: String? = nil
    private(set) var liveAssistantText: String = ""
    private(set) var liveSteps: [ToolStep] = []
    private(set) var liveFilesTouched: Set<String> = []
    private(set) var liveActivityBuckets: [Int] = Array(repeating: 0, count: 6)
    private(set) var stepsExpanded: Bool = false
    private(set) var tick: Int = 0
    /// True on a fresh screen (or after `/new` / `/clear`) until the first turn or static transcript item freezes
    /// the hero header into scrollback so native SwiftTerm scrollback stays 100% pristine and idle CPU drops to 0%.
    private(set) var heroLive: Bool = true
    var isHeroAnimating: Bool { heroLive && !isRunningTurn }
    var shaderPhase: Double { Double(tick) * 0.22 }
    private var cachedHeroShader: (width: Int, tick: Int, palette: SetupShaderPalette, rows: [String])? = nil
    private var cachedRibbonShader: (tick: Int, palette: SetupShaderPalette, row: String)? = nil

    // Composer, Palette, Outbox, Overlays
    private(set) var editor = CodexTUIEditor()
    private(set) var paletteSelected: Int = 0
    private(set) var paletteDismissedForDraft: String? = nil
    private(set) var outbox: [QueuedPrompt] = []
    private(set) var overlay: Overlay = .none
    private var lastCtrlCAt: TimeInterval? = nil
    private var keyDecoder = CodexTUIKeyDecoder()

    static let syncStart = "\u{1B}[?2026h"
    static let syncEnd = "\u{1B}[?2026l"
    static let cursorHide = "\u{1B}[?25l"
    static let cursorShow = "\u{1B}[?25h"
    static let cursorSave = "\u{1B}7"
    static let cursorRestore = "\u{1B}8"
    static let bracketedPasteOn = "\u{1B}[?2004h"
    static let bracketedPasteOff = "\u{1B}[?2004l"
    static let shownStepsLimit = 4
    static let sendNowBounceSeconds: TimeInterval = 0.060

    private static let spinnerGlyphs = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    private static let waveBars = ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]
    private static let codexWordmarkRows = [
        "█▀▀▀ █▀▀█ █▀▀▄ █▀▀▀ █  █",
        "█    █  █ █  █ █▀▀  ▄▀▀▄",
        "▀▀▀▀ ▀▀▀▀ ▀▀▀  ▀▀▀▀ ▀  ▀"
    ]
    static let codexCLIVersion = "0.177.1"

    init(
        cols: Int,
        rows: Int,
        cwd: String = "/workspace",
        model: String? = nil,
        reasoningEffort: String? = nil,
        catalog: CodexModelCatalog = .fallback,
        tints: CodexTUITints = .ansi16,
        splitLivePane: Bool = false
    ) {
        self.cols = max(20, cols)
        self.rows = max(8, rows)
        self.cwd = CodexPathFormatter.abbreviate(cwd)
        self.modelCatalog = catalog
        self.modelSlug = CodexCommandBuilder.resolvedModel(model)
        self.reasoningEffort = CodexCommandBuilder.sanitizedEffort(reasoningEffort)
        self.tints = tints
        self.splitLivePane = splitLivePane
    }

    var cardWidth: Int { max(16, cols - 2) }

    var activePaletteMatches: [CodexTUISlashSpec] {
        guard overlay == .none else { return [] }
        if paletteDismissedForDraft == editor.value { return [] }
        return CodexTUISlashCatalog.matches(for: editor.value)
    }

    // MARK: - Lifecycle

    /// Initial launch frame: clears screen, enables bracketed paste, emits opening header + bottom-anchored composer.
    mutating func startFrame(clearScreen: Bool = true) -> CodexTUIFrame {
        items = []
        heroLive = true
        resetRenderCounters()
        let prefix = (clearScreen ? "\u{1B}[2J\u{1B}[3J\u{1B}[H" : "\r\n") + Self.bracketedPasteOn
        return renderIncremental(extraPrefix: prefix, actions: [], scrollToBottom: true, forceLivePaneEmit: true)
    }

    /// Cleanly erases the live region while keeping finalized conversation in SwiftTerm scrollback.
    mutating func renderExitSequence() -> String {
        var out = Self.syncStart + Self.cursorHide
        out += eraseLiveRegion()
        out += Self.bracketedPasteOff + Self.cursorShow + Self.syncEnd
        liveLineCount = 0
        liveFloor = 0
        lastTopLiveLines = []
        cursorParked = false
        lastParkedCursor = nil
        return out
    }

    /// Full clean redraw on debounced split-pane resize or live theme switch.
    /// In `splitLivePane` mode, height-only changes (when the pinned bottom pane grows/shrinks)
    /// update `rows` and refresh the pinned pane without clearing or disturbing transcript scrollback.
    mutating func handleResize(cols newCols: Int, rows newRows: Int) -> CodexTUIFrame {
        let clampedCols = max(20, newCols)
        let clampedRows = max(8, newRows)
        if splitLivePane && clampedCols == cols {
            rows = clampedRows
            return renderIncremental(actions: [], forceLivePaneEmit: true)
        }
        cols = clampedCols
        rows = clampedRows
        return fullRedraw()
    }

    mutating func updateTheme(tints newTints: CodexTUITints) -> CodexTUIFrame {
        tints = newTints
        return fullRedraw()
    }

    private mutating func resetRenderCounters() {
        emittedItemCount = 0
        staticLineCount = 0
        liveLineCount = 0
        liveFloor = 0
        lastTopLiveLines = []
        cursorParked = false
        lastParkedCursor = nil
    }

    mutating func fullRedraw() -> CodexTUIFrame {
        resetRenderCounters()
        return renderIncremental(extraPrefix: "\u{1B}[2J\u{1B}[3J\u{1B}[H", actions: [], forceLivePaneEmit: true)
    }

    // MARK: - External State Sync (Auth / Sessions / Notes)

    mutating func setLoginOverlay(url: String?, code: String?, running: Bool) -> CodexTUIFrame {
        overlay = .login(url: url ?? CodexDeviceAuthParser.defaultVerificationURL, code: code, running: running)
        return renderIncremental(actions: [])
    }

    mutating func dismissLoginOverlay(authenticated: Bool) -> CodexTUIFrame {
        let closedLogin: Bool
        if case .login = overlay {
            overlay = .none
            closedLogin = true
        } else {
            closedLogin = false
        }
        if authenticated {
            items.append(.note("Signed in with ChatGPT — ready to code."))
        }
        return renderIncremental(actions: [], allowScrolledRefill: closedLogin)
    }

    mutating func showResumePicker(sessions: [CodexTUISessionEntry]) -> CodexTUIFrame {
        if sessions.isEmpty {
            overlay = .none
            items.append(.note("No previous local Codex sessions found yet."))
        } else {
            overlay = .resumePicker(sessions: sessions, selected: 0)
        }
        return renderIncremental(actions: [])
    }

    mutating func updateModelCatalog(_ catalog: CodexModelCatalog) -> CodexTUIFrame {
        guard !catalog.models.isEmpty else { return CodexTUIFrame(ansiOutput: "", actions: []) }
        modelCatalog = catalog
        if let effort = reasoningEffort {
            reasoningEffort = catalog.clampedEffort(effort, for: modelSlug)
        }
        if case .modelPicker(let sel, let top, let draftEff) = overlay {
            let clampedSel = min(max(0, sel), max(0, catalog.models.count - 1))
            let chosenSlug = catalog.models[clampedSel].slug
            let clampedEff = catalog.clampedEffort(draftEff ?? reasoningEffort, for: chosenSlug)
                ?? catalog.models[clampedSel].defaultEffort
                ?? catalog.models[clampedSel].supportedEfforts.first
            let clampedTop = min(top, max(0, catalog.models.count - modelPickerMaxVisibleRows))
            overlay = .modelPicker(selected: clampedSel, scrollTop: clampedTop, draftEffort: clampedEff)
        }
        return renderIncremental(actions: [])
    }

    private var pinnedMaxRows: Int {
        max(10, min(22, max(rows, 16) / 2 + 4))
    }

    private var modelPickerMaxVisibleRows: Int {
        if splitLivePane {
            return min(6, max(3, pinnedMaxRows - 9))
        }
        return min(8, max(3, rows - 10))
    }

    mutating func appendNote(_ text: String) -> CodexTUIFrame {
        items.append(.note(text))
        return renderIncremental(actions: [])
    }

    mutating func appendError(_ text: String) -> CodexTUIFrame {
        items.append(.error(text))
        return renderIncremental(actions: [])
    }

    mutating func advanceTick() -> CodexTUIFrame {
        tick &+= 1
        return renderIncremental(actions: [])
    }

    // MARK: - Codex JSONL Stream Events

    mutating func beginTurn(prompt: String, now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> CodexTUIFrame {
        items.append(.user(text: prompt))
        isRunningTurn = true
        turnStartedAt = now
        lastTurnFailureMessage = nil
        liveAssistantText = ""
        liveSteps = []
        liveFilesTouched = []
        liveActivityBuckets = Array(repeating: 0, count: 6)
        return renderIncremental(actions: [], scrollToBottom: true)
    }

    mutating func applyCodexEvent(_ event: CodexEvent, now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> CodexTUIFrame {
        var actions: [CodexTUIAction] = []
        switch event {
        case .threadStarted(let tid):
            threadId = tid

        case .turnStarted:
            lastTurnFailureMessage = nil
            if !isRunningTurn {
                isRunningTurn = true
                turnStartedAt = now
            }

        case .itemStarted(let item), .itemUpdated(let item), .itemCompleted(let item):
            let completed: Bool
            if case .itemCompleted = event { completed = true } else { completed = false }
            bumpActivityBucket(now: now)
            applyStreamItem(item, completed: completed, now: now)

        case .turnCompleted(let usage):
            if !isRunningTurn && lastTurnFailureMessage != nil {
                return CodexTUIFrame(ansiOutput: "", actions: [])
            }
            finalizeTurn(usage: usage, stopped: false, errorMessage: nil, now: now, actions: &actions)

        case .turnFailed(let message), .error(let message):
            let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !isRunningTurn && lastTurnFailureMessage != nil {
                if case .turnFailed = event {
                    return CodexTUIFrame(ansiOutput: "", actions: [])
                }
                if lastTurnFailureMessage == normalized {
                    return CodexTUIFrame(ansiOutput: "", actions: [])
                }
            }
            lastTurnFailureMessage = normalized
            finalizeTurn(usage: nil, stopped: false, errorMessage: message, now: now, actions: &actions)

        case .ignored:
            return CodexTUIFrame(ansiOutput: "", actions: [])
        }
        let turnEnded: Bool
        switch event {
        case .turnCompleted, .turnFailed, .error:
            turnEnded = true
        default:
            turnEnded = false
        }
        return renderIncremental(actions: actions, allowScrolledRefill: turnEnded)
    }

    mutating func handleTurnStopped(now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> CodexTUIFrame {
        var actions: [CodexTUIAction] = []
        let wasRunning = isRunningTurn
        if isRunningTurn {
            finalizeTurn(usage: nil, stopped: true, errorMessage: nil, now: now, actions: &actions)
        }
        return renderIncremental(actions: actions, allowScrolledRefill: wasRunning)
    }

    private mutating func bumpActivityBucket(now: TimeInterval) {
        let elapsed = max(0, now - (turnStartedAt ?? now))
        let bucket = min(liveActivityBuckets.count - 1, Int(elapsed / 1.5))
        liveActivityBuckets[bucket] += 1
    }

    private mutating func applyStreamItem(_ item: CodexStreamItem, completed: Bool, now: TimeInterval) {
        switch item {
        case .agentMessage(_, let text):
            if !text.isEmpty {
                liveAssistantText = text
            }
        case .reasoning:
            break
        case .commandExecution(let id, let command, let output, let exitCode, let status):
            let cleanCommand = CodexTUICard.collapseInline(command)
            let tool = Self.classifyCommandTool(cleanCommand)
            let isDone = completed || status != .inProgress
            let failed = (exitCode ?? 0) != 0 || status == .failed
            if let idx = liveSteps.firstIndex(where: { $0.id == id }) {
                if !cleanCommand.isEmpty { liveSteps[idx].arg = cleanCommand }
                if !output.isEmpty { liveSteps[idx].output = output }
                liveSteps[idx].failed = failed
                if isDone && liveSteps[idx].durationMs == nil {
                    liveSteps[idx].durationMs = max(1, Int(((now - liveSteps[idx].startedAt) * 1000).rounded()))
                }
            } else {
                liveSteps.append(ToolStep(
                    id: id,
                    tool: tool,
                    arg: cleanCommand,
                    output: output,
                    failed: failed,
                    startedAt: now,
                    durationMs: isDone ? 1 : nil
                ))
            }
        case .fileChange(let id, let summary, let status):
            let isDone = completed || status != .inProgress
            let failed = status == .failed
            for part in summary.split(separator: ",") {
                let cleaned = part.trimmingCharacters(in: .whitespaces)
                if !cleaned.isEmpty { liveFilesTouched.insert(cleaned) }
            }
            if let idx = liveSteps.firstIndex(where: { $0.id == id }) {
                liveSteps[idx].arg = summary
                liveSteps[idx].failed = failed
                if isDone && liveSteps[idx].durationMs == nil {
                    liveSteps[idx].durationMs = max(1, Int(((now - liveSteps[idx].startedAt) * 1000).rounded()))
                }
            } else {
                liveSteps.append(ToolStep(
                    id: id,
                    tool: "Edit",
                    arg: summary,
                    output: "",
                    failed: failed,
                    startedAt: now,
                    durationMs: isDone ? 1 : nil
                ))
            }
        case .other:
            break
        }
    }

    private mutating func finalizeTurn(
        usage: CodexTurnUsage?,
        stopped: Bool,
        errorMessage: String?,
        now: TimeInterval,
        actions: inout [CodexTUIAction]
    ) {
        let elapsed = max(0.1, now - (turnStartedAt ?? now))
        let finishedSteps: [ToolStep] = liveSteps.map { step in
            var copy = step
            if copy.durationMs == nil {
                copy.durationMs = max(1, Int(((now - copy.startedAt) * 1000).rounded()))
            }
            return copy
        }
        if !finishedSteps.isEmpty {
            items.append(.fold(steps: finishedSteps, turnFailed: errorMessage != nil))
        }
        let finalReply = liveAssistantText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !finalReply.isEmpty {
            let blockBase = codeBlocks.count
            let linkBase = links.count
            let md = CodexTUIMarkdown.render(finalReply, blockBase: blockBase, linkBase: linkBase, tints: tints)
            codeBlocks.append(contentsOf: md.codeBlocks)
            links.append(contentsOf: md.links)
            lastAssistantPlainText = finalReply
            items.append(.assistant(text: finalReply, blockBase: blockBase, linkBase: linkBase))
        }
        if let errorMessage, !errorMessage.isEmpty {
            items.append(.error(errorMessage))
        }

        let uniqueTools = Self.uniqueOrdered(finishedSteps.map(\.tool))
        let totalTokens = usage.map { $0.inputTokens + $0.outputTokens }
        let receipt = TurnReceipt(
            durationSec: elapsed,
            steps: finishedSteps.count,
            files: liveFilesTouched.count,
            tools: uniqueTools,
            tokens: (totalTokens ?? 0) > 0 ? totalTokens : nil,
            spark: liveActivityBuckets,
            stopped: stopped,
            failed: errorMessage != nil,
            modelName: modelName
        )
        items.append(.receipt(receipt))

        isRunningTurn = false
        turnStartedAt = nil
        liveAssistantText = ""
        liveSteps = []
        liveFilesTouched = []

        // Auto-drain next queued prompt cleanly
        if !stopped, !outbox.isEmpty {
            let next = outbox.removeFirst()
            items.append(.user(text: next.text))
            isRunningTurn = true
            turnStartedAt = now
            liveActivityBuckets = Array(repeating: 0, count: 6)
            actions.append(.sendPrompt(text: next.text, interruptActive: false))
        }
    }

    // MARK: - Key Input Processing

    mutating func handleRawInput(_ data: Data, now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> CodexTUIFrame {
        let decoded = keyDecoder.decode(data)
        guard !decoded.isEmpty else { return CodexTUIFrame(ansiOutput: "", actions: []) }
        let prevOverlay = overlay
        let hadPalette = !activePaletteMatches.isEmpty
        let maxComposerRows = max(1, min(8, rows - 6))
        let prevComposerRows = editor.visibleLayout(width: composerTextWidth, maxRows: maxComposerRows).visibleRows.count
        var actions: [CodexTUIAction] = []
        var needsFullRedraw = false
        for key in decoded {
            processKey(key, now: now, actions: &actions, needsFullRedraw: &needsFullRedraw)
        }
        if actions.contains(.exitToShell) {
            let exitSeq = renderExitSequence()
            return CodexTUIFrame(ansiOutput: exitSeq, actions: actions)
        }
        let sentPrompt = actions.contains {
            if case .sendPrompt = $0 { return true }
            return false
        }
        if needsFullRedraw {
            resetRenderCounters()
            return renderIncremental(
                extraPrefix: "\u{1B}[2J\u{1B}[3J\u{1B}[H",
                actions: actions,
                scrollToBottom: true,
                forceLivePaneEmit: true
            )
        }
        let nextComposerRows = editor.visibleLayout(width: composerTextWidth, maxRows: maxComposerRows).visibleRows.count
        let closedOverlay = (prevOverlay != .none && overlay == .none)
        let closedPalette = (hadPalette && activePaletteMatches.isEmpty)
        let largeComposerShrink = (prevComposerRows - nextComposerRows) > 6
        return renderIncremental(
            actions: actions,
            allowScrolledRefill: closedOverlay || closedPalette || largeComposerShrink,
            scrollToBottom: sentPrompt
        )
    }

    private var composerTextWidth: Int {
        max(8, cardWidth - 6)
    }

    private mutating func processKey(
        _ key: CodexTUIKey,
        now: TimeInterval,
        actions: inout [CodexTUIAction],
        needsFullRedraw: inout Bool
    ) {
        switch overlay {
        case .login(let url, let code, _):
            switch key {
            case .escape:
                overlay = .none
            case .enter:
                actions.append(.openURL(url))
            case .ctrlC:
                if let code {
                    actions.append(.copyText(code, notice: "Copied code \(code)"))
                } else {
                    overlay = .none
                }
            case .ctrlD:
                actions.append(.exitToShell)
            default:
                break
            }
            return

        case .resumePicker(let sessions, let selected):
            switch key {
            case .escape:
                overlay = .none
            case .up:
                let next = sessions.isEmpty ? 0 : (selected - 1 + sessions.count) % sessions.count
                overlay = .resumePicker(sessions: sessions, selected: next)
            case .down:
                let next = sessions.isEmpty ? 0 : (selected + 1) % sessions.count
                overlay = .resumePicker(sessions: sessions, selected: next)
            case .enter:
                if selected >= 0 && selected < sessions.count {
                    let chosen = sessions[selected]
                    threadId = chosen.id
                    overlay = .none
                    items.append(.note("Resumed session \(chosen.id.prefix(8)) · \(chosen.title)"))
                    actions.append(.selectResumeThread(id: chosen.id))
                } else {
                    overlay = .none
                }
            case .ctrlD:
                actions.append(.exitToShell)
            default:
                break
            }
            return

        case .modelPicker(let selected, let scrollTop, let draftEffort):
            let models = modelCatalog.models
            guard !models.isEmpty else {
                overlay = .none
                return
            }
            let maxVis = modelPickerMaxVisibleRows
            func moveSelection(_ nextSel: Int) {
                let clamped = (nextSel + models.count) % models.count
                var nextTop = scrollTop
                if clamped < nextTop {
                    nextTop = clamped
                } else if clamped >= nextTop + maxVis {
                    nextTop = clamped - maxVis + 1
                }
                nextTop = max(0, min(nextTop, max(0, models.count - maxVis)))
                let opt = models[clamped]
                let eff = modelCatalog.clampedEffort(draftEffort ?? reasoningEffort, for: opt.slug)
                    ?? opt.defaultEffort
                    ?? opt.supportedEfforts.first
                overlay = .modelPicker(selected: clamped, scrollTop: nextTop, draftEffort: eff)
            }
            func cycleEffort(_ delta: Int) {
                let opt = models[min(max(0, selected), models.count - 1)]
                let levels = opt.supportedEfforts.isEmpty ? CodexModelCatalog.fallbackEfforts : opt.supportedEfforts
                guard !levels.isEmpty else { return }
                let cur = draftEffort ?? opt.defaultEffort ?? levels[0]
                let idx = levels.firstIndex(where: { $0.lowercased() == cur.lowercased() }) ?? 0
                let nextIdx = (idx + delta + levels.count) % levels.count
                overlay = .modelPicker(selected: selected, scrollTop: scrollTop, draftEffort: levels[nextIdx])
            }
            switch key {
            case .escape:
                overlay = .none
            case .up:
                moveSelection(selected - 1)
            case .down:
                moveSelection(selected + 1)
            case .left:
                cycleEffort(-1)
            case .right, .tab:
                cycleEffort(1)
            case .enter:
                let opt = models[min(max(0, selected), models.count - 1)]
                let chosenEffort = modelCatalog.clampedEffort(draftEffort, for: opt.slug)
                modelSlug = opt.slug
                reasoningEffort = chosenEffort
                overlay = .none
                let effLabel = chosenEffort.map { " · \($0)" } ?? ""
                items.append(.badge("Switched to \(opt.displayName)\(effLabel)"))
                actions.append(.selectModel(slug: opt.slug, effort: chosenEffort))
            case .ctrlD:
                actions.append(.exitToShell)
            default:
                break
            }
            return

        case .none:
            break
        }

        let palette = activePaletteMatches
        switch key {
        case .ctrlO:
            stepsExpanded.toggle()
            needsFullRedraw = true
            return

        case .ctrlC:
            if let selected = editor.selectedText(), !selected.isEmpty {
                actions.append(.copyText(selected, notice: "Copied selection"))
                return
            }
            if isRunningTurn {
                actions.append(.stopActiveTurn)
                lastCtrlCAt = now
                return
            }
            if !editor.isEmpty {
                editor.clear()
                lastCtrlCAt = now
                return
            }
            if let prev = lastCtrlCAt, (now - prev) <= 1.5 {
                actions.append(.exitToShell)
            } else {
                lastCtrlCAt = now
                items.append(.note("Press Ctrl+C again or Ctrl+D to exit to shell."))
            }
            return

        case .ctrlD:
            if editor.isEmpty {
                actions.append(.exitToShell)
            } else {
                editor.deleteForward()
            }
            return

        case .ctrlX:
            if let cut = editor.cutSelection(), !cut.isEmpty {
                actions.append(.copyText(cut, notice: "Cut selection"))
            }
            return

        case .escape:
            if !palette.isEmpty {
                paletteDismissedForDraft = editor.value
                paletteSelected = 0
            } else if isRunningTurn {
                actions.append(.stopActiveTurn)
            }
            return

        case .tab:
            if !palette.isEmpty {
                let idx = min(paletteSelected, palette.count - 1)
                editor.setText(palette[idx].name + " ", cursorAtEnd: true)
                paletteSelected = 0
                paletteDismissedForDraft = nil
            }
            return

        case .up(let shift):
            if !shift && !palette.isEmpty {
                paletteSelected = (paletteSelected - 1 + palette.count) % palette.count
                return
            }
            editor.moveUp(select: shift, width: composerTextWidth)
            return

        case .down(let shift):
            if !shift && !palette.isEmpty {
                paletteSelected = (paletteSelected + 1) % palette.count
                return
            }
            editor.moveDown(select: shift, width: composerTextWidth)
            return

        case .left(let shift, let word):
            if word { editor.moveWordLeft(select: shift) } else { editor.moveLeft(select: shift) }
            return

        case .right(let shift, let word):
            if word { editor.moveWordRight(select: shift) } else { editor.moveRight(select: shift) }
            return

        case .home(let shift):
            editor.moveRowStart(select: shift, width: composerTextWidth)
            return

        case .ctrlA:
            editor.moveRowStart(select: false, width: composerTextWidth)
            return

        case .end(let shift):
            editor.moveRowEnd(select: shift, width: composerTextWidth)
            return

        case .ctrlE:
            editor.moveRowEnd(select: false, width: composerTextWidth)
            return

        case .ctrlK:
            editor.killToEnd(width: composerTextWidth)
            return

        case .ctrlL:
            needsFullRedraw = true
            return

        case .ctrlU:
            editor.killToStart(width: composerTextWidth)
            return

        case .ctrlW:
            editor.deleteWordLeft()
            return

        case .backspace:
            editor.backspace()
            paletteSelected = 0
            paletteDismissedForDraft = nil
            return

        case .deleteForward:
            editor.deleteForward()
            return

        case .shiftEnter:
            editor.insertNewline()
            return

        case .paste(let text):
            editor.insert(text)
            paletteDismissedForDraft = nil
            return

        case .text(let str):
            editor.insert(str)
            paletteSelected = 0
            paletteDismissedForDraft = nil
            return

        case .enter:
            handleSubmit(now: now, palette: palette, actions: &actions, needsFullRedraw: &needsFullRedraw)
            return
        }
    }

    private mutating func handleSubmit(
        now: TimeInterval,
        palette: [CodexTUISlashSpec],
        actions: inout [CodexTUIAction],
        needsFullRedraw: inout Bool
    ) {
        let raw = editor.value
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Empty composer Enter while running + queued follow-up -> interrupt & send now (60ms bounce guard)
        if trimmed.isEmpty {
            if isRunningTurn, let first = outbox.first, !first.sendingNow, (now - first.queuedAt) >= Self.sendNowBounceSeconds {
                let next = outbox.removeFirst()
                items.append(.user(text: next.text))
                isRunningTurn = true
                turnStartedAt = now
                liveAssistantText = ""
                liveSteps = []
                liveFilesTouched = []
                liveActivityBuckets = Array(repeating: 0, count: 6)
                actions.append(.sendPrompt(text: next.text, interruptActive: true))
            }
            return
        }

        if !palette.isEmpty {
            let idx = min(paletteSelected, palette.count - 1)
            let chosen = palette[idx].name
            editor.clear()
            paletteSelected = 0
            paletteDismissedForDraft = nil
            runSlashCommand(chosen, arg: "", actions: &actions, needsFullRedraw: &needsFullRedraw)
            return
        }

        if trimmed.hasPrefix("//") {
            let literal = String(trimmed.dropFirst())
            editor.commitToHistory(trimmed)
            editor.clear()
            enqueueOrSendPrompt(literal, now: now, actions: &actions)
            return
        }

        if trimmed.hasPrefix("/") {
            let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            let cmd = String(parts[0]).lowercased()
            let arg = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
            if CodexTUISlashCatalog.commands.contains(where: { $0.name == cmd || $0.aliases.contains(cmd) }) {
                editor.clear()
                paletteSelected = 0
                paletteDismissedForDraft = nil
                runSlashCommand(cmd, arg: arg, actions: &actions, needsFullRedraw: &needsFullRedraw)
                return
            }
        }

        editor.commitToHistory(trimmed)
        editor.clear()
        paletteSelected = 0
        paletteDismissedForDraft = nil
        enqueueOrSendPrompt(trimmed, now: now, actions: &actions)
    }

    private mutating func enqueueOrSendPrompt(_ text: String, now: TimeInterval, actions: inout [CodexTUIAction]) {
        if isRunningTurn {
            outbox.append(QueuedPrompt(text: text, queuedAt: now))
        } else {
            items.append(.user(text: text))
            isRunningTurn = true
            turnStartedAt = now
            liveAssistantText = ""
            liveSteps = []
            liveFilesTouched = []
            liveActivityBuckets = Array(repeating: 0, count: 6)
            actions.append(.sendPrompt(text: text, interruptActive: false))
        }
    }

    private mutating func runSlashCommand(
        _ cmd: String,
        arg: String,
        actions: inout [CodexTUIAction],
        needsFullRedraw: inout Bool
    ) {
        switch cmd {
        case "/exit", "/quit", "/q":
            actions.append(.exitToShell)

        case "/new":
            isRunningTurn = false
            turnStartedAt = nil
            liveAssistantText = ""
            liveSteps = []
            liveFilesTouched = []
            outbox = []
            threadId = nil
            codeBlocks = []
            links = []
            lastAssistantPlainText = nil
            items = []
            heroLive = true
            actions.append(.newThread)
            needsFullRedraw = true

        case "/clear":
            items = []
            heroLive = true
            needsFullRedraw = true

        case "/stop":
            if isRunningTurn {
                actions.append(.stopActiveTurn)
            } else {
                items.append(.note("No active turn to stop."))
            }

        case "/login":
            overlay = .login(url: CodexDeviceAuthParser.defaultVerificationURL, code: nil, running: true)
            actions.append(.startLogin)

        case "/resume":
            actions.append(.requestResumeList)

        case "/model":
            let parts = arg.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if parts.isEmpty {
                openModelPicker()
                actions.append(.requestModelCatalogRefresh)
            } else {
                let rawSlug = parts[0]
                let resolvedSlug = modelCatalog.option(for: rawSlug)?.slug ?? rawSlug
                let requestedEffort = parts.count > 1 ? parts[1] : reasoningEffort
                let finalEffort = modelCatalog.clampedEffort(requestedEffort, for: resolvedSlug)
                modelSlug = resolvedSlug
                reasoningEffort = finalEffort
                overlay = .none
                let disp = CodexPathFormatter.displayModel(resolvedSlug, catalog: modelCatalog.models)
                let effLabel = finalEffort.map { " · \($0)" } ?? ""
                items.append(.badge("Switched to \(disp)\(effLabel)"))
                actions.append(.selectModel(slug: resolvedSlug, effort: finalEffort))
            }

        case "/effort":
            let raw = arg.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if raw.isEmpty {
                openModelPicker()
                actions.append(.requestModelCatalogRefresh)
            } else if ["default", "auto", "off", "none"].contains(raw) {
                reasoningEffort = nil
                items.append(.note("Reset reasoning effort to model default."))
                actions.append(.selectModel(slug: modelSlug, effort: nil))
            } else if let clean = CodexCommandBuilder.sanitizedEffort(raw) {
                let opt = modelCatalog.option(for: modelSlug)
                if let supported = opt?.supportedEfforts, !supported.isEmpty,
                   !supported.contains(where: { $0.lowercased() == clean }) {
                    items.append(.error("Effort '\(clean)' not supported for \(modelSlug). Supported: \(supported.joined(separator: ", "))"))
                } else {
                    reasoningEffort = clean
                    items.append(.badge("Switched to \(modelName) · \(clean)"))
                    actions.append(.selectModel(slug: modelSlug, effort: clean))
                }
            } else {
                items.append(.error("Invalid effort '\(arg)'. Use low, medium, high, xhigh, max, ultra, persistent, or default."))
            }

        case "/copy":
            if let n = Int(arg) {
                if let block = codeBlocks.first(where: { $0.number == n }) {
                    actions.append(.copyText(block.code, notice: "Copied code block #\(n)"))
                } else {
                    items.append(.error("No code block #\(n) in this thread."))
                }
            } else if let lastBlock = codeBlocks.last, arg.lowercased() == "code" {
                actions.append(.copyText(lastBlock.code, notice: "Copied code block #\(lastBlock.number)"))
            } else if let lastReply = lastAssistantPlainText {
                actions.append(.copyText(lastReply, notice: "Copied last assistant reply"))
            } else if let lastBlock = codeBlocks.last {
                actions.append(.copyText(lastBlock.code, notice: "Copied code block #\(lastBlock.number)"))
            } else {
                items.append(.note("Nothing to copy yet."))
            }

        case "/open":
            if let n = Int(arg) {
                if let link = links.first(where: { $0.number == n }) {
                    actions.append(.openURL(link.url))
                    items.append(.note("Opened [\(n)] \(link.url)"))
                } else {
                    items.append(.error("No link [\(n)] in this thread."))
                }
            } else if let last = links.last {
                actions.append(.openURL(last.url))
                items.append(.note("Opened [\(last.number)] \(last.url)"))
            } else {
                items.append(.note("No links in this thread yet."))
            }

        case "/shot", "/screenshot":
            actions.append(.captureLongScreenshot)

        case "/help":
            items.append(.note("Commands: /new · /resume · /model [slug] [effort] · /effort [lvl] · /shot · /login · /copy [N] · /open [N] · /stop · /clear · /exit"))
            items.append(.note("Keys: ⏎ send · ⇧⏎ newline · ↑↓ history · ⌥←/→ word · Ctrl+O toggle steps · Esc stop · Ctrl+D exit"))

        default:
            items.append(.note("Unknown command \(cmd) — type /help for commands."))
        }
    }

    // MARK: - Atomic Main-Screen Static Emit + In-Place Live-Region Renderer

    private mutating func openModelPicker() {
        let models = modelCatalog.models
        let selIdx = models.firstIndex(where: { $0.slug.lowercased() == modelSlug.lowercased() }) ?? 0
        let maxVis = modelPickerMaxVisibleRows
        let top = max(0, min(selIdx - maxVis / 2, max(0, models.count - maxVis)))
        let opt = models.isEmpty ? nil : models[selIdx]
        let draftEff = modelCatalog.clampedEffort(reasoningEffort, for: opt?.slug ?? modelSlug)
            ?? opt?.defaultEffort
            ?? opt?.supportedEfforts.first
        overlay = .modelPicker(selected: selIdx, scrollTop: top, draftEffort: draftEff)
    }

    private mutating func eraseLiveRegion() -> String {
        guard liveLineCount > 0 else { return "" }
        var out = ""
        if cursorParked {
            out += Self.cursorRestore
            cursorParked = false
            lastParkedCursor = nil
        }
        if liveLineCount > 1 {
            out += String(repeating: "\u{1B}[2K\u{1B}[1A", count: liveLineCount - 1)
        }
        out += "\u{1B}[2K\u{1B}[G"
        return out
    }

    /// Exact visual row height of an emitted terminal line at width `cols` (counting soft wraps).
    static func visualRowCount(of line: String, cols: Int) -> Int {
        guard cols > 0 else { return 1 }
        let width = CodexTUIWidth.displayWidth(line)
        return max(1, (width + cols - 1) / cols)
    }

    private mutating func renderIncremental(
        extraPrefix: String = "",
        actions: [CodexTUIAction],
        allowScrolledRefill: Bool = false,
        scrollToBottom: Bool = false,
        forceLivePaneEmit: Bool = false
    ) -> CodexTUIFrame {
        if heroLive && !items.isEmpty {
            heroLive = false
            let alreadyHasHeader = items.contains {
                if case .header = $0 { return true }
                return false
            }
            if !alreadyHasHeader {
                items.insert(.header(cwd: cwd, phase: shaderPhase), at: 0)
            }
        }

        var pendingStaticLines: [String] = []
        var pendingVisualRows = 0
        if emittedItemCount < items.count {
            for idx in emittedItemCount..<items.count {
                pendingStaticLines.append(contentsOf: renderStaticItem(items[idx]))
            }
            for line in pendingStaticLines {
                pendingVisualRows += Self.visualRowCount(of: line, cols: cols)
            }
        }

        if splitLivePane {
            return renderSplitIncremental(
                extraPrefix: extraPrefix,
                pendingStaticLines: pendingStaticLines,
                pendingVisualRows: pendingVisualRows,
                actions: actions,
                scrollToBottom: scrollToBottom,
                forceLivePaneEmit: forceLivePaneEmit
            )
        }

        // Scrolled-thread refill:
        // When a tall overlay/palette closes or a turn collapses on a thread that fills the viewport,
        // perform one atomic synchronized clear + static re-emit so actual chat history refills the screen
        // above the bottom-anchored composer instead of leaving a stranded blank gap.
        if allowScrolledRefill && extraPrefix.isEmpty {
            let projectedStatic = staticLineCount + pendingVisualRows
            let projectedFloor = max(0, liveFloor - pendingVisualRows)
            let naturalLive = buildLiveContent().content.count
            let baseAnchor = Self.anchorGap(rows: rows, staticLines: projectedStatic, liveHeight: 0)
            if projectedStatic > 0
                && (projectedStatic + naturalLive > rows || projectedFloor > baseAnchor)
                && (projectedFloor - naturalLive) > 2 {
                resetRenderCounters()
                return renderIncremental(
                    extraPrefix: "\u{1B}[2J\u{1B}[3J\u{1B}[H",
                    actions: actions,
                    allowScrolledRefill: false,
                    scrollToBottom: scrollToBottom
                )
            }
        }

        var out = Self.syncStart + Self.cursorHide + extraPrefix
        out += eraseLiveRegion()

        if emittedItemCount < items.count {
            emittedItemCount = items.count
            if !pendingStaticLines.isEmpty {
                out += pendingStaticLines.joined(separator: "\r\n") + "\r\n"
                staticLineCount += pendingVisualRows
                if pendingVisualRows > 0 && liveFloor > 0 {
                    liveFloor = max(0, liveFloor - pendingVisualRows)
                }
            }
        }

        let built = buildLiveLines()
        if !built.lines.isEmpty {
            out += built.lines.joined(separator: "\r\n")
        }
        liveLineCount = built.lines.count

        if let caret = built.caret {
            let up = max(0, (built.lines.count - 1) - caret.lineIndex)
            let col1 = max(1, caret.col1Based)
            out += Self.cursorSave
            if up > 0 { out += "\u{1B}[\(up)A" }
            out += "\u{1B}[\(col1)G"
            out += Self.cursorShow
            cursorParked = true
            lastParkedCursor = (caret.lineIndex, col1)
        } else {
            cursorParked = false
            lastParkedCursor = nil
        }

        out += Self.syncEnd
        return CodexTUIFrame(ansiOutput: out, actions: actions, scrollTranscriptToBottom: scrollToBottom)
    }

    private mutating func renderSplitIncremental(
        extraPrefix: String,
        pendingStaticLines: [String],
        pendingVisualRows: Int,
        actions: [CodexTUIAction],
        scrollToBottom: Bool,
        forceLivePaneEmit: Bool
    ) -> CodexTUIFrame {
        let w = cardWidth
        var topLiveLines: [String] = []
        if heroLive && staticLineCount == 0 && pendingStaticLines.isEmpty {
            topLiveLines = renderHeroHeader(cwd: cwd, width: w, phase: shaderPhase, useCache: true)
        } else if isRunningTurn && !liveAssistantText.isEmpty {
            let md = CodexTUIMarkdown.render(liveAssistantText, blockBase: codeBlocks.count, linkBase: links.count, tints: tints)
            var wrapped = CodexTUIWidth.wrapANSI(md.text, width: max(8, w - 3))
            while let last = wrapped.last, CodexTUIWidth.stripANSI(last).trimmingCharacters(in: .whitespaces).isEmpty {
                wrapped.removeLast()
            }
            if !wrapped.isEmpty {
                let cap = max(6, rows)
                if wrapped.count <= cap {
                    topLiveLines.append("")
                    for (i, line) in wrapped.enumerated() {
                        let prefix = i == 0 ? " " + CodexTUICard.serialize([.s("◆ ", color: .accent, bold: true)]) : "   "
                        topLiveLines.append(prefix + line)
                    }
                } else {
                    let tail = wrapped.suffix(max(1, cap - 1))
                    let omitted = wrapped.count - tail.count
                    topLiveLines.append("")
                    topLiveLines.append(" " + CodexTUICard.serialize([.s("◆ … \(omitted) lines above (shown whole when it finishes)", dim: true)]))
                    for line in tail {
                        topLiveLines.append("   " + line)
                    }
                }
            }
        }

        let topLiveChanged = topLiveLines != lastTopLiveLines
        let needsTranscriptUpdate = !extraPrefix.isEmpty
            || emittedItemCount < items.count
            || topLiveChanged

        var transcriptOut = ""
        if needsTranscriptUpdate {
            transcriptOut = Self.syncStart + Self.cursorHide + extraPrefix
            transcriptOut += eraseLiveRegion()

            if emittedItemCount < items.count {
                emittedItemCount = items.count
                if !pendingStaticLines.isEmpty {
                    transcriptOut += pendingStaticLines.joined(separator: "\r\n") + "\r\n"
                    staticLineCount += pendingVisualRows
                }
            }

            if !topLiveLines.isEmpty {
                transcriptOut += topLiveLines.joined(separator: "\r\n")
            }
            liveLineCount = topLiveLines.count
            lastTopLiveLines = topLiveLines
            cursorParked = false
            lastParkedCursor = nil
            transcriptOut += Self.syncEnd
        }

        let pinned = buildPinnedLivePane()
        let liveOut = (forceLivePaneEmit || !pinned.ansi.isEmpty) ? pinned.ansi : ""

        return CodexTUIFrame(
            ansiOutput: transcriptOut,
            actions: actions,
            livePaneANSI: liveOut,
            livePaneRows: pinned.rows,
            scrollTranscriptToBottom: scrollToBottom
        )
    }

    // MARK: - Static Transcript Item Rendering

    private mutating func heroShaderRows(width: Int, phase: Double, useCache: Bool) -> [String] {
        if useCache,
           let cached = cachedHeroShader,
           cached.width == width,
           cached.tick == tick,
           cached.palette == tints.shaderPalette {
            return cached.rows
        }
        let rows = SetupTUI.renderShaderRows(width: width, rows: 3, phase: phase, palette: tints.shaderPalette)
        if useCache {
            cachedHeroShader = (width, tick, tints.shaderPalette, rows)
        }
        return rows
    }

    private mutating func workingRibbonShader() -> String {
        if let cached = cachedRibbonShader,
           cached.tick == tick,
           cached.palette == tints.shaderPalette {
            return cached.row
        }
        let row = SetupTUI.renderShaderRows(width: 10, rows: 1, phase: shaderPhase, palette: tints.shaderPalette).first ?? ""
        cachedRibbonShader = (tick, tints.shaderPalette, row)
        return row
    }

    private static func isHomeWorkingDirectory(_ path: String) -> Bool {
        let clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || clean == "~" || clean == "/root"
    }

    private mutating func renderHeroHeader(cwd heroCwd: String, width w: Int, phase: Double, useCache: Bool) -> [String] {
        let effortLabel = reasoningEffort ?? modelCatalog.option(for: modelSlug)?.defaultEffort
        let isHome = Self.isHomeWorkingDirectory(heroCwd)
        var lines: [String] = [""]

        if cols >= 66 {
            let shaderW = cols >= 88 ? 22 : (cols >= 74 ? 16 : 12)
            let gap = cols >= 88 ? "   " : "  "
            let shader = heroShaderRows(width: shaderW, phase: phase, useCache: useCache)
            let metaBudget = max(8, cols - 2 - 24 - gap.count - shaderW - gap.count)

            var meta0: CodexTUILine = [.s(modelName, color: .accent, bold: true)]
            if let eff = effortLabel, !eff.isEmpty {
                meta0.append(.s(" · \(eff)", dim: true))
            }
            let meta1: CodexTUILine = isHome
                ? [.s("OPad · Arch Linux · riscv64", dim: true)]
                : [.s("OPad · \(heroCwd)", dim: true)]
            let meta2: CodexTUILine = isHome
                ? [.s("on-device · \(Self.codexCLIVersion)", dim: true)]
                : [.s("Arch Linux · riscv64 · \(Self.codexCLIVersion)", dim: true)]
            let metas = [meta0, meta1, meta2]

            for r in 0..<3 {
                let mark = CodexTUICard.serialize([.s(Self.codexWordmarkRows[r], color: .accent, bold: true)])
                let wave = r < shader.count ? shader[r] : ""
                let meta = CodexTUICard.serialize(CodexTUICard.cut(metas[r], to: metaBudget))
                lines.append("  \(mark)\(gap)\(wave)\(gap)\(meta)")
            }
        } else {
            let shaderW = min(22, max(0, cols - 30))
            let shader = shaderW >= 6 ? heroShaderRows(width: shaderW, phase: phase, useCache: useCache) : []
            for r in 0..<3 {
                let mark = CodexTUICard.serialize(CodexTUICard.cut([.s(Self.codexWordmarkRows[r], color: .accent, bold: true)], to: max(8, cols - 2)))
                if shaderW >= 6, r < shader.count {
                    lines.append("  \(mark)  \(shader[r])")
                } else {
                    lines.append("  \(mark)")
                }
            }
            var sub: CodexTUILine = [.s(modelName, color: .accent, bold: true)]
            if let eff = effortLabel, !eff.isEmpty {
                sub.append(.s(" · \(eff)", dim: true))
            }
            sub.append(.s(isHome ? " · OPad · Arch Linux" : " · OPad · \(heroCwd)", dim: true))
            lines.append("  " + CodexTUICard.serialize(CodexTUICard.cut(sub, to: max(8, cols - 2))))
        }

        lines.append("")
        lines.append(" " + CodexTUICard.serialize(CodexTUICard.hairline(left: [.s("session", dim: true)], width: w)))
        return lines
    }

    private mutating func renderStaticItem(_ item: TranscriptItem) -> [String] {
        let w = cardWidth
        switch item {
        case .header(let cwd, let phase):
            return renderHeroHeader(cwd: cwd, width: w, phase: phase, useCache: false)

        case .user(let text):
            return [""] + renderUserBand(text: text, dim: false)

        case .assistant(let text, let blockBase, let linkBase):
            let md = CodexTUIMarkdown.render(text, blockBase: blockBase, linkBase: linkBase, tints: tints)
            var wrapped = CodexTUIWidth.wrapANSI(md.text, width: max(8, w - 3))
            while let last = wrapped.last, CodexTUIWidth.stripANSI(last).trimmingCharacters(in: .whitespaces).isEmpty {
                wrapped.removeLast()
            }
            var out = [""]
            for (i, line) in wrapped.enumerated() {
                let prefix = i == 0 ? " " + CodexTUICard.serialize([.s("◆ ", color: .accent, bold: true)]) : "   "
                out.append(prefix + line)
            }
            return out

        case .fold(let steps, let turnFailed):
            var out = [""]
            out.append(" " + CodexTUICard.serialize(renderFoldLine(steps: steps, turnFailed: turnFailed, width: w)))
            if stepsExpanded && steps.count > 1 {
                for step in steps {
                    out.append("   " + CodexTUICard.serialize(renderStepRow(step, running: false, width: max(8, w - 2))))
                }
            }
            return out

        case .receipt(let r):
            return [""] + renderReceipt(r, width: w)

        case .badge(let text):
            let wrapped = CodexTUIWidth.wrapPlain(text, width: max(8, w - 3))
            return wrapped.enumerated().map { idx, l in
                " " + CodexTUICard.serialize([.s(idx == 0 ? "◆ " : "  ", color: .accent, bold: true), .s(l, bold: idx == 0)])
            }

        case .note(let text):
            let wrapped = CodexTUIWidth.wrapPlain(text, width: max(8, w - 3))
            return wrapped.enumerated().map { idx, l in
                " " + CodexTUICard.serialize([.s(idx == 0 ? "· " : "  ", dim: true), .s(l, dim: true)])
            }

        case .error(let text):
            let wrapped = CodexTUIWidth.wrapPlain(text, width: max(8, w - 3))
            return wrapped.enumerated().map { idx, l in
                " " + CodexTUICard.serialize([.s(idx == 0 ? "✗ " : "  ", color: .red, bold: true), .s(l, color: .red)])
            }
        }
    }

    private func renderUserBand(text: String, dim: Bool) -> [String] {
        let w = cardWidth
        let wrapped = CodexTUIWidth.wrapPlain(text, width: max(8, w - 4))
        if let bg = tints.bandBG {
            return wrapped.map { l in
                let segs: CodexTUILine = [
                    .s("┃  ", color: .accent, bold: true, bgRGB: bg),
                    .s(l, bold: true, dim: dim, bgRGB: bg)
                ]
                return " " + CodexTUICard.serialize(CodexTUICard.pad(segs, to: w, bgRGB: bg))
            }
        }
        return wrapped.map { l in
            " " + CodexTUICard.serialize([.s("┃  ", color: .accent, bold: true), .s(l, bold: true, dim: dim)])
        }
    }

    private func renderFoldLine(steps: [ToolStep], turnFailed: Bool, width w: Int) -> CodexTUILine {
        let totalMs = steps.compactMap(\.durationMs).reduce(0, +)
        let anyFailed = steps.contains(where: \.failed)
        // Only show a red ✗ on the fold line when the turn itself failed; if an exploratory probe returned
        // non-zero exit during a succeeded turn, keep a muted ✓ so it never clashes with green ● done below.
        let statusSeg: CodexTUISeg = (turnFailed && anyFailed)
            ? .s("✗", color: .red)
            : (anyFailed ? .s("✓", dim: true) : .s("✓", color: .green))
        let right: CodexTUILine = [
            .s(Self.formatStepMs(totalMs) + " ", dim: true),
            statusSeg
        ]
        let left: CodexTUILine
        if steps.count == 1, let s = steps.first {
            let arg = CodexTUICard.collapseInline(s.arg)
            left = [.s("╰ ", dim: true), .s(s.tool, color: Self.toolBadgeColor(s.tool), bold: true), .s(arg.isEmpty ? "" : " " + arg, dim: true)]
        } else {
            let tools = Self.uniqueOrdered(steps.map(\.tool)).joined(separator: ", ")
            left = [.s("╰ \(steps.count) steps", bold: true, dim: true), .s(" · \(tools)", dim: true)]
        }
        return CodexTUICard.lr(left, right, width: w)
    }

    private static func toolBadgeColor(_ tool: String) -> CodexTUISeg.Color {
        switch tool {
        case "Bash": return .cyan
        case "Read": return .blue
        case "Edit", "Write": return .yellow
        case "Web", "Search": return .magenta
        case "MCP": return .green
        default: return .cyan
        }
    }

    private func renderStepRow(_ step: ToolStep, running: Bool, width iw: Int) -> CodexTUILine {
        let toolPadded = step.tool.padding(toLength: 6, withPad: " ", startingAt: 0)
        let arg = CodexTUICard.collapseInline(step.arg)
        var left: CodexTUILine = []
        if running {
            left.append(.s(Self.spinnerGlyphs[tick % Self.spinnerGlyphs.count] + " ", color: .accent))
        } else {
            left.append(.s("  "))
        }
        left.append(.s(toolPadded, color: Self.toolBadgeColor(step.tool), bold: true))
        if !arg.isEmpty {
            left.append(.s(" " + arg, dim: !running))
        }
        let right: CodexTUILine
        if running {
            right = []
        } else {
            let mark: CodexTUISeg = step.failed ? .s("✗", color: .red) : .s("✓", color: .green)
            if let ms = step.durationMs {
                right = [.s(Self.formatStepMs(ms) + " ", dim: true), mark]
            } else {
                right = [mark]
            }
        }
        return CodexTUICard.lr(left, right, width: iw)
    }

    private func renderReceipt(_ r: TurnReceipt, width w: Int) -> [String] {
        let timeStr = Self.formatElapsed(r.durationSec)
        if r.failed {
            let bar = CodexTUICard.hairline(
                left: [.s("✗ failed", color: .red, bold: true), .s(" · \(timeStr)", dim: true)],
                width: w
            )
            return [" " + CodexTUICard.serialize(bar)]
        }
        if r.stopped {
            let bar = CodexTUICard.hairline(
                left: [.s("■ stopped", color: .yellow, bold: true), .s(" · \(timeStr)", dim: true)],
                width: w
            )
            return [" " + CodexTUICard.serialize(bar)]
        }

        var parts: CodexTUILine = [
            .s("● done", color: .green, bold: true),
            .s(" · \(timeStr)", dim: true)
        ]
        if r.steps > 0 {
            parts.append(.s(" · \(r.steps) step\(r.steps == 1 ? "" : "s")", dim: true))
        }
        if let tok = r.tokens, tok > 0 {
            parts.append(.s(" · \(Self.formatCompactTokens(tok))", dim: true))
        }
        let receiptModel = (r.modelName?.isEmpty == false) ? r.modelName! : modelName
        if !receiptModel.isEmpty {
            parts.append(.s(" · \(receiptModel)", dim: true))
        }

        var out = [" " + CodexTUICard.serialize(CodexTUICard.hairline(left: parts, width: w))]
        if r.files > 0 {
            let fileLine = CodexTUICard.cut([
                .s("   \(r.files) file\(r.files == 1 ? "" : "s") changed", dim: true)
            ], to: w)
            out.append(" " + CodexTUICard.serialize(fileLine))
        }
        return out
    }

    // MARK: - Live Region Builder (Bottom-Anchored, Height-Capped)

    struct BuiltLiveRegion {
        var lines: [String]
        var caret: (lineIndex: Int, col1Based: Int)?
    }

    private struct BuiltLiveContent {
        var content: [String]
        var composerStartInContent: Int
        var trimmedFront: Int
        var edLayout: CodexTUIEditor.VisibleLayout
        var showCaret: Bool
    }

    private mutating func buildLiveContent(
        includeStreamingAssistant: Bool = true,
        renderInlineCaret: Bool = false,
        maxComposerRowsOverride: Int? = nil
    ) -> BuiltLiveContent {
        let w = cardWidth
        let iw = max(8, w - 4)
        let maxComposerRows = maxComposerRowsOverride ?? max(1, min(8, rows - 6))
        let edLayout = editor.visibleLayout(width: composerTextWidth, maxRows: maxComposerRows)
        let showCaretPreview = (overlay == .none)
        let composer = buildComposerCard(width: w, layout: edLayout, renderInlineCaret: renderInlineCaret && showCaretPreview)
        var middle: [String] = []

        if isRunningTurn && !liveSteps.isEmpty {
            let hidden = stepsExpanded ? 0 : max(0, liveSteps.count - Self.shownStepsLimit)
            let shown = Array(liveSteps.dropFirst(hidden))
            let rightHint: CodexTUILine? = (liveSteps.count > Self.shownStepsLimit || stepsExpanded)
                ? [.s(stepsExpanded ? "ctrl+o fold" : "ctrl+o open", dim: true)]
                : nil
            let headerBar = CodexTUICard.hairline(
                left: [.s("working", color: .accent, bold: true), .s(" · \(liveSteps.count) step\(liveSteps.count == 1 ? "" : "s")", dim: true)],
                right: rightHint,
                width: w
            )
            middle.append("")
            middle.append(" " + CodexTUICard.serialize(headerBar))
            if hidden > 0 {
                let hiddenRow = CodexTUICard.cut([.s("… \(hidden) earlier step\(hidden == 1 ? "" : "s")", dim: true)], to: max(8, w - 2))
                middle.append("   " + CodexTUICard.serialize(hiddenRow))
            }
            for (i, step) in shown.enumerated() {
                let running = (i == shown.count - 1) && step.durationMs == nil
                let row = renderStepRow(step, running: running, width: max(8, w - 2))
                middle.append("  " + CodexTUICard.serialize(row))
            }
        }

        if isRunningTurn {
            let spin = Self.spinnerGlyphs[tick % Self.spinnerGlyphs.count]
            let verb = Self.workingLabel(steps: liveSteps)
            let secs = Int(max(0, Date().timeIntervalSinceReferenceDate - (turnStartedAt ?? Date().timeIntervalSinceReferenceDate)))
            let rightPlain = w >= 30 ? "esc to stop" : (w >= 22 ? "esc" : "")
            let rightSeg = rightPlain.isEmpty ? "" : CodexTUICard.serialize([.s(rightPlain, dim: true)])
            let useRibbon = w >= 46
            let ribbonStr = useRibbon ? workingRibbonShader() : ""
            let ribbonPrefixCols = useRibbon ? 12 : 0
            let rightReserve = rightPlain.isEmpty ? 0 : (rightPlain.count + 1)
            let leftBudget = max(4, w - rightReserve - ribbonPrefixCols)
            let leftLine = CodexTUICard.cut(
                [.s(spin, color: .accent, bold: true), .s(" "), .s(verb), .s(" \(secs)s", dim: true)],
                to: leftBudget
            )
            let leftVis = ribbonPrefixCols + CodexTUICard.lineWidth(leftLine)
            let gap = rightPlain.isEmpty ? 0 : max(1, w - leftVis - rightPlain.count)
            let ribbonPrefix = useRibbon ? ribbonStr + "  " : ""
            middle.append("")
            middle.append(" " + ribbonPrefix + CodexTUICard.serialize(leftLine) + (gap > 0 ? String(repeating: " ", count: gap) : "") + rightSeg)
        }

        if !outbox.isEmpty {
            let narrow = w < 52
            for (idx, q) in outbox.enumerated() {
                middle.append("")
                middle.append(contentsOf: renderUserBand(text: q.text, dim: true))
                let hint = idx == 0
                    ? (narrow ? " · ⏎ send now" : " · Enter again to send now")
                    : " · #\(idx + 1) in line"
                let pill: CodexTUILine = [.s("  ◷ queued", color: .yellow, bold: true), .s(hint, dim: true)]
                middle.append(" " + CodexTUICard.serialize(CodexTUICard.cut(pill, to: w)))
            }
        }

        var showCaret = true
        switch overlay {
        case .login(let url, let code, let running):
            showCaret = false
            let spin = Self.spinnerGlyphs[tick % Self.spinnerGlyphs.count]
            var body: [CodexTUILine] = []
            if let code {
                body.append([.s("Code: ", dim: true), .s(code, color: .accent, bold: true), .s("  (copied)", dim: true)])
            } else {
                body.append([.s(running ? "\(spin) Requesting one-time code…" : "Press Enter to open login", dim: true)])
            }
            body.append([.s("URL:  ", dim: true), .s(url, color: .cyan, underline: true)])
            middle.append("")
            middle.append(contentsOf: CodexTUICard.renderCard(
                width: w,
                color: .accent,
                dim: false,
                title: [.s("◆ ", color: .accent), .s("sign in with ChatGPT", bold: true)],
                foot: [.s("⏎ open browser · ctrl+c copy code · esc dismiss", dim: true)],
                body: body
            ))

        case .resumePicker(let sessions, let selected):
            showCaret = false
            var body: [CodexTUILine] = []
            for (idx, sess) in sessions.prefix(8).enumerated() {
                let isSel = idx == selected
                let left: CodexTUILine = [
                    .s(isSel ? "▸ " : "  ", color: isSel ? .accent : nil, bold: isSel),
                    .s(String(sess.id.prefix(8)), color: .cyan, bold: isSel),
                    .s("  " + sess.title, bold: isSel, dim: !isSel)
                ]
                body.append(CodexTUICard.lr(left, [.s(sess.updatedLabel, dim: true)], width: iw))
            }
            middle.append("")
            middle.append(contentsOf: CodexTUICard.renderCard(
                width: w,
                dim: true,
                title: [.s("sessions", bold: true)],
                right: [.s("\(sessions.count) recent", dim: true)],
                foot: [.s("↑↓ select · ⏎ resume · esc close", dim: true)],
                body: body
            ))

        case .modelPicker(let selected, let scrollTop, let draftEffort):
            showCaret = false
            let models = modelCatalog.models
            let maxVis = modelPickerMaxVisibleRows
            let safeTop = max(0, min(scrollTop, max(0, models.count - maxVis)))
            let endIdx = min(models.count, safeTop + maxVis)
            var body: [CodexTUILine] = []

            if safeTop > 0 {
                body.append([.s("  ↑ \(safeTop) more above", dim: true)])
            }
            for idx in safeTop..<endIdx {
                let opt = models[idx]
                let isSel = idx == selected
                let isActive = opt.slug.lowercased() == modelSlug.lowercased()
                let namePad = opt.displayName.padding(toLength: 15, withPad: " ", startingAt: 0)
                var left: CodexTUILine = [
                    .s(isSel ? "┃▸ " : "   ", color: isSel ? .accent : nil, bold: isSel),
                    .s(isActive ? "● " : "  ", color: isActive ? .green : nil, bold: isActive),
                    .s(namePad, color: isSel ? .accent : .cyan, bold: isSel),
                ]
                if !opt.description.isEmpty && iw >= 48 {
                    left.append(.s(" " + opt.description, dim: !isSel))
                }
                let right: CodexTUILine = (iw >= 60) ? [.s(opt.slug, dim: true)] : []
                body.append(CodexTUICard.lr(left, right, width: iw))
            }
            if endIdx < models.count {
                body.append([.s("  ↓ \(models.count - endIdx) more below", dim: true)])
            }

            // Effort pill strip for the highlighted model (wraps cleanly so long levels like persistent never clip)
            if !models.isEmpty {
                let curOpt = models[min(max(0, selected), models.count - 1)]
                let levels = curOpt.supportedEfforts.isEmpty ? CodexModelCatalog.fallbackEfforts : curOpt.supportedEfforts
                let activeEff = (draftEffort ?? curOpt.defaultEffort ?? levels.first ?? "").lowercased()
                var effLines: [CodexTUILine] = []
                let prefixText = "  effort:  "
                let indentText = "           "
                var curLine: CodexTUILine = [.s(prefixText, dim: true)]
                var curLen = prefixText.count
                for lvl in levels {
                    let isAct = lvl.lowercased() == activeEff
                    let displayLvl = (iw < 60 && lvl.lowercased() == "medium") ? "med" : lvl
                    let token = isAct ? "[\(displayLvl)]" : displayLvl
                    let sepLen = curLen > prefixText.count ? 3 : 0
                    if curLen > prefixText.count && curLen + sepLen + token.count > iw {
                        effLines.append(CodexTUICard.cut(curLine, to: iw))
                        curLine = [.s(indentText, dim: true)]
                        curLen = indentText.count
                    }
                    if curLen > prefixText.count {
                        curLine.append(.s(" · ", dim: true))
                        curLen += 3
                    }
                    if isAct {
                        curLine.append(.s(token, color: .accent, bold: true, inverse: true))
                    } else {
                        curLine.append(.s(token, dim: true))
                    }
                    curLen += token.count
                }
                effLines.append(CodexTUICard.cut(curLine, to: iw))
                body.append([.s(String(repeating: "─", count: max(4, iw)), dim: true)])
                body.append(contentsOf: effLines)
            }

            let sourceTag = "\(modelCatalog.source.badgeLabel) · \(models.count)"
            let footHint = w < 52 ? "↑↓ model · ←→ effort · ⏎ ok" : "↑↓ model · ←→/tab effort · ⏎ apply · esc close"
            middle.append("")
            middle.append(contentsOf: CodexTUICard.renderCard(
                width: w,
                dim: true,
                title: [.s("models", bold: true)],
                right: [.s(sourceTag, dim: true)],
                foot: [.s(footHint, dim: true)],
                body: body
            ))

        case .none:
            let palette = activePaletteMatches
            if !palette.isEmpty {
                var body: [CodexTUILine] = []
                let selIdx = min(paletteSelected, palette.count - 1)
                for (idx, spec) in palette.prefix(8).enumerated() {
                    let isSel = idx == selIdx
                    let left: CodexTUILine = [
                        .s(isSel ? "▸ " : "  ", color: isSel ? .accent : nil, bold: isSel),
                        .s(spec.usage.padding(toLength: 11, withPad: " ", startingAt: 0), color: isSel ? .accent : .cyan, bold: isSel),
                        .s(" " + spec.summary, dim: !isSel)
                    ]
                    body.append(CodexTUICard.cut(left, to: iw))
                }
                middle.append("")
                middle.append(contentsOf: CodexTUICard.renderCard(
                    width: w,
                    dim: true,
                    title: [.s("commands", bold: true)],
                    foot: [.s("↑↓ pick · tab complete · ⏎ run · esc close", dim: true)],
                    body: body
                ))
            }
        }

        let fixedChromeHeight = middle.count + 1 + composer.lines.count
        var streamLines: [String] = []
        if includeStreamingAssistant && isRunningTurn && !liveAssistantText.isEmpty {
            let maxStreamBudget = max(0, rows - fixedChromeHeight - 1)
            if maxStreamBudget >= 2 {
                let md = CodexTUIMarkdown.render(liveAssistantText, blockBase: codeBlocks.count, linkBase: links.count, tints: tints)
                let wrapped = CodexTUIWidth.wrapANSI(md.text, width: max(8, w - 3))
                if wrapped.count <= maxStreamBudget {
                    streamLines.append("")
                    for (i, line) in wrapped.enumerated() {
                        let prefix = i == 0 ? " " + CodexTUICard.serialize([.s("◆ ", color: .accent, bold: true)]) : "   "
                        streamLines.append(prefix + line)
                    }
                } else {
                    let keep = max(1, maxStreamBudget - 1)
                    let tail = wrapped.suffix(keep)
                    let omitted = wrapped.count - tail.count
                    streamLines.append("")
                    streamLines.append(" " + CodexTUICard.serialize([.s("◆ … \(omitted) lines above (shown whole when it finishes)", dim: true)]))
                    for line in tail {
                        streamLines.append("   " + line)
                    }
                }
            }
        }

        var content = streamLines + middle
        if !content.isEmpty || !renderInlineCaret {
            content.append("")
        }
        let composerStartInContent = content.count
        content.append(contentsOf: composer.lines)

        var trimmedFront = 0
        if content.count > rows {
            trimmedFront = content.count - rows
            content = Array(content.dropFirst(trimmedFront))
        }

        return BuiltLiveContent(
            content: content,
            composerStartInContent: composerStartInContent,
            trimmedFront: trimmedFront,
            edLayout: edLayout,
            showCaret: showCaret
        )
    }

    mutating func buildLiveLines() -> BuiltLiveRegion {
        let w = cardWidth
        let built = buildLiveContent()
        let content = built.content

        var heroPrefix: [String] = []
        if heroLive && staticLineCount == 0 {
            let candidate = renderHeroHeader(cwd: cwd, width: w, phase: shaderPhase, useCache: true)
            if candidate.count + content.count <= rows {
                heroPrefix = candidate
            }
        }

        let baseAnchor = Self.anchorGap(
            rows: rows,
            staticLines: staticLineCount + heroPrefix.count,
            liveHeight: 0
        )
        liveFloor = min(rows, max(liveFloor, content.count))
        let targetLiveHeight: Int
        if heroPrefix.isEmpty {
            targetLiveHeight = min(rows, max(baseAnchor, liveFloor))
        } else {
            targetLiveHeight = max(0, rows - heroPrefix.count)
        }
        let spacer = max(0, targetLiveHeight - content.count)

        var finalLines: [String] = heroPrefix
        if spacer > 0 {
            finalLines.append(contentsOf: Array(repeating: "", count: spacer))
        }
        finalLines.append(contentsOf: content)

        let caret: (lineIndex: Int, col1Based: Int)?
        if built.showCaret {
            let composerTopIdx = heroPrefix.count + spacer + max(0, built.composerStartInContent - built.trimmedFront)
            let caretLineIdx = min(finalLines.count - 1, composerTopIdx + 1 + built.edLayout.cursorRow)
            let caretCol1 = 6 + built.edLayout.cursorCol
            caret = (caretLineIdx, caretCol1)
        } else {
            caret = nil
        }

        return BuiltLiveRegion(lines: finalLines, caret: caret)
    }

    /// Builds the pinned bottom SwiftTerm pane (working steps, mini-aurora ribbon, outbox, overlays, and composer)
    /// with zero trailing CRLF (never scrolls internally) and an explicit accent block caret cell.
    mutating func buildPinnedLivePane() -> (ansi: String, rows: Int, lines: [String]) {
        let maxComposerRows = max(1, min(6, pinnedMaxRows - 2))
        let edLayout = editor.visibleLayout(width: composerTextWidth, maxRows: maxComposerRows)
        let built = buildLiveContent(includeStreamingAssistant: false, renderInlineCaret: true, maxComposerRowsOverride: maxComposerRows)

        // Strip leading blank spacer from pinned chrome so there is zero double-blank gap below the transcript.
        var lines = built.content
        var droppedLeading = 0
        while let first = lines.first, first.isEmpty {
            lines.removeFirst()
            droppedLeading += 1
        }
        let maxPinned = max(3, pinnedMaxRows)
        var trimmedFront = 0
        if lines.count > maxPinned {
            trimmedFront = lines.count - maxPinned
            lines = Array(lines.dropFirst(trimmedFront))
        }

        var out = Self.syncStart + Self.cursorHide + "\u{1B}[H"
        for (idx, line) in lines.enumerated() {
            if idx > 0 { out += "\r\n" }
            out += "\u{1B}[2K" + line
        }
        out += "\u{1B}[J"
        if built.showCaret && !lines.isEmpty {
            let composerTop = max(0, built.composerStartInContent - built.trimmedFront - droppedLeading - trimmedFront)
            let caretLineIdx = min(lines.count - 1, composerTop + 1 + edLayout.cursorRow)
            let caretCol1 = min(max(1, cols), 6 + edLayout.cursorCol)
            out += "\u{1B}[\(caretLineIdx + 1);\(caretCol1)H"
            lastParkedCursor = (caretLineIdx, caretCol1)
        } else {
            lastParkedCursor = nil
        }
        out += Self.syncEnd
        return (out, lines.count, lines)
    }

    private func buildComposerCard(
        width w: Int,
        layout: CodexTUIEditor.VisibleLayout,
        renderInlineCaret: Bool = false
    ) -> (lines: [String], cursorRow: Int, cursorCol: Int) {
        let narrow = w < 52
        var title: CodexTUILine = [
            .s("codex", color: .accent, bold: true),
            .s(" · ", dim: true),
            .s(modelName, color: .cyan, bold: true)
        ]
        if let eff = reasoningEffort {
            title.append(.s(" · \(eff)", dim: true))
        }
        let right: CodexTUILine? = narrow ? nil : [.s("OPad", dim: true)]
        let footText: String
        if narrow {
            footText = "/model · ⏎ send · ^d exit"
        } else if w < 70 {
            footText = "/model · /effort · ⏎ send · ^o steps · ^d exit"
        } else {
            footText = "/model · /effort · ⏎ send · ctrl+o steps · ctrl+d exit"
        }
        let foot: CodexTUILine = [.s(footText, dim: true)]
        let footR: CodexTUILine? = (!narrow && threadId != nil) ? [.s(String(threadId!.prefix(8)), dim: true)] : nil

        let selection = editor.selectionSpan
        let maxTextCols = composerTextWidth
        var body: [CodexTUILine] = []
        for (idx, row) in layout.visibleRows.enumerated() {
            let promptPrefix: CodexTUISeg = (idx == 0 && layout.viewTop == 0)
                ? .s("❯ ", color: .accent, bold: true)
                : .s("  ", dim: true)
            let inlineCaretCol: Int? = (renderInlineCaret && selection == nil && idx == layout.cursorRow)
                ? min(max(0, layout.cursorCol), max(0, maxTextCols - 1))
                : nil
            if editor.isEmpty && idx == 0 {
                let placeholder = isRunningTurn ? "Queue a follow-up…" : "Ask Codex anything…"
                if renderInlineCaret {
                    let firstCh = String(placeholder.prefix(1))
                    let rest = String(placeholder.dropFirst())
                    body.append([
                        promptPrefix,
                        .s(firstCh, color: .accent, bold: true, inverse: true),
                        .s(rest, dim: true)
                    ])
                } else {
                    body.append([promptPrefix, .s(placeholder, dim: true)])
                }
            } else {
                let rowSegs = renderEditorRow(row, selection: selection, caretCol: inlineCaretCol)
                body.append([promptPrefix] + rowSegs)
            }
        }
        let lines = CodexTUICard.renderCard(
            width: w,
            color: isRunningTurn ? nil : .accent,
            dim: isRunningTurn,
            title: title,
            right: right,
            foot: foot,
            footR: footR,
            body: body
        )
        return (lines, layout.cursorRow, layout.cursorCol)
    }

    private func renderEditorRow(_ row: CodexTUIEditor.Row, selection: (Int, Int)?, caretCol: Int? = nil) -> CodexTUILine {
        let text = row.start < row.end ? CodexTUIEditor.slice(editor.value, from: row.start, to: row.end) : ""
        if let caretCol, selection == nil {
            var before = ""
            var caretChar = " "
            var after = ""
            var col = 0
            var placed = false
            for ch in text {
                let cw = max(1, CodexTUIWidth.displayWidth(String(ch)))
                if !placed && col >= caretCol {
                    caretChar = String(ch)
                    placed = true
                } else if !placed {
                    before.append(ch)
                } else {
                    after.append(ch)
                }
                col += cw
            }
            var segs: CodexTUILine = []
            if !before.isEmpty { segs.append(.s(before)) }
            segs.append(.s(caretChar, color: .accent, bold: true, inverse: true))
            if !after.isEmpty { segs.append(.s(after)) }
            return segs
        }
        guard row.start < row.end else { return [] }
        guard let (selA, selB) = selection, selB > row.start && selA < row.end else {
            return [.s(text)]
        }
        let a = max(row.start, selA)
        let b = min(row.end, selB)
        var segs: CodexTUILine = []
        if row.start < a {
            segs.append(.s(CodexTUIEditor.slice(editor.value, from: row.start, to: a)))
        }
        if a < b {
            segs.append(.s(CodexTUIEditor.slice(editor.value, from: a, to: b), inverse: true))
        }
        if b < row.end {
            segs.append(.s(CodexTUIEditor.slice(editor.value, from: b, to: row.end)))
        }
        return segs
    }

    /// Computes blank spacer rows pinning the composer flush to `rows` while static history is shorter than the screen.
    static func anchorGap(rows: Int, staticLines: Int, liveHeight: Int) -> Int {
        guard rows > 0 else { return 0 }
        let maxSpacer = max(0, rows - max(0, liveHeight))
        let fill = max(0, rows - max(0, staticLines) - max(0, liveHeight))
        return min(maxSpacer, fill)
    }

    // MARK: - Formatting Helpers

    private static func classifyCommandTool(_ command: String) -> String {
        let first = command.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
        switch first {
        case "cat", "head", "tail", "sed", "nl", "ls", "stat": return "Read"
        case "rg", "grep", "find", "fd": return "Search"
        case "curl", "wget": return "Web"
        default: return "Bash"
        }
    }

    private static func workingLabel(steps: [ToolStep]) -> String {
        guard let last = steps.last, last.durationMs == nil else {
            return steps.isEmpty ? "Thinking…" : "Working…"
        }
        let verb: String
        switch last.tool {
        case "Read": verb = "Reading"
        case "Edit", "Write": verb = "Editing"
        case "Search": verb = "Searching"
        case "Web": verb = "Fetching"
        default: verb = "Running"
        }
        let shortArg = last.arg.count > 34 ? String(last.arg.prefix(33)) + "…" : last.arg
        return shortArg.isEmpty ? "\(verb)…" : "\(verb) \(shortArg)…"
    }

    private static func formatStepMs(_ ms: Int) -> String {
        let sec = max(0.1, Double(ms) / 1000.0)
        return sec < 10 ? String(format: "%.1fs", sec) : "\(Int(sec.rounded()))s"
    }

    static func formatCompactTokens(_ n: Int) -> String {
        if n < 1_000 { return "\(n) tok" }
        if n < 1_000_000 { return String(format: "%.1fk tok", Double(n) / 1000.0) }
        return String(format: "%.2fM tok", Double(n) / 1_000_000.0)
    }

    private static func formatElapsed(_ sec: Double) -> String {
        if sec < 1.0 { return "<1s" }
        if sec < 60.0 { return String(format: "%.1fs", sec) }
        let m = Int(sec) / 60
        let s = Int(sec) % 60
        return "\(m)m \(s)s"
    }

    private static func formatCommaInt(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        f.usesGroupingSeparator = true
        f.locale = Locale(identifier: "en_US")
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    private static func renderSparkline(_ buckets: [Int]) -> String {
        let peak = max(1, buckets.max() ?? 1)
        return buckets.map { v in
            let idx = min(waveBars.count - 1, Int((Double(v) / Double(peak)) * Double(waveBars.count - 1)))
            return waveBars[idx]
        }.joined()
    }

    private static func sparkWave(tick: Int) -> String {
        let pattern = [1, 2, 4, 6, 4, 2, 1]
        return (0..<7).map { i in
            let level = pattern[(i + tick) % pattern.count]
            return waveBars[level]
        }.joined()
    }

    private static func uniqueOrdered(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for v in values where seen.insert(v).inserted {
            out.append(v)
        }
        return out
    }
}
