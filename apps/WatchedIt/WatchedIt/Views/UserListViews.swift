import SwiftUI
import SwiftData

/// Names a new list and, when it starts from a film, puts that film in it.
struct NewUserListView: View {
    var movieID: String?

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var isRanked = false
    @FocusState private var isNameFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .focused($isNameFocused)
                        .submitLabel(.done)
                    Toggle("Ranked", isOn: $isRanked)
                } footer: {
                    Text(MinCloudSettings.isSignedIn
                        ? "Only you can see your lists. They sync through your Min Cloud account."
                        : "This list stays on this device until you sign in to Min Cloud.")
                }
                .designSystemGroupedListRow()
            }
            .designSystemGroupedListStyle()
            .navigationTitle("New List")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        LocalDatabaseManager.shared.createUserList(name: name, isRanked: isRanked, adding: movieID)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { isNameFocused = true }
        }
        .presentationDetents([.medium])
    }
}

/// One of the person's lists: where it came from, its name, its films in order, and deleting it.
struct UserListView: View {
    @Environment(\.dismiss) private var dismiss
    @Query private var matches: [DataSource]
    @State private var name = ""
    @State private var isRanked = false
    /// What the fields started from. A field the person did not touch must not undo a change that
    /// arrived from another device or an agent while this screen was open.
    @State private var savedName: String? = nil
    @State private var savedIsRanked = false
    @State private var confirmDelete = false

    init(identifier: String) {
        _matches = Query(filter: #Predicate<DataSource> { $0.identifier == identifier && $0.type == "local" })
    }

    var body: some View {
        NavigationStack {
            Group {
                if let list = matches.first {
                    content(list)
                } else {
                    EmptyStateView(title: "List Deleted", description: "This list is no longer in your account.")
                }
            }
            .navigationTitle("List")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if matches.first != nil {
                    ToolbarItem(placement: .navigationBarLeading) { EditButton() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func content(_ list: DataSource) -> some View {
        let entries = list.listEntries
        let unmatched = entries.filter { $0.movie == nil }.count
        let entryLines = lines(entries, isRanked: list.isRankedList)
        return List {
            Section {
                TextField("Name", text: $name)
                    .submitLabel(.done)
                Toggle("Ranked", isOn: $isRanked)
            } footer: {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                    Text(MovListProvenance.full(
                        inAccount: list.accountKey != nil, createdBy: list.createdBy,
                        seriesId: list.seriesId, editionLabel: list.editionLabel
                    ))
                    if let description = list.listDescription { Text(description) }
                    if let source = list.url.flatMap(URL.init(string:)) { Link("Source", destination: source) }
                }
            }
            .designSystemGroupedListRow()

            Section {
                if entries.isEmpty {
                    Text("Add films from a film's page.")
                        .foregroundStyle(DesignSystem.Color.textSecondary)
                }
                ForEach(entries) { entry in
                    UserListEntryRow(entry: entry, line: entryLines[entry.entryId ?? ""])
                }
                .onMove { offsets, destination in
                    var moved = entries
                    moved.move(fromOffsets: offsets, toOffset: destination)
                    LocalDatabaseManager.shared.reorderEntries(moved, in: list)
                }
                .onDelete { offsets in
                    LocalDatabaseManager.shared.removeEntries(offsets.map { entries[$0] }, from: list)
                }
            } footer: {
                if let note = MovListProvenance.unmatched(unmatched) {
                    Text("\(note). They stay in the list, but have no film page until they are identified.")
                }
            }
            .designSystemGroupedListRow()

            Section {
                Button("Delete List", role: .destructive) { confirmDelete = true }
            }
            .designSystemGroupedListRow()
        }
        .designSystemGroupedListStyle()
        .onChange(of: list.name, initial: true) { _, latest in
            if savedName == nil || name == savedName { name = latest }
            savedName = latest
        }
        .onChange(of: list.isRankedList, initial: true) { _, latest in
            if isRanked == savedIsRanked { isRanked = latest }
            savedIsRanked = latest
        }
        .onChange(of: isRanked) { save(list) }
        .onSubmit { save(list) }
        .onDisappear { save(list) }
        .confirmationDialog("Delete “\(list.name)”?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete List", role: .destructive) {
                LocalDatabaseManager.shared.deleteUserList(list)
                dismiss()
            }
        } message: {
            Text(list.accountKey == nil ? "It is only on this device." : "It is removed from every device on your account.")
        }
    }

    private func save(_ list: DataSource) {
        // Deleting the list also makes this screen disappear.
        guard let savedName, list.modelContext != nil, !list.isDeleted else { return }
        LocalDatabaseManager.shared.updateUserList(
            list,
            name: name == savedName ? list.name : name,
            isRanked: isRanked == savedIsRanked ? list.isRankedList : isRanked
        )
    }

    /// Rank, picker and category by entry.
    private func lines(_ entries: [SourceContent], isRanked: Bool) -> [String: String] {
        let placements = entries.map {
            MovListPlacement.Entry(
                movieID: $0.entryId, position: $0.position, rank: $0.rank, picker: $0.picker, category: $0.category
            )
        }
        return MovListPlacement.byMovie(placements, isRanked: isRanked).compactMapValues { $0.first?.line }
    }
}

private struct UserListEntryRow: View {
    let entry: SourceContent
    let line: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
            Text(entry.movie?.title ?? entry.itemTitle ?? "Untitled")
                .foregroundStyle(entry.movie == nil ? DesignSystem.Color.textSecondary : DesignSystem.Color.textPrimary)
            if !details.isEmpty {
                Text(details)
                    .captionMedium()
                    .foregroundStyle(DesignSystem.Color.textSecondary)
            }
            if let note = entry.note, !note.isEmpty {
                Text(note)
                    .captionMedium()
                    .foregroundStyle(DesignSystem.Color.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var details: String {
        [line, (entry.movie?.year ?? entry.itemYear).map(String.init), entry.movie == nil ? "Needs a match" : nil]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "   ")
    }
}

/// Offered at sign-in: move lists made on this device into the account. Named, so nothing goes unseen.
struct UploadListsView: View {
    let lists: [DataSource]

    @Environment(\.dismiss) private var dismiss
    @State private var excluded: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(lists) { list in
                        Toggle(list.name, isOn: Binding(
                            get: { !excluded.contains(list.identifier) },
                            set: { included in
                                if included { excluded.remove(list.identifier) } else { excluded.insert(list.identifier) }
                            }
                        ))
                    }
                } header: {
                    Text("Lists on this device")
                } footer: {
                    Text("Lists in your account appear on every device you sign in to. Only you can see them.")
                }
                .designSystemGroupedListRow()
            }
            .designSystemGroupedListStyle()
            .navigationTitle("Add to Your Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not Now") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        LocalDatabaseManager.shared.uploadUserLists(lists.filter { !excluded.contains($0.identifier) })
                        dismiss()
                    }
                    .disabled(excluded.count == lists.count)
                }
            }
        }
    }
}
