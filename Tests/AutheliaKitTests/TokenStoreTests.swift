// Moving an app onto this package mustn't sign anyone out: tokens an earlier
// build saved (the same JSON, under the same service, account and group) have
// to load. The JSON and query tests run everywhere; the Keychain ones need a
// process with a real iOS Keychain, which only the test host app has
// (TestHost/, see the README). Everywhere else they're skipped, and say so.

import Foundation
import Security
import Testing
@testable import AutheliaKit

/// What earlier builds wrote, byte for byte: JSONEncoder's output for TokenSet.
let savedByAnEarlierBuild = #"{"accessToken":"a-1","refreshToken":"r-1","expiresAt":1800000000000}"#
let tokensSavedByAnEarlierBuild = TokenSet(accessToken: "a-1", refreshToken: "r-1", expiresAt: 1_800_000_000_000)

@Suite struct TokenSetFormatTests {
    @Test func tokensSavedByAnEarlierBuildStillDecode() throws {
        #expect(try JSONDecoder().decode(TokenSet.self, from: Data(savedByAnEarlierBuild.utf8)) == tokensSavedByAnEarlierBuild)
        let noRefresh = #"{"accessToken":"a-2"}"#
        #expect(try JSONDecoder().decode(TokenSet.self, from: Data(noRefresh.utf8))
            == TokenSet(accessToken: "a-2", refreshToken: nil, expiresAt: nil))
    }

    @Test func theStoredKeysAreUnchanged() throws {
        let data = try JSONEncoder().encode(tokensSavedByAnEarlierBuild)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["accessToken", "refreshToken", "expiresAt"])
    }

    @Test func expiryLeavesAMargin() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let inTwoMinutes = TokenSet(accessToken: "a", refreshToken: nil, expiresAt: 1_800_000_120_000)
        #expect(!inTwoMinutes.isExpiring(now: now))
        #expect(inTwoMinutes.isExpiring(now: now.addingTimeInterval(61)))
        #expect(!TokenSet(accessToken: "a", refreshToken: nil, expiresAt: nil).isExpiring(now: now))
    }
}

@Suite struct KeychainQueryTests {
    @Test func anItemIsFoundByServiceAccountAndGroup() {
        let q = Keychain.query("svc", "tokens", "TEAM.group")
        #expect(q.count == 4)
        #expect(q[kSecClass as String] as? String == kSecClassGenericPassword as String)
        #expect(q[kSecAttrService as String] as? String == "svc")
        #expect(q[kSecAttrAccount as String] as? String == "tokens")
        #expect(q[kSecAttrAccessGroup as String] as? String == "TEAM.group")
        #expect(Keychain.query("svc", "tokens")[kSecAttrAccessGroup as String] == nil)
    }

    @Test func theStoreKeepsTheNamesItIsGiven() {
        let store = KeychainTokenStore(service: "svc", accessGroup: "TEAM.group")
        #expect(store.service == "svc")
        #expect(store.account == "tokens")
        #expect(store.accessGroup == "TEAM.group")
        #expect(store.accessibility == .afterFirstUnlockThisDeviceOnly)
    }

    @Test func anUnexpandedGroupIsNoGroup() {
        #expect(Keychain.accessGroup(fromInfoPlistValue: "TEAM.example.shared") == "TEAM.example.shared")
        #expect(Keychain.accessGroup(fromInfoPlistValue: "$(AppIdentifierPrefix)example.shared") == nil)
        #expect(Keychain.accessGroup(fromInfoPlistValue: "") == nil)
        #expect(Keychain.accessGroup(fromInfoPlistValue: nil) == nil)
        #expect(Keychain.accessGroup(infoPlistKey: "NoSuchKeychainGroupKey") == nil)
    }

    @Test func accessibilityMapsToTheSystemValues() {
        #expect(Keychain.Accessibility.afterFirstUnlockThisDeviceOnly.attribute == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        #expect(Keychain.Accessibility.whenUnlockedThisDeviceOnly.attribute == kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
    }
}

