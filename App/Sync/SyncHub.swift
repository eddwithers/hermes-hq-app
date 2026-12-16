// [sync] The app model's side of what follows the owner from device to device (HermesKit/Store/GatewaySync.swift):
// one `GatewaySync` per signed-in account, with the pins, removed artifacts, the Sessions and Bots orders and the
// settings as its documents. `AppModel` calls its hooks from its own lifecycle (every call there is marked [sync]).

import UIKit

@MainActor final class SyncHub {
    private(set) var sync: GatewaySync?
    private(set) var uiPrefs: UiPreferencesSync?
    private var settings: [SettingsSync] = []
    private weak var pins: ArtifactPins?
    private weak var hidden: ArtifactHidden?
    private weak var bots: BotStore?
    private weak var sessions: SessionStore?
    private weak var providers: ProviderPrefsStore?
    private var favorites: FavoritesSync?
    private var observers: [NSObjectProtocol] = []

    static var deviceName: String {
        #if targetEnvironment(macCatalyst)
        "Mac"
        #else
        UIDevice.current.model
        #endif
    }

    func activated(account: GatewayAccount, client: any GatewayClient, bots: BotStore, sessions: SessionStore, preloaded: [String: JSONValue]? = nil) {
        tearDown()
        let readOnly: () -> Bool = { [weak bots] in bots?.readOnlyGateway ?? true }
        let sync = GatewaySync(client: client, accountId: account.id, deviceName: Self.deviceName, preloaded: preloaded,
                               defaultRow: { [weak bots] in
                                   guard let bots, bots.phase == .full else { return nil }   // a cached or slim row may lack ui_meta
                                   return bots.profiles.first { $0.name == "default" } ?? bots.profiles.first(where: \.isDefault)
                               },
                               readOnly: readOnly)
        let pins = ArtifactPins.of(accountId: account.id)
        let hidden = ArtifactHidden.of(accountId: account.id)
        // [provider-manager] The owner's provider and model names and short lists (Settings › Providers).
        ProviderPrefsStore.activate(accountId: account.id)
        let providers = ProviderPrefsStore.of(accountId: account.id)
        providers.syncChanged = { [weak sync] in sync?.changed("providers") }
        pins.syncChanged = { [weak sync] in sync?.changed("pins") }
        hidden.syncChanged = { [weak sync] in sync?.changed("hidden") }
        bots.syncChanged = { [weak sync] in sync?.changedSoon("bots") }
        sessions.syncChanged = { [weak sync] in sync?.changedSoon("sessions") }
        let favorites = FavoritesSync()
        favorites.syncChanged = { [weak sync] in sync?.changed("favorites") }
        QuickTileStore.onLocalSave = { [weak favorites] in favorites?.localChanged() }
        settings = [false, true].map { library in
            let document = SettingsSync(library: library, accountId: account.id)
            let name = document.syncName
            document.syncChanged = { [weak sync] in sync?.changed(name) }
            document.onAdopted = { keys in SettingsAdopted.refresh(keys: keys) }
            return document
        }
        for document in [pins, hidden, bots, sessions, providers, favorites] as [GatewaySynced] + settings { sync.register(document) }

        // [ui-prefs-sync] Sync model favorites, visibility lists, folded providers, and presets with Hermes Desktop
        // and Webapp via `/api/ui-preferences` (Cloud / Webapp gateways) and on Mac via the user-granted `~/.hermes`
        // folder bookmark (`ui-preferences.json`).
        let modelPrefs = ModelPrefs(accountId: account.id)
        let httpChannel = GatewayUiPreferencesChannel(client: client)
        let localChannel: (any UiPreferencesChannel)? = Self.makeLocalChannel()
        let uiPrefs = UiPreferencesSync(accountId: account.id, modelPrefs: modelPrefs, providerPrefs: providers,
                                        httpChannel: httpChannel, localChannel: localChannel, readOnly: readOnly)
        uiPrefs.start()

        // Flush ModelPrefs mutations into SettingsSync immediately (no 300 ms window lost on quick app backgrounding).
        let accountId = account.id
        observers = [
            NotificationCenter.default.addObserver(forName: ModelPrefs.didChange, object: nil, queue: .main) { [weak self] note in
                if let changed = note.userInfo?["accountId"] as? String, changed != accountId { return }
                MainActor.assumeIsolated {
                    self?.settings.first(where: { $0.syncName == "settings" })?.checkNow()
                }
            },
            NotificationCenter.default.addObserver(forName: TeammateWaitsStore.didChange, object: nil, queue: .main) { [weak self] note in
                guard note.object == nil || (note.object as AnyObject) === TeammateWaitsStore.shared else { return }
                guard note.userInfo?[TeammateWaitsStore.sourceUserInfoKey] as? String == "local" else { return }
                MainActor.assumeIsolated {
                    self?.settings.first(where: { $0.syncName == "settings" })?.checkNow()
                }
            },
            NotificationCenter.default.addObserver(forName: HermesDesktopFolderAccess.didChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.uiPrefs?.setLocalChannel(Self.makeLocalChannel())
                }
            },
        ]

