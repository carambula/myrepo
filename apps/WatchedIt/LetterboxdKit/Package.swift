// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LetterboxdKit",
    platforms: [.iOS(.v17), .tvOS(.v17), .macOS(.v13)],
    products: [.library(name: "LetterboxdKit", targets: ["LetterboxdKit"])],
    dependencies: [
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.21")
    ],
    targets: [
        .target(name: "LetterboxdKit", dependencies: ["ZIPFoundation"]),
        .testTarget(name: "LetterboxdKitTests", dependencies: ["LetterboxdKit", "ZIPFoundation"])
    ]
)
