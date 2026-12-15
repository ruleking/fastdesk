// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "fastdesk",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "fastdesk", path: "Sources/fastdesk")
    ]
)
