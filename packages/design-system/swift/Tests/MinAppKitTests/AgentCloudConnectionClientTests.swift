import Foundation
import XCTest
@testable import MinAppKit

@MainActor
final class AgentCloudConnectionClientTests: XCTestCase {
    private typealias ClientError = AgentCloudConnectionClient.ClientError

    private func failure(_ work: () async throws -> Void) async -> ClientError? {
        do {
            try await work()
            return nil
        } catch {
            return error as? ClientError
        }
    }

    func testListSendsSessionAndReadsAccess() async throws {
        let http = StubHTTP()
        http.on("GET /v1/agent/connections", Fixture.connections(
            Fixture.connection(lastUsed: "2026-12-29T16:52:00Z")
        ))
        let client = AgentCloudConnectionClient(session: StubSession(), http: http)

        let connections = try await client.list()

        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://min-cloud.example/v1/agent/connections")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer session-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        let tobo = try XCTUnwrap(connections.first)
        XCTAssertEqual(tobo.accessSummary, "mov min (read and write), pod min (read)")
        XCTAssertTrue(tobo.grants(.pod))
        XCTAssertFalse(tobo.grants(.fit))
        XCTAssertNotNil(tobo.createdAt)
        XCTAssertNotNil(tobo.lastUsedAt)
    }

    func testStatusLineUsesThreeSpacesAndTodayShowsTheTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Chicago"))
        let locale = Locale(identifier: "en_US")
        let formatter = ISO8601DateFormatter()
        let connected = try XCTUnwrap(formatter.date(from: "2026-12-29T16:40:00Z"))
        let used = try XCTUnwrap(formatter.date(from: "2026-12-29T16:52:00Z"))
        let nextDay = try XCTUnwrap(formatter.date(from: "2026-12-30T18:00:00Z"))
        func line(_ connection: AgentCloudConnection, now: Date) -> String {
            connection.statusLine(now: now, calendar: calendar, locale: locale)
                .replacingOccurrences(of: "\u{202F}", with: " ")
        }

        let fresh = AgentCloudConnection(id: "c1", name: "Tobo", scopes: [], createdAt: connected)
        XCTAssertEqual(line(fresh, now: used), "Connected Dec 29   Not used yet")

