// swift-tools-version: 5.9
import Foundation
import PackageDescription

let packageDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let staticXCFrameworkPath = "Vendor/OcPlayerCore.xcframework"
let hasStaticXCFramework = FileManager.default.fileExists(
    atPath: packageDirectory.appendingPathComponent(staticXCFrameworkPath).path
)

var targets: [Target] = []
var coreDependencies: [Target.Dependency] = []
var coreLinkerSettings: [LinkerSetting] = []

if hasStaticXCFramework {
    targets.append(.binaryTarget(name: "OcPlayerCoreFFI", path: staticXCFrameworkPath))
    coreDependencies.append("OcPlayerCoreFFI")
    coreLinkerSettings.append(contentsOf: [
        .linkedFramework("Security"),
        .linkedFramework("CoreFoundation"),
        .linkedFramework("SystemConfiguration", .when(platforms: [.macOS])),
        .linkedLibrary("iconv"),
        .linkedLibrary("resolv"),
    ])
}

targets.append(
    .target(
        name: "OcPlayerCore",
        dependencies: coreDependencies,
        linkerSettings: coreLinkerSettings
    )
)
targets.append(
    .testTarget(
        name: "OcPlayerCoreTests",
        dependencies: ["OcPlayerCore"],
        resources: [.copy("Fixtures")]
    )
)

let package = Package(
    name: "OcPlayerCore",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "OcPlayerCore", targets: ["OcPlayerCore"])],
    targets: targets
)
