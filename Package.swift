// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SeqDeck",
    platforms: [.macOS(.v14)],
    products: [.library(name: "SeqDeckCore", targets: ["SeqDeckCore"]), .executable(name: "SeqDeck", targets: ["SeqDeckApp"])],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "CEdlib", exclude: ["LICENSE", "README.md"], publicHeadersPath: "include"),
        .target(name: "CKsw2", exclude: ["LICENSE.txt", "README.md"], publicHeadersPath: "include"),
        .target(name: "SeqDeckCore", dependencies: ["CSQLite", "CEdlib", "CKsw2"], resources: [.process("Enzymes.tsv")]),
        .executableTarget(name: "SeqDeckApp", dependencies: ["SeqDeckCore"]),
        .testTarget(name: "SeqDeckCoreTests", dependencies: ["SeqDeckCore", "CSQLite"]),
        .testTarget(name: "SeqDeckAppTests", dependencies: ["SeqDeckApp", "SeqDeckCore", "CSQLite"])
    ],
    swiftLanguageVersions: [.v5],
    cxxLanguageStandard: .cxx11
)
