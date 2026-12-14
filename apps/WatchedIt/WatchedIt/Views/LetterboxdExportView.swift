import SwiftUI
import UniformTypeIdentifiers
import LetterboxdKit

private struct LetterboxdDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.commaSeparatedText, .zip]
    let data: Data
    let type: UTType

    init(rows: [LetterboxdEntry], includeText: Bool) throws {
        let parts = try LetterboxdExport.parts(rows, includeText: includeText)
        type = parts.count == 1 ? .commaSeparatedText : .zip
        data = parts.count == 1 ? parts[0] : try LetterboxdExport.zip(parts)
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else { throw TransferError.invalidCSV }
        type = configuration.contentType
        data = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct LetterboxdExportView: View {
    @State private var sources: [String: [LetterboxdEntry]] = [:]
    @State private var source = "mov min watched and ratings"
    @State private var includeText = false
    @State private var selected = Set<String>()
    @State private var document: LetterboxdDocument?
    @State private var exporting = false
    @State private var message: String?

    var body: some View {
        let rows = sources[source] ?? []
        let chosen = rows.filter { selected.contains($0.id) }
        Form {
            Section {
                Picker("Export", selection: $source) {
                    ForEach(sources.keys.sorted(), id: \.self) { Text($0) }
                }
                if rows.contains(where: { !$0.text.isEmpty }) {
                    Toggle("Include review text or list notes", isOn: $includeText)
                }
                NavigationLink("Choose films   \(chosen.count)") {
                    LetterboxdExportSelection(rows: rows, selection: $selected)
                }
                Button("Save export") {
                    do {
                        document = try LetterboxdDocument(rows: chosen, includeText: includeText)
                        exporting = true
                    } catch { message = error.localizedDescription }
                }.disabled(chosen.isEmpty)
                if let message { Text(message) }
            } footer: {
                Text("Import a single CSV or unzip the numbered parts and import each separately. Check all matches before confirming. Letterboxd can’t undo imports and combines same-day entries for the same film.")
            }
            Section("Choose the destination on Letterboxd") {
                Text("Use account import for views, ratings and diary entries. Import watchlists directly on the Watchlist page. For Saved, a film club or a personal list, use the list editor.")
                Text("Likes, favorites, list visibility, spoiler flags and ownership aren’t transferred. Exporting reviews may make them public.")
                Link("Letterboxd import instructions", destination: URL(string: "https://letterboxd.com/about/importing-data/")!)
            }
        }
        .navigationTitle("Export to Letterboxd")
        .onAppear { if sources.isEmpty { loadSources() } }
        .onChange(of: source) {
            includeText = false
            selected = source == "Custom list" ? [] : Set((sources[source] ?? []).map(\.id))
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: document?.type ?? .commaSeparatedText,
                      defaultFilename: "mov-min") { result in
            switch result {
            case .success: message = "Export saved."
            case .failure(let error): message = error.localizedDescription
            }
            document = nil
        }
    }

    private func loadSources() {
        let db = LocalDatabaseManager.shared
        let states = db.letterboxdExportState()
        let imdb = db.letterboxdIMDbIDs()
        var groups = Dictionary(grouping: LetterboxdLibrary.shared.entries, by: \.section)
        for name in groups.keys {
            groups[name]?.sort { ($0.position ?? 0) < ($1.position ?? 0) }
        }
        var all: [LetterboxdEntry] = [], saved: [LetterboxdEntry] = [], history: [LetterboxdEntry] = []
        for movie in db.movies {
            var row = LetterboxdEntry(kind: "list", title: movie.title, year: movie.year)
            row.movieID = movie.id
            row.filmID = movie.tmdbId.map { "tmdb-\($0)" } ?? imdb[movie.id].map { "imdb-\($0)" } ?? movie.id
            all.append(row)
            if movie.isSaved { saved.append(row) }
            if let state = states[movie.id], state.watched || state.rating != nil {
                row.rating = state.rating
                history.append(row)
            }
        }
        groups["Custom list"] = all
        groups["Saved"] = saved
        groups["mov min watched and ratings"] = history
        sources = groups
        selected = Set(history.map(\.id))
    }
}

private struct LetterboxdExportSelection: View {
    let rows: [LetterboxdEntry]
    @Binding var selection: Set<String>
    @State private var query = ""

    var body: some View {
        List {
            Button("Select all") { selection = Set(rows.map(\.id)) }
            Button("Clear selection") { selection = [] }
            ForEach(rows.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }) { row in
                Toggle(row.label, isOn: Binding(
                    get: { selection.contains(row.id) },
                    set: { if $0 { selection.insert(row.id) } else { selection.remove(row.id) } }
                ))
            }
        }
        .navigationTitle("Choose films")
        .searchable(text: $query)
    }
}
