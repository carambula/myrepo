#if os(iOS)
import Foundation
import SwiftData
import SwiftUI

extension LetterboxdLink {
    @MainActor
    func resolve() -> Movie? {
        let database = LocalDatabaseManager.shared
        let movies = database.movies
        switch kind {
        case .tmdb(let id):
            if let match = movies.first(where: { $0.tmdbId == id || $0.id == "tmdb-\(id)" }) { return match }
        case .imdb(let id):
            if let match = movies.first(where: { $0.id == "imdb-\(id)" }) { return match }
            if !database.catalogNeedsRestartDueToCorruption, let context = database.modelContext {
                let descriptor = FetchDescriptor<MovieData>(predicate: #Predicate { $0.imdbId == id })
                if let ids = try? context.fetch(descriptor).map(\.id),
                   let match = movies.first(where: { ids.contains($0.id) }) { return match }
            }
        case .film, .short, .other: break
        }
        if let id = LetterboxdLinkStore().movieID(for: self),
           let movie = movies.first(where: { $0.id == id }) { return movie }
        let library = LetterboxdLibrary.shared
        guard let id = library.movieID(for: original)
            ?? (original.host == canonical.host ? nil : library.movieID(for: canonical)) else { return nil }
        return movies.first { $0.id == id }
    }
}

struct LetterboxdBookmarksView: View {
    private let store = LetterboxdLinkStore()
    @State private var bookmarks: [URL] = []
    @State private var text: String
    @State private var link: LetterboxdLink?
    @State private var match: Movie?
    @State private var selectedMovie: Movie?
    @State private var picking = false
    @State private var invalid = false

    init(initialLink: LetterboxdLink? = nil) {
        _text = State(initialValue: initialLink?.original.absoluteString ?? "")
        _link = State(initialValue: initialLink)
    }

    var body: some View {
        List {
            Section {
                TextField("Letterboxd or boxd.it URL", text: $text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .onChange(of: text) { _, value in
                        invalid = false
                        if value != link?.original.absoluteString { link = nil }
                    }
                    .onSubmit(checkLink)
                HStack {
                    PasteButton(payloadType: URL.self) { urls in
                        if let url = urls.first { inspect(url) }
                    }
                    Spacer()
                    Button("Check link", action: checkLink)
                        .buttonStyle(.borderless)
                        .disabled(text.isEmpty)
                }
                if invalid { Text("Enter a link from letterboxd.com or boxd.it.").foregroundStyle(.secondary) }
            } footer: {
                Text("To share from other apps, create a shortcut with “Receive Letterboxd Link”, enable Show in Share Sheet and pass URLs as Shortcut Input.")
            }

            if let link {
                Section {
                    if let match {
                        Button("Open \(match.title) in mov min") { selectedMovie = match }
                    }
                    if link.kind == .short || link.kind == .film || (link.kind != .other && match == nil) {
                        Button(match == nil ? "Choose a movie…" : "Change movie…") { picking = true }
                        if store.movieID(for: link) != nil {
                            Button("Forget match", role: .destructive) {
                                store.match(link, to: nil)
                                match = link.resolve()
                            }
                        }
                    }
                    Link("Open original", destination: link.original)
                    Button(bookmarks.contains(link.original) ? "Remove bookmark" : "Bookmark link") {
                        store.toggleBookmark(link)
                        bookmarks = store.bookmarks
                    }
                } footer: {
                    Text("Only the link and any match you choose are saved on this device. No page content is copied.")
                }
            }
            Section("Bookmarks") {
                if bookmarks.isEmpty {
                    Text("Bookmark lists, reviews and profiles here.").foregroundStyle(.secondary)
                }
                ForEach(bookmarks, id: \.self) { url in
                    Link(url.absoluteString, destination: url)
                        .swipeActions {
                            Button("Delete", role: .destructive) {
                                guard let link = LetterboxdLink(url) else { return }
                                store.toggleBookmark(link)
                                bookmarks = store.bookmarks
                            }
                        }
                }
            }
        }
        .navigationTitle("Letterboxd links")
        .onAppear {
            bookmarks = store.bookmarks
            match = link?.resolve()
        }
        .sheet(isPresented: $picking) {
            LetterboxdMoviePicker { movie in
                if let link { store.match(link, to: movie.id) }
                match = movie
                picking = false
            }
        }
        .sheet(item: $selectedMovie) { MovieDetailView(movie: $0) }
    }

    private func checkLink() {
        inspect(URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private func inspect(_ url: URL?) {
        guard let url, let link = LetterboxdLink(url) else {
            self.link = nil
            invalid = true
            return
        }
        text = url.absoluteString
        self.link = link
        match = link.resolve()
        if link.kind != .other, let match { selectedMovie = match }
    }
}

private struct LetterboxdMoviePicker: View {
    let select: (Movie) -> Void
    @ObservedObject private var database = LocalDatabaseManager.shared
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private var results: [Movie] {
        database.movies.filter {
            query.isEmpty || $0.title.localizedStandardContains(query)
                || $0.credits?.director?.localizedStandardContains(query) == true
        }
    }

    var body: some View {
        NavigationStack {
            List(results) { movie in
                Button {
                    select(movie)
                } label: {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                        Text(movie.title)
                        Text([movie.year.map(String.init), movie.credits?.director].compactMap { $0 }.joined(separator: "   "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Match movie")
            .searchable(text: $query, prompt: "Title or director")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}
#endif
