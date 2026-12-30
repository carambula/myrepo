//
//  CatalogSnapshotService.swift
//  WatchedIt
//
//  Created by Cursor on 3/1/26.
//

import Foundation
import SwiftData

/// One year of a series, or any other edition.
struct CollectionEdition: Identifiable, Equatable {
    let sourceIdentifier: String
    let label: String
    let title: String
    let subtitle: String?
    let isRankedList: Bool
    let movies: [Movie]

    var id: String { sourceIdentifier }
}

struct CollectionSection: Identifiable, Equatable {
    enum Group: String {
        case core = "Core"
        case mine = "Mine"
    }

    let id: String
    let title: String
    let subtitle: String?
    let sourceIdentifier: String?
    let isRankedList: Bool
    let movies: [Movie]
    /// Full set used when the section header opens search. Nil means use the
    /// source list filter (`sourceIdentifier`) or fall back to `movies`.
    let headerSearchMovieIDs: Set<String>?
    /// Nil for the shelves above the lists.
    var group: Group? = nil
    /// Every edition of a series, newest first, when this row stands for more than one list.
    var editions: [CollectionEdition] = []

    /// Rows of one series become one row, where the first of them was.
    static func collapsingSeries(_ lists: [(section: CollectionSection, seriesId: String?, editionLabel: String?)]) -> [CollectionSection] {
        var editionsBySeries: [String: [CollectionEdition]] = [:]
        for list in lists {
            guard let series = list.seriesId, let identifier = list.section.sourceIdentifier else { continue }
            editionsBySeries[series, default: []].append(CollectionEdition(
                sourceIdentifier: identifier,
                label: list.editionLabel ?? list.section.title,
                title: list.section.title,
                subtitle: list.section.subtitle,
                isRankedList: list.section.isRankedList,
                movies: list.section.movies
            ))
        }
        var used = Set<String>()
        return lists.compactMap { list in
            guard let series = list.seriesId, let editions = editionsBySeries[series], editions.count > 1 else {
                return list.section
            }
            guard used.insert(series).inserted else { return nil }
            let newestFirst = editions.sorted { $0.label.compare($1.label, options: .numeric) == .orderedDescending }
            let newest = newestFirst[0]
            return CollectionSection(
                id: "series-\(series)", title: newest.title, subtitle: newest.subtitle,
                sourceIdentifier: newest.sourceIdentifier, isRankedList: newest.isRankedList, movies: newest.movies,
                headerSearchMovieIDs: nil, group: list.section.group, editions: newestFirst
            )
        }
    }
}

struct CatalogSnapshot {
    let sections: [CollectionSection]
    let movieToSourceIdentifiers: [String: Set<String>]
    let sourceNameByIdentifier: [String: String]
}

@MainActor
final class CatalogSnapshotService {
    static let shared = CatalogSnapshotService()
    private init() {}

    private struct SourceSummary {
        let identifier: String
        let name: String
        let type: String
        let isRankedList: Bool
        let isEnabled: Bool
        var userList: UserList?

        struct UserList {
            let seriesId: String?
            let editionLabel: String?
            let summary: String?
        }
    }

    private struct SourceIndexData {
        let movieToSourceIdentifiers: [String: Set<String>]
        let rankBySourceIdentifier: [String: [String: Int]]
        let latestPodcastDateBySourceIdentifier: [String: [String: Date]]
        let latestGroupKeyBySourceIdentifier: [String: [String: String]]
        var positionByUserList: [String: [String: Double]] = [:]
    }

