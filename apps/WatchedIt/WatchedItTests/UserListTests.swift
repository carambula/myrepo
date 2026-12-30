import Foundation
import SwiftData
import Testing
@testable import WatchedIt

/// User lists against a real store.
@MainActor
struct UserListTests {
    private let container: ModelContainer
    private let database: LocalDatabaseManager
    private var context: ModelContext { container.mainContext }

    init() throws {
        container = try ModelContainer(
            for: MovieData.self, MovieState.self, DataSource.self, MovieDataSource.self, UserMovieData.self, SourceContent.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        database = LocalDatabaseManager(modelContext: container.mainContext)
    }

    @discardableResult
    private func addFilm(_ tmdbID: Int, _ title: String) -> MovieData {
        let film = MovieData(id: "tmdb-\(tmdbID)", title: title, year: 2026, tmdbId: tmdbID, posterPath: "/\(tmdbID).jpg")
        context.insert(film)
        return film
    }

    private func films() throws -> [MovieData] { try context.fetch(FetchDescriptor<MovieData>()) }

    private func item(_ id: UUID, _ title: String, tmdb: Int?, position: Double, picker: String? = nil) -> MinCloudMovListEntry {
        MinCloudMovListEntry(
            id: id.uuidString.lowercased(), movieId: tmdb.map { "tmdb-\($0)" }, tmdbId: tmdb, title: title, year: 2026,
            posterPath: tmdb == nil ? nil : "/p.jpg", position: position, picker: picker
        )
    }

    private func pull(_ id: UUID, revision: Int, _ entries: [MinCloudMovListEntry]) {
        let list = MinCloudMovList(
            id: id.uuidString.lowercased(), title: "Underseen", isRanked: true, seriesId: "underseen", editionLabel: "2026",
            createdBy: "agent", revision: revision, entryCount: entries.count
        )
        var index = FilmIndex(context: context)
        database.apply(MinCloudMovListDetail(list: list, entries: entries), account: "me", films: &index)
        database.finishListChange()
    }

    @Test func oldLinksMoveToListEntriesOnce() throws {
        let list = DataSource(identifier: UUID().uuidString, name: "Old", type: "local")
        let podcast = DataSource(identifier: "rewatchables", name: "The Rewatchables", type: "podcast")
        let heat = addFilm(949, "Heat")
        [list, podcast].forEach(context.insert)
        context.insert(MovieDataSource(movie: heat, dataSource: list, lastUpdated: .distantPast))
        context.insert(MovieDataSource(movie: addFilm(1, "NAZA"), dataSource: list))
        context.insert(MovieDataSource(movie: heat, dataSource: podcast))
        try context.save()

        for _ in 1...2 {
            try database.tidyUserLists()
            #expect(list.listEntries.map { $0.movie?.title } == ["Heat", "NAZA"])
            #expect(Set(list.listEntries.compactMap(\.entryId)).count == 2)
        }
        let links = try context.fetch(FetchDescriptor<MovieDataSource>())
        #expect(links.map { $0.dataSource?.identifier } == ["rewatchables"])
    }

    @Test func aPullKeepsUnmatchedTitlesAndAddsMissingFilms() throws {
        addFilm(949, "Heat")
        let (id, heat, naza, lost) = (UUID(), UUID(), UUID(), UUID())
        pull(id, revision: 1, [
            item(heat, "Heat", tmdb: 949, position: 1, picker: "Sean"), item(naza, "NAZA", tmdb: 1, position: 2),
            item(lost, "Queen at Sea", tmdb: nil, position: 3)
        ])
        let list = try #require(database.userList(id.uuidString))
        #expect(list.listEntries.map { $0.movie?.title } == ["Heat", "NAZA", nil])
        #expect(list.listEntries.last?.itemTitle == "Queen at Sea")
        #expect(list.isLocalList && list.accountKey == "me" && list.revision == 1)
        #expect(try films().filter(\.isListOnly).map(\.title) == ["NAZA"])

        // The same list again, one film identified, one removed: no second list and no second film.
        pull(id, revision: 2, [item(lost, "Queen at Sea", tmdb: 10, position: 1), item(heat, "Heat", tmdb: 949, position: 2)])
        #expect(database.userLists().count == 1)
        #expect(list.listEntries.map { $0.movie?.title } == ["Queen at Sea", "Heat"])
        #expect(try context.fetch(FetchDescriptor<SourceContent>()).count == 2)

        // The film no list holds any more goes at the next launch.
        try database.tidyUserLists()
        #expect(try films().map(\.title).sorted() == ["Heat", "Queen at Sea"])
    }

    @Test func catalogSyncLeavesUserListsAlone() throws {
        let (id, naza, other) = (UUID(), UUID(), UUID())
        pull(id, revision: 1, [item(naza, "NAZA", tmdb: 1, position: 1), item(other, "No Poster", tmdb: 2, position: 2)])
        try films().first { $0.tmdbId == 2 }?.posterPath = nil
        let json = """
        {"revision":5,"generatedAt":null,"sources":[{"identifier":"core","name":"Core","type":"list"}],
         "movies":[{"id":"tmdb-1","tmdbId":1,"title":"NAZA","posterPath":"/p.jpg","sources":[{"identifier":"core","rank":7}]}]}
        """
        let catalog = try JSONDecoder().decode(MinCloudMovieCatalog.self, from: Data(json.utf8))
        MinCloudCatalogSync.shared.apply(catalog, modelContext: context, reconcile: true)

        let list = try #require(database.userList(id.uuidString))
        #expect(list.listEntries.map { $0.movie?.title } == ["NAZA", "No Poster"])
        #expect(list.listEntries.first?.rank == nil)
        #expect(try films().filter(\.isListOnly).map(\.tmdbId) == [2])
    }

    @Test func mergingDuplicateFilmsKeepsEveryEntry() throws {
        let list = DataSource(identifier: UUID().uuidString, name: "Picks", type: "local")
        context.insert(list)
        let (kept, duplicate) = (addFilm(949, "Heat"), MovieData(id: "episode-9", title: "Heat", tmdbId: 949))
        context.insert(duplicate)
        for (film, picker) in [(kept, "Sean"), (duplicate, "Sean"), (duplicate, "Amanda")] {
            let entry = SourceContent(movie: film, source: list)
            entry.picker = picker
            context.insert(entry)
        }
        try context.save()
        database.moveListEntries(from: duplicate, to: kept, modelContext: context)
        context.delete(duplicate)
        try context.save()
        #expect(Set(list.listEntries.compactMap(\.picker)) == ["Sean", "Amanda"])
        #expect(list.listEntries.allSatisfy { $0.movie?.id == "tmdb-949" })
        #expect(list.listEntries.count == 2)
    }

    @Test func editsApplyAtOnceAndStayOnTheDeviceWhenSignedOut() throws {
        try #require(MinCloudListSync.shared.account == nil)
        addFilm(949, "Heat")
        addFilm(1, "NAZA")
        try context.save()
        #expect(database.createUserList(name: "   ", isRanked: false) == nil)
        let list = try #require(database.createUserList(name: " Best ", isRanked: true, adding: "tmdb-949"))
        #expect(list.name == "Best" && list.accountKey == nil)
        database.toggleMovie("tmdb-1", in: list)
        #expect(list.listEntries.map { $0.movie?.title } == ["Heat", "NAZA"])
        database.reorderEntries(list.listEntries.reversed(), in: list)
        #expect(list.listEntries.map { $0.movie?.title } == ["NAZA", "Heat"])
        database.toggleMovie("tmdb-949", in: list)
        #expect(list.listEntries.map { $0.movie?.title } == ["NAZA"])
        database.deleteUserList(list)
        #expect(database.userLists().isEmpty)
        #expect(try films().count == 2)
        #expect(try context.fetch(FetchDescriptor<SourceContent>()).isEmpty)
    }

    @Test func signingOutRemovesAccountListsAndKeepsDeviceLists() throws {
        pull(UUID(), revision: 1, [])
        database.createUserList(name: "Mine", isRanked: false)
        database.removeAccountLists(except: "me")
        #expect(database.userLists().count == 2)
        database.removeAccountLists(except: nil)
        #expect(database.userLists().map(\.name) == ["Mine"])
    }

    /// The bundled store was written before user lists had fields of their own, as every installed one was.
    private func copyOfOldStore() throws -> URL {
        let bundled = try #require(Bundle.main.url(forResource: "bootstrap_database", withExtension: "store"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = folder.appendingPathComponent("old.store")
        try FileManager.default.copyItem(at: bundled, to: store)
        return store
    }

    private let appSchema = Schema([
        MovieModel.self, MovieData.self, MovieState.self, DataSource.self, MovieDataSource.self, UserMovieData.self,
        SourceContent.self, BootstrapVersion.self
    ])

    /// Startup replaces a store it cannot read, so failing here would cost people their library.
    @Test func startupCanReadAStoreFromBeforeTheseFields() throws {
        let contents = try AppDataBootstrapper.storeContents(at: copyOfOldStore(), schema: appSchema)
        #expect(contents.movies > 1000)
    }

    @Test func TEMPORARY_readOnlyProbeOfAnOldStore() throws {
        let configuration = ModelConfiguration(url: try copyOfOldStore(), allowsSave: false, cloudKitDatabase: .none)
        let container = try ModelContainer(for: appSchema, configurations: [configuration])
        #expect(try container.mainContext.fetch(FetchDescriptor<MovieData>()).count > 1000)
    }

    @Test func aStoreFromBeforeTheseFieldsStillWorks() throws {
        let configuration = ModelConfiguration(schema: appSchema, url: try copyOfOldStore(), cloudKitDatabase: .none)
        let upgraded = try ModelContainer(for: appSchema, configurations: [configuration])
        let old = upgraded.mainContext
        #expect(try old.fetchCount(FetchDescriptor<MovieData>(predicate: #Predicate { $0.isListOnly })) == 0)
        let source = try #require(old.fetch(FetchDescriptor<DataSource>()).first)
        #expect(source.accountKey == nil && source.revision == 0)

        let upgradedDatabase = LocalDatabaseManager(modelContext: old)
        let film = try #require(old.fetch(FetchDescriptor<MovieData>()).first)
        let list = try #require(upgradedDatabase.createUserList(name: "After the upgrade", isRanked: false, adding: film.id))
        #expect(list.listEntries.count == 1)
    }

    @Test func aUserListFiltersByPickerAndKeepsItsOrder() {
        func film(_ id: String) -> Movie { MovieData(id: id, title: id).toMovie() }
        func at(_ position: Double, _ picker: String) -> MovListPlacement {
            MovListPlacement(position: position, rank: nil, picker: picker, category: nil)
        }
        var filters = MovieSearchFilters()
        filters.selectedListIdentifier = "L"
        filters.sortOption = .ranking
        func results() -> [String] {
            MovieSearchEngine.filterMovies(
                movies: ["a", "b", "c", "d"].map(film), query: "", filters: filters, movieSearchIndex: [:],
                sourceCache: ["a": ["L"], "b": ["L"], "c": ["L"]], restrictedMovieIDs: nil,
                userListPlacements: ["L": ["a": [at(3, "Sean")], "b": [at(1, "Sean"), at(5, "Amanda")], "c": [at(2, "Amanda")]]]
            ).map(\.id)
        }
        #expect(results() == ["b", "c", "a"])
        filters.selectedPicker = "Amanda"
        #expect(results() == ["c", "b"])
        filters.selectedListIdentifier = nil
        #expect(filters.selectedPicker == nil)
    }

    @Test func editionsOfASeriesShareOneRow() {
        func row(_ name: String) -> CollectionSection {
            CollectionSection(
                id: name, title: name, subtitle: nil, sourceIdentifier: name, isRankedList: true, movies: [],
                headerSearchMovieIDs: nil, group: .mine
            )
        }
        let rows = CollectionSection.collapsingSeries([
            (row("Best"), nil, nil), (row("Under 2024"), "under", "2024"), (row("Alone"), "solo", "2026"), (row("Under 2026"), "under", "2026")
        ])
        #expect(rows.map(\.title) == ["Best", "Under 2026", "Alone"])
        #expect(rows[1].editions.map(\.label) == ["2026", "2024"])
        #expect(rows[2].editions.isEmpty)
    }
}
