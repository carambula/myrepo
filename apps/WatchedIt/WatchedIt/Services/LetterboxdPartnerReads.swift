import Foundation
import LetterboxdKit

enum PartnerResource: String, CaseIterable {
    case profile, watchlist, watched, ratings, likes, diary, reviews, lists, listEntries

    var title: String {
        switch self {
        case .profile: "Profile and favorites"
        case .listEntries: "List entries"
        default: rawValue.capitalized
        }
    }
}

struct PartnerPage<Item: Decodable>: Decodable {
    let items: [Item]
    let next: String?
}

struct PartnerFilm: Decodable, Identifiable {
    let id, name: String
    let releaseYear: Int?

    var label: String {
        [name.isEmpty ? id : name, releaseYear.map(String.init)].compactMap { $0 }.joined(separator: "   ")
    }
}

struct PartnerRelationship: Decodable {
    let filmId, version: String
    let watched, inWatchlist, liked: Bool
    let rating: Int?

    var details: String {
        [watched ? "Watched" : "Unwatched", inWatchlist ? "On watchlist" : "Off watchlist",
         liked ? "Liked" : "Not liked", rating.map(partnerStars) ?? "Unrated"].joined(separator: "   ")
    }
}

func partnerStars(_ halfStars: Int) -> String {
    halfStars.isMultiple(of: 2) ? "\(halfStars / 2) ★" : "\(halfStars / 2)½ ★"
}

/// A projection of a member-owned item. Reviews are links, never scraped or copied text.
struct PartnerItem: Decodable, Identifiable {
    struct Diary: Decodable {
        let diaryDate: String
        let rewatch: Bool
    }

    let id: String
    let name, username, version: String?
    let favorites: [PartnerFilm]?
    let film: PartnerFilm?
    let releaseYear, rating: Int?
    let diaryDetails: Diary?
    let reviewUrl, privacyPolicy: String?
    let tags: [String]?
    let ranked, published, containsSpoilers: Bool?
    let filmCount, rank: Int?
    let sharePolicy, notes: String?

    var movie: PartnerFilm? {
        film ?? name.map { PartnerFilm(id: id, name: $0, releaseYear: releaseYear) }
    }

    func entries(for resource: PartnerResource, list: PartnerItem?, offset: Int) -> [LetterboxdEntry] {
        if resource == .lists { return [] }
        let films = resource == .profile ? favorites ?? [] : [movie].compactMap { $0 }
        return films.enumerated().compactMap { index, film in
            guard !film.name.isEmpty else { return nil }
            let kind = resource == .profile ? "favorites" : list != nil ? "list" : resource.rawValue
            var entry = LetterboxdEntry(kind: kind, title: film.name, year: film.releaseYear)
            // LIDs aren't catalog IDs. Keep the short link as source identity so title/year
            // matching remains available and two same-day diary records stay distinct.
            let lid = resource == .diary || resource == .reviews ? id : film.id
            entry.uri = "https://boxd.it/\(lid)"
            entry.rating = rating
            entry.date = diaryDetails?.diaryDate ?? ""
            entry.rewatch = diaryDetails?.rewatch ?? false
            entry.tags = tags?.joined(separator: ", ") ?? ""
            if resource == .profile { entry.position = index + 1 }
            if let list {
                entry.list = list.name ?? list.id
                entry.position = rank ?? offset + 1
                entry.ranked = list.ranked == true
                entry.spoiler = containsSpoilers == true
                entry.text = entry.spoiler ? "" : notes ?? ""
            }
            return entry
        }
    }
}

extension LetterboxdPartnerClient {
    func relationship(filmID: String) async throws -> PartnerRelationship {
        let page: PartnerPage<PartnerRelationship> = try await request("read/relationship", query: ["filmId": filmID])
        guard let item = page.items.first, item.filmId == filmID else { throw PartnerError.invalidResponse }
        return item
    }
}
