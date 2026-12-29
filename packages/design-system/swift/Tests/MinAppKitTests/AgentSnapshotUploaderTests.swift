import Foundation
import XCTest
@testable import MinAppKit

@MainActor
private final class StubLibrary: AgentLibraryExporting {
    var json = #"{"timers":[{"id":"t1","title":"Tabata","reps":8}]}"#
    var fails = false
    var exports = 0

    func exportLibraryJSON() throws -> Data {
        exports += 1
        if fails { throw URLError(.cannotOpenFile) }
        return Data(json.utf8)
    }

    func undoLastAgentWrite() throws -> String { "" }
}

@MainActor
final class AgentSnapshotUploaderTests: XCTestCase {
    private let list = "GET /v1/agent/connections"
    private let upload = "PUT /v1/agent/snapshots/fit"
    private let fitAccess = Fixture.connections(Fixture.connection(scopes: ["audit", "undo", "fit.read"]))
    private let movOnly = Fixture.connections(Fixture.connection(scopes: ["audit", "undo", "mov.read"]))

    private var clock = Date(timeIntervalSince1970: 1_798_560_000)
    private var suite = ""

    override func setUp() async throws {
        suite = "AgentSnapshotUploaderTests.\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    private func receipt(_ at: String = "2026-12-29T16:52:00.000Z", changed: Bool = true) -> String {
        "{\"ok\":true,\"app\":\"fit\",\"changed\":\(changed),\"refreshedAt\":\"\(at)\"}"
    }

    private func make(
        token: String? = "session-token"
    ) -> (uploader: AgentSnapshotUploader, http: StubHTTP, session: StubSession, library: StubLibrary) {
        let http = StubHTTP()
        let session = StubSession(token: token)
        session.accountLabel = "m@example.com"
        let uploader = AgentSnapshotUploader(
            app: .fit,
            client: AgentCloudConnectionClient(session: session, http: http),
            defaults: UserDefaults(suiteName: suite)!,
            now: { [unowned self] in self.clock }
        )
        return (uploader, http, session, StubLibrary())
    }

