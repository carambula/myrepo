import Foundation

/// How much of one app an agent may use.
public enum AgentAccessLevel: String, Sendable, Hashable, CaseIterable {
    case read
    case write

    public var label: String { self == .write ? "Read and write" : "Read only" }
    var summaryLabel: String { self == .write ? "read and write" : "read" }
}

public struct AgentAppGrant: Identifiable, Hashable, Sendable {
    public let app: AgentAppID
    public let level: AgentAccessLevel

    public var id: String { app.rawValue }

    public init(app: AgentAppID, level: AgentAccessLevel) {
        self.app = app
        self.level = level
    }

    /// Per-app access in the order the apps are listed everywhere else.
    static func list(scopes: [String]) -> [AgentAppGrant] {
        let granted = Set(scopes)
        return AgentAppID.allCases.compactMap { app in
            if granted.contains(app.writeScope) { return AgentAppGrant(app: app, level: .write) }
            if granted.contains(app.readScope) { return AgentAppGrant(app: app, level: .read) }
            return nil
        }
    }

    static func list(levels: [String: String]) -> [AgentAppGrant] {
        AgentAppID.allCases.compactMap { app in
            guard let raw = levels[app.rawValue], let level = AgentAccessLevel(rawValue: raw) else { return nil }
            return AgentAppGrant(app: app, level: level)
        }
    }
}

/// An active agent connection, as listed by `GET /v1/agent/connections`.
public struct AgentCloudConnection: Identifiable, Hashable, Sendable, Decodable {
    public let id: String
    public let name: String
    public let scopes: [String]
    public let createdAt: Date?
    public let lastUsedAt: Date?

    public init(id: String, name: String, scopes: [String], createdAt: Date? = nil, lastUsedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.scopes = scopes
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, scopes
        case createdAt = "created_at"
        case lastUsedAt = "last_used_at"
    }

    public var access: [AgentAppGrant] { AgentAppGrant.list(scopes: scopes) }

    public func grants(_ app: AgentAppID) -> Bool {
        scopes.contains(app.readScope) || scopes.contains(app.writeScope)
    }

    /// "mov min (read and write), pod min (read)"
    public var accessSummary: String {
        let parts = access.map { "\($0.app.displayName) (\($0.level.summaryLabel))" }
        return parts.isEmpty ? "nothing" : parts.joined(separator: ", ")
    }

    /// "Connected Dec 29   Last used 10:52 AM"
    public func statusLine(now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        var parts: [String] = []
        if let createdAt {
            parts.append("Connected \(Self.dayLabel(createdAt, calendar: calendar, locale: locale))")
        }
        if let lastUsedAt {
            let label = calendar.isDate(lastUsedAt, inSameDayAs: now)
                ? Self.timeLabel(lastUsedAt, calendar: calendar, locale: locale)
                : Self.dayLabel(lastUsedAt, calendar: calendar, locale: locale)
            parts.append("Last used \(label)")
        } else {
            parts.append("Not used yet")
        }
        return parts.joined(separator: AgentSecurity.metadataSeparator)
    }

    static func dayLabel(_ date: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        style.locale = locale
        return date.formatted(style)
    }

    static func timeLabel(_ date: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        var style = Date.FormatStyle.dateTime.hour().minute()
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        style.locale = locale
        return date.formatted(style)
    }
}

/// One attempt to connect an agent: a code, then a request to approve.
public struct AgentPairing: Identifiable, Hashable, Sendable, Decodable {
    public enum Status: String, Sendable {
        case waiting, claimed, approved, denied, cancelled, expired
    }

    public struct Agent: Hashable, Sendable {
        public let name: String
        /// Four digits the agent also prints. They differ if someone else used the code.
        public let checkNumber: String
        public let requested: [AgentAppGrant]

        public init(name: String, checkNumber: String, requested: [AgentAppGrant]) {
            self.name = name
            self.checkNumber = checkNumber
            self.requested = requested
        }
    }

    public let id: String
    public let status: Status
    public let expiresAt: Date?
    /// Only present in the reply that starts the pairing.
    public let code: String?
    public let agent: Agent?
    /// The active connection with the same name, which approving will replace.
    public let replaces: AgentCloudConnection?
    public let connection: AgentCloudConnection?
    public let replacedCount: Int

