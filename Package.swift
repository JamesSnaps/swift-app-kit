// swift-tools-version: 6.2
// swift-app-kit: plumbing shared by the family's iOS apps. Three libraries:
//
//   AutheliaKit: sign-in against Authelia's OpenID Connect provider (PKCE),
//   the signed-in session (one refresh at a time, across processes, with a
//   back-off), and the Keychain token store.
//
//   CacheKit: pictures from the app's server kept on disk (ImageCache), fetched
//   once through the app's own API client and trimmed to a budget.
//
//   DownloadKit: background downloads (URLSession background sessions) that
//   resume after a dropped connection, survive the app being relaunched, and
//   land where the app asked; plus storage accounting for a download limit.
//
// `swift test` runs on macOS; the iOS-only parts (WebAuthenticator) are built
// for the simulator in CI.
import PackageDescription

let package = Package(
    name: "swift-app-kit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "AutheliaKit", targets: ["AutheliaKit"]),
        .library(name: "CacheKit", targets: ["CacheKit"]),
        .library(name: "DownloadKit", targets: ["DownloadKit"]),
    ],
    targets: [
        .target(name: "AutheliaKit"),
        .testTarget(name: "AutheliaKitTests", dependencies: ["AutheliaKit"]),
        .target(name: "CacheKit"),
        .testTarget(name: "CacheKitTests", dependencies: ["CacheKit"]),
        .target(name: "DownloadKit"),
        .testTarget(name: "DownloadKitTests", dependencies: ["DownloadKit"]),
    ]
)
