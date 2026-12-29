import Foundation

/// The signed-in Min Cloud account the app uses to manage agent access.
///
/// The default reads and writes the `UserDefaults` keys mov min and pod min already use,
/// so their own account screens and the shared sign-in screen agree.
///
/// `@MainActor` so it matches apps built with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`.
@MainActor
public protocol AgentCloudSessionProviding: AnyObject {
    var sessionToken: String? { get }
    var baseURL: URL { get }
    /// What to call the signed-in account on screen, such as its email.
    var accountLabel: String? { get }
    func storeSession(token: String, handle: String?, email: String?)
    func clearSession()
}

public extension AgentCloudSessionProviding {
    var isSignedIn: Bool { sessionToken != nil }
}

@MainActor
public final class AgentCloudUserDefaultsSession: AgentCloudSessionProviding {
    public static let shared = AgentCloudUserDefaultsSession()

    public static let tokenKey = "mincloud.token"
    public static let handleKey = "mincloud.handle"
    public static let emailKey = "mincloud.email"
    public static let baseURLKey = "mincloud.baseURL"

    public static let defaultBaseURL = URL(string: "https://min-cloud-production.up.railway.app")!

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var sessionToken: String? {
        nonEmpty(Self.tokenKey)
    }

    public var accountLabel: String? {
        nonEmpty(Self.emailKey) ?? nonEmpty(Self.handleKey).map { "@\($0)" }
    }

    public var baseURL: URL {
        if let raw = nonEmpty(Self.baseURLKey),
           let url = URL(string: raw),
           let scheme = url.scheme,
           scheme == "http" || scheme == "https" {
            return url
        }
        return Self.defaultBaseURL
    }

    public func storeSession(token: String, handle: String?, email: String?) {
        defaults.set(token, forKey: Self.tokenKey)
        defaults.set(handle, forKey: Self.handleKey)
        defaults.set(email, forKey: Self.emailKey)
    }

    public func clearSession() {
        for key in [Self.tokenKey, Self.handleKey, Self.emailKey] {
            defaults.removeObject(forKey: key)
        }
    }

    private func nonEmpty(_ key: String) -> String? {
        let value = defaults.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }
}
