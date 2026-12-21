import Foundation

/// Tidies the layout of a PowerShell script. It only ever changes spaces and tabs at the start of a
/// line and removes them from the end, and never inside strings, here-strings or block comments, so
/// the script does exactly what it did before.
enum PowerShellFormatter {
    struct Indentation: Equatable {
        /// One level: a tab, or a number of spaces.
        var unit: String
        static let standard = Indentation(unit: "    ")
    }

    /// What the file already uses: tabs, or the most common step between indented lines. Four spaces
    /// (the PowerShell convention) when there is nothing to go by.
    static func detectIndentation(in text: NSString) -> Indentation {
        var tabs = 0, spaces = 0
        var steps: [Int: Int] = [:]
        var previous = 0
        var location = 0, line = 0
        while location < text.length, line < 5000 {
            var end = 0, contentsEnd = 0
            text.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            var p = location
            while p < contentsEnd, text.character(at: p) == 32 { p += 1 }
            let width = p - location
            if p < contentsEnd {   // not a blank line
                if text.character(at: location) == 9 {
                    tabs += 1
                } else if text.character(at: p) != 9 {
                    if width > 0 { spaces += 1 }
                    let step = width - previous
                    if [2, 3, 4, 8].contains(step) { steps[step, default: 0] += 1 }
                    previous = width
                }
            }
            location = end
            line += 1
        }
        if tabs > spaces { return Indentation(unit: "\t") }
        // Go by the file only when it is clearly consistent; a messy script gets the standard.
        let total = steps.values.reduce(0, +)
        guard let best = steps.max(by: { ($0.value, $0.key) < ($1.value, $1.key) }),
              best.value >= 3, best.value * 10 >= total * 6 else { return .standard }
        return Indentation(unit: String(repeating: " ", count: best.key))
    }

    private struct OpenBracket {
        var character: UInt16
        /// Level of the statement that opened it; the closing bracket goes back there.
        var outer: Int
        /// Level of the lines inside.
        var inner: Int
        var line: Int
        /// Extra level while a statement inside continues over several lines (nil: not continuing).
        var continuation: Int?
        /// The current statement began on a line of its own inside the bracket.
        var hasOwnLines = false
    }

