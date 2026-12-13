//
//  CommandSearchView.swift
//  openshape3d
//
//  Spec §8.4 — the Command Search launcher. `CommandRegistry` has carried the
//  fuzzy matcher and the recents list since the hotkey pass; this is the view
//  that finally opens it.
//
//  Two decisions worth knowing:
//
//  * **It only lists commands that can actually run.** The catalog is wider
//    than `runCommand`'s routing table on purpose — it also names commands
//    whose editor entry points do not exist yet. Offering those would be the
//    same silent failure as a dead hotkey, and worse, because the user just
//    read the name off a list. See `CommandRegistry.launchableCommands`.
//  * **A result that is real but not applicable right now keeps the panel
//    open** and says why. Closing on a keystroke that did nothing is the
//    behaviour that makes a launcher feel broken.
//
//  It is an OVERLAY, not a sheet: `EditorView` already stacks ~20 presentation
//  modifiers, two of them cannot be up at once, and the launcher has to be
//  openable from anywhere — including while a sheet is showing.
//

import SwiftUI

/// Keep recents first, then make the rest of the executable catalog browsable
/// on touch devices. Typed searches retain the registry's exact match order.
nonisolated enum CADCommandBrowser {
    static func rows(registry: CommandRegistry, query: String, draftingOnly: Bool,
                     sketching: Bool, bodySelected: Bool) -> [AppCommand] {
        let commands = CommandRegistry.launchableCommands.filter {
            !draftingOnly || CADDraftingCommandAvailability.allows($0.id)
        }
        let matches = registry.search(query, in: commands)
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return matches
        }
        let preferred: AppCommand.Category = draftingOnly || sketching ? .sketch
            : bodySelected ? .transform : .modeling
        let recent = Set(matches.map(\.id))
        let remaining = commands.filter { !recent.contains($0.id) }
        return matches + remaining.filter { $0.category == preferred }
            + remaining.filter { $0.category != preferred }
    }
}

struct CommandSearchView: View {
    @Bindable var viewModel: EditorViewModel
    var draftingOnly = false

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var query = ""
    @State private var highlighted: Int?
    /// Set when a chosen command refused (wrong mode, nothing selected).
    @State private var refusal: String?
    @FocusState private var focused: Bool

    private var results: [AppCommand] {
        CADCommandBrowser.rows(registry: viewModel.commandRegistry, query: query,
                               draftingOnly: draftingOnly, sketching: viewModel.mode.isSketching,
                               bodySelected: !viewModel.selection.isEmpty)
    }