    func buildSnapshot(
        movies: [Movie],
        dataSources: [DataSource],
        preferredListIdentifiers: [String],
        modelContext: ModelContext?
    ) -> CatalogSnapshot {
        let sourceSummaries = dataSources.map {
            SourceSummary(
                identifier: $0.identifier,
                name: $0.name,
                type: $0.type,
                isRankedList: ClosetPicksSource.resolvesAsRankedList($0.isRankedList, identifier: $0.identifier),
                isEnabled: $0.isEnabled,
                userList: $0.isLocalList ? SourceSummary.UserList(
                    seriesId: $0.seriesId,
                    editionLabel: $0.editionLabel,
                    summary: MovListProvenance.summary(
                        createdBy: $0.createdBy,
                        unmatched: ($0.sourceContents ?? []).filter { $0.movie == nil }.count
                    )
                ) : nil
            )
        }
        let sourceNameByIdentifier = Dictionary(uniqueKeysWithValues: sourceSummaries.map { ($0.identifier, $0.name) })
        let preferredSet = Set(preferredListIdentifiers)
        let sourceIndexData = buildSourceIndexData(modelContext: modelContext)
        let movieByIdentifier = Dictionary(uniqueKeysWithValues: movies.map { ($0.id, $0) })

        let orderedSourceSummaries = sourceSummaries
            .filter { $0.isEnabled && preferredSet.contains($0.identifier) }
            .sorted { lhs, rhs in
                let lhsIndex = preferredListIdentifiers.firstIndex(of: lhs.identifier) ?? Int.max
                let rhsIndex = preferredListIdentifiers.firstIndex(of: rhs.identifier) ?? Int.max
                return lhsIndex < rhsIndex
            }

        var sections: [CollectionSection] = []
        sections.reserveCapacity(orderedSourceSummaries.count + 4)

        let latestPodcastMovies = buildLatestPodcastMovies(
            movies: movies,
            latestPodcastDateBySourceIdentifier: sourceIndexData.latestPodcastDateBySourceIdentifier,
            latestGroupKeyBySourceIdentifier: sourceIndexData.latestGroupKeyBySourceIdentifier,
            preferredSourceIdentifiers: preferredSet,
            movieToSourceIdentifiers: sourceIndexData.movieToSourceIdentifiers
        )
        if !latestPodcastMovies.carousel.isEmpty {
            sections.append(
                CollectionSection(
                    id: "inspiration-latest-podcasts",
                    title: "Latest",
                    subtitle: "Recent episodes and Closet Picks",
                    sourceIdentifier: nil,
                    isRankedList: false,
                    movies: latestPodcastMovies.carousel,
                    headerSearchMovieIDs: Set(latestPodcastMovies.searchIDs)
                )
            )
        }

        let recentlySaved = uniqueMoviesPreservingOrder(
            movies
                .filter { $0.isSaved }
                .sorted { $0.lastUpdated > $1.lastUpdated }
        )
        if !recentlySaved.isEmpty {
            sections.append(
                CollectionSection(
                    id: "inspiration-recently-saved",
                    title: "Recently saved",
                    subtitle: "Continue where you left off",
                    sourceIdentifier: nil,
                    isRankedList: false,
                    movies: Array(recentlySaved.prefix(25)),
                    headerSearchMovieIDs: Set(recentlySaved.map(\.id))
                )
            )
        }

        if UserDefaults.standard.bool(forKey: "letterboxd.shelves") {
            for shelf in LetterboxdLibrary.shared.shelves(in: movies) {
                sections.append(CollectionSection(
                    id: "letterboxd-\(shelf.name)", title: shelf.name, subtitle: "My Letterboxd",
                    sourceIdentifier: nil, isRankedList: false, movies: Array(shelf.movies.prefix(25)),
                    headerSearchMovieIDs: Set(shelf.movies.map(\.id))
                ))
            }
        }

        let toComplete = uniqueMoviesPreservingOrder(
            movies
                .filter { isToCompleteMovie($0) }
                .sorted { $0.lastUpdated > $1.lastUpdated }
        )
        if !toComplete.isEmpty {
            sections.append(
                CollectionSection(
                    id: "inspiration-to-complete",
                    title: "To complete",
                    subtitle: "Half-finished picks",
                    sourceIdentifier: nil,
                    isRankedList: false,
                    movies: Array(toComplete.prefix(25)),
                    headerSearchMovieIDs: Set(toComplete.map(\.id))
                )
            )
        }

        var userLists: [(section: CollectionSection, seriesId: String?, editionLabel: String?)] = []
        for source in orderedSourceSummaries {
            if let userList = source.userList {
                let positions = sourceIndexData.positionByUserList[source.identifier] ?? [:]
                let listMovies = positions.sorted { $0.value < $1.value }.compactMap { movieByIdentifier[$0.key] }
                // An empty list still shows, or one just made would seem to have vanished.
                userLists.append((
                    CollectionSection(
                        id: "source-\(source.identifier)",
                        title: source.name,
                        subtitle: userList.summary,
                        sourceIdentifier: source.identifier,
                        isRankedList: source.isRankedList,
                        movies: Array(listMovies.prefix(25)),
                        headerSearchMovieIDs: nil,
                        group: .mine
                    ),
                    userList.seriesId,
                    userList.editionLabel
                ))
                continue
            }
            let sectionMovies = moviesForSource(
                source,
                allMovies: movieByIdentifier,
                movieToSourceIdentifiers: sourceIndexData.movieToSourceIdentifiers,
                rankBySourceIdentifier: sourceIndexData.rankBySourceIdentifier,
                latestPodcastDateBySourceIdentifier: sourceIndexData.latestPodcastDateBySourceIdentifier,
                latestGroupKeyBySourceIdentifier: sourceIndexData.latestGroupKeyBySourceIdentifier
            )
            guard !sectionMovies.isEmpty else { continue }
            sections.append(
                CollectionSection(
                    id: "source-\(source.identifier)",
                    title: source.name,
                    subtitle: sourceSubtitle(source),
                    sourceIdentifier: source.identifier,
                    isRankedList: source.isRankedList,
                    movies: Array(sectionMovies.prefix(25)),
                    headerSearchMovieIDs: nil,
                    group: .core
                )
            )
        }
        sections += CollectionSection.collapsingSeries(userLists)

        return CatalogSnapshot(
            sections: sections,
            movieToSourceIdentifiers: sourceIndexData.movieToSourceIdentifiers,
            sourceNameByIdentifier: sourceNameByIdentifier
        )
    }