    public init(
        id: String,
        status: Status,
        expiresAt: Date? = nil,
        code: String? = nil,
        agent: Agent? = nil,
        replaces: AgentCloudConnection? = nil,
        connection: AgentCloudConnection? = nil,
        replacedCount: Int = 0
    ) {
        self.id = id
        self.status = status
        self.expiresAt = expiresAt
        self.code = code
        self.agent = agent
        self.replaces = replaces
        self.connection = connection
        self.replacedCount = replacedCount
    }

    enum CodingKeys: String, CodingKey {
        case id, status, expiresAt, code, agent, replaces, connection, replaced
    }

    private struct AgentBody: Decodable {
        let name: String
        let checkNumber: String
        let requested: [String: String]
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        // A status this build doesn't know is treated as over rather than as a broken reply.
        status = Status(rawValue: try container.decode(String.self, forKey: .status)) ?? .cancelled
        expiresAt = try container.decodeIfPresent(Date.self, forKey: .expiresAt)
        code = try container.decodeIfPresent(String.self, forKey: .code)
        if let body = try container.decodeIfPresent(AgentBody.self, forKey: .agent) {
            agent = Agent(
                name: body.name,
                checkNumber: body.checkNumber,
                requested: AgentAppGrant.list(levels: body.requested)
            )
        } else {
            agent = nil
        }
        replaces = try container.decodeIfPresent(AgentCloudConnection.self, forKey: .replaces)
        connection = try container.decodeIfPresent(AgentCloudConnection.self, forKey: .connection)
        replacedCount = try container.decodeIfPresent(Int.self, forKey: .replaced) ?? 0
    }
}

/// Min Cloud's answer to a library upload.
public struct AgentSnapshotReceipt: Equatable, Sendable, Decodable {
    /// When Min Cloud last heard from a device about this library.
    public let refreshedAt: Date
    /// False when the device sent what it sent last time, so the copy was left as it is.
    public let changed: Bool

    enum CodingKeys: String, CodingKey {
        case refreshedAt, changed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        refreshedAt = try container.decode(Date.self, forKey: .refreshedAt)
        changed = try container.decodeIfPresent(Bool.self, forKey: .changed) ?? true
    }
}

/// Injectable transport so unit tests can stub Min Cloud without URLSession.
@MainActor
public protocol AgentCloudHTTPPerforming: AnyObject {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

/// Default URLSession transport. Kept as a class so it can satisfy `AnyObject` HTTP protocols
/// without fighting `Sendable` / default-MainActor app settings.
@MainActor
public final class AgentCloudURLSessionTransport: AgentCloudHTTPPerforming {
    public static let shared = AgentCloudURLSessionTransport()
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

/// The person's side of agent access: sign in, pair with a code, approve, list, revoke.
/// The app never creates, receives or stores an agent token.
@MainActor
public final class AgentCloudConnectionClient {
    public enum ClientError: LocalizedError, Equatable, Sendable {
        case signedOut
        case sessionExpired
        case unreachable
        case server(status: Int, code: String, message: String)
        case decoding

        public var errorDescription: String? {
            switch self {
            case .signedOut:
                return "Sign in to Min Cloud first."
            case .sessionExpired:
                return "Signed out of Min Cloud. Sign in again."
            case .unreachable:
                return "Server unreachable. Try again."
            case .server(let status, _, let message):
                return message.isEmpty ? "Min Cloud had a problem (error \(status)). Try again." : message
            case .decoding:
                return "Min Cloud sent a reply this app doesn't understand. Update the app, then try again."
            }
        }

        public var needsSignIn: Bool {
            self == .signedOut || self == .sessionExpired
        }

        static func from(_ error: Error) -> ClientError {
            (error as? ClientError) ?? .unreachable
        }
    }

    public let session: any AgentCloudSessionProviding
    public let http: any AgentCloudHTTPPerforming

    public init(
        session: (any AgentCloudSessionProviding)? = nil,
        http: (any AgentCloudHTTPPerforming)? = nil
    ) {
        // Resolve defaults in the initializer body — default-argument expressions
        // are nonisolated and cannot touch `@MainActor` `.shared` properties.
        self.session = session ?? AgentCloudUserDefaultsSession.shared
        self.http = http ?? AgentCloudURLSessionTransport.shared
    }

    // MARK: - Connections

    public func list() async throws -> [AgentCloudConnection] {
        try decode(ListResponse.self, from: await request(path: "v1/agent/connections", method: "GET")).connections
    }

    public func revoke(id: String) async throws {
        _ = try await request(path: "v1/agent/connections/\(id)", method: "DELETE")
    }

