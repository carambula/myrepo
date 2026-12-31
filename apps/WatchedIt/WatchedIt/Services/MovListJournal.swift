import Foundation

// The parts of list sync that need no database: wire formats, the queue of unsent edits and the
// rules for what a pull changes. List and entry ids are uppercase here, as `UUID.uuidString`
// writes them. Min Cloud answers in lowercase, so read `identifier`, never `id`.

nonisolated struct MinCloudMovList: Codable, Equatable, Sendable {
    let id: String
    var title: String
    var description: String?
    var isRanked: Bool
    var seriesId: String?
    var editionLabel: String?
    var sourceUrl: String?
    var createdBy: String?
    var revision: Int
    var entryCount: Int
    var deletedAt: String?

    var identifier: String { id.uppercased() }
}

nonisolated struct MinCloudMovListEntry: Codable, Equatable, Sendable {
    let id: String
    var movieId: String?
    var tmdbId: Int?
    var title: String
    var year: Int?
    var posterPath: String?
    var backdropPath: String?
    var overview: String?
    var rank: Int?
    var position: Double
    var picker: String?
    var category: String?
    var note: String?
    var sourceTitle: String?
    var sourceUrl: String?

    var identifier: String { id.uppercased() }
}

nonisolated struct MinCloudMovListDetail: Codable, Equatable, Sendable {
    let list: MinCloudMovList
    let entries: [MinCloudMovListEntry]
}

/// An entry this device adds. Omitted fields are left for Min Cloud to fill in.
nonisolated struct MovListNewEntry: Codable, Equatable, Sendable {
    var id: String
    var movieId: String?
    var tmdbId: Int?
    var title: String?
    var year: Int?
    var posterPath: String?
    var rank: Int?
    var position: Double?
    var picker: String?
    var category: String?
    var note: String?
    var sourceTitle: String?
    var sourceUrl: String?
}

nonisolated struct MovListDraft: Codable, Equatable, Sendable {
    var id: String
    var title: String
    var description: String?
    var isRanked: Bool
    var sourceUrl: String?
    var entries: [MovListNewEntry]
}

nonisolated struct MovListPatch: Codable, Equatable, Sendable {
    var title: String?
    var isRanked: Bool?
}

/// One explicit action by the person, sent to Min Cloud in the order it happened.
nonisolated struct MovListEdit: Codable, Equatable, Identifiable, Sendable {
    nonisolated enum Change: Codable, Equatable, Sendable {
        case create(MovListDraft)
        case update(MovListPatch)
        case delete
        case add([MovListNewEntry])
        case remove(entryID: String)
        case reorder(entryIDs: [String])
    }

    var id = UUID()
    let listID: String
    let change: Change
}

/// Unsent list edits for one account. They survive a restart and signing out.
struct MovListJournal {
    let defaults: UserDefaults
    let scope: String

    private var key: String { "mincloud.mov.lists.v1.\(scope).pending" }

    var pending: [MovListEdit] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([MovListEdit].self, from: data)) ?? []
    }

    private func write(_ edits: [MovListEdit]) {
        if edits.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(edits) {
            defaults.set(data, forKey: key)
        }
    }

    func enqueue(_ edit: MovListEdit) {
        write(pending + [edit])
    }

    func acknowledge(_ id: MovListEdit.ID) {
        write(pending.filter { $0.id != id })
    }

    /// A list with unsent edits is not replaced by a pull; the pull after they are sent does that.
    func hasPending(_ listID: String) -> Bool {
        pending.contains { $0.listID == listID }
    }
}

nonisolated enum MovListPull {
    nonisolated struct Local: Equatable {
        let identifier: String
        let revision: Int
        let entryCount: Int
    }

    nonisolated struct Plan: Equatable {
        var delete: [String] = []
        var fetch: [String] = []
    }

    /// Comparing the entry count as well as the revision repairs a list whose rows were lost with
    /// the local catalog, by a database reset or a restored store.
    static func plan(remote: [MinCloudMovList], local: [Local], pending: Set<String>) -> Plan {
        let localByID = Dictionary(local.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        var plan = Plan()
        for list in remote where !pending.contains(list.identifier) {
            let known = localByID[list.identifier]
            if list.deletedAt != nil {
                if known != nil { plan.delete.append(list.identifier) }
            } else if known?.revision != list.revision || known?.entryCount != list.entryCount {
                plan.fetch.append(list.identifier)
            }
        }
        return plan
    }

    /// Whether Min Cloud understood an edit and will never accept it. Anything else, such as an
    /// outage or an expired sign-in, keeps the edit for later.
    static func refusesForGood(status: Int) -> Bool {
        [400, 404, 409, 413, 422].contains(status)
    }
}

/// Where a film sits in a list. A film can have several, one for each picker and category.
nonisolated struct MovListPlacement: Equatable, Sendable {
    let position: Double
    let rank: Int?
    let picker: String?
    let category: String?

    /// "1   Amanda Dobbins   underseen"
    var line: String {
        [rank.map(String.init), picker, category].compactMap { $0 }.joined(separator: "   ")
    }

    func matches(picker: String?, category: String?) -> Bool {
        (picker == nil || picker == self.picker) && (category == nil || category == self.category)
    }

    nonisolated struct Entry {
        let movieID: String?
        let position: Double
        let rank: Int?
        let picker: String?
        let category: String?
    }

    /// Placements by film. A ranked list that carries no ranks of its own, such as one made here,
    /// is ranked by its order. Ranks from a source are kept: two pickers can each have a number 1.
    static func byMovie(_ entries: [Entry], isRanked: Bool) -> [String: [MovListPlacement]] {
        let ordered = entries.sorted { $0.position < $1.position }
        let ranksByOrder = isRanked && !entries.contains { $0.rank != nil }
        var result: [String: [MovListPlacement]] = [:]
        for (index, entry) in ordered.enumerated() {
            guard let movieID = entry.movieID else { continue }
            result[movieID, default: []].append(MovListPlacement(
                position: entry.position,
                rank: isRanked ? (ranksByOrder ? index + 1 : entry.rank) : nil,
                picker: entry.picker,
                category: entry.category
            ))
        }
        return result
    }
}

nonisolated enum MovListProvenance {
    static func madeBy(_ createdBy: String?) -> String? {
        createdBy == "agent" ? "Made by your agent" : nil
    }

    static func unmatched(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return count == 1 ? "1 title needs a match" : "\(count) titles need a match"
    }

    /// The one line under a list's name on home. Nil when there is nothing worth saying.
    static func summary(createdBy: String?, unmatched count: Int) -> String? {
        join([madeBy(createdBy), unmatched(count)])
    }

    /// The full line on the list's own screen.
    static func full(inAccount: Bool, createdBy: String?, seriesId: String?, editionLabel: String?) -> String {
        let series = seriesId?.replacingOccurrences(of: "-", with: " ")
        return join([
            inAccount ? "Private" : "On this device", madeBy(createdBy) ?? "Made by you", series, editionLabel
        ]) ?? ""
    }

    private static func join(_ parts: [String?]) -> String? {
        let present = parts.compactMap { $0 }.filter { !$0.isEmpty }
        return present.isEmpty ? nil : present.joined(separator: "   ")
    }
}
