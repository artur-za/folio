// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Folio",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(name: "Folio", resources: [.copy("Resources/Starter")]),
        .testTarget(name: "FolioTests", dependencies: ["Folio"])
    ],
    swiftLanguageModes: [.v5]
)
