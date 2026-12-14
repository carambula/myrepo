import Foundation
import LetterboxdKit
import Testing
@testable import WatchedIt

@MainActor
struct LetterboxdPartnerTests {
    private func status(member: String = "me", enabled: Bool = true, paused: Bool = false,
                        grants: [String], twoWay: [String] = []) throws -> LetterboxdPartnerStatus {
        let data = try JSONSerialization.data(withJSONObject: [
            "enabled": enabled, "connected": true, "memberId": member, "paused": paused,
            "pendingChanges": 0, "needsReconnect": false, "capabilities": grants, "twoWay": twoWay
        ] as [String: Any])
        return try JSONDecoder().decode(LetterboxdPartnerStatus.self, from: data)
    }

    @Test func callbackRequiresExactRedirectAndSingleMatchingState() throws {
        let base = "com.example.mov://letterboxd/return"
        let authorization = LetterboxdAuthorization(
            authorizationUrl: URL(string: "https://api.letterboxd.com/api/v0/auth/authorize")!,
            redirectUri: URL(string: base)!, state: "expected")
        try authorization.validate()
        let fields = try authorization.exchangeFields(URL(string: base + "?code=abc&state=expected")!)
        #expect(fields == ["state": "expected", "code": "abc"])
        for suffix in ["/other?code=abc&state=expected", "?code=abc&state=wrong",
                       "?code=abc&state=expected&state=expected", "?code=abc&code=b&state=expected",
                       "?error=denied&code=abc&state=expected", "?code=abc&state=expected#fragment"] {
            #expect(throws: PartnerError.self) { try authorization.exchangeFields(URL(string: base + suffix)!) }
        }
    }

    @Test func localReplayKeepsBytesAndRequiresCurrentGrants() throws {
        let original = try PartnerChange(.rating, memberID: "me", version: "opaque",
                                         fields: ["value": NSNull(), "filmId": "abc"],
                                         summary: "Clear rating", local: true, destructive: true)
        let copy = try JSONDecoder().decode(PartnerChange.self, from: JSONEncoder().encode(original))
        #expect(original.body == copy.body)
        let json = try #require(JSONSerialization.jsonObject(with: copy.body) as? [String: Any])
        #expect(json["operationId"] as? String == original.id.uuidString)
        #expect(json["value"] is NSNull)
        #expect(json["confirmed"] as? Bool == true)
        #expect(json["origin"] as? String == "local")
        #expect(json["baseVersion"] as? String == "opaque")
        let grants = ["twoWay", "write:rating"]
        #expect(try copy.allowed(by: status(grants: grants, twoWay: ["rating"])))
        #expect(try !copy.allowed(by: status(grants: grants, twoWay: ["like"])))
        #expect(try !copy.allowed(by: status(member: "other", grants: grants, twoWay: ["rating"])))
        #expect(try !copy.allowed(by: status(enabled: false, grants: grants, twoWay: ["rating"])))
        #expect(try !copy.allowed(by: status(paused: true, grants: grants, twoWay: ["rating"])))
    }

    @Test func privateReviewRequiresSeparateGrantsEvenOnRetry() throws {
        let log = try PartnerChange(.log, memberID: "me", version: "v",
                                    fields: ["filmId": "abc", "privacyPolicy": "You",
                                             "review": ["text": "Example", "containsSpoilers": true] as [String: Any]],
                                    summary: "Example")
        #expect(try !log.allowed(by: status(grants: ["write:log", "private"])))
        #expect(try !log.allowed(by: status(grants: ["write:log", "write:review"])))
        #expect(try log.allowed(by: status(grants: ["write:log", "private", "write:review"])))
    }

    @Test func preservesDistinctViewingsAndSkipsNamelessProductions() throws {
        let data = Data("""
        {"items":[
          {"id":"a","film":{"id":"z","name":"Été","releaseYear":2020},
           "diaryDetails":{"diaryDate":"2026-01-02","rewatch":false},"rating":9},
          {"id":"b","film":{"id":"z","name":"Été","releaseYear":2020},
           "diaryDetails":{"diaryDate":"2026-01-02","rewatch":true},"rating":7},
          {"id":"c","film":{"id":"unknown","name":""}}
        ],"next":"opaque"}
        """.utf8)
        let page = try JSONDecoder().decode(PartnerPage<PartnerItem>.self, from: data)
        let entries = page.items.flatMap { $0.entries(for: .diary, list: nil, offset: 0) }
        #expect(entries.map(\.rating) == [9, 7])
        #expect(entries.map(\.rewatch) == [false, true])
        #expect(Set(entries.map(\.id)).count == 2)
        var snapshot = LetterboxdSnapshot()
        snapshot.apply(entries)
        snapshot.apply(entries)
        #expect(snapshot.entries.count == 2)
    }
}
