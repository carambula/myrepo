import Foundation
import AVFoundation
import MediaPlayer
import Observation
import UIKit

@Observable
class PlaybackService {
    static let shared = PlaybackService()

    /// Must match `@AppStorage("preferVideoPlayback")` in `PlaybackSettingsView`.
    private static let preferVideoPlaybackUserDefaultsKey = "preferVideoPlayback"

    private static let autoQueueMetadataIndexingEnabledUserDefaultsKey = "autoQueueMetadataIndexingEnabled"

    static func autoQueueMetadataIndexingEnabledFromDefaults() -> Bool {
        UserDefaults.standard.object(forKey: autoQueueMetadataIndexingEnabledUserDefaultsKey) as? Bool ?? true
    }

    /// Must match `@AppStorage("playbackSpeed")` in `PlaybackSettingsView`.
    private static let playbackSpeedUserDefaultsKey = "playbackSpeed"
    /// Must match `@AppStorage("skipForwardInterval")` in `PlaybackSettingsView`.
    private static let skipForwardIntervalUserDefaultsKey = "skipForwardInterval"
    /// Must match `@AppStorage("skipBackwardInterval")` in `PlaybackSettingsView`.
    private static let skipBackwardIntervalUserDefaultsKey = "skipBackwardInterval"
    /// Must match `@AppStorage("autoPlayNext")` in `PlaybackSettingsView`.
    private static let autoPlayNextUserDefaultsKey = "autoPlayNext"

    /// Persisted so cold launch can show the mini player with the last episode and scrub position.
    private static let lastResumeSessionDefaultsKey = "lastPlaybackResumeSessionV1"

    private struct LastResumeSessionArchive: Codable {
        var episode: Episode
        var podcast: Podcast
    }

    private struct CurrentPlaybackSnapshot {
        var episode: Episode
        var podcast: Podcast?
        var position: TimeInterval
        var duration: TimeInterval
    }

    let state = PlaybackState()

    /// Drives the app-level now-playing `EpisodePlayerSheet` (over the main stack or over another root sheet).
    var isNowPlayingSheetPresented = false

    /// Set when now-playing (e.g. from the floating overlay window) asks to open a show;
    /// `ContentView` consumes this into `rootSheet`.
    var pendingPodcastPresentation: Podcast?

    /// True from the tap that opens now-playing out of the floating / micro
    /// overlay until dismiss zoom has finished. Keeps that mini at rest (no
    /// hide / flash) so art can return into the same chrome.
    var nowPlayingPresentedFromFloatingOverlay = false

    /// Nested `onAppear` / `onDisappear` from every `EpisodePlayerSheet`; hides the mini player while > 0.
    private(set) var episodePlayerUIPresentationDepth = 0

    var isEpisodePlayerUIVisible: Bool { episodePlayerUIPresentationDepth > 0 }

    func pushEpisodePlayerUISession() {
        episodePlayerUIPresentationDepth += 1
    }

    func popEpisodePlayerUISession() {
        episodePlayerUIPresentationDepth = max(0, episodePlayerUIPresentationDepth - 1)
    }

    /// Hides the floating mini player while any search screen is on-screen.
    private(set) var searchUIPresentationDepth = 0

    var isSearchUIVisible: Bool { searchUIPresentationDepth > 0 }

    var isPlaybackStartupInProgress: Bool {
        state.isBuffering || (state.isPlaying && player?.timeControlStatus != .playing)
    }

    func pushSearchUISession() {
        searchUIPresentationDepth += 1
    }

    func popSearchUISession() {
        searchUIPresentationDepth = max(0, searchUIPresentationDepth - 1)
    }

    /// `AVAudioSession.setActive(_:)` can block the caller for seconds, so activation always runs here,
    /// never on the main thread.
    nonisolated private static let audioSessionQueue = DispatchQueue(label: "PodLink.AudioSession", qos: .userInitiated)

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var startupSeekTask: Task<Void, Never>?
    /// Forces audible playback if a mid-file resume seek hangs after consuming the seek token.
    private var forcePlayWatchdogTask: Task<Void, Never>?
    /// Observes the current item's `status` so the startup resume-seek fires the moment it is ready.
    private var startupSeekStatusObservation: NSKeyValueObservation?
    /// Bumped on every schedule/cancel so the startup resume-seek fires at most once per session and a
    /// later `.readyToPlay` transition (rebuffer/stall recovery) can never re-seek to the stale start.
    private var startupSeekToken = 0
    /// When resuming mid-episode, prefer play-after-seek so we do not start from 0 and snap.
    /// A short watchdog clears this and starts audio if the seek never completes.
    private var playAfterStartupSeek = false
    private var positionSaveTask: Task<Void, Never>?
    private var nowPlayingArtworkTask: Task<Void, Never>?
    /// Dedupes lock-screen artwork fetches across frequent `updateNowPlayingInfo` calls (seeks, time observer).
    private var lastNowPlayingArtworkKey: String?
    /// Last position that was checkpointed from the 1-second time observer. This is intentionally lighter
    /// than the 10-second full progress save, so force-quit/interruption paths do not lose the resume point.
    private var lastPositionCheckpoint: TimeInterval = 0
    private var endPlaybackObserver: NSObjectProtocol?
    private var audioInterruptionObserver: NSObjectProtocol?
    private var timeControlStatusObservation: NSKeyValueObservation?
    /// Captures whether we were actively playing before a system interruption began.
    private var shouldResumeAfterInterruption = false
    /// Guards the ad-skip outro trim so it fires once per episode.
    private var outroTrimFiredEpisodeID: String?
    /// Segments already auto-skipped this episode (prevents re-fire).
    private var autoSkippedSegmentIDs: Set<String> = []
    /// Up Next entries the user added or reordered by hand. Auto rebuilds keep these first and never drop them.
    private var manuallyQueuedEpisodeIDs: Set<String> = []
    /// Auto picks the user removed from Up Next this session, so a rebuild does not bring them back.
    private var dismissedAutoPickIDs: Set<String> = []
    /// Deferred Up Next rebuild started by `play` when nothing is queued.
    private var upNextTopUpTask: Task<Void, Never>?
    /// True while the end-of-episode handler is choosing what plays next; a second end signal
    /// (outro trim followed by the real end of the item) must not start a second pick.
    private var isAdvancingAfterFinish = false
    /// Keeps the app running while the next episode is picked after audio has stopped in the background.
    private var autoPlayBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// A pick that takes longer than this no longer starts on its own; by then the app was probably
    /// suspended, and audio starting when it is reopened would be a surprise.
    private static let autoPlayPickTimeout: TimeInterval = 20

    init() {
        state.playbackRate = Self.preferredPlaybackRateFromDefaults()
        // Hydrate the mini player from disk synchronously so it appears on the very first frame.
        // No network, no podcast list traversal beyond the synchronous followed-podcasts cache.
        restoreResumeSessionFromDiskIfNeeded()
        observeAudioSessionInterruptions()
        configureRemoteCommands()
    }

    deinit {
        removeAudioSessionInterruptionObserver()
    }

    // MARK: - Core Playback

