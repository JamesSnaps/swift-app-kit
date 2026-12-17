# swift-app-kit

Plumbing shared by a family of small iOS apps, so it's written and fixed once instead of copied into each app. It has three libraries, `AutheliaKit` for signing in, `CacheKit` for keeping the server's pictures on the phone and `DownloadKit` for background downloads, and one script, `scripts/testflight.sh`, for sending a build to TestFlight.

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
- If a refresh fails some other way, it waits before asking again (15 s, doubling, at most 10 minutes), and requests fail straight away meanwhile. A good refresh clears the wait and the counts. It signs out in only two cases (since 1.3.2; before that, a run of 500s signed people out):
  - three clear refusals: a 400 or 401 whose JSON `error` is `invalid_request`, `invalid_client`, `unauthorized_client`, `unsupported_grant_type` or `invalid_scope`. The code is taken from the JSON, never from the wording of a message.
  - a day of the server answering with errors: no good refresh for 24 hours since the first failure a server answered (any HTTP status), at least 10 answered failures in that time, and the latest one answered too. This stops a sign-in the server keeps answering with `server_error` from waiting for ever. Being offline never counts: a day offline and then one 502 on reconnecting doesn't sign out, and nor do a few failures spread over a day.

  Anything else only waits: any 5xx (including `server_error` and `temporarily_unavailable`), a 429, being offline, or an answer that isn't the server's JSON, such as a Wi-Fi sign-in page.
- Signing out while a refresh is on its way drops that refresh's answer: it isn't saved and isn't kept, so the person who signed out stays signed out (since 1.3.1).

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

## DownloadKit

`DownloadManager` downloads files in a background `URLSession`, so they carry on while the app is suspended or closed, and puts each one where the app asked. It knows nothing about what the files are: the app gives each download an id, a URL, a destination and its own notes.

- One session per manager. It's a background session with `sessionSendsLaunchEvents` on and `isDiscretionary` off, since a discretionary download can wait for hours. The app chooses the identifier, the shared container and the network rules. Each request can also forbid expensive networks (cellular, a hotspot), Low Data Mode or cellular altogether (`allowsCellularAccess: false`, the strict one), because a background session's configuration is fixed once it's made. That's how an "only on Wi‑Fi" switch, or a "start it anyway" tap, works.
- One task per file, and the task's `taskDescription` is the download's id. Every record is kept on disk, and a finished task is matched to its record by that id, never by anything in memory. So an app relaunched in the background, before any screen exists, still puts the file in the right place. The file is moved before `didFinishDownloadingTo` returns, because iOS deletes the temporary file afterwards. It's moved beside its place first, then put in place and its record marked finished in one step, and only if the record still wants that task's file: a pause or cancel racing the finish never leaves a file with no record, or a finished file marked paused. Destinations are relative to the manager's files folder, so they survive an update moving the app's container.
- A response that isn't 2xx is never kept as the file. A 401, 403 or 410 asks the app for a fresh URL (signed links expire) and starts that file again, because resume data would ask with the old URL. Other refusals (a 416, a 5xx) are retried a few times, with a short back-off, from the beginning: once an error page has answered a resumed request, the partial file its resume data points at has gone.
- A 2xx that isn't the file isn't kept either: a `text/html` page (a sign-in page after a redirect) unless the request sets `acceptsHTML`, or, when the answer has no Content-Length, a body whose size isn't the request's `expectedBytes`. With a Content-Length, URLSession has checked the body against it, and what came is trusted.
- A download that stops as failed counts it in `failures` (cleared when it finishes), for an app that tries failed downloads again later with a back-off of its own.
- A dropped connection keeps the resume data URLSession gives and carries on from there. The server must send `ETag` or `Last-Modified` and accept byte ranges. Pausing keeps resume data too.
- At launch the manager reconnects to the tasks iOS kept. A record whose task has gone, because the app was force-quit or the session is new, is started again from its resume data. A task with no record is cancelled, unless the records file couldn't be read: then it's kept aside (`<identifier>.damaged.json`) and nothing is cancelled. Records written by older or newer versions still read.
- The records are written in the order they changed, so an older snapshot never lands on disk after a newer one.
- `events` is an `AsyncStream` of progress, finished, paused, resumed, failed and removed. Up to 2000 wait for a listener; past that the oldest go, whatever they are. Everything in it is also in `items()`, so an app that wasn't listening, or fell behind, loses nothing by reading them again. The stream finishes when the manager is invalidated.

