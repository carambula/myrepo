import Foundation
#if canImport(Combine)
import Combine
#endif

/// What the person picks for one app on the approval screen.
public enum AgentAccessChoice: String, Sendable, Hashable, CaseIterable {
    case write
    case read
    case none

    public var label: String {
        switch self {
        case .write: return AgentAccessLevel.write.label
        case .read: return AgentAccessLevel.read.label
        case .none: return "No access"
        }
    }

    var level: AgentAccessLevel? {
        switch self {
        case .write: return .write
        case .read: return .read
        case .none: return nil
        }
    }
}

/// Everything the Agent Access screen knows: who is connected, and where a new
/// connection stands. Views only render this and call its methods.
@MainActor
public final class AgentPairingModel: ObservableObject {
    public enum Step: Equatable {
        case idle
        case starting
        /// A code is on screen and no agent has used it yet.
        case code(String, expiresAt: Date?)
        /// An agent used the code and is waiting for an answer.
        case review(AgentPairing)
        case approving(AgentPairing)
        case connected(name: String, replaced: Bool)
        case ended(String)
    }

    /// Apps whose changes reach the person's devices. Only these are offered write access:
    /// for the others an agent would change a cloud copy the next upload overwrites.
    public static let syncedApps: Set<AgentAppID> = [.mov, .pod]

    @Published public private(set) var connections: [AgentCloudConnection] = []
    @Published public private(set) var hasLoaded = false
    @Published public private(set) var needsSignIn = false
    /// Why the list could not be loaded or changed.
    @Published public private(set) var listProblem: String?
    @Published public private(set) var step: Step = .idle
    /// A passing problem while pairing, such as one missed check with the server.
    @Published public private(set) var pairingProblem: String?
    @Published public private(set) var choices: [AgentAppID: AgentAccessChoice] = [:]

    /// Called after the connection list changes because of an approval.
    public var onApproved: (() -> Void)?

    private let client: AgentCloudConnectionClient
    private let pollInterval: TimeInterval
    private let followUpDelays: [TimeInterval]
    private var pairingID: String?
    private var failedChecks = 0
    private(set) var followUp: Task<Void, Never>?

    static let maxFailedChecks = 5

    public init(
        client: AgentCloudConnectionClient,
        pollInterval: TimeInterval = 2,
        followUpDelays: [TimeInterval] = [3, 7]
    ) {
        self.client = client
        self.pollInterval = pollInterval
        self.followUpDelays = followUpDelays
    }

    deinit {
        followUp?.cancel()
    }

    // MARK: - Connections

    public func refresh() async {
        guard client.session.isSignedIn else {
            showSignedOut(problem: nil)
            return
        }
        do {
            connections = try await client.list()
            needsSignIn = false
            listProblem = nil
        } catch {
            show(listError: error)
        }
        hasLoaded = true
    }

    public func revoke(_ connection: AgentCloudConnection) async {
        do {
            try await client.revoke(id: connection.id)
        } catch AgentCloudConnectionClient.ClientError.server(status: 404, code: _, message: _) {
            // Already revoked somewhere else. The refresh below shows the truth.
        } catch {
            show(listError: error)
            return
        }
        connections.removeAll { $0.id == connection.id }
        await refresh()
    }

    // MARK: - Pairing

    /// Whether a pairing screen should be showing.
    public var isPairing: Bool { step != .idle }

    /// Whether the person must answer before leaving: an agent is waiting on them.
    public var isDeciding: Bool {
        switch step {
        case .review, .approving: return true
        default: return false
        }
    }

    /// Changes whenever a different request needs watching, so a view can restart `watch()`.
    public var watchedPairingID: String? {
        switch step {
        case .code, .review: return pairingID
        default: return nil
        }
    }

    public func start() async {
        if step == .starting { return }
        step = .starting
        pairingProblem = nil
        failedChecks = 0
        pairingID = nil
        do {
            let started = try await client.startPairing()
            guard let code = started.code, !code.isEmpty else {
                throw AgentCloudConnectionClient.ClientError.decoding
            }
            pairingID = started.id
            step = .code(code, expiresAt: started.expiresAt)
        } catch {
            end(with: error)
        }
    }

