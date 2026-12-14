#if os(iOS)
import SwiftUI

struct LetterboxdPartnerView: View {
    @StateObject private var model = LetterboxdPartnerModel()
    @State private var write = false
    @State private var includePrivate = false
    @State private var refreshAccess = false
    @State private var disconnect = false
    @State private var filmID = ""

    var body: some View {
        List {
            if model.client.current {
                if let status = model.status {
                    if !status.enabled {
                        Text("Connected accounts aren’t enabled. You can still use Letterboxd links and file imports.")
                    }
                    if status.connected {
                        account(status)
                        if status.active {
                            library(status)
                            if status.allows("twoWay") { sync(status) }
                        }
                        if !model.pending.isEmpty { PartnerPendingSection(model: model, status: status) }
                    } else if status.enabled {
                        consent(status)
                    }
                }
                Button("Refresh status") { model.perform { try await model.refresh() } }
            } else {
                Text("Sign in to Min Cloud to check connected account availability.")
            }
        }
        .navigationTitle("Letterboxd")
        .partnerScreen(model)
        .onAppear {
            if model.client.current { model.perform { try await model.refresh() } }
        }
        .confirmationDialog("Disconnect Letterboxd?", isPresented: $disconnect, titleVisibility: .visible) {
            Button("Disconnect and discard pending changes", role: .destructive) {
                write = false
                includePrivate = false
                refreshAccess = false
                model.perform { try await model.disconnect() }
            }
        } message: {
            Text("This won’t undo changes already sent. Remove imported data separately in Letterboxd settings.")
        }
    }

    private func consent(_ status: LetterboxdPartnerStatus) -> some View {
        Section {
            if status.capabilities.contains("private") { Toggle("Include private data", isOn: $includePrivate) }
            if status.capabilities.contains("refresh") { Toggle("Keep access refreshed", isOn: $refreshAccess) }
            if status.capabilities.contains(where: { $0.hasPrefix("write:") }) {
                Toggle("Allow confirmed writes", isOn: $write)
            }
            Button("Connect with Letterboxd") {
                let options = ["write": write, "private": includePrivate, "refresh": refreshAccess]
                model.perform { try await model.connect(options: options) }
            }
        } header: {
            Text("Read access")
        } footer: {
            Text("Min Cloud manages authorization. Choose what to preview and import after connecting.")
        }
        .designSystemGroupedListRow()
    }

    private func account(_ status: LetterboxdPartnerStatus) -> some View {
        Section {
            LabeledContent("Member", value: status.account)
            LabeledContent("Last sync", value: status.lastSyncAt ?? "Never")
            LabeledContent("Pending in Min Cloud", value: String(status.pendingChanges))
            LabeledContent("Pending on this device", value: String(model.pending.count))
            if status.pendingChanges > 0 {
                Text("Some deliveries are uncertain. Check your account on Letterboxd before posting again.")
            }
            if status.needsReconnect {
                Text("Disconnect and link again to restore access.")
            } else if status.enabled {
                Button(status.paused ? "Resume" : "Pause") {
                    model.perform { try await model.setPaused(!status.paused) }
                }
            }
            Button("Disconnect", role: .destructive) { disconnect = true }
        } header: {
            Text("Connected account")
        } footer: {
            Text("Disconnect before signing out or changing permissions. Imported data stays on this device.")
        }
        .designSystemGroupedListRow()
    }

    @ViewBuilder private func library(_ status: LetterboxdPartnerStatus) -> some View {
        Section {
            ForEach(PartnerResource.allCases, id: \.self) { resource in
                if resource != .listEntries && status.allows(resource.rawValue) {
                    NavigationLink(resource.title) { PartnerBrowser(model: model, resource: resource) }
                }
            }
        } header: {
            Text("Preview library")
        } footer: {
            Text(status.allows("private") ? "Private data may be included." : "Private data isn’t requested.")
        }
        .designSystemGroupedListRow()
        if status.allows("relationship") {
            Section("Film relationship") {
                TextField("Letterboxd film ID", text: $filmID)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                NavigationLink("Check film") {
                    PartnerFilmView(model: model, film: PartnerFilm(id: filmID, name: "", releaseYear: nil))
                }
                .disabled(!validPartnerID(filmID))
            }
            .designSystemGroupedListRow()
        }
        Section("Community on Letterboxd") {
            Link("Friends’ activity", destination: URL(string: "https://letterboxd.com/activity/")!)
            Link("Explore lists", destination: URL(string: "https://letterboxd.com/lists/")!)
            Link("Journal", destination: URL(string: "https://letterboxd.com/journal/")!)
        }
        .designSystemGroupedListRow()
    }

    private func sync(_ status: LetterboxdPartnerStatus) -> some View {
        Section {
            ForEach(PartnerAction.relationships, id: \.self) { action in
                if status.allows(action.grant) {
                    Toggle(action.title, isOn: Binding {
                        status.twoWay.contains(action.rawValue)
                    } set: { enabled in
                        var choices = status.twoWay
                        if enabled { choices.insert(action.rawValue) } else { choices.remove(action.rawValue) }
                        model.perform { try await model.sync(choices) }
                    })
                }
            }
        } header: {
            Text("Two-way sync")
        } footer: {
            Text("Allow offline edits for selected fields. Review each change before sending. Imports never post back.")
        }
        .designSystemGroupedListRow()
    }
}

func validPartnerID(_ id: String) -> Bool {
    (1...64).contains(id.utf8.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
}

extension View {
    func partnerScreen(_ model: LetterboxdPartnerModel) -> some View {
        designSystemGroupedListStyle()
            .disabled(model.busy)
            .safeAreaInset(edge: .top) {
                if model.busy {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let notice = model.notice {
                    HStack {
                        Text(notice).font(.callout)
                        Spacer()
                        Button("Dismiss", systemImage: "xmark") { model.notice = nil }.labelStyle(.iconOnly)
                    }
                    .padding(.horizontal, DesignSystem.Spacing.screenHorizontalPadding)
                    .padding(.vertical, DesignSystem.Spacing.sm)
                    .background(.regularMaterial)
                }
            }
    }
}
#endif
