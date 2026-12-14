#if os(iOS)
import LetterboxdKit
import SwiftUI

struct LetterboxdActivityView: View {
    @ObservedObject private var library = LetterboxdLibrary.shared
    @AppStorage("letterboxd.rss.consentedProfile") private var profile = ""
    @AppStorage("letterboxd.rss.lastRefresh") private var lastRefresh = 0.0
    @State private var input = ""
    @State private var consent = false
    @State private var activity: LetterboxdActivityFeed.Activity?
    @State private var request: Task<Void, Never>?
    @State private var message: String?
    @State private var bookmarks = LetterboxdLinkStore().bookmarks

    var body: some View {
        List {
            if let feed = LetterboxdActivityFeed(profile) {
                Section {
                    Text(verbatim: feed.url.absoluteString)
                    Button {
                        refresh(feed)
                    } label: {
                        if request == nil {
                            Label("Refresh activity", systemImage: "arrow.clockwise")
                        } else {
                            ProgressView("Refreshing…")
                        }
                    }
                    .disabled(request != nil)
                    if lastRefresh > 0 {
                        LabeledContent("Last refreshed", value: Date(timeIntervalSince1970: lastRefresh).formatted())
                    }
                    Button("Turn off and forget profile", role: .destructive, action: disconnect)
                } footer: {
                    Text("Refresh checks only your recent public activity. Turning it off keeps your imports and bookmarks.")
                }
                .designSystemGroupedListRow()
            } else {
                setup
            }
            if let message {
                Text(message).designSystemGroupedListRow()
            }
            if let activity {
                preview(activity)
            }
        }
        .navigationTitle("Letterboxd activity")
        .designSystemGroupedListStyle()
        .onDisappear {
            request?.cancel()
            request = nil
        }
    }

    private var setup: some View {
        Section {
            TextField("Your username or RSS URL", text: $input)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onChange(of: input) { consent = false }
            if let feed = LetterboxdActivityFeed(input) {
                Text(verbatim: feed.url.absoluteString).foregroundStyle(.secondary)
                Toggle("This is my profile. Allow manual refresh.", isOn: $consent)
                Button("Enable activity feed") {
                    profile = feed.username
                    lastRefresh = 0
                }
                .disabled(!consent)
            } else if !input.isEmpty {
                Text("Enter a username or a URL like https://letterboxd.com/username/rss/.")
            }
        } header: {
            Text("Your public RSS feed")
        } footer: {
            Text("Your username is saved on this device. Only Refresh contacts Letterboxd to fetch recent public activity. Preview before importing. For complete history, use your ZIP export.")
        }
        .designSystemGroupedListRow()
    }

    @ViewBuilder
    private func preview(_ activity: LetterboxdActivityFeed.Activity) -> some View {
        let rows = activity.preview.rows
        let additions = LetterboxdActivityFeed.newEntries(rows, excluding: library.entries)
        let newIDs = Set(additions.map(\.id))
        Section {
            ForEach(activity.preview.warnings, id: \.self) { Text($0) }
            if rows.isEmpty && activity.lists.isEmpty {
                Text("No recent activity found.")
            }
            ForEach(rows) { row in
                if let url = letterboxdURL(row.uri) {
                    Link(destination: url) {
                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                            Text(verbatim: row.title)
                            Text(verbatim: details(row, isNew: newIDs.contains(row.id)))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if !additions.isEmpty {
                Button("Import new activity (\(additions.count))") {
                    do {
                        try library.apply(additions)
                        message = "New activity imported on this device."
                    } catch {
                        message = error.localizedDescription
                    }
                }
            }
        } header: {
            Text("Recent activity preview")
        } footer: {
            Text("Open a title to read it on Letterboxd. Review text and list contents aren’t imported.")
        }
        .designSystemGroupedListRow()

        if !activity.lists.isEmpty {
            Section("Recent lists") {
                ForEach(activity.lists, id: \.url) { list in
                    HStack(spacing: DesignSystem.Spacing.md) {
                        Link(destination: list.url) { Text(verbatim: list.title) }
                        Spacer()
                        if let link = LetterboxdLink(list.url) {
                            let saved = bookmarks.contains(list.url)
                            Button {
                                let store = LetterboxdLinkStore()
                                store.toggleBookmark(link)
                                bookmarks = store.bookmarks
                            } label: {
                                Label(saved ? "Remove bookmark" : "Bookmark list",
                                      systemImage: saved ? "bookmark.fill" : "bookmark")
                                    .labelStyle(.iconOnly)
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                }
            }
            .designSystemGroupedListRow()
        }
    }

    private func details(_ row: LetterboxdEntry, isNew: Bool) -> String {
        var parts = [row.date, row.kind == "reviews" ? "Review" : "Diary"]
        if row.rewatch { parts.append("Rewatch") }
        if let rating = row.rating { parts.append("\((Double(rating) / 2).formatted()) stars") }
        if !isNew { parts.append("Already imported") }
        else if row.movieID == nil { parts.append("Unmatched") }
        return parts.joined(separator: "   ")
    }

    private func refresh(_ feed: LetterboxdActivityFeed) {
        activity = nil
        message = nil
        request = Task {
            do {
                var result = try await feed.refresh()
                guard !Task.isCancelled else { return }
                result.preview = library.preview(result.preview)
                activity = result
                lastRefresh = Date.now.timeIntervalSince1970
            } catch {
                guard !Task.isCancelled else { return }
                message = "Couldn’t read your public feed. Check your profile and try again."
            }
            request = nil
        }
    }

    private func disconnect() {
        request?.cancel()
        request = nil
        activity = nil
        message = nil
        lastRefresh = 0
        profile = ""
        input = ""
        consent = false
    }
}
#endif
