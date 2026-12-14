import SwiftUI
import LetterboxdKit

extension LetterboxdEntry {
    var label: String {
        [title, year.map(String.init), date.isEmpty ? nil : date, rating.map { "\(Double($0) / 2) ★" }]
            .compactMap { $0 }.joined(separator: "   ")
    }
}

struct LetterboxdRecordsView: View {
    @ObservedObject private var library = LetterboxdLibrary.shared
    @ObservedObject private var database = LocalDatabaseManager.shared
    @State private var query = ""
    @State private var section = ""
    @State private var podcastsOnly = false
    @State private var unmatchedOnly = false
    @State private var message: String?

    var body: some View {
        let movies = Dictionary(database.movies.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sections = Set(library.entries.map(\.section)).sorted()
        let rows = library.entries.filter { entry in
            let movie = entry.movieID.flatMap { movies[$0] }
            return (section.isEmpty || entry.section == section)
                && (!unmatchedOnly || movie == nil)
                && (!podcastsOnly || movie?.podcastEpisode != nil)
                && (query.isEmpty || [entry.title, entry.tags, entry.list, movie?.sourceSearchText ?? ""]
                    .contains { $0.localizedCaseInsensitiveContains(query) })
        }
        List {
            Section {
                Picker("Collection", selection: $section) {
                    Text("All").tag("")
                    ForEach(sections, id: \.self) { Text($0) }
                }
                Toggle("With a podcast episode", isOn: $podcastsOnly)
                Toggle("Outside the catalog", isOn: $unmatchedOnly)
            }
            if let message { Text(message) }
            ForEach(rows) { entry in
                let movie = entry.movieID.flatMap { movies[$0] }
                NavigationLink {
                    if let movie {
                        MovieDetailView(movie: movie)
                    } else {
                        picker(entry)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                        Text(verbatim: entry.label)
                        Text(verbatim: [entry.section, entry.tags, movie == nil ? "Match film" : ""]
                            .filter { !$0.isEmpty }.joined(separator: "   "))
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    }
                }
                .contextMenu {
                    if let url = letterboxdURL(entry.uri) { Link("Open original", destination: url) }
                    NavigationLink("Correct match") { picker(entry) }
                }
            }
        }
        .navigationTitle("My Letterboxd")
        .searchable(text: $query, prompt: "Film, list, tag or podcast")
    }

    private func picker(_ entry: LetterboxdEntry) -> some View {
        LetterboxdMatchPicker(entry: entry) { id in
            do { try library.correct(entry, to: id) } catch { message = error.localizedDescription }
        }
    }
}

struct LetterboxdHistoryView: View {
    let movie: Movie
    @ObservedObject private var library = LetterboxdLibrary.shared
    @State private var confirmCopy = false

    var body: some View {
        let records = library.entries.filter { $0.movieID == movie.id }.sorted { $0.date > $1.date }
        let watched = records.contains { ["watched", "diary"].contains($0.kind) }
        let rating = records.first { $0.kind == "ratings" }?.rating ?? records.first { $0.rating != nil }?.rating
        if !records.isEmpty {
            DisclosureGroup {
                ForEach(records) { row in
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                        Text(verbatim: [row.section, row.date, row.rewatch ? "Rewatch" : "", row.tags,
                                        row.rating.map { "\(Double($0) / 2) ★" } ?? ""]
                            .filter { !$0.isEmpty }.joined(separator: "   "))
                        if !row.text.isEmpty {
                            DisclosureGroup("Show text (may contain spoilers)") { Text(verbatim: row.text) }
                        }
                        if let url = letterboxdURL(row.uri) { Link("Open original", destination: url) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, DesignSystem.Spacing.xs)
                }
                if watched || rating != nil {
                    Button("Copy watch and rating to mov min") { confirmCopy = true }
                        .confirmationDialog("Copy to your synced library? This replaces any existing rating if one is supplied.", isPresented: $confirmCopy, titleVisibility: .visible) {
                            Button("Copy") {
                                let db = LocalDatabaseManager.shared
                                let current = db.letterboxdExportState()[movie.id]
                                db.applyLetterboxdState(movieID: movie.id, watched: watched || current?.watched == true,
                                                       rating: rating ?? current?.rating)
                            }
                        }
                }
                if !movie.isSaved && records.contains(where: { $0.kind == "watchlist" }) {
                    Button("Copy to Saved (also adds unowned discs to Want)") {
                        LocalDatabaseManager.shared.queueSavedStatusUpdate(movie, isSaved: true)
                    }
                }
            } label: {
                Text(verbatim: ["My Letterboxd", records.first { $0.kind == "diary" }?.date,
                                rating.map { "\(Double($0) / 2) ★" }].compactMap { $0 }.joined(separator: "   "))
            }
            .font(.subheadline)
        }
    }
}
