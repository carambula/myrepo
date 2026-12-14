import Foundation

/// Orders Up Next by how likely each followed show's next unfinished episode is to be the one you play next.
///
/// `score = (1 + log2(1 + engagement)) × freshness × passedOver`
/// - `engagement`: every listen recorded for the show, weighted by how much of the episode was heard
///   and halved for each `listenHalfLifeDays` since it was heard.
/// - `freshness`: halves for each `freshnessHalfLifeDays` since the candidate was published.
/// - `passedOver`: `passedOverPenalty` when a newer episode of the same show was already listened to,
///   meaning this one was skipped on purpose; otherwise 1.
///
/// Ties keep the incoming order, so with no listening history the result is newest first and
/// equal dates fall back to home-grid order.
enum NextEpisodeRanker {
    struct Candidate {
        let episode: Episode
        /// Every identifier listening history may hold for the show: library id and feed URL.
        let showKeys: Set<String>
    }

    static let listenHalfLifeDays: Double = 30
    static let freshnessHalfLifeDays: Double = 14
    static let passedOverPenalty: Double = 0.25
    /// Credit for a listen whose duration was never learned, so the heard fraction is unknown.
    static let unknownDurationCompletion: Double = 0.5

    static func rank(
        _ candidates: [Candidate],
        history: [ListeningHistoryEntry],
        now: Date = Date()
    ) -> [Episode] {
        let scored = candidates.enumerated().map { index, candidate in
            (index: index, episode: candidate.episode, score: score(for: candidate, history: history, now: now))
        }
        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.index < rhs.index
            }
            .map { $0.episode }
    }

    static func score(
        for candidate: Candidate,
        history: [ListeningHistoryEntry],
        now: Date = Date()
    ) -> Double {
        var engagement = 0.0
        var listenedToNewerEpisode = false

        for entry in history {
            guard candidate.showKeys.contains(entry.podcastID)
                || candidate.showKeys.contains(entry.feedURLString) else { continue }
            engagement += completion(of: entry)
                * halfLifeDecay(days: days(from: entry.lastListenedAt, to: now), halfLife: listenHalfLifeDays)
            if entry.episodeID != candidate.episode.id,
               entry.episodePublishDate > candidate.episode.publishDate {
                listenedToNewerEpisode = true
            }
        }

        let freshness = halfLifeDecay(
            days: days(from: candidate.episode.publishDate, to: now),
            halfLife: freshnessHalfLifeDays
        )
        let passedOver = listenedToNewerEpisode ? passedOverPenalty : 1
        return (1 + log2(1 + engagement)) * freshness * passedOver
    }

    private static func completion(of entry: ListeningHistoryEntry) -> Double {
        if entry.isPlayed { return 1 }
        guard entry.duration > 0 else { return unknownDurationCompletion }
        return min(1, max(0, entry.playbackPosition / entry.duration))
    }

    private static func days(from earlier: Date, to later: Date) -> Double {
        max(0, later.timeIntervalSince(earlier) / 86_400)
    }

    private static func halfLifeDecay(days: Double, halfLife: Double) -> Double {
        pow(0.5, days / halfLife)
    }
}