/// Whether this process can use a real Keychain. Not under `swift test` on
/// macOS (the login keychain can stop to ask for a password), and not in a
/// plain package test bundle on the simulator (no entitlement: -34018). The
/// test host app in TestHost/ can, on the simulator.
let keychainUsable: Bool = {
    #if os(iOS)
    let probe: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: "autheliakit-tests.probe",
                                kSecAttrAccount as String: UUID().uuidString,
                                kSecValueData as String: Data()]
    guard SecItemAdd(probe as CFDictionary, nil) == errSecSuccess else { return false }
    SecItemDelete(probe.filter { $0.key != kSecValueData as String } as CFDictionary)
    return true
    #else
    return false
    #endif
}()

@Suite(.enabled(if: keychainUsable, "no usable Keychain in this process: run TestHost on the simulator (README)"))
struct KeychainTokenStoreTests {
    /// A service of its own per test, so nothing else's items are touched.
    let service = "autheliakit-tests.\(UUID().uuidString.lowercased())"

    /// Adds an item the way earlier builds' Keychain.write did, attribute for attribute.
    func saveAsAnEarlierBuildDid(_ json: String, account: String = "tokens",
                                 accessible: CFString = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly) throws {
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account,
                                   kSecValueData as String: Data(json.utf8),
                                   kSecAttrAccessible as String: accessible]
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func accessibility(account: String = "tokens") throws -> String? {
        var q = Keychain.query(service, account)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return (result as? [String: Any])?[kSecAttrAccessible as String] as? String
    }

    @Test func tokensAnEarlierBuildSavedLoad() throws {
        try saveAsAnEarlierBuildDid(savedByAnEarlierBuild)
        let store = KeychainTokenStore(service: service)
        defer { try? store.clear() }
        #expect(try store.load() == tokensSavedByAnEarlierBuild)
    }

    @Test func tokensSavedBeforeASharedGroupStillLoadWithOne() throws {
        try saveAsAnEarlierBuildDid(savedByAnEarlierBuild)
        // This test process isn't entitled to the group, like a local simulator
        // build; an entitled app would also move the item into the group.
        let store = KeychainTokenStore(service: service, accessGroup: "TEAMID0000.example.shared")
        defer { try? store.clear() }
        #expect(try store.load() == tokensSavedByAnEarlierBuild)
        #expect(try KeychainTokenStore(service: service).load() == tokensSavedByAnEarlierBuild)
    }

    @Test func savingWithAGroupWorksWithoutTheEntitlement() throws {
        let store = KeychainTokenStore(service: service, accessGroup: "TEAMID0000.example.shared")
        defer { try? store.clear() }
        try store.save(tokensSavedByAnEarlierBuild)
        #expect(try store.load() == tokensSavedByAnEarlierBuild)
        try store.clear()
        #expect(try store.load() == nil)
    }

    @Test func saveLoadClear() throws {
        let store = KeychainTokenStore(service: service)
        defer { try? store.clear() }
        #expect(try store.load() == nil)
        try store.save(tokensSavedByAnEarlierBuild)
        let next = TokenSet(accessToken: "a-2", refreshToken: "r-2", expiresAt: nil)
        try store.save(next)
        #expect(try store.load() == next)
        #expect(try accessibility() == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        try store.clear()
        #expect(try store.load() == nil)
        try store.clear() // clearing nothing is fine
    }

