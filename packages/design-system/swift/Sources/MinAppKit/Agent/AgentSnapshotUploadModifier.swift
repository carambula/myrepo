import SwiftUI

public extension View {
    /// Keeps Min Cloud's copy of this app's library current while a connected agent has access to it.
    ///
    /// Put it on the app's root view. It runs when the app opens, comes back to the front and
    /// leaves it, and does nothing unless the person is signed in to Min Cloud.
    func agentSnapshotUpload(
        app: AgentAppID,
        exporter: @escaping @MainActor () -> AgentLibraryExporting
    ) -> some View {
        modifier(AgentSnapshotUploadModifier(app: app, exporter: exporter))
    }
}

private struct AgentSnapshotUploadModifier: ViewModifier {
    let app: AgentAppID
    let exporter: @MainActor () -> AgentLibraryExporting

    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task { await send() }
            .onChange(of: scenePhase) { _, phase in
                // Leaving the app is when what you just changed is newest.
                if phase == .active || phase == .background {
                    Task { await send() }
                }
            }
    }

    private func send() async {
        await AgentSnapshotUploader.shared(for: app).sync(exporter: exporter())
    }
}
