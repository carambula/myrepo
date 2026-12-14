#if os(iOS)
import AuthenticationServices
import UIKit

@MainActor
final class LetterboxdPartnerAuthorization: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private let window: UIWindow

    init(window: UIWindow) {
        self.window = window
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }

    func signIn(_ authorization: LetterboxdAuthorization) async throws -> [String: String] {
        try authorization.validate()
        let uri = authorization.redirectUri
        guard let scheme = uri.scheme else { throw PartnerError.authorization }
        let callback: ASWebAuthenticationSession.Callback
        if scheme == "https" {
            guard let host = uri.host else { throw PartnerError.authorization }
            callback = .https(host: host, path: uri.path)
        } else {
            callback = .customScheme(scheme)
        }
        defer { session = nil }
        let result: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: authorization.authorizationUrl,
                                                     callback: callback) { url, error in
                if let url {
                    continuation.resume(returning: url)
                } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    continuation.resume(throwing: CancellationError())
                } else {
                    continuation.resume(throwing: PartnerError.authorization)
                }
            }
            self.session = session
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = true
            if !session.start() { continuation.resume(throwing: PartnerError.authorization) }
        }
        return try authorization.exchangeFields(result)
    }
}
#endif
