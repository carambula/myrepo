import Foundation

/// Keeps Min Cloud's copy of a device-only app's library current.
///
/// vid, cyc, spin and fit min keep their library on the device, so agents read a copy.
/// The copy leaves the device only while a connected agent has access to this app, and
/// only when it changed or Min Cloud has not heard from this device for a while.
@MainActor
public final class AgentSnapshotUploader: ObservableObject {
    public enum State: Equatable, Sendable {
        case unknown
        case signedOut
        /// No connected agent has access to this app, so nothing is sent.
        case notShared
        case sending
        /// Min Cloud has what this device had at this time.
        case current(Date)
        case failed(String)
    }

    @Published public private(set) var state: State = .unknown

    public let app: AgentAppID
    private let client: AgentCloudConnectionClient
    private let defaults: UserDefaults
    private let now: () -> Date
    private let confirmEvery: TimeInterval
    private let checkEvery: TimeInterval
    private var isRunning = false
    private var foundNoAccessAt: Date?

    private static var sharedUploaders: [AgentAppID: AgentSnapshotUploader] = [:]

    /// One uploader per app, so the settings screen and the app's root view agree on what was sent.
    public static func shared(for app: AgentAppID) -> AgentSnapshotUploader {
        if let uploader = sharedUploaders[app] { return uploader }
        let uploader = AgentSnapshotUploader(app: app, client: AgentCloudConnectionClient())
        sharedUploaders[app] = uploader
        return uploader
    }

    /// - Parameters:
    ///   - confirmEvery: An unchanged library is sent again after this long, so "last refreshed" stays honest.
    ///   - checkEvery: How long "no agent has access" is trusted before asking Min Cloud again.
    public init(
        app: AgentAppID,
        client: AgentCloudConnectionClient,
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        confirmEvery: TimeInterval = 60 * 60,
        checkEvery: TimeInterval = 10 * 60
    ) {
        self.app = app
        self.client = client
        self.defaults = defaults
        self.now = now
        self.confirmEvery = confirmEvery
        self.checkEvery = checkEvery
    }

    /// Send the library if a connected agent can use it and Min Cloud's copy is out of date.
    ///
    /// - Parameters:
    ///   - connections: The current list, when the caller already has it. Otherwise it is fetched when needed.
    ///   - force: Send even if nothing changed. Still sends nothing when no agent has access.
    public func sync(
        exporter: AgentLibraryExporting,
        connections: [AgentCloudConnection]? = nil,
        force: Bool = false
    ) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        state = await run(exporter: exporter, connections: connections, force: force)
    }

    /// One line for the settings screen.
    public func statusLine(calendar: Calendar = .current, locale: Locale = .current) -> String {
        switch state {
        case .unknown:
            return "Checking…"
        case .signedOut:
            return "Not sent. Sign in to Min Cloud first."
        case .notShared:
            return "Not sent. No connected agent has access to \(app.displayName)."
        case .sending:
            return "Sending…"
        case .current(let date):
            let label = calendar.isDate(date, inSameDayAs: now())
                ? AgentCloudConnection.timeLabel(date, calendar: calendar, locale: locale)
                : AgentCloudConnection.dayLabel(date, calendar: calendar, locale: locale)
            return "Sent \(label)"
        case .failed(let message):
            return "Not sent. \(message)"
        }
    }

    // MARK: - Private

    private func run(
        exporter: AgentLibraryExporting,
        connections: [AgentCloudConnection]?,
        force: Bool
    ) async -> State {
        guard client.session.isSignedIn else { return .signedOut }

        if let connections {
            guard hasAccess(connections) else { return .notShared }
        } else if !force, let foundNoAccessAt, now().timeIntervalSince(foundNoAccessAt) < checkEvery {
            // Recently told no agent has access: don't read the library just to not send it.
            return .notShared
        }

        let library: Data
        do {
            library = try Self.canonical(exporter.exportLibraryJSON())
        } catch {
            return .failed("Couldn't read the \(app.displayName) library on this device.")
        }
        let fingerprint = self.fingerprint(of: library)

        if !force, let sentAt, sentFingerprint == fingerprint, now().timeIntervalSince(sentAt) < confirmEvery {
            return .current(sentAt)
        }

        if connections == nil {
            do {
                guard hasAccess(try await client.list()) else { return .notShared }
            } catch {
                return failed(error)
            }
        }

        state = .sending
        do {
            let receipt = try await client.uploadSnapshot(app: app, library: library)
            defaults.set(fingerprint, forKey: fingerprintKey)
            defaults.set(receipt.refreshedAt.timeIntervalSince1970, forKey: sentAtKey)
            return .current(receipt.refreshedAt)
        } catch {
            return failed(error)
        }
    }

    private func hasAccess(_ connections: [AgentCloudConnection]) -> Bool {
        let granted = connections.contains { $0.grants(app) }
        foundNoAccessAt = granted ? nil : now()
        return granted
    }

    private func failed(_ error: Error) -> State {
        let failure = AgentCloudConnectionClient.ClientError.from(error)
        return failure.needsSignIn ? .signedOut : .failed(failure.localizedDescription)
    }

    /// The same bytes for the same library, whatever order the app wrote its keys in.
    static func canonical(_ data: Data) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: data)
        guard object is [String: Any] else {
            throw AgentCloudConnectionClient.ClientError.decoding
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// Changes with the server and the account as well as the content, so signing in
    /// somewhere else sends the library there instead of assuming it already arrived.
    private func fingerprint(of library: Data) -> String {
        let account = client.session.accountLabel ?? ""
        let content = String(decoding: library, as: UTF8.self)
        return AgentSecurity.sha256Hex("\(client.session.baseURL.absoluteString)\n\(account)\n\(content)")
    }

    private var fingerprintKey: String { "agent.snapshot.\(app.rawValue).fingerprint" }
    private var sentAtKey: String { "agent.snapshot.\(app.rawValue).sentAt" }

    private var sentFingerprint: String? { defaults.string(forKey: fingerprintKey) }

    private var sentAt: Date? {
        let seconds = defaults.double(forKey: sentAtKey)
        return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
    }
}
