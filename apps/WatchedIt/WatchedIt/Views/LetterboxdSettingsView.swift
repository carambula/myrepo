import SwiftUI
import UniformTypeIdentifiers
import LetterboxdKit

struct LetterboxdSettingsView: View {
    @ObservedObject private var library = LetterboxdLibrary.shared
    @State private var choosing = false
    @State private var reading: Task<LetterboxdPreview, Error>?
    @State private var preview: LetterboxdPreview?
    @State private var message: String?
    @State private var confirmation: Action?
    @State private var transferring = false
    @AppStorage("letterboxd.shelves") private var shelves = false
    @AppStorage(MinCloudSettings.iCloudBackupEnabledKey) private var backup = true

    private enum Action: String, Identifiable {
        case restore = "Replace this device’s imports with your iCloud copy"
        case upload = "Back up all imported records and undo history to iCloud"
        case undo = "Undo the last import on this device"
        case remove = "Remove all imported records from this device"
        var id: String { rawValue }
    }

    var body: some View {
        List {
            Section {
                NavigationLink("Paste a link or open bookmarks") { LetterboxdBookmarksView() }
                NavigationLink("Discover on Letterboxd") { LetterboxdDiscoveryView() }
                NavigationLink("My recent activity") { LetterboxdActivityView() }
                if MinCloudSettings.isSignedIn {
                    NavigationLink("Connected account") { LetterboxdPartnerView() }
                }
            }
            .designSystemGroupedListRow()
            Section {
                Link("Get my Letterboxd export", destination: URL(string: "https://letterboxd.com/user/exportdata/")!)
                if reading != nil {
                    ProgressView("Reading files…")
                    Button("Cancel") { reading?.cancel() }
                } else {
                    Button("Choose ZIP or CSV files") { choosing = true }.disabled(library.loadError != nil)
                }
                NavigationLink("Export to Letterboxd") { LetterboxdExportView() }
            } header: {
                Text("Move your films")
            } footer: {
                Text("Download your account ZIP from Letterboxd in a desktop browser, then open it from Files. The archive stays on this device. Choose what to keep after previewing.")
            }
            .designSystemGroupedListRow()
            if let error = library.loadError { Text(error) }
            if !library.entries.isEmpty {
                Section("On this device") {
                    NavigationLink("Browse \(library.entries.count) records") { LetterboxdRecordsView() }
                    Toggle("Show collections on Home", isOn: $shelves)
                    if library.canUndo { Button(Action.undo.rawValue) { confirmation = .undo } }
                }
                .designSystemGroupedListRow()
            }
            Section {
                if backup {
                    if !library.entries.isEmpty { Button("Back up to iCloud") { confirmation = .upload } }
                    Button("Restore from iCloud") { confirmation = .restore }
                }
                if !library.entries.isEmpty || library.loadError != nil {
                    Button("Remove local imports", role: .destructive) { confirmation = .remove }
                }
            } footer: {
                Text("Imports are separate from Saved and podcast progress. To see your shelves on Apple TV, enable iCloud backup, back up here, then restore in Account on Apple TV. Transfers are manual.")
            }
            .designSystemGroupedListRow()
            if transferring { ProgressView() }
            if let message { Text(message) }
        }
        .disabled(transferring)
        .navigationTitle("Letterboxd")
        .designSystemGroupedListStyle()
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.zip, .commaSeparatedText], allowsMultipleSelection: true) { result in
            do { read(try result.get()) } catch { message = error.localizedDescription }
        }
        .sheet(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
            if let preview { LetterboxdImportView(preview: preview) }
        }
        .alert(item: $confirmation) { action in
            Alert(title: Text(action.rawValue + "?"), primaryButton: .default(Text("Continue")) {
                transfer(action)
            }, secondaryButton: .cancel())
        }
        .onDisappear { reading?.cancel() }
    }

    private func transfer(_ action: Action) {
        transferring = true
        Task {
            defer { transferring = false }
            do {
                switch action {
                case .upload: try await library.upload()
                case .restore: try await library.restore()
                case .undo: try library.undo()
                case .remove: try library.removeLocal()
                }
                message = "Done."
            } catch { message = error.localizedDescription }
        }
    }

    private func read(_ urls: [URL]) {
        message = nil
        let task = Task.detached(priority: .userInitiated) { try LetterboxdArchive.read(urls) }
        reading = task
        Task {
            defer { reading = nil }
            do {
                let value = try await task.value
                if !task.isCancelled { preview = library.preview(value) }
            } catch {
                if !task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}

private struct LetterboxdImportView: View {
    @State var preview: LetterboxdPreview
    @State private var selected = Set<String>()
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss
    private let library = LetterboxdLibrary.shared

    var body: some View {
        let groups = Dictionary(grouping: preview.rows, by: \.section)
        let previous = Dictionary(library.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let included = preview.rows.filter { selected.contains($0.section) }
        let additions = included.filter { previous[$0.id] == nil }.count
        let duplicates = included.filter { previous[$0.id] == $0 }.count
        let unmatched = included.filter { $0.movieID == nil }
        let ambiguous = unmatched.filter { preview.ambiguous.contains($0.id) }.count
        return NavigationStack {
            List {
                Section {
                    ForEach(groups.keys.sorted(), id: \.self) { key in
                        Toggle("\(key)   \(groups[key]?.count ?? 0)", isOn: Binding(
                            get: { selected.contains(key) },
                            set: { if $0 { selected.insert(key) } else { selected.remove(key) } }
                        ))
                    }
                } header: { Text("Choose records") } footer: {
                    Text("Lists and reviews may contain private material. Nothing is published. Unmatched entries remain available for manual matching.")
                }
                if !included.isEmpty {
                    Section("Preview") {
                        LabeledContent("New", value: "\(additions)")
                        LabeledContent("Changed", value: "\(included.count - additions - duplicates)")
                        LabeledContent("Already imported", value: "\(duplicates)")
                        LabeledContent("Ambiguous", value: "\(ambiguous)")
                        LabeledContent("No match", value: "\(unmatched.count - ambiguous)")
                        NavigationLink("Review matches") {
                            LetterboxdMatchList(preview: $preview, selected: selected)
                        }
                    }
                }
                if !preview.warnings.isEmpty {
                    Section("Not imported") {
                        ForEach(preview.warnings.indices, id: \.self) { Text(verbatim: preview.warnings[$0]) }
                    }
                }
                if let message { Text(message) }
            }
            .navigationTitle("Import preview")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") {
                        do { try library.apply(included); dismiss() }
                        catch { message = error.localizedDescription }
                    }.disabled(included.count == duplicates)
                }
            }
        }
    }
}

