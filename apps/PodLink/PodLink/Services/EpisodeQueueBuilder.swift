import Foundation

enum EpisodeQueueBuilder {
    /// Picks the newest unfinished episode. `episodes` should already be newest-first
    /// (as from `EpisodeArchive.merge` / live RSS). Merges playback state one episode at a
    /// time and stops at the first match so large archives do not thrash UserDefaults.
    static func latestUnfinished(in episodes: [Episode], excluding excludedID: String? = nil) -> Episode? {
        let newestFirst = episodes.sorted { $0.publishDate > $1.publishDate }
        for episode in newestFirst {
            let merged = EpisodePlaybackStore.merge(episode)
            if let excludedID, merged.id == excludedID {
                continue
            }
            if !merged.isEffectivelyFinished {
                return merged
            }
        }
        return nil
    }

    /// Up Next after an auto rebuild. Episodes the user queued by hand stay first, in their order,
    /// and are never dropped. Auto picks follow in ranked order, minus duplicates and `excludedIDs`
    /// (the playing episode and picks the user removed).
    static func upNext(
        existing: [Episode],
        manualIDs: Set<String>,
        autoPicks: [Episode],
        excluding excludedIDs: Set<String> = []
    ) -> [Episode] {
        var queue = existing.filter { manualIDs.contains($0.id) }
        var queuedIDs = Set(queue.map { $0.id })
        for pick in autoPicks where !excludedIDs.contains(pick.id) {
            if queuedIDs.insert(pick.id).inserted {
                queue.append(pick)
            }
        }
        return queue
    }

    /// Removes and returns the first queued episode worth starting. Auto picks that were finished
    /// since they were queued are discarded; hand-queued episodes play even when already finished.
    /// `currentID` (the loaded episode) is never returned.
    static func dequeueNextPlayable(
        from queue: inout [Episode],
        manualIDs: Set<String>,
        excluding currentID: String? = nil
    ) -> Episode? {
        while !queue.isEmpty {
            let next = EpisodePlaybackStore.merge(queue.removeFirst())
            if next.id == currentID { continue }
            if next.isEffectivelyFinished, !manualIDs.contains(next.id) { continue }
            return next
        }
        return nil
    }
}
