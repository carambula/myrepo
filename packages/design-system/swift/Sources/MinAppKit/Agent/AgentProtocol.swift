import CommonCrypto
import Foundation

/// Min apps that expose an agent surface.
public enum AgentAppID: String, CaseIterable, Codable, Sendable {
    case mov
    case pod
    case vid
    case cyc
    case spin
    case fit

    public var displayName: String {
        switch self {
        case .mov: return "mov min"
        case .pod: return "pod min"
        case .vid: return "vid min"
        case .cyc: return "cyc min"
        case .spin: return "spin min"
        case .fit: return "fit min"
        }
    }

    public var productName: String {
        switch self {
        case .mov: return "WatchedIt"
        case .pod: return "PodLink"
        case .vid: return "YourTube"
        case .cyc: return "Cyclismo"
        case .spin: return "SpinMin"
        case .fit: return "fit min"
        }
    }

    public var readScope: String { "\(rawValue).read" }
    public var writeScope: String { "\(rawValue).write" }
}

public struct AgentUndoRecord: Codable, Identifiable, Sendable {
    public let id: String
    public let connectionId: String
    public let app: String
    public let tool: String
    public let summary: String
    public let payload: Data
    public let createdAt: Date
    public let expiresAt: Date
    public var undoneAt: Date?

    public var isUsable: Bool {
        undoneAt == nil && expiresAt > Date()
    }
}

public struct AgentAuditEntry: Codable, Identifiable, Sendable {
    public let id: String
    public let at: Date
    public let connectionId: String
    public let connectionName: String
    public let app: String
    public let tool: String
    public let summary: String
    public let ok: Bool
    public let undoId: String?
}

public enum AgentKitError: LocalizedError, Sendable {
    case notFound(String)
    case ambiguous(String)
    case confirmationRequired(String)
    case nothingToUndo
    case undoExpired
    case alreadyUndone

    public var errorDescription: String? {
        switch self {
        case .notFound(let message): return message
        case .ambiguous(let message): return message
        case .confirmationRequired(let message): return message
        case .nothingToUndo: return "There is nothing left to undo."
        case .undoExpired: return "That undo window has expired."
        case .alreadyUndone: return "That change was already undone."
        }
    }
}

public enum AgentSecurity {
    public static let undoTTL: TimeInterval = 7 * 24 * 60 * 60
    public static let metadataSeparator = "   "

    public static func sha256Hex(_ string: String) -> String {
        let data = Data(string.utf8)
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_SHA256(buffer.baseAddress, CC_LONG(data.count), &hash)
        }
        return hash.map { String(format: "%02x", $0) }.joined()
    }
}
