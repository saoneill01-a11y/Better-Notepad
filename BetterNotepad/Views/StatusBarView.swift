import SwiftUI

@MainActor
final class StatusModel: ObservableObject {
    @Published var position = "Ln 1, Col 1"
    @Published var selection = ""
    @Published var lines = "1 line"
    @Published var characters = "0 characters"
    @Published var zoom = "100%"
    @Published var lineEnding = LineEnding.lf
    @Published var encoding = TextEncodingKind.utf8
    @Published var mode = DocumentMode.plain
    /// The script error to show ("Line 4: Missing closing '}'…"), or empty.
    @Published var problem = ""
    @Published var problemIsWarning = false
    var onShowProblem: (() -> Void)?
    var onChooseMode: ((DocumentMode) -> Void)?

    var onChooseLineEnding: ((LineEnding) -> Void)?
    var onChooseEncoding: ((TextEncodingKind) -> Void)?
}

struct StatusBarView: View {
    @ObservedObject var model: StatusModel

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.borderColor).frame(height: 1)
            HStack(spacing: 0) {
                cell(model.position)
                if !model.selection.isEmpty {
                    separator
                    cell(model.selection)
                }
                if !model.problem.isEmpty {
                    separator
                    Button { model.onShowProblem?() } label: {
                        Label(model.problem, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: model.problemIsWarning ? .systemOrange : .systemRed))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8)
                    .layoutPriority(-1)
                    .help(model.problem + "\nClick to go to the next one (⌥⌘E)")
                }
                Spacer(minLength: 8)
                cell(model.lines)
                separator
                cell(model.characters)
                separator
                cell(model.zoom)
                separator
                Menu {
                    Picker("Format", selection: Binding(
                        get: { model.mode },
                        set: { model.onChooseMode?($0) })) {
                        ForEach(DocumentMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Text(model.mode.displayName)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.horizontal, 8)
                .help("Show this tab as plain text, with Markdown formatting or as a PowerShell script")
                separator
                Menu {
                    Picker("Line Endings", selection: Binding(
                        get: { model.lineEnding },
                        set: { model.onChooseLineEnding?($0) })) {
                        ForEach(LineEnding.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Text(model.lineEnding.displayName)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.horizontal, 8)
                .help("Line endings used when saving")
                separator
                Menu {
                    Picker("Encoding", selection: Binding(
                        get: { model.encoding },
                        set: { model.onChooseEncoding?($0) })) {
                        ForEach(TextEncodingKind.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Text(model.encoding.displayName)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.horizontal, 8)
                .help("Text encoding used when saving")
            }
            .padding(.horizontal, 6)
            .frame(maxHeight: .infinity)
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.secondary)
        .background(Theme.chromeColor)
    }

    private func cell(_ text: String) -> some View {
        Text(text)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
    }

    private var separator: some View {
        Rectangle().fill(Theme.borderColor).frame(width: 1, height: 12)
    }
}