    func play(episode: Episode, podcast: Podcast? = nil, startAt: TimeInterval? = nil) async {
        state.playbackRate = Self.preferredPlaybackRateFromDefaults()
        // Ad-skip: drop any stale analysis — chapters may have arrived
        // after the episode was first analyzed (the provider caches).
        EpisodeAdAnalysisProvider.shared.invalidate(episodeID: episode.id)
        var merged = EpisodePlaybackStore.merge(episode)
        if let localURL = merged.downloadedFileURL,
           !FileManager.default.fileExists(atPath: localURL.path) {
            if let record = DownloadMetadataStore.record(for: merged) {
                DownloadMetadataStore.remove(record: record)
            }
            merged.isDownloaded = false
            merged.downloadedFileURL = nil
        }
        let url = merged.downloadedFileURL ?? merged.audioURL

        let playerItem = AVPlayerItem(url: url)

        removePlaybackEndObserver()
        if player == nil {
            player = AVPlayer(playerItem: playerItem)
        } else {
            player?.replaceCurrentItem(with: playerItem)
        }
        observePlaybackEnd(for: playerItem)

        nowPlayingArtworkTask?.cancel()
        lastNowPlayingArtworkKey = nil
        // Ad-skip intro trim: never start inside a trimmed-away intro.
        let introTrim = ShowAdProfileStore.shared.profile(for: merged.podcastID).introTrimSeconds
        let resolvedStartTime = max(introTrim, startAt ?? merged.playbackPosition)
        merged.playbackPosition = resolvedStartTime
        lastPositionCheckpoint = resolvedStartTime

        state.currentEpisode = merged
        state.currentPodcast = podcast
        if state.queue.contains(where: { $0.id == merged.id }) {
            state.queue.removeAll { $0.id == merged.id }
        }
        manuallyQueuedEpisodeIDs.remove(merged.id)
        applyPreferredVideoMode(for: merged)
        state.isPlaying = true
        state.currentTime = resolvedStartTime
        state.duration = merged.duration
        state.isBuffering = true
        state.lastAdSkipSegment = nil
        outroTrimFiredEpisodeID = nil
        autoSkippedSegmentIDs = []

        // Ad-skip: kick off audio analysis (acoustic/jingle) for downloaded
        // episodes. The heavy DSP work hops off-main internally; results merge
        // into the analysis cache so smart skip and auto-skip pick them up.
        // (Resolved via DownloadMetadataStore — merge() doesn't restore it.)
        if EpisodeAdAnalysisProvider.shared.downloadedFileURL(for: merged) != nil {
            let episodeForAnalysis = merged
            Task(priority: .background) {
                await EpisodeAdAnalysisProvider.shared.analyzeAudio(for: episodeForAnalysis)
            }
        }

        setupTimeObserver()
        observeTimeControlStatus()
        player?.automaticallyWaitsToMinimizeStalling = true
        if let item = player?.currentItem {
            // Short preroll for audible start; raised to the steady buffer once `.playing`.
            item.preferredForwardBufferDuration = PlaybackStartupPolicy.initialForwardBufferDuration
        }
        // Match `resume()`: do not await session activation on the play path. Awaiting
        // `setActive` made the first press feel dead while pause → play started immediately.
        activateAudioSessionForPlaybackDetached()
        let resumeTime = startAt ?? (merged.playbackPosition > 0 ? merged.playbackPosition : nil)
        if let startTime = resumeTime, startTime > 0.5 {
            playAfterStartupSeek = true
            scheduleStartupSeek(to: startTime, episodeID: merged.id)
            scheduleForcePlayWatchdog(episodeID: merged.id)
        } else {
            playAfterStartupSeek = false
            beginPlayback()
        }
        updateNowPlayingInfo()
        configureRemoteCommands()
        startPositionSaving()
        EpisodePlaybackStore.recordLastPlayedEpisode(episodeID: merged.id, podcastID: merged.podcastID)
        saveResumeSessionNowIfOnMainActor()
        scheduleUpNextTopUpIfNeeded()
    }

    func pause() {
        player?.pause()
        state.isPlaying = false
        state.isBuffering = false
        cancelStartupSeek()
        positionSaveTask?.cancel()
        updateNowPlayingInfo()
        Task {
            await persistPlaybackProgress()
            await MainActor.run { persistResumeSessionArchiveFromCurrentState() }
        }
    }

    func resume() {
        guard state.currentEpisode != nil else { return }
        if player?.currentItem == nil {
            let episode = state.currentEpisode!
            let podcast = state.currentPodcast
            let startAt = state.currentTime > 0 ? state.currentTime : episode.playbackPosition
            Task(priority: .userInitiated) { await play(episode: episode, podcast: podcast, startAt: startAt) }
            return
        }
        cancelStartupSeek()
        activateAudioSessionForPlaybackDetached()
        beginPlayback()
        state.isPlaying = true
        state.isBuffering = player?.timeControlStatus != .playing
        startPositionSaving()
        updateNowPlayingInfo()
    }

