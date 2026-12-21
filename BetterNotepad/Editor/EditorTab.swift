import AppKit
import Combine

/// What is kept about a closed tab so ⇧⌘T can bring it back.
struct ClosedTabRecord {
    var fileURL: URL?
    /// nil when the tab matched the file on disk (it is re-read from there).
    var text: String?
    var encoding: TextEncodingKind
    var lineEnding: LineEnding
    var selection: NSRange
    var topOffset: Int
    var knownModificationDate: Date?
    var mode = DocumentMode.plain
    var preview = false
}

private struct PendingViewState {
    var selections: [NSRange]
    var topOffset: Int
    var scrollX: CGFloat
}

/// One open document: its text view, undo history, file metadata and autosave state.
@MainActor
final class EditorTab: NSObject, ObservableObject, Identifiable, NSTextViewDelegate {
    let id: UUID

    @Published private(set) var fileURL: URL?
    @Published private(set) var title: String = "Untitled"
    @Published private(set) var isDirty = false

    var encoding: TextEncodingKind = .utf8
    var lineEnding: LineEnding = .lf
    var knownModificationDate: Date?
    private(set) var hasBackup = false

    let textView: NotepadTextView
    let scrollView: NSScrollView
    let lineIndex = LineIndex()
    private(set) var ruler: LineNumberRulerView!
    let tabUndoManager = UndoManager()
    /// What the window shows for this tab: the editor, with the Markdown preview beside it when on.
    let rootView = NSSplitView()

    /// Plain text, Markdown formatting or PowerShell colors. Only the display and the editing
    /// help change; the text itself stays the same.
    @Published private(set) var mode = DocumentMode.plain
    var markdownEnabled: Bool { mode == .markdown }
    /// The script split into tokens, kept up to date while typing (PowerShell tabs only).
    private(set) var powerShellCode = PowerShellLexer.Result()
    /// Mistakes PowerShell found in the script, in text order. Refreshed shortly after each edit.
    private(set) var problems: [ScriptProblem] = []
    private var checkWork: DispatchWorkItem?
    /// The parser's answer for the text as it is now; nil while waiting for one.
    private var syntaxProblems: [ScriptProblem]?
    /// The user picked the encoding, so saving must not adjust it.
    var encodingIsChosen = false
    /// The rendered preview pane is showing beside the editor.
    @Published private(set) var previewVisible = false
    var onModeChange: ((EditorTab) -> Void)?
    private var preview: MarkdownPreviewView?
    private var previewWork: DispatchWorkItem?
    private var fenceCount = 0
    /// Text changed since it was last formatted or colored, and by how much its length changed.
    private var unstyledEdit: (range: NSRange, delta: Int)?

    var onTextChange: ((EditorTab) -> Void)?
    var onSelectionChange: ((EditorTab) -> Void)?
    var onViewStateChange: ((EditorTab) -> Void)?

    private var pendingViewState: PendingViewState?
    private var autosaveWork: DispatchWorkItem?
    private var editGeneration = 0
    private var persistedGeneration = 0
    private var observers: [NSObjectProtocol] = []
    private var appliedFont: NSFont?
    private var appliedWrap: Bool?

    init(id: UUID = UUID()) {
        self.id = id
        textView = NotepadTextView(usingTextLayoutManager: true)
        scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        super.init()
        configureViews()
    }

    // MARK: - Setup

