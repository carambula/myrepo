import Foundation
import XCTest
@testable import MinAppKit

/// Stands in for Min Cloud. Replies come from `routes` ("GET /v1/agent/connections"),
/// and a request with no route fails the way an unreachable server does.
@MainActor
final class StubHTTP: AgentCloudHTTPPerforming {
    struct Reply {
        var status = 200
        var body = "{}"
    }

    var requests: [URLRequest] = []
    var routes: [String: Reply] = [:]

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        guard let url = request.url, let reply = routes[Self.key(request)] else {
            throw URLError(.cannotConnectToHost)
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
        return (Data(reply.body.utf8), response)
    }

    func on(_ route: String, status: Int = 200, _ body: String = "{}") {
        routes[route] = Reply(status: status, body: body)
    }

    func sent(_ route: String) -> [URLRequest] {
        requests.filter { Self.key($0) == route }
    }

    func json(_ request: URLRequest) -> [String: Any] {
        guard let data = request.httpBody,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    private static func key(_ request: URLRequest) -> String {
        "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
    }
}

@MainActor
final class StubSession: AgentCloudSessionProviding {
    var sessionToken: String?
    var baseURL: URL
    var accountLabel: String?

    init(token: String? = "session-token", baseURL: URL = URL(string: "https://min-cloud.example")!) {
        self.sessionToken = token
        self.baseURL = baseURL
    }

    func storeSession(token: String, handle: String?, email: String?) {
        sessionToken = token
        accountLabel = email ?? handle
    }

    func clearSession() {
        sessionToken = nil
        accountLabel = nil
    }
}

enum Fixture {
    static func connection(
        id: String = "c1",
        name: String = "Tobo",
        scopes: [String] = ["audit", "mov.read", "pod.read", "undo", "mov.write"],
        lastUsed: String? = nil
    ) -> String {
        let scopeList = scopes.map { "\"\($0)\"" }.joined(separator: ",")
        let used = lastUsed.map { "\"\($0)\"" } ?? "null"
        return """
        {"id":"\(id)","name":"\(name)","scopes":[\(scopeList)],"access":{},\
        "created_at":"2026-12-29T16:40:00.000Z","last_used_at":\(used)}
        """
    }

    static func connections(_ items: String...) -> String {
        "{\"connections\":[\(items.joined(separator: ","))]}"
    }

    static let started = """
    {"id":"p1","status":"waiting","expiresAt":"2026-12-29T17:00:00.000Z","agent":null,"replaces":null,\
    "connection":null,"code":"K7QM-2XRP"}
    """

    static let waiting = """
    {"id":"p1","status":"waiting","expiresAt":"2026-12-29T17:00:00.000Z","agent":null,"replaces":null,"connection":null}
    """

    static func claimed(replaces: String = "null") -> String {
        """
        {"id":"p1","status":"claimed","expiresAt":"2026-12-29T17:05:00.000Z",\
        "agent":{"name":"Tobo","checkNumber":"0482","requested":{"mov":"write","pod":"write","vid":"write"}},\
        "replaces":\(replaces),"connection":null}
        """
    }

    static func approved(replaced: Int = 0) -> String {
        """
        {"id":"p1","status":"approved","expiresAt":"2026-12-29T17:05:00.000Z",\
        "agent":{"name":"Tobo","checkNumber":"0482","requested":{"mov":"write","pod":"write","vid":"write"}},\
        "replaces":null,"connection":\(connection(id: "c2")),"replaced":\(replaced)}
        """
    }

    static func ended(_ status: String) -> String {
        "{\"id\":\"p1\",\"status\":\"\(status)\",\"expiresAt\":\"2026-12-29T17:00:00.000Z\",\"agent\":null,\"replaces\":null,\"connection\":null}"
    }

    static func failure(_ code: String, _ message: String) -> String {
        "{\"error\":\"\(code)\",\"message\":\"\(message)\"}"
    }
}
