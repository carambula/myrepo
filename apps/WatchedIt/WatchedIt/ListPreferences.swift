//
//  ListPreferences.swift
//  WatchedIt
//
//  Created by Aaron Carámbula on 1/29/26.
//

import Foundation

public enum ListPreferences {
    public static let storageKey = "preferredListIdentifiers"
    private static let initializedKey = "preferredListsInitialized"
    private static let lastUpdatedKey = "listPreferencesLastUpdated"
    private static let shownUserListsKey = "shownUserListIdentifiers"
    public static let defaultOnAppliedKey = "defaultOnListIdentifiersApplied"
    public static let defaultOnIdentifiers = [DeltaInFlightSource.identifier]
    
    public static func decode(from data: Data) -> [String] {
        guard !data.isEmpty,
              let lists = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return lists
    }
    
    public static func encode(_ lists: [String]) -> Data {
        (try? JSONEncoder().encode(lists)) ?? Data()
    }
    
    public static func hasInitialized() -> Bool {
        UserDefaults.standard.bool(forKey: initializedKey)
    }
    
    public static func setHasInitialized(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: initializedKey)
    }

    public static func lastUpdated() -> Date {
        UserDefaults.standard.object(forKey: lastUpdatedKey) as? Date ?? Date.distantPast
    }

    public static func updateLastUpdated(_ date: Date = Date()) {
        UserDefaults.standard.set(date, forKey: lastUpdatedKey)
    }

    /// Drops catalog lists that no longer exist. A user list that is not here may simply not have
    /// synced yet, or belong to a signed-out account, so it keeps its place.
    public static func removingUnknown(from preferred: [String], existing identifiers: [String]) -> [String] {
        let existing = Set(identifiers)
        return preferred.filter { existing.contains($0) || UUID(uuidString: $0) != nil }
    }

    /// Applies a new order of the lists on screen, leaving the ones that are not shown where they are.
    public static func reordering(_ preferred: [String], visible: [String]) -> [String] {
        let shown = Set(visible)
        var next = visible.makeIterator()
        return preferred.map { shown.contains($0) ? next.next() ?? $0 : $0 }
    }

    /// Shows a user list the first time it reaches this device. Hiding it later sticks.
    @discardableResult
    public static func showNewList(_ identifier: String, defaults: UserDefaults = .standard) -> Bool {
        var shown = decode(from: defaults.data(forKey: shownUserListsKey) ?? Data())
        guard !shown.contains(identifier) else { return false }
        shown.append(identifier)
        defaults.set(encode(shown), forKey: shownUserListsKey)
        var preferred = decode(from: defaults.data(forKey: storageKey) ?? Data())
        // Before the person has chosen any lists, every list shows.
        guard defaults.bool(forKey: initializedKey), !preferred.contains(identifier) else { return false }
        preferred.append(identifier)
        defaults.set(encode(preferred), forKey: storageKey)
        defaults.set(Date(), forKey: lastUpdatedKey)
        return true
    }

    /// Forget a list the person deleted.
    public static func forget(_ identifier: String, defaults: UserDefaults = .standard) {
        let preferred = decode(from: defaults.data(forKey: storageKey) ?? Data())
        guard preferred.contains(identifier) else { return }
        defaults.set(encode(preferred.filter { $0 != identifier }), forKey: storageKey)
        defaults.set(Date(), forKey: lastUpdatedKey)
    }

    @discardableResult
    public static func applyDefaultOnListsIfNeeded(availableIdentifiers: [String]) -> Bool {
        guard hasInitialized() else { return false }
        let available = Set(availableIdentifiers)
        var applied = Set(decode(from: UserDefaults.standard.data(forKey: defaultOnAppliedKey) ?? Data()))
        var preferred = decode(from: UserDefaults.standard.data(forKey: storageKey) ?? Data())
        var changed = false
        for identifier in defaultOnIdentifiers {
            guard available.contains(identifier), applied.insert(identifier).inserted else { continue }
            changed = true
            if !preferred.contains(identifier) {
                preferred.append(identifier)
            }
        }
        guard changed else { return false }
        UserDefaults.standard.set(encode(preferred), forKey: storageKey)
        UserDefaults.standard.set(encode(Array(applied)), forKey: defaultOnAppliedKey)
        updateLastUpdated()
        return true
    }
}
