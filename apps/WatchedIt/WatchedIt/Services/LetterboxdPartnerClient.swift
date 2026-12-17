import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct LetterboxdPartnerStatus: Decodable {
    let enabled, connected, paused, needsReconnect: Bool
    let memberId, username, lastSyncAt: String?
    let pendingChanges: Int
    let capabilities, twoWay: Set<String>
    let revoked: Bool?

    var active: Bool {
        enabled && connected && !paused && !needsReconnect && memberId?.isEmpty == false
    }

    func allows(_ capability: String) -> Bool {
        active && capabilities.contains(capability)
    }

    var account: String {
        [username.map { "@\($0)" }, memberId].compactMap { $0 }.joined(separator: "   ")
    }
}

struct LetterboxdAuthorization: Decodable {
    let authorizationUrl, redirectUri: URL
    let state: String

    func validate() throws {
        guard authorizationUrl.scheme == "https", authorizationUrl.host == "api.letterboxd.com",
              authorizationUrl.user == nil, authorizationUrl.password == nil, authorizationUrl.port == nil,
              redirectUri.user == nil, redirectUri.password == nil, redirectUri.port == nil,
              redirectUri.query == nil, redirectUri.fragment == nil, !state.isEmpty,
              let scheme = redirectUri.scheme, scheme == "https" || scheme.contains(".")
        else { throw PartnerError.authorization }
    }

    func exchangeFields(_ callback: URL) throws -> [String: String] {
        guard var parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              let items = parts.queryItems else { throw PartnerError.authorization }
        parts.query = nil
        let codes = items.filter { $0.name == "code" }
        let states = items.filter { $0.name == "state" }
        guard parts.url == redirectUri, !items.contains(where: { $0.name == "error" }),
              states.count == 1, states.first?.value == state,
              codes.count == 1, let code = codes.first?.value, !code.isEmpty
        else { throw PartnerError.authorization }
        return ["state": state, "code": code]
    }
}

enum PartnerError: LocalizedError {
    case session, authorization, invalidResponse, inactive, storage
    case server(Int, String)

    var errorDescription: String? {
        switch self {
        case .session, .server(401, _): "Sign in to Min Cloud again."
        case .authorization: "Couldn’t verify the Letterboxd sign-in. Start a new connection."
        case .invalidResponse: "Min Cloud returned an unexpected response. Refresh before continuing."
        case .inactive: "Refresh your connection and check Letterboxd permissions."
        case .storage: "Couldn’t access pending changes on this device. Unlock the device and refresh."
        case .server(400, _): "Check the fields and Letterboxd IDs."
        case .server(403, _): "Letterboxd hasn’t granted this permission."
        case .server(409, "uncertain"): "Delivery is uncertain. Check Letterboxd before making another change."
        case .server(409, _): "The record or connection changed. Check the latest version before continuing."
        default: "Letterboxd is unavailable through Min Cloud. Try again later."
        }
    }
}

/// No shared cache, cookies or redirects for private reads and authorization codes.
/// Completion-handler form (not async): swift-frontend crashes in SILGen on the
/// async delegate witness during Release archive builds (Swift 6.4, Dec 2026).
private final class PartnerSessionDelegate: NSObject, URLSessionTaskDelegate {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                willPerformHTTPRedirection response: HTTPURLResponse,
                                newRequest request: URLRequest,
                                completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
struct LetterboxdPartnerClient {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: PartnerSessionDelegate(), delegateQueue: nil)
    }()

    // Bind the whole interaction (including the browser round trip) to one Min Cloud session.
    let base = MinCloudSettings.baseURL
    private let token = MinCloudSettings.token
    let owner = MinCloudSettings.email ?? MinCloudSettings.handle

    var current: Bool {
        token?.isEmpty == false && token == MinCloudSettings.token && base == MinCloudSettings.baseURL
    }

    func post<Body: Encodable, Response: Decodable>(_ path: String, _ body: Body) async throws -> Response {
        try await request(path, body: JSONEncoder().encode(body))
    }

    func request<Response: Decodable>(_ path: String, query: [String: String] = [:],
                                      body: Data? = nil) async throws -> Response {
        guard current, let token else { throw PartnerError.session }
        guard var url = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw PartnerError.invalidResponse
        }
        url.path = "/v1/mov/letterboxd/" + path
        url.queryItems = query.isEmpty ? nil : query.map { URLQueryItem(name: $0.key, value: $0.value) }
        // Express interprets an unescaped plus as a space. Cursors are opaque.
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let endpoint = url.url else { throw PartnerError.invalidResponse }
        var request = URLRequest(url: endpoint)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (data, response) = try await Self.session.data(for: request)
        guard current else { throw PartnerError.session }
        guard let http = response as? HTTPURLResponse else { throw PartnerError.invalidResponse }
        let decoder = JSONDecoder()
        guard (200..<300).contains(http.statusCode) else {
            let code = try? decoder.decode([String: String].self, from: data)["error"]
            throw PartnerError.server(http.statusCode, code ?? "")
        }
        guard let result = try? decoder.decode(Response.self, from: data) else { throw PartnerError.invalidResponse }
        return result
    }
}
