import Foundation

/// Splits a PowerShell script into colored tokens, and records what the formatter needs: where
/// brackets open and close, and which stretches of text (strings, here-strings, block comments)
/// must never be touched.
///
/// It follows PowerShell's own two modes: after a command name the rest is *arguments* (bare words
/// are text, `-Name` is a parameter); everywhere else it is an *expression* (`-eq` is an operator,
/// `[x]` is a type). It never fails: unfinished code is colored as far as it makes sense.
struct PowerShellLexer {
    enum Kind: UInt8 {
        case comment, string, variable, number, keyword, command, parameter, operatorSign, type, member, function
    }

    struct Token: Equatable {
        var start: Int
        var length: Int
        var kind: Kind
        var end: Int { start + length }
    }

    struct Bracket {
        var position: Int
        /// The opening or closing character itself (`{ } ( ) [ ]`).
        var character: UInt16
        var opens: Bool
    }

    struct Result {
        /// In text order; a string with variables inside is split around them.
        var tokens: [Token] = []
        /// Brackets of the code itself, not those inside strings.
        var brackets: [Bracket] = []
        /// Whole strings, here-strings and block comments.
        var verbatim: [NSRange] = []
        /// Where a line ends with something that continues on the next one: position of that sign.
        var continuations: [Int] = []
    }

    static func lex(_ text: NSString) -> Result {
        var units = [UInt16](repeating: 0, count: text.length)
        text.getCharacters(&units, range: NSRange(location: 0, length: text.length))
        return units.withUnsafeBufferPointer { buffer in
            var lexer = PowerShellLexer(buffer)
            _ = lexer.run(from: 0, untilParen: false)
            return lexer.result
        }
    }

    // MARK: - State

    private enum Mode { case start, expression, arguments }

    private enum GroupKind { case code, block, hash, values, attribute }

    private struct Group {
        var kind: GroupKind
        var mode: Mode = .start
        /// The statement began with a keyword such as `if`, so a closing brace ends a block.
        var keywordStatement = false
        /// In a hash table or enum: the next word is a key, not a command.
        var expectsKey = false
        /// Right after a pipe: `foreach` is a command there, not the keyword.
        var afterPipe = false
        /// The next word names a function or class.
        var expectsName = false
        /// The next `{` opens an enum body, whose words are names.
        var enumBody = false
        /// Right after `&` or `.`: the next word or value is what gets run.
        var invokes = false
        var usingStatement = false
    }

    private let u: UnsafeBufferPointer<UInt16>
    private let n: Int
    private var i = 0
    private var stringDepth = 0
    private var result = Result()

    private init(_ buffer: UnsafeBufferPointer<UInt16>) {
        u = buffer
        n = buffer.count
    }

    // MARK: - Characters

    private static let nl: UInt16 = 10
    private static let backtick: UInt16 = 96
    private static let dollar: UInt16 = 36
    private static let hash: UInt16 = 35
    private static let at: UInt16 = 64
    private static let dot: UInt16 = 46
    private static let colon: UInt16 = 58
    private static let openParen: UInt16 = 40, closeParen: UInt16 = 41
    private static let openBrace: UInt16 = 123, closeBrace: UInt16 = 125
    private static let openBracket: UInt16 = 91, closeBracket: UInt16 = 93
    private static let semicolon: UInt16 = 59, comma: UInt16 = 44, pipe: UInt16 = 124, ampersand: UInt16 = 38
    private static let equals: UInt16 = 61, less: UInt16 = 60, greater: UInt16 = 62

