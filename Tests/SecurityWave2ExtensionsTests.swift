// Wave 2 security regressions for Apple extensions, ATS, Keychain segregation,
// Share Extension IPC/symlink safety, lock-screen privacy, and PushSeal enforcement.

import CryptoKit
import Foundation
import Security
import Testing
import UniformTypeIdentifiers
import UserNotifications
@testable import HermesHQNative

/// Simulates cross-process Share Extension IPC where a host app cannot stage a file inside the extension's own
/// private container via `loadFileRepresentation`/`loadDataRepresentation` and instead hands a raw `file://` NSURL
/// via `loadItem`.
private nonisolated final class RawFileURLImageProvider: NSItemProvider, @unchecked Sendable {
    init(url: URL) {
        super.init()
        self.suggestedName = "outside"
        self.registerItem(forTypeIdentifier: UTType.image.identifier) { completion, _, _ in
            completion?(url as NSURL, nil)
        }
    }

    override func loadFileRepresentation(forTypeIdentifier typeIdentifier: String,
                                         completionHandler: @escaping @Sendable (URL?, (any Error)?) -> Void) -> Progress {
        completionHandler(nil, nil)
        return Progress()
    }

    override func loadDataRepresentation(forTypeIdentifier typeIdentifier: String,
                                         completionHandler: @escaping @Sendable (Data?, (any Error)?) -> Void) -> Progress {
        completionHandler(nil, nil)
        return Progress()
    }
}

