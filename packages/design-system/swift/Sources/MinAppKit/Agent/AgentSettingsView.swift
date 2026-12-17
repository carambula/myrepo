import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(macOS)
import AppKit
#endif

@MainActor
public protocol AgentLibraryExporting: AnyObject {
    func exportLibraryJSON() throws -> Data
    func undoLastAgentWrite() throws -> String
}

/// Account-sheet entry point for connecting an agent with read or write access.
public struct AgentSettingsLink: View {
    public let app: AgentAppID
    public var exporter: AgentLibraryExporting?
    public var session: any AgentCloudSessionProviding

    public init(
        app: AgentAppID,
        exporter: AgentLibraryExporting? = nil,
        session: (any AgentCloudSessionProviding)? = nil
    ) {
        self.app = app
        self.exporter = exporter
        self.session = session ?? AgentCloudUserDefaultsSession.shared
    }

    public var body: some View {
        NavigationLink {
            AgentSettingsView(app: app, exporter: exporter, session: session)
        } label: {
            Label("Connected agents", systemImage: "cpu")
        }
    }
}

public struct AgentSettingsView: View {
    public let app: AgentAppID
    public var exporter: AgentLibraryExporting?
    public var session: any AgentCloudSessionProviding
    private let cloudClient: AgentCloudConnectionClient

    @State private var cloudConnections: [AgentCloudConnection] = []
    @State private var onDeviceConnections: [AgentConnection] = []
    @State private var issuedToken: String?
    @State private var issuedIsCloud = false
    @State private var issuedName = "My agent"
    @State private var allowWrite = true
    @State private var errorMessage: String?
    @State private var copied = false
    @State private var copiedSetup = false
    @State private var exportMessage: String?
    @State private var undoMessage: String?
    @State private var isCreating = false
    @State private var isLoadingCloud = false

    public init(
        app: AgentAppID,
        exporter: AgentLibraryExporting? = nil,
        session: (any AgentCloudSessionProviding)? = nil,
        cloudClient: AgentCloudConnectionClient? = nil
    ) {
        let resolvedSession = session ?? AgentCloudUserDefaultsSession.shared
        self.app = app
        self.exporter = exporter
        self.session = resolvedSession
        self.cloudClient = cloudClient ?? AgentCloudConnectionClient(session: resolvedSession)
    }

