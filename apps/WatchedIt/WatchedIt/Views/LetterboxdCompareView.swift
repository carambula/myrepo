import SwiftUI
import LetterboxdKit

/// Resolve the film by its catalog identifier. Never send a guessed slug, local note or inferred viewing.
struct LetterboxdCompareView: View {
    let movie: Movie
    @StateObject private var model = LetterboxdPartnerModel()
    @ObservedObject private var library = LetterboxdLibrary.shared
    @State private var relationship: PartnerRelationship?
    private struct Incoming: Identifiable {
        let row: LetterboxdEntry
        let present: Bool
        var id: String { row.id }
    }
    @State private var incoming: Incoming?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if let status = model.status, status.allows("relationship"), let relationship {
                Section(status.account) {
                    Text(relationship.details)
                    NavigationLink("Edit on Letterboxd") {
                        PartnerFilmView(model: model, film: PartnerFilm(id: relationship.filmId, name: movie.title, releaseYear: movie.year))
                    }
                }
                if status.allows("twoWay") {
                    ForEach(PartnerAction.relationships.filter { status.twoWay.contains($0.rawValue) }, id: \.self) { action in
                        comparison(action, relationship)
                    }
                }
                if !model.pending.isEmpty { PartnerPendingSection(model: model, status: status) }
            } else if let status = model.status, !status.allows("relationship") {
                Text("This requires an active Letterboxd connection with permission to read film status.")
            }
            Button("Refresh") { load() }
        }
        .navigationTitle(movie.title)
        .partnerScreen(model)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        .onAppear { load() }
        .onChange(of: model.receipt?.operationId) { load() }
        .alert(item: $incoming) { change in
            Alert(title: Text("Replace \(change.row.kind) for \(movie.title)?"),
                  message: Text("This updates the private copy on this device only. Saved, podcast progress and past viewings won’t change."),
                  primaryButton: .default(Text("Replace")) {
                      do { try library.setRelationship(change.row, present: change.present) }
                      catch { model.notice = error.localizedDescription }
                  }, secondaryButton: .cancel())
        }
    }

    private func load() {
        model.perform(keepNotice: true) {
            relationship = nil
            try await model.refresh()
            guard model.status?.allows("relationship") == true, let id = movie.tmdbId else { return }
            let page: PartnerPage<PartnerRelationship> = try await model.client.request("read/relationship", query: ["tmdbId": String(id)])
            guard let item = page.items.first else { throw PartnerError.invalidResponse }
            relationship = item
        }
    }

    @ViewBuilder private func comparison(_ action: PartnerAction, _ remote: PartnerRelationship) -> some View {
        let kind = action == .rating ? "ratings" : action == .like ? "likes" : action.rawValue
        let entry = library.entries.first { $0.movieID == movie.id && $0.kind == kind }
        let local = action == .rating ? entry?.rating : (entry == nil ? nil : 1)
        let flag = action == .watched ? remote.watched : action == .like ? remote.liked : remote.inWatchlist
        let other = action == .rating ? remote.rating : (flag ? 1 : nil)
        let localLabel = action == .rating ? local.map(partnerStars) ?? "No rating" : local == nil ? "Not recorded" : "Yes"
        let remoteLabel = action == .rating ? other.map(partnerStars) ?? "No rating" : other == nil ? "No" : "Yes"
        Section(action.title) {
            LabeledContent("Private copy", value: localLabel)
            LabeledContent("Letterboxd", value: remoteLabel)
            if local != other {
                Button(other == nil ? "Remove from private copy" : "Use Letterboxd value") {
                    var row = LetterboxdEntry(kind: kind, title: movie.title, year: movie.year)
                    row.movieID = movie.id
                    row.uri = "https://boxd.it/\(remote.filmId)"
                    if action == .rating { row.rating = other }
                    incoming = Incoming(row: row, present: other != nil)
                }
                // Missing data is not consent to delete a remote record.
                if let local {
                    PartnerChangeButton(model: model, action: action, version: remote.version,
                                        fields: ["filmId": remote.filmId, "value": action == .rating ? local as Any : true],
                                        summary: "\(movie.title)   \(action.title)\n\(remoteLabel) → \(localLabel)",
                                        title: "Queue private value for Letterboxd", local: true)
                }
            }
        }
    }
}
