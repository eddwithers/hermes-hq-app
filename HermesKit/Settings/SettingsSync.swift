// [sync] The app's settings follow the owner from device to device (owner 2026-11-03: "a lot of things are not carrying
// over from the mobile app to the desktop app"). A setting is a UserDefaults value on the list below; each one carries
// the time it was last set, so a theme changed on the Mac and a prompt saved on the iPhone at the same moment both
// survive (the newer of each setting wins, not the newer of the whole list). Two documents on the gateway
// (`GatewaySync`): "settings" (the switches and choices) and "library" (saved Prompts and Word Fixes, the big ones).
//
// What stays on each device: its text size (UI Scale), pane and sidebar widths, the tab bar (the iPhone's holds four,
// the Mac's sidebar every page), backgrounds (their pictures are files here), notification choices, haptics, and every
// sign-in (Keychain, never UserDefaults; a key that even sounds like a credential is refused).
// A setting added later travels once it is listed here.

import Foundation

nonisolated enum SyncedSettingKeys {
    /// Settings by their exact key.
    static let settings: Set<String> = [
        // Appearance and Theme
        "hqn.appearance", "hqn.theme.skin", "hqn.theme.openClawSkin", "hqn.theme.chosen", "hqn.theme.desktopLook", "hqn.theme.skinBeforeLook",
        "hqn.theme.highContrast", "hqn.theme.bubbleCorners", "hqn.theme.bubbleStyle", "hqn.theme.glassBubbles", "hqn.theme.topEdge",
        "hqn.theme.desktopCorners", "hqn.theme.desktopRadius", "hqn.theme.desktopComposer", "hqn.theme.messageColour",
        "hqn.theme.plainReplies", "hqn.workingRing",
        "hqn.head.style",
        // Chat
        "hqn.inAppTips", "hqn.introSplash", "hqn.fileBrowser", "hqn.attachmentLimitMb", "hqn.reactions", "hqn.reactions.touched",
        "hq.chat.toolCallStyle", "hq.chat.toolCallsAfterReply", "hq.chat.showFileChanges", "hq.chat.fileChanges", "hqn.thinkingDrive",
        "hqn.newChatKeyBot", "hqn.newChatKeyMode", "hqn.newChatKeyProject", "hqn.shortcutDefaultBot", "hqn.newChatAsksProject", "hqn.sendWhileBusy", "hqn.composerStyle", "hq.models.waitForCatalog",
        "hermes.teammate-waits.dismissed.v2",
        // Sounds
        "hqn.completionSoundOn", "hqn.completionSoundVariant",
        // Voice
        "hq.voice.sendOnRelease", "hq.voice.micButtonMode", "hq.voice.readRepliesAloud", "hq.voice.engine", "hq.voice.replyVoice", "hq.voice.memoSpeed",
        "hq.voice.liveWords",
        // Tiles and pages
        "hq.artifactPins.view", "hq.artifactPins.gridNames", "pages.more.starmap.view", "capabilities.tools.sort",
    ]

    /// The big lists, in a document of their own.
    static let library: Set<String> = ["hq.prompts.library", "hq.voice.wordFixes"]

    /// Settings kept per gateway account (or per account and bot), by the start of their key. The account's id on this
    /// device is in the key; on the gateway it reads `{account}`, so it lands on the account the other device has for
    /// the same gateway even when the two were signed in with different addresses.
    static let accountPrefixes: [String] = [
        "hq.favorite-commands|", "hermes.desktop.favorite-models|", "hermes.desktop.model-presets|", "dispatch.chat.recentModels|",
        "hq.models.folded-providers|",
        "pages.kanbanTab.override.", "hqn.defaultProjectFolder.", "pages.filesRoot.", "hqn.botMessageColour.",
        "hq.tileModels.",   // [tile-models] Settings › Tile Model, each tile's own model, and the pins the app applied
    ]

    static let accountToken = "{account}"

    private static let credentialWords = #"token|secret|passw|api[_-]?key|bearer|cookie|credential|session[_-]?key|private[_-]?key"#
    private static let credentialRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: credentialWords, options: .caseInsensitive)
    }()

    private static func hasCredentialWord(_ text: String) -> Bool {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return credentialRegex.firstMatch(in: text, options: [], range: range) != nil
    }

    /// The key as the gateway knows it, or nil when it doesn't travel (in this document).
    static func synced(_ key: String, accountId: String, library: Bool) -> String? {
        if library { return self.library.contains(key) ? key : nil }
        if settings.contains(key) { return key }
        guard !accountId.isEmpty, accountPrefixes.contains(where: { key.hasPrefix($0) }), key.contains(accountId) else { return nil }
        if hasCredentialWord(key) { return nil }
        let synced = key.replacingOccurrences(of: accountId, with: accountToken)
        return hasCredentialWord(synced) ? nil : synced
    }

    /// The key on this device for one from the gateway.
    static func local(_ synced: String, accountId: String) -> String? {
        guard synced.contains(accountToken) else { return synced }
        return accountId.isEmpty ? nil : synced.replacingOccurrences(of: accountToken, with: accountId)
    }
}

