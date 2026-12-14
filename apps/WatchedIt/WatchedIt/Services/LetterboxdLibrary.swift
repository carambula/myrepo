import CloudKit
import Combine
import Foundation
import LetterboxdKit

/// Kept outside the replaceable bundled SwiftData catalog. Never submit archive contents to Min Cloud.
@MainActor
public final class LetterboxdLibrary: ObservableObject {
    public static let shared = LetterboxdLibrary()
    @Published private var snapshot = LetterboxdSnapshot()
    @Published public private(set) var loadError: String?
    var entries: [LetterboxdEntry] { snapshot.entries }
    public var canUndo: Bool { snapshot.canUndo }
    private let file: URL
    private let recordID = CKRecord.ID(recordName: "mov-letterboxd-library-v1")
    private let revisionKey = "mov.letterboxd.privateRevision"
    private var cloud: CKDatabase {
        CKContainer(identifier: "iCloud.com.Carambula-Projects.WatchedIt").privateCloudDatabase
    }
    private(set) var generation = 0

    private init() {
        #if os(tvOS)
        let directory = URL.cachesDirectory
        #else
        let directory = URL.applicationSupportDirectory
        #endif
        file = directory.appending(path: "Letterboxd/library.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            snapshot = try decode(file)
        } catch {
            loadError = "Could not read the previous import. Restore from iCloud or remove the local copy before importing."
        }
    }

    private func decode(_ url: URL) throws -> LetterboxdSnapshot {
        let value = try JSONDecoder().decode(LetterboxdSnapshot.self, from: Data(contentsOf: url))
        guard value.version == 1 else { throw CocoaError(.fileReadUnsupportedScheme) }
        return value
    }

    private func save(_ value: LetterboxdSnapshot) throws {
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        try JSONEncoder().encode(value).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        snapshot = value
        generation += 1
        loadError = nil
    }

    public func movieID(for url: URL) -> String? {
        entries.first { entry in
            guard let source = letterboxdURL(entry.uri) else { return false }
            return source.host == url.host && source.path.split(separator: "/") == url.path.split(separator: "/")
        }?.movieID
    }

    public func history(for movieID: String) -> (rating: Int?, dates: [String]) {
        let rows = entries.filter { $0.movieID == movieID }
        let diary = rows.filter { $0.kind == "diary" && !$0.date.isEmpty }.sorted { $0.date > $1.date }
        let rating = rows.first { $0.kind == "ratings" }?.rating ?? diary.first?.rating
        return (rating, diary.map(\.date))
    }

    func preview(_ input: LetterboxdPreview) -> LetterboxdPreview {
        let catalog = LocalDatabaseManager.shared.movies.map {
            Film(id: $0.id, title: $0.title, year: $0.year, director: $0.credits?.director, tmdb: $0.tmdbId)
        }
        var result = input
        result.resolve(catalog: catalog, previous: entries)
        return result
    }

    func apply(_ rows: [LetterboxdEntry]) throws {
        guard loadError == nil else { throw CocoaError(.fileReadCorruptFile) }
        var copy = snapshot
        copy.apply(rows)
        try save(copy)
    }

    func correct(_ entry: LetterboxdEntry, to movieID: String) throws {
        var copy = snapshot
        copy.correct(entry, to: movieID)
        try save(copy)
    }

    func setRelationship(_ row: LetterboxdEntry, present: Bool) throws {
        guard loadError == nil else { throw CocoaError(.fileReadCorruptFile) }
        var copy = snapshot
        copy.setRelationship(row, present: present)
        try save(copy)
    }

    func undo() throws {
        var copy = snapshot
        copy.undo()
        try save(copy)
    }

    public func removeLocal() throws {
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        generation += 1
        snapshot = LetterboxdSnapshot()
        loadError = nil
        UserDefaults.standard.removeObject(forKey: revisionKey)
    }

    enum BackupError: LocalizedError {
        case disabled, changed
        var errorDescription: String? {
            switch self {
            case .disabled: return "Enable iCloud backup to transfer your Letterboxd library."
            case .changed: return "The library changed. Check the current copies before replacing either one."
            }
        }
    }

    // Explicit transfers only. The private database is scoped by iCloud account, not Min Cloud login.
    public func restore() async throws {
        guard MinCloudSettings.iCloudBackupEnabled else { throw BackupError.disabled }
        let original = generation
        let record = try await cloud.record(for: recordID)
        guard let url = (record["library"] as? CKAsset)?.fileURL else { throw CocoaError(.fileReadCorruptFile) }
        guard generation == original, MinCloudSettings.iCloudBackupEnabled else { throw BackupError.changed }
        try save(decode(url))
        UserDefaults.standard.set(record.recordChangeTag, forKey: revisionKey)
    }

    func upload() async throws {
        guard MinCloudSettings.iCloudBackupEnabled else { throw BackupError.disabled }
        let record: CKRecord
        do {
            record = try await cloud.record(for: recordID)
            guard record.recordChangeTag == UserDefaults.standard.string(forKey: revisionKey) else {
                throw BackupError.changed
            }
        } catch let error as CKError where error.code == .unknownItem {
            record = CKRecord(recordType: "MovLetterboxdLibrary", recordID: recordID)
        }
        guard !entries.isEmpty, MinCloudSettings.iCloudBackupEnabled else { throw BackupError.changed }
        let temporary = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.copyItem(at: file, to: temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }
        record["library"] = CKAsset(fileURL: temporary)
        let saved = try await cloud.save(record)
        UserDefaults.standard.set(saved.recordChangeTag, forKey: revisionKey)
    }

    public func shelves(in movies: [Movie]) -> [(name: String, movies: [Movie])] {
        let byID = Dictionary(movies.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = entries.filter { ["diary", "watchlist", "list"].contains($0.kind) }
        let groups = Dictionary(grouping: rows, by: \.section)
        return groups.keys.sorted().compactMap { name in
            let ordered = (groups[name] ?? []).sorted {
                if $0.date != $1.date { return $0.date > $1.date }
                return ($0.position ?? 0) < ($1.position ?? 0)
            }
            var seen = Set<String>()
            let matches = ordered.compactMap { row -> Movie? in
                guard let id = row.movieID, seen.insert(id).inserted else { return nil }
                return byID[id]
            }
            return matches.isEmpty ? nil : (name, matches)
        }
    }
}
