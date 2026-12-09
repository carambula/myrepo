import Foundation
import Testing
@testable import PodLink

struct NextEpisodeRankerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test
    func ranksNewestFirstWithoutListeningHistory() {
        let ranked = NextEpisodeRanker.rank(
            [
                candidate(show: "a", publishedDaysAgo: 9),
                candidate(show: "b", publishedDaysAgo: 1),
                candidate(show: "c", publishedDaysAgo: 4)
            ],
            history: [],
            now: now
        )
        #expect(ranked.map(\.podcastID) == ["b", "c", "a"])
    }

    @Test
    func keepsIncomingOrderWhenScoresTie() {
        let ranked = NextEpisodeRanker.rank(
            [
                candidate(show: "first", publishedDaysAgo: 2),
                candidate(show: "second", publishedDaysAgo: 2),
                candidate(show: "third", publishedDaysAgo: 2)
            ],
            history: [],
            now: now
        )
        #expect(ranked.map(\.podcastID) == ["first", "second", "third"])
    }

    @Test
    func showYouKeepFinishingBeatsNewerEpisodeFromShowYouNeverPlay() {
        let history = (1...4).map { week in
            listen(
                show: "regular",
                episode: "regular-old-\(week)",
                publishedDaysAgo: Double(30 + week * 7),
                listenedDaysAgo: Double(week)
            )
        }
        let ranked = NextEpisodeRanker.rank(
            [
                candidate(show: "untouched", publishedDaysAgo: 0),
                candidate(show: "regular", publishedDaysAgo: 3)
            ],
            history: history,
            now: now
        )
        #expect(ranked.first?.podcastID == "regular")
    }

    @Test
    func recentListeningOutweighsOldListening() {
        let history = [
            listen(show: "lately", episode: "lately-1", publishedDaysAgo: 40, listenedDaysAgo: 2),
            listen(show: "longAgo", episode: "longAgo-1", publishedDaysAgo: 400, listenedDaysAgo: 200)
        ]
        let ranked = NextEpisodeRanker.rank(
            [
                candidate(show: "longAgo", publishedDaysAgo: 1),
                candidate(show: "lately", publishedDaysAgo: 1)
            ],
            history: history,
            now: now
        )
        #expect(ranked.map(\.podcastID) == ["lately", "longAgo"])
    }

    @Test
    func finishedEpisodesCountMoreThanAbandonedOnes() {
        let history = [
            listen(show: "finished", episode: "finished-1", publishedDaysAgo: 20, listenedDaysAgo: 3),
            listen(show: "abandoned", episode: "abandoned-1", publishedDaysAgo: 20, listenedDaysAgo: 3, fraction: 0.1)
        ]
        let ranked = NextEpisodeRanker.rank(
            [
                candidate(show: "abandoned", publishedDaysAgo: 1),
                candidate(show: "finished", publishedDaysAgo: 1)
            ],
            history: history,
            now: now
        )
        #expect(ranked.map(\.podcastID) == ["finished", "abandoned"])
    }

    @Test
    func episodeSkippedInFavorOfNewerOneDropsBehindFreshPick() {
        let history = [
            listen(show: "skipper", episode: "skipper-newer", publishedDaysAgo: 1, listenedDaysAgo: 1),
            listen(show: "steady", episode: "steady-older", publishedDaysAgo: 12, listenedDaysAgo: 1)
        ]
        let ranked = NextEpisodeRanker.rank(
            [
                candidate(show: "skipper", publishedDaysAgo: 5),
                candidate(show: "steady", publishedDaysAgo: 5)
            ],
            history: history,
            now: now
        )
        #expect(ranked.map(\.podcastID) == ["steady", "skipper"])
    }

    @Test
    func staleEpisodeFromFavoriteShowLosesToFreshEpisode() {
        let history = (1...5).map { day in
            listen(
                show: "favorite",
                episode: "favorite-\(day)",
                publishedDaysAgo: Double(70 + day),
                listenedDaysAgo: Double(day)
            )
        }
        let ranked = NextEpisodeRanker.rank(
            [
                candidate(show: "favorite", publishedDaysAgo: 60),
                candidate(show: "other", publishedDaysAgo: 0)
            ],
            history: history,
            now: now
        )
        #expect(ranked.map(\.podcastID) == ["other", "favorite"])
    }

    @Test
    func matchesHistoryByPodcastIDWhenFeedURLHasChanged() {
        let history = [
            listen(
                show: "library-id",
                feedURL: "https://old.example.com/feed.xml",
                episode: "id-keyed",
                publishedDaysAgo: 20,
                listenedDaysAgo: 1
            )
        ]
        let ranked = NextEpisodeRanker.rank(
            [
                candidate(show: "unrelated", publishedDaysAgo: 2),
                NextEpisodeRanker.Candidate(
                    episode: episode(show: "library-id", id: "id-next", publishedDaysAgo: 2),
                    showKeys: ["library-id", "https://new.example.com/feed.xml"]
                )
            ],
            history: history,
            now: now
        )
        #expect(ranked.first?.id == "id-next")
    }

    @Test
    func matchesHistoryByFeedURLWhenRecordedPodcastIDIsUnknown() {
        let feed = "https://example.com/moved-show.xml"
        let history = [
            listen(show: "legacy-id", feedURL: feed, episode: "legacy-keyed", publishedDaysAgo: 20, listenedDaysAgo: 1)
        ]
        let ranked = NextEpisodeRanker.rank(
            [
                candidate(show: "unrelated", publishedDaysAgo: 2),
                NextEpisodeRanker.Candidate(
                    episode: episode(show: feed, id: "moved-next", publishedDaysAgo: 2),
                    showKeys: ["library-id", feed]
                )
            ],
            history: history,
            now: now
        )
        #expect(ranked.first?.id == "moved-next")
    }

    private func candidate(show: String, publishedDaysAgo: Double) -> NextEpisodeRanker.Candidate {
        NextEpisodeRanker.Candidate(
            episode: episode(show: show, id: "\(show)-next", publishedDaysAgo: publishedDaysAgo),
            showKeys: [show]
        )
    }

    private func episode(show: String, id: String, publishedDaysAgo: Double) -> Episode {
        Episode(
            id: id,
            podcastID: show,
            title: id,
            publishDate: daysAgo(publishedDaysAgo),
            duration: 3_600,
            audioURL: URL(string: "https://example.com/audio.mp3")!
        )
    }

    private func listen(
        show: String,
        feedURL: String? = nil,
        episode: String,
        publishedDaysAgo: Double,
        listenedDaysAgo: Double,
        fraction: Double = 1
    ) -> ListeningHistoryEntry {
        ListeningHistoryEntry(
            episodeID: episode,
            podcastID: show,
            episodeTitle: episode,
            podcastTitle: show,
            feedURLString: feedURL ?? show,
            audioURLString: "https://example.com/audio.mp3",
            videoURLString: nil,
            artworkURLString: nil,
            episodePublishDate: daysAgo(publishedDaysAgo),
            duration: 3_600,
            playbackPosition: 3_600 * fraction,
            isPlayed: fraction >= 1,
            lastListenedAt: daysAgo(listenedDaysAgo)
        )
    }

    private func daysAgo(_ days: Double) -> Date {
        now.addingTimeInterval(-days * 86_400)
    }
}
