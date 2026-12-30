import Foundation

/// Keeps this device's copy of the account's movie lists. Edits made here are sent in order, then
/// every list whose revision moved is read again, so the last edit Min Cloud receives wins.
@MainActor
final class MinCloudListSync {
    static let shared = MinCloudListSync()
    private init() {}

    private var worker: Task<Void, Never>?
    private var needsSync = false

    /// The signed-in account, as stored on its lists. Nil when signed out.
    var account: String? {
        guard MinCloudSettings.isSignedIn, let email = MinCloudSettings.email else { return nil }
        return "\(MinCloudSettings.baseURL.absoluteString).\(email.lowercased())"
    }

    private func journal(for account: String) -> MovListJournal {
        MovListJournal(defaults: .standard, scope: account)
    }

    func record(_ change: MovListEdit.Change, listID: String, account: String) {
        journal(for: account).enqueue(MovListEdit(listID: listID, change: change))
        guard account == self.account else { return }
        _ = schedule(after: .seconds(1))
    }

    /// Sends what is waiting and pulls. Call it at sign-in and when the app comes forward.
    func syncNow() async {
        await LocalDatabaseManager.shared.awaitStartupCatalogLoad()
        guard !LocalDatabaseManager.shared.catalogNeedsRestartDueToCorruption else { return }
        LocalDatabaseManager.shared.removeAccountLists(except: account)
        guard account != nil else { return }
        await schedule(after: .zero).value
    }

    func signedOut() {
        LocalDatabaseManager.shared.removeAccountLists(except: account)
    }

    // One pass at a time. A failed pass leaves edits queued for the next edit, sign-in or return to
    // the app instead of retrying in a loop.
    private func schedule(after delay: Duration) -> Task<Void, Never> {
        needsSync = true
        if let worker { return worker }
        let task = Task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            while needsSync {
                needsSync = false
                do {
                    try await sync()
                } catch {
                    print("Min Cloud list sync stopped: \(error)")
                }
            }
            worker = nil
        }
        worker = task
        return task
    }

    private func sync() async throws {
        guard let account, let token = MinCloudSettings.token else { return }
        let journal = journal(for: account)
        let client = MinCloudClient.shared
        let database = LocalDatabaseManager.shared
        let isCurrent = { MinCloudSettings.token == token && self.account == account }

        // Read before sending: a server without lists answers 404 to everything, and that must stop
        // the pass here rather than look like a refusal of each edit.
        var remote = try await client.fetchMovieLists(sessionToken: token)
        let hadEdits = !journal.pending.isEmpty
        while isCurrent(), let edit = journal.pending.first {
            do {
                try await client.send(edit, sessionToken: token)
            } catch MinCloudError.httpFailure(let status) where MovListPull.refusesForGood(status: status) {
                print("Min Cloud refused a list edit (HTTP \(status)).")
                if isCurrent() { database.listEditWasRefused(edit) }
            }
            journal.acknowledge(edit.id)
        }
        if hadEdits { remote = try await client.fetchMovieLists(sessionToken: token) }
        guard isCurrent() else { return }

        let local = database.userLists().filter { $0.accountKey == account }.map {
            MovListPull.Local(identifier: $0.identifier, revision: $0.revision, entryCount: $0.sourceContents?.count ?? 0)
        }
        let plan = MovListPull.plan(remote: remote, local: local, pending: Set(journal.pending.map(\.listID)))
        guard plan != MovListPull.Plan() else { return }

        var details: [MinCloudMovListDetail] = []
        for id in plan.fetch {
            do {
                details.append(try await client.fetchMovieList(id, sessionToken: token))
            } catch MinCloudError.httpFailure(404) {
                continue // Deleted since the index was read. The next pull removes it.
            }
        }
        // Nothing below waits, so no edit can land between these checks and the save.
        guard isCurrent(), database.modelContext != nil else { return }
        var films = FilmIndex(context: details.isEmpty ? nil : database.modelContext)
        for id in plan.delete where !journal.hasPending(id) {
            if let list = database.userList(id) { database.removeListFromDevice(list) }
        }
        for detail in details where !journal.hasPending(detail.list.identifier) {
            database.apply(detail, account: account, films: &films)
        }
        database.finishListChange(addedFilms: films.addedFilm)
    }
}
