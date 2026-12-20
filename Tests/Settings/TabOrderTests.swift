import Foundation
import Testing
@testable import HermesHQNative

/// [taborder] Settings › Tabs: what is stored, how a bad or partial list reads, which tabs can be turned off, and how
/// tabs are arranged. [customtabs] Hidden tabs and More pages as tabs.
@Suite struct TabOrderTests {
    private func defaults() -> UserDefaults {
        let name = "TabOrderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private let files = TabChoice.page("files")
    private let settings = TabChoice.page("settings")

    @Test func defaultTabsWhenNothingIsStored() {
        #expect(TabOrder.tabs(in: defaults()) == [.main(.bots), .main(.sessions), .main(.jobs), .main(.workspace)])
    }

    @Test func storesAMoveAndReadsItBack() {
        let defaults = defaults()
        #expect(TabOrder.set([.main(.sessions), .main(.bots), .main(.jobs), .main(.workspace)], in: defaults))
        #expect(TabOrder.tabs(in: defaults) == [.main(.sessions), .main(.bots), .main(.jobs), .main(.workspace)])
        #expect(defaults.stringArray(forKey: TabOrder.key) == ["sessions", "bots", "jobs", "workspace"])
        #expect(!TabOrder.set([.main(.sessions), .main(.bots), .main(.jobs), .main(.workspace)], in: defaults))   // no change
    }

    @Test func theDefaultIsStoredAsNothing() {
        let defaults = defaults()
        TabOrder.set([.main(.jobs), .main(.bots)], in: defaults)
        #expect(TabOrder.set(TabOrder.defaultTabs, in: defaults))
        #expect(defaults.object(forKey: TabOrder.key) == nil)
    }

    @Test func build448OrdersReadAsTheyWere() {
        // Build 448 stored every main tab, in the owner's order.
        let defaults = defaults()
        defaults.set(["workspace", "sessions", "bots", "jobs"], forKey: TabOrder.key)
        #expect(TabOrder.tabs(in: defaults) == [.main(.workspace), .main(.sessions), .main(.bots), .main(.jobs)])
    }

    @Test func hidesTabsAndAddsMorePages() {
        // Mark: no Bots, Sessions first, Files as a tab.
        let defaults = defaults()
        #expect(TabOrder.set([.main(.sessions), .main(.jobs), files], in: defaults))
        #expect(defaults.stringArray(forKey: TabOrder.key) == ["sessions", "jobs", "page.files"])
        #expect(TabOrder.tabs(in: defaults) == [.main(.sessions), .main(.jobs), files])
    }

    @Test func aBadListIsCleanedUp() {
        // Repeats, More, unknown names and unknown pages are dropped; the list keeps at most four tabs.
        let defaults = defaults()
        defaults.set(["sessions", "more", "nonsense", "page.nope", "sessions", 7, "page.files"], forKey: TabOrder.key)
        #expect(TabOrder.tabs(in: defaults) == [.main(.sessions), files])
        #expect(TabOrder.normalized([.main(.bots), .main(.jobs), files, settings, .main(.workspace)], limit: TabOrder.barLimit)
                == [.main(.bots), .main(.jobs), files, settings])
        // A launch argument (`-hqn.tabOrder "(sessions, jobs)"`) arrives as an array of strings.
        defaults.set(["sessions", "jobs"] as NSArray, forKey: TabOrder.key)
        #expect(TabOrder.tabs(in: defaults) == [.main(.sessions), .main(.jobs)])
    }

