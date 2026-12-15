import Foundation

/// Supplies the signed-in Min Cloud session used to create and manage agent tokens.
/// Host apps can inject a custom provider; the default reads the same UserDefaults
/// keys mov/pod already write (`mincloud.token`, `mincloud.baseURL`).
///
/// Marked `@MainActor` so it matches apps that use `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`
/// (WatchedIt, PodLink, fit min, YourTube, Cyclismo).
@MainActor
public protocol AgentCloudSessionProviding: AnyObject {
    var isSignedIn: Bool { get }
    var sessionToken: String? { get }
    var baseURL: URL { get }
    var accountURL: URL { get }
}

@MainActor
public final class AgentCloudUserDefaultsSession: AgentCloudSessionProviding {
    public static let shared = AgentCloudUserDefaultsSession()

    public static let tokenKey = "mincloud.token"
    public static let baseURLKey = "mincloud.baseURL"

    public static let defaultBaseURL = URL(string: "https://min-cloud-production.up.railway.app")!

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var isSignedIn: Bool {
        sessionToken != nil
    }

    public var sessionToken: String? {
        let value = defaults.string(forKey: Self.tokenKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    public var baseURL: URL {
        if let raw = defaults.string(forKey: Self.baseURLKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = URL(string: raw),
           let scheme = url.scheme,
           scheme == "http" || scheme == "https" {
            return url
        }
        return Self.defaultBaseURL
    }

    public var accountURL: URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        components?.fragment = "account"
        return components?.url ?? baseURL
    }
}
