#if os(iOS)
import SwiftUI

private func splitFields(_ text: String) -> [String] {
    text.components(separatedBy: CharacterSet(charactersIn: ",\n"))
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
}

private struct PartnerVisibility: View {
    let privateAccess: Bool
    @Binding var selection: String

    var body: some View {
        if privateAccess {
            Picker("Visibility", selection: $selection) {
                ForEach(["You", "Friends", "Anyone"], id: \.self) { Text($0) }
            }
        } else {
            LabeledContent("Visibility", value: "Anyone")
        }
    }
}

struct PartnerLogEditor: View {
    @ObservedObject var model: LetterboxdPartnerModel
    let film: PartnerFilm
    let version: String
    var existing: PartnerItem?
    @State private var date = Date()
    @State private var updateDate = false
    @State private var rewatch = false
    @State private var rating = 0
    @State private var tags = ""
    @State private var review = ""
    @State private var spoiler = false
    @State private var privacy = "You"
    @Environment(\.dismiss) private var dismiss

    private var visibility: String {
        existing?.privacyPolicy ?? (model.status?.allows("private") == true ? privacy : "Anyone")
    }

    var body: some View {
        Form {
            Section(film.label) {
                if existing == nil {
                    PartnerVisibility(privateAccess: model.status?.allows("private") == true, selection: $privacy)
                } else {
                    LabeledContent("Visibility", value: visibility)
                    Toggle("Replace date and rewatch status", isOn: $updateDate)
                }
                if existing == nil || updateDate {
                    DatePicker("Watched", selection: $date, in: ...Date(), displayedComponents: .date)
                    Toggle("Rewatch", isOn: $rewatch)
                }
                PartnerRatingPicker(rating: $rating, zero: existing == nil ? "None" : "Keep rating")
                TextField(existing == nil ? "Tags, comma separated" : "Replace tags, comma separated", text: $tags)
            }
            if model.status?.allows("write:review") == true {
                Section("Optional review") {
                    TextField(existing == nil ? "Write a review" : "Replace review", text: $review, axis: .vertical)
                    Toggle("Contains spoilers", isOn: $spoiler)
                }
            }
            preview
        }
        .navigationTitle(existing == nil ? "Log a viewing" : "Edit diary entry")
        .partnerScreen(model)
        .onChange(of: model.receipt?.operationId) { _, _ in dismiss() }
    }

    private var preview: some View {
        var fields: [String: Any] = [:]
        var lines = [film.label + "   " + film.id, "Visibility: \(visibility)"]
        if let existing {
            fields["logId"] = existing.id
            lines.append("Edit entry: \(existing.id)")
        } else {
            fields["filmId"] = film.id
            fields["privacyPolicy"] = visibility
        }
        if existing == nil || updateDate {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.dateFormat = "yyyy-MM-dd"
            let day = formatter.string(from: date)
            fields["diaryDetails"] = ["diaryDate": day, "rewatch": rewatch] as [String: Any]
            lines.append(day + (rewatch ? "   Rewatch" : "   First watch"))
        }
        if rating > 0 {
            fields["rating"] = rating
            lines.append("Rating: " + partnerStars(rating))
        }
        let values = splitFields(tags)
        if !values.isEmpty {
            fields["tags"] = values
            lines.append("Set tags: " + values.joined(separator: ", "))
        }
        if model.status?.allows("write:review") == true, !review.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fields["review"] = ["text": review, "containsSpoilers": spoiler] as [String: Any]
            lines.append((existing == nil ? "Review" : "Replace review") +
                         (spoiler ? "   Spoilers" : "   No spoilers") + "\n" + review)
        }
        return PartnerChangeButton(model: model, action: existing == nil ? .log : .editLog, version: version,
                                   fields: fields, summary: lines.joined(separator: "\n"), destructive: existing != nil)
            .disabled(fields.count == 1 || values.count > 50 || values.contains { $0.count > 128 } || review.count > 100_000)
    }
}

struct PartnerFavoritesEditor: View {
    @ObservedObject var model: LetterboxdPartnerModel
    let profile: PartnerItem
    @State private var ids = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let original = (profile.favorites ?? []).map(\.id)
        let values = splitFields(ids)
        Form {
            Section("Up to four Letterboxd film IDs, in order") {
                TextField("Separate IDs with commas", text: $ids, axis: .vertical)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
            }
            PartnerChangeButton(model: model, action: .favorites, version: profile.version ?? "",
                                fields: ["filmIds": values],
                                summary: "Current: \(original.joined(separator: ", "))\n" +
                                    (values.isEmpty ? "Remove all favorites" : "New order: " + values.joined(separator: ", ")),
                                destructive: true)
                .disabled(values == original || values.count > 4 || Set(values).count != values.count ||
                          !values.allSatisfy(validPartnerID))
        }
        .navigationTitle("Edit favorites")
        .partnerScreen(model)
        .onAppear { ids = original.joined(separator: ", ") }
        .onChange(of: model.receipt?.operationId) { _, _ in dismiss() }
    }
}

