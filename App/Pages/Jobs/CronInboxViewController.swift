// [v0.23.6] Cron Inbox (`inbox.list` / `inbox.read`): view scheduled job deliveries, toggle read/unread,
// and open any finished run to continue in place (or inspect a still-running run view-only until it finishes).

import SwiftUI
import UIKit

extension MorePages {
    static func installInbox() {
        factories["inbox"] = { context in
            let store = CronInboxStore(client: context.client)
            final class Box { weak var controller: CronInboxViewController? }
            let box = Box()
            let controller = CronInboxViewController.makeForTab(
                store: store,
                profilesProvider: { MorePages.context?.botChoices.map(\.id) ?? context.botChoices.map(\.id) },
                botName: { MorePages.context?.botName($0) ?? context.botName($0) }
            ) { item in
                MorePages.openChat(CronInboxAPI.sessionSummary(for: item), on: box.controller?.navigationController)
            }
            box.controller = controller
            controller.triggerRefresh()
            return controller
        }
    }
}

final class CronInboxViewController: UIHostingController<CronInboxView>, KeyRefreshing {
    private let store: CronInboxStore
    private let profile: String?
    private let profilesProvider: (() -> [String])?
    private var tracksRootTabBadge = false

    /// Builds an Inbox controller whose `store.onChange` keeps the tab-bar unread badge in sync
    /// when hosted as the root of a dedicated bottom tab (leaving parent tabs untouched when pushed).
    static func makeForTab(
        store: CronInboxStore,
        profilesProvider: (() -> [String])? = nil,
        botName: ((String) -> String)? = nil,
        onOpen: @escaping (CronInboxItem) -> Void
    ) -> CronInboxViewController {
        let controller = CronInboxViewController(
            store: store,
            profile: nil,
            profilesProvider: profilesProvider,
            botName: botName,
            onOpen: onOpen
        )
        controller.tracksRootTabBadge = true
        store.onChange = { [weak controller] in
            controller?.syncTabBadgeAndAvailability()
        }
        return controller
    }

    init(
        store: CronInboxStore,
        profile: String?,
        profilesProvider: (() -> [String])? = nil,
        botName: ((String) -> String)? = nil,
        onOpen: @escaping (CronInboxItem) -> Void
    ) {
        self.store = store
        self.profile = profile
        self.profilesProvider = profilesProvider
        super.init(rootView: CronInboxView(
            store: store,
            profile: profile,
            profilesProvider: profilesProvider,
            botName: botName,
            onOpen: onOpen
        ))
        title = "Inbox"
        navigationItem.largeTitleDisplayMode = .never
    }

    @MainActor @preconcurrency required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func willMove(toParent parent: UIViewController?) {
        super.willMove(toParent: parent)
        if let nav = parent as? UINavigationController {
            syncTabBadgeAndAvailability(in: nav)
        }
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        syncTabBadgeAndAvailability()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncTabBadgeAndAvailability()
    }

    func syncTabBadge() {
        syncTabBadgeAndAvailability()
    }

    func triggerRefresh() {
        let store = self.store
        let profile = self.profile
        let profiles = self.profilesProvider?()
        Task {
            if let profiles, !profiles.isEmpty {
                await store.refresh(profiles: profiles)
            } else {
                await store.refresh(profile: profile)
            }
        }
    }

    var keyRefresh: (() -> Void)? {
        { [weak self] in self?.triggerRefresh() }
    }

    private func syncTabBadgeAndAvailability(in explicitNav: UINavigationController? = nil) {
        if tracksRootTabBadge {
            if store.unsupported {
                MorePages.noteRead("inbox", error: RPCError(code: -32601, message: "Method not found"))
            } else if store.supported {
                MorePages.noteRead("inbox", error: nil)
            }
        }
        guard tracksRootTabBadge,
              let nav = explicitNav ?? navigationController,
              nav.viewControllers.first === self || nav.viewControllers.isEmpty else { return }
        let badge = BadgeMath.backTitle(store.unreadCount)
        if nav.tabBarItem.badgeValue != badge {
            nav.tabBarItem.badgeValue = badge
            (tabBarController as? MainTabController)?.badgeChanged()
        }
    }
}

struct CronInboxView: View {
    enum Filter: String, CaseIterable {
        case all = "All"
        case unread = "Unread"
    }

    let store: CronInboxStore
    let profile: String?
    var profilesProvider: (() -> [String])? = nil
    var botName: ((String) -> String)? = nil
    let onOpen: (CronInboxItem) -> Void

    @State private var filter: Filter = .all

    private var visible: [CronInboxItem] {
        switch filter {
        case .all: store.items
        case .unread: store.items.filter(\.unread)
        }
    }

    private var showBotLabel: Bool {
        guard let profiles = profilesProvider?() else { return false }
        return Set(profiles).count > 1
    }

