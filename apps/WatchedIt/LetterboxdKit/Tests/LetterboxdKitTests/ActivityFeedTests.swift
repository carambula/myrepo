import Foundation
import LetterboxdKit
import XCTest

final class ActivityFeedTests: XCTestCase {
    private let feed = LetterboxdActivityFeed("film_fan")!

    private func rss(_ items: String) -> Data {
        Data("""
        <rss version="2.0" xmlns:letterboxd="https://letterboxd.com" xmlns:tmdb="https://themoviedb.org"
             xmlns:lb="https://letterboxd.com" xmlns:atom="http://www.w3.org/2005/Atom">
          <channel><title>Film fan</title><link>https://letterboxd.com/film_fan/</link>
            \(items)
          </channel>
        </rss>
        """.utf8)
    }

    private func watch(_ number: Int, date: String = "2024-02-29") -> String {
        """
        <item>
          <title>Film &amp; Co, 1961 - ★★★★½</title>
          <link>https://letterboxd.com/film_fan/film/film-co/\(number == 1 ? "" : "\(number)/")</link>
          <atom:link href="https://example.com/" />
          <guid isPermaLink="false">letterboxd-\(number == 1 ? "review" : "watch")-\(number)</guid>
          <pubDate>Tue, 12 Mar 2024 12:10:22 +0000</pubDate>
          <letterboxd:watchedDate>\(date)</letterboxd:watchedDate>
          <letterboxd:rewatch>\(number == 1 ? "No" : "Yes")</letterboxd:rewatch>
          <letterboxd:filmTitle>Film &amp; Co</letterboxd:filmTitle>
          <lb:filmYear>1961</lb:filmYear>
          <letterboxd:memberRating>4.5</letterboxd:memberRating>
          <tmdb:movieId>123</tmdb:movieId>
          <description><![CDATA[<img src="https://example.com/image"><p>Spoilers</p>]]></description>
        </item>
        """
    }

    func testOwnProfileOnly() {
        XCTAssertEqual(feed.url.absoluteString, "https://letterboxd.com/film_fan/rss/")
        for input in [" Film_Fan ", "https://www.letterboxd.com/Film_Fan/", feed.url.absoluteString] {
            XCTAssertEqual(LetterboxdActivityFeed(input)?.url, feed.url)
        }
        for input in ["", "a/b", "../user", "https://example.com/user/rss/", "https://boxd.it/abc",
                      "http://letterboxd.com/user/rss/", "https://foo@letterboxd.com/user/rss/",
                      "https://letterboxd.com/user/list/foo/", "https://letterboxd.com/user/rss/?page=2"] {
            XCTAssertNil(LetterboxdActivityFeed(input), input)
        }
    }

    func testNamespacedMetadataAndDuplicateItems() throws {
        var preview = try feed.parse(rss(watch(2) + watch(1) + watch(1))).preview
        XCTAssertEqual(preview.rows.map(\.kind), ["diary", "reviews"])
        XCTAssertEqual(preview.rows.map(\.rewatch), [true, false])
        let row = try XCTUnwrap(preview.rows.first)
        XCTAssertEqual(row.title, "Film & Co")
        XCTAssertEqual(row.year, 1961)
        XCTAssertEqual(row.date, "2024-02-29")
        XCTAssertEqual(row.rating, 9)
        XCTAssertEqual(row.filmID, "tmdb-123")
        XCTAssertTrue(row.text.isEmpty)
        preview.resolve(catalog: [Film(id: "local", title: "Another title", year: 1961, tmdb: 123)], previous: [])
        XCTAssertEqual(preview.rows.map(\.movieID), ["local", "local"])
    }

    func testListsAreOnlySafeBookmarkLinks() throws {
        func item(_ link: String) -> String {
            "<item><title><![CDATA[A & B]]></title><link>\(link)</link></item>"
        }
        let valid = item("https://www.letterboxd.com/film_fan/list/a-b")
        let invalid = item("https://example.com/film_fan/list/a-b/") +
            item("https://letterboxd.com/other/list/a-b/") + item("javascript:alert(1)") +
            watch(1).replacingOccurrences(of: "/film_fan/", with: "/someone/") +
            watch(2, date: "2024-02-30")
        let result = try feed.parse(rss(valid + valid + invalid))
        XCTAssertTrue(result.preview.rows.isEmpty)
        XCTAssertFalse(result.preview.warnings.isEmpty)
        XCTAssertEqual(result.lists.map(\.title), ["A & B"])
        XCTAssertEqual(result.lists.first?.url.absoluteString, "https://letterboxd.com/film_fan/list/a-b/")
    }

    func testRejectsNonRSSAndMalformedFeeds() {
        for text in ["<html/>", "<rss><channel><item>", "<!DOCTYPE rss><rss><channel/></rss>"] {
            XCTAssertThrowsError(try feed.parse(Data(text.utf8)))
        }
        XCTAssertThrowsError(try feed.parse(rss(String(repeating: "<item/>", count: 501))))
    }

    func testZipDiaryAndReviewCountAsOneViewingAndReplayIsIdempotent() throws {
        let rows = try feed.parse(rss(watch(3, date: "2024-03-01") + watch(2) + watch(1))).preview.rows
        var diary = LetterboxdEntry(kind: "diary", title: "FILM & CO", year: 1961)
        diary.uri = "https://boxd.it/movie"
        diary.date = "2024-02-29"
        var review = diary
        review.kind = "reviews"
        review.uri = "https://boxd.it/review"
        review.text = "Keep my original review"
        for imported in [[diary], [review], [diary, review]] {
            var library = LetterboxdSnapshot()
            library.apply(imported)
            let new = LetterboxdActivityFeed.newEntries(rows, excluding: library.entries)
            XCTAssertEqual(new, Array(rows.prefix(2)))
            library.apply(new)
            XCTAssertTrue(LetterboxdActivityFeed.newEntries(rows, excluding: library.entries).isEmpty)
            library.undo()
            XCTAssertEqual(library.entries, imported)
        }
        var second = diary
        second.occurrence = 1
        second.rewatch = true
        XCTAssertEqual(LetterboxdActivityFeed.newEntries(rows, excluding: [diary, second, review]), [rows[0]])
    }

    func testRollingFeedDoesNotReplaceFirstWatchWithSameDayRewatch() throws {
        let rows = try feed.parse(rss(watch(2))).preview.rows
        var first = LetterboxdEntry(kind: "diary", title: "Film & Co", year: 1961)
        first.uri = "https://boxd.it/movie"
        first.date = "2024-02-29"
        XCTAssertEqual(LetterboxdActivityFeed.newEntries(rows, excluding: [first]), rows)
        XCTAssertTrue(LetterboxdActivityFeed.newEntries(rows, excluding: [first] + rows).isEmpty)
    }

    func testNumberedPermalinksAndFilmIdentity() throws {
        let rows = try feed.parse(rss(watch(3) + watch(2))).preview.rows
        XCTAssertEqual(LetterboxdActivityFeed.newEntries(rows, excluding: [rows[1]]), [rows[0]])
        var existing = rows[1]
        existing.uri = "https://boxd.it/another"
        existing.filmID = "tmdb-456"
        XCTAssertEqual(LetterboxdActivityFeed.newEntries(rows, excluding: [existing]), rows)
        existing.filmID = "tmdb-123"
        existing.title = "Translated title"
        XCTAssertEqual(LetterboxdActivityFeed.newEntries(rows, excluding: [existing]), [rows[0]])
        existing.kind = "watchlist"
        XCTAssertEqual(LetterboxdActivityFeed.newEntries(rows, excluding: [existing]), rows)
    }
}