/// UserDefaults values as JSON, the type kept (a Bool stays a Bool, Data stays Data).
nonisolated enum SyncedDefaultsValue {
    static func encode(_ value: Any) -> JSONValue? {
        switch value {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return ["b": .bool(number.boolValue)] }
            return ["n": .number(number.doubleValue)]
        case let string as String: return ["s": .string(string)]
        case let data as Data: return ["d": .string(data.base64EncodedString())]
        case let date as Date: return ["t": .number(date.timeIntervalSince1970)]
        case let array as [Any]:
            let items = array.compactMap(encode)
            return items.count == array.count ? ["a": .array(items)] : nil
        case let dictionary as [String: Any]:
            var items: [String: JSONValue] = [:]
            for (key, item) in dictionary { guard let encoded = encode(item) else { return nil }; items[key] = encoded }
            return ["o": .object(items)]
        default: return nil
        }
    }

    static func decode(_ json: JSONValue) -> Any? {
        guard let object = json.object, let (tag, value) = object.first, object.count == 1 else { return nil }
        switch tag {
        case "b": return value.bool
        case "n": return value.double.map { $0.rounded() == $0 && abs($0) < 1e15 ? NSNumber(value: Int($0)) : NSNumber(value: $0) }
        case "s": return value.string
        case "d": return value.string.flatMap { Data(base64Encoded: $0) }
        case "t": return value.double.map { Date(timeIntervalSince1970: $0) }
        case "a":
            guard let items = value.array else { return nil }
            let decoded = items.compactMap(decode)
            return decoded.count == items.count ? decoded : nil
        case "o":
            guard let items = value.object else { return nil }
            var decoded: [String: Any] = [:]
            for (key, item) in items { guard let one = decode(item) else { return nil }; decoded[key] = one }
            return decoded
        default: return nil
        }
    }
}

/// One of the two settings documents.
@MainActor final class SettingsSync: GatewaySynced {
    let syncName: String
    private let library: Bool
    private let accountId: String
    private let defaults: UserDefaults
    /// The time each synced key was last set, on this device or taken from another (ms).
    private var stamps: [String: Double]
    /// Each synced key's value as last seen here (nil: not set).
    private var values: [String: JSONValue]
    private var observer: NSObjectProtocol?
    private var writing = false
    var now: () -> Double = { Date().timeIntervalSince1970 * 1000 }
    /// Told when a setting changed here.
    var syncChanged: (() -> Void)?
    /// Told after settings from another device were written (local keys), so screens that keep a copy read again.
    var onAdopted: (([String]) -> Void)?

