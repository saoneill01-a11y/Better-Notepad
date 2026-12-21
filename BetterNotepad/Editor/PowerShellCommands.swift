import AppKit

/// How a tab is shown and edited. The text on disk is the same in every mode.
enum DocumentMode: String, CaseIterable {
    case plain, markdown, powerShell

    var displayName: String {
        switch self {
        case .plain: return "Plain Text"
        case .markdown: return "Markdown"
        case .powerShell: return "PowerShell"
        }
    }

    /// Extension suggested for an untitled tab.
    var fileExtension: String {
        switch self {
        case .plain: return "txt"
        case .markdown: return "md"
        case .powerShell: return "ps1"
        }
    }
}

enum PowerShellFiles {
    static let extensions: Set<String> = ["ps1", "psm1", "psd1", "pssc", "psrc"]

    static func isPowerShell(_ url: URL?) -> Bool {
        guard let ext = url?.pathExtension.lowercased() else { return false }
        return extensions.contains(ext)
    }

    /// How new scripts are saved. Windows PowerShell 5.1 reads a file without a byte order mark in
    /// the old Windows encoding, which garbles accents, dashes and curly quotes.
    static let newFileEncoding = TextEncodingKind.utf8BOM
    static let newFileLineEnding = LineEnding.crlf

    /// A comment line without its `#` or `<#`, for tab titles and file names.
    static func plainTitle(_ line: String) -> String {
        String(line.drop { "<# \t".contains($0) }).trimmingCharacters(in: .whitespaces)
    }
}

/// Editing help for PowerShell tabs. Every action is one undoable edit of the text.
@MainActor
extension EditorTab {
    private func isBlank(_ c: unichar) -> Bool { c == 32 || c == 9 }

    private func leadingWhitespace(ofLineAt location: Int, upTo limit: Int = .max) -> NSRange {
        let ns = nsText
        let start = ns.lineRange(for: NSRange(location: min(location, ns.length), length: 0)).location
        var p = start
        while p < min(ns.length, limit), isBlank(ns.character(at: p)) { p += 1 }
        return NSRange(location: start, length: p - start)
    }

    private var indentation: PowerShellFormatter.Indentation {
        PowerShellFormatter.detectIndentation(in: nsText)
    }

    /// True inside a string, here-string or block comment, where spacing belongs to the text.
    private func isVerbatim(_ location: Int) -> Bool {
        powerShellCode.verbatim.contains { r in
            guard r.location < location else { return false }
            if location < NSMaxRange(r) { return true }
            // An unfinished one runs to the end of the text.
            return location == NSMaxRange(r) && location == length && !isClosed(r)
        }
    }

    private func isClosed(_ r: NSRange) -> Bool {
        let s = nsText.substring(with: r)
        if s.hasPrefix("<#") { return s.count >= 4 && s.hasSuffix("#>") }
        if s.hasPrefix("@") { return s.hasSuffix("\n'@") || s.hasSuffix("\n\"@") }
        return s.count >= 2 && s.last == s.first
    }

    // MARK: Return

    /// Return keeps the indentation, adds a level after an opening bracket or a line that
    /// continues, and puts a waiting `}` on its own line.
    func newlineInScript() -> Bool {
        let selection = textView.selectedRange()
        let ns = nsText
        // The closing "@ of a here-string must start its line, so nothing is added inside strings.
        if isVerbatim(selection.location) { return false }

        let lead = ns.substring(with: leadingWhitespace(ofLineAt: selection.location, upTo: selection.location))
        let lineStart = ns.lineRange(for: NSRange(location: selection.location, length: 0)).location
        var before = selection.location
        while before > lineStart, isBlank(ns.character(at: before - 1)) { before -= 1 }
        var after = NSMaxRange(selection)
        while after < ns.length, isBlank(ns.character(at: after)) { after += 1 }

        let code = powerShellCode
        let opens = code.brackets.contains { $0.position == before - 1 && $0.opens }
        let closesNext = opens && code.brackets.contains { $0.position == after && !$0.opens }
        let continues = before > lineStart && [124, 96].contains(ns.character(at: before - 1))   // | or `
            && !code.tokens.contains { $0.kind == .comment && $0.start < before && before <= $0.end }
        let unit = indentation.unit
        var insert = "\n" + lead
        if opens {
            insert += unit
        } else if continues, !lineContinues(before: lineStart) {
            insert += unit
        }
        let caret = selection.location + (insert as NSString).length
        if closesNext { insert += "\n" + lead }
        let target = NSRange(location: selection.location, length: after - selection.location)
        replace(target, with: insert, select: NSRange(location: caret, length: 0), undoName: "Typing")
        textView.scrollRangeToVisible(textView.selectedRange())
        return true
    }

    /// The line above `lineStart` ends with a pipe or backtick, so this one is already indented for it.
    private func lineContinues(before lineStart: Int) -> Bool {
        let ns = nsText
        var p = lineStart - 1
        while p > 0, isBlank(ns.character(at: p - 1)) { p -= 1 }
        return p > 0 && [124, 96].contains(ns.character(at: p - 1))
    }

    // MARK: Tab

    /// Tab indents the selected lines, or inserts spaces up to the next stop.
    func tabInScript() -> Bool {
        let selection = textView.selectedRange()
        if selection.length > 0, nsText.substring(with: selection).contains("\n") {
            shiftLines(outdent: false)
            return true
        }
        let unit = indentation.unit
        guard unit != "\t" else { return false }
        let width = unit.utf16.count
        let lineStart = nsText.lineRange(for: NSRange(location: selection.location, length: 0)).location
        let spaces = width - (selection.location - lineStart) % width
        textView.insertText(String(repeating: " ", count: spaces), replacementRange: selection)
        return true
    }

