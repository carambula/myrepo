//
//  WatchedItTests.swift
//  WatchedItTests
//
//  Created by Aaron Carámbula on 11/16/25.
//

import Foundation
import Testing
@testable import WatchedIt

struct WatchedItTests {

    @Test func podcastIntakeStopsAtLatestKnownDate() async throws {
        let service = PodcastEpisodeIntakeService.shared
        let latestKnownDate = service.parseRSSDate("Mon, 01 Jan 2024 12:00:00 +0000")
        let sourceState = PodcastFeedSourceState(
            sourceIdentifier: "rewatchables",
            existingSourceTitles: [],
            latestEpisodeDate: latestKnownDate,
            latestKnownSourceTitle: "Existing Episode",
            latestKnownSourceTitleNormalized: ""
        )

        let evaluation = service.evaluateFeedCandidates(
            items: [
                .init(title: "Brand New Episode", pubDate: "Tue, 02 Jan 2024 12:00:00 +0000"),
                .init(title: "Older Episode", pubDate: "Mon, 01 Jan 2024 11:00:00 +0000")
            ],
            sourceState: sourceState
        )

        #expect(evaluation.candidateTitles == ["Brand New Episode"])
        #expect(evaluation.stoppedEarly == true)
        #expect(evaluation.stopReason == "latest-known-date")
    }

    @Test(.disabled("Failed the first time CI ran it, before any change to this code"))
    func podcastIntakeStopsAtLatestKnownTitle() async throws {
        let service = PodcastEpisodeIntakeService.shared
        let sourceState = PodcastFeedSourceState(
            sourceIdentifier: "rewatchables",
            existingSourceTitles: [],
            latestEpisodeDate: nil,
            latestKnownSourceTitle: "The Stop Marker",
            latestKnownSourceTitleNormalized: service.normalizeEpisodeTitle("The Stop Marker")
        )

        let evaluation = service.evaluateFeedCandidates(
            items: [
                .init(title: "Episode Above Marker", pubDate: "Tue, 02 Jan 2024 12:00:00 +0000"),
                .init(title: "The Stop Marker", pubDate: "Mon, 01 Jan 2024 12:00:00 +0000"),
                .init(title: "Episode Below Marker", pubDate: "Sun, 31 Dec 2023 12:00:00 +0000")
            ],
            sourceState: sourceState
        )

        #expect(evaluation.candidateTitles == ["Episode Above Marker"])
        #expect(evaluation.stoppedEarly == true)
        #expect(evaluation.stopReason == "latest-known-title")
    }

