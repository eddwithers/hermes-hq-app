// More and Settings organization invariants: section order, row homes, Mac Settings categories, and search routing.

import Testing
import UIKit
@testable import HermesHQNative

@MainActor @Suite struct SettingsOrganizationTests {
    @Test func moreSectionsFollowTaskOrder() {
        #expect(PagesTabs.sectionOrder == ["community", "account", "settings", "workspace", "files", "channels",
                                          "apps", "plugins", "insights", "personal", "system"])
        let pages = Dictionary(grouping: MorePages.pages, by: \.section)
        #expect(Set(MorePages.pages.map(\.id)).count == MorePages.pages.count)
        #expect(MorePages.openClawPageIDs.isSubset(of: MorePages.pages.map(\.id)))
        func ordered(_ group: String) -> [String] {
            (pages[group] ?? []).sorted { $0.order < $1.order }.map(\.id)
        }
        #expect(ordered("workspace") == ["tasks", "inbox"])
        #expect(ordered("files") == ["files", "review", "terminal"])
        #expect(ordered("channels") == ["profiles", "messaging", "import-sessions"])
        #expect(ordered("apps") == [PluginCatalogEntry.gbrainRowID, "webhooks"])
        #expect(!MorePages.openClawPageIDs.contains(PluginCatalogEntry.gbrainRowID))
        #if targetEnvironment(macCatalyst)
        #expect(PagesTabs.toolPages.contains(PluginCatalogEntry.gbrainRowID))
        #endif
        #expect(ordered("insights") == ["command-center", "usage", "spawn-tree", "star-map"])
        for (id, group) in pages {
            #expect(PagesTabs.sectionOrder.contains(id))
            #expect(Set(group.map(\.header)).count == 1)
        }
    }

    @Test func settingsGroupsAreFlatAndEveryPageHasOneHome() {
        let directory = SettingsDirectory(openClaw: false, connected: true, hasConfig: true)
        #expect(directory.groups.map(\.items) == [
            [.appearance, .chat, .notifications, .sounds, .deviceAccess],
            [.config("model"), .providers, .keys, .billing],
            [.config("chat"), .config("voice"), .config("memory"), .proactivity],
            [.capabilities, .config("workspace"), .config("browser"), .config("safety"), .config("advanced")],
            [.passwords, .shopping], [.backup, .about],
        ])
        let items = directory.groups.flatMap(\.items)
        #expect(Set(items).count == items.count)
        #expect(Set(items.map(\.rowIdentifier)).count == items.count)
        for section in ConfigCatalog.sections { #expect(directory.contains(.config(section.id))) }
        for item in items {
            #expect(SettingsDestination(storageKey: item.storageKey) == item)
            #expect(SettingsDestination.section(forRootID: item.storageKey) == item)
            #expect(UIImage(systemName: item.symbol()) != nil)
        }
        let offline = SettingsDirectory(openClaw: false, connected: false, hasConfig: false)
        #expect(offline.contains(.config("voice")))
        #expect(!offline.contains(.config("model")))
        #expect(!offline.contains(.shopping))
        #expect(!offline.contains(.backup))
    }

    @Test func everyNativeOpenClawPageHasAnExplicitHome() {
        // The work pages registered in M2Wiring are also eligible for tabs. The shared
        // Files, Channels and Status routes use their existing More IDs.
        let work: Set<String> = [
            "openclaw-workboard", "openclaw-dashboards", "openclaw-questions", "openclaw-custodian",
            "openclaw-live", "openclaw-systems",
            "openclaw-skills", "openclaw-skill-workshop", "openclaw-plugins", "openclaw-mcp",
            "openclaw-dreaming", "openclaw-activity", "openclaw-memory", "openclaw-meetings",
        ]
        let native = Set(SettingsSearch.openClawMoreKeywords.keys)
        let outsideSettings = native.filter { !SettingsDirectory.isSetupPage($0) }
        #expect(outsideSettings == work.union(native.intersection(MorePages.openClawPageIDs)))
        #expect(work.isSubset(of: TabChoice.pageIDs))
    }

    @Test func openClawSeparatesSetupFromWorkAndRestoresOnlyAvailablePages() {
        let directory = SettingsDirectory(openClaw: true, connected: true, hasConfig: false)
        let disconnected = SettingsDirectory(openClaw: true, connected: false, hasConfig: false)
        let entries = Set(SettingsSearch.openClawPages.map(\.id))
        let items = directory.groups.flatMap(\.items)
        #expect(Set(items).count == items.count)
        for item in directory.groups.flatMap(\.items) {
            guard case .openClaw(let id) = item else { continue }
            #expect(entries.contains(item.storageKey))
            #expect(!disconnected.contains(item))
            #expect(SettingsDirectory.isSetupPage("openclaw-" + id))
            #expect(SettingsDestination(storageKey: "more:openclaw-" + id) == item)
            #expect(UIImage(systemName: item.symbol()) != nil)
        }
        for id in ["workboard", "skills", "questions", "live", "memory", "meetings", "activity", "dashboards"] {
            #expect(!SettingsDirectory.isSetupPage("openclaw-" + id))
        }
        for item: SettingsDestination in [.capabilities, .shopping, .providers, .deviceAccess, .config("voice"), .notifications] {
            #expect(!directory.contains(item))
            #expect(!disconnected.contains(item))
        }
        #expect(disconnected.groups.flatMap(\.items) == [.appearance, .chat, .sounds, .about])
    }

    @Test func searchingDisplayedPageNamesTakesYouThereFirst() {
        let index = SettingsSearch.index(tasks: true, calls: true)
        for (label, route) in [("Appearance", "appearance"), ("Chat", "chat"), (SettingsSearch.soundsSection, "sounds"),
                               ("Models", "config:model"), ("Advanced", "config:advanced"),
                               ("Workspace & Tasks", "config:workspace"), ("Voice & Calls", "config:voice"),
                               ("Replies & Attachments", "config:chat"), ("Chat Behavior", "config:chat"),
                               ("Edit Tabs", "tab-order"), ("Backup & Reset", "backup-reset")] {
            #expect(SettingsSearch.results(label, in: index).first?.target == .root(route), "\(label)")
        }
        #expect(SettingsSearch.results("UI Scale", in: index).first?.context == "Appearance")
        #expect(SettingsSearch.results("check for plugin updates", in: index).first?.context == "Capabilities")
    }

    #if DEBUG
    @Test func chatBackgroundSearchOpensAppearance() throws {
        let services = FakeAppServices()
        services.account = FakeOpenClawNativeClient().account
        let root = SettingsRootController(services: services)
        let navigation = UINavigationController(rootViewController: root)
        root.router.navigation = navigation
        let look = SettingsSearch.openClawIndex(connected: false, openClawLook: true)
        let target = try #require(SettingsSearch.results("Contour Lines", in: look).first?.target)
        #expect(target == .root(AppearanceRows.chatBackground))
        root.open(target: target)
        #expect(navigation.viewControllers.count == 2)
        #expect(navigation.topViewController?.title == AppearancePage.title)
        navigation.popViewController(animated: false)
        #expect(navigation.topViewController === root)
    }

    @Test func nativeChatBackgroundSearchKeepsBackgroundsAsParent() async throws {
        let services = FakeAppServices()
        services.account = FakeOpenClawNativeClient().account
        let root = SettingsRootController(services: services)
        let navigation = UINavigationController(rootViewController: root)
        root.router.navigation = navigation
        navigation.loadViewIfNeeded()
        let native = SettingsSearch.openClawIndex(connected: false, openClawLook: false)
        let target = try #require(SettingsSearch.results("Chat Background", in: native).first?.target)
        #expect(target == .root("background:chats"))
        root.open(target: target)
        // UIKit can install a batch of view controllers on the next run loop turn.
        for _ in 0..<50 where navigation.viewControllers.count < 3 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(navigation.viewControllers.map(\.title) == [root.title, "Backgrounds", "Chat Background"])
        #expect(navigation.topViewController?.title == "Chat Background")
        navigation.popViewController(animated: false)
        #expect(navigation.topViewController?.title == "Backgrounds")
    }

    @Test func taskProgressSearchOpensChatAndBackReturnsToSettings() throws {
        let services = FakeAppServices()
        services.account = FakeOpenClawNativeClient().account
        let root = SettingsRootController(services: services)
        let navigation = UINavigationController(rootViewController: root)
        root.router.navigation = navigation
        let entries = SettingsRootModel.searchEntries(services: services, kanbanTabShown: false)
        let target = try #require(SettingsSearch.results("Show Task Progress", in: entries).first?.target)
        #expect(target == .root(ChatSettingsRows.showTaskProgress))
        root.open(target: target)
        #expect(navigation.viewControllers.count == 2)
        #expect(navigation.topViewController?.title == ChatSettingsPage.title)
        navigation.popViewController(animated: false)
        #expect(navigation.topViewController === root)
    }

    @Test func searchUsesTheSameHeadingsAndAvailabilityAsTheList() {
        let services = FakeAppServices()
        let entries = SettingsRootModel.searchEntries(services: services, kanbanTabShown: false)
        let directory = SettingsDirectory(services: services)
        for item: SettingsDestination in [.appearance, .chat, .sounds, .about, .config("voice")] {
            let group = directory.groups.first { $0.items.contains(item) }
            let entry = entries.first { $0.target == .root(item.storageKey) }
            #expect(entry != nil)
            #expect(entry?.context == group?.title)
        }
        for id in ["backup-reset", "billing", "row:check-plugin-updates", SettingsSearch.kanbanTabTarget] {
            #expect(!entries.contains { $0.target == .root(id) })
        }
    }

    @Test func directResultsPushExactlyOnePageAboveSettings() {
        let root = SettingsRootController(services: FakeAppServices())
        let navigation = UINavigationController(rootViewController: root)
        root.router.navigation = navigation
        for (target, title) in [("appearance", "Appearance"), ("chat", "Chat"), ("sounds", SoundsHapticsPage.title),
                                ("backup-reset", "Backup & Reset"), ("row:plugin-update-checks", "Capabilities")] {
            root.open(target: .root(target))
            #expect(navigation.viewControllers.count == 2)
            #expect(navigation.topViewController?.title == title)
            navigation.popToRootViewController(animated: false)
        }
    }
    #endif

    @Test func taskProgressDefaultsOnAndNotifiesOpenChatsOncePerChange() {
        let key = ChatProgressPreference.key
        let defaults = UserDefaults.standard
        let before = defaults.object(forKey: key)
        defer { defaults.set(before, forKey: key) }
        defaults.removeObject(forKey: key)
        #expect(ChatProgressPreference.isEnabled)
        var changes: [Bool] = []
        let observer = NotificationCenter.default.addObserver(forName: ChatProgressPreference.didChange,
                                                               object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { changes.append(ChatProgressPreference.isEnabled) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        ChatProgressPreference.isEnabled = false
        ChatProgressPreference.isEnabled = false
        #expect(defaults.object(forKey: key) as? Bool == false)
        ChatProgressPreference.isEnabled = true
        #expect(changes == [false, true])
    }

    @Test func macSettingsCategoriesAreBalanced() {
        #expect(SettingsCategory.allCases == [.general, .appearance, .chat, .gateway, .accounts, .tools, .about])
        #expect(SettingsCategory.accounts.title == "Accounts & Keys")
    }

    #if targetEnvironment(macCatalyst)
    @Test func sidebarMenusLinkToSettingsWithoutSwitchingBotLayouts() {
        func titles(in menu: UIMenu) -> [String] {
            menu.children.flatMap { element -> [String] in
                if let submenu = element as? UIMenu { return titles(in: submenu) }
                return [element.title]
            }
        }
        for menu in [SidebarEditing.spaceMenu(), SidebarEditing.rowMenu(for: .main(.sessions))] {
            let actions = titles(in: menu)
            #expect(!actions.contains("Bots in Sidebar"))
            #expect(actions.contains("Sidebar Settings…"))
            #expect(actions.contains("Plan Usage"))
        }
        let sidebar = SettingsSearch.results("Sidebar", in: SettingsSearch.index())
        #expect(sidebar.first?.target == .root("tab-order"))
        #expect(SettingsDestination.section(forRootID: "tab-order") == .appearance)
    }
    #endif

    @Test func navigatorCategoriesMatchNewHomes() {
        for id in ["vault", "providers", "keys", "billing"] {
            #expect(SettingsNavigator.category(of: id) == .accounts, "\(id)")
        }
        for id in ["tile-model", "phone-calls", "browser-use-cloud", "sessions", "backup-reset", "attachment-limit"] {
            #expect(SettingsNavigator.category(of: id) == .gateway, "\(id)")
        }
        for id in ["notifications", "device-access", "sound-picker", "proactivity-beta"] {
            #expect(SettingsNavigator.category(of: id) == .general, "\(id)")
        }
        #expect(SettingsNavigator.category(of: "tool-calls") == .chat)
        #expect(SettingsNavigator.category(of: "capabilities") == .tools)
        #expect(SettingsNavigator.category(of: "about") == .about)
    }

    @Test func rootRowRoutingCoversAppearanceChatSoundsAndTasks() {
        #expect(AppearanceRows.contains(AppearanceRows.thinkingBar))
        #expect(SettingsRootModel.category(ofRow: AppearanceRows.thinkingBar) == .appearance)
        #expect(AppearanceRows.contains(AppearanceRows.windowTransparency) == DeviceWord.isMac)
        #expect(SettingsRootModel.category(ofRow: AppearanceRows.windowTransparency) == (DeviceWord.isMac ? .appearance : nil))
        #expect(SettingsRootModel.category(ofRow: SoundsHapticsRows.completionSound) == .general)
        #expect(SettingsRootModel.category(ofRow: SoundsHapticsRows.sound) == .general)
        #expect(SettingsRootModel.category(ofRow: ChatSettingsRows.resumeLastChat) == .general)
        #expect(SettingsRootModel.category(ofRow: ChatSettingsRows.tips) == .general)
        #expect(SettingsRootModel.category(ofRow: ChatSettingsRows.showFileChanges) == .chat)
        #expect(SettingsRootModel.category(ofRow: ChatSettingsRows.showTaskProgress) == .chat)
        #expect(SettingsRootModel.category(ofRow: ChatSettingsRows.sendWhileBusy) == .chat)
        #expect(SettingsRootModel.category(ofRow: "row:tasks") == .gateway)
        #expect(SettingsRootModel.category(ofRow: "row:plugin-update-checks") == .tools)
        #expect(SettingsRootModel.category(ofRow: "row:check-plugin-updates") == .tools)
    }

    @Test func searchIndexReflectsReorganizedHomes() {
        let index = SettingsSearch.index()
        #expect(SettingsSearch.results("thinking bar", in: index).first?.context == "Appearance")
        #if targetEnvironment(macCatalyst)
        #expect(SettingsSearch.results("window transparency", in: index).first?.target == .root(AppearanceRows.windowTransparency))
        #expect(SettingsSearch.results("frosted", in: index).contains { $0.target == .root(AppearanceRows.windowTransparency) })
        #endif
        #expect(SettingsSearch.results("tasks", in: index).first?.context == "Workspace & Tasks")
        for query in ["phone calls", "samplehost API key", "samplehst", "voice connection"] {
            #expect(SettingsSearch.results(query, in: index).first?.target == .root("phone-calls"))
        }
        #expect(!TabChoice.pageIDs.contains("phone-calls"))
        #expect(SettingsSearch.results("backup", in: index).contains { $0.target == .root("backup-reset") })
        #expect(SettingsSearch.results("export", in: index).first?.target == .action("export"))
    }

    @Test func macInWindowSettingsSectionsMatchIOSParity() {
        // Round-trip every section kind through its persisted storageKey
        let samples: [MacSettingsSection] = [
            .gateway, .appearance, .chat, .notifications, .sounds, .deviceAccess, .proactivity,
            .config("model"), .config("voice"), .config("advanced"), .capabilities,
            .passwords, .providers, .keys, .billing, .more("profiles"), .backup, .about
        ]
        for section in samples {
            #expect(MacSettingsSection(storageKey: section.storageKey) == section, "\(section.storageKey)")
        }
        // Legacy category mapping ensures router.jump(.gateway) never throws Advanced/Voice back to Models
        #expect(MacSettingsSection.config("model").legacyCategory == .gateway)
        #expect(MacSettingsSection.config("advanced").legacyCategory == .gateway)
        #expect(MacSettingsSection.config("voice").legacyCategory == .gateway)
        #expect(MacSettingsSection.gateway.legacyCategory == .gateway)
        #expect(MacSettingsSection.providers.legacyCategory == .accounts)
        #expect(MacSettingsSection.passwords.legacyCategory == .accounts)
        #expect(MacSettingsSection.capabilities.legacyCategory == .tools)
        #expect(MacSettingsSection.more("profiles").legacyCategory == .tools)
        // Root IDs map directly to the exact iOS-matched sidebar section
        #expect(MacSettingsSection.section(forRootID: "gateway") == .gateway)
        #expect(MacSettingsSection.section(forRootID: "theme") == .appearance)
        #expect(MacSettingsSection.section(forRootID: "tab-order") == .appearance)
        #expect(MacSettingsSection.section(forRootID: "tool-calls") == .chat)
        #expect(MacSettingsSection.section(forRootID: "sound-picker") == .sounds)
        #expect(MacSettingsSection.section(forRootID: "phone-calls") == .config("voice"))
        #expect(MacSettingsSection.section(forRootID: "browser-use-cloud") == .config("browser"))
        #expect(MacSettingsSection.section(forRootID: "sessions") == .config("workspace"))
        #expect(MacSettingsSection.section(forRootID: "tile-model") == .config("model"))
        #expect(MacSettingsSection.section(forRootID: "auxiliary-models") == .config("model"))
        #expect(MacSettingsSection.section(forRootID: "capabilities") == .capabilities)
        #expect(MacSettingsSection.section(forRootID: "connectors") == .capabilities)
        #expect(MacSettingsSection.section(forRootID: ComposioRow.id) == .capabilities)
        #expect(MacSettingsSection.section(forRootID: "vault") == .passwords)
        #expect(MacSettingsSection.section(forRootID: "providers") == .providers)
        #expect(MacSettingsSection.section(forRootID: "keys") == .keys)
        #expect(MacSettingsSection.section(forRootID: "billing") == .billing)
        #expect(MacSettingsSection.section(forRootID: "backup-reset") == .backup)
        #expect(MacSettingsSection.section(forRootID: "about") == .about)
        #expect(MacSettingsSection.section(forRootID: "licenses") == .about)
        #expect(MacSettingsSection.section(forRootID: "diagnostics") == .about)
        // Row IDs land on their owning section
        #expect(MacSettingsSection.section(forRowID: AppearanceRows.thinkingBar) == .appearance)
        #expect(MacSettingsSection.section(forRowID: AppearanceRows.chatBackground) == .appearance)
        #expect(MacSettingsSection.section(forRowID: ChatSettingsRows.showFileChanges) == .chat)
        #expect(MacSettingsSection.section(forRowID: ChatSettingsRows.showTaskProgress) == .chat)
        #expect(MacSettingsSection.section(forRowID: "row:share-menu") == .chat)
        #expect(MacSettingsSection.section(forRowID: SoundsHapticsRows.completionSound) == .sounds)
        #expect(MacSettingsSection.section(forRowID: "row:plugin-update-checks") == .capabilities)
        #expect(MacSettingsSection.section(forRowID: "row:check-plugin-updates") == .capabilities)
        #expect(MacSettingsSection.section(forRowID: "row:tasks") == .config("workspace"))
    }
}