    public var body: some View {
        List {
            // Use Section(header:footer:) { } — never Section("Title") { } footer:.
            Section(header: Text("CLI access")) {
                Link("Open Min Cloud Account", destination: session.accountURL)
                Text(cliAccessCopy)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            cloudCreateSection

            if let issuedToken {
                issuedTokenSection(issuedToken)
            }

            Section(header: Text("Min Cloud connections")) {
                if !session.isSignedIn {
                    Text("Sign in to see cloud connections.")
                        .foregroundStyle(.secondary)
                } else if isLoadingCloud && cloudConnections.isEmpty {
                    ProgressView()
                } else if cloudConnections.isEmpty {
                    Text("No cloud agents yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(cloudConnections) { connection in
                        cloudConnectionRow(connection)
                    }
                }
            }

            Section(
                header: Text("On-device only (App Intents)"),
                footer: Text("These tokens stay on this device. They cannot talk to Min Cloud or the downloadable CLI.")
            ) {
                Button("Create on-device connection") {
                    createOnDeviceConnection()
                }
                if onDeviceConnections.isEmpty {
                    Text("None.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(onDeviceConnections) { connection in
                        onDeviceConnectionRow(connection)
                    }
                }
            }

            Section(header: Text("Safety"), footer: Text(safetyFooter)) {
                Button("Undo last agent write") {
                    undoLast()
                }
                if exporter != nil {
                    Button("Copy library JSON") {
                        copyLibrary()
                    }
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Agents")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await reloadAll() }
        .onReceive(NotificationCenter.default.publisher(for: AgentConnectionStore.didChange)) { _ in
            reloadOnDevice()
        }
    }

    private var cliAccessCopy: String {
        if app == .mov || app == .pod {
            return "Create a Min Cloud token below for your agent. It works with the downloadable CLI against your cloud library."
        }
        return "Create a Min Cloud token below so whoami and catalog work. Import library JSON in Min Cloud for snapshot data — those writes do not sync back to this device."
    }

    @ViewBuilder
    private var cloudCreateSection: some View {
        if session.isSignedIn {
            Section(
                header: Text("New Min Cloud connection"),
                footer: Text(allowWrite
                     ? "Read and write for \(app.displayName). Every write creates an undo record."
                     : "Read only for \(app.displayName). The agent can look up your library but cannot change it.")
            ) {
                TextField("Agent name", text: $issuedName)
                Toggle("Allow writes", isOn: $allowWrite)
                Button(isCreating ? "Creating…" : "Create connection") {
                    Task { await createCloudConnection() }
                }
                .disabled(isCreating || issuedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } else {
            Section(
                header: Text("New Min Cloud connection"),
                footer: Text("Sign in to Min Cloud in Account first. App-minted tokens are not registered with the server.")
            ) {
                Link("Sign in to Min Cloud to create agent tokens", destination: session.accountURL)
            }
        }
    }

    @ViewBuilder
    private func issuedTokenSection(_ token: String) -> some View {
        Section(
            header: Text("Copy this token now"),
            footer: Text(issuedIsCloud
                 ? "Stored as a hash on Min Cloud and cannot be shown again. Revoke any time below."
                 : "On-device only. Not registered with Min Cloud.")
        ) {
            Text(token)
                .font(.footnote.monospaced())
                #if os(iOS) || os(macOS) || os(tvOS)
                .textSelection(.enabled)
                #endif
            Button(copied ? "Copied token" : (issuedIsCloud ? "Copy Min Cloud token" : "Copy on-device token")) {
                copyToPasteboard(token)
                copied = true
            }
            if issuedIsCloud {
                Button(copiedSetup ? "Copied setup" : "Copy CLI + MCP setup") {
                    let setup = """
                    \(AgentCloudConnectionClient.cliSetupText(token: token, baseURL: session.baseURL))

                    MCP config:
                    \(AgentCloudConnectionClient.mcpConfig(token: token, baseURL: session.baseURL))
                    """
                    copyToPasteboard(setup)
                    copiedSetup = true
                }
            }
        }
    }

    private var safetyFooter: String {
        let parts = [undoMessage, exportMessage].compactMap { $0 }
        if parts.isEmpty {
            return "Undo reverses the most recent agent write in \(app.displayName). Library JSON can be imported in Min Cloud Account."
        }
        return parts.joined(separator: AgentSecurity.metadataSeparator)
    }

    @ViewBuilder
    private func cloudConnectionRow(_ connection: AgentCloudConnection) -> some View {
        let row = VStack(alignment: .leading, spacing: MinSpacing.xs) {
            Text(connection.name)
            Text("\(connection.permissionLabel)\(AgentSecurity.metadataSeparator)\(connection.isRevoked ? "Revoked" : "Active")")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !connection.scopes.isEmpty {
                Text(connection.scopes.filter { $0.contains(".") }.joined(separator: AgentSecurity.metadataSeparator))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        #if os(tvOS)
        row.contextMenu {
            if !connection.isRevoked {
                Button("Revoke", role: .destructive) {
                    Task { await revokeCloud(connection.id) }
                }
            }
        }
        #else
        row.swipeActions {
            if !connection.isRevoked {
                Button("Revoke", role: .destructive) {
                    Task { await revokeCloud(connection.id) }
                }
            }
        }
        #endif
    }

    @ViewBuilder
    private func onDeviceConnectionRow(_ connection: AgentConnection) -> some View {
        let row = VStack(alignment: .leading, spacing: MinSpacing.xs) {
            Text(connection.name)
            Text("\(connection.permissionLabel)\(AgentSecurity.metadataSeparator)\(connection.isRevoked ? "Revoked" : "Active")")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        #if os(tvOS)
        row.contextMenu {
            if !connection.isRevoked {
                Button("Revoke", role: .destructive) {
                    AgentConnectionStore.shared.revoke(id: connection.id)
                    reloadOnDevice()
                }
            }
        }
        #else
        row.swipeActions {
            if !connection.isRevoked {
                Button("Revoke", role: .destructive) {
                    AgentConnectionStore.shared.revoke(id: connection.id)
                    reloadOnDevice()
                }
            }
        }
        #endif
    }

    private func reloadOnDevice() {
        onDeviceConnections = AgentConnectionStore.shared.all().reversed()
    }

    @MainActor
    private func reloadAll() async {
        reloadOnDevice()
        guard session.isSignedIn else {
            cloudConnections = []
            return
        }
        isLoadingCloud = true
        defer { isLoadingCloud = false }
        do {
            cloudConnections = try await cloudClient.list()
            errorMessage = nil
        } catch let error as AgentCloudConnectionClient.ClientError {
            errorMessage = error.errorDescription
            if case .sessionExpired = error {
                cloudConnections = []
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func createCloudConnection() async {
        guard !isCreating else { return }
        isCreating = true
        defer { isCreating = false }
        do {
            let created = try await cloudClient.create(
                name: issuedName,
                apps: [app],
                write: allowWrite
            )
            issuedToken = created.token
            issuedIsCloud = true
            copied = false
            copiedSetup = false
            errorMessage = nil
            cloudConnections = try await cloudClient.list()
        } catch let error as AgentCloudConnectionClient.ClientError {
            issuedToken = nil
            errorMessage = error.errorDescription
        } catch {
            issuedToken = nil
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func revokeCloud(_ id: String) async {
        do {
            try await cloudClient.revoke(id: id)
            if issuedIsCloud {
                issuedToken = nil
            }
            cloudConnections = try await cloudClient.list()
            errorMessage = nil
        } catch let error as AgentCloudConnectionClient.ClientError {
            errorMessage = error.errorDescription
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func createOnDeviceConnection() {
        let issued = AgentConnectionStore.shared.create(
            name: issuedName,
            app: app,
            write: allowWrite
        )
        issuedToken = issued.token
        issuedIsCloud = false
        copied = false
        copiedSetup = false
        errorMessage = nil
        reloadOnDevice()
    }

    private func copyLibrary() {
        guard let exporter else { return }
        do {
            let data = try exporter.exportLibraryJSON()
            guard let text = String(data: data, encoding: .utf8) else {
                throw AgentKitError.notFound("Could not encode library JSON.")
            }
            copyToPasteboard(text)
            exportMessage = "Library JSON copied."
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func undoLast() {
        guard let exporter else {
            undoMessage = "This app has not registered an undo handler yet."
            return
        }
        do {
            undoMessage = try exporter.undoLastAgentWrite()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func copyToPasteboard(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
