// swift-tools-version: 6.0
import PackageDescription

var packageDependencies: [Package.Dependency] = []
var coreDependencies: [Target.Dependency] = []

// Apple platforms use the built-in CryptoKit, so the app itself has no third-party code.
// swift-crypto offers the same API and is only needed to run the tests on Linux.
#if os(Linux)
packageDependencies.append(.package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0"))
coreDependencies.append(.product(name: "Crypto", package: "swift-crypto"))
#endif

let package = Package(
    name: "BackupCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "BackupCore", targets: ["BackupCore"])],
    dependencies: packageDependencies,
    targets: [
        .target(name: "BackupCore", dependencies: coreDependencies),
        .testTarget(name: "BackupCoreTests", dependencies: ["BackupCore"]),
    ],
    swiftLanguageModes: [.v6]
)