    private func buildSourceIndexData(modelContext: ModelContext?) -> SourceIndexData {
        guard let modelContext else {
            return SourceIndexData(
                movieToSourceIdentifiers: [:],
                rankBySourceIdentifier: [:],
                latestPodcastDateBySourceIdentifier: [:],
                latestGroupKeyBySourceIdentifier: [:]
            )
        }

        var movieToSourceIdentifiers: [String: Set<String>] = [:]
        var rankBySourceIdentifier: [String: [String: Int]] = [:]
        var latestPodcastDateBySourceIdentifier: [String: [String: Date]] = [:]
        var latestGroupKeyBySourceIdentifier: [String: [String: String]] = [:]
        var positionByUserList: [String: [String: Double]] = [:]

        let descriptor = FetchDescriptor<MovieData>()
        let movieDataList = (try? modelContext.fetch(descriptor)) ?? []

        for movieData in movieDataList {
            guard movieData.modelContext != nil else { continue }
            let movieIdentifier = movieData.id
            var sourceIdentifiers = movieToSourceIdentifiers[movieIdentifier, default: Set<String>()]

            for content in movieData.sourceContents ?? [] {
                guard let source = content.source else { continue }
                let sourceIdentifier = source.identifier
                sourceIdentifiers.insert(sourceIdentifier)

                if source.isLocalList {
                    let known = positionByUserList[sourceIdentifier]?[movieIdentifier] ?? .infinity
                    positionByUserList[sourceIdentifier, default: [:]][movieIdentifier] = min(known, content.position)
                    continue
                }

                if let rank = content.rank {
                    rankBySourceIdentifier[sourceIdentifier, default: [:]][movieIdentifier] = rank
                }

                if source.type == "podcast" || LatestPodcastPicker.allowsMultipleEntries(sourceIdentifier: sourceIdentifier) {
                    recordLatestEntry(
                        sourceIdentifier: sourceIdentifier,
                        movieIdentifier: movieIdentifier,
                        date: LatestPodcastPicker.entryDate(
                            sourceIdentifier: sourceIdentifier,
                            sourceDate: content.sourceDate,
                            episodePublishDate: content.podcastEpisode?.publishDate,
                            discoveredAt: content.discoveredAt
                        ),
                        groupKey: ClosetPicksSource.episodeGroupKey(
                            sourceUrl: content.sourceUrl,
                            sourceTitle: content.sourceTitle
                        ) ?? content.sourceUrl,
                        dates: &latestPodcastDateBySourceIdentifier,
                        groupKeys: &latestGroupKeyBySourceIdentifier
                    )
                }
            }

            for dataSource in movieData.dataSources ?? [] {
                guard let source = dataSource.dataSource else { continue }
                let sourceIdentifier = source.identifier
                sourceIdentifiers.insert(sourceIdentifier)

                if let rank = dataSource.rank {
                    rankBySourceIdentifier[sourceIdentifier, default: [:]][movieIdentifier] = rank
                }

                if source.type == "podcast" || LatestPodcastPicker.allowsMultipleEntries(sourceIdentifier: sourceIdentifier) {
                    recordLatestEntry(
                        sourceIdentifier: sourceIdentifier,
                        movieIdentifier: movieIdentifier,
                        date: LatestPodcastPicker.entryDate(
                            sourceIdentifier: sourceIdentifier,
                            sourceDate: nil,
                            episodePublishDate: dataSource.podcastEpisode?.publishDate,
                            discoveredAt: LatestPodcastPicker.allowsMultipleEntries(sourceIdentifier: sourceIdentifier)
                                ? dataSource.lastUpdated
                                : nil
                        ),
                        groupKey: ClosetPicksSource.episodeGroupKey(
                            sourceUrl: dataSource.sourceUrl,
                            sourceTitle: dataSource.sourceTitle
                        ) ?? dataSource.sourceUrl,
                        dates: &latestPodcastDateBySourceIdentifier,
                        groupKeys: &latestGroupKeyBySourceIdentifier
                    )
                }
            }

            movieToSourceIdentifiers[movieIdentifier] = sourceIdentifiers
        }

        return SourceIndexData(
            movieToSourceIdentifiers: movieToSourceIdentifiers,
            rankBySourceIdentifier: rankBySourceIdentifier,
            latestPodcastDateBySourceIdentifier: latestPodcastDateBySourceIdentifier,
            latestGroupKeyBySourceIdentifier: latestGroupKeyBySourceIdentifier,
            positionByUserList: positionByUserList
        )
    }

