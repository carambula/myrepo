import Foundation
import ZIPFoundation

public enum TransferError: LocalizedError {
    case invalidCSV, tooLarge, oversizedRow, empty
    public var errorDescription: String? {
        switch self {
        case .invalidCSV: return "Check the CSV headers, quotes and UTF-8 encoding."
        case .tooLarge: return "Choose a smaller archive or import individual CSV files."
        case .oversizedRow: return "A single entry exceeds Letterboxd’s 1 MB import limit."
        case .empty: return "There are no films to export."
        }
    }
}

public enum LetterboxdArchive {
    private static let maxBytes = 64 * 1024 * 1024
    private static let kinds = ["watched", "watchlist", "ratings", "diary", "reviews", "favorites", "favourites"]

    public static func read(_ urls: [URL]) throws -> LetterboxdPreview {
        var preview = LetterboxdPreview()
        var budget = maxBytes
        var counts: [String: Int] = [:]
        for url in urls {
            try Task.checkCancellation()
            #if canImport(Darwin)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            #endif
            guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= maxBytes else { throw TransferError.tooLarge }
            if url.pathExtension.lowercased() == "zip" {
                let archive = try Archive(url: url, accessMode: .read)
                // Never extract untrusted paths to disk. Bound actual output as well as advertised sizes.
                for (index, entry) in archive.enumerated() where entry.type == .file {
                    try Task.checkCancellation()
                    guard index < 2048, entry.uncompressedSize <= UInt64(budget) else { throw TransferError.tooLarge }
                    let path = entry.path.lowercased()
                    let parts = path.split(separator: "/")
                    guard path.hasSuffix(".csv"), !path.contains("deleted"), !parts.contains(".."),
                          !path.contains("__macosx"), !parts.contains("comments") else {
                        preview.warnings.append("Skipped \(entry.path)")
                        continue
                    }
                    var data = Data()
                    let crc = try archive.extract(entry) { chunk in
                        guard chunk.count <= budget else { throw TransferError.tooLarge }
                        budget -= chunk.count
                        data.append(chunk)
                    }
                    guard crc == entry.checksum else { throw TransferError.invalidCSV }
                    try parse(data, path: entry.path, preview: &preview, counts: &counts)
                }
            } else {
                guard size <= budget else { throw TransferError.tooLarge }
                budget -= size
                try parse(Data(contentsOf: url), path: url.lastPathComponent, preview: &preview, counts: &counts)
            }
        }
        return preview
    }

    /// Parse quoted newlines, escaped quotes, BOM and CRLF without converting calendar dates to instants.
    static func csv(_ data: Data) throws -> [[String]] {
        var rows = [[String]](), row = [String](), field = [UInt8]()
        var quoted = false, closed = false
        func finishField() throws {
            guard row.count < 128, let value = String(bytes: field, encoding: .utf8) else { throw TransferError.invalidCSV }
            row.append(value)
            field.removeAll(keepingCapacity: true)
            closed = false
        }
        var bytes = data.dropFirst(data.starts(with: [239, 187, 191]) ? 3 : 0).makeIterator()
        while let byte = bytes.next() {
            if byte == 34 {
                if quoted { quoted = false; closed = true }
                else if closed { field.append(34); quoted = true; closed = false }
                else if field.isEmpty { quoted = true }
                else { throw TransferError.invalidCSV }
            } else if quoted { field.append(byte) }
            else if byte == 44 { try finishField() }
            else if byte == 10 || byte == 13 {
                try finishField()
                if row.count > 1 || row.first != "" { rows.append(row) }
                row = []
                guard rows.count <= 100_000 else { throw TransferError.tooLarge }
                if rows.count.isMultiple(of: 512) { try Task.checkCancellation() }
            } else if !closed { field.append(byte) }
            else { throw TransferError.invalidCSV }
        }
        guard !quoted else { throw TransferError.invalidCSV }
        if !field.isEmpty || !row.isEmpty || closed { try finishField(); rows.append(row) }
        return rows
    }

