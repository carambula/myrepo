import Foundation
import Testing
#if canImport(SwiftData)
import SwiftData
#endif
@testable import WatchedIt

@MainActor
struct MovLibraryContractTests {
    typealias Item = MinCloudMovLibraryItem

    @Test func nullableFieldsRoundTripWithoutInventingClears() throws {
        for json in [
            #"{"movieId":"tmdb-1","isSaved":false}"#,
            #"{"movieId":"tmdb-1","rating":null,"notes":null}"#,
            #"{"movieId":"tmdb-1","rating":9,"notes":""}"#
        ] {
            let data = Data(json.utf8)
            let decoded = try JSONDecoder().decode(Item.self, from: data)
            let actual = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? NSDictionary
            let expected = try JSONSerialization.jsonObject(with: data) as? NSDictionary
            #expect(actual == expected)
        }
    }

    @Test func explicitFalseAndNullWinWhileOmissionsLeaveLocalValuesAlone() {
        var state = Item(movieId: "tmdb-1", isWatched: true, isSaved: true, isRewatched: true,
                         isListened: true, isOwnedDisc: true, rating: .value(8), notes: .value("mine"))
        state.overlay(Item(movieId: state.movieId, isSaved: false, isListened: false, rating: .value(nil)))
        #expect(state.isSaved == false)
        #expect(state.isListened == false)
        #expect(state.rating == .value(nil))
        #expect(state.isWatched == true)
        #expect(state.isRewatched == true)
        #expect(state.isOwnedDisc == true)
        #expect(state.notes == .value("mine"))
    }

    @Test func offlineEditsSurviveRestartAndAcknowledgementsDoNotDropNewerEdits() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MovLibraryJournal(defaults: defaults, scope: "first")
        let sent = Item(movieId: "tmdb-1", isSaved: false, rating: .value(nil))
        store.enqueue([sent])
        let reopened = MovLibraryJournal(defaults: defaults, scope: "first")
        #expect(reopened.pending["tmdb-1"] == sent)
        #expect(MovLibraryJournal(defaults: defaults, scope: "other").pending.isEmpty)
        reopened.unmatched = [sent.movieId: Item(movieId: sent.movieId, isSaved: true, rating: .value(8))]
        let next = Item(movieId: "tmdb-1", isSaved: true, isOwnedDisc: false)
        reopened.enqueue([next])
        reopened.acknowledge([sent])
        #expect(reopened.pending["tmdb-1"] == next)
        #expect(reopened.unmatched[sent.movieId] == sent)
        reopened.acknowledge([next])
        #expect(reopened.pending.isEmpty)
        #expect(reopened.unmatched[sent.movieId]?.isSaved == true)
        #expect(reopened.unmatched[sent.movieId]?.rating == .value(nil))
    }

    #if canImport(SwiftData)
    @Test func pullProtectsOfflineEditsAndReconcilesAfterCatalogArrivalWithoutEcho() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MovLibraryJournal(defaults: defaults, scope: "account")
        let container = try ModelContainer(for: MovieData.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = container.mainContext
        let db = LocalDatabaseManager(modelContext: context)
        let movie = MovieData(id: "tmdb-1", title: "First")
        context.insert(movie)
        let user = UserMovieData(movie: movie, isSaved: true, isListened: true, userRating: 9, userNotes: "keep")
        context.insert(user)
        movie.userData = user
        try context.save()
        let seeds = try db.applyMinCloudLibrary([], journal: store)
        #expect(seeds[movie.id]?.rating == .value(9))
        #expect(seeds[movie.id]?.isWatched == nil)
        let edit = Item(movieId: movie.id, isSaved: true)
        store.enqueue([edit])
        let remote = [
            Item(movieId: movie.id, isSaved: false, isListened: false, rating: .value(nil)),
            Item(movieId: "tmdb-2", rating: .value(7))
        ]
        let outgoing = try db.applyMinCloudLibrary(remote, journal: store)
        #expect(outgoing.isEmpty)
        #expect(user.isSaved && !user.isListened)
        #expect(user.userRating == nil && user.userNotes == "keep")
        #expect(store.unmatched["tmdb-2"] == remote[1])
        #expect(store.pending == [movie.id: edit])
        context.insert(MovieData(id: "tmdb-2", title: "Second"))
        try context.save()
        let replay = try db.applyMinCloudLibrary([remote[0]], journal: store)
        #expect(replay.isEmpty && store.unmatched.isEmpty)
        let export = db.letterboxdExportState()
        #expect(export.count == 1)
        #expect(export["tmdb-2"]?.watched == false)
        #expect(export["tmdb-2"]?.rating == 7)
        let version = db.movieStatusVersion
        _ = try db.applyMinCloudLibrary(remote, journal: store)
        #expect(db.movieStatusVersion == version)
    }
    #endif
}
