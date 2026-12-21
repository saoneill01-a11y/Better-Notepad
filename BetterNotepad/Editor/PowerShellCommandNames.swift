import Foundation

/// Finds command names that look misspelled. A name that is simply unknown is left alone, since it may
/// come from a module or a script this Mac doesn't have; only near misses of a known name are reported.
@MainActor
enum PowerShellCommandNames {
    /// Lowercase name → its usual spelling. Starts with common Windows, server, Active Directory and
    /// Exchange commands; the ones PowerShell knows on this Mac are added when it answers.
    private static var known: [String: String] = {
        guard let url = Bundle.main.url(forResource: "PowerShellCommandNames", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        return Dictionary(text.split(separator: "\n").map { ($0.lowercased(), String($0)) }, uniquingKeysWith: { a, _ in a })
    }()
    private static var cache: [String: String?] = [:]

    static func add(_ names: [String]) {
        for name in names where known[name.lowercased()] == nil { known[name.lowercased()] = name }
        cache = [:]
    }

    static func unknown(in text: NSString, tokens: [PowerShellLexer.Token]) -> [ScriptProblem] {
        guard !known.isEmpty else { return [] }
        // Functions the script defines itself, without a scope such as "global:".
        let own = Set(tokens.lazy.filter { $0.kind == .function }.map {
            text.substring(with: NSRange(location: $0.start, length: $0.length)).lowercased()
                .split(separator: ":").last.map(String.init) ?? ""
        })
        return tokens.compactMap { token in
            guard token.kind == .command, token.length <= 80 else { return nil }
            let range = NSRange(location: token.start, length: token.length)
            let name = text.substring(with: range)
            guard !own.contains(name.lowercased()), let suggestion = suggestion(for: name) else { return nil }
            return ScriptProblem(range: range, message: "“\(name)” isn’t a known command. Did you mean \(suggestion)?", isWarning: true)
        }
    }

    /// The known command `name` was probably meant to be, or nil if it is known or not close to any.
    static func suggestion(for name: String) -> String? {
        let key = name.lowercased()
        if known[key] != nil { return nil }
        if let cached = cache[key] { return cached }
        let found = search(key)
        cache[key] = found
        return found
    }

    private static func parts(_ name: String) -> (verb: [UInt8], noun: [UInt8])? {
        let pieces = name.split(separator: "-", omittingEmptySubsequences: false)
        guard pieces.count == 2, !pieces[0].isEmpty, pieces[1].utf8.count >= 3,
              name.utf8.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 }) else { return nil }
        return (Array(pieces[0].utf8), Array(pieces[1].utf8))
    }

    private static func search(_ name: String) -> String? {
        guard let (verb, noun) = parts(name) else { return nil }
        var best: (score: Int, name: String)?
        for (key, spelling) in known {
            guard let (knownVerb, knownNoun) = parts(key) else { continue }
            let verbEdits = knownVerb == verb ? 0 : distance(verb, knownVerb, limit: 2)
            guard verbEdits <= 2 else { continue }
            let score: Int
            if verbEdits > 0 {
                // A mistyped verb ("Gte-Process") with the right noun. Real verbs that happen to be
                // close, such as Set and Get, are different commands rather than typos.
                guard noun == knownNoun, !verbs.contains(verb) else { continue }
                score = verbEdits
            } else {
                let shorter = min(noun.count, knownNoun.count)
                // Typos seldom hit the first letter; a different one is more likely another product's
                // prefix (Get-MgUser, Get-ADUser).
                let allowed = shorter <= 4 || noun[0] != knownNoun[0] ? 1 : shorter <= 9 ? 2 : 3
                let edits = distance(noun, knownNoun, limit: allowed)
                let shared = zip(noun, knownNoun).prefix { $0 == $1 }.count
                if edits <= allowed {
                    score = edits
                } else if shared >= 6, shared < knownNoun.count, shared * 4 >= knownNoun.count * 3 {
                    score = 4 + knownNoun.count - shared   // "ChildIteraaa": right until near the end
                } else {
                    continue
                }
            }
            if best == nil || score < best!.score || (score == best!.score && spelling < best!.name) { best = (score, spelling) }
        }
        return best?.name
    }

    private static let verbs: Set<[UInt8]> = Set(["add", "clear", "close", "copy", "enter", "exit", "find", "format", "get", "hide",
        "join", "lock", "move", "new", "open", "optimize", "pop", "push", "redo", "remove", "rename", "reset", "resize", "search",
        "select", "set", "show", "skip", "split", "step", "switch", "undo", "unlock", "watch", "backup", "checkpoint", "compare",
        "compress", "convert", "convertfrom", "convertto", "dismount", "edit", "expand", "export", "group", "import",
        "initialize", "limit", "merge", "mount", "out", "publish", "restore", "save", "sync", "unpublish", "update", "approve",
        "assert", "build", "complete", "confirm", "deny", "deploy", "disable", "enable", "install", "invoke", "register",
        "request", "restart", "resume", "start", "stop", "submit", "suspend", "uninstall", "unregister", "wait", "debug",
        "measure", "repair", "resolve", "test", "trace", "connect", "disconnect", "read", "receive", "send", "write", "block",
        "grant", "protect", "revoke", "unblock", "unprotect", "use", "sort", "where", "foreach", "tee", "run", "check"].map { Array($0.utf8) })

    /// Letters to insert, delete, replace or swap to get from `a` to `b`; more than `limit` returns `limit + 1`.
    private static func distance(_ a: [UInt8], _ b: [UInt8], limit: Int) -> Int {
        guard abs(a.count - b.count) <= limit else { return limit + 1 }
        var older = [Int](), previous = Array(0...b.count)
        for i in 1...a.count {
            var row = [i] + [Int](repeating: 0, count: b.count)
            for j in 1...b.count {
                row[j] = min(previous[j] + 1, row[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { row[j] = min(row[j], older[j - 2] + 1) }
            }
            if row.min()! > limit { return limit + 1 }
            older = previous
            previous = row
        }
        return min(previous[b.count], limit + 1)
    }
}