private struct LetterboxdMatchList: View {
    @Binding var preview: LetterboxdPreview
    let selected: Set<String>
    @State private var unmatchedOnly = true
    @State private var query = ""

    var body: some View {
        let catalog = Dictionary(LocalDatabaseManager.shared.movies.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        List {
            Toggle("Only show unmatched", isOn: $unmatchedOnly)
            ForEach(preview.rows.filter {
                selected.contains($0.section) && (!unmatchedOnly || $0.movieID == nil) &&
                    (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query))
            }) { entry in
                NavigationLink {
                    LetterboxdMatchPicker(entry: entry) { preview.correct(entry, to: $0) }
                } label: {
                    VStack(alignment: .leading) {
                        Text(verbatim: entry.label)
                        Text(entry.movieID.flatMap { catalog[$0] } ?? (preview.ambiguous.contains(entry.id) ? "Ambiguous" : "No match"))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .searchable(text: $query)
        .navigationTitle("Review matches")
    }
}

struct LetterboxdMatchPicker: View {
    let entry: LetterboxdEntry
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var suggestions: [TMDBMovie] = []
    @State private var message: String?

    var body: some View {
        let title = query.isEmpty ? entry.title : query
        List {
            Section("In mov min") {
                ForEach(LocalDatabaseManager.shared.movies.filter { $0.title.localizedCaseInsensitiveContains(title) }) { movie in
                    Button([movie.title, movie.year.map(String.init), movie.credits?.director].compactMap { $0 }.joined(separator: "   ")) {
                        select(movie.id)
                        dismiss()
                    }
                }
            }
            Section {
                Button("Look up title on TMDB") {
                    Task {
                        do {
                            suggestions = try await MovieDataService.shared.searchMovies(title: title, year: query.isEmpty ? entry.year : nil)
                            message = suggestions.isEmpty ? "No results." : nil
                        } catch { message = error.localizedDescription }
                    }
                }
                if let message { Text(message) }
                ForEach(suggestions, id: \.id) { film in
                    Button([film.title, film.releaseDate].compactMap { $0 }.joined(separator: "   ")) {
                        let local = LocalDatabaseManager.shared.movies.first { $0.tmdbId == film.id }
                        select(local?.id ?? "tmdb-\(film.id)")
                        dismiss()
                    }
                }
            } footer: {
                Text("Only the title and year are sent. Films outside mov min keep their TMDB ID until they enter the catalog.")
            }
        }
        .navigationTitle(entry.title)
        .searchable(text: $query, prompt: "Try another title")
        .onChange(of: query) { suggestions = [] }
    }
}
