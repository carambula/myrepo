import Foundation
import SwiftData

extension SourceContent {
    /// What makes a link unique. A catalog source holds a film once; a user list can hold it once
    /// for each picker and category.
    func associationKey(movieId: String, sourceId: String) -> String {
        guard source?.isLocalList == true else { return "\(movieId)|\(sourceId)" }
        return "\(movieId)|\(sourceId)|\(picker ?? "")|\(category ?? "")"
    }

    var placementEntry: MovListPlacement.Entry {
        MovListPlacement.Entry(movieID: movie?.id, position: position, rank: rank, picker: picker, category: category)
    }
}

extension MovieData {
    var isInUserList: Bool {
        sourceContents?.contains { $0.source?.isLocalList == true } == true
            || dataSources?.contains { $0.dataSource?.isLocalList == true } == true
    }
}

extension DataSource {
    var listEntries: [SourceContent] {
        (sourceContents ?? []).sorted { $0.position < $1.position }
    }
}

/// Every change to a user list goes through here, so the store and the queue of edits for Min Cloud
/// cannot disagree. Functions named `apply` and `remove…FromDevice` follow Min Cloud and queue nothing.
extension LocalDatabaseManager {
    // MARK: Reading

    func userLists() -> [DataSource] {
        let lists = FetchDescriptor<DataSource>(
            predicate: #Predicate { $0.type == "local" }, sortBy: [SortDescriptor(\.name)]
        )
        return (try? modelContext?.fetch(lists)) ?? []
    }

