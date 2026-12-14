import Foundation
import ZIPFoundation

public enum LetterboxdExport {
    public static func parts(_ rows: [LetterboxdEntry], includeText: Bool, limit: Int = 1_000_000) throws -> [Data] {
        let header = Data("tmdbID,imdbID,LetterboxdURI,Title,Year,Rating10,WatchedDate,Rewatch,Tags,Review\r\n".utf8)
        var parts: [Data] = []
        var part = header
        func quote(_ value: String) -> String {
            "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        for row in rows {
            let id = [row.movieID, row.filmID].compactMap { $0 }.first {
                $0.hasPrefix("tmdb-") || $0.hasPrefix("imdb-")
            } ?? ""
            let tmdb = id.hasPrefix("tmdb-") ? String(id.dropFirst(5)) : ""
            let imdb = id.hasPrefix("imdb-") ? String(id.dropFirst(5)) : ""
            let uri = id.isEmpty ? letterboxdURL(row.uri)?.absoluteString ?? "" : ""
            let columns = [tmdb, imdb, uri, row.title, row.year.map(String.init) ?? "",
                           row.rating.map(String.init) ?? "", row.date,
                           row.date.isEmpty ? "" : String(row.rewatch), row.tags, includeText ? row.text : ""]
            let line = Data((columns.map(quote).joined(separator: ",") + "\r\n").utf8)
            guard line.count + header.count <= limit else { throw TransferError.oversizedRow }
            if part.count + line.count > limit {
                parts.append(part)
                part = header
            }
            part.append(line)
        }
        guard part != header else { throw TransferError.empty }
        parts.append(part)
        return parts
    }

    public static func zip(_ parts: [Data]) throws -> Data {
        let archive = try Archive(data: Data(), accessMode: .create)
        for (i, part) in parts.enumerated() {
            try archive.addEntry(with: "part-\(i + 1).csv", type: .file, uncompressedSize: Int64(part.count)) { offset, size in
                part.subdata(in: Int(offset)..<(Int(offset) + size))
            }
        }
        guard let data = archive.data else { throw TransferError.empty }
        return data
    }
}