        self.sync = sync
        self.uiPrefs = uiPrefs
        self.pins = pins
        self.hidden = hidden
        self.bots = bots
        self.sessions = sessions
        self.providers = providers
        self.favorites = favorites
    }

    private static func makeLocalChannel() -> (any UiPreferencesChannel)? {
        #if targetEnvironment(macCatalyst)
        return HermesDesktopFolderAccess.shared.isConnected ? LocalUiPreferencesChannel(bookmark: .shared) : nil
        #else
        return nil
        #endif
    }

    func tearDown() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        uiPrefs?.stop()
        uiPrefs = nil
        sync?.shutdown()
        sync = nil
        pins?.syncChanged = nil
        hidden?.syncChanged = nil
        bots?.syncChanged = nil
        sessions?.syncChanged = nil
        providers?.syncChanged = nil
        favorites?.syncChanged = nil
        favorites = nil
        QuickTileStore.onLocalSave = nil
        for document in settings { document.close() }
        settings = []
    }

    /// [13-1] Sign Out and Remove Gateway delete the Sessions and Bots lists' device state and per-account model
    /// preferences: what this device remembers syncing of them goes too, so the next sign-in takes the gateway's copy
    /// rather than writing its empty one over every device's. Pins, removed artifacts, providers and global settings
    /// stay on the device, so their bookkeeping stays with them.
    static func forgetLists(accountId: String) {
        GatewaySync.forget(accountId: accountId, documents: ["bots", "sessions"])
        SettingsSync.forgetAccountKeys(accountId: accountId)
        UiPreferencesSync.forget(accountId: accountId)
    }

    /// App returned to foreground: check for changes made in Hermes Desktop / Webapp while away.
    func appDidBecomeActive() {
        uiPrefs?.pullSoon(force: true)
    }

    /// A roster arrived (or a bot changed): what another device wrote comes in, what waits here goes out.
    func rosterChanged() {
        for document in settings { document.checkNow() }
        sync?.pulled()
        uiPrefs?.pullSoon(force: false)
    }

    /// Leaving the app: flush any pending settings checks synchronously, then push in the background time iOS gives.
    func wentBackground() {
        for document in settings { document.checkNow() }
        let hasSyncPending = sync?.hasPending == true
        guard hasSyncPending || uiPrefs != nil else { return }
        let time = BackgroundTime.begin("Hermes HQ sync")
        let syncRef = sync
        let uiPrefsRef = uiPrefs
        Task { @MainActor in
            if let syncRef, syncRef.hasPending { await syncRef.flushNow() }
            if let uiPrefsRef { await uiPrefsRef.flushNow() }
            time.end()
        }
    }
}

/// After settings from another device were written underneath the screens: the theme and look repaint, and each
/// setting's own "changed" notice goes out so the pages that keep a copy read it again (screens built from
/// @AppStorage follow by themselves).
@MainActor enum SettingsAdopted {
    static func refresh(keys: [String]) {
        guard !keys.isEmpty else { return }
        Theme.shared.reload()
        AppearanceSetting.applyEverywhere()
        PromptLibrary.shared.reloadStored()
        if keys.contains(TeammateWaitsStore.stateKey) {
            TeammateWaitsStore.shared.reload()
        }
        let center = NotificationCenter.default
        for name in [IntroSplash.didChange, FileBrowserPref.didChange, MessageReactionsPref.didChange, ToolCallSettings.didChange,
                     KanbanTabOverride.didChange, AttachmentLimit.didChange, TalkController.readRepliesAloudChanged,
                     TalkController.engineChanged, MicButtonMode.didChange, PhoneVoiceChoice.changed, WordFixes.changed, ArtifactPins.viewChanged,
                     WorkingRing.didChange, ComposerStyle.didChange] {
            center.post(name: name, object: nil)
        }
        // Notify model pickers and UiPreferencesSync when model preferences arrive from another HQ device.
        let modelPrefixes = [
            ModelPrefs.favoritesKey + "|",
            ModelPrefs.presetsKey + "|",
            ModelPrefs.foldedKey + "|",
            ModelPrefs.recentsKey + "|",
        ]
        var accounts = Set<String>()
        for key in keys {
            if let prefix = modelPrefixes.first(where: { key.hasPrefix($0) }) {
                accounts.insert(String(key.dropFirst(prefix.count)))
            }
        }
        for accountId in accounts {
            let prefs = ModelPrefs(accountId: accountId)
            prefs.clearMissingStars()
            center.post(name: ModelPrefs.didChange, object: prefs, userInfo: ["accountId": accountId])
        }
    }
}