    func userList(_ identifier: String) -> DataSource? {
        let list = FetchDescriptor<DataSource>(predicate: #Predicate { $0.identifier == identifier && $0.type == "local" })
        return (try? modelContext?.fetch(list))?.first
    }

    /// Lists made while signed out, which can still be moved to the account.
    func deviceOnlyLists() -> [DataSource] {
        userLists().filter { $0.accountKey == nil }
    }

    private func movie(_ identifier: String) -> MovieData? {
        let movie = FetchDescriptor<MovieData>(predicate: #Predicate { $0.id == identifier })
        return (try? modelContext?.fetch(movie))?.first
    }

    // MARK: Edits by the person

    @discardableResult
    func createUserList(name: String, isRanked: Bool, adding movieID: String? = nil) -> DataSource? {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let modelContext, !title.isEmpty else { return nil }
        let list = DataSource(identifier: UUID().uuidString, name: title, type: "local", isRankedList: isRanked)
        list.accountKey = MinCloudListSync.shared.account
        list.createdBy = "user"
        modelContext.insert(list)
        if let movieID, let movie = movie(movieID) { insertEntry(for: movie, in: list, at: 1) }
        ListPreferences.showNewList(list.identifier)
        finishListChange()
        queue(.create(draft(of: list)), for: list)
        return list
    }

    func updateUserList(_ list: DataSource, name: String, isRanked: Bool) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let patch = MovListPatch(
            title: title.isEmpty || title == list.name ? nil : title,
            isRanked: isRanked == list.isRankedList ? nil : isRanked
        )
        guard patch != MovListPatch() else { return }
        list.name = patch.title ?? list.name
        list.isRankedList = isRanked
        list.lastUpdated = Date()
        finishListChange()
        queue(.update(patch), for: list)
    }

    func deleteUserList(_ list: DataSource) {
        let identifier = list.identifier
        let account = list.accountKey
        removeListFromDevice(list)
        ListPreferences.forget(identifier)
        finishListChange()
        if let account { MinCloudListSync.shared.record(.delete, listID: identifier, account: account) }
    }

    /// Adds the film, or takes it out of the list entirely if it is there.
    func toggleMovie(_ movieID: String, in list: DataSource) {
        let present = list.listEntries.filter { $0.movie?.id == movieID }
        guard present.isEmpty else {
            removeEntries(present, from: list)
            return
        }
        guard let movie = movie(movieID) else { return }
        let entry = insertEntry(for: movie, in: list, at: (list.listEntries.last?.position ?? 0) + 1)
        list.lastUpdated = Date()
        finishListChange()
        queue(.add([newEntry(from: entry)]), for: list)
    }

    func removeEntries(_ entries: [SourceContent], from list: DataSource) {
        let identifiers = entries.compactMap(\.entryId)
        entries.forEach { modelContext?.delete($0) }
        list.lastUpdated = Date()
        finishListChange()
        identifiers.forEach { queue(.remove(entryID: $0), for: list) }
    }

    func reorderEntries(_ entries: [SourceContent], in list: DataSource) {
        for (index, entry) in entries.enumerated() { entry.position = Double(index + 1) }
        list.lastUpdated = Date()
        finishListChange()
        queue(.reorder(entryIDs: entries.compactMap(\.entryId)), for: list)
    }

    /// Moves lists made on this device into the signed-in account.
    func uploadUserLists(_ lists: [DataSource]) {
        guard let account = MinCloudListSync.shared.account else { return }
        for list in lists where list.accountKey == nil {
            list.accountKey = account
            queue(.create(draft(of: list)), for: list)
        }
        finishListChange()
    }

    private func queue(_ change: MovListEdit.Change, for list: DataSource) {
        guard let account = list.accountKey else { return }
        MinCloudListSync.shared.record(change, listID: list.identifier, account: account)
    }

    // MARK: Following Min Cloud

    /// Replaces one list with what Min Cloud has. Its films come from the catalog when it has them.
    func apply(_ detail: MinCloudMovListDetail, account: String, films: inout FilmIndex) {
        guard let modelContext else { return }
        let remote = detail.list
        let existing = userList(remote.identifier)
        let list = existing ?? DataSource(identifier: remote.identifier, name: remote.title, type: "local")
        if existing == nil {
            modelContext.insert(list)
            ListPreferences.showNewList(list.identifier)
        }
        list.accountKey = account
        list.name = remote.title
        list.listDescription = remote.description
        list.url = remote.sourceUrl
        list.isRankedList = remote.isRanked
        list.seriesId = remote.seriesId
        list.editionLabel = remote.editionLabel
        list.createdBy = remote.createdBy
        list.revision = remote.revision
        list.lastUpdated = Date()

        var current: [String: SourceContent] = [:]
        for entry in list.sourceContents ?? [] {
            if let id = entry.entryId, current[id] == nil { current[id] = entry } else { modelContext.delete(entry) }
        }
        for item in detail.entries {
            let entry = current.removeValue(forKey: item.identifier) ?? {
                let created = SourceContent(source: list)
                created.entryId = item.identifier
                modelContext.insert(created)
                return created
            }()
            entry.movie = films.film(for: item, in: modelContext)
            entry.itemTitle = item.title
            entry.itemYear = item.year
            entry.rank = item.rank
            entry.position = item.position
            entry.picker = item.picker
            entry.category = item.category
            entry.note = item.note
            entry.sourceTitle = item.sourceTitle
            entry.sourceUrl = item.sourceUrl
            entry.lastUpdated = Date()
        }
        current.values.forEach { modelContext.delete($0) }
    }

    func removeListFromDevice(_ list: DataSource) {
        modelContext?.delete(list)
    }

    /// Signing out, or into another account. Unsent edits stay queued for when that account returns.
    func removeAccountLists(except account: String?) {
        let lists = userLists().filter { $0.accountKey != nil && $0.accountKey != account }
        guard !lists.isEmpty else { return }
        lists.forEach(removeListFromDevice)
        finishListChange()
    }

    /// Min Cloud will never take this edit. Show what the account has instead of a change that only
    /// exists here, and keep a list it would not create as a list of this device.
    func listEditWasRefused(_ edit: MovListEdit) {
        guard let list = userList(edit.listID) else { return }
        if case .create = edit.change { list.accountKey = nil }
        list.revision = 0
        try? modelContext?.save()
    }

    /// Saves, then lets home, search and movie details read the lists again.
    func finishListChange(addedFilms: Bool = false) {
        guard let modelContext else { return }
        do {
            try modelContext.save()
        } catch {
            print("Error saving lists: \(error)")
        }
        if addedFilms { refreshMovies() }
        noteCatalogChanged()
    }

    // MARK: Keeping entries safe

    /// Runs before the catalog loads. Waiting for a launch to remove a film that only came along with
    /// a list lets the person take it out of the list and put it back.
    func tidyUserLists() throws {
        try migrateListLinks()
        guard let modelContext else { return }
        let added = FetchDescriptor<MovieData>(predicate: #Predicate { $0.isListOnly })
        let unused = try modelContext.fetch(added).filter {
            !$0.isInUserList && $0.userData == nil && ($0.states ?? []).isEmpty
        }
        guard !unused.isEmpty else { return }
        unused.forEach { modelContext.delete($0) }
        try modelContext.save()
    }

    /// Lists used to link films through `MovieDataSource`. Safe to run again: a moved link is gone.
    private func migrateListLinks() throws {
        guard let modelContext else { return }
        let lists = try modelContext.fetch(FetchDescriptor<DataSource>(predicate: #Predicate { $0.type == "local" }))
        var changed = false
        for list in lists {
            var held = Set((list.sourceContents ?? []).compactMap { $0.movie?.id })
            var last = list.listEntries.last?.position ?? 0
            for link in (list.movieDataSources ?? []).sorted(by: { $0.lastUpdated < $1.lastUpdated }) {
                if let movie = link.movie, held.insert(movie.id).inserted {
                    last += 1
                    let entry = insertEntry(for: movie, in: list, at: last)
                    entry.rank = link.rank
                    entry.sourceTitle = link.sourceTitle
                    entry.sourceUrl = link.sourceUrl
                }
                modelContext.delete(link)
                changed = true
            }
            for entry in list.sourceContents ?? [] where entry.entryId == nil {
                entry.entryId = UUID().uuidString
                changed = true
            }
        }
        if changed { try modelContext.save() }
    }

    /// Two records of one film are being merged and `source` is about to be deleted, with its links.
    func moveListEntries(from source: MovieData, to target: MovieData, modelContext: ModelContext) {
        var held = Set((target.sourceContents ?? []).compactMap { entry in
            entry.source.map { entry.associationKey(movieId: target.id, sourceId: $0.identifier) }
        })
        for entry in source.sourceContents ?? [] {
            guard let list = entry.source, list.isLocalList else { continue }
            if held.insert(entry.associationKey(movieId: target.id, sourceId: list.identifier)).inserted {
                entry.movie = target
            }
        }
        target.isListOnly = target.isListOnly && source.isListOnly
    }

    // MARK: Building

    @discardableResult
    private func insertEntry(for movie: MovieData, in list: DataSource, at position: Double) -> SourceContent {
        let entry = SourceContent(movie: movie, source: list)
        entry.entryId = UUID().uuidString
        entry.position = position
        modelContext?.insert(entry)
        return entry
    }

    private func newEntry(from entry: SourceContent) -> MovListNewEntry {
        // Min Cloud refuses a whole list over one blank title.
        let title = [entry.movie?.title, entry.itemTitle].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return MovListNewEntry(
            id: entry.entryId ?? UUID().uuidString,
            movieId: entry.movie?.id,
            tmdbId: entry.movie?.tmdbId,
            title: title,
            year: entry.movie?.year ?? entry.itemYear,
            posterPath: entry.movie?.posterPath,
            rank: entry.rank,
            position: entry.position,
            picker: entry.picker,
            category: entry.category,
            note: entry.note,
            sourceTitle: entry.sourceTitle,
            sourceUrl: entry.sourceUrl
        )
    }

    private func draft(of list: DataSource) -> MovListDraft {
        MovListDraft(
            id: list.identifier, title: list.name, description: list.listDescription, isRanked: list.isRankedList,
            sourceUrl: list.url, entries: list.listEntries.map(newEntry)
        )
    }
}

/// Films on this device by id, loaded once for a pull that may apply many lists.
struct FilmIndex {
    private var byID: [String: MovieData] = [:]
    private var byTMDB: [Int: MovieData] = [:]
    private(set) var addedFilm = false

    init(context: ModelContext?) {
        for movie in (try? context?.fetch(FetchDescriptor<MovieData>())) ?? [] {
            byID[movie.id] = movie
            if let tmdbID = movie.tmdbId { byTMDB[tmdbID] = movie }
        }
    }

    /// Nil when the entry is not identified yet. Such an entry has no film: catalog sync removes
    /// films without a TMDB id and would take the entry with them.
    mutating func film(for entry: MinCloudMovListEntry, in context: ModelContext) -> MovieData? {
        if let known = entry.movieId.flatMap({ byID[$0] }) ?? entry.tmdbId.flatMap({ byTMDB[$0] }) { return known }
        guard let tmdbID = entry.tmdbId else { return nil }
        let film = MovieData(
            id: entry.movieId ?? "tmdb-\(tmdbID)", title: entry.title, year: entry.year, tmdbId: tmdbID,
            posterPath: entry.posterPath, backdropPath: entry.backdropPath, overview: entry.overview
        )
        film.isListOnly = true
        context.insert(film)
        byID[film.id] = film
        byTMDB[tmdbID] = film
        addedFilm = true
        return film
    }
}
