//
//  CombineProjectsSheet.swift
//  MultiScan
//
//  The sheet behind Home's **Combine Projects…**: the selected projects in a list whose order is the order their pages will have, the combined project's name, and the one button that does it (`ProjectCombiner`).
//
//  - The list opens oldest project first (`ProjectCombiner.defaultOrder`) and is reordered by dragging; VoiceOver gets Move Up / Move Down on each row. On the Mac a row can also be selected and moved with ⌥↑ and ⌥↓, or with the same two commands in its context menu.
//  - The pages go into the **first** project of the list — that project stays, the others are removed — so the name field starts on its name and follows the first row until something is typed.
//  - Nothing happens until Combine is chosen, and what happens then can't be undone: the sheet says so. When the projects can't be combined right now (one is importing, or still arriving from iCloud) it says that instead and the button is off.
//  - A project deleted on another device while the sheet is up leaves the list. If that isn't noticed before Combine is chosen, nothing is combined (`ProjectCombiner` asks the store itself).
//
//  `ProjectOrderList` — the reorderable list alone — is also what the export panel shows for the order of several projects in one file.
//

import SwiftUI
import SwiftData

struct CombineProjectsSheet: View {
    /// Called with the projects in their final order and the name, once Combine is chosen, as the sheet closes. Home starts the work when it has gone.
    let onCombine: ([Document], String) -> Void

    @Environment(\.dismiss) private var dismiss
    /// Every project there is. Only watched: a deletion on another device doesn't change the projects held here, and nothing else would tell the sheet.
    @ProjectsInStore private var library

    @State private var projects: [Document]
    @State private var name: String
    /// Once the name has been typed in, it no longer follows the first project of the list.
    @State private var nameWasEdited = false

    init(projects: [Document], onCombine: @escaping ([Document], String) -> Void) {
        // Made again whenever Home is drawn while the sheet is up, and one of the projects can be gone by then.
        let ordered = ProjectCombiner.defaultOrder(projects.filter(\.existsInStore))
        _projects = State(initialValue: ordered)
        _name = State(initialValue: ordered.first?.name ?? "")
        self.onCombine = onCombine
    }

    /// The projects that are still there. (One can go while the sheet is up — deleted on another device.)
    private var liveProjects: [Document] {
        projects.filter(\.existsInStore)
    }

    private var typedName: Binding<String> {
        Binding(get: { name }, set: { name = $0; nameWasEdited = true })
    }

    var body: some View {
        let live = liveProjects
        let obstacle = ProjectCombiner.obstacle(to: live)
        let canCombine = live.count > 1 && obstacle == nil

        content(obstacle: obstacle, canCombine: canCombine)
            .onChange(of: library.projects.map(\.persistentModelID)) {
                projects.removeAll { !$0.existsInStore }
            }
            .onChange(of: projects.first?.persistentModelID) {
                if !nameWasEdited, let first = liveProjects.first { name = first.name }
            }
    }

    private func combine() {
        // As the list shows them.
        let ordered = projects
        let name = name
        dismiss()
        onCombine(ordered, name)
    }

    private var explanation: Text {
        Text("The pages of these projects become one project, in this order.")
    }

    private var consequences: Text {
        if AppModelContainer.isSyncing {
            Text("The pages move into the first project in the list, and the other projects are removed — on your other iCloud devices too. This can’t be undone.")
        } else {
            Text("The pages move into the first project in the list, and the other projects are removed. This can’t be undone.")
        }
    }

    /// Why Combine is off. Only the symbol is orange: as small text on a light background orange is too pale to read. The text says its color, because a list's footer would make it gray.
    private func obstacleNotice(_ obstacle: ProjectCombiner.Obstacle) -> some View {
        Label {
            Text(obstacle.message)
                .foregroundStyle(.primary)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private func content(obstacle: ProjectCombiner.Obstacle?, canCombine: Bool) -> some View {
        #if os(iOS)
        NavigationStack {
            List {
                Section {
                    ProjectOrderRows(projects: $projects)
                } header: {
                    explanation
                        .textCase(nil)
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        consequences
                        if let obstacle {
                            obstacleNotice(obstacle)
                        }
                    }
                }

                Section("Name") {
                    TextField("Project Name", text: typedName)
                }
            }
            // The drag handles are there from the start: reordering is what the list is for.
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Combine Projects")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Combine", action: combine)
                        .disabled(!canCombine)
                }
            }
        }
        .presentationDetents([.medium, .large])
        #else
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Combine Projects")
                    .font(.headline)
                explanation
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            ProjectOrderList(projects: $projects)
                .frame(height: ProjectOrderList.height(forRows: min(max(projects.count, 3), 8)))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))

            LabeledContent("Name") {
                TextField("Project Name", text: typedName)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
            }

            consequences
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let obstacle {
                obstacleNotice(obstacle)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Combine", action: combine)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCombine)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 440)
        #endif
    }
}

// MARK: - The order of several projects

