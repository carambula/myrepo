import Foundation

/// What an app hands MinAppKit so Agent Access can send its library and undo a Shortcut's change.
@MainActor
public protocol AgentLibraryExporting: AnyObject {
    func exportLibraryJSON() throws -> Data
    func undoLastAgentWrite() throws -> String
}
