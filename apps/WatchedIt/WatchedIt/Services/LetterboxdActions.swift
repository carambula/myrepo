import Foundation

struct LetterboxdLog {
    var date = Date()
    var rewatch = false
    var halfStars = 0
    var like = false
    var tags = ""
    var review = ""
    var containsSpoilers = false

    var parameters: [URLQueryItem] {
        // Preserve the selected local day, even when the UTC date is different.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        var items = [URLQueryItem(name: "date", value: formatter.string(from: date))]
        if rewatch { items.append(.init(name: "rewatch", value: "true")) }
        if (1...10).contains(halfStars) {
            items.append(.init(name: "rating", value: String(Double(halfStars) / 2)))
        }
        if like { items.append(.init(name: "like", value: "true")) }
        let tags = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: ",")
        if !tags.isEmpty { items.append(.init(name: "tags", value: tags)) }
        if !review.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(.init(name: "review", value: review))
            if containsSpoilers { items.append(.init(name: "containsSpoilers", value: "true")) }
        }
        return items
    }
}

enum LetterboxdAction {
    enum Search: String, CaseIterable {
        case film, review, list, contributor, member

        var title: String {
            switch self {
            case .film: "Films"
            case .review: "Reviews"
            case .list: "Lists"
            case .contributor: "Cast & crew"
            case .member: "Members"
            }
        }
    }

    case watchlist
    case log(LetterboxdLog)
    case search(Search, String)

    func url(title: String, token: UUID) -> URL? {
        var components = URLComponents()
        components.scheme = "letterboxd"
        components.host = "x-callback-url"
        var items = [URLQueryItem(name: "name", value: title)]
        switch self {
        case .watchlist:
            components.path = "/addToWatchlist"
        case .log(let log):
            components.path = "/log"
            items += log.parameters
        case .search(let type, let query):
            components.path = "/search"
            items = [.init(name: "query", value: query), .init(name: "type", value: type.rawValue)]
        }
        for result in DeepLinkHandler.LetterboxdResult.allCases {
            items.append(.init(name: "x-\(result.rawValue)", value: result.url(token: token).absoluteString))
        }
        components.queryItems = items
        // A literal '+' in a title or review must survive form-style query decoding.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }
}

struct LetterboxdLink: Hashable {
    enum Kind: Hashable {
        case tmdb(Int), imdb(String), film, short, other
    }

    let original: URL
    let canonical: URL
    let kind: Kind

    init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host?.lowercased(), ["letterboxd.com", "www.letterboxd.com", "boxd.it"].contains(host),
              url.user == nil, url.password == nil, url.port == nil,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = url.pathComponents.dropFirst().map { $0 }
        guard !path.isEmpty else { return nil }
        original = url
        components.scheme = "https"
        components.host = host == "boxd.it" ? host : "letterboxd.com"
        components.query = nil
        components.fragment = nil
        if !components.path.hasSuffix("/") { components.path += "/" }
        guard let canonical = components.url else { return nil }
        self.canonical = canonical
        if host == "boxd.it" {
            kind = .short
        } else if path.count == 2, path[0] == "tmdb", let id = Int(path[1]), id > 0 {
            kind = .tmdb(id)
        } else if path.count == 2, path[0] == "imdb", LetterboxdLinks.validIMDbID(path[1]) {
            kind = .imdb(path[1])
        } else if path.count == 2, path[0] == "film" {
            kind = .film
        } else {
            // Includes member profiles, lists and member/film/slug reviews.
            kind = .other
        }
    }
}

/// Explicit local bookmarks and manual matches only. Never fetch the linked page.
struct LetterboxdLinkStore {
    var defaults: UserDefaults = .standard
    private let bookmarksKey = "letterboxd.bookmarks"
    private let matchesKey = "letterboxd.linkMatches"

    var bookmarks: [URL] {
        (defaults.stringArray(forKey: bookmarksKey) ?? []).compactMap { string in
            URL(string: string).flatMap(LetterboxdLink.init)?.original
        }
    }

    func toggleBookmark(_ link: LetterboxdLink) {
        var urls = bookmarks
        if let index = urls.firstIndex(of: link.original) {
            urls.remove(at: index)
        } else {
            urls.insert(link.original, at: 0)
        }
        defaults.set(urls.map(\.absoluteString), forKey: bookmarksKey)
    }

    func match(_ link: LetterboxdLink, to movieID: String?) {
        var matches = defaults.dictionary(forKey: matchesKey) as? [String: String] ?? [:]
        matches[link.canonical.absoluteString] = movieID
        defaults.set(matches, forKey: matchesKey)
    }

    func movieID(for link: LetterboxdLink) -> String? {
        defaults.dictionary(forKey: matchesKey)?[link.canonical.absoluteString] as? String
    }

    /// Look up an entire transfer with one read of the user's canonical URL mappings.
    func matches(for uris: Set<String>) -> [String: String] {
        guard let saved = defaults.dictionary(forKey: matchesKey), !saved.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for uri in uris where !uri.isEmpty {
            guard let url = URL(string: uri), let link = LetterboxdLink(url) else { continue }
            result[uri] = saved[link.canonical.absoluteString] as? String
        }
        return result
    }
}
