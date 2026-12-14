#if os(iOS)
import SwiftUI

struct PartnerFilmView: View {
    @ObservedObject var model: LetterboxdPartnerModel
    let film: PartnerFilm
    @State private var relationship: PartnerRelationship?
    @State private var rating = 0
    @State private var queue = false

    var body: some View {
        List {
            if let status = model.status, status.allows("relationship") {
                Section {
                    Link("View on Letterboxd", destination: URL(string: "https://boxd.it")!.appending(path: film.id))
                    LabeledContent("Film ID", value: film.id)
                    Button("Refresh relationship") { load() }
                    if let relationship { Text(relationship.details) }
                } header: { Text(status.account) }
                .designSystemGroupedListRow()
                if let relationship {
                    if status.allows("twoWay") && !status.twoWay.isEmpty {
                        Toggle("Queue offline edits", isOn: $queue)
                    }
                    Section {
                        ForEach(PartnerAction.relationships, id: \.self) { action in
                            if status.allows(action.grant) && (!queue || status.twoWay.contains(action.rawValue)) {
                                control(action, relationship)
                            }
                        }
                        if status.allows("write:log") && !queue {
                            NavigationLink("Log a viewing") {
                                PartnerLogEditor(model: model, film: film, version: relationship.version)
                            }
                        }
                    }
                    .designSystemGroupedListRow()
                }
            }
        }
        .navigationTitle(film.label)
        .partnerScreen(model)
        .onAppear { load() }
        .onChange(of: model.receipt?.operationId) { _, _ in load() }
    }

    private func load() {
        model.perform(keepNotice: true) {
            guard model.status?.allows("relationship") == true else { throw PartnerError.inactive }
            let current = try await model.client.relationship(filmID: film.id)
            relationship = current
            rating = current.rating ?? 0
        }
    }

    @ViewBuilder private func control(_ action: PartnerAction, _ current: PartnerRelationship) -> some View {
        let old = action == .watched ? current.watched : action == .like ? current.liked : current.inWatchlist
        if action == .rating {
            PartnerRatingPicker(rating: $rating, zero: "Clear rating")
        }
        let value: Any = action == .rating ? (rating == 0 ? NSNull() as Any : rating as Any) : !old
        let label = action == .rating ? (rating == 0 ? "Clear rating" : "Rate \(partnerStars(rating))") :
            action == .watched ? (old ? "Mark unwatched" : "Mark watched") :
            action == .like ? (old ? "Unlike" : "Like") :
            (old ? "Remove from watchlist" : "Add to watchlist")
        PartnerChangeButton(model: model, action: action, version: current.version,
                            fields: ["filmId": current.filmId, "value": value],
                            summary: "\(film.label)   \(film.id)\n\(label)", title: label, local: queue,
                            destructive: action == .rating ? rating == 0 : old)
            .disabled(action == .rating && rating == (current.rating ?? 0))
    }
}

struct PartnerRatingPicker: View {
    @Binding var rating: Int
    let zero: String

    var body: some View {
        Picker("Rating", selection: $rating) {
            Text(zero).tag(0)
            ForEach(1...10, id: \.self) { value in Text(partnerStars(value)).tag(value) }
        }
    }
}

struct PartnerChangeButton: View {
    @ObservedObject var model: LetterboxdPartnerModel
    let action: PartnerAction
    let version: String
    let fields: [String: Any]
    let summary: String
    var title = "Preview change"
    var local = false
    var destructive = false
    @State private var preview: PartnerChange?

    var body: some View {
        if let status = model.status, status.allows(action.grant), let member = status.memberId {
            let blocked = model.pending.contains { $0.action == action && $0.filmID == (fields["filmId"] as? String) }
            Button(blocked ? "Review pending changes first" : title) {
                do {
                    preview = try PartnerChange(action, memberID: member, version: version, fields: fields,
                                                summary: summary, local: local, destructive: destructive)
                } catch { model.notice = "Couldn’t prepare this change." }
            }
            .disabled(blocked || version.isEmpty)
            .sheet(item: $preview) { change in
                PartnerConfirmation(model: model, change: change)
            }
        }
    }
}

private struct PartnerConfirmation: View {
    @ObservedObject var model: LetterboxdPartnerModel
    let change: PartnerChange
    var replay = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let status = model.status, change.allowed(by: status) {
                    LabeledContent("Letterboxd", value: status.account)
                    Section(change.action.title) { Text(verbatim: change.summary) }
                    if change.watchlistWarning {
                        Text("Watching, rating or logging a film may remove it from your watchlist.")
                    }
                    if replay {
                        Text("This sends the original operation again. Check for changes already made on Letterboxd.")
                    }
                    Button(change.local && !replay ? "Confirm offline edit" : "Confirm on Letterboxd",
                           role: change.destructive ? .destructive : nil) {
                        dismiss()
                        model.perform {
                            if replay { try await model.send(change) }
                            else { try await model.confirm(change) }
                        }
                    }
                } else { Text("Check your Letterboxd connection and permissions.") }
            }
            .navigationTitle("Review change")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

struct PartnerPendingSection: View {
    @ObservedObject var model: LetterboxdPartnerModel
    let status: LetterboxdPartnerStatus
    @State private var replay: PartnerChange?
    @State private var resolve: PartnerChange?

    var body: some View {
        Section("Pending changes") {
            ForEach(model.pending) { change in
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                    Text(change.action.title).font(.headline)
                    Text(verbatim: change.summary)
                    if let conflict = change.conflict {
                        Text(conflict == "uncertain" ?
                             "Delivery uncertain. Check Letterboxd before marking this reviewed. Don’t post again." :
                             "Change blocked. Compare with Letterboxd and discard before editing the latest version.")
                    } else if change.allowed(by: status) {
                        Button("Review and send") { replay = change }
                    } else { Text("Check permissions and two-way sync settings.") }
                    if let id = change.filmID, status.allows("relationship") {
                        NavigationLink("Compare with current film") {
                            PartnerFilmView(model: model, film: PartnerFilm(id: id, name: "", releaseYear: nil))
                        }
                    }
                    if let username = status.username {
                        Link("Inspect on Letterboxd", destination: URL(string: "https://letterboxd.com")!.appending(path: username))
                    }
                    if change.conflict == "uncertain" {
                        Button("Mark as reviewed") { resolve = change }
                    } else {
                        Button("Discard", role: .destructive) { resolve = change }
                    }
                }
                .buttonStyle(.borderless)
            }
        }
        .designSystemGroupedListRow()
        .sheet(item: $replay) { PartnerConfirmation(model: model, change: $0, replay: true) }
        .alert(item: $resolve) { item in
            if item.conflict == "uncertain" {
                return Alert(title: Text("Checked this change on Letterboxd?"),
                             message: Text("This clears the pending notice without sending again or assuming success."),
                             primaryButton: .default(Text("I checked")) { model.perform { try await model.acknowledge(item) } },
                             secondaryButton: .cancel())
            }
            return Alert(title: Text("Discard this pending change?"),
                         message: Text("This won’t undo anything already sent to Letterboxd."),
                         primaryButton: .destructive(Text("Discard")) { model.perform { try model.discard(item) } },
                         secondaryButton: .cancel())
        }
    }
}
#endif
