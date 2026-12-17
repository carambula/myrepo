import Foundation

/// Models returned by Min Cloud `POST/GET /v1/agent/connections`.
public struct AgentCloudConnection: Identifiable, Hashable, Sendable, Decodable {
    public let id: String
    public let name: String
    public let scopes: [String]
    public let createdAt: Date?
    public let lastUsedAt: Date?
    public let revokedAt: Date?

    public var isRevoked: Bool { revokedAt != nil }
    public var canWrite: Bool { scopes.contains(where: { $0.hasSuffix(".write") }) }
    public var permissionLabel: String { canWrite ? "Read and write" : "Read only" }

    public init(
        id: String,
        name: String,
        scopes: [String],
        createdAt: Date? = nil,
        lastUsedAt: Date? = nil,
        revokedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.scopes = scopes
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.revokedAt = revokedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, scopes
        case createdAt = "created_at"
        case lastUsedAt = "last_used_at"
        case revokedAt = "revoked_at"
    }
}

public struct AgentCloudCreatedConnection: Sendable {
    public let token: String
    public let connection: AgentCloudConnection
    public let warning: String?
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

/// Creates, lists, and revokes Min Cloud agent connections using the user's session.
@MainActor
public final class AgentCloudConnectionClient {
    public enum ClientError: LocalizedError, Equatable, Sendable {
        case signedOut
        case sessionExpired
        case network(String)
        case http(Int, String)
        case decoding

        public var errorDescription: String? {
            switch self {
            case .signedOut:
                return "Sign in to Min Cloud to create agent tokens."
            case .sessionExpired:
                return "Min Cloud session expired — sign in again."
            case .network(let message):
                return message.isEmpty ? "Could not reach Min Cloud." : message
            case .http(_, let message):
                return message.isEmpty ? "Request failed." : message
            case .decoding:
                return "Unexpected response from Min Cloud."
            }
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

    public func create(name: String, apps: [AgentAppID], write: Bool) async throws -> AgentCloudCreatedConnection {
        let body: [String: Any] = [
            "name": name,
            "apps": apps.map(\.rawValue),
            "write": write
        ]
        let data = try await request(
            path: "v1/agent/connections",
            method: "POST",
            body: body,
            expectedStatus: 201
        )
        return try decodeCreated(data)
    }

    public func list() async throws -> [AgentCloudConnection] {
        let data = try await request(path: "v1/agent/connections", method: "GET")
        do {
            return try decoder.decode(ListResponse.self, from: data).connections
        } catch {
            throw ClientError.decoding
        }
    }

    public func revoke(id: String) async throws {
        _ = try await request(path: "v1/agent/connections/\(id)", method: "DELETE")
    }

    /// MCP snippet that points agents at Min Cloud (requires `MIN_AGENT_URL`).
    nonisolated public static func mcpConfig(token: String, baseURL: URL) -> String {
        let origin = normalizedOrigin(baseURL)
        let config: [String: Any] = [
            "mcpServers": [
                "min-apps": [
                    "command": "node",
                    "args": ["packages/agent-kit/src/cli.js", "mcp"],
                    "env": [
                        "MIN_AGENT_TOKEN": token,
                        "MIN_AGENT_URL": origin
                    ]
                ]
            ]
        ]
        let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// Standalone CLI copy text (download `/min-agent.mjs` from Account).
    nonisolated public static func cliSetupText(token: String, baseURL: URL) -> String {
        let origin = normalizedOrigin(baseURL)
        return """
        Download min-agent.mjs from Min Cloud Account, then:

        MIN_AGENT_TOKEN=\(token) MIN_AGENT_URL=\(origin) node min-agent.mjs whoami
        """
    }

    // MARK: - Private

    private struct ListResponse: Decodable {
        let connections: [AgentCloudConnection]
    }

    private struct CreatedResponse: Decodable {
        let token: String
        let connection: CreatedConnectionBody
        let warning: String?
    }

    private struct CreatedConnectionBody: Decodable {
        let id: String
        let name: String
        let userId: String?
        let scopes: [String]
    }

    private var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let date = try? container.decode(Date.self) {
                return date
            }
            let raw = try container.decode(String.self)
            if let date = ISO8601DateFormatter().date(from: raw) {
                return date
            }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date: \(raw)")
        }
        return decoder
    }

    nonisolated private static func normalizedOrigin(_ baseURL: URL) -> String {
        baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func decodeCreated(_ data: Data) throws -> AgentCloudCreatedConnection {
        do {
            let decoded = try decoder.decode(CreatedResponse.self, from: data)
            let connection = AgentCloudConnection(
                id: decoded.connection.id,
                name: decoded.connection.name,
                scopes: decoded.connection.scopes,
                createdAt: Date(),
                lastUsedAt: nil,
                revokedAt: nil
            )
            return AgentCloudCreatedConnection(
                token: decoded.token,
                connection: connection,
                warning: decoded.warning
            )
        } catch {
            throw ClientError.decoding
        }
    }

    private func request(
        path: String,
        method: String,
        body: [String: Any]? = nil,
        expectedStatus: Int? = nil
    ) async throws -> Data {
        guard let token = session.sessionToken, !token.isEmpty else {
            throw ClientError.signedOut
        }
        let origin = Self.normalizedOrigin(session.baseURL)
        guard let url = URL(string: "\(origin)/\(path)") else {
            throw ClientError.network("Could not reach Min Cloud.")
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await http.data(for: request)
        } catch {
            throw ClientError.network(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ClientError.network("Could not reach Min Cloud.")
        }
        if httpResponse.statusCode == 401 {
            throw ClientError.sessionExpired
        }
        let ok: Bool
        if let expectedStatus {
            ok = httpResponse.statusCode == expectedStatus
        } else {
            ok = (200..<300).contains(httpResponse.statusCode)
        }
        guard ok else {
            throw ClientError.http(httpResponse.statusCode, message(from: data))
        }
        return data
    }

    private func message(from data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = json["message"] as? String, !message.isEmpty { return message }
            if let error = json["error"] as? String, !error.isEmpty { return error }
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
