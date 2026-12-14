import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The public, recent activity of one profile. No cookies, page requests or automatic refresh.
public struct LetterboxdActivityFeed: Sendable {
    public struct ListLink: Sendable {
        public let title: String
        public let url: URL
    }

    public struct Activity: Sendable {
        public var preview = LetterboxdPreview()
        public fileprivate(set) var lists = [ListLink]()
    }

    public let username: String
    public let url: URL

    public init?(_ profile: String) {
        let input = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if let link = letterboxdURL(input), let parts = Self.path(link),
           parts.count == 1 || (parts.count == 2 && parts[1] == "rss") {
            name = parts[0]
        } else {
            name = input
        }
        guard name.range(of: #"^[A-Za-z0-9_]{1,40}$"#, options: .regularExpression) != nil,
              let url = URL(string: "https://letterboxd.com/\(name.lowercased())/rss/") else { return nil }
        username = name.lowercased()
        self.url = url
    }

    private static func path(_ link: URL) -> [String]? {
        guard ["letterboxd.com", "www.letterboxd.com"].contains(link.host?.lowercased()),
              link.query == nil, link.fragment == nil else { return nil }
        return link.path(percentEncoded: true).split(separator: "/").map(String.init)
    }

    public func refresh() async throws -> Activity {
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/rss+xml, application/xml, text/xml", forHTTPHeaderField: "Accept")
        #if canImport(Darwin)
        let (bytes, response) = try await session.bytes(for: request)
        #else
        let (data, response) = try await session.data(for: request)
        #endif
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        #if canImport(Darwin)
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        #endif
        return try parse(data)
    }

    private static let maxBytes = 2 * 1024 * 1024

    public func parse(_ data: Data) throws -> Activity {
        guard data.count <= Self.maxBytes, !data.contains(0),
              data.range(of: Data("<!DOCTYPE".utf8)) == nil else { throw URLError(.cannotParseResponse) }
        let reader = RSSReader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), parser.parserError == nil, reader.foundChannel else {
            throw URLError(.cannotParseResponse)
        }
        var activity = Activity()
        var seen = Set<String>()
        var skipped = 0
        for fields in reader.items {
            guard let link = letterboxdURL(fields["link"] ?? ""), let parts = Self.path(link),
                  parts.count >= 3, parts[0].lowercased() == username,
                  parts[2].range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil else {
                skipped += 1
                continue
            }
            let uri = "https://letterboxd.com/\(username)/" + parts.dropFirst().joined(separator: "/") + "/"
            if parts[1] == "list", parts.count == 3, let title = fields["title"], !title.isEmpty,
               let url = URL(string: uri) {
                if seen.insert(uri).inserted { activity.lists.append(ListLink(title: title, url: url)) }
            } else if parts[1] == "film", parts.count == 3 || (parts.count == 4 && (Int(parts[3]) ?? 0) > 0),
                      let row = entry(fields, uri: uri) {
                if seen.insert(row.date + uri).inserted { activity.preview.rows.append(row) }
            } else {
                skipped += 1
            }
        }
        if skipped > 0 { activity.preview.warnings.append("Skipped \(skipped) unsupported or incomplete items.") }
        return activity
    }

    private func entry(_ fields: [String: String], uri: String) -> LetterboxdEntry? {
        guard let title = fields["filmTitle"], !title.isEmpty, let date = fields["watchedDate"],
              date.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil else { return nil }
        let day = date.split(separator: "-")
        guard DateComponents(calendar: Calendar(identifier: .gregorian), year: Int(day[0]),
                             month: Int(day[1]), day: Int(day[2])).isValidDate else { return nil }
        let review = fields["guid"]?.hasPrefix("letterboxd-review-") == true
        var row = LetterboxdEntry(kind: review ? "reviews" : "diary", title: title,
                                  year: fields["filmYear"].flatMap(Int.init))
        row.uri = uri
        row.date = date
        row.rewatch = ["yes", "true", "1"].contains(fields["rewatch"]?.lowercased() ?? "")
        if let id = fields["movieId"].flatMap(Int.init), id > 0 { row.filmID = "tmdb-\(id)" }
        if let stars = fields["memberRating"].flatMap(Double.init),
           let rating = Int(exactly: stars * 2), (1...10).contains(rating) { row.rating = rating }
        return row
    }

    /// Match resolved rows before applying. RSS permalinks distinguish numbered rewatches.
    /// ZIP film links don't: consume one diary row and its possible review per viewing.
    public static func newEntries(_ rows: [LetterboxdEntry], excluding previous: [LetterboxdEntry]) -> [LetterboxdEntry] {
        let watches = previous.filter { $0.kind == "diary" || $0.kind == "reviews" }
        var byDay = Dictionary(grouping: watches, by: \.date)
        // The feed is newest first. Match the original viewing before its rewatches.
        return rows.reversed().filter { row in
            guard var day = byDay[row.date] else { return true }
            if day.contains(where: { $0.uri == row.uri }) { return false }
            // A rolling feed may only contain the rewatch, while the ZIP has the first watch.
            var matched = false
            for kind in ["diary", "reviews"] {
                if let index = day.firstIndex(where: {
                    $0.kind == kind && $0.rewatch == row.rewatch && sameFilm(row, $0) && !isActivityLink($0.uri)
                }) {
                    day.remove(at: index)
                    matched = true
                }
            }
            byDay[row.date] = day
            return !matched
        }.reversed()
    }

    private static func isActivityLink(_ uri: String) -> Bool {
        guard let link = letterboxdURL(uri), let parts = path(link) else { return false }
        return parts.count >= 3 && parts[1] == "film"
    }

    private static func sameFilm(_ a: LetterboxdEntry, _ b: LetterboxdEntry) -> Bool {
        if let lhs = a.movieID, let rhs = b.movieID { return lhs == rhs }
        if a.filmID.hasPrefix("tmdb-"), b.filmID.hasPrefix("tmdb-") { return a.filmID == b.filmID }
        return (a.year == nil || b.year == nil || a.year == b.year) &&
            a.title.compare(b.title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Read only the direct RSS fields. Descriptions can contain HTML, spoilers and remote images.
private final class RSSReader: NSObject, XMLParserDelegate {
    var foundChannel = false
    var items = [[String: String]]()
    private var path = [String]()
    private var field: String?
    private var value = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        path.append(name)
        if path == ["rss", "channel"] { foundChannel = true }
        if path == ["rss", "channel", "item"] {
            guard items.count < 500 else { parser.abortParsing(); return }
            items.append([:])
        }
        guard path.count == 4, path[0...2] == ["rss", "channel", "item"] else { return }
        let host = namespaceURI.flatMap { URL(string: $0)?.host }
        if ((namespaceURI ?? "").isEmpty && ["link", "guid", "title"].contains(name)) ||
            (host == "letterboxd.com" && ["filmTitle", "filmYear", "memberRating", "watchedDate", "rewatch"].contains(name)) ||
            (["themoviedb.org", "www.themoviedb.org"].contains(host) && name == "movieId") {
            field = name
            value = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if field != nil, path.count == 4 { value += string }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if field != nil { self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self)) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if path.count == 4, let field {
            items[items.count - 1][field] = value.trimmingCharacters(in: .whitespacesAndNewlines)
            self.field = nil
        }
        path.removeLast()
    }
}
