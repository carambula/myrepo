import Foundation
import SwiftData
import LetterboxdKit

extension LocalDatabaseManager {
    /// The display model doesn't carry IMDb IDs. Read just the catalog identifiers in one batch.
    func letterboxdIMDbIDs() -> [String: String] {
        guard !catalogNeedsRestartDueToCorruption, let modelContext else { return [:] }
        var descriptor = FetchDescriptor<MovieData>(predicate: #Predicate { $0.imdbId != nil })
        descriptor.propertiesToFetch = [\.id, \.imdbId]
        guard let records = try? modelContext.fetch(descriptor) else { return [:] }
        var identifiers: [String: String] = [:]
        for movie in records {
            if let id = movie.imdbId, LetterboxdLinks.validIMDbID(id) { identifiers[movie.id] = id }
        }
        return identifiers
    }
}

extension LetterboxdLibrary {
    func preview(_ input: LetterboxdPreview) -> LetterboxdPreview {
        let db = LocalDatabaseManager.shared
        let imdb = input.rows.contains { $0.filmID.hasPrefix("imdb-") } ? db.letterboxdIMDbIDs() : [:]
        let catalog = db.movies.map {
            Film(id: $0.id, title: $0.title, year: $0.year, director: $0.credits?.director,
                 tmdb: $0.tmdbId, imdb: imdb[$0.id])
        }
        let links = LetterboxdLinkStore().matches(for: Set(input.rows.map(\.uri)))
        var result = input
        result.resolve(catalog: catalog, previous: entries, linkMatches: links)
        return result
    }
}
