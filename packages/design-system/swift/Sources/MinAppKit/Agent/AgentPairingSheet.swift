import SwiftUI
#if canImport(CoreImage)
import CoreImage
import CoreImage.CIFilterBuiltins
#endif

/// The sheet that takes one connection from a code to an answer.
/// It shows what `AgentPairingModel` says and nothing else.
struct AgentPairingSheet: View {
    @ObservedObject var model: AgentPairingModel
    let baseURL: URL

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Connect an agent")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        // While an agent waits for an answer the only ways out are Approve and Deny.
                        if !model.isDeciding {
                            MinSheetIconButton(.close) { _ = model.close() }
                        }
                    }
                }
        }
        .task(id: model.watchedPairingID) { await model.watch() }
        .interactiveDismissDisabled(model.isDeciding)
    }

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case .idle, .starting:
            ProgressView("Getting a code…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .code(let code, let expiresAt):
            AgentPairingCodeView(
                code: code,
                expiresAt: expiresAt,
                link: Self.connectLink(baseURL: baseURL, code: code),
                problem: model.pairingProblem
            )
        case .review(let pairing):
            AgentPairingReviewView(model: model, pairing: pairing, isApproving: false)
        case .approving(let pairing):
            AgentPairingReviewView(model: model, pairing: pairing, isApproving: true)
        case .connected(let name, let replaced):
            AgentPairingOutcomeView(
                systemImage: "checkmark.circle.fill",
                tint: .green,
                title: replaced ? "\(name) reconnected" : "\(name) connected",
                detail: replaced
                    ? "The old connection stopped working. Revoke this one any time under Agent Access."
                    : "It can start right away. Revoke it any time under Agent Access."
            ) {
                Button("Done") { _ = model.close() }
                    .buttonStyle(.borderedProminent)
            }
        case .ended(let message):
            AgentPairingOutcomeView(
                systemImage: "exclamationmark.circle",
                tint: .secondary,
                title: message,
                detail: model.needsSignIn ? "Close this, sign in, then connect again." : "Nothing was connected."
            ) {
                if !model.needsSignIn {
                    Button("Get a new code") {
                        Task { await model.start() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    /// The page at this link tells an agent how to connect with the code after the `#`.
    static func connectLink(baseURL: URL, code: String) -> String {
        let origin = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "\(origin)/connect#\(code)"
    }
}

private struct AgentPairingCodeView: View {
    let code: String
    let expiresAt: Date?
    let link: String
    let problem: String?

    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(spacing: MinSpacing.xl) {
                Text("Give your agent this code. It works once.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                codeText

                AgentQRCodeView(text: link)

                VStack(spacing: MinSpacing.xs) {
                    Text("Your agent runs")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text("min-agent connect \(code)")
                        .font(.footnote.monospaced())
                }

                actions

                HStack(spacing: MinSpacing.sm) {
                    ProgressView()
                    waitingText
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, MinSpacing.screenHorizontalPadding)
            .padding(.vertical, MinSpacing.xl)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var codeText: some View {
        let text = Text(code)
            .font(.system(.largeTitle, design: .monospaced, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .accessibilityLabel(code.map(String.init).joined(separator: " "))
        #if os(iOS) || os(macOS)
        text.textSelection(.enabled)
        #else
        text
        #endif
    }

    @ViewBuilder
    private var actions: some View {
        #if os(iOS) || os(macOS)
        HStack(spacing: MinSpacing.md) {
            ShareLink(item: link) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
            Button(copied ? "Copied" : "Copy code") {
                AgentPasteboard.copy(code)
                copied = true
            }
            .buttonStyle(.bordered)
        }
        #endif
    }

    @ViewBuilder
    private var waitingText: some View {
        let now = Date()
        if let problem {
            Text(problem)
        } else if let expiresAt, expiresAt > now {
            Text("Waiting for your agent. Code expires in \(Text(timerInterval: now...expiresAt, countsDown: true))")
                .monospacedDigit()
        } else {
            Text("Waiting for your agent.")
        }
    }

}

private struct AgentPairingReviewView: View {
    @ObservedObject var model: AgentPairingModel
    let pairing: AgentPairing
    let isApproving: Bool

    private var name: String { pairing.agent?.name ?? "An agent" }
    private var requested: [AgentAppGrant] { pairing.agent?.requested ?? [] }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: MinSpacing.sm) {
                    Text("\(name) wants access")
                        .font(.title3.weight(.semibold))
                    Text("Check number \(pairing.agent?.checkNumber ?? "")")
                        .font(.headline.monospacedDigit())
                    Text("Approve only if \(name) shows the same number.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, MinSpacing.xs)

                if let replaces = pairing.replaces {
                    Text(replaceNotice(replaces))
                        .font(.subheadline)
                }
            }

            Section {
                ForEach(requested) { grant in
                    Picker(grant.app.displayName, selection: choice(for: grant.app)) {
                        ForEach(model.options(for: grant), id: \.self) { option in
                            Text(option.label).tag(option)
                        }
                    }
                }
            } header: {
                Text("Allow")
            } footer: {
                Text(accessNote)
            }
            .disabled(isApproving)

            if let problem = model.pairingProblem {
                Section {
                    Text(problem)
                        .foregroundStyle(.red)
                }
            }

            Section {
                Button(isApproving ? "Approving…" : "Approve") {
                    Task { await model.approve() }
                }
                .disabled(isApproving || !model.canApprove)
                Button("Deny", role: .destructive) {
                    Task { await model.deny() }
                }
                .disabled(isApproving)
            }
        }
    }

    private func choice(for app: AgentAppID) -> Binding<AgentAccessChoice> {
        Binding(
            get: { model.choice(for: app) },
            set: { model.choose($0, for: app) }
        )
    }

    private func replaceNotice(_ replaces: AgentCloudConnection) -> String {
        guard let connected = replaces.createdAt else {
            return "This replaces the \(replaces.name) already connected. The old one stops working."
        }
        return "This replaces the \(replaces.name) connected \(AgentCloudConnection.dayLabel(connected)). The old one stops working."
    }

    private var accessNote: String {
        if !model.canApprove, !isApproving {
            return "Choose at least one app, or deny."
        }
        let copies = requested.map(\.app).filter { !AgentPairingModel.syncedApps.contains($0) }
        guard !copies.isEmpty else {
            return "\(name) gets only what you allow here."
        }
        let names = copies.map(\.displayName).joined(separator: ", ")
        return "Read only for \(names): agents see a copy of what is on your device."
    }
}

private struct AgentPairingOutcomeView<Actions: View>: View {
    let systemImage: String
    let tint: Color
    let title: String
    let detail: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(spacing: MinSpacing.lg) {
            Image(systemName: systemImage)
                .font(.system(size: 44))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(title)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            actions()
        }
        .padding(.horizontal, MinSpacing.screenHorizontalPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The connect link as a QR code, for an agent that can see the screen.
private struct AgentQRCodeView: View {
    let text: String

    var body: some View {
        #if canImport(CoreImage)
        if let image = Self.image(for: text) {
            Image(decorative: image, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: 176, height: 176)
                .padding(MinSpacing.md)
                .background(Color.white, in: RoundedRectangle(cornerRadius: MinSpacing.sm))
        }
        #endif
    }

    #if canImport(CoreImage)
    private static func image(for text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
    #endif
}