    @Test func anAppCanKeepItsItemsReadableOnlyWhenUnlocked() throws {
        try saveAsAnEarlierBuildDid(savedByAnEarlierBuild, accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
        let store = KeychainTokenStore(service: service, accessibility: .whenUnlockedThisDeviceOnly)
        defer { try? store.clear() }
        #expect(try store.load() == tokensSavedByAnEarlierBuild)
        try store.save(TokenSet(accessToken: "a-2", refreshToken: "r-2", expiresAt: nil))
        // Saving again keeps the item as it was, rather than loosening it.
        #expect(try accessibility() == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }

    @Test func otherItemsSitBesideTheTokens() throws {
        defer { try? Keychain.delete(service: service, account: "device-id") }
        try Keychain.write(Data("device-1".utf8), service: service, account: "device-id")
        #expect(try Keychain.read(service: service, account: "device-id") == Data("device-1".utf8))
        #expect(try KeychainTokenStore(service: service).load() == nil)
        try Keychain.delete(service: service, account: "device-id")
        #expect(try Keychain.read(service: service, account: "device-id") == nil)
    }
}

/// The shared group TestHost is entitled to, when this process has one (only in TestHost).
let entitledSharedGroup: String? = {
    guard keychainUsable, let group = Keychain.accessGroup(infoPlistKey: "TestKeychainGroup") else { return nil }
    let service = "autheliakit-tests.group-probe"
    let account = UUID().uuidString
    guard (try? Keychain.write(Data(), service: service, account: account, accessGroup: group)) != nil else { return nil }
    try? Keychain.delete(service: service, account: account, accessGroup: group)
    return group
}()

/// An entitled app with a shared group, as the apps' real builds are.
@Suite(.enabled(if: entitledSharedGroup != nil, "no entitled shared Keychain group in this process: run TestHost (README)"))
struct SharedKeychainGroupTests {
    let service = "autheliakit-tests.\(UUID().uuidString.lowercased())"
    var group: String { entitledSharedGroup! }

    /// The group an item ended up in.
    func groupOf(accessGroup: String? = nil) throws -> String? {
        var q = Keychain.query(service, "tokens", accessGroup)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return (result as? [String: Any])?[kSecAttrAccessGroup as String] as? String
    }

    /// Adds an item as earlier builds did, in `accessGroup` or (nil) the app's own group.
    func saveAsAnEarlierBuildDid(accessGroup: String?) throws {
        var item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: "tokens",
                                   kSecValueData as String: Data(savedByAnEarlierBuild.utf8),
                                   kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        if let accessGroup { item[kSecAttrAccessGroup as String] = accessGroup }
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    @Test func tokensAnEarlierBuildSavedInTheGroupLoad() throws {
        try saveAsAnEarlierBuildDid(accessGroup: group)
        let store = KeychainTokenStore(service: service, accessGroup: group)
        defer { try? store.clear() }
        #expect(try store.load() == tokensSavedByAnEarlierBuild)
        #expect(try groupOf() == group)
    }

    @Test func tokensSavedBeforeTheGroupMoveIntoIt() throws {
        try saveAsAnEarlierBuildDid(accessGroup: nil)
        let ownGroup = try #require(try groupOf())
        #expect(ownGroup != group, "saved in the app's own group first")
        let store = KeychainTokenStore(service: service, accessGroup: group)
        defer { try? store.clear() }
        #expect(try store.load() == tokensSavedByAnEarlierBuild)
        // Moved: now in the shared group, where an extension can read it.
        #expect(try groupOf(accessGroup: group) == group)
        #expect(try groupOf(accessGroup: ownGroup) == nil)
        #expect(try store.load() == tokensSavedByAnEarlierBuild)
    }

    @Test func savingGoesIntoTheGroup() throws {
        let store = KeychainTokenStore(service: service, accessGroup: group)
        defer { try? store.clear() }
        try store.save(tokensSavedByAnEarlierBuild)
        #expect(try groupOf() == group)
    }

    @Test func clearingRemovesBothCopies() throws {
        try saveAsAnEarlierBuildDid(accessGroup: group)
        try saveAsAnEarlierBuildDid(accessGroup: nil)
        let store = KeychainTokenStore(service: service, accessGroup: group)
        try store.clear()
        #expect(try groupOf() == nil)
        #expect(try store.load() == nil)
    }
}