        let active = AgentCloudConnection(id: "c1", name: "Tobo", scopes: [], createdAt: connected, lastUsedAt: used)
        XCTAssertEqual(line(active, now: used), "Connected Dec 29   Last used 10:52 AM")
        XCTAssertEqual(line(active, now: nextDay), "Connected Dec 29   Last used Dec 29")
        XCTAssertFalse(line(active, now: used).contains("·"))
    }

    func testSignedOutDoesNotHitNetwork() async {
        let http = StubHTTP()
        let client = AgentCloudConnectionClient(session: StubSession(token: nil), http: http)

        let error = await failure { _ = try await client.startPairing() }

        XCTAssertEqual(error, .signedOut)
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testDeadSessionAndDeadServerReadDifferently() async {
        let http = StubHTTP()
        let client = AgentCloudConnectionClient(session: StubSession(), http: http)

        let unreachable = await failure { _ = try await client.list() }
        XCTAssertEqual(unreachable?.errorDescription, "Server unreachable. Try again.")

        http.on("GET /v1/agent/connections", status: 401, #"{"error":"Sign in required."}"#)
        let expired = await failure { _ = try await client.list() }
        XCTAssertEqual(expired?.errorDescription, "Signed out of Min Cloud. Sign in again.")

        http.on("GET /v1/agent/connections", status: 502, "<html>Bad gateway</html>")
        let broken = await failure { _ = try await client.list() }
        XCTAssertEqual(broken?.errorDescription, "Min Cloud had a problem (error 502). Try again.")

        http.on("GET /v1/agent/connections", #"{"unexpected":true}"#)
        let strange = await failure { _ = try await client.list() }
        XCTAssertEqual(strange, .decoding)
    }

    func testPairingRepliesDecode() async throws {
        let http = StubHTTP()
        http.on("POST /v1/agent/pairings", status: 201, Fixture.started)
        http.on("GET /v1/agent/pairings/p1", Fixture.claimed(replaces: Fixture.connection()))
        let client = AgentCloudConnectionClient(session: StubSession(), http: http)

        let started = try await client.startPairing()
        XCTAssertEqual(started.code, "K7QM-2XRP")
        XCTAssertEqual(started.status, .waiting)
        XCTAssertNotNil(started.expiresAt)
        XCTAssertNil(started.agent)

        let claimed = try await client.pairing(id: "p1")
        XCTAssertEqual(claimed.status, .claimed)
        XCTAssertEqual(claimed.agent?.name, "Tobo")
        XCTAssertEqual(claimed.agent?.checkNumber, "0482")
        XCTAssertEqual(claimed.agent?.requested, [
            AgentAppGrant(app: .mov, level: .write),
            AgentAppGrant(app: .pod, level: .write),
            AgentAppGrant(app: .vid, level: .write)
        ])
        XCTAssertEqual(claimed.replaces?.name, "Tobo")
        XCTAssertNil(claimed.code)
    }

    func testApproveSendsOnlyTheChosenAccess() async throws {
        let http = StubHTTP()
        http.on("POST /v1/agent/pairings/p1/approve", Fixture.approved(replaced: 1))
        let client = AgentCloudConnectionClient(session: StubSession(), http: http)

        let approved = try await client.approve(id: "p1", grants: [
            AgentAppGrant(app: .mov, level: .write),
            AgentAppGrant(app: .pod, level: .read)
        ])

        let body = http.json(try XCTUnwrap(http.requests.first))
        XCTAssertEqual(body["grants"] as? [String: String], ["mov": "write", "pod": "read"])
        XCTAssertEqual(approved.status, .approved)
        XCTAssertEqual(approved.replacedCount, 1)
        XCTAssertEqual(approved.connection?.id, "c2")
    }

    func testServerSentenceIsShownAsWritten() async {
        let http = StubHTTP()
        http.on("POST /v1/agent/pairings/p1/approve", status: 410,
                Fixture.failure("code_expired", "This request expired. Start again to get a new code."))
        let client = AgentCloudConnectionClient(session: StubSession(), http: http)

        let error = await failure { _ = try await client.approve(id: "p1", grants: []) }

        XCTAssertEqual(error, .server(
            status: 410, code: "code_expired", message: "This request expired. Start again to get a new code."
        ))
        XCTAssertEqual(error?.errorDescription, "This request expired. Start again to get a new code.")
    }

    func testRevokeAndDenyUseTheirRoutes() async throws {
        let http = StubHTTP()
        http.on("DELETE /v1/agent/connections/c1", #"{"ok":true}"#)
        http.on("POST /v1/agent/pairings/p1/deny", Fixture.ended("denied"))
        let client = AgentCloudConnectionClient(session: StubSession(), http: http)

        try await client.revoke(id: "c1")
        try await client.deny(id: "p1")

        XCTAssertEqual(http.sent("DELETE /v1/agent/connections/c1").count, 1)
        XCTAssertEqual(http.sent("POST /v1/agent/pairings/p1/deny").count, 1)
    }

    func testSignInStoresTheSessionAndSignOutClearsIt() async throws {
        let http = StubHTTP()
        let session = StubSession(token: nil)
        http.on("POST /v1/auth/login", """
        {"user":{"id":"u1","email":"m@example.com","handle":"m","displayName":"M"},\
        "session":{"token":"fresh-session","expiresAt":"2027-01-28T00:00:00.000Z"}}
        """)
        http.on("POST /v1/auth/logout", #"{"ok":true}"#)
        let client = AgentCloudConnectionClient(session: session, http: http)

        try await client.signIn(email: "m@example.com", password: "correct-horse-1")

        let login = try XCTUnwrap(http.requests.first)
        XCTAssertNil(login.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(http.json(login)["email"] as? String, "m@example.com")
        XCTAssertEqual(session.sessionToken, "fresh-session")
        XCTAssertEqual(session.accountLabel, "m@example.com")

        await client.signOut()

        XCTAssertEqual(http.sent("POST /v1/auth/logout").first?.value(forHTTPHeaderField: "Authorization"),
                       "Bearer fresh-session")
        XCTAssertNil(session.sessionToken)
    }

    func testWrongPasswordIsNotMistakenForAnExpiredSession() async {
        let http = StubHTTP()
        let session = StubSession(token: nil)
        http.on("POST /v1/auth/login", status: 401, #"{"error":"Invalid email or password."}"#)
        let client = AgentCloudConnectionClient(session: session, http: http)

        let error = await failure { try await client.signIn(email: "m@example.com", password: "wrong-password") }

        XCTAssertEqual(error?.errorDescription, "Invalid email or password.")
        XCTAssertEqual(error?.needsSignIn, false)
        XCTAssertNil(session.sessionToken)
    }

    func testDefaultsSessionSharesKeysWithTheAppsOwnAccountScreens() throws {
        let suite = "AgentCloudSessionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = AgentCloudUserDefaultsSession(defaults: defaults)

        XCTAssertFalse(session.isSignedIn)
        XCTAssertEqual(session.baseURL, AgentCloudUserDefaultsSession.defaultBaseURL)

        session.storeSession(token: "session-token", handle: "m", email: "m@example.com")
        XCTAssertEqual(defaults.string(forKey: "mincloud.token"), "session-token")
        XCTAssertEqual(session.accountLabel, "m@example.com")
        XCTAssertTrue(session.isSignedIn)

        session.clearSession()
        XCTAssertNil(defaults.string(forKey: "mincloud.token"))
        XCTAssertNil(session.accountLabel)
    }
}
