import Foundation
#if canImport(SwiftData)
import SwiftData
#endif

/// Shared by the iPhone actions and the Apple TV QR code. Never guess a film slug.
public enum LetterboxdLinks {
    static func filmURL(title: String, year: Int?, tmdbID: Int?, imdbID: String?) -> URL {
        if let tmdbID, tmdbID > 0 {
            return URL(string: "https://letterboxd.com/tmdb/\(tmdbID)/")!
        }
        if let imdbID, validIMDbID(imdbID) {
            return URL(string: "https://letterboxd.com/imdb/\(imdbID)/")!
        }
        return searchURL(title + (year.map { " \($0)" } ?? ""))
    }

    static func validIMDbID(_ id: String) -> Bool {
        id.hasPrefix("tt") && id.count >= 9 && id.dropFirst(2).allSatisfy { $0.isASCII && $0.isNumber }
    }

    static func searchURL(_ query: String) -> URL {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return URL(string: "https://letterboxd.com/search/\(encoded)/")!
    }

    #if canImport(SwiftData)
    @MainActor
    public static func filmURL(for movie: Movie) -> URL {
        let id = movie.id
        let tmdbID = movie.tmdbId ?? (id.hasPrefix("tmdb-") ? Int(id.dropFirst(5)) : nil)
        var imdbID: String?
        if (tmdbID ?? 0) <= 0 {
            if id.hasPrefix("imdb-") { imdbID = String(id.dropFirst(5)) }
            // MovieData holds the IMDb identifier even when the display model has an episode ID.
            if imdbID == nil, !LocalDatabaseManager.shared.catalogNeedsRestartDueToCorruption,
               let context = LocalDatabaseManager.shared.modelContext {
                var descriptor = FetchDescriptor<MovieData>(predicate: #Predicate { $0.id == id })
                descriptor.fetchLimit = 1
                imdbID = try? context.fetch(descriptor).first?.imdbId
            }
        }
        return filmURL(title: movie.title, year: movie.year, tmdbID: tmdbID, imdbID: imdbID)
    }
    #endif
}
