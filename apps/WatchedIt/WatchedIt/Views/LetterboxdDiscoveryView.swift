import SwiftUI
import LetterboxdKit

/// Only ever displays the current page. No third-party content is saved in the personal library.
struct LetterboxdDiscoveryView: View {
    @StateObject private var model = LetterboxdPartnerModel()

    var body: some View {
        List {
            Section("On Letterboxd") {
                Link("Friends’ activity", destination: URL(string: "https://letterboxd.com/activity/")!)
                Link("Explore lists", destination: URL(string: "https://letterboxd.com/lists/")!)
                Link("Journal", destination: URL(string: "https://letterboxd.com/journal/")!)
                Link("Festivals", destination: LetterboxdLinks.searchURL("festival"))
            }
            if let status = model.status {
                if status.allows("friends") {
                    NavigationLink("Recent activity from friends") {
                        DiscoveryPage(model: model, resource: "friends", title: "Friends")
                    }
                }
                if status.allows("editorial") {
                    NavigationLink("From the editors") {
                        DiscoveryPage(model: model, resource: "editorial", title: "From the editors")
                    }
                }
            }
        }
        .navigationTitle("Discover")
        .partnerScreen(model)
        .onAppear { if model.client.current { model.perform { try await model.refresh() } } }
    }
}

private struct DiscoveryItem: Decodable, Identifiable {
    let id, title, url: String
    let friendId, type, whenCreated: String?
}

private struct DiscoveryPage: View {
    @ObservedObject var model: LetterboxdPartnerModel
    let resource: String
    let title: String
    var friendID: String?
    @State private var page: PartnerPage<DiscoveryItem>?

    var body: some View {
        List {
            if let status = model.status, status.allows(resource) {
                Button("Refresh") { load() }
                if let page {
                    if page.items.isEmpty { Text("No visible items on this page.") }
                    ForEach(page.items.indices, id: \.self) { index in
                        let item = page.items[index]
                        Section {
                            if let url = letterboxdURL(item.url) { Link(item.title, destination: url) }
                            if let type = item.type {
                                let date = item.whenCreated.flatMap { try? Date($0, strategy: .iso8601) }
                                Text([type.replacingOccurrences(of: "Activity", with: ""), date?.formatted()]
                                    .compactMap { $0 }.joined(separator: "   ")).foregroundStyle(.secondary)
                            }
                            if let id = item.friendId, status.allows("overlap"), status.allows("watchlist") {
                                NavigationLink("On both watchlists") {
                                    DiscoveryPage(model: model, resource: "overlap", title: item.title, friendID: id)
                                }
                            }
                        }
                    }
                    if let next = page.next { Button("Next page") { load(next) } }
                }
            }
        }
        .navigationTitle(title)
        .partnerScreen(model)
        .onAppear { if page == nil { load() } }
    }

    private func load(_ cursor: String? = nil) {
        model.perform {
            var query: [String: String] = [:]
            query["cursor"] = cursor
            query["friendId"] = friendID
            page = nil
            let response: PartnerPage<DiscoveryItem> = try await model.client.request("read/" + resource, query: query)
            page = response
        }
    }
}
