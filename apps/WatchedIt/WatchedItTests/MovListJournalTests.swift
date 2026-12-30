import Foundation
import Testing
@testable import WatchedIt

/// List sync rules that need no database.
@MainActor
struct MovListJournalTests {
    private func defaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: UUID().uuidString))
    }

    private func remote(_ id: String, revision: Int = 1, entries: Int = 0, deleted: Bool = false) -> MinCloudMovList {
        MinCloudMovList(
            id: id, title: "List", isRanked: false, revision: revision, entryCount: entries,
            deletedAt: deleted ? "2026-12-29T00:00:00.000Z" : nil
        )
    }

    @Test func editsKeepTheirOrderPerAccountAcrossARestart() throws {
        let store = try defaults()
        let journal = MovListJournal(defaults: store, scope: "first")
        let entry = MovListNewEntry(id: "E", tmdbId: 949, title: "Heat")
        journal.enqueue(MovListEdit(listID: "A", change: .create(MovListDraft(id: "A", title: "New", isRanked: true, entries: [entry]))))
        journal.enqueue(MovListEdit(listID: "A", change: .remove(entryID: "E")))
        journal.enqueue(MovListEdit(listID: "B", change: .delete))

        let reopened = MovListJournal(defaults: store, scope: "first")
        #expect(reopened.pending.map(\.listID) == ["A", "A", "B"])
        #expect(reopened.pending[1].change == .remove(entryID: "E"))
        #expect(MovListJournal(defaults: store, scope: "second").pending.isEmpty)

        reopened.acknowledge(reopened.pending[0].id)
        #expect(reopened.hasPending("A"))
        reopened.acknowledge(reopened.pending[0].id)
        #expect(!reopened.hasPending("A"))
        #expect(reopened.pending.map(\.change) == [.delete])
    }

    @Test func omittedFieldsAreNotSentAsClears() throws {
        let body = try JSONEncoder().encode(MovListPatch(title: "Only the name"))
        #expect(String(data: body, encoding: .utf8) == #"{"title":"Only the name"}"#)
    }

    @Test func aPullFetchesOnlyWhatChangedAndLeavesUnsentListsAlone() {
        let plan = MovListPull.plan(
            remote: [
                remote("same", entries: 2), remote("newer", revision: 3, entries: 2), remote("lost-rows", entries: 5),
                remote("unknown"), remote("gone", deleted: true), remote("never-here", deleted: true),
                remote("edited", revision: 9), remote("edited-gone", deleted: true)
            ],
            local: ["SAME", "NEWER", "LOST-ROWS", "GONE", "EDITED", "EDITED-GONE", "ONLY-HERE"].map {
                .init(identifier: $0, revision: 1, entryCount: 2)
            },
            pending: ["EDITED", "EDITED-GONE"]
        )
        #expect(plan == .init(delete: ["GONE"], fetch: ["NEWER", "LOST-ROWS", "UNKNOWN"]))
    }

    @Test func onlyARefusalDropsAnEdit() {
        for status in [400, 404, 409] { #expect(MovListPull.refusesForGood(status: status)) }
        for status in [0, 401, 403, 408, 429, 500, 503] { #expect(!MovListPull.refusesForGood(status: status)) }
    }

    @Test func pickersKeepTheirOwnRanks() {
        func entry(_ movie: String?, _ position: Double, rank: Int? = nil, picker: String? = nil) -> MovListPlacement.Entry {
            .init(movieID: movie, position: position, rank: rank, picker: picker, category: nil)
        }
        let picks = MovListPlacement.byMovie(
            [entry("heat", 1, rank: 1, picker: "Sean"), entry("naza", 2, rank: 1, picker: "Amanda"), entry("heat", 3, rank: 2, picker: "Amanda")],
            isRanked: true
        )
        #expect(picks["heat"]?.map(\.line) == ["1   Sean", "2   Amanda"])
        #expect(picks["naza"]?.map(\.line) == ["1   Amanda"])

        // A ranked list made here has no ranks, so its order is the ranking. Unmatched films count too.
        let own = MovListPlacement.byMovie([entry("b", 3), entry(nil, 2), entry("a", 1)], isRanked: true)
        #expect(own["a"]?.first?.rank == 1)
        #expect(own["b"]?.first?.rank == 3)
        #expect(MovListPlacement.byMovie([entry("a", 1, rank: 4)], isRanked: false)["a"]?.first?.rank == nil)
    }

    @Test func provenanceUsesThreeSpaces() {
        #expect(MovListProvenance.summary(createdBy: "agent", unmatched: 3) == "Made by your agent   3 titles need a match")
        #expect(MovListProvenance.summary(createdBy: "user", unmatched: 0) == nil)
        #expect(MovListProvenance.full(inAccount: true, createdBy: "agent", seriesId: "big-picture-underseen", editionLabel: "2026")
            == "Private   Made by your agent   big picture underseen   2026")
    }

    @Test func preferredListsKeepUserListsThatHaveNotSyncedYet() throws {
        let waiting = UUID().uuidString
        #expect(ListPreferences.removingUnknown(from: ["heat", waiting, "retired"], existing: ["heat"]) == ["heat", waiting])
        // Reordering what is on screen leaves the hidden one in place.
        #expect(ListPreferences.reordering(["a", waiting, "b", "c"], visible: ["c", "a", "b"]) == ["c", waiting, "a", "b"])
    }

    @Test func aNewListShowsOnceAndStaysHiddenAfterThat() throws {
        let store = try defaults()
        store.set(true, forKey: "preferredListsInitialized")
        func preferred() -> [String] { ListPreferences.decode(from: store.data(forKey: ListPreferences.storageKey) ?? Data()) }
        #expect(ListPreferences.showNewList("A", defaults: store))
        #expect(preferred() == ["A"])
        ListPreferences.forget("A", defaults: store)
        #expect(!ListPreferences.showNewList("A", defaults: store))
        #expect(preferred().isEmpty)
    }
}
