// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WatchedItCore",
    platforms: [
        .iOS(.v17),
        .tvOS(.v17)
    ],
    products: [
        .library(
            name: "WatchedItCore",
            targets: ["WatchedItCore"]
        )
    ],
    dependencies: [
        .package(path: "LetterboxdKit")
    ],
    targets: [
        .target(
            name: "WatchedItCore",
            dependencies: ["LetterboxdKit"],
            path: "WatchedIt",
            sources: [
                "AppDataBootstrapper.swift",
                "BootstrapDataService.swift",
                "CloudKitManager.swift",
                "DeltaInFlightSource.swift",
                "ImageCache.swift",
                "ListPreferences.swift",
                "LocalDatabaseManager.swift",
                "LocalDatabaseManager+Lists.swift",
                "Movie.swift",
                "MovieDataModel.swift",
                "MovieDataService.swift",
                "MovieModel.swift",
                "PodcastEpisodeIntakeService.swift",
                "PodcastAppPreferences.swift",
                "MinCloudSettings.swift",
                "RewatchablesCategories.swift",
                "Services/LetterboxdLibrary.swift",
                "Services/LetterboxdLinks.swift",
                "Services/MinCloudClient.swift",
                "Services/MinCloudCatalogSync.swift",
                "Services/MinCloudLibrarySync.swift",
                "Services/MinCloudListSync.swift",
                "Services/MovListJournal.swift",
                "StreamingPreferences.swift",
                "ThemeManager.swift",
                "TitleCleaner.swift",
                "OscarAwards.swift",
                "PhysicalMedia.swift",
                "PhysicalPurchase.swift",
                "TheatricalRun.swift"
            ],
            resources: [
                .process("physical_media.json")
            ]
        )
    ]
)