    func testSendsTheLibraryWhenAnAgentHasAccess() async throws {
        let (uploader, http, _, library) = make()
        http.on(list, fitAccess)
        http.on(upload, receipt())

        await uploader.sync(exporter: library)

        let request = try XCTUnwrap(http.sent(upload).first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer session-token")
        let sent = try XCTUnwrap(http.json(request)["library"] as? [String: Any])
        let timers = try XCTUnwrap(sent["timers"] as? [[String: Any]])
        XCTAssertEqual(timers.first?["title"] as? String, "Tabata")
        guard case .current(let date) = uploader.state else {
            return XCTFail("Expected the copy to be current, got \(uploader.state)")
        }
        XCTAssertEqual(date.timeIntervalSince1970, 1_798_563_120, accuracy: 1)
    }

    func testSendsNothingWhenNoAgentHasAccessToThisApp() async {
        let (uploader, http, _, library) = make()
        http.on(list, movOnly)
        http.on(upload, receipt())

        await uploader.sync(exporter: library)

        XCTAssertEqual(uploader.state, .notShared)
        XCTAssertTrue(http.sent(upload).isEmpty)
        XCTAssertEqual(uploader.statusLine(), "Not sent. No connected agent has access to fit min.")
    }

    func testDoesNotKeepAskingWhetherAnAgentHasAccess() async {
        let (uploader, http, _, library) = make()
        http.on(list, movOnly)

        await uploader.sync(exporter: library)
        await uploader.sync(exporter: library)
        XCTAssertEqual(http.sent(list).count, 1)
        XCTAssertEqual(library.exports, 1)

        clock.addTimeInterval(11 * 60)
        await uploader.sync(exporter: library)
        XCTAssertEqual(http.sent(list).count, 2)
    }

    func testSignedOutSendsNothingAndCallsNothing() async {
        let (uploader, http, _, library) = make(token: nil)

        await uploader.sync(exporter: library)

        XCTAssertEqual(uploader.state, .signedOut)
        XCTAssertTrue(http.requests.isEmpty)
        XCTAssertEqual(library.exports, 0)
    }

    func testUnchangedLibraryIsNotSentAgain() async {
        let (uploader, http, _, library) = make()
        http.on(list, fitAccess)
        http.on(upload, receipt())
        await uploader.sync(exporter: library)
        let calls = http.requests.count

        // Same content with the keys in another order is still the same library.
        library.json = #"{"timers":[{"reps":8,"title":"Tabata","id":"t1"}]}"#
        await uploader.sync(exporter: library)

        XCTAssertEqual(http.requests.count, calls)
        guard case .current = uploader.state else {
            return XCTFail("Expected the copy to be current, got \(uploader.state)")
        }
    }

    func testChangedLibraryIsSentAgain() async {
        let (uploader, http, _, library) = make()
        http.on(list, fitAccess)
        http.on(upload, receipt())
        await uploader.sync(exporter: library)

        library.json = #"{"timers":[{"id":"t1","title":"Tabata","reps":10}]}"#
        await uploader.sync(exporter: library)

        XCTAssertEqual(http.sent(upload).count, 2)
    }

    func testUnchangedLibraryIsConfirmedAfterAnHour() async {
        let (uploader, http, _, library) = make()
        http.on(list, fitAccess)
        http.on(upload, receipt("2026-12-29T16:00:00.000Z"))
        clock = Date(timeIntervalSince1970: 1_798_560_000)
        await uploader.sync(exporter: library)

        clock.addTimeInterval(59 * 60)
        await uploader.sync(exporter: library)
        XCTAssertEqual(http.sent(upload).count, 1)

        clock.addTimeInterval(2 * 60)
        http.on(upload, receipt("2026-12-29T17:01:00.000Z", changed: false))
        await uploader.sync(exporter: library)
        XCTAssertEqual(http.sent(upload).count, 2)
    }

    func testSendNowSendsEvenWhenNothingChanged() async {
        let (uploader, http, _, library) = make()
        http.on(list, fitAccess)
        http.on(upload, receipt())
        await uploader.sync(exporter: library)

        await uploader.sync(exporter: library, force: true)

        XCTAssertEqual(http.sent(upload).count, 2)
    }

    func testAnotherAccountGetsItsOwnCopy() async {
        let (uploader, http, session, library) = make()
        http.on(list, fitAccess)
        http.on(upload, receipt())
        await uploader.sync(exporter: library)

        session.storeSession(token: "other-session", handle: nil, email: "someone@example.com")
        await uploader.sync(exporter: library)

        XCTAssertEqual(http.sent(upload).count, 2)
        XCTAssertEqual(http.sent(upload).last?.value(forHTTPHeaderField: "Authorization"), "Bearer other-session")
    }

    func testAKnownListOfConnectionsIsNotFetchedAgain() async {
        let (uploader, http, _, library) = make()
        http.on(upload, receipt())
        let tobo = AgentCloudConnection(id: "c1", name: "Tobo", scopes: ["fit.read"])

        await uploader.sync(exporter: library, connections: [tobo])

        XCTAssertTrue(http.sent(list).isEmpty)
        XCTAssertEqual(http.sent(upload).count, 1)
    }

    func testRevokingTheLastAgentWithAccessStopsSending() async {
        let (uploader, http, _, library) = make()
        http.on(upload, receipt())
        let tobo = AgentCloudConnection(id: "c1", name: "Tobo", scopes: ["fit.read"])
        await uploader.sync(exporter: library, connections: [tobo])

        library.json = #"{"timers":[]}"#
        await uploader.sync(exporter: library, connections: [])

        XCTAssertEqual(uploader.state, .notShared)
        XCTAssertEqual(http.sent(upload).count, 1)
    }

    func testUnreachableServerSaysSoAndTheNextTrySends() async {
        let (uploader, http, _, library) = make()
        http.on(list, fitAccess)

        await uploader.sync(exporter: library)
        XCTAssertEqual(uploader.state, .failed("Server unreachable. Try again."))
        XCTAssertEqual(uploader.statusLine(), "Not sent. Server unreachable. Try again.")

        http.on(upload, receipt())
        await uploader.sync(exporter: library)
        guard case .current = uploader.state else {
            return XCTFail("Expected the copy to be current, got \(uploader.state)")
        }
    }

    func testDeadSessionSaysSignedOut() async {
        let (uploader, http, _, library) = make()
        http.on(list, status: 401, #"{"error":"Sign in required."}"#)

        await uploader.sync(exporter: library)

        XCTAssertEqual(uploader.state, .signedOut)
        XCTAssertEqual(uploader.statusLine(), "Not sent. Sign in to Min Cloud first.")
    }

    func testServerRefusalIsShownInItsOwnWords() async {
        let (uploader, http, _, library) = make()
        http.on(list, fitAccess)
        http.on(upload, status: 400, Fixture.failure("invalid_input", "Missing or duplicate identifier in timers."))

        await uploader.sync(exporter: library)

        XCTAssertEqual(uploader.state, .failed("Missing or duplicate identifier in timers."))
    }

    func testLibraryThatCannotBeReadSaysSo() async {
        let (uploader, http, _, library) = make()
        http.on(list, fitAccess)
        library.fails = true

        await uploader.sync(exporter: library)

        XCTAssertEqual(uploader.state, .failed("Couldn't read the fit min library on this device."))
        XCTAssertTrue(http.sent(upload).isEmpty)
    }

    func testStatusLineShowsTheTimeTodayAndTheDayOtherwise() async {
        let (uploader, http, _, library) = make()
        http.on(list, fitAccess)
        http.on(upload, receipt("2026-12-29T16:52:00.000Z"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        let locale = Locale(identifier: "en_US")

        clock = Date(timeIntervalSince1970: 1_798_563_180)
        await uploader.sync(exporter: library)
        XCTAssertEqual(
            uploader.statusLine(calendar: calendar, locale: locale).replacingOccurrences(of: "\u{202F}", with: " "),
            "Sent 10:52 AM"
        )

        clock.addTimeInterval(24 * 60 * 60)
        XCTAssertEqual(uploader.statusLine(calendar: calendar, locale: locale), "Sent Dec 29")
    }
}
