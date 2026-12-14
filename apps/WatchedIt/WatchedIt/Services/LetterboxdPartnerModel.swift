#if os(iOS)
import Combine
import UIKit

@MainActor
final class LetterboxdPartnerModel: ObservableObject {
    let client = LetterboxdPartnerClient()
    @Published private(set) var status: LetterboxdPartnerStatus?
    @Published private(set) var busy = false
    @Published private(set) var pending: [PartnerChange] = []
    @Published private(set) var receipt: PartnerReceipt?
    @Published var notice: String?
    private var outbox: PartnerOutbox?

    func perform(keepNotice: Bool = false, _ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        if !keepNotice { notice = nil }
        Task {
            defer { busy = false }
            do {
                guard client.current else { throw PartnerError.session }
                try await operation()
            } catch is CancellationError {
                return
            } catch let error as PartnerError {
                switch error {
                case .session, .server(401, _): status = nil
                case .server(403, _), .server(409, _), .server(503, _): try? await refresh()
                default: break
                }
                notice = error.localizedDescription
            } catch {
                notice = "Couldn’t reach Min Cloud. Check your connection and review any pending changes."
            }
        }
    }

    private func accept(_ value: LetterboxdPartnerStatus) throws {
        status = value
        outbox = nil
        pending = []
        guard value.connected, let member = value.memberId else { return }
        do {
            let store = try PartnerOutbox(client: client, memberID: member)
            pending = try store.load()
            outbox = store
        } catch { throw PartnerError.storage }
    }

    func refresh() async throws {
        try accept(try await client.request("status"))
    }

    func connect(options: [String: Bool]) async throws {
        guard let status, status.enabled, !status.connected else { throw PartnerError.inactive }
        let authorization: LetterboxdAuthorization = try await client.post("authorize", options)
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow
        else { throw PartnerError.authorization }
        let code = try await LetterboxdPartnerAuthorization(window: window).signIn(authorization)
        try accept(try await client.post("exchange", code))
    }

    func setPaused(_ paused: Bool) async throws {
        try accept(try await client.post("pause", ["paused": paused]))
    }

    func disconnect() async throws {
        let response: LetterboxdPartnerStatus = try await client.post("disconnect", [String: Bool]())
        guard !response.connected else { throw PartnerError.invalidResponse }
        let store = outbox
        try accept(response)
        try store?.save([])
        notice = response.revoked == true ? "Disconnected. Imported data stays on this device." :
            "Disconnected. Check and revoke access in Letterboxd. Imported data stays on this device."
    }

    func sync(_ actions: Set<String>) async throws {
        guard status?.allows("twoWay") == true else { throw PartnerError.inactive }
        try accept(try await client.post("sync", ["twoWay": actions.sorted()]))
    }

    private func store(_ changes: [PartnerChange]) throws {
        guard let outbox else { throw PartnerError.storage }
        try outbox.save(changes)
        pending = changes
    }

    func discard(_ change: PartnerChange) throws {
        try store(pending.filter { $0.id != change.id })
    }

    func acknowledge(_ change: PartnerChange) async throws {
        struct Review: Encodable {
            let operationId: UUID
            let confirmed = true
        }
        guard let status, status.memberId == change.memberID,
              pending.contains(where: { $0.id == change.id && $0.conflict == "uncertain" })
        else { throw PartnerError.inactive }
        let updated: LetterboxdPartnerStatus = try await client.post("acknowledge", Review(operationId: change.id))
        try discard(change)
        try accept(updated)
        notice = "Marked as reviewed. Nothing was sent again."
    }

    func confirm(_ change: PartnerChange) async throws {
        guard let status, change.allowed(by: status),
              !pending.contains(where: { $0.action == change.action && $0.filmID == change.filmID })
        else { throw PartnerError.inactive }
        try store(pending + [change])
        if change.local {
            notice = "Saved on this device. Review and send from Pending changes when online."
        } else {
            try await send(change)
        }
    }

    func send(_ change: PartnerChange) async throws {
        guard let status, change.allowed(by: status),
              pending.contains(where: { $0.id == change.id && $0.conflict == nil })
        else { throw PartnerError.inactive }
        let result: PartnerReceipt
        do {
            result = try await client.request("write", body: change.body)
            guard result.operationId == change.id, result.action == change.action else {
                throw PartnerError.invalidResponse
            }
        } catch PartnerError.server(let http, let code) where http == 409 || http == 400 {
            var blocked = change
            blocked.conflict = code
            try store(pending.map { $0.id == change.id ? blocked : $0 })
            throw PartnerError.server(http, code)
        }
        try discard(change)
        do {
            try await refresh()
            notice = "Saved to Letterboxd." + (result.watchlistMayChange ? " Check for automatic watchlist removal." : "")
        } catch {
            notice = "Saved to Letterboxd. Refresh to check the latest changes."
        }
        receipt = result
    }
}
#endif