    /// The formatted text of the lines that intersect `range`, and the range they replace.
    /// Returns nil if nothing needs to change.
    static func format(_ text: NSString, lexed: PowerShellLexer.Result, range: NSRange,
                       indentation: Indentation) -> (range: NSRange, replacement: String)? {
        // Line starts.
        var starts = [0]
        var units = [UInt16](repeating: 0, count: text.length)
        text.getCharacters(&units, range: NSRange(location: 0, length: text.length))
        for (i, c) in units.enumerated() where c == 10 { starts.append(i + 1) }
        func lineIndex(_ position: Int) -> Int {
            var low = 0, high = starts.count - 1
            while low < high {
                let mid = (low + high + 1) / 2
                if starts[mid] <= position { low = mid } else { high = mid - 1 }
            }
            return low
        }

        // Which line each opening bracket is closed on.
        let brackets = lexed.brackets
        var closingLine = [Int](repeating: Int.max, count: brackets.count)
        var open: [Int] = []
        for (k, b) in brackets.enumerated() {
            if b.opens { open.append(k) } else if let o = open.popLast() { closingLine[o] = lineIndex(b.position) }
        }

        var root = OpenBracket(character: 0, outer: 0, inner: 0, line: -1, continuation: nil, hasOwnLines: true)
        var stack: [OpenBracket] = []
        var bracketAt = 0, verbatimAt = 0, continuationAt = 0
        let wanted = lineIndex(min(range.location, text.length))
            ... lineIndex(range.length > 0 ? min(NSMaxRange(range) - 1, text.length) : min(range.location, text.length))
        var out: [UInt16] = []
        let unit = Array(indentation.unit.utf16)
        var previousContinues = false
        var previousSign: UInt16 = 0

        for line in 0..<starts.count {
            let start = starts[line]
            let end = line + 1 < starts.count ? starts[line + 1] - 1 : units.count   // without the "\n"
            var content = start
            while content < end, units[content] == 32 || units[content] == 9 || units[content] == 0xA0 { content += 1 }

            // Is the start or the end of this line inside a string or block comment?
            while verbatimAt < lexed.verbatim.count, NSMaxRange(lexed.verbatim[verbatimAt]) <= start { verbatimAt += 1 }
            let startsInside = verbatimAt < lexed.verbatim.count && lexed.verbatim[verbatimAt].location < start
            var v = verbatimAt
            while v < lexed.verbatim.count, NSMaxRange(lexed.verbatim[v]) <= end { v += 1 }
            let endsInside = v < lexed.verbatim.count && lexed.verbatim[v].location < end

            let blank = content == end
            var level = 0

            // Closing brackets at the start of the line take it back to where they were opened.
            var leading = bracketAt
            var position = content
            var leadingOuter: Int?
            if !startsInside {
                while leading < brackets.count, !brackets[leading].opens, brackets[leading].position == position {
                    if let closed = stack.popLast() { leadingOuter = closed.outer }
                    leading += 1
                    position += 1
                    while position < end, units[position] == 32 || units[position] == 9 { position += 1 }
                }
            }
            bracketAt = leading

            // Continuation of the previous line (`|`, `,`, an operator, a backtick, or a leading `|`).
            let isComment = content < end && units[content] == 35
            if !blank, !startsInside {
                var current = stack.last ?? root
                let continues = previousContinues || units[content] == 124
                if let leadingOuter {
                    level = leadingOuter
                    current.hasOwnLines = true
                    // `} |` keeps whatever level the statement had: its own lines stay where they are.
                } else {
                    if isComment {
                        level = current.inner + (previousContinues ? current.continuation ?? 0 : 0)
                    } else {
                        if continues {
                            if current.continuation == nil {
                                // A list in ( ) isn't indented further; nor is text that started
                                // on the same line as its bracket.
                                let isList = previousSign == 44 && current.character != 0 && current.character != 123
                                current.continuation = current.hasOwnLines && !isList ? 1 : 0
                            }
                        } else {
                            current.continuation = nil
                        }
                        level = current.inner + (current.continuation ?? 0)
                        current.hasOwnLines = true
                    }
                }
                if stack.isEmpty { root = current } else { stack[stack.count - 1] = current }
            }

            // Walk the remaining brackets of this line.
            var effective = level
            var openedHere: [(closes: Int, inner: Int)] = []
            while bracketAt < brackets.count, brackets[bracketAt].position < end {
                let b = brackets[bracketAt]
                if b.opens {
                    let closes = closingLine[bracketAt]
                    let base = openedHere.last?.inner ?? effective
                    if let same = openedHere.first(where: { $0.closes == closes }) {
                        // `foo(@{` … `})` indents once.
                        stack.append(OpenBracket(character: b.character, outer: same.inner - 1, inner: same.inner, line: line))
                        openedHere.append((closes, same.inner))
                    } else {
                        stack.append(OpenBracket(character: b.character, outer: base, inner: base + 1, line: line))
                        openedHere.append((closes, base + 1))
                    }
                } else if let closed = stack.popLast() {
                    if closed.line == line {
                        if !openedHere.isEmpty { openedHere.removeLast() }
                    } else {
                        effective = closed.outer
                    }
                }
                bracketAt += 1
            }

            // Does this line carry on to the next? (Comments and blank lines don't change that.)
            var sign: Int?
            while continuationAt < lexed.continuations.count, lexed.continuations[continuationAt] < end {
                if lexed.continuations[continuationAt] >= start { sign = lexed.continuations[continuationAt] }
                continuationAt += 1
            }
            if let sign {
                previousContinues = true
                previousSign = units[sign]
            } else if !blank, !(isComment && !startsInside) {
                previousContinues = false
            }

            guard wanted.contains(line) else { continue }
            // Trailing spaces go, unless they belong to a string or follow a backtick (which escapes them).
            var tail = end
            if !endsInside {
                while tail > start, units[tail - 1] == 32 || units[tail - 1] == 9 { tail -= 1 }
                if tail < end, tail > start, units[tail - 1] == 96 { tail = end }
            }
            if startsInside {
                out.append(contentsOf: units[start..<max(start, tail)])
            } else if !blank {
                for _ in 0..<level { out.append(contentsOf: unit) }
                out.append(contentsOf: units[content..<tail])
            }
            if line < wanted.upperBound { out.append(10) }
        }

        let lastEnd = wanted.upperBound + 1 < starts.count ? starts[wanted.upperBound + 1] - 1 : units.count
        let replaced = starts[wanted.lowerBound]..<lastEnd
        // Trim what didn't change, so undo and redraw stay small.
        var from = 0
        while from < out.count, from < replaced.count, out[from] == units[replaced.lowerBound + from] { from += 1 }
        if from == out.count, from == replaced.count { return nil }
        var back = 0
        while back < out.count - from, back < replaced.count - from,
              out[out.count - 1 - back] == units[replaced.upperBound - 1 - back] { back += 1 }
        return (NSRange(location: replaced.lowerBound + from, length: replaced.count - from - back),
                String(decoding: out[from..<(out.count - back)], as: UTF16.self))
    }
}
