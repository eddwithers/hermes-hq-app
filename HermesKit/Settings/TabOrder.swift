// [taborder] Settings › Appearance › Tabs (a tester, Nous Research Discord 2026-10-29: "I am not much of a Bot guy
// and preferred using the sessions"): which tabs the bar shows on this device, and in what order. Bots, Sessions, Jobs
// and the Kanban or Artifacts tab can each be hidden or moved, and a More page (Files, Changes, Settings…) can be a
// tab of its own. Up to four tabs, then More, which always stays last. Bots or Sessions always stays: chats open
// there. [mac-sidebar] The Mac's sidebar has no such cap (owner 2026-10-31: "you should be able to add more options to
// the sidebar"): every main tab and every More page can have a row of its own there, as Mail's and Finder's places. Code that opens a tab asks for it by what it is (`HQTab`), never by its place in the bar.

import Foundation

/// The main tabs by what they are. The raw value is the tag on the tab's bar item, and also the place each tab had
/// before tabs could move, so a tab saved by an older build (an index then) reads as the same tab.
nonisolated enum HQTab: Int, CaseIterable, Sendable {
    case bots = 0, sessions, jobs, workspace, more

    /// The tabs Settings › Tabs moves and hides, in their default order. More is not one of them.
    static let movable: [HQTab] = [.bots, .sessions, .jobs, .workspace]

    /// How the tabs are stored (readable in a launch argument: `-hqn.tabOrder "(sessions, jobs)"`).
    var key: String {
        switch self {
        case .bots: "bots"
        case .sessions: "sessions"
        case .jobs: "jobs"
        case .workspace: "workspace"
        case .more: "more"
        }
    }

    init?(key: String) {
        guard let tab = HQTab.allCases.first(where: { $0.key == key }) else { return nil }
        self = tab
    }

    /// [customtabs] The list tab a chat opens on while this one is hidden (one of the two always shows).
    var otherList: HQTab? {
        switch self {
        case .bots: .sessions
        case .sessions: .bots
        default: nil
        }
    }
}

/// [customtabs] A tab the bar can show: a main tab, or a More page (its More row's id) as a tab of its own.
nonisolated enum TabChoice: Hashable, Sendable {
    case main(HQTab)
    case page(String)

    /// The More pages that can be tabs (every slot but a retired page's).
    static let pageIDs = tagSlots.filter { retired[$0] == nil }
    /// Every page that has ever been a tab, in tag order. A page's tag is 100 + its place here, so new pages go at the
    /// end, and a retired page keeps its slot (the pages after it keep their tags).
    private static let tagSlots = ["files", "review", "command-center", "capabilities", "profiles", "messaging", "spawn-tree",
                                   "star-map", "webhooks", "connectors", "import-sessions", "settings", "artifacts", "kanban",
                                   "pinned",   // [pins]
                                   "terminal",   // [terminal]
                                   "tasks",   // [tasks]
                                   "marketplace",   // [marketplace-row]
                                   "usage",
                                   "passwords",   // [passwords-page]
                                   "composio",   // [composio-row]   // Usage, a page of its own since Command Center split: never a Mac Tool without it (owner 2026-11-07)
                                   "favorites",   // [favorites] retired: see `retired`
                                   "quick-actions",   // [quick-actions]
                                   "openclaw-skills", "openclaw-config", "openclaw-secrets", "openclaw-approvals", "openclaw-voice",
                                   "openclaw-models", "openclaw-search", "openclaw-plugins", "openclaw-mcp", "openclaw-memory",
                                   "openclaw-systems", "openclaw-custodian", "openclaw-meetings", "openclaw-profile", "openclaw-debug", "openclaw-live",
                                   "openclaw-workboard", "openclaw-dreaming", "openclaw-skill-workshop", "openclaw-dashboards", "openclaw-activity", "openclaw-labs",
                                   "shopping", "openclaw-questions", "openclaw-memory-import",
                                   PluginCatalogEntry.gbrainRowID,
                                   "inbox"]
    /// [favorites-retired] A page that is gone → the page its stored tab (key or tag) now opens. Owner 2026-11-22: the
    /// Quick Actions page replaces Favorites.
    static let retired = ["favorites": "quick-actions"]
    static let firstPageTag = 100

    var key: String {
        switch self {
        case .main(let tab): tab.key
        case .page(let id): "page." + id
        }
    }

    init?(key: String) {
        if key.hasPrefix("page.") {
            let stored = String(key.dropFirst(5))
            let id = Self.retired[stored] ?? stored
            guard Self.pageIDs.contains(id) else { return nil }
            self = .page(id)
        } else {
            guard let tab = HQTab(key: key), tab != .more else { return nil }
            self = .main(tab)
        }
    }

    /// The tag on the tab's bar item.
    var tag: Int {
        switch self {
        case .main(let tab): tab.rawValue
        case .page(let id): Self.firstPageTag + (Self.tagSlots.firstIndex(of: id) ?? 0)
        }
    }

    init?(tag: Int) {
        if let tab = HQTab(rawValue: tag) {
            guard tab != .more else { return nil }
            self = .main(tab)
        } else {
            let place = tag - Self.firstPageTag
            guard Self.tagSlots.indices.contains(place) else { return nil }
            let id = Self.tagSlots[place]
            self = .page(Self.retired[id] ?? id)
        }
    }

    var isList: Bool { self == .main(.bots) || self == .main(.sessions) }
}

