# swift-app-kit

Plumbing shared by a family of small iOS apps, so it's written and fixed once instead of copied into each app. It has two libraries, `AutheliaKit` for signing in and `CacheKit` for keeping the server's pictures on the phone, and one script, `scripts/testflight.sh`, for sending a build to TestFlight.

## AutheliaKit

Sign-in for an iOS app against [Authelia](https://www.authelia.com)'s OpenID Connect provider, as a native app should do it (authorisation code with PKCE, RFC 8252):

- `OIDCClient`, `OIDCConfig`, `TokenSet` and `OIDCError`: discovery, the authorisation URL, swapping the code for tokens, and refreshing.
- `AuthSession`: the signed-in session. It hands out a fresh access token to every request and refreshes in one place: one refresh however many requests find the token expired, shared safely with the app's extensions, and backed off when the server keeps refusing (see below).
- `TokenProvider`: what an app's API client asks for tokens. `AuthSession` is one.
- `WebAuthenticator`: shows the sign-in page in `ASWebAuthenticationSession` and returns the redirect (iOS only).
- `KeychainTokenStore`: where the tokens live, under a service, account and optional access group that the app chooses. `Keychain` has the small read, write and delete helpers it uses, for an app's other items. `InMemoryTokenStore` is for tests.

It holds no server names, client ids, team ids or bundle ids. Each app passes its own.

### Using it

Add the package to the app's Core package and its `project.yml`, pinned to an exact version, and depend on the `AutheliaKit` product. Then, in the app:

```swift
import AutheliaKit

extension OIDCConfig {
    static let myApp = OIDCConfig(issuer: URL(string: "https://auth.example.com")!,
                                  clientId: "my-app", redirectURI: "myapp://auth/callback")
}

let store = KeychainTokenStore(service: "com.example.myapp",
                               accessGroup: Keychain.accessGroup(infoPlistKey: "MyAppKeychainGroup"))
let auth = AuthSession(oidc: OIDCClient(config: .myApp), store: store)

try await auth.signIn { url in try await WebAuthenticator.present(url, callbackScheme: "myapp") }
let token = try await auth.accessToken()   // nil: signed out
```

The app's API client takes `any TokenProvider` and follows its contract: ask `accessToken()` before each request (nil means signed out); on a 401, call `refresh(after:)` with the rejected token and retry once with the answer (nil means signed out); a second 401 means signed out. Endpoints, errors and what counts as "signed out" (a 401, Authelia's HTML login page) stay in the app.

The access group comes from the Info.plist, set from `$(AppIdentifierPrefix)…` in the build, and the app and its extensions all list it under `keychain-access-groups`. A build without the group (an unsigned local build) still works: the tokens stay in the app's own group and only the extensions go without.

### Moving an app onto it without signing anyone out

A Keychain item is found by its class, service, account and access group, and `TokenSet` is stored as the same JSON (`accessToken`, `refreshToken`, `expiresAt`) as the copies this replaces. So pass `KeychainTokenStore` exactly the service, account (`tokens` unless the app used another) and group the app used before, and the same accessibility if it wasn't the default. Tokens saved before an app had a shared group are moved into the group on first load. The tests in `TokenStoreTests` pin all of this.

### Refreshing safely

- Authelia rotates refresh tokens, so a spent refresh token is refused. `AuthSession` is an actor and runs one refresh at a time; requests that arrive meanwhile wait for it.
- The app and its extensions are separate processes sharing the stored tokens. Before refreshing, the session reads the store, and if another process has saved a newer pair, it uses that pair. If the server says the refresh token was already used (`invalid_grant`), it waits up to a second for the pair the other process is saving, and signs out only if none arrives.
- If a refresh fails some other way, it waits before asking again (15 s, doubling, at most 10 minutes), and requests fail straight away meanwhile. After three refusals in a row (the server answered, but not with tokens) it signs out. Being offline, a 429 or a 502 to 504 only waits.

## CacheKit

`ImageCache` keeps the pictures an app's server sends (covers, photos, thumbnails) on disk, so screens draw them with no signal and widgets can read the same folder.

- Keyed by the picture's path as the server's JSON gives it, query string included. A file is named by the path's SHA-256, so any path is a safe file name.
- Fetched once through a closure the app passes in, which is normally its own API client: the request carries the token and goes through the client's 401 handling. Several asks for the same picture at once make one request, and a failed fetch keeps nothing.
- When the folder grows past its budget (300 MB unless the app says otherwise), the least recently used pictures go first.

```swift
import CacheKit

let images = ImageCache(directory: folder.appendingPathComponent("Images"), budgetBytes: 100_000_000) { path in
    try await api.data(path)      // the app's client: bearer token, refresh once on a 401
}
let data = try await images.data(for: "/covers/12")          // from disk, or fetched and kept
let offline = await images.cachedData(for: "/covers/12")     // disk only, or nil
await images.removeAll()                                      // signing out
```

It doesn't cache the server's JSON. That stays in each app, because what an app needs from it differs too much: one keeps a SQLite database shared with its extensions and an outbox of changes made offline, another only the last copy of a few documents.

## scripts/testflight.sh

Archives an app's Release build and uploads it to App Store Connect for TestFlight. It's a POSIX shell script for macOS with Xcode, and it holds nothing about any app: each app passes its scheme, its project and the name of its key file.