    @inline(__always) private func at(_ p: Int) -> UInt16 { p >= 0 && p < n ? u[p] : 0 }
    private func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 0xA0 || c == 13 || c == 11 || c == 12 }
    private func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }
    private func isLetter(_ c: UInt16) -> Bool {
        if (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 { return true }
        guard c >= 0xAA, let s = UnicodeScalar(UInt32(c)) else { return false }
        return s.properties.isAlphabetic
    }
    private func isWord(_ c: UInt16) -> Bool { isLetter(c) || isDigit(c) }
    /// PowerShell also accepts the curly quotes and long dashes that word processors insert.
    private func isSingleQuote(_ c: UInt16) -> Bool { c == 39 || (c >= 0x2018 && c <= 0x201B) }
    private func isDoubleQuote(_ c: UInt16) -> Bool { c == 34 || (c >= 0x201C && c <= 0x201E) }
    private func isDash(_ c: UInt16) -> Bool { c == 45 || (c >= 0x2013 && c <= 0x2015) }
    /// Ends a bare word in arguments.
    private func endsWord(_ c: UInt16) -> Bool {
        switch c {
        case 0, Self.nl, Self.openBrace, Self.closeBrace, Self.openParen, Self.closeParen, Self.semicolon,
             Self.comma, Self.pipe, Self.ampersand, Self.less, Self.greater: return true
        default: return isSpace(c) || isSingleQuote(c) || isDoubleQuote(c)
        }
    }

    private func word(_ start: Int, _ end: Int) -> String {
        String(decoding: UnsafeBufferPointer(rebasing: u[start..<end]), as: UTF16.self).lowercased()
    }

    /// First character after spaces and tabs (same line).
    private func nextVisible(_ p: Int) -> UInt16 {
        var p = p
        while p < n, isSpace(u[p]) { p += 1 }
        return at(p)
    }

    /// First character after any whitespace, newlines included.
    private func nextVisibleAnyLine(_ p: Int) -> UInt16 {
        var p = p
        while p < n, isSpace(u[p]) || u[p] == Self.nl { p += 1 }
        return at(p)
    }

    /// ` Name {` follows (as in `data Messages { … }`).
    private func isNamedBlock(_ p: Int) -> Bool {
        var p = p
        while p < n, isSpace(u[p]) { p += 1 }
        guard isLetter(at(p)) else { return false }
        while p < n, isWord(u[p]) { p += 1 }
        return nextVisibleAnyLine(p) == Self.openBrace
    }

    private mutating func emit(_ start: Int, _ kind: Kind) {
        guard i > start else { return }
        result.tokens.append(Token(start: start, length: i - start, kind: kind))
    }

    // MARK: - Words

    private static let keywords: Set<String> = [
        "break", "catch", "class", "continue", "do", "dynamicparam", "else", "elseif", "enum", "exit",
        "filter", "finally", "for", "foreach", "function", "if", "param", "return", "switch", "throw",
        "trap", "try", "until", "using", "while", "workflow", "configuration", "hidden", "static",
    ]
    /// Keywords only when a block follows (they are ordinary command names otherwise).
    private static let blockKeywords: Set<String> = [
        "begin", "process", "end", "clean", "default", "data", "parallel", "sequence", "inlinescript",
    ]
    private static let operators: Set<String> = {
        var all: Set<String> = ["not", "and", "or", "xor", "band", "bor", "bxor", "bnot", "shl", "shr",
                                "is", "isnot", "as", "f", "join", "split", "csplit", "isplit"]
        for op in ["eq", "ne", "gt", "ge", "lt", "le", "like", "notlike", "match", "notmatch", "replace",
                   "contains", "notcontains", "in", "notin"] {
            all.formUnion([op, "c" + op, "i" + op])
        }
        return all
    }()

    // MARK: - Code

    /// Lexes code from `from`. Inside a string's `$( )` it stops after the matching parenthesis.
    private mutating func run(from: Int, untilParen: Bool) -> Int {
        i = from
        var stack: [Group] = [Group(kind: .code)]
        /// The previous token was a value ending exactly here, so `.x`, `::x`, `[` and `(` belong to it.
        var gluedValue = false
        var gluedMember = false
        /// That value was a type: `::x` belongs to it, but `[` starts another type.
        var gluedType = false
        /// The last sign on this line continues the statement on the next (`|`, `,`, `-and`, `=`…).
        var pendingContinuation: Int?

        func top() -> Int { stack.count - 1 }

        while i < n {
            let c = u[i]
            let t = top()
            let wasValue = gluedValue
            let wasMember = gluedMember
            let wasType = gluedType
            gluedValue = false
            gluedMember = false
            gluedType = false

            // Whitespace, line ends and line continuation.
            if isSpace(c) { i += 1; continue }
            if c == Self.nl {
                i += 1
                if let position = pendingContinuation {
                    if stringDepth == 0 { result.continuations.append(position) }
                    pendingContinuation = nil
                    continue
                }
                // `if (…)` with its `{` on the next line is still the same statement.
                if stack[t].keywordStatement, nextVisibleAnyLine(i) == Self.openBrace { continue }
                if stack[t].kind != .values, stack[t].kind != .attribute { endStatement(&stack[t]) }
                continue
            }
            if c == Self.backtick {
                if at(i + 1) == Self.nl || (at(i + 1) == 13 && at(i + 2) == Self.nl) {
                    if stringDepth == 0 { result.continuations.append(i) }
                    i += at(i + 1) == Self.nl ? 2 : 3
                    continue
                }
            }

            // Comments.
            if c == Self.hash {
                let start = i
                while i < n, u[i] != Self.nl { i += 1 }
                emit(start, .comment)
                continue
            }
            if c == Self.less, at(i + 1) == Self.hash {
                let start = i
                i += 2
                while i < n, !(u[i] == Self.hash && at(i + 1) == Self.greater) { i += 1 }
                i = min(n, i + 2)
                emit(start, .comment)
                addVerbatim(start)
                continue
            }
            pendingContinuation = nil

            // Strings.
            if isSingleQuote(c) || isDoubleQuote(c) || (c == Self.at && isHereStringStart(i)) {
                let start = i
                lexString()
                addVerbatim(start)
                valueRead(&stack[t])
                gluedValue = true
                continue
            }

            // Brackets.
            switch c {
            case Self.openParen:
                bracket(i, true)
                var group = Group(kind: .code)
                if wasMember {   // arguments of a method call
                    group.kind = .values
                    group.mode = .expression
                }
                valueRead(&stack[t])
                stack.append(group)
                i += 1
                continue
            case Self.openBrace:
                bracket(i, true)
                var group = Group(kind: .block)
                if stack[t].enumBody {
                    group.kind = .hash
                    group.expectsKey = true
                    stack[t].enumBody = false
                }
                stack[t].expectsName = false
                valueRead(&stack[t])
                stack.append(group)
                i += 1
                continue
            case Self.openBracket:
                // `[` right after a value is an index; anywhere else in an expression it is a type.
                if wasValue, !wasType {
                    bracket(i, true)
                    stack.append(Group(kind: .values, mode: .expression))
                    i += 1
                    continue
                }
                if stack[t].mode != .arguments || stack[t].invokes {
                    // An attribute (`[CmdletBinding()] param …`) doesn't start an expression; a type does.
                    if lexType(&stack) {
                        valueRead(&stack[t])
                        gluedValue = true
                        gluedType = true
                    }
                    continue
                }
                // In arguments a bare "[" starts a wildcard word: handled below.
            case Self.closeParen, Self.closeBrace, Self.closeBracket:
                if c == Self.closeParen, untilParen, stack.count == 1 {
                    i += 1
                    return i
                }
                bracket(i, false)
                i += 1
                if stack.count > 1 {
                    let closed = stack.removeLast()
                    let p = top()
                    if c == Self.closeBrace, stack[p].keywordStatement {
                        endStatement(&stack[p])
                    } else {
                        gluedValue = closed.kind != .attribute
                    }
                }
                continue
            case Self.semicolon:
                i += 1
                endStatement(&stack[t])
                continue
            case Self.comma:
                i += 1
                pendingContinuation = i - 1
                if stack[t].mode == .start { stack[t].mode = .expression }
                continue
            case Self.pipe, Self.ampersand:
                let start = i
                i += 1
                let doubled = at(i) == c
                if doubled { i += 1 }
                emit(start, .operatorSign)
                if c == Self.ampersand, !doubled {
                    // `& command` runs it; `2>&1` and a trailing `&` were not at the start.
                    if stack[t].mode != .arguments {
                        stack[t].mode = .arguments
                        stack[t].invokes = true
                    }
                    continue
                }
                endStatement(&stack[t])
                stack[t].expectsKey = false
                stack[t].afterPipe = !doubled
                pendingContinuation = start
                continue
            default:
                break
            }

            // Variables, splatting, @( ) and @{ }.
            if c == Self.dollar {
                if at(i + 1) == Self.openParen {
                    bracket(i + 1, true)
                    valueRead(&stack[t])
                    stack.append(Group(kind: .code))
                    i += 2
                    continue
                }
                let start = i
                if lexVariable() {
                    let name = word(start + 1, i)
                    emit(start, ["true", "false", "null"].contains(name) ? .keyword : .variable)
                    valueRead(&stack[t])
                    gluedValue = true
                } else {
                    i += 1
                }
                continue
            }
            if c == Self.at {
                let next = at(i + 1)
                if next == Self.openParen || next == Self.openBrace {
                    bracket(i + 1, true)
                    valueRead(&stack[t])
                    var group = Group(kind: next == Self.openBrace ? .hash : .code)
                    group.expectsKey = next == Self.openBrace
                    stack.append(group)
                    i += 2
                    continue
                }
                if isLetter(next) {
                    let start = i
                    i += 1
                    while i < n, isWord(u[i]) || (u[i] == Self.colon && isWord(at(i + 1))) { i += 1 }
                    emit(start, .variable)
                    valueRead(&stack[t])
                    continue
                }
                i += 1
                continue
            }

            // `.Member` and `::Member` on a value.
            if wasValue {
                let isStatic = c == Self.colon && at(i + 1) == Self.colon
                if isStatic || (c == Self.dot && at(i + 1) != Self.dot && !isSpace(at(i + 1))) {
                    i += isStatic ? 2 : 1
                    let start = i
                    while i < n, isWord(u[i]) { i += 1 }
                    emit(start, .member)
                    if i > start { gluedMember = true }
                    gluedValue = true
                    continue
                }
                // PowerShell 7's `?.` and `?[`.
                if c == 63, at(i + 1) == Self.dot || at(i + 1) == Self.openBracket { i += 1; gluedValue = true; continue }
            }

            // Redirection.
            if c == Self.less || c == Self.greater {
                lexRedirection(from: i)
                continue
            }

            switch stack[t].mode {
            case .start: lexStart(&stack[t], pending: &pendingContinuation)
            case .arguments: gluedValue = lexArgument(&stack[t])
            case .expression: gluedValue = lexExpression(&stack[t], pending: &pendingContinuation)
            }
        }
        return i
    }

    /// Back to "a new statement may start here".
    private func endStatement(_ g: inout Group) {
        g.mode = .start
        g.keywordStatement = false
        g.expectsKey = g.kind == .hash
        g.afterPipe = false
        g.expectsName = false
        g.enumBody = false
        g.invokes = false
        g.usingStatement = false
    }

    /// A value was read: at the start of a statement that makes it an expression.
    private func valueRead(_ g: inout Group) {
        if g.mode == .start { g.mode = .expression }
        g.invokes = false
    }

    private mutating func bracket(_ position: Int, _ opens: Bool) {
        if stringDepth == 0 { result.brackets.append(Bracket(position: position, character: u[position], opens: opens)) }
    }

    private mutating func addVerbatim(_ start: Int) {
        if stringDepth == 0 { result.verbatim.append(NSRange(location: start, length: i - start)) }
    }

    // MARK: Start of a statement

    private mutating func lexStart(_ g: inout Group, pending: inout Int?) {
        let c = u[i]
        let start = i

        if lexNumber() {
            emit(start, .number)
            g.mode = .expression
            return
        }
        // `. script.ps1` dot-sources; `.\script.ps1` is a command name.
        if c == Self.dot, isSpace(at(i + 1)) || at(i + 1) == Self.dollar || isDoubleQuote(at(i + 1))
            || isSingleQuote(at(i + 1)) || at(i + 1) == Self.openParen {
            i += 1
            emit(start, .operatorSign)
            g.mode = .arguments
            g.invokes = true
            return
        }
        if isDash(c) || c == 33 || c == 43 || c == Self.equals {   // - ! + =
            g.mode = .expression
            _ = lexExpression(&g, pending: &pending)
            return
        }
        if c == Self.colon, isLetter(at(i + 1)) {   // :label
            i += 1
            while i < n, isWord(u[i]) { i += 1 }
            emit(start, .function)
            return
        }

        // A bare word: keyword, hash-table key, or command.
        if g.expectsKey {
            while i < n, !endsWord(u[i]), u[i] != Self.equals { i += 1 }
        } else {
            scanWord()
        }
        if i == start { i += 1; return }
        var text = word(start, i)
        for prefix in ["hidden", "static"] where text.hasPrefix(prefix + "[") {   // hidden[string]$x
            i = start + prefix.utf16.count
            text = prefix
        }
        // `@{ A = if ($x) { 1 } else { 2 } }`: `else` carries on the value.
        let carriesOn = ["else", "elseif", "catch", "finally"].contains(text) && nextVisible(i) != Self.equals
        if g.expectsKey, !carriesOn {
            emit(start, .member)
            g.expectsKey = false
            g.mode = .expression
            return
        }
        let next = nextVisible(i)
        // `Name = value` in configurations, enums and hash tables.
        if next == Self.equals, text.utf16.allSatisfy(isWord) {
            emit(start, .member)
            g.mode = .expression
            return
        }
        let isKeyword = !g.afterPipe && (Self.keywords.contains(text)
            || (Self.blockKeywords.contains(text) && nextVisibleAnyLine(i) == Self.openBrace)
            || (text == "data" && isNamedBlock(i)))
        guard isKeyword else {
            emit(start, .command)
            g.mode = .arguments
            g.afterPipe = false
            return
        }
        emit(start, .keyword)
        switch text {
        case "return", "throw", "exit", "hidden", "static":
            g.keywordStatement = false   // what follows is a statement of its own
        case "break", "continue":
            g.mode = .arguments
        case "using":
            g.mode = .arguments
            g.usingStatement = true
        case "function", "filter", "workflow", "configuration", "class", "enum", "data":
            g.keywordStatement = true
            g.expectsName = true
            g.enumBody = text == "enum"
            g.mode = .expression
        case "switch":
            g.keywordStatement = true
            g.mode = .arguments
        default:
            g.keywordStatement = true
            g.mode = .expression
        }
    }

    /// Moves past a bare word (command names, paths, arguments).
    private mutating func scanWord() {
        while i < n {
            let c = u[i]
            if c == Self.backtick, i + 1 < n, u[i + 1] != Self.nl { i += 2; continue }
            if c == Self.dollar || c == Self.backtick || endsWord(c) { return }
            i += 1
        }
    }

    // MARK: Arguments

    /// Returns true when it read a value that `.x` or `[` could attach to.
    private mutating func lexArgument(_ g: inout Group) -> Bool {
        let c = u[i]
        let start = i
        if g.invokes {
            scanWord()
            if i == start { i += 1 }
            emit(start, .command)
            g.invokes = false
            return false
        }
        if isDash(c) {
            // `--%` passes the rest of the line through untouched.
            if isDash(at(i + 1)), at(i + 2) == 37 {
                i += 3
                emit(start, .operatorSign)
                while i < n, u[i] != Self.nl, u[i] != Self.pipe { i += 1 }
                return false
            }
            if isLetter(at(i + 1)) || at(i + 1) == 63 {
                i += 2
                while i < n, !endsWord(u[i]), u[i] != Self.colon, u[i] != Self.dot, u[i] != Self.openBracket,
                      u[i] != Self.dollar, u[i] != Self.backtick { i += 1 }
                if at(i) == Self.colon { i += 1 }
                emit(start, .parameter)
                return false
            }
        }
        if g.usingStatement {
            scanWord()
            if i == start { i += 1 }
            let text = word(start, i)
            emit(start, ["namespace", "module", "assembly", "type", "command"].contains(text) ? .keyword : .type)
            return false
        }
        // A number only when the whole word is one ("7zip" is not).
        if lexNumber() {
            if endsWord(at(i)) || at(i) == Self.dollar { emit(start, .number); return false }
            i = start
        }
        scanWord()
        if i == start { i += 1 }
        return false
    }

    // MARK: Expressions

    private mutating func lexExpression(_ g: inout Group, pending: inout Int?) -> Bool {
        let c = u[i]
        let start = i

        if isDash(c), isLetter(at(i + 1)) {
            i += 1
            while i < n, isLetter(u[i]) { i += 1 }
            let name = word(start + 1, i)
            emit(start, Self.operators.contains(name) ? .operatorSign : .parameter)
            pending = start
            return false
        }
        if lexNumber() {
            emit(start, .number)
            return false
        }
        if isLetter(c) {
            if g.expectsName {
                // Function names may hold dashes and scopes: `script:Get-Thing`.
                while i < n, !endsWord(u[i]), u[i] != Self.colon || isWord(at(i + 1)) { i += 1 }
                emit(start, .function)
                g.expectsName = false
                return false
            }
            while i < n, isWord(u[i]) { i += 1 }
            let text = word(start, i)
            if text == "in" {
                emit(start, .keyword)
                g.mode = .start
                g.keywordStatement = false
            } else if g.kind == .attribute {
                emit(start, .member)
            } else if g.keywordStatement, Self.keywords.contains(text) {
                emit(start, .keyword)   // `else if`, `do … while`
            } else if at(i) == Self.openParen {
                emit(start, .function)  // a method in a class
            } else if g.keywordStatement {
                emit(start, .type)      // class Dog : Animal
            }
            return false
        }

        // Signs. An assignment starts a new statement on its right-hand side.
        switch c {
        case Self.equals:
            i += 1
            emit(start, .operatorSign)
            assignmentRead(&g)
            pending = start
        case 43, 42, 47, 37, 45, 0x2013, 0x2014, 0x2015:   // + * / % -
            i += 1
            if at(i) == Self.equals {
                i += 1
                emit(start, .operatorSign)
                assignmentRead(&g)
            } else if at(i) == c, c == 43 || c == 45 {
                i += 1
                emit(start, .operatorSign)
                return false
            } else {
                emit(start, .operatorSign)
            }
            pending = start
        case 63 where at(i + 1) == 63:   // ?? and ??=
            i += 2
            let assigns = at(i) == Self.equals
            if assigns { i += 1 }
            emit(start, .operatorSign)
            if assigns { assignmentRead(&g) }
            pending = start
        case Self.dot where at(i + 1) == Self.dot:
            i += 2
            emit(start, .operatorSign)
            pending = start
        case 33, 63, Self.colon:   // ! and ? :
            i += 1
            emit(start, .operatorSign)
        default:
            i += 1
        }
        return false
    }

    private func assignmentRead(_ g: inout Group) {
        guard g.kind != .attribute, g.kind != .values else { return }
        g.mode = .start
        g.expectsKey = false
        g.keywordStatement = false
    }

    // MARK: Pieces

    private mutating func lexRedirection(from start: Int) {
        i += 1
        if at(i) == Self.greater { i += 1 }
        if at(i) == Self.ampersand, isDigit(at(i + 1)) { i += 2 }
        emit(start, .operatorSign)
    }

    /// `$name`, `$env:Path`, `${any text}`, `$_`, `$?`, `$$`, `$^`.
    private mutating func lexVariable() -> Bool {
        var p = i + 1
        let c = at(p)
        if c == Self.openBrace {
            while p < n, u[p] != Self.closeBrace {
                if u[p] == Self.nl { return false }
                p += u[p] == Self.backtick ? 2 : 1
            }
            guard p < n else { return false }
            i = p + 1
            return true
        }
        if c == Self.dollar || c == 94 || (c == 63 && !isWord(at(p + 1))) { i = p + 1; return true }
        guard isWord(c) || c == 63 else { return false }
        while p < n {
            if isWord(u[p]) || (u[p] == 63 && at(p + 1) != Self.dot && at(p + 1) != Self.openBracket) {
                p += 1
            } else if u[p] == Self.colon, isWord(at(p + 1)) || at(p + 1) == 63 {
                p += 1
            } else {
                break
            }
        }
        i = p
        return true
    }

    /// 42, 1.5e3, 0xFF, 0b101, 10KB, 5L, .5 — moves past it only if it really is a number.
    private mutating func lexNumber() -> Bool {
        var p = i
        guard isDigit(at(p)) || (at(p) == Self.dot && isDigit(at(p + 1))) else { return false }
        if at(p) == 48, at(p + 1) | 32 == 120 {   // 0x
            p += 2
            let digits = p
            while isDigit(at(p)) || (at(p) | 32 >= 97 && at(p) | 32 <= 102) { p += 1 }
            guard p > digits else { return false }
        } else if at(p) == 48, at(p + 1) | 32 == 98, at(p + 2) == 48 || at(p + 2) == 49 {   // 0b
            p += 2
            while at(p) == 48 || at(p) == 49 { p += 1 }
        } else {
            while isDigit(at(p)) { p += 1 }
            if at(p) == Self.dot, at(p + 1) != Self.dot, !isLetter(at(p + 1)) {
                p += 1
                while isDigit(at(p)) { p += 1 }
            }
            if at(p) | 32 == 101 {   // exponent
                var e = p + 1
                if at(e) == 43 || at(e) == 45 { e += 1 }
                if isDigit(at(e)) {
                    while isDigit(at(e)) { e += 1 }
                    p = e
                }
            }
        }
        // Type suffix (u, l, d, n, s, y) and size suffix (kb, mb, gb, tb, pb).
        while [117, 108, 100, 110, 115, 121].contains(at(p) | 32) { p += 1 }
        if [107, 109, 103, 116, 112].contains(at(p) | 32), at(p + 1) | 32 == 98 { p += 2 }
        guard !isWord(at(p)) else { return false }
        i = p
        return true
    }

    /// `[string]`, `[System.IO.File]`, `[List[int]]`, `[int[]]`, or an attribute such as
    /// `[Parameter(Mandatory)]`, whose parentheses are then read by the main loop.
    /// Returns true when the type is complete, so `::Member` can follow.
    private mutating func lexType(_ stack: inout [Group]) -> Bool {
        let open = i
        var p = i + 1
        while p < n, isSpace(u[p]) { p += 1 }
        guard isLetter(at(p)) else {
            bracket(open, true)
            stack.append(Group(kind: .values, mode: .expression))
            i += 1
            return false
        }
        var depth = 1
        while p < n {
            let c = u[p]
            if c == Self.openBracket { depth += 1 }
            else if c == Self.closeBracket {
                depth -= 1
                if depth == 0 {
                    i = p + 1
                    emit(open, .type)
                    return true
                }
            } else if c == Self.openParen {
                i = p
                emit(open, .type)
                bracket(open, true)
                stack.append(Group(kind: .attribute, mode: .expression))
                // The `(` belongs to the attribute.
                bracket(p, true)
                stack.append(Group(kind: .attribute, mode: .expression))
                i = p + 1
                return false
            } else if !(isWord(c) || isSpace(c) || c == Self.dot || c == Self.comma || c == 43 || c == Self.backtick
                        || c == 42 || c == 38 || c == Self.equals || c == 45) {
                break
            }
            p += 1
        }
        // Not finished yet: color what is there and carry on.
        i = min(p, n)
        emit(open, .type)
        bracket(open, true)
        stack.append(Group(kind: .values, mode: .expression))
        return false
    }

    // MARK: Strings

    /// `@'` or `@"` with nothing but spaces up to the line end.
    private func isHereStringStart(_ p: Int) -> Bool {
        guard isSingleQuote(at(p + 1)) || isDoubleQuote(at(p + 1)) else { return false }
        var q = p + 2
        while q < n, isSpace(u[q]) { q += 1 }
        return q >= n || u[q] == Self.nl
    }

    private mutating func lexString() {
        if u[i] == Self.at {
            lexHereString()
            return
        }
        let start = i
        let expandable = isDoubleQuote(u[i])
        i += 1
        var piece = start
        while i < n {
            let c = u[i]
            if expandable ? isDoubleQuote(c) : isSingleQuote(c) {
                let next = at(i + 1)
                if expandable ? isDoubleQuote(next) : isSingleQuote(next) { i += 2; continue }   // doubled = literal
                i += 1
                break
            }
            if expandable, c == Self.backtick { i = min(n, i + 2); continue }
            if expandable, c == Self.dollar, lexExpansion(&piece) { continue }
            i += 1
        }
        emit(piece, .string)
    }

    private mutating func lexHereString() {
        let start = i
        let expandable = isDoubleQuote(u[i + 1])
        i += 2
        while i < n, u[i] != Self.nl { i += 1 }
        var piece = start
        while i < n {
            let c = u[i]
            if c == Self.nl {
                let q = at(i + 1)
                if expandable ? isDoubleQuote(q) : isSingleQuote(q), at(i + 2) == Self.at {
                    i += 3
                    break
                }
            }
            if expandable, c == Self.backtick, at(i + 1) != Self.nl { i = min(n, i + 2); continue }
            if expandable, c == Self.dollar, lexExpansion(&piece) { continue }
            i += 1
        }
        emit(piece, .string)
    }

    /// `$name` or `$( … )` inside a double-quoted string. Returns false if the `$` is literal.
    private mutating func lexExpansion(_ piece: inout Int) -> Bool {
        let start = i
        if at(i + 1) == Self.openParen {
            guard stringDepth < 40 else { return false }   // absurd nesting: treat as text
            emit(piece, .string)
            stringDepth += 1
            _ = run(from: i + 2, untilParen: true)
            stringDepth -= 1
            piece = i
            return true
        }
        guard isWord(at(i + 1)) || at(i + 1) == Self.openBrace else { return false }
        emit(piece, .string)
        guard lexVariable() else { i = start; piece = start; return false }
        emit(start, .variable)
        piece = i
        return true
    }
}