    func togglePlayPause() {
        if state.isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func seek(to time: TimeInterval, trigger: SeekTrigger = .scrub) {
        if let episode = state.currentEpisode {
            SeekEventStore.shared.log(
                episodeID: episode.id,
                podcastID: episode.podcastID,
                from: state.currentTime,
                to: time,
                trigger: trigger
            )
        }
        let cmTime = CMTime(seconds: time, preferredTimescale: 600)
        if let player {
            player.seek(to: cmTime) { [weak self] _ in
                guard let self else { return }
                self.state.currentTime = time
                self.updateNowPlayingInfo()
                self.persistPlaybackProgressSoon()
            }
        } else {
            state.currentTime = time
            updateNowPlayingInfo()
            Task {
                await persistPlaybackProgress()
            }
        }
    }

    func skipForward(seconds: TimeInterval? = nil) {
        let interval = seconds ?? Self.skipForwardIntervalFromDefaults()
        if let target = smartSkipForwardTarget(forwardSeconds: interval) {
            seek(to: target, trigger: .forwardButton)
            return
        }
        let newTime = min(state.currentTime + interval, state.duration)
        seek(to: newTime, trigger: .forwardButton)
    }

    func skipBackward(seconds: TimeInterval? = nil) {
        let interval = seconds ?? Self.skipBackwardIntervalFromDefaults()
        let newTime = max(state.currentTime - interval, 0)
        seek(to: newTime, trigger: .backButton)
    }

    /// Smart 30s-forward: when the app-wide toggle is on, a forward press that
    /// would land in a detected ad break jumps to the break's end instead.
    /// Smart skip is always on — no per-show mode. Records the jumped segment
    /// on `state.lastAdSkipSegment` so the player can offer a replay.
    /// Returns nil when the press should behave as a normal forward skip.
    private func smartSkipForwardTarget(forwardSeconds: TimeInterval) -> TimeInterval? {
        guard AdSkipSettings.isEnabled,
              let episode = state.currentEpisode
        else { return nil }
        let analysis = EpisodeAdAnalysisProvider.shared.analysis(for: episode)
        guard let target = AdSkipEngine.smartSkipTarget(
            currentTime: state.currentTime,
            forwardSeconds: forwardSeconds,
            segments: analysis.segments
        ) else { return nil }
        state.lastAdSkipSegment = analysis.segments.first { $0.endTime == target }
        return min(target, state.duration)
    }

    func setRate(_ rate: Float) {
        state.playbackRate = rate
        Self.persistPlaybackSpeed(rate)
        if state.isPlaying {
            player?.rate = rate
        }
        updateNowPlayingInfo()
    }

    private static func preferredPlaybackRateFromDefaults() -> Float {
        guard let object = UserDefaults.standard.object(forKey: playbackSpeedUserDefaultsKey) else {
            return 1.0
        }
        let value: Double
        if let d = object as? Double {
            value = d
        } else if let f = object as? Float {
            value = Double(f)
        } else if let n = object as? NSNumber {
            value = n.doubleValue
        } else {
            return 1.0
        }
        return Float(min(max(value, 0.5), 3.0))
    }

    private static func persistPlaybackSpeed(_ rate: Float) {
        UserDefaults.standard.set(Double(rate), forKey: playbackSpeedUserDefaultsKey)
    }

    private static func skipForwardIntervalFromDefaults() -> TimeInterval {
        let value = UserDefaults.standard.object(forKey: skipForwardIntervalUserDefaultsKey) as? Int ?? 30
        return TimeInterval(max(1, value))
    }

    private static func skipBackwardIntervalFromDefaults() -> TimeInterval {
        let value = UserDefaults.standard.object(forKey: skipBackwardIntervalUserDefaultsKey) as? Int ?? 15
        return TimeInterval(max(1, value))
    }

    private static func autoPlayNextFromDefaults() -> Bool {
        UserDefaults.standard.object(forKey: autoPlayNextUserDefaultsKey) as? Bool ?? true
    }

    func refreshRemoteCommandSettings() {
        configureRemoteCommands()
    }

    /// Synchronous audio-session work. MUST run on `audioSessionQueue`, never the main thread:
    /// `setActive(_:)` reaches the media daemon and can block for seconds, which on the MainActor
    /// surfaced as multi-second hangs whenever playback started.
    nonisolated private static func activatePlaybackAudioSessionSync() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true)
        } catch {
            print("Failed to activate audio session for playback: \(error)")
        }
    }

    /// Awaitable activation for the async play path: preserves "activate before play" ordering while
    /// keeping the main thread free (the `await` suspends instead of blocking).
    private func activateAudioSessionForPlayback() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.audioSessionQueue.async {
                Self.activatePlaybackAudioSessionSync()
                continuation.resume()
            }
        }
    }

    /// Fire-and-forget activation for synchronous callers (resume, interruption recovery).
    private func activateAudioSessionForPlaybackDetached() {
        Self.audioSessionQueue.async {
            Self.activatePlaybackAudioSessionSync()
        }
    }

    func stop() {
        player?.pause()
        removePlaybackEndObserver()
        timeControlStatusObservation?.invalidate()
        timeControlStatusObservation = nil
        player?.replaceCurrentItem(with: nil)
        removeTimeObserver()
        cancelStartupSeek()
        state.currentEpisode = nil
        state.currentPodcast = nil
        state.isPlaying = false
        state.isBuffering = false
        state.currentTime = 0
        state.duration = 0
        positionSaveTask?.cancel()
        nowPlayingArtworkTask?.cancel()
        nowPlayingArtworkTask = nil
        lastNowPlayingArtworkKey = nil
        lastPositionCheckpoint = 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        UserDefaults.standard.removeObject(forKey: Self.lastResumeSessionDefaultsKey)
    }

    // MARK: - Resume session (mini player after relaunch)

    /// Call from the main thread (e.g. `scenePhase` → background) so the snapshot is flushed before suspension.
    func saveResumeSessionNow() {
        assert(Thread.isMainThread)
        persistCurrentPlaybackSnapshotNow()
    }

    /// Synchronous, no-network restore that populates `state` from the on-disk archive plus the
    /// followed-podcasts and episode-progress caches. Called from `init()` so the mini player can
    /// render on the first frame after launch without waiting on a Task hop or an RSS round trip.
    @discardableResult
    func restoreResumeSessionFromDiskIfNeeded() -> Bool {
        guard state.currentEpisode == nil else { return false }
        guard let data = UserDefaults.standard.data(forKey: Self.lastResumeSessionDefaultsKey),
              let archive = try? JSONDecoder().decode(LastResumeSessionArchive.self, from: data)
        else { return false }

        let followed = Podcast.loadFollowedPodcasts()
        let resolvedPodcast =
            followed.first { $0.id == archive.podcast.id || $0.feedURL == archive.podcast.feedURL } ?? archive.podcast
        let mergedEpisode = EpisodePlaybackStore.merge(archive.episode)
        let restoredPosition = Self.restoredResumePosition(
            mergedEpisode: mergedEpisode,
            archiveEpisode: archive.episode
        )
        var restoredEpisode = mergedEpisode
        restoredEpisode.playbackPosition = restoredPosition

        state.currentPodcast = resolvedPodcast
        state.currentEpisode = restoredEpisode
        state.currentTime = restoredPosition
        state.duration = mergedEpisode.duration > 0 ? mergedEpisode.duration : archive.episode.duration
        state.isPlaying = false
        state.isBuffering = false
        applyPreferredVideoMode(for: mergedEpisode)
        return true
    }

    /// Restores `state` without loading `AVPlayer` so the mini player shows correct artwork, title, and progress; playback starts on play.
    /// The synchronous portion now happens in `restoreResumeSessionFromDiskIfNeeded()` (called from `init`);
    /// this method exists for callers that also want the background RSS refresh (Siri intents, etc.).
    func restoreResumeSessionIfNeeded() async {
        if state.currentEpisode == nil {
            // Decode the archive, load followed podcasts, and merge stored progress off the main thread
            // when we haven't already restored from disk (e.g. after `stop()` cleared the archive).
            let restored = await Task.detached(priority: .userInitiated) { () -> (Podcast, Episode, Episode)? in
                guard let data = UserDefaults.standard.data(forKey: Self.lastResumeSessionDefaultsKey),
                      let archive = try? JSONDecoder().decode(LastResumeSessionArchive.self, from: data)
                else { return nil }

                let followed = Podcast.loadFollowedPodcasts()
                let resolvedPodcast =
                    followed.first { $0.id == archive.podcast.id || $0.feedURL == archive.podcast.feedURL } ?? archive.podcast
                let mergedEpisode = EpisodePlaybackStore.merge(archive.episode)
                return (resolvedPodcast, mergedEpisode, archive.episode)
            }.value

            guard let (resolvedPodcast, mergedEpisode, archiveEpisode) = restored else { return }
            guard state.currentEpisode == nil else { return }

            let restoredPosition = Self.restoredResumePosition(
                mergedEpisode: mergedEpisode,
                archiveEpisode: archiveEpisode
            )
            var restoredEpisode = mergedEpisode
            restoredEpisode.playbackPosition = restoredPosition

            state.currentPodcast = resolvedPodcast
            state.currentEpisode = restoredEpisode
            state.currentTime = restoredPosition
            state.duration = mergedEpisode.duration > 0 ? mergedEpisode.duration : archiveEpisode.duration
            state.isPlaying = false
            state.isBuffering = false
            applyPreferredVideoMode(for: mergedEpisode)
        }

        // Whether the state was just hydrated by us or was already in memory from `init()`, kick off
        // a background feed refresh so the resume episode picks up the latest artwork/metadata.
        refreshResumeSessionFromCurrentState()
    }

    /// Public entry point used by `ContentView.task` — kicks off the background feed refresh for
    /// whichever episode we're currently resuming. Fire-and-forget; safe to `await` (it returns
    /// immediately because the actual refresh runs in a detached `Task`).
    func refreshResumeSessionFromFeed() async {
        refreshResumeSessionFromCurrentState()
    }

    private func refreshResumeSessionFromCurrentState() {
        guard let data = UserDefaults.standard.data(forKey: Self.lastResumeSessionDefaultsKey),
              let archive = try? JSONDecoder().decode(LastResumeSessionArchive.self, from: data)
        else { return }
        refreshRestoredResumeSessionIfNeeded(archive: archive)
    }

    private func refreshRestoredResumeSessionIfNeeded(archive: LastResumeSessionArchive) {
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            let followed = Podcast.loadFollowedPodcasts()
            guard let subscribed = followed.first(where: {
                $0.feedURL.absoluteString == archive.episode.podcastID || $0.id == archive.episode.podcastID
            }) else { return }

            let fetched: [Episode]
            if let cached = await RSSFeedService.shared.cachedEpisodes(feedURL: subscribed.feedURL) {
                fetched = cached
            } else {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled,
                      self.player?.currentItem == nil,
                      !self.state.isPlaying,
                      self.state.currentEpisode?.id == archive.episode.id else { return }
                do {
                    fetched = try await RSSFeedService.shared.fetchEpisodes(feedURL: subscribed.feedURL)
                } catch {
                    return
                }
            }

            guard let fresh = fetched.first(where: { $0.id == archive.episode.id }) else { return }
            var mergedEpisode = EpisodePlaybackStore.merge(fresh)
            let restoredPosition = Self.restoredResumePosition(
                mergedEpisode: mergedEpisode,
                archiveEpisode: archive.episode
            )
            mergedEpisode.playbackPosition = restoredPosition

            await MainActor.run {
                guard self.player?.currentItem == nil,
                      !self.state.isPlaying,
                      self.state.currentEpisode?.id == archive.episode.id else { return }

                let resolvedPodcast =
                    followed.first { $0.id == archive.podcast.id || $0.feedURL == archive.podcast.feedURL } ?? archive.podcast

                self.state.currentPodcast = resolvedPodcast
                self.state.currentEpisode = mergedEpisode
                self.state.currentTime = restoredPosition
                self.state.duration = mergedEpisode.duration > 0 ? mergedEpisode.duration : archive.episode.duration
                self.applyPreferredVideoMode(for: mergedEpisode)
            }
        }
    }

    private static func restoredResumePosition(mergedEpisode: Episode, archiveEpisode: Episode) -> TimeInterval {
        let archived = max(0, archiveEpisode.playbackPosition)
        let stored = max(0, mergedEpisode.playbackPosition)
        if archived == 0 { return stored }
        if stored == 0 { return archived }
        return max(archived, stored)
    }

    private func podcastForResumeArchive(episode: Episode) -> Podcast {
        if let p = state.currentPodcast {
            return p
        }
        if let p = Podcast.loadFollowedPodcasts().first(where: {
            $0.feedURL.absoluteString == episode.podcastID || $0.id == episode.podcastID
        }) {
            return p
        }
        let feed = URL(string: episode.podcastID) ?? URL(fileURLWithPath: "/")
        return Podcast(title: "", author: "", feedURL: feed)
    }

    private func currentPlaybackSnapshot() -> CurrentPlaybackSnapshot? {
        guard var episode = state.currentEpisode else {
            return nil
        }

        let position = max(0, state.currentTime)
        let policy = PlaybackProgressPolicy.current
        let duration = policy.effectiveDuration(feedDuration: episode.duration, observedDuration: state.duration)

        episode.playbackPosition = position
        if duration > 0, policy.isFinished(playbackPosition: position, duration: duration) {
            episode.isPlayed = true
        }

        return CurrentPlaybackSnapshot(
            episode: episode,
            podcast: state.currentPodcast,
            position: position,
            duration: duration
        )
    }

    private func persistResumeSessionArchiveFromCurrentState() {
        guard let snapshot = currentPlaybackSnapshot() else {
            UserDefaults.standard.removeObject(forKey: Self.lastResumeSessionDefaultsKey)
            return
        }
        persistResumeSessionArchive(snapshot: snapshot)
    }

    private func persistResumeSessionArchive(snapshot: CurrentPlaybackSnapshot) {
        let archive = LastResumeSessionArchive(
            episode: snapshot.episode,
            podcast: snapshot.podcast ?? podcastForResumeArchive(episode: snapshot.episode)
        )
        guard let data = try? JSONEncoder().encode(archive) else { return }
        UserDefaults.standard.set(data, forKey: Self.lastResumeSessionDefaultsKey)
    }

    private func persistCurrentPlaybackSnapshotNow() {
        guard let snapshot = currentPlaybackSnapshot() else {
            UserDefaults.standard.removeObject(forKey: Self.lastResumeSessionDefaultsKey)
            return
        }
        persistPlaybackProgress(snapshot: snapshot)
        persistResumeSessionArchive(snapshot: snapshot)
    }

    private func persistCurrentPositionCheckpointIfNeeded(position: TimeInterval) {
        guard position > 0,
              abs(position - lastPositionCheckpoint) >= 5,
              let snapshot = currentPlaybackSnapshot() else { return }

        lastPositionCheckpoint = position
        EpisodePlaybackStore.persistPosition(snapshot.position, episodeID: snapshot.episode.id, notify: false)
        EpisodePlaybackStore.recordLastPlayedEpisode(episodeID: snapshot.episode.id, podcastID: snapshot.episode.podcastID)
        persistResumeSessionArchive(snapshot: snapshot)
    }

    private func persistPlaybackProgressSoon() {
        saveResumeSessionNowIfOnMainActor()
        Task {
            await persistPlaybackProgress()
        }
    }

    private func saveResumeSessionNowIfOnMainActor() {
        if Thread.isMainThread {
            persistResumeSessionArchiveFromCurrentState()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.persistResumeSessionArchiveFromCurrentState()
            }
        }
    }

    // MARK: - Queue Management

    func addToQueue(_ episode: Episode) {
        let merged = EpisodePlaybackStore.merge(episode)
        if !state.queue.contains(where: { $0.id == merged.id }) {
            state.queue.append(merged)
        }
        markManuallyQueued([merged.id])
    }

    func removeFromQueue(_ episode: Episode) {
        state.queue.removeAll { $0.id == episode.id }
        manuallyQueuedEpisodeIDs.remove(episode.id)
        dismissedAutoPickIDs.insert(episode.id)
    }

    func playNext(_ episode: Episode) {
        let merged = EpisodePlaybackStore.merge(episode)
        state.queue.removeAll { $0.id == merged.id }
        state.queue.insert(merged, at: 0)
        markManuallyQueued([merged.id])
    }

    func clearQueue() {
        dismissedAutoPickIDs.formUnion(state.queue.map { $0.id })
        state.queue.removeAll()
        manuallyQueuedEpisodeIDs.removeAll()
    }

    /// Episodes the user placed in Up Next by hand, by adding or dragging them, survive auto rebuilds.
    func markManuallyQueued(_ episodeIDs: [String]) {
        manuallyQueuedEpisodeIDs.formUnion(episodeIDs)
        dismissedAutoPickIDs.subtract(episodeIDs)
    }

    func playNextInQueue() async {
        guard !state.queue.isEmpty else {
            stop()
            return
        }
        guard let next = dequeueNextPlayable() else { return }
        await play(episode: next, podcast: podcastForArtwork(episode: next))
    }

    private func dequeueNextPlayable() -> Episode? {
        var queue = state.queue
        let next = EpisodeQueueBuilder.dequeueNextPlayable(
            from: &queue,
            manualIDs: manuallyQueuedEpisodeIDs,
            excluding: state.currentEpisode?.id
        )
        if queue.count != state.queue.count {
            state.queue = queue
            manuallyQueuedEpisodeIDs.formIntersection(queue.map { $0.id })
        }
        return next
    }

    /// Auto-play needs something queued before the episode ends. The launch rebuild does not
    /// cover that when the app was backgrounded before it ran or Up Next has been played through.
    private func scheduleUpNextTopUpIfNeeded() {
        guard Self.autoPlayNextFromDefaults(), state.queue.isEmpty, upNextTopUpTask == nil else { return }
        upNextTopUpTask = Task(priority: .utility) { @MainActor [weak self] in
            // Same deferral as launch maintenance: feed fetches must not compete with playback startup.
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            while self?.isPlaybackStartupInProgress == true {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            if let self, self.state.queue.isEmpty, self.state.currentEpisode != nil {
                await self.queueLatestUnfinishedFromFollowedPodcasts()
            }
            self?.upNextTopUpTask = nil
        }
    }

    private func applyAutoPicks(_ rankedPicks: [Episode]) {
        var excluded = dismissedAutoPickIDs
        if let currentID = state.currentEpisode?.id {
            excluded.insert(currentID)
        }
        let queue = EpisodeQueueBuilder.upNext(
            existing: state.queue,
            manualIDs: manuallyQueuedEpisodeIDs,
            autoPicks: rankedPicks,
            excluding: excluded
        )
        state.queue = queue
        manuallyQueuedEpisodeIDs.formIntersection(queue.map { $0.id })
    }

    /// Rebuilds the auto part of Up Next with one latest unfinished episode per followed podcast,
    /// ordered by `NextEpisodeRanker` (most likely next listen first). Hand-queued episodes stay in front.
    /// When `prefetchedFeeds` is provided, uses those instead of fetching from the network.
    func queueLatestUnfinishedFromFollowedPodcasts(prefetchedFeeds: [String: [Episode]]? = nil) async {
        let followed = Podcast.loadFollowedPodcasts()
        guard !followed.isEmpty else {
            await MainActor.run { applyAutoPicks([]) }
            return
        }

        let currentID = await MainActor.run { state.currentEpisode?.id }

        let feedMap: [String: [Episode]]
        if let prefetchedFeeds {
            feedMap = prefetchedFeeds
        } else {
            feedMap = await withTaskGroup(of: (String, [Episode])?.self, returning: [String: [Episode]].self) { group in
                for podcast in followed {
                    group.addTask {
                        guard let episodes = try? await RSSFeedService.shared.fetchRecentEpisodes(
                            feedURL: podcast.feedURL
                        ) else { return nil }
                        return (podcast.id, episodes)
                    }
                }
                var map: [String: [Episode]] = [:]
                for await result in group {
                    guard let (id, episodes) = result else { continue }
                    map[id] = episodes
                }
                return map
            }
        }

        // Merge playback state only until the first unfinished episode per show. Walking the full
        // archive with SHA-256 / UserDefaults / download lookups caused multi-second launch hangs
        // once feeds grew past a few hundred episodes.
        let picks = await Task.detached(priority: .userInitiated) { () -> [(showIndex: Int, episode: Episode)] in
            var seenEpisodeIDs = Set<String>()
            var picks: [(showIndex: Int, episode: Episode)] = []

            for (showIndex, podcast) in followed.enumerated() {
                guard let fetched = feedMap[podcast.id] else { continue }
                guard let latestUnfinished = EpisodeQueueBuilder.latestUnfinished(
                    in: fetched,
                    excluding: currentID
                ) else { continue }
                guard !seenEpisodeIDs.contains(latestUnfinished.id) else { continue }
                seenEpisodeIDs.insert(latestUnfinished.id)
                picks.append((showIndex: showIndex, episode: latestUnfinished))
            }
            return picks
        }.value

        guard !Task.isCancelled else { return }
        await MainActor.run {
            let candidates = picks.map { pick -> NextEpisodeRanker.Candidate in
                let podcast = followed[pick.showIndex]
                return NextEpisodeRanker.Candidate(
                    episode: pick.episode,
                    showKeys: [podcast.id, podcast.feedURL.absoluteString, pick.episode.podcastID]
                )
            }
            let ranked = NextEpisodeRanker.rank(candidates, history: ListeningHistoryStore.loadEntriesForDisplay())
            applyAutoPicks(ranked)
        }
    }

    // MARK: - Video

    private func applyPreferredVideoMode(for episode: Episode) {
        let preferVideo =
            UserDefaults.standard.object(forKey: Self.preferVideoPlaybackUserDefaultsKey) as? Bool ?? false
        if preferVideo, episode.videoURL != nil {
            state.isVideoMode = true
        } else {
            state.isVideoMode = false
            state.isPiPActive = false
        }
    }

    func enableVideoPlayback() {
        state.isVideoMode = true
    }

    func disableVideoPlayback() {
        state.isVideoMode = false
        state.isPiPActive = false
    }

    // MARK: - Sleep Timer

    private var sleepTimerTask: Task<Void, Never>?

    func setSleepTimer(minutes: Int) {
        state.sleepTimerEnd = Date().addingTimeInterval(TimeInterval(minutes * 60))
        scheduleSleepTimer()
    }

    func cancelSleepTimer() {
        state.sleepTimerEnd = nil
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
    }

    private func scheduleSleepTimer() {
        sleepTimerTask?.cancel()
        sleepTimerTask = Task { @MainActor in
            guard let end = state.sleepTimerEnd else { return }
            let interval = end.timeIntervalSinceNow
            guard interval > 0 else { return }

            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            guard !Task.isCancelled else { return }

            if state.sleepTimerEnd != nil {
                pause()
                state.sleepTimerEnd = nil
            }
        }
    }

    // MARK: - Time Observer

    private func setupTimeObserver() {
        removeTimeObserver()
        let interval = CMTime(seconds: 1.0, preferredTimescale: 600)
        timeObserver = player?.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self else { return }
            let current = max(0, time.seconds)
            if abs(self.state.currentTime - current) >= 0.15 {
                self.state.currentTime = current
                self.persistCurrentPositionCheckpointIfNeeded(position: current)
            }
            if let duration = self.player?.currentItem?.duration.seconds, duration.isFinite,
               abs(self.state.duration - duration) >= 0.25 {
                self.state.duration = duration
            }
            // Ad-skip outro trim: finish the episode early instead of playing the outro.
            if let episode = self.state.currentEpisode,
               self.outroTrimFiredEpisodeID != episode.id
            {
                let outroTrim = ShowAdProfileStore.shared.profile(for: episode.podcastID).outroTrimSeconds
                if outroTrim > 0, self.state.duration > 0, current >= self.state.duration - outroTrim {
                    self.outroTrimFiredEpisodeID = episode.id
                    Task { @MainActor in
                        await self.handlePlaybackDidFinish()
                        // With an empty queue the player would otherwise keep
                        // playing the trimmed-away outro.
                        if self.state.currentEpisode?.id == episode.id {
                            self.player?.pause()
                        }
                    }
                }
            }
            // Auto-skip: when the show's toggle is on, silently jump
            // high-confidence ad segments. The toast (via lastAdSkipSegment)
            // keeps it reversible.
            self.maybeAutoSkip(at: current)
        }
    }

    /// Auto-skip check, called from the time observer each second.
    private func maybeAutoSkip(at current: TimeInterval) {
        guard AdSkipSettings.isEnabled,
              let episode = state.currentEpisode,
              ShowAdProfileStore.shared.profile(for: episode.podcastID).autoSkipEnabled,
              state.isPlaying
        else { return }
        let analysis = EpisodeAdAnalysisProvider.shared.analysis(for: episode)
        for segment in analysis.segments where segment.confidence >= 0.8 {
            // Inside the segment (with a small grace at the start) and not
            // already skipped: jump to the end.
            if current >= segment.startTime + 1,
               current < segment.endTime - 1,
               autoSkippedSegmentIDs.contains(segment.id) == false
            {
                autoSkippedSegmentIDs.insert(segment.id)
                state.lastAdSkipSegment = segment
                seek(to: segment.endTime, trigger: .forwardButton)
                return
            }
        }
    }

    /// Seeks to the saved resume position, then starts playback.
    ///
    /// Issues the seek **immediately** with approximate (keyframe) tolerances. Waiting for
    /// `readyToPlay` before seeking — and then demanding an exact sample — is what made resume
    /// seek completion feel endless on streamed episodes. If the first seek is ignored, retry
    /// once when the item becomes ready.
    private func scheduleStartupSeek(to time: TimeInterval, episodeID: String) {
        // Reset prior seek machinery without clearing `playAfterStartupSeek` — that flag is what
        // tells seek-completion to call `beginPlayback()`. Clearing it here left mid-episode resume
        // silent until the user did pause → play (`resume()` starts audio immediately).
        cancelStartupSeek(clearPlayGate: false)
        guard time > 0, player?.currentItem != nil else { return }

        let token = startupSeekToken
        issueStartupSeek(to: time, episodeID: episodeID, token: token, isRetry: false)
    }

    /// If mid-episode resume is still silent after the seek path stalls, start audio anyway.
    /// `PlaybackResumeSeek.shouldApply` still blocks a late seek from snapping backward once live
    /// time has advanced.
    private func scheduleForcePlayWatchdog(episodeID: String) {
        forcePlayWatchdogTask?.cancel()
        forcePlayWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: PlaybackStartupPolicy.forcePlayWatchdogNanoseconds)
            guard let self, !Task.isCancelled else { return }
            guard self.state.isPlaying, self.state.currentEpisode?.id == episodeID else { return }
            let stuckOnSeekGate = self.playAfterStartupSeek
            let notAudible = self.player?.timeControlStatus != .playing
            guard stuckOnSeekGate || notAudible else { return }
            // Do not bump the seek token here — a late successful seek can still land the
            // resume position; we only need audio to start.
            self.playAfterStartupSeek = false
            self.beginPlayback()
        }
    }

    private func issueStartupSeek(to time: TimeInterval, episodeID: String, token: Int, isRetry: Bool) {
        guard token == startupSeekToken else { return }
        guard let player else { return }

        let liveBeforeSeek = player.currentTime().seconds
        let live = liveBeforeSeek.isFinite ? liveBeforeSeek : 0
        if !PlaybackResumeSeek.shouldApply(target: time, live: live) {
            finishStartupSeekAndPlay(token: token)
            return
        }

        let cmTime = CMTime(seconds: time, preferredTimescale: 600)
        // Indefinite tolerances → nearest keyframe. Exact seeks on HTTP range streams are the
        // common "seek completion takes forever" case for podcast resume.
        let before: CMTime = PlaybackStartupPolicy.usesApproximateResumeSeek ? .positiveInfinity : .zero
        let after: CMTime = PlaybackStartupPolicy.usesApproximateResumeSeek ? .positiveInfinity : .zero
        player.seek(to: cmTime, toleranceBefore: before, toleranceAfter: after) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard token == self.startupSeekToken, self.state.currentEpisode?.id == episodeID else { return }

                if finished {
                    let liveNow = self.player?.currentTime().seconds ?? time
                    if PlaybackResumeSeek.shouldApply(target: time, live: liveNow.isFinite ? liveNow : 0) {
                        self.state.currentTime = max(0, liveNow.isFinite ? liveNow : time)
                    }
                    self.finishStartupSeekAndPlay(token: token)
                    return
                }

                // Seek was ignored (typical when the item is still `.unknown`). Retry once on ready
                // instead of sitting in a ready-wait before the first attempt.
                if !isRetry {
                    self.observeReadyForStartupSeekRetry(to: time, episodeID: episodeID, token: token)
                    return
                }
                self.finishStartupSeekAndPlay(token: token)
            }
        }
    }

    private func observeReadyForStartupSeekRetry(to time: TimeInterval, episodeID: String, token: Int) {
        guard token == startupSeekToken else { return }
        guard let item = player?.currentItem else {
            finishStartupSeekAndPlay(token: token)
            return
        }

        if item.status == .readyToPlay {
            issueStartupSeek(to: time, episodeID: episodeID, token: token, isRetry: true)
            return
        }
        if item.status == .failed {
            finishStartupSeekAndPlay(token: token)
            return
        }

        startupSeekStatusObservation?.invalidate()
        startupSeekStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      token == self.startupSeekToken,
                      self.state.currentEpisode?.id == episodeID,
                      observedItem === self.player?.currentItem else { return }
                switch observedItem.status {
                case .readyToPlay:
                    self.startupSeekStatusObservation?.invalidate()
                    self.startupSeekStatusObservation = nil
                    self.startupSeekTask?.cancel()
                    self.startupSeekTask = nil
                    self.issueStartupSeek(to: time, episodeID: episodeID, token: token, isRetry: true)
                case .failed:
                    self.finishStartupSeekAndPlay(token: token)
                default:
                    break
                }
            }
        }

        startupSeekTask?.cancel()
        startupSeekTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: PlaybackStartupPolicy.resumeSeekRetryFallbackNanoseconds)
            guard let self, !Task.isCancelled else { return }
            guard token == self.startupSeekToken, self.state.currentEpisode?.id == episodeID else { return }
            self.startupSeekStatusObservation?.invalidate()
            self.startupSeekStatusObservation = nil
            self.issueStartupSeek(to: time, episodeID: episodeID, token: token, isRetry: true)
        }
    }

    private func finishStartupSeekAndPlay(token: Int) {
        guard token == startupSeekToken else { return }
        startupSeekToken &+= 1
        startupSeekStatusObservation?.invalidate()
        startupSeekStatusObservation = nil
        startupSeekTask?.cancel()
        startupSeekTask = nil
        playAfterStartupSeek = false
        updateNowPlayingInfo()
        if state.isPlaying {
            beginPlayback()
        }
    }

    private func beginPlayback() {
        forcePlayWatchdogTask?.cancel()
        forcePlayWatchdogTask = nil
        playAfterStartupSeek = false
        // More aggressive than `play()` + `rate` — matches the pre-seek-gate startup path.
        player?.playImmediately(atRate: state.playbackRate)
    }

    private func cancelStartupSeek(clearPlayGate: Bool = true) {
        // Invalidate any pending resume-seek (token mismatch aborts in-flight observer Tasks too).
        if clearPlayGate {
            playAfterStartupSeek = false
        }
        startupSeekToken &+= 1
        startupSeekTask?.cancel()
        startupSeekTask = nil
        forcePlayWatchdogTask?.cancel()
        forcePlayWatchdogTask = nil
        startupSeekStatusObservation?.invalidate()
        startupSeekStatusObservation = nil
    }

    private func removeTimeObserver() {
        if let observer = timeObserver {
            player?.removeTimeObserver(observer)
            timeObserver = nil
        }
    }

    private func observeTimeControlStatus() {
        timeControlStatusObservation?.invalidate()
        timeControlStatusObservation = player?.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self, self.state.isPlaying else { return }
                let isPlaying = player.timeControlStatus == .playing
                self.state.isBuffering = !isPlaying
                if isPlaying,
                   let item = self.player?.currentItem,
                   item.preferredForwardBufferDuration < PlaybackStartupPolicy.steadyForwardBufferDuration {
                    item.preferredForwardBufferDuration = PlaybackStartupPolicy.steadyForwardBufferDuration
                }
            }
        }
    }

    private func removePlaybackEndObserver() {
        if let o = endPlaybackObserver {
            NotificationCenter.default.removeObserver(o)
            endPlaybackObserver = nil
        }
    }

    private func removeAudioSessionInterruptionObserver() {
        if let o = audioInterruptionObserver {
            NotificationCenter.default.removeObserver(o)
            audioInterruptionObserver = nil
        }
    }

    private func observeAudioSessionInterruptions() {
        removeAudioSessionInterruptionObserver()
        audioInterruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            self?.handleAudioSessionInterruption(notification)
        }
    }

    private func handleAudioSessionInterruption(_ notification: Notification) {
        guard
            let userInfo = notification.userInfo,
            let typeRaw = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: typeRaw)
        else { return }

        switch type {
        case .began:
            shouldResumeAfterInterruption = state.isPlaying
            player?.pause()
            state.isPlaying = false
            updateNowPlayingInfo()
            persistPlaybackProgressSoon()
        case .ended:
            let optionsRaw = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            let shouldResume = shouldResumeAfterInterruption && options.contains(.shouldResume)
            shouldResumeAfterInterruption = false

            if shouldResume {
                // `resume()` reactivates the audio session off the main thread before playing.
                resume()
            } else {
                activateAudioSessionForPlaybackDetached()
                state.isPlaying = false
                updateNowPlayingInfo()
            }
        @unknown default:
            break
        }
    }

    private func observePlaybackEnd(for item: AVPlayerItem) {
        removePlaybackEndObserver()
        endPlaybackObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.handlePlaybackDidFinish()
            }
        }
    }

    @MainActor
    private func handlePlaybackDidFinish() async {
        guard !isAdvancingAfterFinish else { return }
        isAdvancingAfterFinish = true
        defer {
            isAdvancingAfterFinish = false
            endAutoPlayBackgroundTask()
        }

        await markCurrentEpisodeFinished()
        guard Self.autoPlayNextFromDefaults() else {
            state.isPlaying = false
            updateNowPlayingInfo()
            return
        }

        let finishedID = state.currentEpisode?.id
        var next = dequeueNextPlayable()
        if next == nil {
            // Nothing queued: pick now instead of going silent. Audio has stopped, so hold a
            // background task for the feed lookups or a locked phone suspends the app first.
            let deadline = Date().addingTimeInterval(Self.autoPlayPickTimeout)
            beginAutoPlayBackgroundTask()
            // An outro trim ends the episode while the item is still playing.
            player?.pause()
            await queueLatestUnfinishedFromFollowedPodcasts()
            // The user started something else while feeds were loading.
            guard state.currentEpisode?.id == finishedID else { return }
            if Date() < deadline {
                next = dequeueNextPlayable()
            }
        }

        guard let next else {
            state.isPlaying = false
            state.isBuffering = false
            updateNowPlayingInfo()
            return
        }
        await play(episode: next, podcast: podcastForArtwork(episode: next))
    }

    private func beginAutoPlayBackgroundTask() {
        guard autoPlayBackgroundTask == .invalid else { return }
        autoPlayBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "PodLink.AutoPlayNext"
        ) { [weak self] in
            self?.endAutoPlayBackgroundTask()
        }
    }

    private func endAutoPlayBackgroundTask() {
        guard autoPlayBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(autoPlayBackgroundTask)
        autoPlayBackgroundTask = .invalid
    }

    // MARK: - Now Playing

    private func podcastForArtwork(episode: Episode) -> Podcast? {
        if let podcast = state.currentPodcast {
            if podcast.id == episode.podcastID { return podcast }
            if podcast.feedURL.absoluteString == episode.podcastID { return podcast }
        }
        return Podcast.loadFollowedPodcasts().first { p in
            p.id == episode.podcastID || p.feedURL.absoluteString == episode.podcastID
        }
    }

    private func resolvedArtworkURL(for episode: Episode) -> URL? {
        episode.resolvedArtworkURL(podcast: podcastForArtwork(episode: episode))
    }

    private func updateNowPlayingInfo() {
        guard let episode = state.currentEpisode else { return }

        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = episode.title
        info[MPMediaItemPropertyArtist] = state.currentPodcast?.title ?? podcastForArtwork(episode: episode)?.title ?? ""
        info[MPMediaItemPropertyMediaType] = MPMediaType.podcast.rawValue
        info[MPMediaItemPropertyPlaybackDuration] = state.duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = state.currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = state.isPlaying ? state.playbackRate : 0.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = state.playbackRate
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        info[MPNowPlayingInfoPropertyExternalContentIdentifier] = episode.id

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        let artworkURL = resolvedArtworkURL(for: episode)
        let artworkKey = "\(episode.id)|\(artworkURL?.absoluteString ?? "")"
        guard artworkKey != lastNowPlayingArtworkKey else { return }
        lastNowPlayingArtworkKey = artworkKey
        scheduleNowPlayingArtworkFetch(episodeID: episode.id, url: artworkURL)
    }

    private func scheduleNowPlayingArtworkFetch(episodeID: String, url: URL?) {
        nowPlayingArtworkTask?.cancel()
        guard let url else {
            Task { @MainActor in
                var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                info.removeValue(forKey: MPMediaItemPropertyArtwork)
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            }
            return
        }

        nowPlayingArtworkTask = Task { [weak self] in
            guard let self else { return }
            await ImageCache.shared.prefetchImage(from: url)
            guard let image = await ImageCache.shared.getImageAsync(for: url) else { return }
            guard !Task.isCancelled else { return }
            let mediaArtwork = Self.makeNowPlayingArtwork(from: image)
            await MainActor.run {
                guard !Task.isCancelled else { return }
                guard self.state.currentEpisode?.id == episodeID else { return }
                var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                info[MPMediaItemPropertyArtwork] = mediaArtwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            }
        }
    }

    private static func makeNowPlayingArtwork(from image: UIImage) -> MPMediaItemArtwork {
        let bounds = image.size
        return MPMediaItemArtwork(boundsSize: bounds) { requestedSize in
            guard requestedSize.width > 0, requestedSize.height > 0 else { return image }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 0
            let renderer = UIGraphicsImageRenderer(size: requestedSize, format: format)
            return renderer.image { _ in
                let scale = max(
                    requestedSize.width / image.size.width,
                    requestedSize.height / image.size.height
                )
                let w = image.size.width * scale
                let h = image.size.height * scale
                let rect = CGRect(
                    x: (requestedSize.width - w) / 2,
                    y: (requestedSize.height - h) / 2,
                    width: w,
                    height: h
                )
                image.draw(in: rect)
            }
        }
    }

    // MARK: - Remote Commands

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.removeTarget(nil)
        center.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            if self.state.currentEpisode != nil {
                self.resume()
            } else {
                Task(priority: .userInitiated) {
                    try? await PodLinkIntentPlayback.resumePlayback()
                }
            }
            return .success
        }

        center.pauseCommand.removeTarget(nil)
        center.pauseCommand.addTarget { [weak self] _ in
            self?.pause()
            return .success
        }

        center.togglePlayPauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.togglePlayPause()
            return .success
        }

        center.skipForwardCommand.removeTarget(nil)
        let skipForwardInterval = Self.skipForwardIntervalFromDefaults()
        let skipBackwardInterval = Self.skipBackwardIntervalFromDefaults()
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: skipForwardInterval)]
        center.skipForwardCommand.addTarget { [weak self] event in
            guard let self else { return .commandFailed }
            let seconds = (event as? MPSkipIntervalCommandEvent)?.interval
            self.skipForward(seconds: seconds)
            return .success
        }

        center.skipBackwardCommand.removeTarget(nil)
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipBackwardInterval)]
        center.skipBackwardCommand.addTarget { [weak self] event in
            guard let self else { return .commandFailed }
            let seconds = (event as? MPSkipIntervalCommandEvent)?.interval
            self.skipBackward(seconds: seconds)
            return .success
        }

        center.nextTrackCommand.removeTarget(nil)
        center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task(priority: .userInitiated) {
                if !self.state.queue.isEmpty {
                    await self.playNextInQueue()
                } else {
                    try? await PodLinkIntentPlayback.playNextPodcast()
                }
            }
            return .success
        }

        center.previousTrackCommand.removeTarget(nil)
        center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            guard self.state.currentEpisode != nil else { return .noActionableNowPlayingItem }
            self.skipBackward()
            return .success
        }

        center.changePlaybackRateCommand.removeTarget(nil)
        center.changePlaybackRateCommand.supportedPlaybackRates = [
            0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.25, 2.5, 2.75, 3.0
        ]
        center.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let self,
                  let event = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            self.setRate(event.playbackRate)
            return .success
        }

        center.changePlaybackPositionCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.seek(to: event.positionTime)
            return .success
        }
    }

    // MARK: - Position Saving

    private func startPositionSaving() {
        positionSaveTask?.cancel()
        positionSaveTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000) // 10 seconds
                await persistPlaybackProgress()
            }
        }
    }

    private func persistPlaybackProgress() async {
        guard let snapshot = currentPlaybackSnapshot() else { return }
        persistPlaybackProgress(snapshot: snapshot)
        await MainActor.run { persistResumeSessionArchive(snapshot: snapshot) }
    }

    private func persistPlaybackProgress(snapshot: CurrentPlaybackSnapshot) {
        var episode = snapshot.episode
        let policy = PlaybackProgressPolicy.current
        let dur = snapshot.duration
        let position = snapshot.position
        if dur > 0 {
            EpisodePlaybackStore.recordLastPlayedEpisode(episodeID: episode.id, podcastID: episode.podcastID)
            EpisodePlaybackStore.saveProgress(
                episodeID: episode.id,
                position: position,
                duration: dur,
                policy: policy
            )
            if policy.isFinished(playbackPosition: position, duration: dur) {
                episode.isPlayed = true
            }
            recordListeningHistory(episode: episode, position: position, duration: dur)
        } else if position > 0 {
            EpisodePlaybackStore.recordLastPlayedEpisode(episodeID: episode.id, podcastID: episode.podcastID)
            EpisodePlaybackStore.persistPosition(position, episodeID: episode.id, notify: true)
            recordListeningHistory(episode: episode, position: position, duration: episode.duration)
        } else {
            return
        }
        episode.playbackPosition = position
        if state.currentEpisode?.id == episode.id {
            state.currentEpisode = episode
        }
    }

    private func markCurrentEpisodeFinished() async {
        guard var episode = state.currentEpisode else { return }
        let policy = PlaybackProgressPolicy.current
        let dur = policy.effectiveDuration(feedDuration: episode.duration, observedDuration: state.duration)
        let position = dur > 0 ? dur : state.currentTime
        if dur > 0 {
            EpisodePlaybackStore.recordLastPlayedEpisode(episodeID: episode.id, podcastID: episode.podcastID)
            EpisodePlaybackStore.saveProgress(
                episodeID: episode.id,
                position: position,
                duration: dur,
                policy: policy
            )
        } else {
            EpisodePlaybackStore.recordLastPlayedEpisode(episodeID: episode.id, podcastID: episode.podcastID)
            EpisodePlaybackStore.persistPosition(position, episodeID: episode.id, notify: false)
        }
        EpisodePlaybackStore.persistPlayed(true, episodeID: episode.id, notify: false)
        NotificationCenter.default.post(name: .episodePlaybackStateDidChange, object: episode.id)
        episode.playbackPosition = position
        episode.isPlayed = true
        state.currentEpisode = episode
        updateNowPlayingInfo()
        recordListeningHistory(episode: episode, position: position, duration: dur > 0 ? dur : episode.duration)
        await MainActor.run {
            persistResumeSessionArchiveFromCurrentState()
        }
    }

    private func recordListeningHistory(episode: Episode, position: TimeInterval, duration: TimeInterval) {
        let merged = EpisodePlaybackStore.merge(episode)
        var snapshot = merged
        snapshot.playbackPosition = position
        if duration > 0, PlaybackProgressPolicy.current.isFinished(playbackPosition: position, duration: duration) {
            snapshot.isPlayed = true
        }
        ListeningHistoryStore.recordListening(
            episode: snapshot,
            podcast: state.currentPodcast,
            position: position,
            duration: duration > 0 ? duration : merged.duration
        )
    }
}
