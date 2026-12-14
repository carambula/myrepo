#if os(iOS)
import Foundation
import Observation
import SwiftData
import SwiftUI
import UIKit

@MainActor
@Observable
final class LetterboxdHandoff {
    static let shared = LetterboxdHandoff()

    enum Destination {
        case incoming(LetterboxdLink)
        case shortcut(String, LetterboxdShortcutAction)
        case returned(String, DeepLinkHandler.LetterboxdResult)
    }

    struct Request: Identifiable {
        let id = UUID()
        let destination: Destination
    }

    var request: Request?
    var visibleMovieID: String?
    var notice: (movieID: String, message: String)?
    private let callback = DeepLinkHandler.LetterboxdReturn()

    func receive(_ url: URL) -> Bool {
        if let (movieID, result) = callback.consume(url) {
            request = Request(destination: .returned(movieID, result))
        } else if let link = LetterboxdLink(url) {
            request = Request(destination: .incoming(link))
        } else {
            return false
        }
        return true
    }

    func send(_ action: LetterboxdAction, for movie: Movie) {
        let token = callback.begin(movieID: movie.id)
        let fallback: URL
        if case .search(_, let query) = action {
            fallback = LetterboxdLinks.searchURL(query)
        } else {
            fallback = LetterboxdLinks.filmURL(for: movie)
        }
        Task {
            if let url = action.url(title: movie.title, token: token),
               UIApplication.shared.canOpenURL(url), await UIApplication.shared.open(url) {
                // Launch is not confirmation. Only a matching callback reports a result.
                return
            }
            _ = callback.consume(DeepLinkHandler.LetterboxdResult.error.url(token: token))
            await UIApplication.shared.open(fallback)
        }
    }
}

/// A shortcut can arrive before the first catalog load, or while a search/detail
/// sheet is up. Present above that sheet without discarding its navigation state.
struct LetterboxdAppHandler: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var context
    private let handoff = LetterboxdHandoff.shared

    func body(content: Content) -> some View {
        content.task(id: scenePhase == .active ? handoff.request?.id : nil) {
            guard scenePhase == .active, let request = handoff.request else { return }
            let database = LocalDatabaseManager.shared
            await database.awaitStartupCatalogLoad()
            guard !Task.isCancelled, handoff.request?.id == request.id else { return }
            handoff.request = nil
            switch request.destination {
            case .incoming(let link):
                if link.kind != .other, let movie = link.resolve() {
                    showDetail(movie)
                } else {
                    present(NavigationStack { LetterboxdBookmarksView(initialLink: link) })
                }
            case .shortcut(let id, let action):
                guard let movie = database.movies.first(where: { $0.id == id }) else {
                    showUnavailable()
                    return
                }
                switch action {
                case .open: await UIApplication.shared.open(LetterboxdLinks.filmURL(for: movie))
                case .watchlist: handoff.send(.watchlist, for: movie)
                case .log: present(LetterboxdLogView(movie: movie))
                case .search: present(LetterboxdSearchView(movie: movie))
                }
            case .returned(let id, let result):
                guard let movie = database.movies.first(where: { $0.id == id }) else {
                    showUnavailable()
                    return
                }
                let message = switch result {
                case .success: "Letterboxd reported success."
                case .cancel: "Canceled in Letterboxd."
                case .error: "Letterboxd couldn’t complete this action."
                }
                handoff.notice = (id, message)
                showDetail(movie)
            }
        }
    }

    private func showDetail(_ movie: Movie) {
        guard handoff.visibleMovieID != movie.id else { return }
        present(MovieDetailView(movie: movie).presentationDragIndicator(.visible))
    }

    private func showUnavailable() {
        present(ContentUnavailableView("Movie no longer in the catalog", systemImage: "film"))
    }

    private func present<Sheet: View>(_ sheet: Sheet) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
        guard var presenter = scene?.keyWindow?.rootViewController else { return }
        while let next = presenter.presentedViewController { presenter = next }
        presenter.present(UIHostingController(rootView: sheet.modelContainer(context.container)
            .environmentObject(ThemeManager.shared)), animated: true)
    }
}
#endif