    private func refreshList() async {
        if let profiles = profilesProvider?(), !profiles.isEmpty {
            await store.refresh(profiles: profiles)
        } else {
            await store.refresh(profile: profile)
        }
    }

    var body: some View {
        List {
            Section {
                HQSegmentedPicker("Filter", options: [
                    (title: "All", value: Filter.all),
                    (title: store.unreadCount > 0 ? "Unread (\(store.unreadCount))" : "Unread", value: Filter.unread),
                ], selection: $filter)
                .hqRowPadding(4)
                .accessibilityIdentifier("cron-inbox.filter")
            }

            if let error = store.loadError, store.items.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: dp(6)) {
                        Text("Couldn’t Load Inbox")
                            .font(Font.hq(.headline))
                            .foregroundStyle(Color.hqLabel)
                        Text(error)
                            .font(Font.hq(.footnote))
                            .foregroundStyle(Color.hqLabel2)
                    }
                    .padding(.vertical, dp(6))
                }
            } else if store.unsupported {
                Section {
                    VStack(alignment: .leading, spacing: dp(6)) {
                        Text(MoreWire.notAvailableTitle)
                            .font(Font.hq(.headline))
                            .foregroundStyle(Color.hqLabel)
                        Text(MoreWire.notAvailableBody("Inbox"))
                            .font(Font.hq(.footnote))
                            .foregroundStyle(Color.hqLabel2)
                    }
                    .padding(.vertical, dp(8))
                }
            } else if visible.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: dp(6)) {
                        Text(filter == .unread ? "All Caught Up" : "No Inbox Deliveries Yet")
                            .font(Font.hq(.headline))
                            .foregroundStyle(Color.hqLabel)
                        Text(filter == .unread
                             ? "You have no unread scheduled job deliveries."
                             : "Scheduled jobs delivering to Inbox will appear here.")
                            .font(Font.hq(.footnote))
                            .foregroundStyle(Color.hqLabel2)
                    }
                    .padding(.vertical, dp(8))
                }
            } else {
                Section {
                    ForEach(visible) { item in
                        Button {
                            if item.unread {
                                Task { await store.setRead(sessionId: item.sessionId, read: true, profile: item.profile) }
                            }
                            onOpen(item)
                        } label: {
                            CronInboxRow(item: item, botLabel: showBotLabel ? (botName?(item.profile) ?? item.profile) : nil)
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button(item.unread ? "Mark Read" : "Mark Unread") {
                                Task { await store.setRead(sessionId: item.sessionId, read: item.unread, profile: item.profile) }
                            }
                            .tint(Color.hqTint)
                        }
                        .contextMenu {
                            Button(item.unread ? "Mark Read" : "Mark Unread",
                                   systemImage: item.unread ? "envelope.open" : "envelope.badge") {
                                Task { await store.setRead(sessionId: item.sessionId, read: item.unread, profile: item.profile) }
                            }
                        }
                        .accessibilityIdentifier("cron-inbox.row.\(item.sessionId)")
                    }
                }
            }
        }
        .settingsList()
        .refreshable {
            await refreshList()
        }
        .task {
            await refreshList()
        }
        .accessibilityIdentifier("cron-inbox.list")
    }
}

private struct CronInboxRow: View {
    let item: CronInboxItem
    var botLabel: String? = nil

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    private var timeLabel: String {
        guard item.deliveredAt > 0 else { return "" }
        return Self.relativeFormatter.localizedString(for: item.deliveredDate, relativeTo: Date())
    }

    var body: some View {
        HStack(alignment: .top, spacing: dp(10)) {
            Circle()
                .fill(item.unread ? Color.hqTint : Color.clear)
                .frame(width: dp(8), height: dp(8))
                .padding(.top, dp(6))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: dp(4)) {
                HStack(spacing: dp(6)) {
                    Text(item.jobName)
                        .font(Font.hq(.body, weight: item.unread ? .semibold : .regular))
                        .foregroundStyle(Color.hqLabel)
                        .lineLimit(1)
                    if item.running {
                        Text("Running")
                            .font(Font.hq(.caption2, weight: .semibold))
                            .foregroundStyle(Color.hqLabel2)
                    } else if let botLabel, !botLabel.isEmpty {
                        Text(botLabel)
                            .font(Font.hq(.caption2))
                            .foregroundStyle(Color.hqLabel2)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if !timeLabel.isEmpty {
                        Text(timeLabel)
                            .font(Font.hq(.caption))
                            .foregroundStyle(Color.hqLabel2)
                            .monospacedDigit()
                    }
                }
                if !item.preview.isEmpty {
                    Text(item.preview)
                        .font(Font.hq(.footnote))
                        .foregroundStyle(Color.hqLabel2)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, dp(4))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.jobName)\(item.unread ? ", unread" : "")\(item.running ? ", running" : "")\(item.preview.isEmpty ? "" : ", \(item.preview)")")
    }
}
