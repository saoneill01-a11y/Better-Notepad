import AppKit

/// Colors PowerShell scripts in the editor. Only colors change: the font, and the text, stay as they are.
@MainActor
enum PowerShellStyler {
    /// Scripts larger than this are shown without colors to keep typing fast.
    static let maxStyledLength = 1_000_000

    static func color(for kind: PowerShellLexer.Kind) -> NSColor {
        switch kind {
        case .comment: return Theme.codeComment
        case .string: return Theme.codeString
        case .variable: return Theme.codeVariable
        case .number: return Theme.codeNumber
        case .keyword: return Theme.codeKeyword
        case .command, .function: return Theme.codeCommand
        case .parameter, .operatorSign: return Theme.codeParameter
        case .type: return Theme.codeType
        case .member: return .textColor
        }
    }

    /// Colors everything that intersects `range`.
    static func style(_ storage: NSTextStorage, tokens: [PowerShellLexer.Token], range: NSRange,
                      base: NSFont, paragraph: NSParagraphStyle?) {
        guard range.length > 0 else { return }
        storage.setAttributes(MarkdownStyler.baseAttributes(base, paragraph), range: range)
        var k = firstToken(in: tokens, endingAfter: range.location)
        while k < tokens.count, tokens[k].start < NSMaxRange(range) {
            let token = tokens[k]
            k += 1
            guard token.kind != .member else { continue }   // plain text color
            let part = NSIntersectionRange(NSRange(location: token.start, length: token.length), range)
            if part.length > 0 { storage.addAttribute(.foregroundColor, value: color(for: token.kind), range: part) }
        }
    }

    /// What needs recoloring after an edit: the edited lines, plus everything whose token changed.
    /// Typing a quote can recolor the rest of the script; typing a letter usually touches one word.
    static func changedRange(old: [PowerShellLexer.Token], new: [PowerShellLexer.Token], edited: NSRange,
                             delta: Int, text: NSString) -> NSRange {
        let lines = text.lineRange(for: NSRange(location: min(edited.location, text.length),
                                                length: min(edited.length, text.length - min(edited.location, text.length))))
        var first = 0
        while first < old.count, first < new.count, old[first] == new[first] { first += 1 }
        var last = 0
        while last < old.count - first, last < new.count - first {
            let a = old[old.count - 1 - last], b = new[new.count - 1 - last]
            guard a.kind == b.kind, a.length == b.length, a.start + delta == b.start else { break }
            last += 1
        }
        var start = lines.location
        var end = NSMaxRange(lines)
        if first < new.count - last {
            start = min(start, new[first].start)
            end = max(end, new[new.count - 1 - last].end)
        }
        // Tokens that disappeared leave text behind that must lose its color.
        if first < old.count - last {
            start = min(start, old[first].start)
            end = max(end, old[old.count - 1 - last].end + delta)
        }
        start = max(0, min(start, text.length))
        end = max(start, min(end, text.length))
        return NSRange(location: start, length: end - start)
    }

    private static func firstToken(in tokens: [PowerShellLexer.Token], endingAfter position: Int) -> Int {
        var low = 0, high = tokens.count
        while low < high {
            let mid = (low + high) / 2
            if tokens[mid].end > position { high = mid } else { low = mid + 1 }
        }
        return low
    }
}