    private static func parse(_ data: Data, path: String, preview: inout LetterboxdPreview,
                              counts: inout [String: Int]) throws {
        let filename = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let name = filename.lowercased()
        let components = path.lowercased().split(separator: "/")
        let liked = components.contains("likes") && name == "films"
        guard !path.lowercased().contains("deleted"),
              !components.contains("likes") || liked else {
            preview.warnings.append("Skipped \(path)")
            return
        }
        guard components.contains("lists") || liked || name == "films" || kinds.contains(name) ||
                !path.contains("/") else {
            preview.warnings.append("Unsupported file: \(path)")
            return
        }
        let rows = try csv(data)
        let isList = components.contains("lists") || rows.first?.first?.hasPrefix("Letterboxd list export") == true ||
            rows.first?.first == "Position"
        let kind = isList ? "list" : liked || name == "films" ? "likes" : name == "favourites" ? "favorites" : name
        guard isList || liked || name == "films" || kinds.contains(name),
              let start = rows.firstIndex(where: {
                  ($0.contains("Name") || $0.contains("Title")) && (!isList || $0.contains("Position"))
              }) else {
            preview.warnings.append("Unsupported file: \(path)")
            return
        }
        var listName = filename, ranked = false
        if isList, start >= 3 {
            let metadata = Dictionary(zip(rows[1], rows[2]), uniquingKeysWith: { first, _ in first })
            if let title = metadata["Name"], !title.isEmpty { listName = title }
            ranked = ["yes", "true"].contains(metadata["Ranked"]?.lowercased() ?? "")
        }
        let headers = rows[start].map { $0.lowercased().replacingOccurrences(of: " ", with: "") }
        var skipped = 0
        for values in rows.dropFirst(start + 1) {
            guard preview.rows.count < 100_000 else { throw TransferError.tooLarge }
            guard values.count == headers.count else { skipped += 1; continue }
            let fields = Dictionary(zip(headers, values), uniquingKeysWith: { first, _ in first })
            func field(_ key: String) -> String { fields[key] ?? "" }
            func yes(_ key: String) -> Bool { ["yes", "true", "1"].contains(field(key).lowercased()) }
            let title = fields["name"] ?? field("title")
            guard !title.isEmpty, !yes("deleted") else { skipped += 1; continue }
            var entry = LetterboxdEntry(kind: kind, title: title, year: Int(field("year")))
            entry.director = field("directors")
            entry.uri = letterboxdURL(fields["letterboxduri"] ?? field("url"))?.absoluteString ?? ""
            if let tmdb = Int(field("tmdbid")), tmdb > 0 { entry.filmID = "tmdb-\(tmdb)" }
            else if field("imdbid").range(of: "^tt[0-9]+$", options: .regularExpression) != nil {
                entry.filmID = "imdb-" + field("imdbid")
            }
            if !field("rating").isEmpty || !field("rating10").isEmpty {
                let number = Double(field("rating")).map { $0 * 2 } ?? Double(field("rating10"))
                guard let number, let rating = Int(exactly: number), (1...10).contains(rating) else {
                    skipped += 1; continue
                }
                entry.rating = rating
            }
            entry.date = field("watcheddate")
            guard (kind != "diary" && entry.date.isEmpty) || validDate(entry.date) else { skipped += 1; continue }
            entry.rewatch = yes("rewatch")
            entry.spoiler = yes("containsspoilers") || yes("spoilers")
            entry.tags = field("tags")
            entry.text = isList ? (fields["notes"] ?? field("description")) : field("review")
            if isList {
                entry.list = listName
                entry.ranked = ranked
                entry.position = Int(field("position"))
            }
            if ["diary", "reviews", "list"].contains(kind) {
                let key = entry.id
                entry.occurrence = counts[key, default: 0]
                counts[key, default: 0] += 1
            }
            preview.rows.append(entry)
        }
        if skipped > 0 { preview.warnings.append("\(path): skipped \(skipped) invalid or deleted rows") }
    }

    private static func validDate(_ value: String) -> Bool {
        guard value.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil else { return false }
        let parts = value.split(separator: "-").compactMap { Int($0) }
        return DateComponents(calendar: Calendar(identifier: .gregorian),
                              year: parts[0], month: parts[1], day: parts[2]).isValidDate
    }
}