    /// Check with Min Cloud until the request is settled or the task is cancelled.
    public func watch() async {
        while watchedPairingID != nil, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
            if Task.isCancelled { return }
            await check()
        }
    }

    /// One check with Min Cloud. Public so tests can step through without waiting.
    public func check() async {
        guard let id = watchedPairingID else { return }
        let current: AgentPairing
        do {
            current = try await client.pairing(id: id)
        } catch {
            guard id == watchedPairingID else { return }
            let problem = AgentCloudConnectionClient.ClientError.from(error)
            failedChecks += 1
            if problem.needsSignIn || failedChecks >= Self.maxFailedChecks {
                end(with: problem)
            } else {
                pairingProblem = problem.errorDescription
            }
            return
        }
        guard id == watchedPairingID else { return }
        failedChecks = 0
        pairingProblem = nil
        apply(current)
    }

    public func options(for grant: AgentAppGrant) -> [AgentAccessChoice] {
        grant.level == .write && Self.syncedApps.contains(grant.app) ? [.write, .read, .none] : [.read, .none]
    }

    public func choice(for app: AgentAppID) -> AgentAccessChoice {
        choices[app] ?? .none
    }

    public func choose(_ choice: AgentAccessChoice, for app: AgentAppID) {
        guard case .review(let pairing) = step,
              let grant = pairing.agent?.requested.first(where: { $0.app == app }),
              options(for: grant).contains(choice) else { return }
        choices[app] = choice
    }

    /// What Approve would grant right now.
    public var chosenGrants: [AgentAppGrant] {
        AgentAppID.allCases.compactMap { app in
            choices[app]?.level.map { AgentAppGrant(app: app, level: $0) }
        }
    }

    public var canApprove: Bool {
        if case .review = step { return !chosenGrants.isEmpty }
        return false
    }

    public func approve() async {
        guard case .review(let pairing) = step, canApprove else { return }
        step = .approving(pairing)
        pairingProblem = nil
        do {
            let approved = try await client.approve(id: pairing.id, grants: chosenGrants)
            finish(approved, fallbackName: pairing.agent?.name)
        } catch let problem as AgentCloudConnectionClient.ClientError {
            switch problem {
            case .unreachable, .decoding:
                // Approving twice is safe, so the person can simply try again.
                step = .review(pairing)
                pairingProblem = problem.errorDescription
            case .server(let status, _, _) where status >= 500:
                step = .review(pairing)
                pairingProblem = problem.errorDescription
            default:
                end(with: problem)
            }
        } catch {
            step = .review(pairing)
            pairingProblem = AgentCloudConnectionClient.ClientError.unreachable.errorDescription
        }
    }

    public func deny() async {
        guard case .review(let pairing) = step else { return }
        do {
            try await client.deny(id: pairing.id)
            reset()
        } catch {
            let problem = AgentCloudConnectionClient.ClientError.from(error)
            if problem.needsSignIn {
                end(with: problem)
            } else {
                pairingProblem = problem.errorDescription
            }
        }
    }

    /// The pairing screen went away. A code nobody used is cancelled so it cannot be used later.
    /// Returns the cancellation, if one was sent, so callers that care can wait for it.
    @discardableResult
    public func close() -> Task<Void, Never>? {
        if isDeciding { return nil }
        var unused: String?
        if case .code = step { unused = pairingID }
        reset()
        guard let unused else { return nil }
        let client = client
        return Task { _ = try? await client.deny(id: unused) }
    }

    // MARK: - Private

    private func apply(_ current: AgentPairing) {
        switch current.status {
        case .waiting:
            if case .code(let code, let expiresAt) = step, expiresAt != current.expiresAt {
                step = .code(code, expiresAt: current.expiresAt)
            }
        case .claimed:
            if case .code = step {
                choices = Dictionary(uniqueKeysWithValues: (current.agent?.requested ?? []).map { grant in
                    (grant.app, options(for: grant)[0])
                })
            }
            if step != .review(current) { step = .review(current) }
        case .approved:
            finish(current, fallbackName: nil)
        case .expired:
            var wasAsked = false
            if case .review = step { wasAsked = true }
            end(wasAsked ? "That request expired before it was approved." : "That code expired. Codes last 10 minutes.")
        case .denied:
            end("That request was declined.")
        case .cancelled:
            end("That code is no longer active.")
        }
    }

    private func finish(_ approved: AgentPairing, fallbackName: String?) {
        let name = approved.connection?.name ?? approved.agent?.name ?? fallbackName ?? "Your agent"
        pairingID = nil
        choices = [:]
        step = .connected(name: name, replaced: approved.replacedCount > 0)
        if let connection = approved.connection {
            connections.removeAll { $0.id == connection.id || $0.name.lowercased() == connection.name.lowercased() }
            connections.insert(connection, at: 0)
        }
        onApproved?()
        refreshSoon()
    }

    /// "Last used" changes as soon as the agent notices the approval, a moment after this screen does.
    private func refreshSoon() {
        followUp?.cancel()
        let delays = followUpDelays
        followUp = Task { [weak self] in
            await self?.refresh()
            for delay in delays {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                if Task.isCancelled { return }
                await self?.refresh()
            }
        }
    }

    private func end(with error: Error) {
        let problem = AgentCloudConnectionClient.ClientError.from(error)
        if problem.needsSignIn {
            showSignedOut(problem: problem.errorDescription)
        }
        end(problem.errorDescription ?? "Something went wrong. Try again.")
    }

    private func end(_ message: String) {
        pairingID = nil
        choices = [:]
        pairingProblem = nil
        step = .ended(message)
    }

    private func reset() {
        pairingID = nil
        choices = [:]
        pairingProblem = nil
        failedChecks = 0
        step = .idle
    }

    private func show(listError error: Error) {
        let problem = AgentCloudConnectionClient.ClientError.from(error)
        if problem.needsSignIn {
            showSignedOut(problem: problem == .sessionExpired ? problem.errorDescription : nil)
        } else {
            listProblem = problem.errorDescription
        }
    }

    private func showSignedOut(problem: String?) {
        connections = []
        needsSignIn = true
        listProblem = problem
        hasLoaded = true
    }
}
