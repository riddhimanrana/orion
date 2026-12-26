// swift-tools-version: 6.2
import PackageDescription

// Both apps link OrionBridge. Only the Mac app links OrionBridgeLoopback.
let package = Package(
    name: "OrionBridge",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "OrionBridge", targets: ["OrionBridge"]),
        .library(name: "OrionBridgeLoopback", targets: ["OrionBridgeLoopback"])
    ],
    targets: [
        .target(name: "OrionBridge"),
        .target(name: "OrionBridgeLoopback", dependencies: ["OrionBridge"]),
        .testTarget(name: "OrionBridgeTests", dependencies: ["OrionBridge"]),
        .testTarget(name: "OrionBridgeLoopbackTests", dependencies: ["OrionBridge", "OrionBridgeLoopback"])
    ]
)