    private func configureViews() {
        let tv = textView
        tv.delegate = self
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsImageEditing = false
        tv.allowsUndo = true
        tv.usesFindBar = false
        tv.isIncrementalSearchingEnabled = false
        tv.usesFontPanel = false
        tv.usesRuler = false
        tv.usesInspectorBar = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticTextCompletionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.displaysLinkToolTips = false
        tv.allowsDocumentBackgroundColorChange = false
        tv.drawsBackground = true
        tv.backgroundColor = Theme.editorBackground
        tv.textColor = .textColor
        tv.insertionPointColor = .textColor
        tv.textContainerInset = NSSize(width: 20, height: 6)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.frame = NSRect(origin: .zero, size: scrollView.contentSize)
        tv.textContainer?.widthTracksTextView = true
        tv.onEscape = { [weak self] in self?.onEscape?() }
        tv.markdownClick = { [weak self] index, modifiers in
            guard let self, self.markdownEnabled else { return false }
            return self.handleMarkdownClick(at: index, modifiers: modifiers)
        }

        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = Theme.editorBackground
        scrollView.documentView = tv

        let ruler = LineNumberRulerView(scrollView: scrollView, textView: tv, lineIndex: lineIndex)
        self.ruler = ruler
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = false

        rootView.isVertical = true
        rootView.dividerStyle = .thin
        rootView.addArrangedSubview(scrollView)
        rootView.setHoldingPriority(.defaultLow, forSubviewAt: 0)

        let nc = NotificationCenter.default
        if let storage = tv.textStorage {
            observers.append(nc.addObserver(forName: NSTextStorage.willProcessEditingNotification,
                                            object: storage, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.textStorageWillProcessEditing() }
            })
            observers.append(nc.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                            object: storage, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.textStorageDidProcessEditing() }
            })
        }
        scrollView.contentView.postsBoundsChangedNotifications = true
        observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification,
                                        object: scrollView.contentView, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrollDidChange() }
        })
        tv.postsFrameChangedNotifications = true
        observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification,
                                        object: tv, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.ruler.needsDisplay = true }
        })
    }

    var onEscape: (() -> Void)?

    // MARK: - Text access

    /// Live, non-copying view of the text. Do not hold on to it across edits.
    var nsText: NSString { textView.textStorage?.mutableString ?? NSMutableString() }
    var length: Int { textView.textStorage?.length ?? 0 }
    /// A snapshot copy of the text.
    var text: String { textView.string }

    var isPristine: Bool { fileURL == nil && length == 0 && !isDirty && !hasBackup }
    var needsSavePrompt: Bool { isDirty && !(fileURL == nil && length == 0) }
    var hasPendingViewState: Bool { pendingViewState != nil }

    // MARK: - Preferences

    func apply(preferences p: Preferences) {
        let font = p.editorFont
        if appliedFont?.isEqual(font) != true {
            appliedFont = font
            let paragraph = NSMutableParagraphStyle()
            let spaceWidth = (" " as NSString).size(withAttributes: [.font: font]).width
            paragraph.tabStops = []
            paragraph.defaultTabInterval = spaceWidth * 4
            textView.defaultParagraphStyle = paragraph
            textView.font = font
            textView.typingAttributes = typingAttributes(font: font, paragraph: paragraph)
            if let storage = textView.textStorage, storage.length > 0 {
                storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
            }
            ruler.font = NSFont.monospacedDigitSystemFont(ofSize: max(8, (font.pointSize * 0.9).rounded()), weight: .regular)
            if mode != .plain { restyleAll() }
        }
        if appliedWrap != p.wordWrap {
            appliedWrap = p.wordWrap
            applyWordWrap(p.wordWrap)
        }
        if scrollView.rulersVisible != p.showLineNumbers {
            scrollView.rulersVisible = p.showLineNumbers
        }
        applySpellCheck()
        if checksErrors != p.checkPowerShell {
            checksErrors = p.checkPowerShell
            if checksErrors { scheduleErrorCheck() } else { showProblems([]) }
        }
    }

    private var checksErrors = true

    /// Scripts are never spell checked: nearly every word would be underlined.
    private func applySpellCheck() {
        let on = Preferences.shared.spellCheck && mode != .powerShell
        if textView.isContinuousSpellCheckingEnabled != on { textView.isContinuousSpellCheckingEnabled = on }
    }

    private func typingAttributes(font: NSFont, paragraph: NSParagraphStyle?) -> [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.textColor]
        if let paragraph { attrs[.paragraphStyle] = paragraph }
        return attrs
    }

    private func applyWordWrap(_ wrap: Bool) {
        guard let container = textView.textContainer else { return }
        let contentSize = scrollView.contentSize
        if wrap {
            scrollView.hasHorizontalScroller = false
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width]
            textView.setFrameSize(NSSize(width: contentSize.width, height: textView.frame.height))
            container.widthTracksTextView = true
            container.size = NSSize(width: max(0, contentSize.width - 2 * textView.textContainerInset.width),
                                    height: CGFloat.greatestFiniteMagnitude)
            textView.scroll(NSPoint(x: 0, y: scrollView.contentView.bounds.minY))
        } else {
            scrollView.hasHorizontalScroller = true
            container.widthTracksTextView = false
            container.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.isHorizontallyResizable = true
            textView.autoresizingMask = [.width]
        }
        ruler.needsDisplay = true
    }

    // MARK: - NSTextViewDelegate

    func undoManager(for view: NSTextView) -> UndoManager? {
        tabUndoManager
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        if mode == .powerShell, let s = replacementString, s == "}" || s == ")",
           !tabUndoManager.isUndoing, !tabUndoManager.isRedoing, closeBracketInScript(s, at: range) {
            return false
        }
        // Keep the buffer "\n"-only: convert pasted/dropped CRLF or CR text.
        guard let s = replacementString, s.utf16.contains(13) else { return true }
        textView.insertText(TextFileCodec.normalizeLineEndings(s), replacementRange: range)
        return false
    }

    func textDidChange(_ notification: Notification) {
        styleAfterEdit()
        noteUserEdit()
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if markdownEnabled, commandSelector == #selector(NSResponder.insertNewline(_:)) {
            return continueListOnReturn()
        }
        if mode == .powerShell {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)): return newlineInScript()
            case #selector(NSResponder.insertTab(_:)): return tabInScript()
            case #selector(NSResponder.insertBacktab(_:)):
                shiftLines(outdent: true)
                return true
            default: break
            }
        }
        return false
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        ruler.needsDisplay = true
        onSelectionChange?(self)
    }

    private func textStorageDidProcessEditing() {
        guard let storage = textView.textStorage, storage.editedMask.contains(.editedCharacters) else { return }
        lineIndex.applyEdit(editedRange: storage.editedRange, changeInLength: storage.changeInLength,
                            text: storage.mutableString)
        ruler.updateThickness()
        ruler.needsDisplay = true
    }

    private func textStorageWillProcessEditing() {
        guard mode != .plain, let storage = textView.textStorage,
              storage.editedMask.contains(.editedCharacters) else { return }
        // Only note what changed. Restyling here would widen the edit to whole lines, and the text
        // view then puts the caret at the end of it: on the next line.
        let edited = storage.editedRange, delta = storage.changeInLength
        if let earlier = unstyledEdit {
            let start = min(earlier.range.location, edited.location)
            let end = max(NSMaxRange(earlier.range) + max(delta, 0), NSMaxRange(edited))
            unstyledEdit = (NSRange(location: start, length: end - start), earlier.delta + delta)
        } else {
            unstyledEdit = (edited, delta)
        }
    }

    /// Formats or colors what was just typed: after the edit, but before it is drawn.
    private func styleAfterEdit() {
        // While an accent or an input method is being composed, wait for the result.
        guard let storage = textView.textStorage, !textView.hasMarkedText(), let edit = unstyledEdit else { return }
        unstyledEdit = nil
        let start = min(edit.range.location, storage.length)
        let edited = NSRange(location: start, length: min(edit.range.length, storage.length - start))
        storage.beginEditing()
        defer { storage.endEditing() }
        if mode == .powerShell {
            colorScript(edited: edited, delta: edit.delta)
            return
        }
        guard markdownEnabled, storage.length <= MarkdownStyler.maxStyledLength else { return }
        let text = storage.mutableString
        var range = edited
        let count = MarkdownStyler.fenceCount(in: text)
        if count != fenceCount {
            // A code fence opened or closed: everything below may have changed.
            let start = text.paragraphRange(for: NSRange(location: min(range.location, text.length), length: 0)).location
            range = NSRange(location: start, length: text.length - start)
            fenceCount = count
        }
        MarkdownStyler.style(storage, range: range, base: appliedFont ?? Preferences.shared.editorFont,
                             paragraph: textView.defaultParagraphStyle)
    }

    private func colorScript(edited: NSRange, delta: Int) {
        guard let storage = textView.textStorage else { return }
        let font = appliedFont ?? Preferences.shared.editorFont
        let old = powerShellCode.tokens
        guard storage.length <= PowerShellStyler.maxStyledLength else {
            if !old.isEmpty {
                powerShellCode = PowerShellLexer.Result()
                MarkdownStyler.clear(storage, base: font, paragraph: textView.defaultParagraphStyle)
            }
            return
        }
        let text = storage.mutableString
        powerShellCode = PowerShellLexer.lex(text)
        let range = PowerShellStyler.changedRange(old: old, new: powerShellCode.tokens, edited: edited,
                                                  delta: delta, text: text)
        PowerShellStyler.style(storage, tokens: powerShellCode.tokens, range: range, base: font,
                               paragraph: textView.defaultParagraphStyle)
    }

    private func scrollDidChange() {
        ruler.needsDisplay = true
        if previewVisible { syncPreviewScroll() }
        if pendingViewState == nil { onViewStateChange?(self) }
    }

    /// Marks the tab modified and schedules an autosave (also used for programmatic edits).
    func noteUserEdit() {
        editGeneration += 1
        syntaxProblems = nil
        if !isDirty { isDirty = true }
        if fileURL == nil { refreshTitle() }
        scheduleAutosave()
        if previewVisible { schedulePreviewUpdate() }
        scheduleErrorCheck()
        onTextChange?(self)
    }

    // MARK: - Display mode

    func setMode(_ newMode: DocumentMode) {
        guard newMode != mode else { return }
        mode = newMode
        restyleAll()
        applySpellCheck()
        showProblems([])
        scheduleErrorCheck()
        if newMode != .markdown, previewVisible { setPreviewVisible(false) }
        if fileURL == nil { refreshTitle() }
        onModeChange?(self)
    }

    /// The user picked a mode. A new script also gets the file format Windows expects.
    func chooseMode(_ newMode: DocumentMode) {
        guard newMode != mode else { return }
        if fileURL == nil, !encodingIsChosen {
            let script = (PowerShellFiles.newFileEncoding, PowerShellFiles.newFileLineEnding)
            if newMode == .powerShell, (encoding, lineEnding) == (.utf8, .lf) {
                (encoding, lineEnding) = script
            } else if mode == .powerShell, (encoding, lineEnding) == script {
                (encoding, lineEnding) = (.utf8, .lf)
            }
        }
        setMode(newMode)
    }

    func setMarkdownEnabled(_ on: Bool) {
        if on { chooseMode(.markdown) } else if markdownEnabled { chooseMode(.plain) }
    }

    /// Showing the preview also turns Markdown formatting on.
    func setPreviewVisible(_ on: Bool) {
        guard on != previewVisible else { return }
        if on, !markdownEnabled { chooseMode(.markdown) }
        previewVisible = on
        if on {
            let view = MarkdownPreviewView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
            preview = view
            rootView.addArrangedSubview(view)
            rootView.layoutSubtreeIfNeeded()
            rootView.setPosition((rootView.bounds.width / 2).rounded(), ofDividerAt: 0)
            updatePreviewNow()
        } else {
            previewWork?.cancel()
            preview?.removeFromSuperview()
            preview = nil
        }
        onModeChange?(self)
    }

    /// Re-applies (or removes) formatting and colors over the whole document.
    func restyleAll() {
        guard let storage = textView.textStorage else { return }
        let font = appliedFont ?? Preferences.shared.editorFont
        let paragraph = textView.defaultParagraphStyle
        defer { markProblems() }
        unstyledEdit = nil
        powerShellCode = PowerShellLexer.Result()
        storage.beginEditing()
        if mode == .powerShell, storage.length <= PowerShellStyler.maxStyledLength {
            powerShellCode = PowerShellLexer.lex(storage.mutableString)
            PowerShellStyler.style(storage, tokens: powerShellCode.tokens,
                                   range: NSRange(location: 0, length: storage.length), base: font, paragraph: paragraph)
        } else if markdownEnabled, storage.length <= MarkdownStyler.maxStyledLength {
            fenceCount = MarkdownStyler.fenceCount(in: storage.mutableString)
            MarkdownStyler.style(storage, range: NSRange(location: 0, length: storage.length), base: font, paragraph: paragraph)
        } else {
            MarkdownStyler.clear(storage, base: font, paragraph: paragraph)
        }
        storage.endEditing()
        textView.typingAttributes = typingAttributes(font: font, paragraph: paragraph)
        ruler.needsDisplay = true
    }

    private func schedulePreviewUpdate() {
        previewWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.updatePreviewNow() }
        }
        previewWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func updatePreviewNow() {
        previewWork?.cancel()
        previewWork = nil
        guard let preview else { return }
        preview.update(markdown: text, baseURL: fileURL?.deletingLastPathComponent())
        syncPreviewScroll()
    }

    private func syncPreviewScroll() {
        guard let preview else { return }
        let clip = scrollView.contentView.bounds
        let total = textView.frame.height - clip.height
        preview.scroll(toFraction: total > 0 ? clip.minY / total : 0)
    }

    static func defaultMode(for url: URL?) -> DocumentMode {
        if PowerShellFiles.isPowerShell(url) { return .powerShell }
        if Preferences.shared.markdownForMarkdownFiles, MarkdownFiles.isMarkdown(url) { return .markdown }
        return .plain
    }

    /// Scripts open with colors, and .md files as Markdown (Settings can turn that off).
    private func applyDefaultMode(for url: URL?) {
        setMode(Self.defaultMode(for: url))
        setPreviewVisible(markdownEnabled && Preferences.shared.markdownPreviewByDefault)
    }

    // MARK: - PowerShell errors

    /// Checks the script once typing pauses. Tabs that aren't showing wait until they are selected.
    func scheduleErrorCheck() {
        checkWork?.cancel()
        checkWork = nil
        guard mode == .powerShell, checksErrors, textView.window != nil,
              length <= PowerShellStyler.maxStyledLength else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let generation = self.editGeneration
                self.syntaxProblems = nil
                guard PowerShellChecker.isAvailable else {
                    self.showProblems(self.unknownCommands())
                    return
                }
                PowerShellChecker.shared.check(self.text) { [weak self] found in
                    // Edited again meanwhile: the next check is already on its way.
                    guard let self, self.mode == .powerShell, self.checksErrors,
                          self.editGeneration == generation else { return }
                    self.syntaxProblems = found
                    self.showProblems(found + self.unknownCommands())
                }
            }
        }
        checkWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func unknownCommands() -> [ScriptProblem] {
        PowerShellCommandNames.unknown(in: nsText, tokens: powerShellCode.tokens)
    }

    /// More commands became known: some warnings may no longer apply.
    func recheckCommands() {
        guard mode == .powerShell, checksErrors, let syntaxProblems else { return }
        showProblems(syntaxProblems + unknownCommands())
    }

    private func showProblems(_ found: [ScriptProblem]) {
        let sorted = found.sorted { $0.range.location < $1.range.location }
        let changed = sorted != problems
        problems = sorted
        markProblems()   // even if unchanged: editing the line removed its underline
        if changed { onModeChange?(self) }
    }

    /// Underlines the problems. Only display attributes change, so the text and undo are untouched.
    private func markProblems() {
        guard let storage = textView.textStorage, mode == .powerShell else { return }
        let all = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        // Only touch what is underlined now, so a long script isn't laid out again.
        var old: [NSRange] = []
        storage.enumerateAttribute(.underlineStyle, in: all) { value, range, _ in if value != nil { old.append(range) } }
        for range in old {
            for key in [NSAttributedString.Key.underlineStyle, .underlineColor, .toolTip] { storage.removeAttribute(key, range: range) }
        }
        for problem in problems {
            storage.addAttributes([.underlineStyle: NSUnderlineStyle.thick.rawValue,
                                   .underlineColor: problem.isWarning ? NSColor.systemOrange : .systemRed, .toolTip: problem.message],
                                  range: NSIntersectionRange(problem.range, all))
        }
        storage.endEditing()
    }

    // MARK: - Encoding and line endings

    /// Changes how the tab will be written on the next save (marks it modified, like Notepad).
    func changeEncoding(_ newEncoding: TextEncodingKind) {
        guard newEncoding != encoding else { return }
        encoding = newEncoding
        encodingIsChosen = true
        noteUserEdit()
    }

    func changeLineEnding(_ newEnding: LineEnding) {
        guard newEnding != lineEnding else { return }
        lineEnding = newEnding
        noteUserEdit()
    }

    // MARK: - Reopen closed tab

    /// State to remember when this tab is closed, or nil if there is nothing worth reopening.
    func closedRecord() -> ClosedTabRecord? {
        if isPristine || (fileURL == nil && length == 0) { return nil }
        let keepText = isDirty || fileURL == nil
        return ClosedTabRecord(fileURL: fileURL,
                               text: keepText ? text : nil,
                               encoding: encoding,
                               lineEnding: lineEnding,
                               selection: textView.selectedRange(),
                               topOffset: pendingViewState?.topOffset ?? topVisibleOffset(),
                               knownModificationDate: knownModificationDate,
                               mode: mode,
                               preview: previewVisible)
    }

    /// Fills a new tab from a closed-tab record. Unsaved text comes back as unsaved changes.
    func restoreClosed(_ record: ClosedTabRecord) throws {
        if let saved = record.text {
            encoding = record.encoding
            lineEnding = record.lineEnding
            fileURL = record.fileURL
            knownModificationDate = record.knownModificationDate
            replaceAllText(saved)
            noteUserEdit()
        } else if let url = record.fileURL {
            load(try EditorTab.readFile(at: url), from: url)
        }
        setMode(record.mode)
        setPreviewVisible(record.preview)
        pendingViewState = PendingViewState(selections: [record.selection], topOffset: record.topOffset, scrollX: 0)
        refreshTitle()
    }

    // MARK: - Title

    func refreshTitle() {
        let newTitle: String
        if let url = fileURL {
            newTitle = url.lastPathComponent
        } else {
            // Like Windows 11 Notepad, untitled tabs are named after their first line.
            let ns = nsText
            let lineEnd = lineIndex.lineCount > 1 ? lineIndex.lineStart(1) - 1 : ns.length
            let take = min(lineEnd, 60)
            var first = ""
            if take > 0 {
                let r = ns.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: take))
                first = ns.substring(with: NSRange(location: 0, length: min(r.length, lineEnd)))
                    .trimmingCharacters(in: .whitespaces)
            }
            if markdownEnabled { first = MarkdownFiles.plainTitle(first) }
            if mode == .powerShell { first = PowerShellFiles.plainTitle(first) }
            newTitle = first.isEmpty ? "Untitled" : first
        }
        if newTitle != title { title = newTitle }
    }

    // MARK: - Loading and saving

    struct LoadedFile {
        let decoded: DecodedText
        let modificationDate: Date?
    }

    static func readFile(at url: URL) throws -> LoadedFile {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        return LoadedFile(decoded: TextFileCodec.decode(data), modificationDate: modificationDate(of: url))
    }

    nonisolated static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func replaceAllText(_ s: String) {
        let font = appliedFont ?? Preferences.shared.editorFont
        let attrs = typingAttributes(font: font, paragraph: textView.defaultParagraphStyle)
        textView.textStorage?.setAttributedString(NSAttributedString(string: s, attributes: attrs))
        if mode != .plain { restyleAll() }
        if previewVisible { updatePreviewNow() }
        problems = []
        syntaxProblems = nil
        scheduleErrorCheck()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        tabUndoManager.removeAllActions()
        ruler.needsDisplay = true
    }

    /// `decideMode`: pick the mode from the file type (false when reloading the same file).
    func load(_ file: LoadedFile, from url: URL, decideMode: Bool = true) {
        if decideMode { applyDefaultMode(for: url) }
        encoding = file.decoded.encoding
        encodingIsChosen = false
        lineEnding = file.decoded.lineEnding
        fileURL = url
        knownModificationDate = file.modificationDate
        replaceAllText(file.decoded.text)
        isDirty = false
        autosaveWork?.cancel()
        autosaveWork = nil
        editGeneration += 1
        persistedGeneration = editGeneration
        if hasBackup {
            SessionStore.shared.removeBackup(id: id)
            hasBackup = false
        }
        refreshTitle()
    }

    func reloadFromDisk() throws {
        guard let url = fileURL else { return }
        let file = try EditorTab.readFile(at: url)
        let selection = textView.selectedRange()
        let scroll = scrollView.contentView.bounds.origin
        load(file, from: url, decideMode: false)
        textView.setSelectedRange(NSRange(location: min(selection.location, length), length: 0))
        textView.scroll(scroll)
        onViewStateChange?(self)
    }

    /// Writes the text to `url` using the tab's original encoding and line endings.
    func write(to url: URL) throws {
        let current = text
        if needsByteOrderMark(current) { encoding = .utf8BOM }
        var data = TextFileCodec.encode(current, encoding: encoding, lineEnding: lineEnding)
        if data == nil {
            // Characters not representable in the legacy encoding: fall back to UTF-8.
            encoding = mode == .powerShell ? .utf8BOM : .utf8
            data = TextFileCodec.encode(current, encoding: encoding, lineEnding: lineEnding)
        }
        guard let data else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        try data.write(to: url, options: .atomic)

        fileURL = url
        knownModificationDate = EditorTab.modificationDate(of: url)
        isDirty = false
        persistedGeneration = editGeneration
        autosaveWork?.cancel()
        autosaveWork = nil
        if hasBackup {
            SessionStore.shared.removeBackup(id: id)
            hasBackup = false
        }
        refreshTitle()
        onViewStateChange?(self)
    }

    /// A script that was plain ASCII and just got its first accent, dash or symbol: without a byte
    /// order mark Windows PowerShell 5.1 would read those characters wrong. Scripts that already had
    /// such characters as plain UTF-8, or start with `#!`, are left as their author saved them.
    private func needsByteOrderMark(_ current: String) -> Bool {
        guard mode == .powerShell, encoding == .utf8, !encodingIsChosen,
              !current.hasPrefix("#!"), current.utf8.contains(where: { $0 > 127 }) else { return false }
        guard let url = fileURL, let saved = try? Data(contentsOf: url, options: .mappedIfSafe) else { return true }
        return !saved.contains { $0 > 127 }
    }

    // MARK: - Autosave

    private func scheduleAutosave() {
        autosaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.performAutosave() }
        }
        autosaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// Runs any pending autosave immediately (used on quit / deactivate).
    func flushAutosave() {
        guard autosaveWork != nil || editGeneration != persistedGeneration else { return }
        autosaveWork?.cancel()
        performAutosave()
    }

    private func performAutosave() {
        autosaveWork = nil
        guard editGeneration != persistedGeneration else { return }

        if isDirty, let url = fileURL, Preferences.shared.autosaveToFile {
            do {
                try write(to: url)
                return
            } catch {
                NSLog("Better Notepad: autosave to file failed, keeping changes in the autosave store: \(error)")
            }
        }

        if isDirty {
            SessionStore.shared.writeBackup(id: id, text: text)
            hasBackup = true
        } else if hasBackup {
            SessionStore.shared.removeBackup(id: id)
            hasBackup = false
        }
        persistedGeneration = editGeneration
        onViewStateChange?(self)
    }

    /// Called when the tab is closed for good.
    func discard() {
        checkWork?.cancel()
        autosaveWork?.cancel()
        autosaveWork = nil
        SessionStore.shared.removeBackup(id: id)
        hasBackup = false
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
    }

    // MARK: - Session state

    func snapshot() -> TabSnapshot {
        let selections: [NSRange]
        let top: Int
        let scrollX: CGFloat
        if let pending = pendingViewState {
            selections = pending.selections
            top = pending.topOffset
            scrollX = pending.scrollX
        } else {
            selections = textView.selectedRanges.map { $0.rangeValue }
            top = topVisibleOffset()
            scrollX = scrollView.contentView.bounds.minX
        }
        return TabSnapshot(id: id,
                           filePath: fileURL?.path,
                           isDirty: isDirty,
                           hasBackup: hasBackup,
                           encoding: encoding,
                           lineEnding: lineEnding,
                           selections: selections.map { [$0.location, $0.length] },
                           topOffset: top,
                           scrollX: Double(scrollX),
                           knownModificationDate: knownModificationDate,
                           markdown: markdownEnabled,
                           preview: previewVisible,
                           mode: mode.rawValue)
    }

    /// Restores content from the autosave store or from disk. Returns false if nothing could be restored.
    func restore(from s: TabSnapshot) -> Bool {
        let url = s.filePath.map { URL(fileURLWithPath: $0) }
        if s.hasBackup, let backup = SessionStore.shared.readBackup(id: id) {
            encoding = s.encoding
            lineEnding = s.lineEnding
            fileURL = url
            replaceAllText(backup)
            hasBackup = true
            isDirty = s.isDirty || url == nil
            knownModificationDate = s.knownModificationDate ?? url.flatMap { EditorTab.modificationDate(of: $0) }
        } else if let url {
            guard let file = try? EditorTab.readFile(at: url) else { return false }
            load(file, from: url)
        } else {
            encoding = s.encoding
            lineEnding = s.lineEnding
        }
        if let saved = s.mode.flatMap(DocumentMode.init(rawValue:)) {
            setMode(saved)
            setPreviewVisible(s.preview ?? false)
        } else if s.markdown == true {   // sessions saved by 1.2
            setMode(.markdown)
            setPreviewVisible(s.preview ?? false)
        } else if s.hasBackup, s.markdown == nil || PowerShellFiles.isPowerShell(url) {
            applyDefaultMode(for: url)
        } else if s.markdown == false, markdownEnabled {
            setMode(.plain)
        }
        editGeneration = 0
        persistedGeneration = 0
        pendingViewState = PendingViewState(
            selections: s.selections.compactMap { $0.count == 2 ? NSRange(location: $0[0], length: $0[1]) : nil },
            topOffset: s.topOffset,
            scrollX: CGFloat(s.scrollX))
        refreshTitle()
        return true
    }

    /// Applies restored selection and scroll position once the text view is on screen.
    func applyPendingViewStateIfNeeded() {
        guard let state = pendingViewState, textView.window != nil else { return }
        pendingViewState = nil
        let len = length
        let ranges: [NSValue] = state.selections.map { r in
            let loc = min(max(0, r.location), len)
            return NSValue(range: NSRange(location: loc, length: min(max(0, r.length), len - loc)))
        }
        textView.setSelectedRanges(ranges.isEmpty ? [NSValue(range: NSRange(location: 0, length: 0))] : ranges,
                                   affinity: .downstream, stillSelecting: false)
        scrollToOffset(state.topOffset, x: state.scrollX)
        // TextKit 2 refines estimated positions after the first layout pass; correct once more.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.scrollToOffset(state.topOffset, x: state.scrollX) }
        }
    }

    private func topVisibleOffset() -> Int {
        guard let tlm = textView.textLayoutManager, let tcm = tlm.textContentManager else { return 0 }
        let y = scrollView.contentView.bounds.minY - textView.textContainerOrigin.y
        guard y > 0, let fragment = tlm.textLayoutFragment(for: CGPoint(x: 0, y: y)) else { return 0 }
        return tcm.offset(from: tcm.documentRange.location, to: fragment.rangeInElement.location)
    }

    private func scrollToOffset(_ offset: Int, x: CGFloat) {
        guard let tlm = textView.textLayoutManager, let tcm = tlm.textContentManager else { return }
        let target = min(max(0, offset), length)
        var y: CGFloat = 0
        if target > 0, let location = tcm.location(tcm.documentRange.location, offsetBy: target) {
            tlm.ensureLayout(for: NSTextRange(location: location))
            if let fragment = tlm.textLayoutFragment(for: location) {
                y = fragment.layoutFragmentFrame.minY + textView.textContainerOrigin.y
            }
        }
        textView.scroll(NSPoint(x: x, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        ruler.needsDisplay = true
    }
}
