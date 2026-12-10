import Foundation

/// Builds the Sources & Lists rows for movie details from both source schemas.
///
/// Local intake and bootstrap write a podcast into both `SourceContent` (new)
/// and `MovieDataSource` (legacy). Min Cloud only writes the new schema, and a
/// full reconcile used to delete new-schema podcast rows that were not on the
/// remote catalog while leaving their legacy twins. When a movie still had any
/// other new-schema source, the detail UI used to show only that schema and
/// hide the stranded legacy podcast. Merging by identifier closes that gap for
/// existing stores; catalog sync itself must stay additive.
enum MovieDetailSourceMerge {
    struct SourceContent: Equatable {
        let id: String
        let sourceIdentifier: String
        let sourceName: String
        let sourceType: String
        let isRankedList: Bool
        let rank: Int?
        let sourceTitle: String?
        let sourceUrl: String?
        let podcastEpisode: PodcastEpisode?
    }

    struct LegacySource: Equatable {
        let sourceName: String
        let sourceIdentifier: String
        let sourceType: String
        let isRankedList: Bool
        let rank: Int?
        let sourceTitle: String?
        let sourceUrl: String?
        let podcastEpisode: PodcastEpisode?
    }

    /// One row per source identifier. New-schema rows win the slot; a legacy
    /// twin can still fill in a missing episode, title or URL. Legacy-only
    /// identifiers become new rows so they appear alongside the rest.
    static func merged(
        sourceContents: [SourceContent],
        legacySources: [LegacySource]
    ) -> [SourceContent] {
        var bestByIdentifier: [String: SourceContent] = [:]
        var scoreByIdentifier: [String: Int] = [:]

        for content in sourceContents {
            let identifier = normalizedIdentifier(content.sourceIdentifier)
            guard !identifier.isEmpty else { continue }
            let score = sourceContentScore(content)
            if let existingScore = scoreByIdentifier[identifier], existingScore >= score {
                continue
            }
            scoreByIdentifier[identifier] = score
            bestByIdentifier[identifier] = content
        }

        for legacy in legacySources {
            let identifier = normalizedIdentifier(legacy.sourceIdentifier)
            guard !identifier.isEmpty else { continue }
            if let existing = bestByIdentifier[identifier] {
                bestByIdentifier[identifier] = enriching(existing, with: legacy)
                continue
            }
            bestByIdentifier[identifier] = sourceContent(from: legacy)
        }

        return bestByIdentifier.values.sorted {
            let lhsIsPodcast = $0.sourceType.lowercased() == "podcast" || $0.podcastEpisode != nil
            let rhsIsPodcast = $1.sourceType.lowercased() == "podcast" || $1.podcastEpisode != nil
            if lhsIsPodcast != rhsIsPodcast {
                return lhsIsPodcast && !rhsIsPodcast
            }
            return $0.sourceName.localizedCaseInsensitiveCompare($1.sourceName) == .orderedAscending
        }
    }

    static func normalizedIdentifier(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func sourceContentScore(_ content: SourceContent) -> Int {
        var score = 0
        if content.rank != nil { score += 2 }
        if hasText(content.sourceTitle) { score += 1 }
        if hasText(content.sourceUrl) { score += 1 }
        if content.podcastEpisode != nil { score += 1 }
        return score
    }

    private static func enriching(_ content: SourceContent, with legacy: LegacySource) -> SourceContent {
        SourceContent(
            id: content.id,
            sourceIdentifier: content.sourceIdentifier,
            sourceName: preferredName(content.sourceName, legacy.sourceName, fallback: content.sourceIdentifier),
            sourceType: preferredType(content.sourceType, legacy: legacy),
            isRankedList: content.isRankedList || legacy.isRankedList,
            rank: content.rank ?? legacy.rank,
            sourceTitle: preferredText(content.sourceTitle, legacy.sourceTitle),
            sourceUrl: preferredText(content.sourceUrl, legacy.sourceUrl),
            podcastEpisode: content.podcastEpisode ?? legacy.podcastEpisode
        )
    }

    private static func sourceContent(from legacy: LegacySource) -> SourceContent {
        let identifier = legacy.sourceIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = legacy.sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return SourceContent(
            id: "legacy|\(identifier)",
            sourceIdentifier: identifier,
            sourceName: name.isEmpty ? identifier : name,
            sourceType: preferredType(legacy.sourceType, legacy: legacy),
            isRankedList: legacy.isRankedList,
            rank: legacy.rank,
            sourceTitle: legacy.sourceTitle,
            sourceUrl: legacy.sourceUrl,
            podcastEpisode: legacy.podcastEpisode
        )
    }

    private static func preferredType(_ sourceType: String, legacy: LegacySource) -> String {
        let trimmed = sourceType.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return legacy.podcastEpisode != nil ? "podcast" : "list"
    }

    private static func preferredName(_ primary: String, _ secondary: String, fallback: String) -> String {
        let first = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !first.isEmpty { return first }
        let second = secondary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !second.isEmpty { return second }
        return fallback
    }

    private static func preferredText(_ primary: String?, _ secondary: String?) -> String? {
        if hasText(primary) { return primary }
        if hasText(secondary) { return secondary }
        return primary ?? secondary
    }

    private static func hasText(_ value: String?) -> Bool {
        guard let value else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
