#if os(iOS)
import AppIntents
import Foundation

enum LetterboxdShortcutAction: String, AppEnum {
    case open, watchlist, log, search

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Letterboxd action")
    static var caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .open: "Open film",
        .watchlist: "Add to watchlist",
        .log: "Prepare diary entry",
        .search: "Search Letterboxd"
    ]
}

struct LetterboxdMovieIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Movie in Letterboxd"
    static var description = IntentDescription("Open a film, search, or start a watchlist or diary action. Confirm changes in Letterboxd.")
    static var openAppWhenRun = true

    @Parameter(title: "Movie") var movie: MovieLibraryEntity
    @Parameter(title: "Action", default: .open) var action: LetterboxdShortcutAction

    static var parameterSummary: some ParameterSummary {
        Summary("\(\.$action) for \(\.$movie)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        LetterboxdHandoff.shared.request = .init(destination: .shortcut(movie.id, action))
        return .result()
    }
}

struct GetLetterboxdFilmLinkIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Letterboxd Film Link"
    static var description = IntentDescription("Pass the film URL to Share, Copy to Clipboard or another shortcut action.")
    static var openAppWhenRun = true

    @Parameter(title: "Movie") var movie: MovieLibraryEntity

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<URL> {
        let database = LocalDatabaseManager.shared
        await database.awaitStartupCatalogLoad()
        guard let film = database.movies.first(where: { $0.id == movie.id }) else {
            throw $movie.needsValueError("Choose a movie in the catalog.")
        }
        return .result(value: LetterboxdLinks.filmURL(for: film))
    }
}

struct ReceiveLetterboxdLinkIntent: AppIntent {
    static var title: LocalizedStringResource = "Receive Letterboxd Link"
    static var description = IntentDescription("Pass URL input from the Share Sheet to match a film or bookmark a Letterboxd link on this device.")
    static var openAppWhenRun = true

    @Parameter(title: "Letterboxd URL") var url: URL

    static var parameterSummary: some ParameterSummary {
        Summary("Receive \(\.$url) in mov min")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let link = LetterboxdLink(url) else {
            throw $url.needsValueError("Choose a letterboxd.com or boxd.it link.")
        }
        LetterboxdHandoff.shared.request = .init(destination: .incoming(link))
        return .result()
    }
}
#endif