@Suite(.serialized) struct SecurityWave2ExtensionsTests {
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func readPlist(_ relativePath: String) throws -> [String: Any] {
        let url = repoRoot.appendingPathComponent(relativePath)
        let raw = try String(contentsOf: url, encoding: .utf8)
        // App/Info.plist carries `#if HQ_MAC_WINDOWS` preprocessor lines; evaluate the `#else` branch for XML parsing.
        let cleaned = raw.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.hasPrefix("#if") && !trimmed.hasPrefix("#else") && !trimmed.hasPrefix("#endif")
        }
        // Keep only the first boolean if both branches of #if/#else remained.
        var xml = cleaned.joined(separator: "\n")
        xml = xml.replacingOccurrences(of: "<true/>\n\t\t<false/>", with: "<false/>")
        let data = Data(xml.utf8)
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return try #require(plist as? [String: Any], "\(relativePath)")
    }

    // MARK: - SEC-M03: ATS & Cleartext Policy

    @Test func infoPlistsEnforceATSWithLocalAndTailscaleExceptionsOnly() throws {
        for relativePath in ["App/Info.plist", "ShareExtension/Info.plist"] {
            let plist = try Self.readPlist(relativePath)
            let ats = try #require(plist["NSAppTransportSecurity"] as? [String: Any], "\(relativePath) missing ATS dict")
            #expect(ats["NSAllowsArbitraryLoads"] as? Bool != true, "\(relativePath) must not set NSAllowsArbitraryLoads")
            #expect(ats["NSAllowsLocalNetworking"] as? Bool == true, "\(relativePath) should enable NSAllowsLocalNetworking")
            let exceptions = try #require(ats["NSExceptionDomains"] as? [String: Any], "\(relativePath) missing NSExceptionDomains")
            let tsNet = try #require(exceptions["ts.net"] as? [String: Any], "\(relativePath) missing ts.net exception")
            #expect(tsNet["NSIncludesSubdomains"] as? Bool == true)
            #expect(tsNet["NSExceptionAllowsInsecureHTTPLoads"] as? Bool == true)
            for cidr in ["100.64.0.0/10", "fd7a:115c:a1e0::/48"] {
                let entry = try #require(exceptions[cidr] as? [String: Any], "\(relativePath) missing \(cidr) exception")
                #expect(entry["NSExceptionAllowsInsecureHTTPLoads"] as? Bool == true, "\(relativePath) \(cidr) should allow insecure HTTP")
            }
        }
    }

    @Test func urlSessionATSAllowsPrivateAndTailscaleIPsWhileBlockingPublicHTTP() async {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 0.35
        config.timeoutIntervalForResource = 0.35
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        func isATSBlocked(_ urlString: String) async -> (blocked: Bool, code: Int) {
            let url = URL(string: urlString)!
            do {
                _ = try await session.data(from: url)
                return (false, 0)
            } catch let error as URLError {
                return (error.code == .appTransportSecurityRequiresSecureConnection, error.errorCode)
            } catch {
                let ns = error as NSError
                return (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorAppTransportSecurityRequiresSecureConnection, ns.code)
            }
        }

        let allowedURLs = [
            "http://127.0.0.1:1/",
            "http://10.0.0.1:1/",
            "http://172.16.0.1:1/",
            "http://192.168.0.1:1/",
            "http://169.254.0.1:1/",
            "http://100.64.0.1:1/",
            "http://100.100.0.1:1/",
            "http://100.127.255.254:1/",
            "http://[fd7a:115c:a1e0::1]:1/",
            "http://[fc00::1]:1/",
            "http://[fe80::1]:1/",
        ]
        for url in allowedURLs {
            let res = await isATSBlocked(url)
            #expect(!res.blocked, "ATS unexpectedly blocked allowed cleartext URL \(url) (code \(res.code))")
        }

        let blockedURLs = [
            "http://198.51.100.1:1/",
            "http://100.63.255.254:1/",
            "http://100.128.0.1:1/",
            "http://172.32.0.1:1/",
            "http://example.com/",
        ]
        for url in blockedURLs {
            let res = await isATSBlocked(url)
            #expect(res.blocked, "ATS failed to block public cleartext URL \(url) (code \(res.code))")
        }
    }

    @Test func gatewayAddressAndShareSenderRejectSingleLabelAndPublicCleartextHosts() {
        let allowed = ["localhost", "127.0.0.1", "::1", "10.0.0.5", "172.16.1.2", "192.168.1.20",
                       "169.254.1.1", "100.64.0.9", "[fe80::1]", "fd7a:115c:a1e0::1",
                       "mac-mini.local", "box.tail1234.ts.net", "hermes.lan", "hermes.home.arpa", "box.wg.internal"]
        let rejected = ["studio", "myhost", "router", "intranet", "example.com", "hermes.example.com",
                        "8.8.8.8", "172.32.0.1", "100.128.0.1", "2001:db8::1", ""]
        for host in allowed {
            #expect(GatewayAddress.cleartextAllowed(host: host), "GatewayAddress should allow \(host)")
            #expect(ShareSender.cleartextAllowed(host: host), "ShareSender should allow \(host)")
        }
        for host in rejected {
            #expect(!GatewayAddress.cleartextAllowed(host: host), "GatewayAddress should reject \(host)")
            #expect(!ShareSender.cleartextAllowed(host: host), "ShareSender should reject \(host)")
        }
        #expect(throws: GatewayFailure.insecureURL) { try GatewayAddress.validated("http://studio:9119") }
        #expect(throws: GatewayFailure.insecureURL) { try GatewayAddress.validated("http://myhost:9119") }
        #expect(GatewayAddress.normalizeTyped("studio:9119") == "https://studio:9119")
        #expect(GatewayAddress.normalizeTyped("localhost:9119") == "http://localhost:9119")
    }

    @Test func shareSenderRefusesCleartextPublicAndSingleLabelGateways() async {
        for host in ["gateway.example.com", "myhost"] {
            let gateway = ShareStubGateway(host: host, scheme: "http")
            let request = ShareRequest(bot: ShareSamples.bot(), message: "hello")
            let failure = await shareFailure {
                try await gateway.sender(gateway.keychain()).send(request, roster: gateway.roster())
            }
            #expect(failure == .transport(NSURLErrorDomain, NSURLErrorAppTransportSecurityRequiresSecureConnection), "\(host)")
            #expect(gateway.events.isEmpty, "No cookies or requests may be transmitted over cleartext to \(host)")
        }
    }

    // MARK: - SEC-M04: Keychain Access Group Segregation & Migration

    @Test func entitlementsSegregateKeychainAccessGroupsByRole() throws {
        let appGroup = "$(AppIdentifierPrefix)$(HQ_APP_BUNDLE_ID)"
        let pushGroup = "$(AppIdentifierPrefix)$(HQ_APP_BUNDLE_ID).push"
        let widgetsGroup = "$(AppIdentifierPrefix)$(HQ_APP_BUNDLE_ID).widgets"
        let shareGroup = "$(AppIdentifierPrefix)$(HQ_APP_BUNDLE_ID).share"

        for appEnt in ["App/Identity/HermesHQ-native.entitlements",
                       "App/Identity/HermesHQ-original.entitlements",
                       "App/Identity/HermesHQ-native-mac.entitlements",
                       "App/Identity/HermesHQ-original-mac.entitlements"] {
            let plist = try Self.readPlist(appEnt)
            let groups = try #require(plist["keychain-access-groups"] as? [String], "\(appEnt)")
            #expect(groups.first == appGroup, "\(appEnt) must keep primary app group first")
            #expect(groups.contains(pushGroup), "\(appEnt) missing .push")
            #expect(groups.contains(widgetsGroup), "\(appEnt) missing .widgets")
            #expect(groups.contains(shareGroup), "\(appEnt) missing .share")
        }

        for pushEnt in ["NotificationService/NotificationService.entitlements",
                        "NotificationService/NotificationService-mac.entitlements"] {
            let plist = try Self.readPlist(pushEnt)
            let groups = try #require(plist["keychain-access-groups"] as? [String], "\(pushEnt)")
            #expect(groups == [pushGroup], "\(pushEnt) must only hold .push")
            #expect(!groups.contains(appGroup))
            #expect(!groups.contains(shareGroup))
        }

        for shareEnt in ["ShareExtension/ShareExtension.entitlements",
                         "ShareExtension/ShareExtension-mac.entitlements"] {
            let plist = try Self.readPlist(shareEnt)
            let groups = try #require(plist["keychain-access-groups"] as? [String], "\(shareEnt)")
            #expect(groups == [shareGroup], "\(shareEnt) must only hold .share")
            #expect(!groups.contains(appGroup))
            #expect(!groups.contains(pushGroup))
        }

        let widgetPlist = try Self.readPlist("TalkActivityWidget/HermesHQTalkActivity.entitlements")
        let widgetGroups = try #require(widgetPlist["keychain-access-groups"] as? [String])
        #expect(Set(widgetGroups) == Set([widgetsGroup, pushGroup]))
        #expect(!widgetGroups.contains(appGroup))
        #expect(!widgetGroups.contains(shareGroup))
    }

    @Test func keychainGroupsBaseStripsExtensionSuffixes() {
        #expect(KeychainGroups.base(from: "TEAM123.com.example.hq") == "TEAM123.com.example.hq")
        #expect(KeychainGroups.base(from: "TEAM123.com.example.hq.push") == "TEAM123.com.example.hq")
        #expect(KeychainGroups.base(from: "TEAM123.com.example.hq.widgets") == "TEAM123.com.example.hq")
        #expect(KeychainGroups.base(from: "TEAM123.com.example.hq.share") == "TEAM123.com.example.hq")
        #expect(KeychainGroups.base(from: "   ") == nil)
    }

    @Test func accountVaultMigratesLegacyDefaultGroupItemToShareGroup() throws {
        let suffix = UUID().uuidString.prefix(8)
        let service = "ai.hermes.hqnative.gateway.tests.migrate.\(suffix)"
        let vault = AccountVault(service: service, signedOutKey: "hqn.tests.migrate.\(suffix)")
        defer { vault.removeAll() }

        let stored = StoredAccount(url: "https://gateway.example.com", username: "otto",
                                   cookies: [SavedCookie(name: "sid", value: "tok1", domain: "gateway.example.com")],
                                   provider: "hermes", label: "Demo")
        let data = try SavedAccounts(current: stored.key, accounts: [stored]).encoded()
        // Seed a legacy pre-segregation item directly in the default (.app) group.
        var legacyAdd: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: vault.account,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if let legacyGroup = KeychainGroups.group(for: .app) {
            legacyAdd[kSecAttrAccessGroup as String] = legacyGroup
        }
        #expect(SecItemAdd(legacyAdd as CFDictionary, nil) == errSecSuccess)

        let loaded = try #require(try vault.load())
        #expect(loaded.active?.username == "otto")

        // When distinct `.share` and `.app` groups are entitled, the item must have migrated out of `.app`.
        if let legacy = KeychainGroups.legacyAppGroup(migratingTo: .share),
           let shareGroup = KeychainGroups.group(for: .share) {
            let legacyProbe: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: vault.account,
                kSecAttrAccessGroup as String: legacy,
                kSecAttrSynchronizable as String: false,
            ]
            #expect(SecItemCopyMatching(legacyProbe as CFDictionary, nil) == errSecItemNotFound)
            let shareProbe: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: vault.account,
                kSecAttrAccessGroup as String: shareGroup,
                kSecAttrSynchronizable as String: false,
            ]
            #expect(SecItemCopyMatching(shareProbe as CFDictionary, nil) == errSecSuccess)
        }
    }

    @Test func pushSealKeysAndWidgetVaultRoundTripAndMigrate() {
        let owner = "test-owner-\(UUID().uuidString.prefix(8))"
        defer { PushSealKeys.remove(owner) }
        let key = PushSealKeys.key(for: owner)
        #expect(key?.count == 32)
        if let key {
            #expect(PushSealKeys.all().contains(key))
        }

        let savedPrefix = WidgetVault.testPrefix
        WidgetVault.testPrefix = "ai.hermes.hq.widget-sec-test-\(UUID().uuidString.prefix(8))."
        defer {
            WidgetVault.deleteAll(service: WidgetVault.service(WidgetVault.previewsService))
            WidgetVault.testPrefix = savedPrefix
        }
        #expect(WidgetVault.showPreviews() == true)
        #expect(WidgetVault.setShowPreviews(false))
        #expect(WidgetVault.showPreviews() == false)
        #expect(WidgetVault.setShowPreviews(true))
        #expect(WidgetVault.showPreviews() == true)
    }

    // MARK: - SEC-M05: Share Extension loadItem & Symlink/Directory Safety

    @Test func shareItemLoaderRejectsSymlinksAndDirectories() async throws {
        let source = ShareTemp.folder("sec-symdir")
        let target = ShareTemp.file("secret.txt", text: "sensitive content", in: source)
        let symlink = source.appendingPathComponent("link.bin")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)
        let subdir = source.appendingPathComponent("bundle.dir", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        ShareTemp.file("inside.txt", text: "nested", in: subdir)

        let staging = ShareItemLoader.newFolder(in: ShareTemp.folder("sec-symdir-stage"))
        let symProvider = ShareProviders.file(symlink, type: .data, name: "link.bin")
        let dirProvider = ShareProviders.file(subdir, type: .data, name: "bundle.dir")
        let loaded = await ShareItemLoader.load([ShareProviders.item([symProvider, dirProvider])], into: staging)
        #expect(loaded.items.isEmpty)
        #expect(loaded.failures == ["link.bin", "bundle.dir"])
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }

    @Test func shareItemLoaderRejectsRawFileURLsOutsideTempInLoadTextAndImage() async throws {
        // Create a file outside FileManager.default.temporaryDirectory (under Caches).
        let caches = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let outsideDir = caches.appendingPathComponent("sec-w2-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outsideDir) }

        let secretText = outsideDir.appendingPathComponent("roster.json")
        try Data("{\"secret\":\"do-not-exfiltrate\"}".utf8).write(to: secretText)
        let outsidePhoto = ShareTestMedia.photo("outside.jpg", in: outsideDir)

        #expect(!ShareItemLoader.isSafeExtensionTempFile(secretText))
        #expect(!ShareItemLoader.isSafeExtensionTempFile(outsidePhoto))

        // Symlink inside temp pointing outside temp must also be rejected.
        let tempDir = ShareTemp.folder("sec-temp-check")
        let escapingLink = tempDir.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(at: escapingLink, withDestinationURL: secretText)
        #expect(!ShareItemLoader.isSafeExtensionTempFile(escapingLink))

        // Regular file inside tempRoot is accepted.
        let safeTempFile = ShareTemp.file("ok.txt", text: "allowed", in: tempDir)
        #expect(ShareItemLoader.isSafeExtensionTempFile(safeTempFile))

        // Register raw file:// URL via loadItem for UTType.plainText (no file/data representation).
        let textProvider = NSItemProvider()
        textProvider.registerItem(forTypeIdentifier: UTType.plainText.identifier, loadHandler: { completion, _, _ in
            completion?(secretText as NSURL, nil)
        })
        let imgProvider = RawFileURLImageProvider(url: outsidePhoto)

        let staging = ShareItemLoader.newFolder(in: ShareTemp.folder("sec-loaditem-stage"))
        let loaded = await ShareItemLoader.load([ShareProviders.item([textProvider, imgProvider])], into: staging)
        #expect(loaded.items.isEmpty, "Raw outside file:// URLs from loadItem must never be read")
        #expect(loaded.failures.contains("outside.jpg"))
    }

    @Test func shareMultipartRejectsSymlinkAndDirectorySources() throws {
        let dir = ShareTemp.folder("sec-multipart")
        let real = ShareTemp.file("real.bin", text: "payload", in: dir)
        let sym = dir.appendingPathComponent("sym.bin")
        try FileManager.default.createSymbolicLink(at: sym, withDestinationURL: real)
        let subdir = dir.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)

        #expect(throws: ShareMultipart.Failure.unreadable) {
            try ShareMultipart.make(source: sym, destination: "/tmp/a", filename: "sym.bin",
                                    boundary: ShareMultipart.boundary(), in: dir, limit: 1024)
        }
        #expect(throws: ShareMultipart.Failure.unreadable) {
            try ShareMultipart.make(source: subdir, destination: "/tmp/b", filename: "folder",
                                    boundary: ShareMultipart.boundary(), in: dir, limit: 1024)
        }
        // Regular file still builds cleanly.
        let body = try ShareMultipart.make(source: real, destination: "/tmp/c", filename: "real.bin",
                                           boundary: ShareMultipart.boundary(), in: dir, limit: 1024)
        #expect(FileManager.default.fileExists(atPath: body.path))
    }

    // MARK: - SEC-M06: Lock-Screen / AOD / StandBy Privacy in Widgets & Live Activities

    @Test func widgetAndLiveActivityViewsApplyPrivacySensitiveAndHonorShowPreviews() throws {
        let tileSrc = try String(contentsOf: Self.repoRoot.appendingPathComponent("TalkActivityWidget/TileWidget.swift"), encoding: .utf8)
        #expect(tileSrc.contains("TilePictureFill("))
        #expect(tileSrc.contains(".privacySensitive()"))
        #expect(tileSrc.contains(".privacySensitive(sensitive)"))

        let replySrc = try String(contentsOf: Self.repoRoot.appendingPathComponent("TalkActivityWidget/ReplyActivityWidget.swift"), encoding: .utf8)
        #expect(replySrc.contains("WidgetVault.showPreviews()"))
        #expect(replySrc.contains(".privacySensitive()"))
        #expect(replySrc.contains("if !showPreviews"))

        let groupedSrc = try String(contentsOf: Self.repoRoot.appendingPathComponent("TalkActivityWidget/GroupedActivityWidget.swift"), encoding: .utf8)
        #expect(groupedSrc.contains("WidgetVault.showPreviews()"))
        #expect(groupedSrc.contains("GroupedLook.displayRow"))
        #expect(groupedSrc.contains(".privacySensitive()"))
    }

    // MARK: - SEC-M07: Unsealed Pushes Rejected When PushSealKeys Exist

    @Test func unsealedPushIsSanitizedAndBlockedWhenSealKeysExist() {
        let key = PushSeal.makeKey()
        var recorded: [String] = []
        let envWithKeys = NotificationOpener.Environment(
            keys: { [key] },
            face: { _, _ in nil },
            locked: { false },
            record: { recorded.append($0) }
        )

        let unsealed = UNMutableNotificationContent()
        unsealed.title = "Spoofed Bot"
        unsealed.subtitle = "Fake chat"
        unsealed.body = "Wants to run: rm -rf /"
        unsealed.categoryIdentifier = NotificationHub.approvalCategory
        unsealed.userInfo = [
            "dispatch": ["kind": "turnDone", "profile": "otto", "session": "sess1", "request": "req1"],
            PushSeal.openedProofKey: "forged-proof",
        ]

        let processed = NotificationOpener.process(unsealed, environment: envWithKeys)
        #expect(processed.title == "HQ")
        #expect(processed.subtitle.isEmpty)
        #expect(processed.body == "New notification")
        #expect(processed.categoryIdentifier.isEmpty)
        #expect(processed.userInfo["dispatch"] == nil)
        #expect(processed.userInfo[PushSeal.openedProofKey] == nil)
        #expect(recorded == ["unsealed"])

        // NotificationService must not pass unsealed dispatch to endLiveActivity when seal keys exist.
        #expect(NotificationOpener.trustedDispatch(in: processed, hadSeal: false, hasKeys: true) == nil)
        #expect(NotificationOpener.trustedDispatch(in: unsealed, hadSeal: false, hasKeys: true) == nil)

        // Timeout handler must also sanitize unsealed pushes when seal keys exist.
        let expired = NotificationOpener.expired(unsealed, hasSealKeys: true) { recorded.append($0) }
        #expect(expired.categoryIdentifier.isEmpty)
        #expect(expired.userInfo["dispatch"] == nil)
        #expect(expired.body == "New notification")
    }

    @Test func unsealedPushFailsClosedWhenKeychainIsLockedBeforeFirstUnlock() {
        var recorded: [String] = []
        let lockedEnv = NotificationOpener.Environment(
            keys: { [] },
            face: { _, _ in nil },
            locked: { true },
            record: { recorded.append($0) }
        )

        let unsealed = UNMutableNotificationContent()
        unsealed.title = "Spoofed Bot"
        unsealed.subtitle = "Fake chat"
        unsealed.body = "Wants to run: rm -rf /"
        unsealed.categoryIdentifier = NotificationHub.approvalCategory
        unsealed.userInfo = [
            "dispatch": ["kind": "turnDone", "profile": "otto", "session": "sess1", "request": "req1"],
        ]

        let processed = NotificationOpener.process(unsealed, environment: lockedEnv)
        #expect(processed.title == "HQ")
        #expect(processed.subtitle.isEmpty)
        #expect(processed.body == "New notification")
        #expect(processed.categoryIdentifier.isEmpty)
        #expect(processed.userInfo["dispatch"] == nil)
        #expect(recorded == ["locked"])

        // PushPolicy.mayAnswer must also fail closed for approve when Keychain is locked (even if sealKeys == []).
        #expect(!PushPolicy.mayAnswer("approve", delivered: unsealed.userInfo, sealKeys: [], keysLocked: true))
        #expect(PushPolicy.mayAnswer("deny", delivered: unsealed.userInfo, sealKeys: [], keysLocked: true))
        // And allow legacy unsealed approval only when unlocked with zero seal keys.
        #expect(PushPolicy.mayAnswer("approve", delivered: unsealed.userInfo, sealKeys: [], keysLocked: false))
    }

    @Test func pushPolicyMayAnswerRefusesUnsealedApprovalWhenSealKeysExist() throws {
        let key = PushSeal.makeKey()
        let unsealedDelivered: [AnyHashable: Any] = [
            "dispatch": ["kind": "approval", "request": "req-1", "session": "sess-1", "account": "acct-1"],
        ]
        // Unsealed push with seal keys configured -> refuse approve, allow deny.
        #expect(!PushPolicy.mayAnswer("approve", delivered: unsealedDelivered, sealKeys: [key]))
        #expect(PushPolicy.mayAnswer("deny", delivered: unsealedDelivered, sealKeys: [key]))

        // Forged proof -> still refused.
        var forged = unsealedDelivered
        forged[PushSeal.openedProofKey] = Data(repeating: 0xAA, count: 32).base64EncodedString()
        #expect(!PushPolicy.mayAnswer("approve", delivered: forged, sealKeys: [key]))

        // Zero seal keys configured -> legacy unsealed push still answerable.
        #expect(PushPolicy.mayAnswer("approve", delivered: unsealedDelivered, sealKeys: []))

        // Properly sealed & opened push -> allowed when opened with matching key.
        let inner: [String: Any] = [
            "aps": ["alert": ["title": "Otto", "body": "Wants to run: ls"], "category": NotificationHub.approvalCategory],
            "dispatch": ["kind": "approval", "request": "req-2", "session": "sess-2", "account": "acct-1", "profile": "otto"],
        ]
        let plain = try JSONSerialization.data(withJSONObject: inner)
        let box = try AES.GCM.seal(plain, using: SymmetricKey(data: key), authenticating: PushSeal.aad)
        let sealed = UNMutableNotificationContent()
        sealed.title = "HQ"
        sealed.body = "New notification"
        sealed.userInfo = ["seal": ["v": 1, "kid": PushSeal.kid(key), "box": box.combined!.base64EncodedString()]]

        var outcomes: [String] = []
        let env = NotificationOpener.Environment(keys: { [key] }, face: { _, _ in nil }, locked: { false }, record: { outcomes.append($0) })
        let opened = NotificationOpener.process(sealed, environment: env)
        #expect(opened.categoryIdentifier == NotificationHub.approvalCategory)
        #expect(PushPolicy.mayAnswer("approve", delivered: opened.userInfo, sealKeys: [key]))
        #expect(NotificationOpener.trustedDispatch(in: opened, hadSeal: true, hasKeys: true) != nil)
        // Wrong key cannot verify the proof.
        #expect(!PushPolicy.mayAnswer("approve", delivered: opened.userInfo, sealKeys: [PushSeal.makeKey()]))
    }
}
