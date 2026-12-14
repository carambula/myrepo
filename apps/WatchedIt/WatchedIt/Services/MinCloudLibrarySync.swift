import Foundation

/// Only explicit local edits enter the outbox. A remote row without a matching
/// catalog ID belongs in the inbox, never in the outbox.
struct MovLibraryJournal {
    typealias Item = MinCloudMovLibraryItem
    typealias Rows = [String: Item]
    let defaults: UserDefaults
    let scope: String

    private func read(_ key: String) -> Rows {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode(Rows.self, from: data)) ?? [:]
    }

    private func write(_ rows: Rows, key: String) {
        if rows.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(rows) {
            defaults.set(data, forKey: key)
        }
    }

    var pending: Rows {
        get { read(scope + ".pending") }
        nonmutating set { write(newValue, key: scope + ".pending") }
    }

    var unmatched: Rows {
        get { read(scope + ".unmatched") }
        nonmutating set { write(newValue, key: scope + ".unmatched") }
    }

    func enqueue(_ edits: [Item]) {
        var rows = pending
        for edit in edits {
            rows[edit.movieId, default: Item(movieId: edit.movieId)].overlay(edit)
        }
        pending = rows
    }

    // A different field may have been edited while this request was in flight.
    func acknowledge(_ sent: [Item]) {
        var rows = pending
        var waiting = unmatched
        for patch in sent {
            guard var edit = rows[patch.movieId] else { continue }
            // A title may still be absent when the server accepts its edit.
            // Replaying the old inbox snapshot must not resurrect a removal.
            waiting[patch.movieId]?.overlay(patch)
            if edit.isWatched == patch.isWatched { edit.isWatched = nil }
            if edit.isSaved == patch.isSaved { edit.isSaved = nil }
            if edit.isRewatched == patch.isRewatched { edit.isRewatched = nil }
            if edit.isListened == patch.isListened { edit.isListened = nil }
            if edit.isOwnedDisc == patch.isOwnedDisc { edit.isOwnedDisc = nil }
            if edit.rating == patch.rating { edit.rating = .omitted }
            if edit.notes == patch.notes { edit.notes = .omitted }
            rows[patch.movieId] = edit == Item(movieId: patch.movieId) ? nil : edit
        }
        if !waiting.isEmpty { unmatched = waiting }
        pending = rows
    }
}

@MainActor
final class MinCloudLibrarySync {
    static let shared = MinCloudLibrarySync()
    private init() {}

    private var worker: Task<Void, Never>?
    private var pulledScope: String?
    private var needsPull = false
    private var needsPush = false

    private var local: MovLibraryJournal {
        MovLibraryJournal(defaults: .standard, scope: "mincloud.mov.v1.local")
    }

    var journal: MovLibraryJournal {
        guard MinCloudSettings.isSignedIn, let email = MinCloudSettings.email else { return local }
        let scope = "mincloud.mov.v1.\(MinCloudSettings.baseURL.absoluteString).\(email.lowercased())"
        let store = MovLibraryJournal(defaults: .standard, scope: scope)
        let signedOutEdits = local.pending
        if !signedOutEdits.isEmpty {
            store.enqueue(Array(signedOutEdits.values))
            local.pending = [:]
        }
        return store
    }

    func syncOnSignIn() async {
        guard MinCloudSettings.isSignedIn else { return }
        await MinCloudClient.shared.registerDevice()
        await schedule(pull: true).value
    }

    func pushMovie(_ edit: MinCloudMovLibraryItem) {
        journal.enqueue([edit])
        guard MinCloudSettings.isSignedIn else { return }
        _ = schedule(pull: false)
    }

    // Serialize pulls and writes; only a user action or sign-in schedules another
    // pass. A failed request leaves the patch durable, without a busy retry loop.
    private func schedule(pull: Bool) -> Task<Void, Never> {
        if pull { needsPull = true }
        needsPush = true
        if let worker { return worker }
        let task = Task {
            while needsPush {
                let pull = needsPull
                needsPull = false
                needsPush = false
                try? await sync(pull: pull)
            }
            worker = nil
        }
        worker = task
        return task
    }

    private func sync(pull: Bool) async throws {
        guard let token = MinCloudSettings.token, !token.isEmpty else { return }
        let store = journal
        var outgoing: MovLibraryJournal.Rows = [:]
        // A sparse edit must not create a partial server row before this
        // account's local-only records have been seeded.
        if pull || pulledScope != store.scope {
            let remote = try await MinCloudClient.shared.fetchMovieLibrary()
            guard MinCloudSettings.token == token, journal.scope == store.scope else { return }
            let database = LocalDatabaseManager.shared
            outgoing = try database.applyMinCloudLibrary(remote, journal: store)
        }
        for (id, patch) in store.pending {
            outgoing[id, default: .init(movieId: id)].overlay(patch)
        }
        let items = Array(outgoing.values)
        for start in stride(from: 0, to: items.count, by: 100) {
            let batch = Array(items[start..<min(start + 100, items.count)])
            try await MinCloudClient.shared.pushLibrary(items: batch, sessionToken: token)
            store.acknowledge(batch)
        }
        pulledScope = store.scope
    }
}
