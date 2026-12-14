import Foundation
#if os(iOS)
import CryptoKit
#endif

enum PartnerAction: String, Codable, CaseIterable {
    case watched, watchlist, rating, like, log, editLog, favorites, createList, editList

    static let relationships: [Self] = [.watched, .watchlist, .rating, .like]
    var grant: String { "write:" + rawValue }
    var title: String {
        switch self {
        case .createList: "Create list"
        case .editList: "Edit list"
        case .log: "Log a viewing"
        case .editLog: "Edit diary entry"
        case .favorites: "Replace favorites"
        default: rawValue.capitalized
        }
    }
}

struct PartnerReceipt: Decodable {
    let operationId: UUID
    let action: PartnerAction
    let remoteId: String
    let watchlistMayChange: Bool
}

/// Only user-authored changes enter this queue. Preserve the exact body, including the
/// original version and operation UUID, across process death, transport errors and retries.
struct PartnerChange: Codable, Identifiable {
    let id: UUID
    let action: PartnerAction
    let memberID, summary: String
    let filmID: String?
    let local, destructive: Bool
    let body: Data
    private let required: Set<String>
    var conflict: String?

    init(_ action: PartnerAction, memberID: String, version: String, fields: [String: Any],
         summary: String, local: Bool = false, destructive: Bool = false) throws {
        self.id = UUID()
        self.action = action
        self.memberID = memberID
        self.summary = summary
        self.local = local
        self.destructive = destructive
        self.filmID = fields["filmId"] as? String
        var grants: Set<String> = [action.grant]
        if fields["review"] != nil { grants.insert("write:review") }
        if let visibility = (fields["privacyPolicy"] ?? fields["sharePolicy"]) as? String, visibility != "Anyone" {
            grants.insert("private")
        }
        self.required = grants
        var payload = fields
        payload["action"] = action.rawValue
        payload["operationId"] = id.uuidString
        payload["confirmed"] = true
        payload["baseVersion"] = version
        if local { payload["origin"] = "local" }
        body = try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys)
    }

    func allowed(by status: LetterboxdPartnerStatus) -> Bool {
        status.memberId == memberID && status.active && required.isSubset(of: status.capabilities) &&
        (!local || (PartnerAction.relationships.contains(action) && status.allows("twoWay") &&
                    status.twoWay.contains(action.rawValue)))
    }

    var watchlistWarning: Bool {
        [.log, .editLog, .rating, .watched].contains(action)
    }
}

#if os(iOS)
struct PartnerOutbox {
    private let url: URL

    init(client: LetterboxdPartnerClient, memberID: String) throws {
        guard let owner = client.owner, !owner.isEmpty else { throw PartnerError.session }
        let scope = try JSONEncoder().encode([client.base.absoluteString, owner, memberID])
        let key = SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined()
        var directory = URL.applicationSupportDirectory.appending(path: "LetterboxdPending")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        url = directory.appending(path: key + ".json")
    }

    func load() throws -> [PartnerChange] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([PartnerChange].self, from: Data(contentsOf: url))
    }

    func save(_ changes: [PartnerChange]) throws {
        do {
            try JSONEncoder().encode(changes).write(to: url, options: [.atomic, .completeFileProtection])
        } catch { throw PartnerError.storage }
    }
}
#endif
