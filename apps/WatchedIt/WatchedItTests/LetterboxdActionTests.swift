import Foundation
import Testing
@testable import WatchedIt

@MainActor
struct LetterboxdActionTests {
    @Test func prefersVerifiedFilmIDsOverSearch() {
        let imdb = "tt0133093"
        #expect(LetterboxdLinks.filmURL(title: "The Matrix", year: 1999, tmdbID: 603, imdbID: imdb)
            .absoluteString == "https://letterboxd.com/tmdb/603/")
        #expect(LetterboxdLinks.filmURL(title: "The Matrix", year: 1999, tmdbID: 0, imdbID: imdb)
            .absoluteString == "https://letterboxd.com/imdb/tt0133093/")
        let search = LetterboxdLinks.filmURL(title: "Amélie / +? #", year: 2001, tmdbID: nil, imdbID: "tt1/path")
        #expect(search.absoluteString == "https://letterboxd.com/search/Am%C3%A9lie%20%2F%20%2B%3F%20%23%202001/")
    }

    @Test func logUsesLocalDayAndPreservesText() throws {
        let calendar = Calendar(identifier: .gregorian)
        let date = try #require(calendar.date(from: DateComponents(year: 2024, month: 2, day: 29, hour: 23)))
        let review = "C++ & 東京?\n#1 = 100% 🎞"
        let log = LetterboxdLog(date: date, rewatch: true, halfStars: 7, like: true,
                                tags: " film club, , rétrospective ", review: review, containsSpoilers: true)
        let url = try #require(LetterboxdAction.log(log).url(title: "A+B & C", token: UUID()))
        #expect(url.scheme == "letterboxd")
        #expect(url.host == "x-callback-url")
        #expect(url.path == "/log")
        #expect(!url.absoluteString.contains("+"))
        let items = try parameters(url)
        #expect(items["name"] == "A+B & C")
        #expect(items["date"] == "2024-02-29")
        #expect(items["rating"] == "3.5")
        #expect(items["rewatch"] == "true")
        #expect(items["like"] == "true")
        #expect(items["tags"] == "film club,rétrospective")
        #expect(items["review"] == review)
        #expect(items["containsSpoilers"] == "true")
    }

    @Test func noImplicitPersonalFields() throws {
        let log = LetterboxdLog(halfStars: 11, review: " \n", containsSpoilers: true)
        let url = try #require(LetterboxdAction.log(log).url(title: "Film", token: UUID()))
        #expect(Set(try parameters(url).keys) == ["name", "date", "x-success", "x-error", "x-cancel"])
        for stars in 1...10 {
            let action = LetterboxdAction.log(LetterboxdLog(halfStars: stars))
            let ratingURL = try #require(action.url(title: "Film", token: UUID()))
            #expect(try parameters(ratingURL)["rating"] == String(Double(stars) / 2))
        }
    }

    @Test func searchUsesDocumentedTypes() throws {
        for type in LetterboxdAction.Search.allCases {
            let url = try #require(LetterboxdAction.search(type, "A+B").url(title: "Film", token: UUID()))
            let items = try parameters(url)
            #expect(url.path == "/search")
            #expect(items["query"] == "A+B")
            #expect(items["type"] == type.rawValue)
            #expect(items["name"] == nil)
        }
    }

    @Test func callbackIsCorrelatedAndConsumedOnceAcrossLaunches() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let callback = DeepLinkHandler.LetterboxdReturn(defaults: defaults)
        for result in DeepLinkHandler.LetterboxdResult.allCases {
            let token = callback.begin(movieID: "episode-non-tmdb")
            let url = try #require(LetterboxdAction.watchlist.url(title: "Film", token: token))
            #expect(url.path == "/addToWatchlist")
            #expect(!url.absoluteString.contains("episode-non-tmdb"))
            let items = try parameters(url)
            #expect(items["name"] == "Film")
            let returned = try #require(items["x-\(result.rawValue)"].flatMap(URL.init(string:)))
            #expect(callback.consume(result.url(token: UUID())) == nil)
            #expect(callback.consume(URL(string: "movmin://letterboxd/unknown/\(token)")!) == nil)
            let relaunched = DeepLinkHandler.LetterboxdReturn(defaults: defaults)
            let receipt = try #require(relaunched.consume(returned))
            #expect(receipt.movieID == "episode-non-tmdb")
            #expect(receipt.result == result)
            #expect(callback.consume(returned) == nil)
        }
        #expect(DeepLinkHandler.parse(url: URL(string: "movmin://movie?id=603")!) == .movie(tmdbID: 603))
        #expect(DeepLinkHandler.parse(url: URL(string: "movmin://movie/603")!) == .movie(tmdbID: 603))
    }

    @Test func recognizesIDsAndRejectsUnrelatedHosts() {
        #expect(link("https://letterboxd.com/tmdb/603/")?.kind == .tmdb(603))
        #expect(link("https://www.letterboxd.com/imdb/tt0133093")?.kind == .imdb("tt0133093"))
        #expect(link("https://letterboxd.com/film/the-matrix/")?.kind == .film)
        #expect(link("https://boxd.it/AbC")?.kind == .short)
        for path in ["member/", "member/list/movies/", "member/film/movie/"] {
            #expect(link("https://letterboxd.com/\(path)")?.kind == .other)
        }
        for url in ["https://boxd.it.invalid/x", "https://letterboxd.com@other.example/x",
                    "https://user@letterboxd.com/x", "movmin://letterboxd.com/x", "https://boxd.it/"] {
            #expect(link(url) == nil)
        }
    }

    @Test func bookmarksAndMatchesStayLocalAndSeparate() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LetterboxdLinkStore(defaults: defaults)
        let short = try #require(link("https://boxd.it/AbC?ref=share"))
        let same = try #require(link("https://boxd.it/AbC/"))
        let other = try #require(link("https://boxd.it/abc"))
        store.toggleBookmark(short)
        store.match(short, to: "movie-1")
        #expect(store.movieID(for: same) == "movie-1")
        #expect(store.movieID(for: other) == nil)
        let imported = store.matches(for: ["https://boxd.it/AbC", "https://boxd.it/abc", ""])
        #expect(imported == ["https://boxd.it/AbC": "movie-1"])
        store.match(same, to: nil)
        #expect(store.movieID(for: short) == nil)
        #expect(store.bookmarks == [short.original])
        store.toggleBookmark(short)
        #expect(store.bookmarks.isEmpty)
    }

    private func parameters(_ url: URL) throws -> [String: String] {
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private func link(_ string: String) -> LetterboxdLink? {
        URL(string: string).flatMap(LetterboxdLink.init)
    }
}
