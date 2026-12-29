import SwiftUI

/// Min Cloud sign-in for apps that have no account screen of their own.
/// mov min and pod min pass their own account screen to `AgentSettingsLink` instead,
/// because signing in there also starts library sync.
public struct MinCloudSignInView: View {
    private let session: any AgentCloudSessionProviding
    private let client: AgentCloudConnectionClient

    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var account: String?
    @State private var isSignedIn = false
    @State private var isWorking = false
    @State private var problem: String?

    public init(
        session: (any AgentCloudSessionProviding)? = nil,
        client: AgentCloudConnectionClient? = nil
    ) {
        let resolved = session ?? AgentCloudUserDefaultsSession.shared
        self.session = resolved
        self.client = client ?? AgentCloudConnectionClient(session: resolved)
    }

    public var body: some View {
        List {
            if isSignedIn {
                Section {
                    LabeledContent("Signed in as", value: account ?? "your account")
                    Button("Sign out", role: .destructive) {
                        Task { await signOut() }
                    }
                    .disabled(isWorking)
                } footer: {
                    Text("Signing out does not disconnect your agents. Revoke them under Agent Access.")
                }
            } else {
                Section {
                    emailField
                    passwordField
                } footer: {
                    Text("One Min Cloud account works in every min app. Passwords have at least 8 characters.")
                }

                Section {
                    Button(isWorking ? "Signing in…" : "Sign in") {
                        Task { await submit(creating: false) }
                    }
                    .disabled(!canSubmit)
                    Button("Create account") {
                        Task { await submit(creating: true) }
                    }
                    .disabled(!canSubmit)
                }
            }

            if let problem {
                Section {
                    Text(problem)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Min Cloud")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear { readSession() }
    }

    @ViewBuilder
    private var emailField: some View {
        #if os(iOS)
        TextField("Email", text: $email)
            .textContentType(.username)
            .keyboardType(.emailAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        #else
        TextField("Email", text: $email)
        #endif
    }

    @ViewBuilder
    private var passwordField: some View {
        #if os(iOS)
        SecureField("Password", text: $password)
            .textContentType(.password)
        #else
        SecureField("Password", text: $password)
        #endif
    }

    private var canSubmit: Bool {
        !isWorking && !trimmedEmail.isEmpty && password.count >= 8
    }

    private var trimmedEmail: String {
        email.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func readSession() {
        isSignedIn = session.isSignedIn
        account = session.accountLabel
    }

    private func submit(creating: Bool) async {
        isWorking = true
        defer { isWorking = false }
        do {
            if creating {
                try await client.createAccount(email: trimmedEmail, password: password)
            } else {
                try await client.signIn(email: trimmedEmail, password: password)
            }
            password = ""
            problem = nil
            readSession()
            dismiss()
        } catch {
            problem = AgentCloudConnectionClient.ClientError.from(error).errorDescription
        }
    }

    private func signOut() async {
        isWorking = true
        defer { isWorking = false }
        await client.signOut()
        problem = nil
        readSession()
    }
}
