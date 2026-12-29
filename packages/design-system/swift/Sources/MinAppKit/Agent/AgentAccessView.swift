import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Settings entry point for Agent Access.
///
/// Apps with their own Min Cloud account screen pass it as `signIn`, so signing in
/// there keeps doing whatever else the app does on sign-in. The others get the shared screen.
public struct AgentSettingsLink: View {
    public let app: AgentAppID
    public var exporter: AgentLibraryExporting?
    public var session: any AgentCloudSessionProviding
    private let signIn: (() -> AnyView)?

    public init(
        app: AgentAppID,
        exporter: AgentLibraryExporting? = nil,
        session: (any AgentCloudSessionProviding)? = nil
    ) {
        self.app = app
        self.exporter = exporter
        self.session = session ?? AgentCloudUserDefaultsSession.shared
        self.signIn = nil
    }

    public init<SignIn: View>(
        app: AgentAppID,
        exporter: AgentLibraryExporting? = nil,
        session: (any AgentCloudSessionProviding)? = nil,
        @ViewBuilder signIn: @escaping () -> SignIn
    ) {
        self.app = app
        self.exporter = exporter
        self.session = session ?? AgentCloudUserDefaultsSession.shared
        self.signIn = { AnyView(signIn()) }
    }

    public var body: some View {
        NavigationLink {
            AgentAccessView(app: app, exporter: exporter, session: session, signIn: signIn)
        } label: {
            Label("Connect and manage agents", systemImage: "cpu")
        }
    }
}

/// Who is connected, one button to connect another, and Revoke on every row.
/// No token is created, shown or stored here: the agent makes its own and Min Cloud keeps only a hash.
public struct AgentAccessView: View {
    public let app: AgentAppID
    private let exporter: AgentLibraryExporting?
    private let session: any AgentCloudSessionProviding
    private let signIn: (() -> AnyView)?

    @StateObject private var model: AgentPairingModel
    @ObservedObject private var uploader: AgentSnapshotUploader
    @Environment(\.scenePhase) private var scenePhase
    @State private var revoking: AgentCloudConnection?
    @State private var undoNote: String?

    public init(
        app: AgentAppID,
        exporter: AgentLibraryExporting? = nil,
        session: (any AgentCloudSessionProviding)? = nil,
        signIn: (() -> AnyView)? = nil
    ) {
        let resolved = session ?? AgentCloudUserDefaultsSession.shared
        self.app = app
        self.exporter = exporter
        self.session = resolved
        self.signIn = signIn
        _model = StateObject(wrappedValue: AgentPairingModel(client: AgentCloudConnectionClient(session: resolved)))
        // The shared uploader is the one the app's root view uses, so both show the same thing.
        _uploader = ObservedObject(wrappedValue: session == nil
            ? AgentSnapshotUploader.shared(for: app)
            : AgentSnapshotUploader(app: app, client: AgentCloudConnectionClient(session: resolved)))
    }

