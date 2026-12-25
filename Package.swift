// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LogiMap",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "LogiMapKit"),
        .executableTarget(name: "LogiMap", dependencies: ["LogiMapKit"]),
        .testTarget(name: "LogiMapKitTests", dependencies: ["LogiMapKit"]),
    ]
)
