import Foundation

/// A mistake PowerShell would report before running a script.
struct ScriptProblem: Equatable {
    /// Always at least one character, so there is something to underline.
    var range: NSRange
    var message: String
    /// An unknown command: probably a typo, but it could come from a module this Mac doesn't have.
    var isWarning = false
}

/// Finds mistakes in scripts with Microsoft's own parser, when PowerShell is installed on this Mac.
/// One PowerShell process is kept running in the background while scripts are being edited; it only
/// parses text it is sent, and never runs it.
@MainActor
final class PowerShellChecker {
    static let shared = PowerShellChecker()

    static let executable: URL? = ["/usr/local/bin/pwsh", "/opt/homebrew/bin/pwsh", "/usr/local/microsoft/powershell/7/pwsh"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
        .map { URL(fileURLWithPath: $0) }
    static var isAvailable: Bool { executable != nil }

    private struct Reply: Decodable {
        struct Item: Decodable { var s: Int; var e: Int; var m: String }
        var id: Int
        var errors: [Item]
        var commands: [String]?
    }
    private typealias Completion = ([ScriptProblem]) -> Void

    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var pending: [Int: (text: NSString, done: Completion)] = [:]
    private var nextID = 0
    private var failures = 0
    private var watchdog: DispatchWorkItem?
    private let writer = DispatchQueue(label: "BetterNotepad.powershell", qos: .utility)

    /// `completion` runs on the main thread, or not at all if PowerShell can't be used.
    func check(_ script: String, completion: @escaping ([ScriptProblem]) -> Void) {
        guard failures < 3, startIfNeeded(), let input else { return }
        nextID += 1
        pending[nextID] = (script as NSString, completion)
        let line = Data("\(nextID) \(Data(Self.inert(script).utf8).base64EncodedString())\n".utf8)
        writer.async { try? input.write(contentsOf: line) }
        if !askedForCommands {
            askedForCommands = true
            nextID += 1
            let request = Data("\(nextID) commands\n".utf8)
            pending[nextID] = ("", { _ in })
            writer.async { try? input.write(contentsOf: request) }
        }
        restartWatchdog()
    }

    /// Called when the commands installed on this Mac become known.
    var onCommandsChange: (() -> Void)?
    private var askedForCommands = false

    func stop() {
        watchdog?.cancel()
        let old = process
        process = nil
        input = nil
        buffer = Data()
        pending = [:]
        old?.terminate()
    }

    private static let moduleImport = try! NSRegularExpression(
        pattern: #"\busing(?=(?:\s|`|<#.*?#>)+(?:module|assembly)\b)"#, options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let configuration = try! NSRegularExpression(
        pattern: #"(?<![$\-.:@\w])configuration(?=\s)"#, options: [.caseInsensitive])

    /// Two statements make the parser itself look up or load modules: `using module` and
    /// `configuration`. A script that was merely opened must not cause that, so they are replaced
    /// by something harmless of the same length.
    static func inert(_ script: String) -> String {
        let text = NSMutableString(string: script)
        moduleImport.replaceMatches(in: text, range: NSRange(location: 0, length: text.length), withTemplate: "#sing")
        configuration.replaceMatches(in: text, range: NSRange(location: 0, length: text.length), withTemplate: "function     ")
        return text as String
    }

    // MARK: - Process

    private func startIfNeeded() -> Bool {
        if process != nil { return true }
        guard let executable = Self.executable,
              let helper = Bundle.main.url(forResource: "PowerShellCheck", withExtension: "ps1") else { return false }
        let p = Process()
        p.executableURL = executable
        p.arguments = ["-NoLogo", "-NoProfile", "-NonInteractive", "-File", helper.path]
        p.currentDirectoryURL = URL(fileURLWithPath: "/")
        p.environment = ProcessInfo.processInfo.environment.merging(
            ["POWERSHELL_TELEMETRY_OPTOUT": "1", "POWERSHELL_UPDATECHECK": "Off"]) { $1 }
        p.qualityOfService = .utility
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = FileHandle.nullDevice
        // If PowerShell dies, writing to it must fail quietly instead of killing the app.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        stdout.fileHandleForReading.readabilityHandler = { [weak self, weak p] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let p, self.process === p else { return }
                    self.receive(data)
                }
            }
        }
        p.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.process === ended else { return }   // stopped on purpose
                    self.failures += 1
                    self.stop()
                }
            }
        }
        do { try p.run() } catch {
            failures += 1
            return false
        }
        process = p
        input = stdin.fileHandleForWriting
        return true
    }

    private func receive(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer[buffer.startIndex..<end])
            buffer = Data(buffer[buffer.index(after: end)...])
            guard let reply = try? JSONDecoder().decode(Reply.self, from: line),
                  let request = pending.removeValue(forKey: reply.id) else { continue }
            failures = 0
            restartWatchdog()
            if let commands = reply.commands {
                PowerShellCommandNames.add(commands)
                onCommandsChange?()
            }
            request.done(reply.errors.map {
                ScriptProblem(range: Self.visibleRange($0.s, $0.e, in: request.text), message: $0.m)
            })
        }
    }

    /// Gives up on an answer after 15 seconds, and on an idle process after 5 minutes.
    private func restartWatchdog() {
        watchdog?.cancel()
        let busy = !pending.isEmpty
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                if busy { self?.failures += 1 }
                self?.stop()
            }
        }
        watchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (busy ? 15 : 300), execute: work)
    }

    /// PowerShell often reports a point ("something is missing here"), or a stretch of several
    /// lines. Underline the word before the point, and only the first line of a long stretch.
    static func visibleRange(_ start: Int, _ end: Int, in text: NSString) -> NSRange {
        guard text.length > 0 else { return NSRange(location: 0, length: 0) }
        func isBlank(_ p: Int) -> Bool { [32, 9, 10].contains(text.character(at: p)) }
        var from = max(0, min(start, text.length)), to = max(from, min(end, text.length))
        let lineEnd = text.range(of: "\n", range: NSRange(location: from, length: to - from)).location
        if lineEnd != NSNotFound { to = lineEnd }
        if to == from || (from..<to).allSatisfy(isBlank) {
            from = max(0, from - 1)
            while from > 0, isBlank(from) { from -= 1 }
            to = from + 1
            // The whole word, not just its last letter.
            func isWord(_ p: Int) -> Bool {
                let c = text.character(at: p)
                return c == 45 || c == 36 || c == 95 || UnicodeScalar(c).map(CharacterSet.alphanumerics.contains) == true
            }
            if isWord(from) { while from > 0, isWord(from - 1) { from -= 1 } }
        }
        return text.rangeOfComposedCharacterSequences(for: NSRange(location: from, length: to - from))
    }
}