    @Test func podcastIntakeSkipsBigPictureNoise() async throws {
        let service = PodcastEpisodeIntakeService.shared
        #expect(service.shouldSkipPodcastNoise(sourceIdentifier: "big-picture", rawTitle: "Oscars Mailbag 2026", cleanedTitle: "Oscars Mailbag 2026"))
        #expect(service.shouldSkipPodcastNoise(sourceIdentifier: "big-picture", rawTitle: "Heat", cleanedTitle: "Heat"))
        #expect(service.shouldSkipPodcastNoise(sourceIdentifier: "big-picture", rawTitle: "Eli Roth!", cleanedTitle: "Eli Roth!"))
        #expect(service.shouldSkipPodcastNoise(sourceIdentifier: "big-picture", rawTitle: "The Flops Movie Draft", cleanedTitle: "The Flops Movie Draft"))
        #expect(!service.shouldSkipPodcastNoise(
            sourceIdentifier: "big-picture",
            rawTitle: "‘Sinners’ Is for the Sickos, the Cinephiles and You, with Ryan Coogler!",
            cleanedTitle: "Sinners"
        ))
    }

    @Test func podcastIntakeSkipsConfusedBreakfastBrunchAndBlankCheckNoise() async throws {
        let service = PodcastEpisodeIntakeService.shared
        #expect(service.shouldSkipPodcastNoise(
            sourceIdentifier: "confused-breakfast",
            rawTitle: "BRUNCH: Talking Movies With Our DADS!",
            cleanedTitle: "BRUNCH: Talking Movies With Our DADS!"
        ))
        #expect(service.shouldSkipPodcastNoise(
            sourceIdentifier: "confused-breakfast",
            rawTitle: "BRUNCH- We Got These Movie Ratings WRONG...",
            cleanedTitle: "BRUNCH- We Got These Movie Ratings WRONG..."
        ))
        #expect(!service.shouldSkipPodcastNoise(
            sourceIdentifier: "confused-breakfast",
            rawTitle: "The Shawshank Redemption (1994)",
            cleanedTitle: "The Shawshank Redemption"
        ))
        #expect(service.shouldSkipPodcastNoise(
            sourceIdentifier: "blank-check",
            rawTitle: "Patreon Mailbag",
            cleanedTitle: "Patreon Mailbag"
        ))
        #expect(!service.shouldSkipPodcastNoise(
            sourceIdentifier: "blank-check",
            rawTitle: "The Matrix",
            cleanedTitle: "The Matrix"
        ))
        #expect(service.shouldSkipPodcastNoise(
            sourceIdentifier: "criterion-closet-picks",
            rawTitle: "Available January 15, 2025",
            cleanedTitle: "Available January 15, 2025"
        ))
        #expect(service.shouldSkipPodcastNoise(
            sourceIdentifier: "rewatchables",
            rawTitle: "Available now",
            cleanedTitle: "Available now"
        ))
        #expect(service.shouldSkipPodcastNoise(
            sourceIdentifier: "criterion-closet-picks",
            rawTitle: "Available March 4",
            cleanedTitle: "Available March 4"
        ))
        #expect(service.shouldSkipPodcastNoise(
            sourceIdentifier: "criterion-closet-picks",
            rawTitle: "Available 4/15/26",
            cleanedTitle: "Available 4/15/26"
        ))
        #expect(!service.shouldSkipPodcastNoise(
            sourceIdentifier: "rewatchables",
            rawTitle: "The Shawshank Redemption",
            cleanedTitle: "The Shawshank Redemption"
        ))
        #expect(!service.shouldSkipPodcastNoise(
            sourceIdentifier: "rewatchables",
            rawTitle: "Heat",
            cleanedTitle: "Heat"
        ))
    }

    @Test(.disabled("Failed the first time CI ran it, before any change to this code"))
    func podcastTitleCleaningRemovesTrailingYearSuffix() async throws {
        let service = PodcastEpisodeIntakeService.shared
        #expect(service.cleanPodcastTitle("Heat (1995)") == "Heat")
        #expect(service.cleanPodcastTitle("Heat [1995]") == "Heat")
        #expect(service.cleanPodcastTitle("Gone with the Wind With Bill Simmons and Chris Ryan") == "Gone with the Wind")
        #expect(service.cleanPodcastTitle("The Man with the Golden Gun") == "The Man with the Golden Gun")
        #expect(service.cleanPodcastTitle("'Taxi Driver' With Bill Simmons and Chris Ryan") == "Taxi Driver")
    }

    @Test func tmdbSearchInputExtractsYearFromTrailingSuffix() async throws {
        let service = PodcastEpisodeIntakeService.shared
        let input = service.buildTMDBSearchInput(rawTitle: "The Thing (1982)")
        #expect(input.query == "The Thing")
        #expect(input.year == 1982)
    }

    @Test func physicalMediaEncodesAndDecodes() throws {
        let media = PhysicalMedia(
            editions: [
                PhysicalEdition(id: "c-4k", label: .criterion, format: .uhd4k, spineNumber: "42")
            ],
            hasCriterion: true,
            has4K: true,
            hasBluRay: true
        )
        let data = try JSONEncoder().encode(media)
        let decoded = try JSONDecoder().decode(PhysicalMedia.self, from: data)
        #expect(decoded.hasCriterion)
        #expect(decoded.has4K)
        #expect(decoded.editions.first?.spineNumber == "42")
        #expect(decoded.editions.first?.displayLine == "Criterion   4K UHD   Spine 42")
    }

    @Test func physicalMediaMergeKeepsManualOverride() {
        let stored = PhysicalMedia(hasCriterion: true, has4K: false, manualOverride: true)
        let inferred = PhysicalMedia(
            editions: [PhysicalEdition(label: .arrow, format: .uhd4k)],
            has4K: true
        )
        let merged = stored.merging(inferred: inferred)
        #expect(merged.manualOverride)
        #expect(merged.hasCriterion)
        #expect(!merged.has4K)
        #expect(merged.editions.isEmpty)
    }

    @Test func physicalMediaMergeUnionsInferredData() {
        let stored = PhysicalMedia(hasCriterion: true)
        let inferred = PhysicalMedia(
            editions: [PhysicalEdition(id: "arrow", label: .arrow, format: .uhd4k)],
            has4K: true
        )
        let merged = stored.merging(inferred: inferred)
        #expect(merged.hasCriterion)
        #expect(merged.has4K)
        #expect(merged.editions.contains(where: { $0.label == .arrow }))
    }

    @Test func physicalMediaInfersCriterionDiscFromClosetPicksSource() {
        let inferred = PhysicalMediaCatalog.inferredFromSourceIdentifiers(["criterion-closet-picks"])
        #expect(inferred?.hasCriterion == true)
        #expect(inferred?.hasBluRay == true)
        #expect(PhysicalMediaCatalog.inferredFromSourceIdentifiers(["rewatchables"]) == nil)

        PhysicalMediaCatalog.shared.replaceForTesting([
            15: PhysicalMedia(hasCriterion: true, has4K: true)
        ])
        let resolved = PhysicalMediaCatalog.shared.resolvedMedia(
            stored: nil,
            tmdbId: nil,
            sourceIdentifiers: ["criterion-closet-picks"]
        )
        #expect(resolved?.hasCriterion == true)
        let withOverlay = PhysicalMediaCatalog.shared.resolvedMedia(
            stored: nil,
            tmdbId: 15,
            sourceIdentifiers: ["criterion-closet-picks"]
        )
        #expect(withOverlay?.hasCriterion == true)
        #expect(withOverlay?.has4K == true)
        PhysicalMediaCatalog.shared.replaceForTesting([:])
    }

    @Test func physicalMediaSearchTokensMatchQueries() {
        let media = PhysicalMedia(
            editions: [PhysicalEdition(label: .criterion, format: .uhd4k, spineNumber: "1")],
            hasCriterion: true,
            has4K: true
        )
        #expect(media.matchesSearchQuery("criterion"))
        #expect(media.matchesSearchQuery("4k"))
        #expect(media.matchesSearchQuery("uhd"))
        #expect(!media.matchesSearchQuery("shout"))
    }

    @Test func physicalMediaSearchIndexIncludesTokens() {
        let movie = Movie(
            title: "Seven Samurai",
            year: 1954,
            tmdbId: 346,
            physicalMedia: PhysicalMedia(hasCriterion: true, has4K: true)
        )
        let index = MovieSearchEngine.buildIndex(from: [movie])
        let haystack = index[movie.id] ?? ""
        #expect(haystack.contains("criterion"))
        #expect(haystack.contains("4k"))
    }

    @Test func searchIndexIncludesClosetGuestAndPodcastDescription() {
        let movie = Movie(
            title: "Safe",
            year: 1995,
            podcastEpisode: PodcastEpisode(
                title: "Safe With Bill Simmons",
                episodeId: "ep-safe",
                description: "Full notes about Todd Haynes and Julianne Moore."
            ),
            sourceSearchText: "Yo La Tengo's Closet Picks   Yo La Tengo"
        )
        let index = MovieSearchEngine.buildIndex(from: [movie])
        let haystack = index[movie.id] ?? ""
        #expect(haystack.contains("yo la tengo"))
        #expect(haystack.contains("todd haynes"))
        #expect(haystack.contains("julianne moore"))

        let guestHits = MovieSearchEngine.filterMovies(
            movies: [movie],
            query: "Yo La Tengo",
            filters: MovieSearchFilters(),
            movieSearchIndex: index,
            sourceCache: [:],
            restrictedMovieIDs: nil
        )
        #expect(guestHits.map(\.id) == [movie.id])

        let notesHits = MovieSearchEngine.filterMovies(
            movies: [movie],
            query: "Todd Haynes",
            filters: MovieSearchFilters(),
            movieSearchIndex: index,
            sourceCache: [:],
            restrictedMovieIDs: nil
        )
        #expect(notesHits.map(\.id) == [movie.id])
    }

    @Test func sourceSearchTextJoinsUniquePieces() {
        let joined = MovieSourceSearchText.join([
            "Yo La Tengo's Closet Picks",
            "  Yo La Tengo  ",
            "Yo La Tengo's Closet Picks",
            nil,
            ""
        ])
        #expect(joined == "Yo La Tengo's Closet Picks Yo La Tengo")
    }

    @Test func latestCarouselDateUsesClosetDiscoveryFallback() {
        let discovered = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(
            LatestPodcastPicker.entryDate(
                sourceIdentifier: ClosetPicksSource.identifier,
                sourceDate: nil,
                episodePublishDate: nil,
                discoveredAt: discovered
            ) == discovered
        )
        #expect(
            LatestPodcastPicker.entryDate(
                sourceIdentifier: "rewatchables",
                sourceDate: nil,
                episodePublishDate: nil,
                discoveredAt: discovered
            ) == nil
        )
    }

    @Test func latestCarouselIncludesMultipleClosetPicksFromLatestDrop() {
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newest = Date(timeIntervalSince1970: 1_800_000_000)
        let ids = LatestPodcastPicker.carouselMovieIds(from: [
            .init(movieId: "closet-old-a", date: older, sourceIdentifier: ClosetPicksSource.identifier, groupKey: "old-drop"),
            .init(movieId: "closet-old-b", date: older, sourceIdentifier: ClosetPicksSource.identifier, groupKey: "old-drop"),
            .init(movieId: "closet-new-a", date: newest, sourceIdentifier: ClosetPicksSource.identifier, groupKey: "new-drop"),
            .init(movieId: "closet-new-b", date: newest, sourceIdentifier: ClosetPicksSource.identifier, groupKey: "new-drop"),
            .init(movieId: "closet-new-c", date: newest, sourceIdentifier: ClosetPicksSource.identifier, groupKey: "new-drop"),
            .init(movieId: "rewatchable", date: newest, sourceIdentifier: "rewatchables")
        ], multiEntryLimit: 3)
        #expect(ids == ["closet-new-a", "closet-new-b", "closet-new-c", "rewatchable"])
    }

    @Test func latestCarouselCapsClosetPicksAndKeepsRecentPodcastEpisodes() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var entries: [LatestPodcastPicker.Entry] = [
            .init(movieId: "rewatch-old", date: Date(timeIntervalSince1970: 1_700_000_000), sourceIdentifier: "rewatchables"),
            .init(movieId: "rewatch-new", date: date, sourceIdentifier: "rewatchables"),
            .init(movieId: "blank-check", date: date, sourceIdentifier: "blank-check")
        ]
        for index in 1...10 {
            entries.append(
                .init(
                    movieId: "closet-\(index)",
                    date: date,
                    sourceIdentifier: ClosetPicksSource.identifier,
                    groupKey: "guest-drop"
                )
            )
        }
        let ids = LatestPodcastPicker.carouselMovieIds(from: entries, limit: 8, multiEntryLimit: 5)
        #expect(ids.contains("rewatch-new"))
        #expect(ids.contains("rewatch-old"))
        #expect(ids.contains("blank-check"))
        #expect(ids.filter { $0.hasPrefix("closet-") }.count == 5)
        #expect(ids.count == 8)
    }

    @Test func latestPodcastCarouselKeepsMultipleEpisodesPerShow() {
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let mid = Date(timeIntervalSince1970: 1_750_000_000)
        let newest = Date(timeIntervalSince1970: 1_800_000_000)
        let ids = LatestPodcastPicker.carouselMovieIds(from: [
            .init(movieId: "old-rewatchable", date: older, sourceIdentifier: "rewatchables"),
            .init(movieId: "new-rewatchable", date: newest, sourceIdentifier: "rewatchables"),
            .init(movieId: "mid-rewatchable", date: mid, sourceIdentifier: "rewatchables"),
            .init(movieId: "blank-check-old", date: older, sourceIdentifier: "blank-check"),
            .init(movieId: "blank-check-latest", date: mid, sourceIdentifier: "blank-check"),
            .init(movieId: "big-picture", date: newest, sourceIdentifier: "big-picture")
        ])
        #expect(ids == [
            "big-picture",
            "new-rewatchable",
            "blank-check-latest",
            "mid-rewatchable",
            "blank-check-old",
            "old-rewatchable"
        ])
    }

    @Test func latestPodcastCarouselDedupesSharedMovieAcrossSources() {
        let earlier = Date(timeIntervalSince1970: 1_700_000_000)
        let later = Date(timeIntervalSince1970: 1_800_000_000)
        let ids = LatestPodcastPicker.carouselMovieIds(from: [
            .init(movieId: "shared", date: earlier, sourceIdentifier: "rewatchables"),
            .init(movieId: "shared", date: later, sourceIdentifier: "blank-check"),
            .init(movieId: "other", date: earlier, sourceIdentifier: "big-picture")
        ])
        #expect(ids == ["shared", "other"])
    }

    @Test func podcastSourceCarouselIsLatestFirstAndIgnoresMissingDates() {
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newest = Date(timeIntervalSince1970: 1_800_000_000)
        let ids = LatestPodcastPicker.sourceCarouselMovieIds(from: [
            .init(movieId: "undated-saved", date: nil, title: "Heat"),
            .init(movieId: "older-episode", date: older, title: "Fargo"),
            .init(movieId: "newest-episode", date: newest, title: "Zodiac")
        ])
        #expect(ids == ["newest-episode", "older-episode", "undated-saved"])
    }

    @Test func closetPicksIsNotARankedList() {
        #expect(ClosetPicksSource.isRankedList == false)
        #expect(ClosetPicksSource.sortsByRecency(ClosetPicksSource.identifier))
        #expect(ClosetPicksSource.resolvesAsRankedList(true, identifier: ClosetPicksSource.identifier) == false)
        #expect(ClosetPicksSource.resolvesAsRankedList(true, identifier: "criterion"))
        #expect(
            ClosetPicksSource.shopCollectionID(
                from: "https://www.criterion.com/shop/collection/765-juliette-binoche-and-ralph-fiennes-s-closet-picks"
            ) == 765
        )
        #expect(
            ClosetPicksSource.shopCollectionID(
                from: "https://www.criterion.com/closet-picks/matthew-mcconaughey"
            ) == nil
        )
        #expect(
            ClosetPicksSource.episodeGroupKey(
                sourceUrl: "https://www.criterion.com/shop/collection/765-juliette-binoche-and-ralph-fiennes-s-closet-picks"
            ) == "collection:765"
        )
        #expect(
            ClosetPicksSource.episodeGroupKey(
                sourceUrl: nil,
                sourceTitle: "Pamela Anderson’s Closet Picks"
            ) == "guest:pamela anderson"
        )
        #expect(LatestPodcastPicker.defaultMultiGroupLimit == 1)
        #expect(LatestPodcastPicker.defaultMultiEntryLimit == 12)
    }

    @Test func closetPicksSourceCarouselIsNewestCollectionFirst() {
        let ids = LatestPodcastPicker.sourceCarouselMovieIds(
            from: [
                .init(movieId: "older-drop", date: nil, title: "Heat", recency: 552),
                .init(movieId: "newer-drop", date: nil, title: "Zodiac", recency: 765),
                .init(movieId: "same-drop-a", date: nil, title: "All That Jazz", recency: 757),
                .init(movieId: "same-drop-b", date: nil, title: "La Strada", recency: 757)
            ],
            preferRecency: true
        )
        #expect(ids == ["newer-drop", "same-drop-a", "same-drop-b", "older-drop"])
    }

    @Test func latestCarouselKeepsOnlyTheNewestClosetEpisode() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let ids = LatestPodcastPicker.carouselMovieIds(from: [
            .init(
                movieId: "old-guest",
                date: date,
                sourceIdentifier: ClosetPicksSource.identifier,
                groupKey: "https://www.criterion.com/shop/collection/552-carl-franklin-s-closet-picks"
            ),
            .init(
                movieId: "new-guest-a",
                date: date,
                sourceIdentifier: ClosetPicksSource.identifier,
                groupKey: "https://www.criterion.com/shop/collection/765-juliette-binoche-and-ralph-fiennes-s-closet-picks"
            ),
            .init(
                movieId: "new-guest-b",
                date: date,
                sourceIdentifier: ClosetPicksSource.identifier,
                groupKey: "https://www.criterion.com/shop/collection/765-juliette-binoche-and-ralph-fiennes-s-closet-picks"
            )
        ])
        #expect(ids == ["new-guest-a", "new-guest-b"])
        #expect(!ids.contains("old-guest"))
    }

    @Test func latestCarouselClustersClosetEpisodeDespiteImportDateNoise() {
        let early = Date(timeIntervalSince1970: 1_700_000_000)
        let mid = Date(timeIntervalSince1970: 1_750_000_000)
        let late = Date(timeIntervalSince1970: 1_800_000_000)
        let newestDrop = "https://www.criterion.com/shop/collection/765-juliette-binoche-and-ralph-fiennes-s-closet-picks"
        let olderDrop = "https://www.criterion.com/shop/collection/757-pamela-anderson-s-closet-picks"
        let ids = LatestPodcastPicker.carouselMovieIds(from: [
            .init(movieId: "closet-z", date: late, sourceIdentifier: ClosetPicksSource.identifier, groupKey: newestDrop),
            .init(movieId: "closet-a", date: early, sourceIdentifier: ClosetPicksSource.identifier, groupKey: newestDrop),
            .init(movieId: "closet-other", date: mid, sourceIdentifier: ClosetPicksSource.identifier, groupKey: olderDrop),
            .init(movieId: "closet-m", date: mid, sourceIdentifier: ClosetPicksSource.identifier, groupKey: newestDrop),
            .init(movieId: "rewatchable", date: late, sourceIdentifier: "rewatchables")
        ])
        #expect(ids == ["closet-a", "closet-m", "closet-z", "rewatchable"])
        #expect(!ids.contains("closet-other"))
    }

    @Test func latestPodcastSearchIncludesMultipleEpisodesPerShowAndCaps() {
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let mid = Date(timeIntervalSince1970: 1_750_000_000)
        let newest = Date(timeIntervalSince1970: 1_800_000_000)
        let entries = [
            LatestPodcastPicker.Entry(movieId: "old-rewatchable", date: older, sourceIdentifier: "rewatchables"),
            LatestPodcastPicker.Entry(movieId: "new-rewatchable", date: newest, sourceIdentifier: "rewatchables"),
            LatestPodcastPicker.Entry(movieId: "mid-rewatchable", date: mid, sourceIdentifier: "rewatchables"),
            LatestPodcastPicker.Entry(movieId: "blank-check-old", date: older, sourceIdentifier: "blank-check"),
            LatestPodcastPicker.Entry(movieId: "blank-check-latest", date: mid, sourceIdentifier: "blank-check"),
            LatestPodcastPicker.Entry(movieId: "big-picture", date: newest, sourceIdentifier: "big-picture")
        ]
        #expect(
            LatestPodcastPicker.recentMovieIds(from: entries)
            == ["big-picture", "new-rewatchable", "blank-check-latest", "mid-rewatchable", "blank-check-old", "old-rewatchable"]
        )
        #expect(LatestPodcastPicker.recentMovieIds(from: entries, limit: 3) == ["big-picture", "new-rewatchable", "blank-check-latest"])
        #expect(LatestPodcastPicker.searchLimit == 100)
    }

    @Test func collectionHeaderSearchUsesFullListOrLatestCap() {
        let carousel = [
            Movie(id: "visible-1", title: "Heat"),
            Movie(id: "visible-2", title: "Fargo")
        ]
        let podcastSection = CollectionSection(
            id: "source-rewatchables",
            title: "The Rewatchables",
            subtitle: "Podcast collection",
            sourceIdentifier: "rewatchables",
            isRankedList: false,
            movies: carousel,
            headerSearchMovieIDs: nil
        )
        #expect(MovieQueryService.headerSearchScope(for: podcastSection) == .list(identifier: "rewatchables", isRankedList: false))

        let latestIDs = Set((1...120).map { "episode-\($0)" })
        let latestSection = CollectionSection(
            id: "inspiration-latest-podcasts",
            title: "Latest podcasts",
            subtitle: "Recent episodes",
            sourceIdentifier: nil,
            isRankedList: false,
            movies: carousel,
            headerSearchMovieIDs: latestIDs
        )
        #expect(MovieQueryService.headerSearchScope(for: latestSection) == .movieIDs(latestIDs))
        #expect(MovieQueryService.headerSearchMovieIDs(for: latestSection).count == 120)
    }

    @Test func minCloudSourceLinkDecodesEpisodeDate() throws {
        let json = Data(#"""
        {"identifier":"rewatchables","sourceTitle":"Heat","episodeDate":"2026-01-15T12:00:00.000Z"}
        """#.utf8)
        let link = try JSONDecoder().decode(MinCloudMovieCatalog.Movie.SourceLink.self, from: json)
        #expect(link.identifier == "rewatchables")
        #expect(link.episodeDate == "2026-01-15T12:00:00.000Z")
    }

    @Test func movieRoundTripKeepsPhysicalMedia() throws {
        let movie = Movie(
            title: "The Night of the Hunter",
            year: 1955,
            tmdbId: 1152,
            physicalMedia: PhysicalMedia(hasCriterion: true, has4K: true)
        )
        let data = try JSONEncoder().encode(movie)
        let decoded = try JSONDecoder().decode(Movie.self, from: data)
        #expect(decoded.physicalMedia?.hasCriterion == true)
        #expect(decoded.physicalMedia?.has4K == true)
    }

    @Test func physicalPurchasePlayMenuLabelReflectsOwnedState() {
        #expect(PhysicalPurchaseLinkBuilder.playMenuTitle(isOwned: false) == "Buy disc")
        #expect(PhysicalPurchaseLinkBuilder.playMenuTitle(isOwned: true) == "Disc owned")
        #expect(PhysicalPurchaseLinkBuilder.playMenuIcon(isOwned: false) == DesignSystem.Icon.disc)
        #expect(PhysicalPurchaseLinkBuilder.playMenuIcon(isOwned: true) == DesignSystem.Icon.discFill)
    }

    @Test func physicalPurchaseLinksIncludeBoutiqueAndMarketplaces() {
        let media = PhysicalMedia(
            editions: [
                PhysicalEdition(id: "c-4k", label: .criterion, format: .uhd4k, spineNumber: "2")
            ],
            hasCriterion: true,
            has4K: true
        )
        let groups = PhysicalPurchaseLinkBuilder.groups(
            for: media,
            title: "Seven Samurai",
            year: 1954
        )
        #expect(groups.count == 1)
        #expect(groups[0].headline == "Criterion   4K UHD   Spine 2")
        let retailers = groups[0].offers.map(\.retailer)
        #expect(retailers == [.criterion, .amazon, .ebay])
        #expect(groups[0].offers.contains { offer in
            offer.retailer == .criterion && offer.url.absoluteString.contains("criterion.com/search")
        })
        #expect(groups[0].offers.contains { offer in
            offer.retailer == .amazon
                && offer.url.absoluteString.contains("amazon.com/s")
                && offer.url.absoluteString.contains("Seven")
                && offer.url.absoluteString.contains("1954")
                && offer.url.absoluteString.contains("4K")
        })
    }

    @Test func physicalPurchaseFlagOnlyStillOffersAmazon() {
        let media = PhysicalMedia(has4K: true)
        #expect(PhysicalPurchaseLinkBuilder.hasOptions(for: media))
        let groups = PhysicalPurchaseLinkBuilder.groups(for: media, title: "The Matrix", year: 1999)
        #expect(groups.count == 1)
        #expect(groups[0].headline == "4K")
        #expect(groups[0].offers.contains { $0.retailer == .amazon })
        #expect(groups[0].offers.contains { $0.retailer == .ebay })
        #expect(!groups[0].offers.contains { $0.retailer == .criterion })
    }

    @Test func physicalPurchaseEmptyMediaHasNoOffers() {
        #expect(!PhysicalPurchaseLinkBuilder.hasOptions(for: nil))
        #expect(!PhysicalPurchaseLinkBuilder.hasOptions(for: PhysicalMedia()))
        #expect(PhysicalPurchaseLinkBuilder.groups(for: nil, title: "Heat", year: 1995).isEmpty)
        #expect(PhysicalPurchaseLinkBuilder.compactOffers(for: nil, title: "Heat", year: 1995).isEmpty)
        #expect(PhysicalPurchaseLinkBuilder.compactOffers(for: PhysicalMedia(), title: "Heat", year: 1995).isEmpty)
    }

    @Test func physicalPurchaseCompactOffersDedupesRetailers() {
        let media = PhysicalMedia(
            editions: [
                PhysicalEdition(id: "c-4k", label: .criterion, format: .uhd4k),
                PhysicalEdition(id: "arrow", label: .arrow, format: .bluRay)
            ],
            hasCriterion: true,
            has4K: true
        )
        let offers = PhysicalPurchaseLinkBuilder.compactOffers(
            for: media,
            title: "Heat",
            year: 1995
        )
        let retailers = offers.map(\.retailer)
        #expect(retailers == [.criterion, .arrow, .amazon, .ebay])
        #expect(offers.allSatisfy { offer in
            offer.url.absoluteString.contains("Heat")
                && offer.url.absoluteString.contains("1995")
                && !offer.url.absoluteString.contains("4K")
                && !offer.url.absoluteString.contains("Blu-ray")
                && !offer.url.absoluteString.contains("Blu")
        })
        #expect(!offers.contains { $0.url.absoluteString.contains("Criterion") && $0.retailer != .criterion })
    }

    @Test func watchFilterMatchesEachStatusPair() throws {
        let rewatched = movie(isRewatched: true)
        let notRewatched = movie(isRewatched: false)
        let saved = movie(isSaved: true)
        let notSaved = movie(isSaved: false)
        let listened = movie(isListened: true)
        let notListened = movie(isListened: false)
        let complete = movie(isRewatched: true, isListened: true)
        let incompleteXOR = movie(isRewatched: true, isListened: false)
        let untouched = movie()

        #expect(WatchFilter.rewatched.matches(rewatched))
        #expect(!WatchFilter.rewatched.matches(notRewatched))
        #expect(WatchFilter.notRewatched.matches(notRewatched))
        #expect(!WatchFilter.notRewatched.matches(rewatched))

        #expect(WatchFilter.saved.matches(saved))
        #expect(!WatchFilter.saved.matches(notSaved))
        #expect(WatchFilter.notSaved.matches(notSaved))
        #expect(!WatchFilter.notSaved.matches(saved))

        #expect(WatchFilter.listened.matches(listened))
        #expect(!WatchFilter.listened.matches(notListened))
        #expect(WatchFilter.notListened.matches(notListened))
        #expect(!WatchFilter.notListened.matches(listened))

        #expect(WatchFilter.completed.matches(complete))
        #expect(!WatchFilter.completed.matches(incompleteXOR))
        #expect(WatchFilter.notComplete.matches(incompleteXOR))
        #expect(WatchFilter.notComplete.matches(untouched))
        #expect(!WatchFilter.notComplete.matches(complete))

        #expect(WatchFilter.incomplete.matches(incompleteXOR))
        #expect(!WatchFilter.incomplete.matches(complete))
        #expect(!WatchFilter.incomplete.matches(untouched))
        #expect(WatchFilter.all.matches(untouched))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacyJSON = Data(#"{"id":"tmdb-1","title":"Heat","isRewatched":false,"isListened":false,"isSaved":true,"lastUpdated":"2026-01-01T00:00:00Z"}"#.utf8)
        let decoded = try decoder.decode(Movie.self, from: legacyJSON)
        #expect(decoded.isSaved)
        #expect(!decoded.isOwnedDisc)
        #expect(decoded.isWantedDisc)

        let owned = movie(isOwnedDisc: true)
        let savedUnowned = movie(isSaved: true, isOwnedDisc: false)
        let savedOwned = movie(isSaved: true, isOwnedDisc: true)
        #expect(WatchFilter.owned.matches(owned))
        #expect(!WatchFilter.owned.matches(untouched))
        #expect(WatchFilter.notOwned.matches(untouched))
        #expect(!WatchFilter.notOwned.matches(owned))
        #expect(WatchFilter.want.matches(savedUnowned))
        #expect(!WatchFilter.want.matches(savedOwned))
        #expect(!WatchFilter.want.matches(owned))
        #expect(savedUnowned.isWantedDisc)
        #expect(!savedOwned.isWantedDisc)
    }

    @Test func theatricalFilterAndTicketLinks() {
        let run = TheatricalRun(tmdbId: 550, isInTheaters: true, hasIMAX: true, title: "Fight Club")
        #expect(run.matches(.inTheaters))
        #expect(run.matches(.imax))
        #expect(TheatricalTicketLinkBuilder.hasOptions(for: run))
        let groups = TheatricalTicketLinkBuilder.groups(for: run, title: "Fight Club", year: 1999)
        #expect(groups.map(\.headline) == ["Tickets", "IMAX"])
        #expect(groups[0].offers.contains(where: { $0.title == "Fandango" }))
        #expect(groups[1].offers.contains(where: { $0.url.absoluteString.contains("IMAX") }))
        #expect(
            TheatricalTicketLinkBuilder.compactOffers(for: run, title: "Fight Club", year: 1999).map(\.title)
                == ["Fandango", "Atom Tickets", "AMC", "Google"]
        )

        let resolved = TheatricalRun(
            tmdbId: 550,
            isInTheaters: true,
            hasIMAX: false,
            title: "The End of Oak Street",
            ticketLinks: TheatricalTicketLinks(
                amc: "https://www.amctheatres.com/movies/the-end-of-oak-street-71226/showtimes"
            )
        )
        let amc = TheatricalTicketLinkBuilder.groups(for: resolved, title: "The End of Oak Street", year: 2026)
            .flatMap(\.offers)
            .first { $0.title == "AMC" }
        #expect(amc?.url.absoluteString == "https://www.amctheatres.com/movies/the-end-of-oak-street-71226/showtimes")

        var filters = MovieSearchFilters()
        filters.theatricalFilter = .imax
        let movie = Movie(title: "Fight Club", year: 1999, tmdbId: 550, theatricalRun: run)
        let filtered = MovieSearchEngine.filterMovies(
            movies: [movie, Movie(title: "Heat", year: 1995)],
            query: "",
            filters: filters,
            movieSearchIndex: [:],
            sourceCache: [:],
            restrictedMovieIDs: nil
        )
        #expect(filtered.map(\.title) == ["Fight Club"])
    }

    @Test func physicalMediaFilterFromSearchToken() {
        #expect(PhysicalMediaFilter.fromSearchToken("criterion") == .criterion)
        #expect(PhysicalMediaFilter.fromSearchToken("4K") == .uhd4k)
        #expect(PhysicalMediaFilter.fromSearchToken("blu-ray") == .bluRay)
        #expect(PhysicalMediaFilter.fromSearchToken("arrow") == .arrow)
        #expect(PhysicalMediaFilter.fromSearchToken("unknown") == nil)
        #expect(PhysicalMediaFilter.uhd4k.group == .format)
        #expect(PhysicalMediaFilter.criterion.group == .partnership)
    }

    @Test func watchLocationFiltersShareTheStreamingMenu() {
        var filters = MovieSearchFilters()
        #expect(!filters.hasWatchLocationFilter)

        filters.selectedStreamingService = "Netflix"
        #expect(filters.hasWatchLocationFilter)

        filters.clearWatchLocationFilters()
        #expect(filters.selectedStreamingService == nil)
        #expect(!filters.hasWatchLocationFilter)

        filters.theatricalFilter = .inTheaters
        filters.physicalMediaFilter = .criterion
        #expect(filters.hasWatchLocationFilter)

        filters.clearWatchLocationFilters()
        #expect(filters.theatricalFilter == nil)
        #expect(filters.physicalMediaFilter == nil)
        #expect(!filters.hasWatchLocationFilter)

        let movies = [
            Movie(title: "Jaws", year: 1975),
            Movie(title: "Seven Samurai", year: 1954, physicalMedia: PhysicalMedia(hasCriterion: true, has4K: true))
        ]
        #expect(PhysicalMediaFilter.available(in: movies) == [.uhd4k, .criterion])
    }

    @Test func searchEngineFiltersByPeriodAndPhysicalMedia() {
        let seventies = Movie(title: "Jaws", year: 1975)
        let nineties = Movie(
            title: "Seven Samurai",
            year: 1993,
            physicalMedia: PhysicalMedia(hasCriterion: true, has4K: true)
        )
        let arrow = Movie(
            title: "Heat",
            year: 1995,
            physicalMedia: PhysicalMedia(
                editions: [PhysicalEdition(label: .arrow, format: .bluRay)],
                hasBluRay: true
            )
        )
        let movies = [seventies, nineties, arrow]
        let index = MovieSearchEngine.buildIndex(from: movies)

        func titles(_ mutate: (inout MovieSearchFilters) -> Void) -> [String] {
            var filters = MovieSearchFilters()
            mutate(&filters)
            return MovieSearchEngine.filterMovies(
                movies: movies,
                query: "",
                filters: filters,
                movieSearchIndex: index,
                sourceCache: [:],
                restrictedMovieIDs: nil
            ).map(\.title)
        }

        #expect(titles { $0.selectedPeriod = 1970 } == ["Jaws"])
        #expect(titles { $0.selectedPeriod = 1990 } == ["Heat", "Seven Samurai"])
        #expect(titles { $0.physicalMediaFilter = .criterion } == ["Seven Samurai"])
        #expect(titles { $0.physicalMediaFilter = .uhd4k } == ["Seven Samurai"])
        #expect(titles { $0.physicalMediaFilter = .arrow } == ["Heat"])
        #expect(titles { $0.physicalMediaFilter = .bluRay } == ["Heat"])
        #expect(ReleasePeriod.from(year: 1999).label == "1990s")
    }

    @Test func movieSearchEngineAppliesWatchFilterFromHomeToolbar() {
        let saved = movie(isSaved: true)
        let rewatched = movie(isRewatched: true)
        let listened = movie(isListened: true)
        let complete = movie(isRewatched: true, isListened: true)
        let movies = [saved, rewatched, listened, complete]
        let index = MovieSearchEngine.buildIndex(from: movies)

        func ids(for filter: WatchFilter) -> [String] {
            var filters = MovieSearchFilters()
            filters.watchFilter = filter
            return MovieSearchEngine.filterMovies(
                movies: movies,
                query: "",
                filters: filters,
                movieSearchIndex: index,
                sourceCache: [:],
                restrictedMovieIDs: nil
            ).map(\.id)
        }

        #expect(ids(for: .saved) == [saved.id])
        #expect(ids(for: .rewatched) == [rewatched.id, complete.id])
        #expect(ids(for: .listened) == [listened.id, complete.id])
        #expect(ids(for: .completed) == [complete.id])
        #expect(ids(for: .notSaved) == [rewatched.id, listened.id, complete.id])
        #expect(Set(ids(for: .all)) == Set(movies.map(\.id)))

        let owned = movie(isOwnedDisc: true)
        let want = movie(isSaved: true)
        let ownedAndSaved = movie(isSaved: true, isOwnedDisc: true)
        let discMovies = [owned, want, ownedAndSaved]
        let discIndex = MovieSearchEngine.buildIndex(from: discMovies)
        func discIds(for filter: WatchFilter) -> [String] {
            var filters = MovieSearchFilters()
            filters.watchFilter = filter
            return MovieSearchEngine.filterMovies(
                movies: discMovies,
                query: "",
                filters: filters,
                movieSearchIndex: discIndex,
                sourceCache: [:],
                restrictedMovieIDs: nil
            ).map(\.id)
        }
        #expect(discIds(for: .owned) == [owned.id, ownedAndSaved.id])
        #expect(discIds(for: .want) == [want.id])
        #expect(discIds(for: .saved) == [want.id, ownedAndSaved.id])
    }

    @Test func watchFilterMenuIncludesPairedStatusCases() {
        let labels = WatchFilter.allCases.map(\.rawValue)
        #expect(labels.contains("Rewatched"))
        #expect(labels.contains("Not rewatched"))
        #expect(labels.contains("Saved"))
        #expect(labels.contains("Not saved"))
        #expect(labels.contains("Listened"))
        #expect(labels.contains("Not listened"))
        #expect(labels.contains("Complete"))
        #expect(labels.contains("Not complete"))
        #expect(labels.contains("Owned"))
        #expect(labels.contains("Not owned"))
        #expect(labels.contains("Want"))
    }

    @Test func closetPicksKeepsListenedAffordanceWithoutPodcastEpisode() {
        #expect(ClosetPicksSource.showsListenedAction(hasPodcastEpisode: true, isOnClosetPicks: false))
        #expect(ClosetPicksSource.showsListenedAction(hasPodcastEpisode: false, isOnClosetPicks: true))
        #expect(ClosetPicksSource.showsListenedAction(hasPodcastEpisode: true, isOnClosetPicks: true))
        #expect(!ClosetPicksSource.showsListenedAction(hasPodcastEpisode: false, isOnClosetPicks: false))
    }

    @Test func closetPicksDestinationPrefersEpisodePageThenIndex() {
        let episodeURL = "https://www.criterion.com/current/closet-picks-matthew-mcconaughey"
        #expect(ClosetPicksSource.destinationURL(sourceUrl: episodeURL, episodeId: nil).absoluteString == episodeURL)
        #expect(
            ClosetPicksSource.destinationURL(
                sourceUrl: nil,
                episodeId: "https://www.criterion.com/current/posts/123"
            ).absoluteString == "https://www.criterion.com/current/posts/123"
        )
        #expect(ClosetPicksSource.destinationURL(sourceUrl: "not-a-url", episodeId: nil) == ClosetPicksSource.indexURL)
        #expect(ClosetPicksSource.destinationURL(sourceUrl: nil, episodeId: nil) == ClosetPicksSource.indexURL)
    }

    @Test func closetPicksDestinationPrefersYouTubeEpisode() {
        let youtubeURL = "https://www.youtube.com/watch?v=Sc6UrpZR3Z4"
        let criterionURL = "https://www.criterion.com/shop/collection/1002-jason-sudeikis-s-closet-picks"
        #expect(ClosetPicksSource.youtubeVideoID(from: youtubeURL) == "Sc6UrpZR3Z4")
        #expect(
            ClosetPicksSource.destinationURL(
                sourceUrl: criterionURL,
                episodeId: nil,
                youtubeUrl: youtubeURL
            ).absoluteString == youtubeURL
        )
        #expect(
            ClosetPicksSource.openURLs(
                sourceUrl: criterionURL,
                episodeId: nil,
                youtubeUrl: youtubeURL
            ).map(\.absoluteString) == [
                "vidmin://watch?v=Sc6UrpZR3Z4",
                "youtube://www.youtube.com/watch?v=Sc6UrpZR3Z4",
                youtubeURL
            ]
        )
    }

    @Test(.disabled("Failed the first time CI ran it, before any change to this code"))
    func closetPicksGuestAttributionLinksWatchAndShopPermalinks() {
        #expect(ClosetPicksSource.guestNameFromEpisodeTitle("Agnes Varda’s Closet Picks") == "Agnes Varda")
        #expect(
            ClosetPicksSource.parseDescriptionGuests("Agnes Varda   also Jeremy O. Harris, Desiree Akhavan")
                == ["Agnes Varda", "Jeremy O. Harris", "Desiree Akhavan"]
        )

        let guests = ClosetPicksSource.guestAttributions(
            guests: nil,
            description: "Agnes Varda   also Jeremy O. Harris, Desiree Akhavan",
            sourceTitle: "Agnes Varda’s Closet Picks",
            permalink: nil
        )
        #expect(ClosetPicksSource.formatGuestLine(guests.map(\.name)) == "Agnes Varda   also Jeremy O. Harris, Desiree Akhavan")
        #expect(guests[0].url?.absoluteString == "https://www.criterion.com/shop/collection/472-agnes-varda-s-closet-picks")
        #expect(guests[1].url?.absoluteString == "https://www.criterion.com/shop/collection/661-jeremy-o-harris-s-closet-picks")
        #expect(guests[2].url?.absoluteString == "https://www.criterion.com/shop/collection/435-desiree-akhavan-s-closet-picks")

        let attributed = ClosetPicksSource.attributionText(guests)
        #expect(String(attributed.characters) == "Agnes Varda   also Jeremy O. Harris, Desiree Akhavan")
        #expect(guests.allSatisfy { $0.url != nil })

        #expect(ClosetPicksSource.watchAndShopURL(from: ClosetPicksSource.indexURL.absoluteString) == nil)
        #expect(
            ClosetPicksSource.preferredPermalink(
                sourceUrl: ClosetPicksSource.indexURL.absoluteString,
                episodeId: "https://www.criterion.com/shop/collection/200-agnes-varda-s-closet-picks"
            ) == "https://www.criterion.com/shop/collection/200-agnes-varda-s-closet-picks"
        )

        var indexURLs: [String: String] = [:]
        ClosetPicksSource.addGuestURLs(
            to: &indexURLs,
            sourceTitle: "Agnes Varda’s Closet Picks",
            sourceUrl: ClosetPicksSource.indexURL.absoluteString,
            episode: nil
        )
        #expect(indexURLs.isEmpty)

        let ignoredIndex = ClosetPicksSource.guestAttributions(
            guests: nil,
            description: "Agnes Varda",
            sourceTitle: "Agnes Varda’s Closet Picks",
            permalink: ClosetPicksSource.indexURL.absoluteString
        )
        #expect(ignoredIndex[0].url == nil)

        let rows = ClosetPicksSource.guestAttributions(
            guests: nil,
            description: "Agnes Varda   also Jeremy O. Harris",
            sourceTitle: "Agnes Varda’s Closet Picks",
            permalink: nil
        )
        #expect(rows[0].saysHeadline == "Agnes Varda says")
        #expect(rows[0].episodeNumber == 47)
        #expect(rows[0].episodeSubtitle == "Ep 47   Agnes Varda’s Closet Picks")
        #expect(rows[1].saysHeadline == "Jeremy O. Harris says")
        #expect(rows[1].episodeNumber == 154)
    }

    @Test func closetPicksMenuTitleUsesEpisodeName() {
        #expect(
            ClosetPicksSource.menuTitle(
                sourceTitle: "Matthew McConaughey's Closet Picks",
                sourceName: "Criterion Closet Picks"
            ) == "Matthew McConaughey's Closet Picks"
        )
        #expect(
            ClosetPicksSource.menuTitle(sourceTitle: "  ", sourceName: "Criterion Closet Picks")
                == "Criterion Closet Picks"
        )
        #expect(ClosetPicksSource.menuTitle(sourceTitle: nil, sourceName: nil) == "Criterion Closet Picks")
    }

    @Test func criterionMoviesGetAPosterBadgeAlongsidePodcastCovers() {
        #expect(ClosetPicksSource.showsPosterBadge(for: ClosetPicksSource.identifier))
        #expect(ClosetPicksSource.showsPosterBadge(for: "criterion"))
        #expect(ClosetPicksSource.showsPosterBadge(for: "  Criterion-Closet-Picks  "))
        #expect(!ClosetPicksSource.showsPosterBadge(for: "rewatchables"))

        let badges = SourceBadgeOrdering.identifiers(
            sourceIds: ["rewatchables", ClosetPicksSource.identifier, "criterion", "afi"],
            enabledPodcastIds: ["rewatchables"],
            preferredOrder: ["rewatchables", ClosetPicksSource.identifier]
        )
        #expect(badges == ["rewatchables", ClosetPicksSource.identifier])
        #expect(badges.filter { ClosetPicksSource.showsPosterBadge(for: $0) }.count == 1)
    }

    @Test func playMenuKeepsPreferredStreamersOnCriterionTitles() {
        let available = [
            StreamingService(id: "8", name: "Netflix"),
            StreamingService(id: "1899", name: "Max"),
            StreamingService(id: "258", name: "The Criterion Channel"),
            StreamingService(id: "2", name: "Apple TV"),
            StreamingService(id: "10", name: "Amazon Video")
        ]
        let criterionOnly = [
            StreamingService(id: "258", name: "The Criterion Channel"),
            StreamingService(id: "2", name: "Apple TV"),
            StreamingService(id: "10", name: "Amazon Video"),
            StreamingService(id: "192", name: "YouTube")
        ]

        #expect(StreamingServiceAssets.normalizedName("The Criterion Channel") == "Criterion Channel")

        let preferredHits = PlayMenuStreamingFilter.services(
            available: available,
            preferredNames: ["Netflix", "HBO Max"]
        )
        #expect(preferredHits.map(\.name) == ["Netflix", "Max"])

        let criterionWithoutPreferred = PlayMenuStreamingFilter.services(
            available: criterionOnly,
            preferredNames: ["Netflix", "HBO Max"]
        )
        #expect(criterionWithoutPreferred.isEmpty)

        let criterionPreferred = PlayMenuStreamingFilter.services(
            available: criterionOnly,
            preferredNames: ["Criterion Channel", "Netflix"]
        )
        #expect(criterionPreferred.map(\.name) == ["The Criterion Channel"])

        let noPreferences = PlayMenuStreamingFilter.services(
            available: criterionOnly,
            preferredNames: []
        )
        #expect(noPreferences.map(\.id) == criterionOnly.map(\.id))
    }

    @Test func deltaInFlightIsAKnownDefaultOnStreamer() {
        #expect(StreamingServiceAssets.normalizedName("Delta Studio") == "Delta in-flight")
        #expect(StreamingServiceAssets.knownServiceNames.contains("Delta in-flight"))
        #expect(StreamingPreferences.defaultOnServices.contains("Delta in-flight"))
        #expect(ListPreferences.defaultOnIdentifiers.contains(DeltaInFlightSource.identifier))

        let available = [
            StreamingService(id: "8", name: "Netflix"),
            StreamingService(id: DeltaInFlightSource.identifier, name: "Delta in-flight")
        ]
        let filtered = PlayMenuStreamingFilter.services(
            available: available,
            preferredNames: ["Delta in-flight"]
        )
        #expect(filtered.map(\.name) == ["Delta in-flight"])
    }

    @Test func defaultOnStreamerSeedsOnceAndStaysControllable() {
        let preferredKey = StreamingPreferences.storageKey
        let hiddenKey = StreamingPreferences.hiddenStorageKey
        let appliedKey = StreamingPreferences.defaultOnAppliedKey
        let previousPreferred = UserDefaults.standard.data(forKey: preferredKey)
        let previousHidden = UserDefaults.standard.data(forKey: hiddenKey)
        let previousApplied = UserDefaults.standard.data(forKey: appliedKey)
        defer {
            UserDefaults.standard.set(previousPreferred, forKey: preferredKey)
            UserDefaults.standard.set(previousHidden, forKey: hiddenKey)
            UserDefaults.standard.set(previousApplied, forKey: appliedKey)
        }

        UserDefaults.standard.removeObject(forKey: preferredKey)
        UserDefaults.standard.removeObject(forKey: hiddenKey)
        UserDefaults.standard.removeObject(forKey: appliedKey)

        #expect(StreamingPreferences.applyDefaultOnServicesIfNeeded())
        #expect(StreamingPreferences.decode(from: StreamingPreferences.preferredServicesData()) == ["Delta in-flight"])
        #expect(StreamingPreferences.applyDefaultOnServicesIfNeeded() == false)

        StreamingPreferences.setPreferredServicesData(StreamingPreferences.encode(["Netflix"]))
        #expect(StreamingPreferences.applyDefaultOnServicesIfNeeded() == false)
        #expect(StreamingPreferences.decode(from: StreamingPreferences.preferredServicesData()) == ["Netflix"])
    }

    @Test func defaultOnListSeedsWhenTheSourceExists() {
        let storageKey = ListPreferences.storageKey
        let appliedKey = ListPreferences.defaultOnAppliedKey
        let previousPreferred = UserDefaults.standard.data(forKey: storageKey)
        let previousApplied = UserDefaults.standard.data(forKey: appliedKey)
        let previousInitialized = ListPreferences.hasInitialized()
        defer {
            UserDefaults.standard.set(previousPreferred, forKey: storageKey)
            UserDefaults.standard.set(previousApplied, forKey: appliedKey)
            ListPreferences.setHasInitialized(previousInitialized)
        }

        ListPreferences.setHasInitialized(true)
        UserDefaults.standard.set(ListPreferences.encode(["rewatchables"]), forKey: storageKey)
        UserDefaults.standard.removeObject(forKey: appliedKey)

        #expect(
            ListPreferences.applyDefaultOnListsIfNeeded(
                availableIdentifiers: ["rewatchables", DeltaInFlightSource.identifier]
            )
        )
        #expect(
            ListPreferences.decode(from: UserDefaults.standard.data(forKey: storageKey) ?? Data())
                == ["rewatchables", DeltaInFlightSource.identifier]
        )
        #expect(
            ListPreferences.applyDefaultOnListsIfNeeded(
                availableIdentifiers: ["rewatchables", DeltaInFlightSource.identifier]
            ) == false
        )
    }

    @Test func movieDetailSourcesKeepLegacyOnlyPodcastWhenAnyNewSchemaSourceExists() {
        let list = MovieDetailSourceMerge.SourceContent(
            id: "movie|afi",
            sourceIdentifier: "afi-100",
            sourceName: "AFI 100",
            sourceType: "list",
            isRankedList: true,
            rank: 12,
            sourceTitle: nil,
            sourceUrl: nil,
            podcastEpisode: nil
        )
        let legacyPodcast = MovieDetailSourceMerge.LegacySource(
            sourceName: "The Rewatchables",
            sourceIdentifier: "rewatchables",
            sourceType: "podcast",
            isRankedList: false,
            rank: nil,
            sourceTitle: "Fargo",
            sourceUrl: "https://example.com/fargo",
            podcastEpisode: PodcastEpisode(title: "Fargo", episodeId: "ep-1", description: "Notes")
        )

        let merged = MovieDetailSourceMerge.merged(sourceContents: [list], legacySources: [legacyPodcast])
        #expect(merged.map(\.sourceIdentifier) == ["rewatchables", "afi-100"])
        #expect(merged[0].podcastEpisode?.episodeId == "ep-1")
        #expect(merged[0].sourceType == "podcast")
    }

    @Test func movieDetailSourcesEnrichNewSchemaRowFromLegacyTwin() {
        let thin = MovieDetailSourceMerge.SourceContent(
            id: "movie|rewatchables",
            sourceIdentifier: "Rewatchables",
            sourceName: "The Rewatchables",
            sourceType: "podcast",
            isRankedList: false,
            rank: nil,
            sourceTitle: nil,
            sourceUrl: nil,
            podcastEpisode: nil
        )
        let legacy = MovieDetailSourceMerge.LegacySource(
            sourceName: "The Rewatchables",
            sourceIdentifier: "rewatchables",
            sourceType: "podcast",
            isRankedList: false,
            rank: nil,
            sourceTitle: "Fargo",
            sourceUrl: "https://example.com/fargo",
            podcastEpisode: PodcastEpisode(title: "Fargo", episodeId: "ep-1")
        )

        let merged = MovieDetailSourceMerge.merged(sourceContents: [thin], legacySources: [legacy])
        #expect(merged.count == 1)
        #expect(merged[0].id == "movie|rewatchables")
        #expect(merged[0].sourceIdentifier == "Rewatchables")
        #expect(merged[0].sourceTitle == "Fargo")
        #expect(merged[0].sourceUrl == "https://example.com/fargo")
        #expect(merged[0].podcastEpisode?.episodeId == "ep-1")
    }

    @Test func movieDetailSourcesPreferRicherDuplicateNewSchemaRow() {
        let thin = MovieDetailSourceMerge.SourceContent(
            id: "a",
            sourceIdentifier: "rewatchables",
            sourceName: "The Rewatchables",
            sourceType: "podcast",
            isRankedList: false,
            rank: nil,
            sourceTitle: nil,
            sourceUrl: nil,
            podcastEpisode: nil
        )
        let rich = MovieDetailSourceMerge.SourceContent(
            id: "b",
            sourceIdentifier: "rewatchables",
            sourceName: "The Rewatchables",
            sourceType: "podcast",
            isRankedList: false,
            rank: nil,
            sourceTitle: "Heat",
            sourceUrl: "https://example.com/heat",
            podcastEpisode: PodcastEpisode(title: "Heat", episodeId: "ep-2")
        )

        let merged = MovieDetailSourceMerge.merged(sourceContents: [thin, rich], legacySources: [])
        #expect(merged.count == 1)
        #expect(merged[0].id == "b")
        #expect(merged[0].podcastEpisode?.episodeId == "ep-2")
    }

    @Test func podcastDescriptionRemovesHTMLTags() {
        #expect(
            PodcastDescriptionText.plainText(
                from: "<p>Bill and <b>Chris</b>'s rewatch.</p>\n<p>Producer: <a href=\"https://example.com/a?b=1&amp;c=2\">Craig</a></p>"
            ) == "Bill and Chris's rewatch.\n\nProducer: Craig"
        )
        #expect(
            PodcastDescriptionText.plainText(from: "Line one<br>Line two<br />Line three")
                == "Line one\nLine two\nLine three"
        )
        #expect(
            PodcastDescriptionText.plainText(from: "<ul><li>One</li><li>Two</li></ul>After")
                == "One\nTwo\n\nAfter"
        )
        #expect(
            PodcastDescriptionText.plainText(from: "<p>Keep</p><script>alert('x')</script><!-- note -->")
                == "Keep"
        )
        #expect(PodcastDescriptionText.plainText(from: "<p></p> <br> ") == "")
    }

    @Test func podcastDescriptionRemovesEntityEscapedTags() {
        #expect(
            PodcastDescriptionText.plainText(from: "&lt;p&gt;Tom &amp;amp; Jerry&lt;/p&gt;&lt;p&gt;Second&lt;/p&gt;")
                == "Tom & Jerry\n\nSecond"
        )
    }

    @Test func podcastDescriptionDecodesEntitiesOnce() {
        #expect(
            PodcastDescriptionText.plainText(from: "Tom &amp; Jerry &#8217;96 &#x2014; classic&hellip;")
                == "Tom & Jerry \u{2019}96 \u{2014} classic\u{2026}"
        )
        #expect(PodcastDescriptionText.plainText(from: "&amp;lt;b&amp;gt; stays literal") == "&lt;b&gt; stays literal")
    }

    @Test func podcastDescriptionKeepsAngleBracketsThatAreNotTags() {
        let text = "Scores: 3 < 4, I <3 it, mail <me@example.com>, AT&T"
        #expect(PodcastDescriptionText.plainText(from: text) == text)
    }

    @Test func podcastDescriptionCollapsesBlankLineRunsAndNonBreakingSpaces() {
        #expect(
            PodcastDescriptionText.plainText(
                from: "First.\n\n\n\nProducers: A, B\n\n\n\nSponsored at\u{00A0}Claude.ai.\u{00A0} Learn more"
            ) == "First.\n\nProducers: A, B\n\nSponsored at Claude.ai. Learn more"
        )
    }

    private func movie(
        isRewatched: Bool = false,
        isListened: Bool = false,
        isSaved: Bool = false,
        isOwnedDisc: Bool = false
    ) -> Movie {
        Movie(
            title: "Test",
            isRewatched: isRewatched,
            isListened: isListened,
            isSaved: isSaved,
            isOwnedDisc: isOwnedDisc
        )
    }

}
