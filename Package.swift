// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "JadooKeyboard",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "JadooKeyboard",
            path: "Sources/JadooKeyboard"
        )
    ]
)
