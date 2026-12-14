import Foundation

enum DeepLinkHandler {
    enum DeepLink: Equatable {
        case movie(tmdbID: Int)
    }

    static func parse(url: URL) -> DeepLink? {
        guard url.scheme?.lowercased() == "movmin" else { return nil }
        let host = url.host()?.lowercased() ?? ""

        if host == "movie" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            if let idString = items?.first(where: { $0.name.lowercased() == "id" })?.value, let id = Int(idString) {
                return .movie(tmdbID: id)
            }
            if let idString = url.pathComponents.dropFirst().first, let id = Int(idString) {
                return .movie(tmdbID: id)
            }
        }

        return nil
    }

    enum LetterboxdResult: String, CaseIterable {
        case success, cancel, error

        func url(token: UUID) -> URL {
            URL(string: "movmin://letterboxd/\(rawValue)/\(token.uuidString)")!
        }
    }

    /// Only a one-time opaque token travels to Letterboxd. Keep the originating local
    /// ID across cold launches, but never persist the URL, review or other form fields.
    struct LetterboxdReturn {
        private let key = "letterboxd.pendingReturn"
        var defaults: UserDefaults = .standard

        func begin(movieID: String) -> UUID {
            let token = UUID()
            defaults.set(["token": token.uuidString, "movieID": movieID], forKey: key)
            return token
        }

        func consume(_ url: URL) -> (movieID: String, result: LetterboxdResult)? {
            let path = url.pathComponents
            guard url.scheme?.lowercased() == "movmin", url.host?.lowercased() == "letterboxd",
                  path.count == 3, let result = LetterboxdResult(rawValue: path[1]),
                  let pending = defaults.dictionary(forKey: key),
                  pending["token"] as? String == path[2],
                  let movieID = pending["movieID"] as? String else { return nil }
            defaults.removeObject(forKey: key)
            return (movieID, result)
        }
    }
}