    private func sourceSubtitle(_ source: SourceSummary) -> String? {
        if ClosetPicksSource.sortsByRecency(source.identifier) {
            return nil
        }
        if source.isRankedList {
            return "Ranked list"
        }
        if source.type == "podcast" {
            return "Podcast collection"
        }
        return nil
    }

    private func moviesForSource(
        _ source: SourceSummary,
        allMovies: [String: Movie],
        movieToSourceIdentifiers: [String: Set<String>],
        rankBySourceIdentifier: [String: [String: Int]],
        latestPodcastDateBySourceIdentifier: [String: [String: Date]],
        latestGroupKeyBySourceIdentifier: [String: [String: String]]
    ) -> [Movie] {
        let movieIdentifiers = movieToSourceIdentifiers
            .compactMap { movieIdentifier, sourceIdentifiers in
                sourceIdentifiers.contains(source.identifier) ? movieIdentifier : nil
            }

        var sectionMovies = movieIdentifiers.compactMap { allMovies[$0] }
        guard !sectionMovies.isEmpty else { return [] }

        if source.type == "podcast" || ClosetPicksSource.sortsByRecency(source.identifier) {
            let dates = latestPodcastDateBySourceIdentifier[source.identifier] ?? [:]
            let groupKeys = latestGroupKeyBySourceIdentifier[source.identifier] ?? [:]
            let movieByIdentifier = Dictionary(uniqueKeysWithValues: sectionMovies.map { ($0.id, $0) })
            let preferRecency = ClosetPicksSource.sortsByRecency(source.identifier)
            let orderedIds = LatestPodcastPicker.sourceCarouselMovieIds(
                from: sectionMovies.map {
                    LatestPodcastPicker.SourceItem(
                        movieId: $0.id,
                        date: dates[$0.id] ?? $0.podcastEpisode?.publishDate,
                        title: $0.title,
                        recency: ClosetPicksSource.shopCollectionID(from: groupKeys[$0.id])
                    )
                },
                preferRecency: preferRecency
            )
            return uniqueMoviesPreservingOrder(orderedIds.compactMap { movieByIdentifier[$0] })
        }

        if source.isRankedList {
            let ranks = rankBySourceIdentifier[source.identifier] ?? [:]
            sectionMovies.sort { lhs, rhs in
                let leftRank = ranks[lhs.id]
                let rightRank = ranks[rhs.id]
                switch (leftRank, rightRank) {
                case let (l?, r?):
                    return l == r
                        ? lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
                        : l < r
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
                }
            }
        } else {
            sectionMovies.sort { lhs, rhs in
                lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
        }

        let saved = sectionMovies.filter(\.isSaved)
        let toComplete = sectionMovies.filter { isToCompleteMovie($0) && !$0.isSaved }
        let remaining = sectionMovies.filter { !$0.isSaved && !isToCompleteMovie($0) }
        return uniqueMoviesPreservingOrder(saved + toComplete + remaining)
    }

    private func buildLatestPodcastMovies(
        movies: [Movie],
        latestPodcastDateBySourceIdentifier: [String: [String: Date]],
        latestGroupKeyBySourceIdentifier: [String: [String: String]],
        preferredSourceIdentifiers: Set<String>,
        movieToSourceIdentifiers: [String: Set<String>]
    ) -> (carousel: [Movie], searchIDs: [String]) {
        let movieByIdentifier = Dictionary(uniqueKeysWithValues: movies.map { ($0.id, $0) })
        var entries: [LatestPodcastPicker.Entry] = []
        let groupKeys = latestGroupKeyBySourceIdentifier
        for (sourceIdentifier, dateByMovie) in latestPodcastDateBySourceIdentifier {
            if !preferredSourceIdentifiers.isEmpty,
               !preferredSourceIdentifiers.contains(sourceIdentifier) {
                continue
            }
            for (movieIdentifier, date) in dateByMovie {
                guard movieByIdentifier[movieIdentifier] != nil else { continue }
                if !preferredSourceIdentifiers.isEmpty {
                    guard let sourceIdentifiers = movieToSourceIdentifiers[movieIdentifier],
                          sourceIdentifiers.contains(sourceIdentifier) else {
                        continue
                    }
                }
                entries.append(
                    LatestPodcastPicker.Entry(
                        movieId: movieIdentifier,
                        date: date,
                        sourceIdentifier: sourceIdentifier,
                        groupKey: groupKeys[sourceIdentifier]?[movieIdentifier]
                    )
                )
            }
        }
        let carouselIds = LatestPodcastPicker.carouselMovieIds(from: entries)
        let searchIDs = LatestPodcastPicker.recentMovieIds(from: entries)
        return (
            carouselIds.compactMap { movieByIdentifier[$0] },
            searchIDs
        )
    }

    private func recordLatestEntry(
        sourceIdentifier: String,
        movieIdentifier: String,
        date: Date?,
        groupKey: String?,
        dates: inout [String: [String: Date]],
        groupKeys: inout [String: [String: String]]
    ) {
        guard let date else { return }
        let currentSourceDate = dates[sourceIdentifier]?[movieIdentifier]
        if currentSourceDate == nil || currentSourceDate! < date {
            dates[sourceIdentifier, default: [:]][movieIdentifier] = date
            let trimmedKey = groupKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedKey.isEmpty {
                groupKeys[sourceIdentifier, default: [:]][movieIdentifier] = trimmedKey
            }
        }
    }

    private func isToCompleteMovie(_ movie: Movie) -> Bool {
        movie.podcastEpisode != nil
            && (movie.isListened || movie.isRewatched)
            && movie.isListened != movie.isRewatched
    }

    private func uniqueMoviesPreservingOrder(_ movies: [Movie]) -> [Movie] {
        var seen: Set<String> = []
        return movies.filter { seen.insert($0.id).inserted }
    }
}