    func shiftLines(outdent: Bool) {
        let unit = indentation.unit
        editLines(undoName: outdent ? "Decrease Indent" : "Increase Indent") { line in
            guard outdent else { return line.isEmpty ? line : unit + line }
            if line.hasPrefix("\t") { return String(line.dropFirst()) }
            let spaces = line.prefix(while: { $0 == " " }).count
            return String(line.dropFirst(min(spaces, unit == "\t" ? 4 : unit.count)))
        }
    }

    // MARK: Comments

    /// Puts `# ` in front of the selected lines, or takes it away if they all have it.
    func toggleComment() {
        let ns = nsText
        let lines = ns.substring(with: selectedLines()).components(separatedBy: "\n")
        let filled = lines.filter { !$0.allSatisfy(\.isWhitespace) }
        guard !filled.isEmpty else { return }
        let commented = filled.allSatisfy { $0.drop(while: \.isWhitespace).hasPrefix("#") }
        let column = filled.map { $0.prefix(while: { $0 == " " || $0 == "\t" }).count }.min() ?? 0
        editLines(undoName: commented ? "Uncomment" : "Comment") { line in
            if line.allSatisfy(\.isWhitespace) { return line }
            if commented {
                let lead = line.prefix(while: \.isWhitespace)
                var rest = line.dropFirst(lead.count + 1)
                if rest.hasPrefix(" ") { rest = rest.dropFirst() }
                return String(lead + rest)
            }
            return String(line.prefix(column)) + "# " + String(line.dropFirst(column))
        }
    }

    /// The whole lines the selection touches, without the last line break.
    private func selectedLines() -> NSRange {
        let ns = nsText
        var selection = textView.selectedRange()
        // A selection that ends at the start of a line doesn't include that line.
        if selection.length > 0, ns.character(at: NSMaxRange(selection) - 1) == 10 { selection.length -= 1 }
        var r = ns.lineRange(for: selection)
        if r.length > 0, ns.character(at: NSMaxRange(r) - 1) == 10 { r.length -= 1 }
        return r
    }

    private func editLines(undoName: String, _ transform: (String) -> String) {
        let range = selectedLines()
        let selection = textView.selectedRange()
        let old = nsText.substring(with: range)
        let oldLines = old.components(separatedBy: "\n")
        let newLines = oldLines.map(transform)
        let new = newLines.joined(separator: "\n")
        guard new != old else { return }
        let newLength = (new as NSString).length
        var select = NSRange(location: range.location, length: newLength)
        if selection.length == 0 {
            // Keep the caret on the same character.
            let shift = newLength - range.length
            select = NSRange(location: max(range.location, selection.location + shift), length: 0)
        }
        replace(range, with: new, select: select, undoName: undoName)
    }

    // MARK: Closing brackets

    /// Typing `}` or `)` on an empty line lines it up with the line that opened it.
    func closeBracketInScript(_ bracket: String, at range: NSRange) -> Bool {
        let ns = nsText
        let lead = leadingWhitespace(ofLineAt: range.location, upTo: range.location)
        guard range.length == 0, NSMaxRange(lead) == range.location, !isVerbatim(range.location) else { return false }
        var open: [Int] = []
        for b in powerShellCode.brackets {
            guard b.position < range.location else { break }
            if b.opens { open.append(b.position) } else { _ = open.popLast() }
        }
        guard let position = open.last, position < lead.location else { return false }
        let wanted = ns.substring(with: leadingWhitespace(ofLineAt: position))
        guard wanted != ns.substring(with: lead) else { return false }
        replace(lead, with: wanted + bracket,
                select: NSRange(location: lead.location + (wanted as NSString).length + 1, length: 0), undoName: "Typing")
        return true
    }

    // MARK: Format

    /// Re-indents the selected lines, or the whole script, and trims trailing spaces.
    /// Returns false if the script was already tidy.
    @discardableResult
    func formatScript() -> Bool {
        let ns = nsText
        let selection = textView.selectedRange()
        let whole = selection.length == 0
        let range = whole ? NSRange(location: 0, length: ns.length) : selection
        guard let change = PowerShellFormatter.format(ns, lexed: PowerShellLexer.lex(ns), range: range,
                                                      indentation: indentation) else { return false }
        // Afterwards the caret is on the same line, at the same place in its text.
        let line = lineIndex.lineNumber(at: selection.location)
        let lead = leadingWhitespace(ofLineAt: selection.location)
        let column = max(0, selection.location - NSMaxRange(lead))
        let top = scrollView.contentView.bounds.origin
        let length = (change.replacement as NSString).length
        replace(change.range, with: change.replacement,
                select: NSRange(location: change.range.location, length: whole ? 0 : length), undoName: "Format Script")
        if whole {
            let start = lineIndex.lineStart(line)
            let newLead = leadingWhitespace(ofLineAt: start)
            let lineEnd = line + 1 < lineIndex.lineCount ? lineIndex.lineStart(line + 1) - 1 : self.length
            textView.setSelectedRange(NSRange(location: min(NSMaxRange(newLead) + column, lineEnd), length: 0))
            textView.scroll(top)
        }
        return true
    }
}