struct PartnerListEditor: View {
    @ObservedObject var model: LetterboxdPartnerModel
    let source: PartnerItem
    var editing = false
    @State private var name = ""
    @State private var ranked = false
    @State private var privacy = "You"
    @State private var ids = ""
    @State private var update = false
    @State private var position = ""
    @State private var newPosition = ""
    @State private var notes = ""
    @State private var spoiler = false
    @Environment(\.dismiss) private var dismiss

    private var visibility: String {
        source.sharePolicy ?? (model.status?.allows("private") == true ? privacy : "Anyone")
    }

    var body: some View {
        Form {
            Section {
                TextField("List name", text: $name)
                Toggle("Ranked", isOn: $ranked)
                if !editing {
                    PartnerVisibility(privateAccess: model.status?.allows("private") == true, selection: $privacy)
                } else {
                    LabeledContent("Visibility", value: visibility)
                    Toggle("Edit an existing entry", isOn: $update)
                }
            }
            Section {
                if update {
                    TextField("Current position (starts at 1)", text: $position).keyboardType(.numberPad)
                } else {
                    TextField("Letterboxd film IDs, comma separated", text: $ids, axis: .vertical)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                }
                if update || splitFields(ids).count == 1 {
                    if editing {
                        TextField("New position (starts at 1)", text: $newPosition).keyboardType(.numberPad)
                    }
                    TextField("Set entry notes", text: $notes, axis: .vertical)
                    Toggle("Contains spoilers", isOn: $spoiler)
                }
            } header: {
                Text(update ? "Move or annotate" : "Add films in order")
            } footer: {
                Text("Add up to 100 films. Add a single film to include notes.")
            }
            preview
        }
        .navigationTitle(editing ? "Edit list" : "Create list")
        .partnerScreen(model)
        .onAppear {
            name = source.name ?? ""
            ranked = source.ranked == true
        }
        .onChange(of: model.receipt?.operationId) { _, _ in dismiss() }
    }

    private var preview: some View {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let published = editing ? source.published == true : visibility == "Anyone"
        var fields: [String: Any] = ["name": title, "ranked": ranked]
        var lines = [title, ranked ? "Ranked" : "Unranked", "Visibility: \(visibility)",
                     published ? "Published" : "Unpublished"]
        if editing {
            fields["listId"] = source.id
            lines.insert("Edit \(source.name ?? source.id)   \(source.id)", at: 0)
        } else { fields["sharePolicy"] = visibility }
        let films = splitFields(ids)
        var entries: [[String: Any]] = []
        var valid = !title.isEmpty && title.count <= 200
        if update {
            let index = Int(position) ?? 0
            valid = valid && index > 0 && index <= (source.filmCount ?? 0) && (!notes.isEmpty || !newPosition.isEmpty)
            entries = [["action": "UPDATE", "position": max(0, index) - 1]]
            lines.append("Replace details of entry \(index)")
        } else if !films.isEmpty {
            valid = valid && films.count <= 100 && films.allSatisfy(validPartnerID)
            entries = films.map { ["action": "ADD", "film": $0] }
            lines.append("Add in order: " + films.joined(separator: ", "))
        } else {
            valid = valid && editing && (title != source.name || ranked != source.ranked)
        }
        if entries.count == 1 {
            if !newPosition.isEmpty {
                let new = Int(newPosition) ?? 0
                valid = valid && (1...100_001).contains(new)
                entries[0]["newPosition"] = max(0, new) - 1
                lines.append("New position: \(new)")
            }
            if !notes.isEmpty {
                entries[0]["notes"] = notes
                entries[0]["containsSpoilers"] = spoiler
                lines.append((spoiler ? "Notes   Spoilers" : "Notes   No spoilers") + "\n" + notes)
            }
        }
        if !entries.isEmpty { fields["entries"] = entries }
        return PartnerChangeButton(model: model, action: editing ? .editList : .createList, version: source.version ?? "",
                                   fields: fields, summary: lines.joined(separator: "\n"), destructive: editing)
            .disabled(!valid)
    }
}
#endif