nonisolated enum TabOrder {
    static let key = "hqn.tabOrder"
    /// Per-gateway prefix (`hqn.tabOrder.<account.id>`): each gateway keeps its own bar / sidebar layout on this device.
    static let accountPrefix = "hqn.tabOrder."
    static let didChange = Notification.Name("hqn.tabOrder.changed")
    /// The tabs before More. With More that is five, all the bar holds before iOS adds a More of its own.
    static let barLimit = 4
    /// [mac-sidebar] The Mac's sidebar: every main tab and every page, More after them while it has rows left.
    static let sidebarLimit = HQTab.movable.count + TabChoice.pageIDs.count
    /// The cap on this device: the iPhone's and iPad's bar, or the Mac's sidebar.
    static var limit: Int {
        #if targetEnvironment(macCatalyst)
        sidebarLimit
        #else
        barLimit
        #endif
    }
    static let defaultTabs: [TabChoice] = HQTab.movable.map(TabChoice.main)

    static func key(for accountId: String) -> String { accountPrefix + accountId }

    /// The tabs the bar shows when no gateway is specified (the legacy global key).
    static var tabs: [TabChoice] {
        get { tabs(for: nil, in: .standard) }
        set { setTabs(newValue, for: nil) }
    }

    static func tabs(in defaults: UserDefaults) -> [TabChoice] {
        tabs(for: nil, in: defaults)
    }

    /// The tabs the bar shows for `accountId`, in its order (More not counted). Falls back to the legacy global key
    /// (or `-hqn.tabOrder` launch argument) when this gateway has no layout of its own yet.
    static func tabs(for accountId: String?, in defaults: UserDefaults = .standard) -> [TabChoice] {
        let stored: [Any]?
        if let accountId, !accountId.isEmpty, let accountStored = defaults.array(forKey: key(for: accountId)) {
            stored = accountStored
        } else {
            stored = defaults.array(forKey: key)
        }
        guard let stored else { return defaultTabs }
        return normalized(stored.compactMap { $0 as? String }.compactMap(TabChoice.init(key:)))
    }

    /// Stores `tabs` for `accountId` in `.standard` and notifies observers when what the bar shows changed.
    static func setTabs(_ tabs: [TabChoice], for accountId: String?) {
        if set(tabs, for: accountId, in: .standard) {
            NotificationCenter.default.post(name: didChange, object: accountId)
        }
    }

    /// Stores `tabs` (the default is stored as nothing); answers whether what the bar shows changed.
    @discardableResult
    static func set(_ tabs: [TabChoice], in defaults: UserDefaults) -> Bool {
        set(tabs, for: nil, in: defaults)
    }

    /// Stores `tabs` for `accountId` (as nothing when it matches `defaultTabs` and no legacy global key would shadow it);
    /// answers whether what the bar shows for this gateway changed.
    @discardableResult
    static func set(_ tabs: [TabChoice], for accountId: String?, in defaults: UserDefaults = .standard) -> Bool {
        let next = normalized(tabs)
        let before = self.tabs(for: accountId, in: defaults)
        if let accountId, !accountId.isEmpty {
            let accountKey = key(for: accountId)
            if next == defaultTabs, defaults.object(forKey: key) == nil {
                defaults.removeObject(forKey: accountKey)
            } else {
                defaults.set(next.map(\.key), forKey: accountKey)
            }
        } else {
            if next == defaultTabs { defaults.removeObject(forKey: key) } else { defaults.set(next.map(\.key), forKey: key) }
        }
        return next != before
    }

    /// Clears the legacy global tab order and every per-gateway tab order (for `-HQDebugResetTabs`).
    static func resetAll(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
        for existing in defaults.dictionaryRepresentation().keys where existing.hasPrefix(accountPrefix) {
            defaults.removeObject(forKey: existing)
        }
    }

    /// Each tab once, in the given order, at most `limit`; Bots leads when neither Bots nor Sessions is left (chats open
    /// on one of them). A list stored by build 448 (all four main tabs in some order) reads as it was.
    static func normalized(_ tabs: [TabChoice], limit: Int = TabOrder.limit) -> [TabChoice] {
        var out: [TabChoice] = []
        for tab in tabs where !out.contains(tab) { out.append(tab) }
        if !out.contains(where: \.isList) { out.insert(.main(.bots), at: 0) }
        while out.count > limit, let last = out.lastIndex(where: { !$0.isList }) { out.remove(at: last) }
        return out
    }

    /// Whether `tab` can be turned off: one of Bots and Sessions stays.
    static func canHide(_ tab: TabChoice, from tabs: [TabChoice]) -> Bool {
        tabs.contains(tab) && (!tab.isList || tabs.filter(\.isList).count > 1)
    }

    /// The editor and the bar need the same positions. OpenClaw has no shared Kanban/Artifacts tab and
    /// builds just one chat list. A saved layout with only Bots uses its slot for Chats.
    static func displayed(_ tabs: [TabChoice], openClaw: Bool) -> [TabChoice] {
        guard openClaw else { return tabs }
        let hasChats = tabs.contains(.main(.sessions))
        return tabs.compactMap { openClawChoice($0, hasChats: hasChats) }
    }

    /// The sidebar editor applies the same mapping to places while leaving separators in order.
    static func openClawChoice(_ tab: TabChoice, hasChats: Bool) -> TabChoice? {
        if tab == .main(.workspace) { return nil }
        if tab == .main(.bots) { return hasChats ? nil : .main(.sessions) }
        return tab
    }

    /// Swap in place, keeping the remaining tabs in order and at least one list for opening chats.
    static func replacing(_ old: TabChoice, with new: TabChoice, in tabs: [TabChoice]) -> [TabChoice]? {
        guard let index = tabs.firstIndex(of: old), old != .main(.more),
              TabChoice(key: new.key) == new, !tabs.contains(new),
              new.isList || canHide(old, from: tabs) else { return nil }
        var next = tabs
        next[index] = new
        return next
    }

    /// `items` as the bar shows them, by each one's tab tag: the shown tabs in `tabs` order, then More. A tab that is
    /// built but not shown is left out.
    static func arranged<Item>(_ items: [Item], tabs: [TabChoice], tag: (Item) -> Int) -> [Item] {
        let order = tabs.map(\.tag) + [HQTab.more.rawValue]
        let ranks = items.map { order.firstIndex(of: tag($0)) }
        return items.indices.compactMap { index in ranks[index].map { (rank: $0, index: index) } }
            .sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
            .map { items[$0.index] }
    }
}
