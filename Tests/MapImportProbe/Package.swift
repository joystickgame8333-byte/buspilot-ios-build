// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MapImportProbe",
    dependencies: [.package(url: "https://github.com/weichsel/ZIPFoundation", exact: "0.9.20")],
    targets: [
        .systemLibrary(name: "SQLite3", path: "SQLite3", pkgConfig: "sqlite3"),
        .systemLibrary(name: "zlib", path: "zlib", pkgConfig: "zlib"),
        .executableTarget(name: "MapImportProbe", dependencies: [
            "SQLite3", "zlib", .product(name: "ZIPFoundation", package: "ZIPFoundation")
        ], path: "Sources")
    ]
)
