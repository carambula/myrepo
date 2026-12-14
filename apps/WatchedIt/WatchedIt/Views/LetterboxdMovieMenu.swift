#if os(iOS)
import SwiftUI

private enum LetterboxdSheet: String, Identifiable {
    case log, search, bookmarks, compare
    var id: String { rawValue }

    @ViewBuilder
    func content(for movie: Movie) -> some View {
        switch self {
        case .log: LetterboxdLogView(movie: movie)
        case .search: LetterboxdSearchView(movie: movie)
        case .bookmarks: NavigationStack { LetterboxdBookmarksView() }
        case .compare: NavigationStack { LetterboxdCompareView(movie: movie) }
        }
    }
}

struct LetterboxdMovieMenu: View {
    let movie: Movie
    @State private var sheet: LetterboxdSheet?
    private let handoff = LetterboxdHandoff.shared

    var body: some View {
        Menu {
            LetterboxdButtons(movie: movie, sheet: $sheet)
            Divider()
            Button("Paste link & bookmarks", systemImage: "link") { sheet = .bookmarks }
        } label: {
            Label("Letterboxd", systemImage: "film")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DesignSystem.Color.textPrimary)
        }
        .buttonStyle(.bordered)
        .sheet(item: $sheet) { $0.content(for: movie) }
        .onAppear { handoff.visibleMovieID = movie.id }
        .onDisappear {
            if handoff.visibleMovieID == movie.id { handoff.visibleMovieID = nil }
        }
        .alert("Letterboxd", isPresented: Binding(
            get: { handoff.visibleMovieID == movie.id && handoff.notice?.movieID == movie.id },
            set: { if !$0, handoff.notice?.movieID == movie.id { handoff.notice = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(handoff.notice?.message ?? "")
        }
    }
}

private struct LetterboxdButtons: View {
    let movie: Movie
    @Binding var sheet: LetterboxdSheet?

    var body: some View {
        let url = LetterboxdLinks.filmURL(for: movie)
        Link(destination: url) { Label("Open in Letterboxd", systemImage: "arrow.up.right.square") }
        Button("Add to Letterboxd Watchlist", systemImage: "text.badge.plus") {
            LetterboxdHandoff.shared.send(.watchlist, for: movie)
        }
        Button("Log in Letterboxd…", systemImage: "calendar.badge.plus") { sheet = .log }
        if MinCloudSettings.isSignedIn, movie.tmdbId != nil {
            Button("Compare with connected account", systemImage: "arrow.triangle.2.circlepath") { sheet = .compare }
        }
        ShareLink(item: url) { Label("Share Letterboxd link", systemImage: "square.and.arrow.up") }
        Button("Search Letterboxd…", systemImage: "magnifyingglass") { sheet = .search }
    }
}

extension View {
    func letterboxdQuickActions(movie: Movie) -> some View {
        modifier(LetterboxdQuickActions(movie: movie))
    }
}

private struct LetterboxdQuickActions: ViewModifier {
    let movie: Movie
    @State private var sheet: LetterboxdSheet?

    func body(content: Content) -> some View {
        content
            .contextMenu { LetterboxdButtons(movie: movie, sheet: $sheet) }
            .sheet(item: $sheet) { $0.content(for: movie) }
    }
}

struct LetterboxdLogView: View {
    let movie: Movie
    @State private var log = LetterboxdLog()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section(movie.title) {
                    DatePicker("Date watched", selection: $log.date, in: ...Date.now, displayedComponents: .date)
                    Toggle("Rewatch", isOn: $log.rewatch)
                    Picker("Rating", selection: $log.halfStars) {
                        Text("No rating").tag(0)
                        ForEach(1...10, id: \.self) { halfStars in
                            Text("\(Double(halfStars) / 2, format: .number) ★").tag(halfStars)
                        }
                    }
                    Toggle("Like", isOn: $log.like)
                    TextField("Tags, separated by commas", text: $log.tags)
                    if movie.podcastEpisode != nil {
                        Button("Tag as a podcast rewatch") {
                            log.rewatch = true
                            let tags = log.tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                            if !tags.contains("podcast") { log.tags = (tags + ["podcast"]).joined(separator: ", ") }
                        }
                    }
                }
                Section("Review") {
                    TextField("Optional review", text: $log.review, axis: .vertical)
                        .lineLimit(4...12)
                    Toggle("Contains spoilers", isOn: $log.containsSpoilers)
                        .disabled(log.review.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Section {
                    Button("Continue in Letterboxd") {
                        dismiss()
                        LetterboxdHandoff.shared.send(.log(log), for: movie)
                    }
                } footer: {
                    Text("Confirm the film and entry in Letterboxd. Your review may be public. Without the app, only the film link opens and this draft won’t be sent.")
                }
            }
            .navigationTitle("Letterboxd diary")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

struct LetterboxdSearchView: View {
    let movie: Movie
    @State private var type = LetterboxdAction.Search.review
    @State private var query: String
    @Environment(\.dismiss) private var dismiss

    init(movie: Movie) {
        self.movie = movie
        _query = State(initialValue: movie.title)
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Search in", selection: $type) {
                    ForEach(LetterboxdAction.Search.allCases, id: \.self) { type in
                        Text(type.title).tag(type)
                    }
                }
                .onChange(of: type) { _, type in
                    switch type {
                    case .member: query = ""
                    case .contributor: query = movie.credits?.director ?? ""
                    default: query = movie.title
                    }
                }
                TextField("Search Letterboxd", text: $query)
                if type == .contributor, let credits = movie.credits {
                    ForEach(credits.cast) { member in
                        Button(member.name) { query = member.name }
                    }
                }
            }
            .navigationTitle("Search Letterboxd")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Search") {
                        dismiss()
                        LetterboxdHandoff.shared.send(.search(type, query), for: movie)
                    }
                    .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
#endif
