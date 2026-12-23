// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "MiniMail",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "MiniMail", path: "Sources/MiniMail")
    ]
)
