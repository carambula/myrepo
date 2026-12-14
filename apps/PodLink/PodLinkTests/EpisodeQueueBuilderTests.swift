import Foundation
import Testing
@testable import PodLink

struct EpisodeQueueBuilderTests {
    @Test
    func picksNewestUnfinishedWithoutNeedingOlderEpisodesMerged() {
        let finishedNewer = episode(id: "new", date: date(2025, 5, 1), isPlayed: true)
        let unfinishedOlder = episode(id: "old", date: date(2025, 4, 1), isPlayed: false)
        let finishedOldest = episode(id: "ancient", date: date(2018, 1, 1), isPlayed: true)

        let pick = EpisodeQueueBuilder.latestUnfinished(
            in: [finishedOldest, unfinishedOlder, finishedNewer]
        )
        #expect(pick?.id == "old")
    }

    @Test
    func skipsExcludedCurrentEpisode() {
        let current = episode(id: "current", date: date(2025, 6, 1), isPlayed: false)
        let next = episode(id: "next", date: date(2025, 5, 1), isPlayed: false)

        let pick = EpisodeQueueBuilder.latestUnfinished(in: [current, next], excluding: "current")
        #expect(pick?.id == "next")
    }

    @Test
    func returnsNilWhenEveryEpisodeIsFinished() {
        let episodes = [
            episode(id: "a", date: date(2025, 1, 1), isPlayed: true),
            episode(id: "b", date: date(2024, 1, 1), isPlayed: true)
        ]
        #expect(EpisodeQueueBuilder.latestUnfinished(in: episodes) == nil)
    }

    @Test
    func upNextKeepsHandQueuedEpisodesFirstThenRankedAutoPicks() {
        let existing = [queued("q-auto-old"), queued("q-manual-b"), queued("q-manual-a")]
        let rebuilt = EpisodeQueueBuilder.upNext(
            existing: existing,
            manualIDs: ["q-manual-a", "q-manual-b"],
            autoPicks: [queued("q-auto-1"), queued("q-auto-2")]
        )
        #expect(rebuilt.map(\.id) == ["q-manual-b", "q-manual-a", "q-auto-1", "q-auto-2"])
    }

    @Test
    func upNextLeavesOutPlayingEpisodeAndRemovedPicks() {
        let rebuilt = EpisodeQueueBuilder.upNext(
            existing: [],
            manualIDs: [],
            autoPicks: [queued("q-playing"), queued("q-auto-1"), queued("q-removed"), queued("q-auto-2")],
            excluding: ["q-playing", "q-removed"]
        )
        #expect(rebuilt.map(\.id) == ["q-auto-1", "q-auto-2"])
    }

    @Test
    func upNextDoesNotRepeatHandQueuedEpisodeThatIsAlsoAnAutoPick() {
        let rebuilt = EpisodeQueueBuilder.upNext(
            existing: [queued("q-both")],
            manualIDs: ["q-both"],
            autoPicks: [queued("q-auto-1"), queued("q-both"), queued("q-auto-1")]
        )
        #expect(rebuilt.map(\.id) == ["q-both", "q-auto-1"])
    }

    @Test
    func dequeueSkipsLoadedEpisodeAndAutoPicksFinishedSinceQueued() {
        var queue = [
            queued("q-loaded"),
            queued("q-finished-auto", isPlayed: true),
            queued("q-fresh"),
            queued("q-later")
        ]
        let next = EpisodeQueueBuilder.dequeueNextPlayable(from: &queue, manualIDs: [], excluding: "q-loaded")
        #expect(next?.id == "q-fresh")
        #expect(queue.map(\.id) == ["q-later"])
    }

    @Test
    func dequeuePlaysFinishedEpisodeQueuedByHand() {
        var queue = [queued("q-replay", isPlayed: true), queued("q-fresh")]
        let next = EpisodeQueueBuilder.dequeueNextPlayable(from: &queue, manualIDs: ["q-replay"])
        #expect(next?.id == "q-replay")
        #expect(queue.map(\.id) == ["q-fresh"])
    }

    @Test
    func dequeueEmptiesQueueWhenNothingIsPlayable() {
        var queue = [queued("q-done-1", isPlayed: true), queued("q-done-2", isPlayed: true)]
        let next = EpisodeQueueBuilder.dequeueNextPlayable(from: &queue, manualIDs: [])
        #expect(next == nil)
        #expect(queue.isEmpty)
    }

    private func queued(_ id: String, isPlayed: Bool = false) -> Episode {
        episode(id: id, date: date(2025, 6, 1), isPlayed: isPlayed)
    }

    private func episode(id: String, date: Date, isPlayed: Bool) -> Episode {
        Episode(
            id: id,
            podcastID: "show",
            title: id,
            publishDate: date,
            duration: 3_600,
            audioURL: URL(string: "https://example.com/\(id).mp3")!,
            playbackPosition: isPlayed ? 3_600 : 0,
            isPlayed: isPlayed
        )
    }

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        return Calendar(identifier: .gregorian).date(from: components)!
    }
}