    init(library: Bool, accountId: String, defaults: UserDefaults = .standard) {
        syncName = library ? "library" : "settings"
        self.library = library
        self.accountId = accountId
        self.defaults = defaults
        stamps = (defaults.dictionary(forKey: "hq.gatewaySync.stamps.\(library ? "library" : "settings")|\(accountId)") as? [String: Double]) ?? [:]
        values = [:]
        values = current()
        // A setting made before settings synced has no time: it gets the oldest one there is, so whichever device
        // reaches the gateway first sets the starting point and the other takes it (`unstamped`, ties to the gateway).
        for key in values.keys where stamps[key] == nil { stamps[key] = Self.unstamped }
        // [hang-watch] Taken on the writer's thread and passed to main without waiting: with `queue: .main` every
        // `defaults.set` off the main thread waited for main, so a writer holding a lock main was waiting on froze the
        // app for good (HangWatch counting a stall in StabilityCounts while main raised the longest one).
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: nil) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.scheduleCheck() } }
        }
    }

    /// The time of a setting made before settings synced.
    static let unstamped: Double = 1
    private var check: Task<Void, Never>?

    /// UserDefaults says something changed (any key, often): looked at once things settle.
    private func scheduleCheck() {
        guard !writing, check == nil else { return }
        check = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self else { return }
            self.check = nil
            self.defaultsChanged()
        }
    }

    func close() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        check?.cancel()
        check = nil
    }

    /// Runs any debounced UserDefaults scan immediately (called before background flush and roster pulls so edits made
    /// within the 300 ms debounce window are never missed).
    func checkNow() {
        check?.cancel()
        check = nil
        defaultsChanged()
    }

    /// Clears per-account stamps and `GatewaySync` bookkeeping when Sign Out / Remove Gateway deletes the account's
    /// local UserDefaults keys (`ModelPrefs`, `CommandFavorites`), keeping global device settings untouched.
    static func forgetAccountKeys(accountId: String, defaults: UserDefaults = .standard,
                                  knownDirectory: URL? = GatewaySync.defaultDirectory) {
        let key = "hq.gatewaySync.stamps.settings|\(accountId)"
        if var saved = defaults.dictionary(forKey: key) as? [String: Double] {
            saved = saved.filter { !$0.key.contains(SyncedSettingKeys.accountToken) }
            if saved.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(saved, forKey: key) }
        }
        GatewaySync.forgetAccountSettings(accountId: accountId, defaults: defaults, knownDirectory: knownDirectory)
    }

    private var stampsKey: String { "hq.gatewaySync.stamps.\(syncName)|\(accountId)" }

    /// The synced keys' values now, by their gateway key.
    private func current() -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        if library {
            // Library only syncs 2 fixed keys — never snapshot the entire UserDefaults dictionaryRepresentation.
            for key in SyncedSettingKeys.library {
                guard let value = defaults.object(forKey: key),
                      let encoded = SyncedDefaultsValue.encode(value) else { continue }
                out[key] = encoded
            }
            return out
        }
        if accountId.isEmpty {
            for key in SyncedSettingKeys.settings {
                guard let value = defaults.object(forKey: key),
                      let encoded = SyncedDefaultsValue.encode(value) else { continue }
                out[key] = encoded
            }
            return out
        }
        for (key, value) in defaults.dictionaryRepresentation() {
            // Fast first-character prefilter: every settings key and accountPrefix starts with "h", "p", "c", or "d".
            guard let first = key.utf8.first,
                  first == 104 || first == 112 || first == 99 || first == 100 else { continue }
            guard let synced = SyncedSettingKeys.synced(key, accountId: accountId, library: false),
                  let encoded = SyncedDefaultsValue.encode(value) else { continue }
            out[synced] = encoded
        }
        return out
    }

    /// Something in UserDefaults changed: the synced keys that differ get a monotonically increasing timestamp so
    /// clock skew across devices never makes a newer local edit lose to a previously adopted remote stamp.
    func defaultsChanged() {
        guard !writing else { return }
        let next = current()
        guard next != values else { return }
        let clock = now()
        for key in Set(next.keys).union(values.keys) where next[key] != values[key] {
            stamps[key] = max(clock, (stamps[key] ?? 0) + 1)
        }
        values = next
        defaults.set(stamps, forKey: stampsKey)
        syncChanged?()
    }

    func syncValue() -> JSONValue {
        var out: [String: JSONValue] = [:]
        for key in Set(values.keys).union(stamps.keys) {
            out[key] = ["at": .number(stamps[key] ?? 0), "v": values[key] ?? .null]
        }
        return .object(out)
    }

    /// Each setting: scalars take the newer copy (with clock-skew guard when untouched since `base`); collection keys
    /// (favorite models, folded providers, starred commands, model presets, recents) perform a 3-way merge on
    /// `.firstContact` / `.rebase` so concurrent additions and removals across devices both survive.
    func adoptSynced(_ value: JSONValue, merge: GatewaySyncMerge, base: JSONValue?) {
        var written: [String] = []
        let remoteMap = value.object ?? [:]
        let baseMap = base?.object ?? [:]
        writing = true
        for (key, entry) in remoteMap {
            guard let localKey = SyncedSettingKeys.local(key, accountId: accountId),
                  SyncedSettingKeys.synced(localKey, accountId: accountId, library: library) == key else { continue }
            let remoteAt = entry["at"]?.double ?? 0
            let remoteVal = entry["v"] ?? .null
            let localAt = stamps[key] ?? 0
            let localVal = values[key] ?? .null
            let baseVal = baseMap[key]?["v"] ?? .null

            let chosen: (val: JSONValue, stamp: Double)?
            if let collection = Self.collectionKind(for: key) {
                chosen = mergeCollection(
                    kind: collection,
                    merge: merge,
                    hasBase: base != nil,
                    baseVal: baseVal,
                    localVal: localVal,
                    localAt: localAt,
                    remoteVal: remoteVal,
                    remoteAt: remoteAt
                )
            } else {
                let remoteChangedOnly = base != nil && localVal == baseVal && remoteVal != baseVal
                let shouldTake = remoteAt > localAt
                    || (localAt <= Self.unstamped && remoteAt >= localAt)
                    || (merge == .replace && remoteChangedOnly)
                chosen = shouldTake ? (remoteVal, max(remoteAt, remoteChangedOnly ? localAt : remoteAt)) : nil
            }

            guard let chosen else { continue }
            stamps[key] = chosen.stamp
            guard chosen.val != localVal else { continue }
            if chosen.val.isNull {
                defaults.removeObject(forKey: localKey)
            } else if let decoded = SyncedDefaultsValue.decode(chosen.val) {
                defaults.set(decoded, forKey: localKey)
            } else { continue }
            written.append(localKey)
        }
        writing = false
        values = current()
        defaults.set(stamps, forKey: stampsKey)
        if !written.isEmpty {
            AppLog.note("sync", "\(syncName): \(written.count) taken from another device: \(written.sorted().prefix(12).joined(separator: ", "))")
            onAdopted?(written)
        }
    }

    // MARK: - 3-Way Collection Merge for Model Lists, Favorites & Presets

    private enum CollectionKind {
        case dataStringList         // UserDefaults Data containing JSON [String] (favorite-models)
        case arrayStringList        // UserDefaults [String] (folded-providers, favorite-commands)
        case dataObject             // UserDefaults Data containing JSON [String: Any] (model-presets)
        case dataRecents            // UserDefaults Data containing JSON [ModelChoice] (recentModels)
        case teammateWaitsDismissed // UserDefaults [String: [String: Any]] (hermes.teammate-waits.dismissed.v2)
    }

    private static func collectionKind(for syncedKey: String) -> CollectionKind? {
        if syncedKey == "\(ModelPrefs.favoritesKey)|\(SyncedSettingKeys.accountToken)" { return .dataStringList }
        if syncedKey == "\(ModelPrefs.foldedKey)|\(SyncedSettingKeys.accountToken)" { return .arrayStringList }
        if syncedKey == "\(CommandFavorites.storageKey)|\(SyncedSettingKeys.accountToken)" { return .arrayStringList }
        if syncedKey == "\(ModelPrefs.presetsKey)|\(SyncedSettingKeys.accountToken)" { return .dataObject }
        if syncedKey == "\(ModelPrefs.recentsKey)|\(SyncedSettingKeys.accountToken)" { return .dataRecents }
        if syncedKey == TeammateWaitsStore.stateKey { return .teammateWaitsDismissed }
        return nil
    }

    private func mergeCollection(kind: CollectionKind, merge: GatewaySyncMerge, hasBase: Bool,
                                 baseVal: JSONValue, localVal: JSONValue, localAt: Double,
                                 remoteVal: JSONValue, remoteAt: Double) -> (val: JSONValue, stamp: Double)? {
        switch merge {
        case .replace:
            let remoteChangedOnly = hasBase && localVal == baseVal && remoteVal != baseVal
            guard remoteAt > localAt || (localAt <= Self.unstamped && remoteAt >= localAt) || remoteChangedOnly else { return nil }
            return (remoteVal, max(remoteAt, remoteChangedOnly ? localAt : remoteAt))

        case .firstContact:
            if localVal.isNull {
                guard !remoteVal.isNull else { return nil }
                return (remoteVal, remoteAt)
            }
            if remoteVal.isNull {
                // Keep local and ensure our stamp beats the remote null so our copy goes up.
                return (localVal, max(now(), remoteAt + 1, localAt))
            }
            if localVal == remoteVal {
                return (remoteVal, max(remoteAt, localAt))
            }
            let merged = unionCollection(kind: kind, local: localVal, remote: remoteVal)
            let stamp = merged == remoteVal ? max(remoteAt, localAt) : max(now(), remoteAt + 1, localAt + 1)
            return (merged, stamp)

        case .rebase:
            let localChanged = localVal != baseVal
            let remoteChanged = remoteVal != baseVal
            if !localChanged && remoteChanged {
                return (remoteVal, max(remoteAt, localAt))
            }
            if localChanged && !remoteChanged {
                return (localVal, max(now(), remoteAt + 1, localAt))
            }
            guard localChanged && remoteChanged else { return nil }
            let merged = rebaseCollection(kind: kind, base: baseVal, remote: remoteVal, local: localVal)
            let stamp = max(now(), remoteAt + 1, localAt + 1)
            return (merged, stamp)
        }
    }

    private func unionCollection(kind: CollectionKind, local: JSONValue, remote: JSONValue) -> JSONValue {
        switch kind {
        case .dataStringList:
            let l = decodeStringList(local, asData: true), r = decodeStringList(remote, asData: true)
            return encodeStringList(UiPreferencesMerge.unionList(primary: l, secondary: r), asData: true)
        case .arrayStringList:
            let l = decodeStringList(local, asData: false), r = decodeStringList(remote, asData: false)
            return encodeStringList(UiPreferencesMerge.unionList(primary: l, secondary: r), asData: false)
        case .dataObject:
            let l = decodeJSONObject(local), r = decodeJSONObject(remote)
            var out = r
            for (k, v) in l { out[k] = v }
            return encodeJSONObject(out)
        case .dataRecents:
            let l = decodeRecents(local), r = decodeRecents(remote)
            return encodeRecents(mergeRecents(primary: l, secondary: r))
        case .teammateWaitsDismissed:
            return mergeTeammateWaits(local: local, remote: remote)
        }
    }

    private func rebaseCollection(kind: CollectionKind, base: JSONValue, remote: JSONValue, local: JSONValue) -> JSONValue {
        switch kind {
        case .dataStringList:
            let merged = UiPreferencesMerge.rebaseList(
                base: decodeStringList(base, asData: true),
                theirs: decodeStringList(remote, asData: true),
                mine: decodeStringList(local, asData: true)
            )
            return encodeStringList(merged, asData: true)
        case .arrayStringList:
            let merged = UiPreferencesMerge.rebaseList(
                base: decodeStringList(base, asData: false),
                theirs: decodeStringList(remote, asData: false),
                mine: decodeStringList(local, asData: false)
            )
            return encodeStringList(merged, asData: false)
        case .dataObject:
            let merged = UiPreferencesMerge.rebaseRecord(
                base: decodeJSONObject(base),
                theirs: decodeJSONObject(remote),
                mine: decodeJSONObject(local)
            )
            return encodeJSONObject(merged)
        case .dataRecents:
            let l = decodeRecents(local), r = decodeRecents(remote)
            return encodeRecents(mergeRecents(primary: l, secondary: r))
        case .teammateWaitsDismissed:
            return mergeTeammateWaits(local: local, remote: remote)
        }
    }

    private func mergeTeammateWaits(local: JSONValue, remote: JSONValue) -> JSONValue {
        let l = (!local.isNull ? SyncedDefaultsValue.decode(local) as? [String: Any] : nil) ?? [:]
        let r = (!remote.isNull ? SyncedDefaultsValue.decode(remote) as? [String: Any] : nil) ?? [:]
        let merged = TeammateWaitsStore.mergeEncoded(l, with: r)
        guard !merged.isEmpty else { return .null }
        return SyncedDefaultsValue.encode(merged) ?? .null
    }

    private func decodeStringList(_ encoded: JSONValue, asData: Bool) -> [String] {
        guard !encoded.isNull, let raw = SyncedDefaultsValue.decode(encoded) else { return [] }
        if asData {
            guard let data = raw as? Data,
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
            return arr.compactMap { ($0 as? String).flatMap { $0.isEmpty ? nil : $0 } }
        }
        return (raw as? [Any])?.compactMap { ($0 as? String).flatMap { $0.isEmpty ? nil : $0 } } ?? []
    }

    private func encodeStringList(_ items: [String], asData: Bool) -> JSONValue {
        guard !items.isEmpty else { return .null }
        if asData {
            guard let data = try? JSONSerialization.data(withJSONObject: items),
                  let encoded = SyncedDefaultsValue.encode(data) else { return .null }
            return encoded
        }
        return SyncedDefaultsValue.encode(items) ?? .null
    }

    private func decodeJSONObject(_ encoded: JSONValue) -> [String: JSONValue] {
        guard !encoded.isNull, let data = SyncedDefaultsValue.decode(encoded) as? Data,
              let parsed = try? JSONValue.parse(data) else { return [:] }
        return parsed.object ?? [:]
    }

    private func encodeJSONObject(_ object: [String: JSONValue]) -> JSONValue {
        guard !object.isEmpty, let data = try? JSONValue.object(object).encoded(),
              let encoded = SyncedDefaultsValue.encode(data) else { return .null }
        return encoded
    }

    private func decodeRecents(_ encoded: JSONValue) -> [ModelChoice] {
        guard !encoded.isNull, let data = SyncedDefaultsValue.decode(encoded) as? Data,
              let rows = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        return rows.compactMap { row in
            guard let o = row as? [String: Any], let id = o["id"] as? String, let name = o["name"] as? String,
                  let provider = o["provider"] as? String else { return nil }
            return ModelChoice(id: id, name: name, provider: provider, providerName: o["providerName"] as? String)
        }
    }

    private func mergeRecents(primary: [ModelChoice], secondary: [ModelChoice]) -> [ModelChoice] {
        var seen = Set<String>()
        var out: [ModelChoice] = []
        for m in primary + secondary {
            if seen.insert(ModelPrefs.lowercasedKey(m.key)).inserted {
                out.append(m)
                if out.count >= ModelPrefs.recentsLimit { break }
            }
        }
        return out
    }

    private func encodeRecents(_ models: [ModelChoice]) -> JSONValue {
        guard !models.isEmpty else { return .null }
        let rows: [[String: Any]] = models.prefix(ModelPrefs.recentsLimit).map { m in
            var o: [String: Any] = ["id": m.id, "name": m.name, "provider": m.provider]
            if let pn = m.providerName { o["providerName"] = pn }
            return o
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rows),
              let encoded = SyncedDefaultsValue.encode(data) else { return .null }
        return encoded
    }
}