/// Projects in a list that is reordered by dragging: the order their pages (Combine Projects) or their texts (an export into one file) will have.
///
/// The Mac's list has a selection, for the keyboard alone: the arrow keys choose a row, and with ⌥ they move it. On iOS edit mode shows the system's handles, and a selection would add circles beside them.
struct ProjectOrderList: View {
    @Binding var projects: [Document]

    #if os(macOS)
    @State private var selection: PersistentIdentifier?
    #endif

    var body: some View {
        list
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, Self.rowHeight)
    }

    private var list: some View {
        #if os(macOS)
        List(selection: $selection) {
            ProjectOrderRows(projects: $projects)
        }
        .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
            // Without ⌥ the arrows are the list's own.
            guard press.modifiers.contains(.option), let selection else { return .ignored }
            withAnimation { projects.move(selection, by: press.key == .upArrow ? -1 : 1) }
            return .handled
        }
        #else
        List {
            ProjectOrderRows(projects: $projects)
        }
        .environment(\.editMode, .constant(.active))
        #endif
    }

    #if os(iOS)
    static let rowHeight: CGFloat = 65
    #else
    static let rowHeight: CGFloat = 40
    #endif

    /// How tall the list is with `rows` rows showing. (More than that scroll.)
    static func height(forRows rows: Int) -> CGFloat {
        CGFloat(max(rows, 1)) * rowHeight
    }
}

/// The rows of `ProjectOrderList`, for a list that has other sections as well.
struct ProjectOrderRows: View {
    @Binding var projects: [Document]

    var body: some View {
        ForEach(Array(projects.enumerated()), id: \.element.persistentModelID) { index, project in
            ProjectOrderRow(position: index + 1, project: project)
                .accessibilityAction(named: Text("Move Up")) { move(project, by: -1) }
                .accessibilityAction(named: Text("Move Down")) { move(project, by: 1) }
            #if os(macOS)
                .contextMenu {
                    Button("Move Up") { move(project, by: -1) }
                        .disabled(index == 0)
                    Button("Move Down") { move(project, by: 1) }
                        .disabled(index == projects.count - 1)
                }
            #endif
        }
        .onMove { source, destination in
            projects.move(fromOffsets: source, toOffset: destination)
        }
    }

    private func move(_ project: Document, by offset: Int) {
        withAnimation { projects.move(project.persistentModelID, by: offset) }
    }
}

extension [Document] {
    /// Moves a project one place up (`-1`) or down (`1`) in the order; at either end it stays where it is. By identity, because the order may have changed since the row was drawn.
    mutating func move(_ id: PersistentIdentifier, by offset: Int) {
        guard let index = firstIndex(where: { $0.persistentModelID == id }), indices.contains(index + offset) else { return }
        swapAt(index, index + offset)
    }
}

private struct ProjectOrderRow: View {
    /// 1-based place in the order.
    let position: Int
    let project: Document

    /// Increased on the Mac while the row is selected and drawn on the accent color, where a tinted symbol would disappear.
    @Environment(\.backgroundProminence) private var backgroundProminence

    var body: some View {
        // A project that has just been deleted elsewhere must not be read.
        if project.existsInStore {
            HStack(spacing: 10) {
                Text(position, format: .number)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 18, alignment: .trailing)

                Group {
                    if let emoji = project.emoji, !emoji.isEmpty {
                        Text(emoji)
                    } else {
                        Image(systemName: "doc.text.fill")
                            .foregroundStyle(backgroundProminence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                    }
                }
                .frame(width: 22)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(project.name)
                        .lineLimit(1)
                    Text(project.totalPages == 1 ? "1 page" : "\(project.totalPages) pages")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)

                #if os(macOS)
                // The Mac's list shows no handle of its own; the whole row drags.
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                #endif
            }
            .accessibilityElement(children: .combine)
        }
    }
}

// MARK: - Previews

private struct CombineProjectsPreview: View {
    @State private var sample = Sample()

    struct Sample {
        let container = previewContainer()
        let projects: [Document]

        init() {
            let names = [("Field Notes, Part One", "📓", 12), ("Field Notes, Part Two", "", 9), ("Appendix", "🗂️", 1)]
            var made: [Document] = []
            for (index, entry) in names.enumerated() {
                let document = Document(name: entry.0, totalPages: entry.2)
                document.emoji = entry.1.isEmpty ? nil : entry.1
                document.createdAt = Date(timeIntervalSinceNow: Double(index) * 60)
                container.mainContext.insert(document)
                for number in 1...entry.2 {
                    let page = Page(pageNumber: number, text: "Page \(number)", imageData: nil)
                    page.document = document
                    document.pages?.append(page)
                }
                made.append(document)
            }
            projects = made
        }
    }

    var body: some View {
        CombineProjectsSheet(projects: sample.projects) { _, _ in }
            .modelContainer(sample.container)
    }
}

#Preview("Combine Projects") {
    CombineProjectsPreview()
}

#Preview("Combine Projects, es-419") {
    CombineProjectsPreview()
        .environment(\.locale, Locale(identifier: "es-419"))
}