    // MARK: - Pairing

    /// Get a fresh code. Starting again cancels the last one.
    public func startPairing() async throws -> AgentPairing {
        try decode(AgentPairing.self, from: await request(path: "v1/agent/pairings", method: "POST"))
    }

    public func pairing(id: String) async throws -> AgentPairing {
        try decode(AgentPairing.self, from: await request(path: "v1/agent/pairings/\(id)", method: "GET"))
    }

    /// Approve with the chosen access. Min Cloud refuses more than the agent asked for.
    public func approve(id: String, grants: [AgentAppGrant]) async throws -> AgentPairing {
        let levels = Dictionary(uniqueKeysWithValues: grants.map { ($0.app.rawValue, $0.level.rawValue) })
        let data = try await request(
            path: "v1/agent/pairings/\(id)/approve",
            method: "POST",
            body: ["grants": levels]
        )
        return try decode(AgentPairing.self, from: data)
    }

    /// Deny a request, or cancel a code nobody has used. Either way the code is dead.
    public func deny(id: String) async throws {
        _ = try await request(path: "v1/agent/pairings/\(id)/deny", method: "POST")
    }

    // MARK: - Library copy

    /// Send this device's library for an app agents can only read as a copy.
    /// `library` is the JSON object the app exports.
    public func uploadSnapshot(app: AgentAppID, library: Data) async throws -> AgentSnapshotReceipt {
        var body = Data(#"{"library":"#.utf8)
        body.append(library)
        body.append(Data("}".utf8))
        let data = try await request(path: "v1/agent/snapshots/\(app.rawValue)", method: "PUT", rawBody: body)
        return try decode(AgentSnapshotReceipt.self, from: data)
    }

    // MARK: - Account

    public func signIn(email: String, password: String) async throws {
        try await openSession(path: "v1/auth/login", body: ["email": email, "password": password])
    }

    public func createAccount(email: String, password: String) async throws {
        try await openSession(path: "v1/auth/register", body: ["email": email, "password": password])
    }

    public func signOut() async {
        _ = try? await request(path: "v1/auth/logout", method: "POST")
        session.clearSession()
    }

    // MARK: - Private

    private struct ListResponse: Decodable {
        let connections: [AgentCloudConnection]
    }

    private struct SessionResponse: Decodable {
        struct User: Decodable {
            let email: String?
            let handle: String?
        }
        struct Session: Decodable {
            let token: String
        }
        let user: User
        let session: Session
    }

    private func openSession(path: String, body: [String: Any]) async throws {
        let data = try await request(path: path, method: "POST", body: body, authorized: false)
        let opened = try decode(SessionResponse.self, from: data)
        session.storeSession(token: opened.session.token, handle: opened.user.handle, email: opened.user.email)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try Self.decoder.decode(type, from: data)
        } catch {
            throw ClientError.decoding
        }
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: raw) ?? ISO8601DateFormatter().date(from: raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date: \(raw)")
        }
        return decoder
    }()

    private func request(
        path: String,
        method: String,
        body: [String: Any]? = nil,
        rawBody: Data? = nil,
        authorized: Bool = true
    ) async throws -> Data {
        let origin = session.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(origin)/\(path)") else {
            throw ClientError.unreachable
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if authorized {
            guard let token = session.sessionToken, !token.isEmpty else {
                throw ClientError.signedOut
            }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let payload = try rawBody ?? body.map({ try JSONSerialization.data(withJSONObject: $0) }) {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = payload
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await http.data(for: request)
        } catch {
            throw ClientError.unreachable
        }
        guard let reply = response as? HTTPURLResponse else {
            throw ClientError.unreachable
        }
        if authorized, reply.statusCode == 401 {
            throw ClientError.sessionExpired
        }
        guard (200..<300).contains(reply.statusCode) else {
            let (code, message) = Self.failure(from: data)
            throw ClientError.server(status: reply.statusCode, code: code, message: message)
        }
        return data
    }

    /// Agent routes send `{error: code, message: sentence}`; account routes send `{error: sentence}`.
    /// Anything else, such as a proxy's error page, is not worth showing.
    private static func failure(from data: Data) -> (code: String, message: String) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ("", "")
        }
        let error = json["error"] as? String ?? ""
        if let message = json["message"] as? String, !message.isEmpty {
            return (error, message)
        }
        return ("", error)
    }
}
