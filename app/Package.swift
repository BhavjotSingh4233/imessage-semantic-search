// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MessageSearch",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "MessageSearch",
            path: "Sources/MessageSearch"
        )
    ]
)