```sh
# From the app's repo, with the Xcode project (or XcodeGen's project.yml) in ios/:
path/to/swift-app-kit/scripts/testflight.sh --project-dir ios --scheme MyApp --app myapp
UPLOAD=0 …      # archive and export an App Store .ipa only
DRY_RUN=1 …     # generate the project, read the team, print the commands, archive nothing
```

`--help` lists every option. What it does, in order:

- `cd` to `--project-dir` (default: the current folder) and runs `xcodegen generate` if there's a `project.yml` (`XCODEGEN=0` skips it).
- Reads the App Store Connect API key's ids from `~/.appstoreconnect/<app>.env`, or from the file `ASC_ENV` names. The file sets `ASC_KEY_ID` and `ASC_ISSUER_ID`, and the key itself is at `~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8` (or `ASC_KEY_PATH`). Signing and upload then use the key, not the account signed in to Xcode: since Xcode 27.1, xcodebuild doesn't see that account and fails with "No Accounts", or signs with a wildcard profile that has no Push or App Group. Keys are team-wide, so a team's apps can share one key. Without the file it warns and falls back to Xcode's account.
- Takes the team from the app: `TEAM_ID` if set, otherwise `DEVELOPMENT_TEAM` from the project's Release build settings (`xcodebuild -showBuildSettings`). It stops if the scheme's targets name different teams. When it re-sends an existing archive, it uses the archive's own team.
- Archives with `-allowProvisioningUpdates` and build number `yyyymmddHHMM` (UTC), so every upload is newer than the last. `BUILD` overrides it. The version stays the app's own `MARKETING_VERSION`.
- Writes `ExportOptions-<method>.plist` and exports, uploading unless `UPLOAD=0`. Archives, exports and options go in `build/` inside the project folder, or in `--build-dir` (an app whose web build scans the whole repo can keep Xcode's output elsewhere).
- Puts `/usr/bin` and `/bin` first on `PATH`, because Xcode's export copies with whichever `rsync` comes first, and Homebrew's 3.x breaks it ("Copy failed").

Also:

- `ARCHIVE=<path>` uploads (or exports) an archive made earlier, without building.
- `ADHOC=1` exports an ad hoc `.ipa` (method `release-testing`) for devices registered with the team, such as children under 13 who can't use TestFlight. Each build runs for a year, until its profile expires. iOS opens an ad hoc app only with Developer Mode on.
- `INSTALL="<device name or UDID>"`, with `ADHOC=1` or `UPLOAD=0`, installs the exported app on a device plugged in by cable with `devicectl`. If that fails (Developer Mode off), it tries Apple Configurator's `cfgutil`, which can put a first copy on but won't replace one.

In GitHub Actions, on a self-hosted Mac runner that has the key (never on a pull request: that would run a branch's code with the signing key), check out this repo at a tag next to the app's:

```yaml
on:
  push:
    branches: [main]
    paths: ['ios/**', '!ios/**/*.md']
  workflow_dispatch:

jobs:
  testflight:
    runs-on: [self-hosted, macOS, testflight]
    steps:
      - uses: actions/checkout@v4
      - uses: actions/checkout@v4
        with:
          repository: <owner>/swift-app-kit
          ref: 1.2.0
          path: .swift-app-kit
          persist-credentials: false
      - run: .swift-app-kit/scripts/testflight.sh --project-dir ios --scheme MyApp --app myapp
```

## Testing

```sh
swift test                                   # macOS: everything but the Keychain tests
xcodebuild test -scheme swift-app-kit-Package -destination "platform=iOS Simulator,name=iPhone 17 Pro"
cd TestHost && xcodegen generate && xcodebuild test -project KeychainTestHost.xcodeproj \
  -scheme KeychainTestHost -destination "platform=iOS Simulator,name=iPhone 17 Pro"
```

CacheKit's tests run with `swift test` and on the simulator. AutheliaKit's tests are the apps' own, merged (the API-client ones run through a minimal client in `Stubs.swift`), plus a check that twenty requests for an expired token cause one refresh. `TokenStoreTests` is new: it pins the stored format and the Keychain behaviour above, including a real shared group.

The Keychain tests need a process that may use the Keychain. A package's test bundle on the simulator has no entitlements, and `swift test` on macOS would use the login keychain, which can stop to ask for a password. So they're skipped there, and say why. `TestHost` is a do-nothing app that hosts them on the simulator, entitled to a second, shared group so the shared-group path runs for real. CI runs all three, on GitHub-hosted macOS runners only, and checks `scripts/` with ShellCheck and a dry run of `testflight.sh`'s options on Linux.

## Where it came from

The same sign-in code had been copied into several apps and had drifted apart. The copies were compared line by line before this package was written. The base is the copy that handles an extension refreshing at the same moment as the app: on `invalid_grant` it waits briefly for the pair the other process is saving instead of signing out, where the other copies signed out at once and could sign the app and its extensions out together. Options exist for what only some apps needed (a shared access group, an Info.plist group key, `accessibility:`), and each app keeps its own server, client, Keychain names, API client and anything else that's specific to it.

## Versions

Swift tools 6.2, iOS 26 and macOS 26, the same as the apps. Apps pin an exact version, so a change here reaches an app only when it bumps the version.
