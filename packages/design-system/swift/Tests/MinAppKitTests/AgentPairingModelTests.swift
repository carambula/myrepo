import Foundation
import XCTest
@testable import MinAppKit

@MainActor
final class AgentPairingModelTests: XCTestCase {
    private let list = "GET /v1/agent/connections"
    private let start = "POST /v1/agent/pairings"
    private let status = "GET /v1/agent/pairings/p1"
    private let approve = "POST /v1/agent/pairings/p1/approve"
    private let deny = "POST /v1/agent/pairings/p1/deny"

    private func makeModel(
        token: String? = "session-token"
    ) -> (model: AgentPairingModel, http: StubHTTP, session: StubSession) {
        let http = StubHTTP()
        let session = StubSession(token: token)
        let client = AgentCloudConnectionClient(session: session, http: http)
        return (AgentPairingModel(client: client, pollInterval: 0.01, followUpDelays: []), http, session)
    }

    /// Start a pairing and bring it to the point where Tobo has used the code.
    private func reachReview(_ model: AgentPairingModel, _ http: StubHTTP, replaces: String = "null") async {
        http.on(start, status: 201, Fixture.started)
        http.on(status, Fixture.claimed(replaces: replaces))
        await model.start()
        await model.check()
    }

    // MARK: - The list