    @Test func botsOrSessionsAlwaysStays() {
        // Neither left: Bots comes back first. Over the limit: the last page goes, never a list.
        #expect(TabOrder.normalized([.main(.jobs), files]) == [.main(.bots), .main(.jobs), files])
        #expect(TabOrder.normalized([]) == [.main(.bots)])
        #expect(TabOrder.normalized([.main(.jobs), files, settings, .main(.workspace), .main(.sessions)], limit: TabOrder.barLimit)
                == [.main(.jobs), files, settings, .main(.sessions)])
        let tabs: [TabChoice] = [.main(.sessions), .main(.jobs)]
        #expect(!TabOrder.canHide(.main(.sessions), from: tabs))
        #expect(TabOrder.canHide(.main(.jobs), from: tabs))
        #expect(TabOrder.canHide(.main(.bots), from: [.main(.bots), .main(.sessions)]))
        #expect(!TabOrder.canHide(.main(.bots), from: tabs))   // not shown
    }

    @Test func fullBarReplacesInPlaceAndNeverLosesTheLastChatList() throws {
        let tabs = try #require(TabOrder.replacing(.main(.bots), with: settings, in: TabOrder.defaultTabs))
        #expect(tabs == [settings, .main(.sessions), .main(.jobs), .main(.workspace)])
        #expect(TabOrder.replacing(.main(.sessions), with: files, in: tabs) == nil)
        #expect(TabOrder.replacing(.main(.sessions), with: .main(.bots), in: tabs)
                == [settings, .main(.bots), .main(.jobs), .main(.workspace)])
        #expect(TabOrder.replacing(.main(.jobs), with: settings, in: tabs) == nil)
        #expect(TabOrder.replacing(.main(.jobs), with: .main(.more), in: tabs) == nil)
        #expect(TabOrder.replacing(.main(.jobs), with: .page("unknown"), in: tabs) == nil)
        #expect(TabOrder.replacing(.main(.bots), with: files, in: tabs) == nil)
        let defaults = defaults()
        TabOrder.set(tabs, for: "one", in: defaults)
        #expect(TabOrder.tabs(for: "one", in: defaults) == tabs)
        #expect(TabOrder.tabs(for: "two", in: defaults) == TabOrder.defaultTabs)
    }

    @Test func openClawEditsOnlyTheTabsItCanShow() {
        let defaults = TabOrder.displayed(TabOrder.defaultTabs, openClaw: true)
        #expect(defaults == [.main(.sessions), .main(.jobs)])
        let filled = defaults + [files, settings]
        #expect(TabOrder.normalized(filled, limit: TabOrder.barLimit) == filled)
        #expect(TabOrder.replacing(.main(.sessions), with: .page("openclaw-skills"), in: filled) == nil)
        let legacy: [TabChoice] = [files, .main(.workspace), .main(.bots), settings]
        #expect(TabOrder.displayed(legacy, openClaw: true) == [files, .main(.sessions), settings])
        #expect(TabOrder.displayed(legacy, openClaw: false) == legacy)
    }

    @MainActor @Test func allRegisteredPageChoicesHaveStableTags() {
        for id in ["shopping", "openclaw-questions", "openclaw-memory-import", PluginCatalogEntry.gbrainRowID] {
            let tab = TabChoice.page(id)
            #expect(tab.tag > TabChoice.page("openclaw-labs").tag)
            #expect(TabChoice(tag: tab.tag) == tab)
            #expect(TabChoice(key: tab.key) == tab)
            #expect(TabOrderPage.fallback(id).symbol != "square.dashed")
        }
        let brain = TabChoice.page(PluginCatalogEntry.gbrainRowID)
        #expect(brain.tag == TabChoice.page("openclaw-memory-import").tag + 1)
        #expect(!TabOrder.defaultTabs.contains(brain))
        let inbox = TabChoice.page("inbox")
        #expect(inbox.tag == brain.tag + 1)
        #expect(TabChoice(tag: inbox.tag) == inbox)
        #expect(TabChoice(key: "page.inbox") == inbox)
        #expect(!TabOrder.defaultTabs.contains(inbox))
        #expect(TabOrderPage.fallback("inbox").title == "Inbox")
        #expect(TabOrderPage.fallback("inbox").symbol == "tray")
        #expect(!MorePages.openClawPageIDs.contains("inbox"))
        let saved = defaults()
        let tabs: [TabChoice] = [.main(.sessions), brain, inbox, files]
        #expect(TabOrder.set(tabs, in: saved))
        #expect(TabOrder.tabs(in: saved) == tabs)
    }

    @Test func theMacSidebarHoldsEveryPlace() {
        // [mac-sidebar] Owner 2026-10-31: no cap of four in the Mac's sidebar. The iPhone's and iPad's bar keep it.
        #expect(TabOrder.barLimit == 4)
        #expect(TabOrder.sidebarLimit == HQTab.movable.count + TabChoice.pageIDs.count)
        let every = HQTab.movable.map(TabChoice.main) + TabChoice.pageIDs.map(TabChoice.page)
        #expect(TabOrder.normalized(every, limit: TabOrder.sidebarLimit) == every)
        #expect(TabOrder.normalized(every, limit: TabOrder.barLimit) == Array(every.prefix(4)))
        // Repeats still go, and with neither list Bots still leads, with every page kept.
        let pages = TabChoice.pageIDs.map(TabChoice.page)
        #expect(TabOrder.normalized(pages + pages, limit: TabOrder.sidebarLimit) == [.main(.bots)] + pages)
        #if targetEnvironment(macCatalyst)
        #expect(TabOrder.limit == TabOrder.sidebarLimit)
        #else
        #expect(TabOrder.limit == TabOrder.barLimit)
        #endif
        // Stored and read back whole (the default argument is this device's limit).
        let defaults = defaults()
        TabOrder.set(every, in: defaults)
        #expect(TabOrder.tabs(in: defaults).count == min(every.count, TabOrder.limit))
    }

    @MainActor @Test func numberKeysPickPlaces() {
        // ⌘1… pick the places in order; on the Mac ⌘9 picks the ninth, or with more than nine the last, and More (no
        // sidebar row there) takes no number (Mac polish #18).
        let five = [100, 101, 102, 103, 104]   // five places, More not among them
        #expect(KeyCommands.tabIndex(forShortcut: 0, among: five) == 0)
        #expect(KeyCommands.tabIndex(forShortcut: 4, among: five) == 4)
        #expect(KeyCommands.tabIndex(forShortcut: 4, among: Array(five.prefix(3))) == nil)
        #expect(KeyCommands.shortcut(forTab: 1, among: five) == 2)
        #if targetEnvironment(macCatalyst)
        let places = Array(100..<113) + [HQTab.more.rawValue]   // thirteen places, then More
        #expect(KeyCommands.tabIndex(forShortcut: 7, among: places) == 7)
        #expect(KeyCommands.tabIndex(forShortcut: 8, among: Array(100..<109) + [HQTab.more.rawValue]) == 8)
        #expect(KeyCommands.tabIndex(forShortcut: 8, among: places) == 12)
        #expect(KeyCommands.tabIndex(forShortcut: 8, among: Array(100..<106)) == nil)
        #expect(KeyCommands.shortcut(forTab: 12, among: places) == 9)
        #expect(KeyCommands.shortcut(forTab: 13, among: places) == nil)   // More
        #expect(KeyCommands.shortcut(forTab: 8, among: places) == nil)
        #expect(KeyCommands.shortcut(forTab: 8, among: Array(100..<109)) == 9)
        #else
        #expect(KeyCommands.tabIndex(forShortcut: 4, among: HQTab.allCases.map(\.rawValue)) == 4)   // More is ⌘5 there
        #expect(KeyCommands.shortcut(forTab: 5, among: Array(100..<106)) == nil)
        #endif
    }

    @Test func arrangesTabsByTagWithMoreLast() {
        let built = [0, 1, 2, 3, 4]   // as MainTabController builds them
        #expect(TabOrder.arranged(built, tabs: [.main(.sessions), .main(.bots), .main(.jobs), .main(.workspace)]) { $0 } == [1, 0, 2, 3, 4])
        #expect(TabOrder.arranged(built, tabs: [.main(.workspace), .main(.jobs), .main(.sessions), .main(.bots)]) { $0 } == [3, 2, 1, 0, 4])
        // No More tab (no More rows), and an already arranged list arranged again.
        #expect(TabOrder.arranged([0, 1, 2, 3], tabs: [.main(.jobs), .main(.sessions), .main(.bots), .main(.workspace)]) { $0 } == [2, 1, 0, 3])
        #expect(TabOrder.arranged([2, 1, 0, 3, 4], tabs: [.main(.jobs), .main(.sessions), .main(.bots), .main(.workspace)]) { $0 } == [2, 1, 0, 3, 4])
        // Only Bots and Sessions (no gateway: previews and tests).
        #expect(TabOrder.arranged([0, 1], tabs: [.main(.sessions), .main(.bots), .main(.jobs), .main(.workspace)]) { $0 } == [1, 0])
    }

    @Test func leavesHiddenTabsOutAndPlacesPageTabs() {
        let built = [0, 1, 2, 3, files.tag, 4]
        #expect(TabOrder.arranged(built, tabs: [.main(.sessions), files, .main(.jobs)]) { $0 } == [1, files.tag, 2, 4])
        // A chosen page this gateway lacks was never built: the others keep their order.
        #expect(TabOrder.arranged([0, 1, 2, 3, 4], tabs: [.main(.sessions), files, .main(.jobs)]) { $0 } == [1, 2, 4])
    }

    @Test func tagsMatchTheOldPlacesAndPagesSitAbove() {
        // A tab saved by an older build was its place in the default order; it must read as the same tab.
        #expect(HQTab.allCases.map(\.rawValue) == [0, 1, 2, 3, 4])
        #expect(HQTab.allCases.allSatisfy { HQTab(key: $0.key) == $0 })
        #expect(files.tag == 100 && settings.tag == 111)
        for id in TabChoice.pageIDs {
            let page = TabChoice.page(id)
            #expect(TabChoice(tag: page.tag) == page && TabChoice(key: page.key) == page)
        }
        #expect(TabChoice(tag: HQTab.more.rawValue) == nil && TabChoice(key: "more") == nil)
        #expect(HQTab.bots.otherList == .sessions && HQTab.sessions.otherList == .bots && HQTab.jobs.otherList == nil)
    }

    @Test func eachGatewayKeepsItsOwnTabLayout() {
        let defaults = defaults()
        let gw1 = "https://one.example.com|user"
        let gw2 = "https://two.example.com|user"
        let gw3 = "https://three.example.com|user"

        // All start at default.
        #expect(TabOrder.tabs(for: gw1, in: defaults) == TabOrder.defaultTabs)
        #expect(TabOrder.tabs(for: gw2, in: defaults) == TabOrder.defaultTabs)
        #expect(TabOrder.tabs(for: gw3, in: defaults) == TabOrder.defaultTabs)

        // Editing gateway 1 does not affect gateway 2 or 3.
        #expect(TabOrder.set([.main(.sessions), files], for: gw1, in: defaults))
        #expect(TabOrder.tabs(for: gw1, in: defaults) == [.main(.sessions), files])
        #expect(TabOrder.tabs(for: gw2, in: defaults) == TabOrder.defaultTabs)
        #expect(TabOrder.tabs(for: gw3, in: defaults) == TabOrder.defaultTabs)

        // Editing gateway 2 gives it a different layout without affecting 1 or 3.
        #expect(TabOrder.set([.main(.jobs), .main(.bots), settings], for: gw2, in: defaults))
        #expect(TabOrder.tabs(for: gw1, in: defaults) == [.main(.sessions), files])
        #expect(TabOrder.tabs(for: gw2, in: defaults) == [.main(.jobs), .main(.bots), settings])
        #expect(TabOrder.tabs(for: gw3, in: defaults) == TabOrder.defaultTabs)

        // Resetting gateway 1 back to default clears its key (no legacy global key present) and leaves gateway 2 alone.
        #expect(TabOrder.set(TabOrder.defaultTabs, for: gw1, in: defaults))
        #expect(defaults.object(forKey: TabOrder.key(for: gw1)) == nil)
        #expect(TabOrder.tabs(for: gw1, in: defaults) == TabOrder.defaultTabs)
        #expect(TabOrder.tabs(for: gw2, in: defaults) == [.main(.jobs), .main(.bots), settings])
    }

    @Test func fallsBackToLegacyGlobalOrderUntilGatewayEditsItsOwn() {
        let defaults = defaults()
        let gw1 = "https://one.example.com|user"
        let gw2 = "https://two.example.com|user"
        defaults.set(["sessions", "jobs"], forKey: TabOrder.key)

        // Both inherit the legacy global layout (or -hqn.tabOrder launch argument) until edited.
        #expect(TabOrder.tabs(for: gw1, in: defaults) == [.main(.sessions), .main(.jobs)])
        #expect(TabOrder.tabs(for: gw2, in: defaults) == [.main(.sessions), .main(.jobs)])

        // Resetting gateway 1 to defaults stores its own explicit default so it does not revert to the legacy global key.
        #expect(TabOrder.set(TabOrder.defaultTabs, for: gw1, in: defaults))
        #expect(TabOrder.tabs(for: gw1, in: defaults) == TabOrder.defaultTabs)
        #expect(TabOrder.tabs(for: gw2, in: defaults) == [.main(.sessions), .main(.jobs)])

        // resetAll clears both the legacy key and every per-gateway key.
        TabOrder.resetAll(in: defaults)
        #expect(defaults.object(forKey: TabOrder.key) == nil)
        #expect(defaults.object(forKey: TabOrder.key(for: gw1)) == nil)
        #expect(TabOrder.tabs(for: gw1, in: defaults) == TabOrder.defaultTabs)
        #expect(TabOrder.tabs(for: gw2, in: defaults) == TabOrder.defaultTabs)
    }
}
