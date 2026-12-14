import Foundation

public struct Film: Hashable, Sendable {
    public let id: String
    public let title: String
    public let year: Int?
    public let director: String?
    public let tmdb: Int?
    public let imdb: String?

    public init(id: String, title: String, year: Int?, director: String? = nil, tmdb: Int? = nil, imdb: String? = nil) {
        self.id = id
        self.title = title
        self.year = year
        self.director = director
        self.tmdb = tmdb
        self.imdb = imdb
    }
}

private func normalized(_ value: String) -> String {
    value.trimmingCharacters(in: .whitespacesAndNewlines)
        .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
}

public func letterboxdURL(_ text: String) -> URL? {
    guard let url = URL(string: text), url.scheme == "https", url.user == nil, url.password == nil,
          url.port == nil, let host = url.host?.lowercased(),
          ["boxd.it", "letterboxd.com", "www.letterboxd.com"].contains(host) else { return nil }
    return url
}

/// IDs identify a source record, not a catalog movie. Changing a match never creates another viewing.
public struct LetterboxdEntry: Codable, Identifiable, Equatable, Sendable {
    public var kind: String
    public var title: String
    public var year: Int?
    public var uri = ""
    public var filmID = ""
    public var director = ""
    public var movieID: String?
    public var date = ""
    public var rating: Int?
    public var rewatch = false
    public var tags = ""
    public var text = ""
    public var spoiler = false
    public var list = ""
    public var position: Int?
    public var ranked = false
    public var occurrence = 0

    public init(kind: String, title: String, year: Int? = nil) {
        self.kind = kind
        self.title = title
        self.year = year
    }

    public var section: String { list.isEmpty ? kind.capitalized : "List: \(list)" }
    public var matchKey: String {
        if !uri.isEmpty { return uri }
        if !filmID.isEmpty { return filmID }
        return "\(normalized(title)):\(year ?? 0):\(normalized(director))"
    }
    public var id: String {
        let watched = ["diary", "reviews"].contains(kind) ? date : ""
        return [kind, list, matchKey, watched, String(occurrence)].map { "\($0.utf8.count):\($0)" }.joined()
    }
}

public struct LetterboxdPreview: Sendable {
    public var rows: [LetterboxdEntry] = []
    public var warnings: [String] = []
    public var ambiguous: Set<String> = []
    public init() {}

    public mutating func resolve(catalog: [Film], previous: [LetterboxdEntry], linkMatches: [String: String] = [:]) {
        let ids = Set(catalog.map(\.id))
        let byTitle = Dictionary(grouping: catalog) { normalized($0.title) }
        var external: [String: Set<String>] = [:]
        for film in catalog {
            if let tmdb = film.tmdb { external["tmdb-\(tmdb)", default: []].insert(film.id) }
            if let imdb = film.imdb { external["imdb-\(imdb)", default: []].insert(film.id) }
        }
        var known = linkMatches
        for entry in previous {
            if let movieID = entry.movieID { known[entry.matchKey] = movieID }
        }
        ambiguous.removeAll()
        for i in rows.indices {
            let row = rows[i]
            if let id = known[row.matchKey] {
                // Keep explicit corrections even if this device has a smaller catalog.
                rows[i].movieID = !ids.contains(id) && external[id]?.count == 1 ? external[id]?.first : id
            } else if !row.filmID.isEmpty {
                // A conflicting ID must not silently fall back to a similar title.
                let matches = external[row.filmID] ?? []
                if ids.contains(row.filmID) {
                    rows[i].movieID = row.filmID
                } else {
                    rows[i].movieID = matches.count == 1 ? matches.first : nil
                    if matches.count > 1 { ambiguous.insert(row.id) }
                }
            } else {
                let matches = (byTitle[normalized(row.title)] ?? []).filter { film in
                    (row.year == nil || film.year == row.year) &&
                    (row.director.isEmpty || normalized(film.director ?? "") == normalized(row.director))
                }
                rows[i].movieID = matches.count == 1 ? matches[0].id : nil
                if matches.count > 1 { ambiguous.insert(row.id) }
            }
        }
    }

    public mutating func correct(_ row: LetterboxdEntry, to movieID: String) {
        for i in rows.indices where rows[i].matchKey == row.matchKey {
            rows[i].movieID = movieID
            ambiguous.remove(rows[i].id)
        }
    }
}

public struct LetterboxdSnapshot: Codable, Sendable {
    public private(set) var version = 1
    public private(set) var entries: [LetterboxdEntry] = []
    public private(set) var importedAt: Date?
    private var changes: [Change] = []
    private struct Change: Codable, Sendable {
        var previous: LetterboxdEntry?
        var imported: LetterboxdEntry
    }
    public init() {}
    public var canUndo: Bool { !changes.isEmpty }

    public mutating func apply(_ rows: [LetterboxdEntry]) {
        var index = Dictionary(entries.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var batch: [Change] = []
        var seen = Set<String>()
        for row in rows where seen.insert(row.id).inserted {
            if let i = index[row.id] {
                guard entries[i] != row else { continue }
                batch.append(Change(previous: entries[i], imported: row))
                entries[i] = row
            } else {
                index[row.id] = entries.count
                batch.append(Change(previous: nil, imported: row))
                entries.append(row)
            }
        }
        if !batch.isEmpty {
            importedAt = Date()
            changes = batch
        }
    }

    public mutating func correct(_ row: LetterboxdEntry, to movieID: String) {
        for i in entries.indices where entries[i].matchKey == row.matchKey {
            entries[i].movieID = movieID
        }
    }

    /// One confirmed relationship change, never an inference from an incomplete page.
    /// Preserve the undo journal for other movies and protect the edited field from undo.
    public mutating func setRelationship(_ row: LetterboxdEntry, present: Bool) {
        guard let id = row.movieID, ["watchlist", "likes", "ratings", "watched"].contains(row.kind) else { return }
        func matches(_ entry: LetterboxdEntry) -> Bool { entry.movieID == id && entry.kind == row.kind }
        changes.removeAll { matches($0.imported) }
        entries.removeAll(where: matches)
        if present { entries.append(row) }
    }

    public mutating func undo() {
        let batch = Dictionary(changes.map { ($0.imported.id, $0) }, uniquingKeysWith: { first, _ in first })
        entries = entries.compactMap { entry in
            guard let change = batch[entry.id], change.imported == entry else { return entry }
            return change.previous
        }
        changes = []
        importedAt = nil
    }
}