    public var body: some View {
        List {
            connectSection

            if let problem = model.listProblem {
                Section {
                    Text(problem)
                        .foregroundStyle(.red)
                }
            }

            if model.hasLoaded, !model.needsSignIn {
                connectedSection
            }

            if exporter != nil {
                shortcutsSection
                libraryCopySection
            }

            if signIn == nil, model.hasLoaded, !model.needsSignIn {
                Section {
                    NavigationLink {
                        MinCloudSignInView(session: session)
                    } label: {
                        Label("Min Cloud account", systemImage: "person.crop.circle")
                    }
                }
            }
        }
        .navigationTitle("Agent Access")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            Task { await model.refresh() }
        }
        .refreshable { await model.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await model.refresh() }
            }
        }
        .onChange(of: model.connections, initial: true) { _, _ in
            Task { await sendLibrary() }
        }
        .onChange(of: model.hasLoaded) { _, _ in
            Task { await sendLibrary() }
        }
        .sheet(isPresented: pairingIsShowing) {
            AgentPairingSheet(model: model, baseURL: session.baseURL)
                .minSheetCornerRadius()
        }
        .confirmationDialog(
            "Revoke \(revoking?.name ?? "this agent")?",
            isPresented: revokeIsShowing,
            titleVisibility: .visible,
            presenting: revoking
        ) { connection in
            Button("Revoke", role: .destructive) {
                Task { await model.revoke(connection) }
            }
        } message: { _ in
            Text("It stops working right away.")
        }
    }

    // MARK: - Sections

    private var connectSection: some View {
        Section {
            if !model.hasLoaded {
                ProgressView()
            } else if model.needsSignIn {
                NavigationLink {
                    signInDestination
                } label: {
                    Label("Sign in to Min Cloud", systemImage: "person.crop.circle")
                }
            } else {
                Button {
                    Task { await model.start() }
                } label: {
                    Label("Connect an agent", systemImage: "plus.circle")
                }
            }
        } footer: {
            Text(model.hasLoaded && model.needsSignIn
                 ? "Agents connect through your Min Cloud account. One connection covers every min app."
                 : "You get a code that works once. Your agent uses it, then you approve here. There is no token to copy.")
        }
    }

    private var connectedSection: some View {
        Section {
            if model.connections.isEmpty {
                Text("No agents connected.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.connections) { connection in
                    connectionRow(connection)
                }
            }
        } header: {
            Text("Connected")
        }
    }

    private func connectionRow(_ connection: AgentCloudConnection) -> some View {
        HStack(alignment: .center, spacing: MinSpacing.md) {
            VStack(alignment: .leading, spacing: MinSpacing.xs) {
                Text(connection.name)
                Text(connection.statusLine())
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(connection.accessSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: MinSpacing.sm)
            revokeButton(connection)
        }
        .padding(.vertical, MinSpacing.xs)
    }

    @ViewBuilder
    private func revokeButton(_ connection: AgentCloudConnection) -> some View {
        let button = Button("Revoke", role: .destructive) {
            revoking = connection
        }
        #if os(tvOS)
        button
        #else
        // Borderless keeps the tap on the button instead of the whole row.
        button.buttonStyle(.borderless)
        #endif
    }

    private var shortcutsSection: some View {
        Section {
            Button("Undo last change") {
                undoLast()
            }
        } header: {
            Text("Shortcuts")
        } footer: {
            Text(undoNote ?? "Reverses the most recent change a Shortcut made in \(app.displayName) on this device.")
        }
    }

    /// vid, cyc, spin and fit min keep their library on the device, so agents read a copy of it.
    @ViewBuilder
    private var libraryCopySection: some View {
        if sendsLibraryCopy, model.hasLoaded, !model.needsSignIn {
            Section {
                Text(uploader.statusLine())
                    .foregroundStyle(.secondary)
                if model.connections.contains(where: { $0.grants(app) }) {
                    Button("Send now") {
                        Task { await sendLibrary(force: true) }
                    }
                    .disabled(uploader.state == .sending)
                }
            } header: {
                Text("Library copy")
            } footer: {
                Text("Agents read a copy of your \(app.displayName) library. \(app.displayName) sends it when you open or leave the app, while a connected agent has access. What an agent changes in the copy stays in the copy.")
            }
        }
    }

    @ViewBuilder
    private var signInDestination: some View {
        if let signIn {
            signIn()
        } else {
            MinCloudSignInView(session: session)
        }
    }

    // MARK: - Actions

    private var pairingIsShowing: Binding<Bool> {
        Binding(
            get: { model.isPairing },
            set: { showing in
                if !showing { _ = model.close() }
            }
        )
    }

    private var revokeIsShowing: Binding<Bool> {
        Binding(
            get: { revoking != nil },
            set: { showing in
                if !showing { revoking = nil }
            }
        )
    }

    private func undoLast() {
        guard let exporter else { return }
        do {
            undoNote = try exporter.undoLastAgentWrite()
        } catch {
            undoNote = error.localizedDescription
        }
    }

    private var sendsLibraryCopy: Bool {
        exporter != nil && !AgentPairingModel.syncedApps.contains(app)
    }

    private func sendLibrary(force: Bool = false) async {
        guard sendsLibraryCopy, let exporter, model.hasLoaded, !model.needsSignIn else { return }
        // A list that failed to load is not a list of nobody; let the uploader find out for itself.
        let known = model.listProblem == nil ? model.connections : nil
        await uploader.sync(exporter: exporter, connections: known, force: force)
    }
}

enum AgentPasteboard {
    @MainActor
    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
