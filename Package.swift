// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Wenmi", platforms: [.macOS(.v14)],
    products: [.executable(name: "Wenmi", targets: ["WenmiApp"]), .executable(name: "WenmiWorker", targets: ["WenmiWorker"]), .executable(name: "wenmi-cli", targets: ["WenmiCLI"])],
    targets: [
        .target(name: "CPlatform", linkerSettings: [.linkedLibrary("sqlite3"), .linkedLibrary("z")]),
        .target(name: "WenmiCore", dependencies: ["CPlatform"], linkerSettings: [.linkedFramework("PDFKit"), .linkedFramework("AppKit"), .linkedFramework("CoreServices"), .linkedFramework("CoreML"), .linkedFramework("Accelerate"), .linkedFramework("NaturalLanguage")]),
        .executableTarget(name: "WenmiApp", dependencies: ["WenmiCore"]),
        .executableTarget(name: "WenmiWorker", dependencies: ["WenmiCore"]),
        .executableTarget(name: "WenmiCLI", dependencies: ["WenmiCore"]),
        .testTarget(name: "WenmiCoreTests", dependencies: ["WenmiCore"]),
        .testTarget(name: "WenmiAppTests", dependencies: ["WenmiApp", "WenmiCore"])
    ], swiftLanguageVersions: [.v5]
)
