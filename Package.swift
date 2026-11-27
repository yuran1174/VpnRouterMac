// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "VpnRouterMac",
    platforms: [.macOS(.v12)],
    targets: [
        .executableTarget(
            name: "VpnRouterMac",
            path: "Sources/VpnRouterMac"
        )
    ]
)
