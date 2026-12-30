import SwiftUI
import SwiftData

struct MinCloudAccountView: View {
    @State private var email = MinCloudSettings.email ?? ""
    @State private var password = ""
    @State private var displayName = ""
    @State private var statusMessage: String?
    @State private var isWorking = false
    @State private var confirmDisconnect = false
    @State private var iCloudBackupEnabled = MinCloudSettings.iCloudBackupEnabled
    @State private var showListUpload = false
    @Query(filter: #Predicate<DataSource> { $0.type == "local" && $0.accountKey == nil }, sort: \DataSource.name)
    private var deviceLists: [DataSource]

    var body: some View {
        List {
            Section {
                NavigationLink("Letterboxd") { LetterboxdSettingsView() }
            }
            .designSystemGroupedListRow()

            Section {
                if MinCloudSettings.isSignedIn {
                    LabeledContent("Signed in as", value: MinCloudSettings.handle.map { "@\($0)" } ?? MinCloudSettings.email ?? "account")
                    if !deviceLists.isEmpty {
                        Button("Add this device's lists", systemImage: DesignSystem.Icon.listRectangle) { showListUpload = true }
                            .disabled(isWorking)
                    }
                    Button(role: .destructive) {
                        Task { await prepareSignOut() }
                    } label: {
                        Label("Sign out", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    .disabled(isWorking)
                } else {
                    TextField("Email", text: $email)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                    TextField("Display name", text: $displayName)
                    Button {
                        Task { await signIn() }
                    } label: {
                        Label("Sign in", systemImage: "person.crop.circle")
                    }
                    .disabled(isWorking || email.isEmpty || password.count < 8)
                    Button {
                        Task { await register() }
                    } label: {
                        Label("Create account", systemImage: "person.badge.plus")
                    }
                    .disabled(isWorking || email.isEmpty || password.count < 8)
                }
            } header: {
                Text("Min Cloud")
            } footer: {
                Text("Server-side catalogs, streaming refresh, and notifications. Local fetching stays as a backup when the service is unreachable.")
            }
            .designSystemGroupedListRow()

            Section {
                Toggle("iCloud backup", isOn: $iCloudBackupEnabled)
            } header: {
                Text("Device backup")
            } footer: {
                Text("iCloud is optional. Turn it off if Min Cloud is your sync, or keep it as a backup. The app still works with neither.")
            }
            .designSystemGroupedListRow()

            if let statusMessage {
                Section {
                    Text(statusMessage)
                        .foregroundStyle(DesignSystem.Color.textSecondary)
                }
                .designSystemGroupedListRow()
            }
        }
        .navigationTitle("Min Cloud")
        .designSystemGroupedListStyle()
        .confirmationDialog("Disconnect Letterboxd and sign out?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect and sign out", role: .destructive) {
                Task { await signOut(disconnect: true) }
            }
        } message: {
            Text("Pending Letterboxd changes on this device will be discarded. Your private imports will remain.")
        }
        .sheet(isPresented: $showListUpload) { UploadListsView(lists: deviceLists) }
        .onChange(of: iCloudBackupEnabled) { _, enabled in
            MinCloudSettings.iCloudBackupEnabled = enabled
        }
    }

    private func signIn() async {
        isWorking = true
        defer { isWorking = false }
        do {
            _ = try await MinCloudClient.shared.login(email: email, password: password)
            await MinCloudLibrarySync.shared.syncOnSignIn()
            await MinCloudListSync.shared.syncNow()
            showListUpload = !deviceLists.isEmpty
            statusMessage = "Signed in. Catalog and library now sync through Min Cloud."
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func register() async {
        isWorking = true
        defer { isWorking = false }
        do {
            _ = try await MinCloudClient.shared.register(
                email: email,
                password: password,
                displayName: displayName.isEmpty ? nil : displayName
            )
            await MinCloudLibrarySync.shared.syncOnSignIn()
            await MinCloudListSync.shared.syncNow()
            showListUpload = !deviceLists.isEmpty
            statusMessage = "Account created. This device will prefer Min Cloud and keep local fetch as backup."
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func prepareSignOut() async {
        isWorking = true
        defer { isWorking = false }
        let client = LetterboxdPartnerClient()
        let status: LetterboxdPartnerStatus? = try? await client.request("status")
        if status?.connected == true { confirmDisconnect = true }
        else { await signOut(disconnect: false, verified: status != nil) }
    }

    private func signOut(disconnect: Bool, verified: Bool = true) async {
        isWorking = true
        defer { isWorking = false }
        var notice = verified ? "Signed out. Local catalog and optional iCloud backup still work." :
            "Signed out. Couldn’t check connected accounts. If you linked Letterboxd, check access there."
        if disconnect {
            let model = LetterboxdPartnerModel()
            do {
                try await model.refresh()
                try await model.disconnect()
                notice = "Signed out. " + (model.notice ?? "")
            } catch {
                notice = "Signed out. Couldn’t confirm disconnection. Check and revoke access in Letterboxd."
            }
        }
        await MinCloudClient.shared.logout()
        MinCloudListSync.shared.signedOut()
        statusMessage = notice
    }
}
