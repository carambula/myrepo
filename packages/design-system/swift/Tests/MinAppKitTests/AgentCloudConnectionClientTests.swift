import Foundation
import XCTest
@testable import MinAppKit

private final class StubHTTP: AgentCloudHTTPPerforming, @unchecked Sendable {
    var requests: [URLRequest] = []
    var handler: ((URLRequest) throws -> (Data, URLResponse))?

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        guard let handler else {
            throw URLError(.badServerResponse)
        }
        return try handler(request)
    }
}

private struct StubSession: AgentCloudSessionProviding {
    var isSignedIn: Bool
    var sessionToken: String?
    var baseURL: URL
    var accountURL: URL

    init(
        token: String? = "session-token",
        baseURL: URL = URL(string: "https://min-cloud.example")!
    ) {
        self.sessionToken = token
        self.isSignedIn = token?.isEmpty == false
        self.baseURL = baseURL
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.fragment = "account"
        self.accountURL = components.url!
    }
}

final class AgentCloudConnectionClientTests: XCTestCase {
    func testCreatePostsAppsWriteAndAuthHeader() async throws {
        let http = StubHTTP()
        http.handler = { request in
            guard let bodyData = request.httpBody,
                  let body = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
                  let url = request.url else {
                throw URLError(.badURL)
            }
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(url.absoluteString, "https://min-cloud.example/v1/agent/connections")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer session-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            XCTAssertEqual(body["apps"] as? [String], ["mov"])
            XCTAssertEqual(body["write"] as? Bool, true)
            XCTAssertEqual(body["name"] as? String, "Cursor")
            let payload = """
            {"token":"minagt_abc","connection":{"id":"c1","name":"Cursor","userId":"u1","scopes":["mov.read","mov.write","undo","audit"]},"warning":"Copy now"}
            """.data(using: .utf8)!
            return (payload, HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!)
        }
        let client = AgentCloudConnectionClient(session: StubSession(), http: http)
        let created = try await client.create(name: "Cursor", apps: [.mov], write: true)
        XCTAssertEqual(created.token, "minagt_abc")
        XCTAssertEqual(created.connection.id, "c1")
        XCTAssertEqual(created.connection.scopes.contains("mov.write"), true)
        XCTAssertEqual(http.requests.count, 1)
    }

    func testSignedOutDoesNotHitNetwork() async {
        let http = StubHTTP()
        let client = AgentCloudConnectionClient(session: StubSession(token: nil), http: http)
        do {
            _ = try await client.create(name: "Cursor", apps: [.mov], write: true)
            XCTFail("expected signedOut")
        } catch let error as AgentCloudConnectionClient.ClientError {
            XCTAssertEqual(error, .signedOut)
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testUnauthorizedMapsToSessionExpired() async {
        let http = StubHTTP()
        http.handler = { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
        let client = AgentCloudConnectionClient(session: StubSession(), http: http)
        do {
            _ = try await client.list()
            XCTFail("expected sessionExpired")
        } catch let error as AgentCloudConnectionClient.ClientError {
            XCTAssertEqual(error, .sessionExpired)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testRevokeUsesDelete() async throws {
        let http = StubHTTP()
        http.handler = { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(request.url?.absoluteString, "https://min-cloud.example/v1/agent/connections/c1")
            let payload = #"{"ok":true}"#.data(using: .utf8)!
            return (payload, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let client = AgentCloudConnectionClient(session: StubSession(), http: http)
        try await client.revoke(id: "c1")
    }

    func testMcpConfigIncludesMinAgentURL() {
        let json = AgentCloudConnectionClient.mcpConfig(
            token: "minagt_x",
            baseURL: URL(string: "https://min-cloud-production.up.railway.app/")!
        )
        XCTAssertTrue(json.contains("MIN_AGENT_URL"))
        XCTAssertTrue(json.contains("https://min-cloud-production.up.railway.app"))
        XCTAssertTrue(json.contains("MIN_AGENT_TOKEN"))
        XCTAssertFalse(json.contains("https://min-cloud-production.up.railway.app/"))
    }
}
