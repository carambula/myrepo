import Foundation
import XCTest
import ZIPFoundation
@testable import LetterboxdKit

final class TransferTests: XCTestCase {
    private func read(_ files: [String: String]) throws -> LetterboxdPreview {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
        defer { try? FileManager.default.removeItem(at: url) }
        let archive = try Archive(url: url, accessMode: .create)
        for (name, text) in files {
            let data = Data(text.utf8)
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) {
                data.subdata(in: Int($0)..<(Int($0) + $1))
            }
        }
        return try LetterboxdArchive.read([url])
    }

    func testArchiveAndReplay() throws {
        let event = "2025-10-11,東京,2020,https://boxd.it/a,4.5,Yes,\"film, festival\",2025-10-10\r\n"
        let files = [
            "diary.csv": "\u{FEFF}Date,Name,Year,Letterboxd URI,Rating,Rewatch,Tags,Watched Date\r\n" + event + event,
            "watched.csv": "Date,Name,Year\n2019-01-01,Missing,1970",
            "deleted/diary.csv": "Name\nDeleted",
            "lists/festival.csv": "Letterboxd list export v7\nDate,Name,Ranked\n2024,Festival,Yes\n\nPosition,Name,Year,Notes\n1,東京,2020,\"one\n\"\"two\"\"\"",
            "profile.csv": "Name\nSensitive",
            "likes/reviews.csv": "Name\nNot a film"
        ]
        var preview = try read(files)
        XCTAssertEqual(preview.warnings.count, 3)
        XCTAssertEqual(preview.rows.count, 4)
        preview.resolve(catalog: [Film(id: "tmdb-1", title: "東京", year: 2020)], previous: [])
        let diary = preview.rows.filter { $0.kind == "diary" }
        XCTAssertEqual(Set(diary.map(\.id)).count, 2)
        XCTAssertEqual(diary.first?.rating, 9)
        XCTAssertEqual(diary.first?.date, "2025-10-10")
        XCTAssertTrue(diary.allSatisfy { $0.movieID == "tmdb-1" && $0.rewatch })
        let list = try XCTUnwrap(preview.rows.first { $0.kind == "list" })
        XCTAssertEqual(list.text, "one\n\"two\"")
        XCTAssertEqual(list.list, "Festival")
        XCTAssertTrue(list.ranked)
        let missing = try XCTUnwrap(preview.rows.first { $0.kind == "watched" })
        XCTAssertNil(missing.movieID)
        XCTAssertTrue(missing.date.isEmpty)
        var library = LetterboxdSnapshot()
        library.apply(preview.rows)
        library = try JSONDecoder().decode(LetterboxdSnapshot.self, from: JSONEncoder().encode(library))
        library.apply(preview.rows)
        XCTAssertEqual(library.entries.count, 4)
        library.correct(missing, to: "tmdb-2")
        library.undo()
        XCTAssertEqual(library.entries.map(\.movieID), ["tmdb-2"])
    }

    func testMatchingAndUndoChanges() throws {
        var preview = try read(["ratings.csv": "Name,Year,Rating,tmdbID\nCrash,,2,\nCrash,1996,4,\nCrash,2004,5,99"])
        let films = [Film(id: "tmdb-1", title: "Crash", year: 1996), Film(id: "tmdb-2", title: "Crash", year: 2004)]
        preview.resolve(catalog: films, previous: [])
        XCTAssertEqual(preview.ambiguous.count, 1)
        XCTAssertEqual(preview.rows.map(\.movieID), [nil, "tmdb-1", nil])
        preview.correct(preview.rows[0], to: films[1].id)
        var snapshot = LetterboxdSnapshot()
        snapshot.apply(preview.rows)
        preview.rows[0].rating = 7
        snapshot.apply(preview.rows)
        XCTAssertEqual(snapshot.entries.first?.rating, 7)
        snapshot.undo()
        XCTAssertEqual(snapshot.entries.first?.rating, 4)
        XCTAssertEqual(snapshot.entries.first?.movieID, films[1].id)
    }

    func testIMDbAliasesAndSavedLinksOverrideAmbiguousTitles() throws {
        var preview = try read(["watched.csv": """
            Name,imdbID,Letterboxd URI
            Crash,tt0115964,
            Crash,,https://boxd.it/a
            Unknown,tt9999999,
            """])
        let catalog = [
            Film(id: "episode-1", title: "Crash", year: 1996, imdb: "tt0115964"),
            Film(id: "tmdb-2", title: "Crash", year: 2004, imdb: "tt9999999"),
            Film(id: "episode-3", title: "Unknown", year: 2004, imdb: "tt9999999")
        ]
        preview.resolve(catalog: catalog, previous: [], linkMatches: ["https://boxd.it/a": "tmdb-2"])
        XCTAssertEqual(preview.rows.map(\.movieID), ["episode-1", "tmdb-2", nil])
        XCTAssertEqual(preview.ambiguous, [preview.rows[2].id])
    }

    func testRelationshipReconciliationDoesNotTouchOtherTypesOrUndoLaterEdits() {
        var view = LetterboxdEntry(kind: "diary", title: "Film")
        view.movieID = "tmdb-1"
        view.date = "2000-02-29"
        var rating = LetterboxdEntry(kind: "ratings", title: "Film")
        rating.movieID = view.movieID
        rating.rating = 3
        var snapshot = LetterboxdSnapshot()
        snapshot.apply([view, rating])
        rating.rating = 9
        snapshot.setRelationship(rating, present: true)
        snapshot.setRelationship(view, present: false)
        XCTAssertEqual(snapshot.entries, [view, rating])
        snapshot.undo()
        XCTAssertEqual(snapshot.entries, [rating])
        snapshot.setRelationship(rating, present: false)
        XCTAssertTrue(snapshot.entries.isEmpty)
    }

    func testOutOfCatalogCorrectionAndListDescriptionsSurviveReimport() throws {
        let files = ["lists/picks.csv": "Position,Name,Year,URL,Description\n1,東京,2020,https://boxd.it/abc,Keep me"]
        var preview = try read(files)
        let original = try XCTUnwrap(preview.rows.first)
        XCTAssertEqual(original.text, "Keep me")
        XCTAssertEqual(try LetterboxdArchive.csv(LetterboxdExport.parts([original], includeText: false)[0])[1][2],
                       original.uri)
        preview.correct(original, to: "tmdb-55")
        var next = try read(files)
        next.resolve(catalog: [], previous: preview.rows)
        XCTAssertEqual(next.rows, preview.rows)
    }

    func testExportBoundaries() throws {
        var row = LetterboxdEntry(kind: "reviews", title: "Paris, Texas", year: 1984)
        row.text = "A \"review\"\n東京"
        row.rating = 1
        row.movieID = "tmdb-5"
        let one = try LetterboxdExport.parts([row], includeText: true)[0]
        let split = try LetterboxdExport.parts([row, row], includeText: true, limit: one.count)
        XCTAssertEqual(split, [one, one])
        XCTAssertEqual(try LetterboxdArchive.csv(one)[1], ["5", "", "", row.title, "1984", "1", "", "", "", row.text])
        XCTAssertEqual(try LetterboxdArchive.csv(LetterboxdExport.parts([row], includeText: false)[0])[1].last, "")
        XCTAssertThrowsError(try LetterboxdExport.parts([row], includeText: true, limit: one.count - 1))
        XCTAssertEqual(try Archive(data: LetterboxdExport.zip(split), accessMode: .read).map(\.path), ["part-1.csv", "part-2.csv"])
        XCTAssertThrowsError(try LetterboxdArchive.csv(Data("Name\n\"oops".utf8)))
    }
}
