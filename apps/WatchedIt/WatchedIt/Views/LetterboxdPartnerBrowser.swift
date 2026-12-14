#if os(iOS)
import SwiftUI
import LetterboxdKit

struct PartnerBrowser: View {
    @ObservedObject var model: LetterboxdPartnerModel
    let resource: PartnerResource
    var list: PartnerItem?
    @State private var items: [PartnerItem] = []
    @State private var cursor: String?
    @State private var loaded = false
    @State private var preview: LetterboxdPreview?
    @State private var lastReceipt: UUID?

    var body: some View {
        List {
            if let status = model.status, status.allows(resource.rawValue) {
                Section {
                    Button("Refresh") { load() }
                    if !items.isEmpty && resource != .lists {
                        Button("Preview import of loaded films") { prepareImport() }
                    }
                } footer: {
                    Text("From Letterboxd   \(status.account)")
                }
                .designSystemGroupedListRow()
                if loaded && items.isEmpty { Text("No entries in this selection.") }
                ForEach(items) { item in
                    Section {
                        row(item, status)
                    }
                    .designSystemGroupedListRow()
                }
                if let cursor { Button("Load more") { load(cursor) } }
            } else {
                Text("Check your Letterboxd connection.")
            }
        }
        .navigationTitle(list?.name ?? resource.title)
        .partnerScreen(model)
        .onAppear {
            if !loaded || lastReceipt != model.receipt?.operationId { load() }
        }
        .sheet(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
            if let preview { PartnerImport(preview: preview) }
        }
    }

    @ViewBuilder private func row(_ item: PartnerItem, _ status: LetterboxdPartnerStatus) -> some View {
        switch resource {
        case .profile:
            Text("@\(item.username ?? item.id)")
            ForEach(item.favorites ?? []) { film in filmLink(film, status) }
            if status.allows("write:favorites") {
                NavigationLink("Edit favorites") { PartnerFavoritesEditor(model: model, profile: item) }
            }
            if status.allows("write:createList") {
                NavigationLink("Create a list") { PartnerListEditor(model: model, source: item) }
            }
        case .lists:
            let title = item.name ?? item.id
            if status.allows("listEntries") {
                NavigationLink(title) { PartnerBrowser(model: model, resource: .listEntries, list: item) }
            } else { Text(verbatim: title) }
            Text("\(item.filmCount ?? 0) films   \(item.sharePolicy ?? "")").foregroundStyle(.secondary)
            if status.allows("write:editList") {
                NavigationLink("Edit list") { PartnerListEditor(model: model, source: item, editing: true) }
            }
        default:
            if let film = item.movie {
                filmLink(film, status)
                let details = [item.diaryDetails?.diaryDate, item.rating.map(partnerStars), item.privacyPolicy,
                               item.rank.map { "#\($0)" }].compactMap { $0 }.joined(separator: "   ")
                if !details.isEmpty { Text(details).foregroundStyle(.secondary) }
                if item.containsSpoilers == true { Text("Spoiler hidden") }
                else if let notes = item.notes { Text(verbatim: notes) }
                if let url = item.reviewUrl.flatMap(letterboxdURL) {
                    Link("Read review on Letterboxd", destination: url)
                }
                if [.diary, .reviews].contains(resource), status.allows("write:editLog") {
                    NavigationLink("Edit diary entry") {
                        PartnerLogEditor(model: model, film: film, version: item.version ?? "", existing: item)
                    }
                }
            }
        }
    }

    @ViewBuilder private func filmLink(_ film: PartnerFilm, _ status: LetterboxdPartnerStatus) -> some View {
        if status.allows("relationship") {
            NavigationLink(film.label) { PartnerFilmView(model: model, film: film) }
        } else {
            Text(verbatim: film.label)
        }
        Text("Letterboxd ID   \(film.id)").font(.caption).textSelection(.enabled)
    }

    private func load(_ next: String? = nil) {
        model.perform {
            guard model.status?.allows(resource.rawValue) == true else { throw PartnerError.inactive }
            var query = ["limit": "50"]
            query["cursor"] = next
            query["listId"] = list?.id
            let page: PartnerPage<PartnerItem> = try await model.client.request("read/" + resource.rawValue, query: query)
            if next == nil { items.removeAll() }
            var known = Set(items.map(\.id))
            items += page.items.filter { known.insert($0.id).inserted }
            cursor = page.next != next ? page.next : nil
            loaded = true
            lastReceipt = model.receipt?.operationId
        }
    }

    private func prepareImport() {
        var input = LetterboxdPreview()
        var counts: [String: Int] = [:]
        for (index, item) in items.enumerated() {
            for var row in item.entries(for: resource, list: list, offset: index) {
                let id = row.id
                row.occurrence = counts[id, default: 0]
                counts[id, default: 0] += 1
                input.rows.append(row)
            }
        }
        preview = LetterboxdLibrary.shared.preview(input)
    }
}

private struct PartnerImport: View {
    let preview: LetterboxdPreview
    @ObservedObject private var library = LetterboxdLibrary.shared
    @State private var chosen: Set<String> = []
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let prior = Dictionary(library.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let changed = preview.rows.filter { $0 != prior[$0.id] }
        return NavigationStack {
            List {
                Section {
                    Button("Select new and changed") { chosen = Set(changed.map(\.id)) }
                    Button("Clear selection") { chosen.removeAll() }
                } footer: {
                    Text("Imports are private. Unmatched films stay available for matching later. Missing items won’t be deleted.")
                }
                if failed { Text("Couldn’t save changes. Check local imports in Settings.") }
                ForEach(preview.rows) { row in
                    let previous = prior[row.id]
                    let state = previous == row ? "Unchanged" : previous == nil ? "New" : "Changed"
                    Toggle(isOn: Binding {
                        chosen.contains(row.id)
                    } set: { include in
                        if include { chosen.insert(row.id) } else { chosen.remove(row.id) }
                    }) {
                        VStack(alignment: .leading) {
                            Text(verbatim: row.title)
                            Text([state, row.movieID != nil ? "Matched" :
                                preview.ambiguous.contains(row.id) ? "Ambiguous" : "Unmatched",
                                  row.date, row.rating.map(partnerStars) ?? ""]
                                .filter { !$0.isEmpty }.joined(separator: "   ")).font(.caption)
                        }
                    }.disabled(previous == row)
                }
            }
            .navigationTitle("Import preview")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import \(chosen.count)") {
                        do {
                            try library.apply(changed.filter { chosen.contains($0.id) })
                            dismiss()
                        } catch { failed = true }
                    }.disabled(chosen.isEmpty)
                }
            }
        }
    }
}
#endif