`DownloadStorage` and `StorageBudget` do the accounting for a download limit. They give the size of a file or folder, usage by folder, and the free space for things the person asked for (`volumeAvailableCapacityForImportantUsage`). They also make folders that stay out of backups and can be read after the first unlock, and work out how many bytes have to go before a new download fits under a limit while leaving some space free on the device. Which files go is the app's choice.

```swift
import DownloadKit

let downloads = DownloadManager(
    configuration: .init(identifier: "com.example.myapp.downloads", sharedContainerIdentifier: nil),
    filesDirectory: support.appendingPathComponent("Downloads"),
    stateDirectory: support.appendingPathComponent("DownloadState"),
    refreshURL: { item in await api.freshLink(for: item.request.userInfo) })   // nil: let it fail

Task { for await event in downloads.events { … } }
downloads.start(DownloadRequest(id: "book-12/1", url: signedURL, destination: "book-12/1.mp3",
                                expectedBytes: 41_000_000, group: "book-12",
                                allowsExpensiveNetworkAccess: false))
await downloads.pause("book-12/1"); downloads.resume("book-12/1"); downloads.cancel(group: "book-12")

let budget = StorageBudget(limit: 5_000_000_000, reserve: 1_000_000_000)
let toFree = budget.bytesToFree(used: DownloadStorage.size(of: folder), adding: 400_000_000,
                                available: DownloadStorage.availableCapacity(for: folder))
```

The app delegate passes the session's launch events on, and the manager calls the handler once they're all delivered:

```swift
func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                 completionHandler: @escaping () -> Void) {
    _ = downloads.handleEvents(forBackgroundURLSession: identifier, completionHandler: completionHandler)
}
```

Make the managers when the app starts, not when a screen first needs one. iOS may relaunch the app in the background only to deliver a finished download.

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

CacheKit's tests run with `swift test` and on the simulator. DownloadKit's tests run against a small HTTP server on 127.0.0.1 inside the test process (`TestServer`), which answers byte ranges and `If-Range` as a static file server does and can misbehave on purpose. An ordinary session stands in for the background one, since a test process can't be relaunched by iOS. They check that a file lands where it was asked to, that a dropped connection carries on with a `Range` request from URLSession's own resume data, that pausing keeps what came, that an expired link gets a fresh one and an error page is never kept, that retries stop, and that a second manager over the same records (the app relaunched) finishes what the first started. What only a phone can show (a download finishing while the app is suspended or killed, and iOS relaunching it) is for each app to try on a device. AutheliaKit's tests are the apps' own, merged (the API-client ones run through a minimal client in `Stubs.swift`), plus a check that twenty requests for an expired token cause one refresh. `TokenStoreTests` is new: it pins the stored format and the Keychain behaviour above, including a real shared group.

The Keychain tests need a process that may use the Keychain. A package's test bundle on the simulator has no entitlements, and `swift test` on macOS would use the login keychain, which can stop to ask for a password. So they're skipped there, and say why. `TestHost` is a do-nothing app that hosts them on the simulator, entitled to a second, shared group so the shared-group path runs for real. CI runs all three, on GitHub-hosted macOS runners only, and checks `scripts/` with ShellCheck and a dry run of `testflight.sh`'s options on Linux.

## Where it came from

The same sign-in code had been copied into several apps and had drifted apart. The copies were compared line by line before this package was written. The base is the copy that handles an extension refreshing at the same moment as the app: on `invalid_grant` it waits briefly for the pair the other process is saving instead of signing out, where the other copies signed out at once and could sign the app and its extensions out together. Options exist for what only some apps needed (a shared access group, an Info.plist group key, `accessibility:`), and each app keeps its own server, client, Keychain names, API client and anything else that's specific to it.

## Versions

Swift tools 6.2, iOS 26 and macOS 26, the same as the apps. Apps pin an exact version, so a change here reaches an app only when it bumps the version.