    func testSignedOutAsksForSignInWithoutCallingTheServer() async {
        let (model, http, _) = makeModel(token: nil)

        await model.refresh()

        XCTAssertTrue(model.needsSignIn)
        XCTAssertTrue(model.hasLoaded)
        XCTAssertNil(model.listProblem)
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testDeadSessionSaysSignedOut() async {
        let (model, http, _) = makeModel()
        http.on(list, status: 401, #"{"error":"Sign in required."}"#)

        await model.refresh()

        XCTAssertTrue(model.needsSignIn)
        XCTAssertEqual(model.listProblem, "Signed out of Min Cloud. Sign in again.")
        XCTAssertTrue(model.connections.isEmpty)
    }

    func testUnreachableServerSaysSoAndRecovers() async {
        let (model, http, _) = makeModel()

        await model.refresh()
        XCTAssertFalse(model.needsSignIn)
        XCTAssertEqual(model.listProblem, "Server unreachable. Try again.")

        http.on(list, Fixture.connections(Fixture.connection()))
        await model.refresh()
        XCTAssertNil(model.listProblem)
        XCTAssertEqual(model.connections.map(\.name), ["Tobo"])
    }

    func testRevokeRemovesTheRow() async {
        let (model, http, _) = makeModel()
        http.on(list, Fixture.connections(Fixture.connection()))
        await model.refresh()
        let tobo = model.connections[0]

        // The server is unreachable: nothing was revoked, so the row stays and says why.
        await model.revoke(tobo)
        XCTAssertEqual(model.connections.count, 1)
        XCTAssertEqual(model.listProblem, "Server unreachable. Try again.")

        http.on("DELETE /v1/agent/connections/c1", #"{"ok":true}"#)
        http.on(list, Fixture.connections())
        await model.revoke(tobo)
        XCTAssertTrue(model.connections.isEmpty)
        XCTAssertNil(model.listProblem)
    }

    func testRevokingSomethingAlreadyGoneIsNotAnError() async {
        let (model, http, _) = makeModel()
        http.on(list, Fixture.connections(Fixture.connection()))
        await model.refresh()
        http.on("DELETE /v1/agent/connections/c1", status: 404,
                Fixture.failure("not_found", "That connection is already gone."))
        http.on(list, Fixture.connections())

        await model.revoke(model.connections[0])

        XCTAssertTrue(model.connections.isEmpty)
        XCTAssertNil(model.listProblem)
    }

    // MARK: - Connecting

    func testCodeThenReviewThenApproveWithTrimmedAccess() async throws {
        let (model, http, _) = makeModel()
        http.on(start, status: 201, Fixture.started)
        http.on(status, Fixture.waiting)

        await model.start()
        guard case .code(let code, let expiresAt) = model.step else {
            return XCTFail("expected a code, got \(model.step)")
        }
        XCTAssertEqual(code, "K7QM-2XRP")
        XCTAssertNotNil(expiresAt)
        XCTAssertTrue(model.isPairing)
        XCTAssertFalse(model.isDeciding)

        await model.check()
        XCTAssertEqual(model.step, .code("K7QM-2XRP", expiresAt: expiresAt))

        http.on(status, Fixture.claimed())
        await model.check()
        guard case .review(let pairing) = model.step else {
            return XCTFail("expected a request to review, got \(model.step)")
        }
        XCTAssertEqual(pairing.agent?.checkNumber, "0482")
        XCTAssertTrue(model.isDeciding)
        // Write is offered only where changes reach the person's devices.
        XCTAssertEqual(model.choices, [.mov: .write, .pod: .write, .vid: .read])
        let vid = try XCTUnwrap(pairing.agent?.requested.last)
        XCTAssertEqual(model.options(for: vid), [.read, .none])

        model.choose(.read, for: .pod)
        model.choose(.none, for: .vid)
        model.choose(.write, for: .vid)
        model.choose(.read, for: .fit)
        XCTAssertEqual(model.choices, [.mov: .write, .pod: .read, .vid: .none])

        // Another check while the person decides must not undo their choices.
        await model.check()
        XCTAssertEqual(model.choices, [.mov: .write, .pod: .read, .vid: .none])

        http.on(approve, Fixture.approved())
        http.on(list, Fixture.connections(Fixture.connection(id: "c2", lastUsed: "2026-12-29T16:52:00Z")))
        var approvals = 0
        model.onApproved = { approvals += 1 }
        await model.approve()
        await model.followUp?.value

        XCTAssertEqual(model.step, .connected(name: "Tobo", replaced: false))
        let sent = http.json(try XCTUnwrap(http.sent(approve).first))
        XCTAssertEqual(sent["grants"] as? [String: String], ["mov": "write", "pod": "read"])
        XCTAssertEqual(model.connections.map(\.id), ["c2"])
        XCTAssertNotNil(model.connections.first?.lastUsedAt)
        XCTAssertEqual(approvals, 1)
        XCTAssertNil(model.watchedPairingID)

        model.close()
        XCTAssertEqual(model.step, .idle)
        XCTAssertTrue(http.sent(deny).isEmpty)
    }

    func testReconnectingReplacesTheOldRow() async {
        let (model, http, _) = makeModel()
        http.on(list, Fixture.connections(Fixture.connection(id: "c1")))
        await model.refresh()
        await reachReview(model, http, replaces: Fixture.connection(id: "c1"))
        guard case .review(let pairing) = model.step else {
            return XCTFail("expected a request to review, got \(model.step)")
        }
        XCTAssertEqual(pairing.replaces?.id, "c1")

        http.routes[list] = nil
        http.on(approve, Fixture.approved(replaced: 1))
        await model.approve()
        await model.followUp?.value

        XCTAssertEqual(model.step, .connected(name: "Tobo", replaced: true))
        XCTAssertEqual(model.connections.map(\.id), ["c2"])
    }

    func testApprovedSomewhereElseStillFinishes() async {
        let (model, http, _) = makeModel()
        await reachReview(model, http)
        http.on(status, Fixture.approved())

        await model.check()
        await model.followUp?.value

        XCTAssertEqual(model.step, .connected(name: "Tobo", replaced: false))
    }

    func testNothingChosenCannotBeApproved() async {
        let (model, http, _) = makeModel()
        await reachReview(model, http)
        for app in [AgentAppID.mov, .pod, .vid] {
            model.choose(.none, for: app)
        }

        XCTAssertFalse(model.canApprove)
        await model.approve()

        XCTAssertTrue(http.sent(approve).isEmpty)
        XCTAssertTrue(model.isDeciding)
    }

    func testApproveCanBeRetriedWhenTheServerDropsOut() async {
        let (model, http, _) = makeModel()
        await reachReview(model, http)

        await model.approve()
        XCTAssertTrue(model.isDeciding)
        XCTAssertEqual(model.pairingProblem, "Server unreachable. Try again.")
        XCTAssertEqual(model.choices[.mov], .write)

        http.on(approve, Fixture.approved())
        await model.approve()
        await model.followUp?.value
        XCTAssertEqual(model.step, .connected(name: "Tobo", replaced: false))
        XCTAssertNil(model.pairingProblem)
    }

    func testApprovingTooLateEndsWithTheServersSentence() async {
        let (model, http, _) = makeModel()
        await reachReview(model, http)
        http.on(approve, status: 410,
                Fixture.failure("code_expired", "This request expired. Start again to get a new code."))

        await model.approve()

        XCTAssertEqual(model.step, .ended("This request expired. Start again to get a new code."))
        XCTAssertFalse(model.isDeciding)
    }

    func testDenyClosesAndAFailedDenyStaysOpen() async {
        let (model, http, _) = makeModel()
        await reachReview(model, http)

        await model.deny()
        XCTAssertTrue(model.isDeciding)
        XCTAssertEqual(model.pairingProblem, "Server unreachable. Try again.")

        http.on(deny, Fixture.ended("denied"))
        await model.deny()
        XCTAssertEqual(model.step, .idle)
        XCTAssertEqual(http.sent(deny).count, 2)
        XCTAssertTrue(http.sent(approve).isEmpty)
    }

    func testLeavingCancelsACodeNobodyUsed() async {
        let (model, http, _) = makeModel()
        http.on(start, status: 201, Fixture.started)
        http.on(deny, Fixture.ended("cancelled"))
        await model.start()

        await model.close()?.value

        XCTAssertEqual(model.step, .idle)
        XCTAssertEqual(http.sent(deny).count, 1)
    }

    func testLeavingIsIgnoredWhileAnAgentWaitsForAnAnswer() async {
        let (model, http, _) = makeModel()
        await reachReview(model, http)

        XCTAssertNil(model.close())

        XCTAssertTrue(model.isDeciding)
        XCTAssertTrue(http.sent(deny).isEmpty)
    }

    // MARK: - When it does not work

    func testExpiryReadsDifferentlyBeforeAndAfterTheAgentAsked() async {
        let (model, http, _) = makeModel()
        http.on(start, status: 201, Fixture.started)
        http.on(status, Fixture.ended("expired"))
        await model.start()
        await model.check()
        XCTAssertEqual(model.step, .ended("That code expired. Codes last 10 minutes."))

        await reachReview(model, http)
        http.on(status, Fixture.ended("expired"))
        await model.check()
        XCTAssertEqual(model.step, .ended("That request expired before it was approved."))
    }

    func testACodeReplacedElsewhereStopsBeingShown() async {
        let (model, http, _) = makeModel()
        http.on(start, status: 201, Fixture.started)
        http.on(status, Fixture.ended("cancelled"))
        await model.start()

        await model.check()

        XCTAssertEqual(model.step, .ended("That code is no longer active."))
        XCTAssertNil(model.watchedPairingID)
    }

    func testAFewMissedChecksAreToleratedThenItGivesUp() async {
        let (model, http, _) = makeModel()
        http.on(start, status: 201, Fixture.started)
        await model.start()

        for _ in 1..<AgentPairingModel.maxFailedChecks {
            await model.check()
        }
        guard case .code = model.step else {
            return XCTFail("expected the code to stay up, got \(model.step)")
        }
        XCTAssertEqual(model.pairingProblem, "Server unreachable. Try again.")

        http.on(status, Fixture.waiting)
        await model.check()
        XCTAssertNil(model.pairingProblem)

        http.routes[status] = nil
        for _ in 1...AgentPairingModel.maxFailedChecks {
            await model.check()
        }
        XCTAssertEqual(model.step, .ended("Server unreachable. Try again."))
    }

    func testSessionDyingMidwayEndsAtSignIn() async {
        let (model, http, _) = makeModel()
        http.on(start, status: 201, Fixture.started)
        http.on(status, status: 401, #"{"error":"Sign in required."}"#)
        await model.start()

        await model.check()

        XCTAssertEqual(model.step, .ended("Signed out of Min Cloud. Sign in again."))
        XCTAssertTrue(model.needsSignIn)
    }

    func testStartFailureSaysWhy() async {
        let (model, _, _) = makeModel()

        await model.start()

        XCTAssertEqual(model.step, .ended("Server unreachable. Try again."))
    }

    func testWatchStopsOnceSettled() async {
        let (model, http, _) = makeModel()
        http.on(start, status: 201, Fixture.started)
        http.on(status, Fixture.ended("expired"))
        await model.start()

        await model.watch()

        XCTAssertEqual(model.step, .ended("That code expired. Codes last 10 minutes."))
        XCTAssertEqual(http.sent(status).count, 1)
    }
}