    var body: some View {
        ZStack(alignment: .top) {
            // Tap-out to dismiss, and a scrim so the panel reads as modal
            // even though it is an overlay.
            Color.black.opacity(0.18)
                .ignoresSafeArea()
                .onTapGesture { viewModel.closeCommandSearch() }
                .accessibilityIdentifier("CommandSearchScrim")

            panel
                .frame(maxWidth: 460)
                .padding(12)
        }
        .accessibilityAddTraits(.isModal)
        .transition(.opacity)
        .onAppear {
            query = viewModel.commandSearchSeed
            // A landscape phone can lose its entire results area to the
            // software keyboard. Leave the catalog visible until a field tap.
            focused = verticalSizeClass != .compact
        }
        .onChange(of: verticalSizeClass) { _, size in
            if size == .compact { focused = false }
        }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            field
            if let refusal {
                Text(refusal)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
                    .accessibilityIdentifier("CommandSearchRefusal")
            }
            Divider()
            resultList
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.22), radius: 18, y: 6)
        // `.contain` FIRST: an identifier on a container otherwise collapses it
        // into one a11y element and swallows every child's — the field came
        // back as `textFields["CommandSearchPanel"]` and `CommandSearchField`
        // did not exist at all (gotcha 2, third time in this codebase).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("CommandSearchPanel")
    }

    private var field: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.barLabel)
            TextField(FloeCADStrings.text("cad.ui.search.placeholder", "Search commands"), text: $query)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($focused)
                .frame(minHeight: 44)
                .onKeyPress(.escape) {
                    viewModel.closeCommandSearch()
                    return .handled
                }
                .onKeyPress(.upArrow) { step(-1) }
                .onKeyPress(.downArrow) { step(1) }
                .submitLabel(.go)
                .onSubmit { run(highlightedCommand) }
                .onChange(of: query) { _, _ in
                    // An empty field must never run a command just because
                    // a suggestion or a recent delete happens to be first.
                    highlighted = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : 0
                    refusal = nil
                }
                .accessibilityIdentifier("CommandSearchField")
            Button {
                viewModel.closeCommandSearch()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(FloeCADStrings.text("cad.ui.common.close", "Close"))
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("CommandSearchClose")
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var resultList: some View {
        let rows = results
        if rows.isEmpty {
            Text(query.isEmpty
                 ? FloeCADStrings.text("cad.ui.search.emptyHint",
                                        "Type to search, or pick a recent command.")
                 : String(format: FloeCADStrings.text("cad.ui.search.noMatch",
                                                      "No command matches “%@”."), query))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .accessibilityIdentifier("CommandSearchEmpty")
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, command in
                            row(command, isHighlighted: index == highlighted)
                                .id(command.id)
                        }
                    }
                }
                .scrollDismissesKeyboard(.immediately)
                .onChange(of: query) { _, _ in
                    if let first = rows.first { proxy.scrollTo(first.id, anchor: .top) }
                }
                .onChange(of: highlighted) { _, index in
                    if let index, rows.indices.contains(index) {
                        proxy.scrollTo(rows[index].id)
                    }
                }
            }
            .frame(maxHeight: 320)
        }
    }

    private func row(_ command: AppCommand, isHighlighted: Bool) -> some View {
        Button { run(command) } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    Text(command.title).font(.callout)
                    Spacer(minLength: 8)
                    commandDetails(command)
                }
                .lineLimit(1)
                VStack(alignment: .leading, spacing: 4) {
                    Text(command.title).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    commandDetails(command)
                }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(isHighlighted ? Color.accentColor.opacity(0.16) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("CommandResult-\(command.title)")
    }

    private func commandDetails(_ command: AppCommand) -> some View {
        HStack(spacing: 8) {
            Text(command.category.title).font(.caption)
            if let chord = command.chord {
                Text(chord.label)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
            }
        }
        .foregroundStyle(.barLabel)
    }

    private func step(_ direction: Int) -> KeyPress.Result {
        let count = results.count
        guard count > 0 else { return .ignored }
        let initial = direction > 0 ? -1 : count
        highlighted = min(max((highlighted ?? initial) + direction, 0), count - 1)
        return .handled
    }

    private var highlightedCommand: AppCommand? {
        let rows = results
        guard let highlighted, rows.indices.contains(highlighted) else { return nil }
        return rows[highlighted]
    }

    private func run(_ command: AppCommand?) {
        guard let command, !draftingOnly || CADDraftingCommandAvailability.allows(command.id) else { return }
        if !viewModel.runCommandFromSearch(command.id) {
            refusal = String(
                format: FloeCADStrings.text("cad.ui.search.unavailable",
                                            "“%@” isn't available right now."),
                command.title
            )
        }
    }
}

/// Presentation scope of the standalone drawing entrance, never inferred
/// from sketch mode or the temporary planar navigation of a 3D sketch.
nonisolated enum CADDraftingCommandAvailability {
    static func allows(_ id: String) -> Bool {
        switch id {
        case "sketch.line", "sketch.rectangle", "sketch.circle", "sketch.arc",
             "sketch.ellipse", "sketch.polygon", "sketch.text", "sketch.trim",
             "sketch.offset", "sketch.construction", "model.project",
             "edit.undo", "edit.redo", "edit.delete", "edit.selectAll",
             "view.fit", "view.zoomToSelection", "app.commandSearch", "app.commandSearchAlt":
            return true
        default: return false
        }
    }
}
