// Hermes Agent v0.23.6 parity + stress tests:
// P0: audit tooling tested in scripts/test_hermes_upstream_audit.py
// P1: Cron Inbox (inbox.list/inbox.read, optimistic races, -32601 hide, view-only running unlock),
//     Prompt Cache Countdown (PromptCacheClock, SessionUsage.merge, reopened sessions),
//     Window-Plan Model Multipliers (PlanUsageMultiplier, keepWarmNousRow across pending refreshes).
// P2: Slash-Command Consolidation (retired, plugin_busy_commands, slash_exec),
//     Mid-Turn Plugin Clarifies (owner isolation under concurrent stress),
//     OAuth PKCE (/start, /poll, /submit, DELETE ?mode=&sub=, inherited, disconnect_hint, saved_model, account_card extras),
//     notification.clear scoped claim ownership (session vs account vs null stress),
//     CanonicalPendingAdmission (display_kind=hidden filtering + automation/client metadata).
// P3: Offline value-prompt retention vs cancel dismissal, sudo copy, WhatsApp 400 detail, EnvKeys cleanup, default_platforms.

import Foundation
import Testing
import UIKit
@testable import HermesHQNative

// MARK: - Helpers

private nonisolated final class OfflineCapableFakeClient: GatewayClient, ServerRequestAnswering, @unchecked Sendable {
    let account = GatewayAccount(id: "parity-0236", baseURL: URL(string: "https://example.com")!, kind: .password, username: "demo", label: "Demo")
    private let lock = NSLock()
    private let eventHub = Broadcast<GatewayEvent>()
    var isOffline = false
    var rpcHandler: (@Sendable (String, JSONValue) async throws -> JSONValue)?
    var restHandler: (@Sendable (String, String, [URLQueryItem], Data?) async throws -> Data)?
    var rpcCalls: [(method: String, params: JSONValue)] = []
    var restCalls: [(method: String, path: String, query: [URLQueryItem], body: Data?)] = []
    var responses: [(id: String, result: JSONValue)] = []
    var declinesNotShown: Bool { true }

    func emit(_ event: GatewayEvent) { eventHub.yield(event) }

    func rest(_ method: String, _ path: String, query: [URLQueryItem], body: Data?) async throws -> Data {
        let handler: (@Sendable (String, String, [URLQueryItem], Data?) async throws -> Data)? = lock.withLock {
            restCalls.append((method, path, query, body))
            return restHandler
        }
        if let handler { return try await handler(method, path, query, body) }
        return Data("{}".utf8)
    }

    func call(_ method: String, _ params: JSONValue, timeout: Duration) async throws -> JSONValue {
        let handler: (@Sendable (String, JSONValue) async throws -> JSONValue)? = lock.withLock {
            rpcCalls.append((method, params))
            return rpcHandler
        }
        if let handler { return try await handler(method, params) }
        return .object(["ok": true])
    }

    func respond(serverRequest id: String, result: JSONValue) async throws -> Int {
        let offline = lock.withLock { isOffline }
        if offline { throw RPCError(code: RPCError.notConnectedCode, message: "Not connected") }
        lock.withLock { responses.append((id, result)) }
        return 1
    }

    func fail(serverRequest id: String, code: Int, message: String) async throws -> Int {
        let offline = lock.withLock { isOffline }
        if offline { throw RPCError(code: RPCError.notConnectedCode, message: "Not connected") }
        return 1
    }

    func events() -> AsyncStream<GatewayEvent> { eventHub.subscribe() }
    func connectionStates() -> AsyncStream<ConnectionState> {
        let offline = lock.withLock { isOffline }
        return AsyncStream { $0.yield(offline ? .offline(reason: "offline") : .ready); $0.finish() }
    }
    var latestReady: JSONValue? { nil }
    func appDidBecomeActive() {}
    func appDidEnterBackground() {}
    func shutdown() { eventHub.finish() }
}

// MARK: - P1: Cron Inbox

struct Hermes0236CronInboxTests {
    @Test func jobDeliverySupportsInboxTarget() {
        #expect(JobDelivery.labels["inbox"] == "Inbox")
        let inboxRow = JobDelivery.rows(
            targets: [DeliveryTarget(id: "inbox", name: "Inbox", homeTargetSet: false)],
            value: "inbox"
        ).first(where: { $0.id == "inbox" })
        #expect(inboxRow?.title == "Inbox")
        #expect(inboxRow?.note == nil)
        #expect(inboxRow?.selectable == true)
        #expect(JobWords.humanDeliverTarget("inbox") == "Inbox")
    }

    @Test func viewOnlyLocksRunningCronInboxAndUnlocksFinished() {
        #expect(CronInboxAPI.viewOnlyReason(source: "cron_inbox", isRunning: true) != nil)
        #expect(CronInboxAPI.viewOnlyReason(source: "cron_inbox", isRunning: false) == nil)
        #expect(CronInboxAPI.viewOnlyReason(source: "cron", isRunning: true) == nil)
        #expect(CronInboxAPI.viewOnlyReason(source: nil, isRunning: true) == nil)
    }

    @Test @MainActor func olderGateway32601HidesInboxWithoutError() async {
        let client = OfflineCapableFakeClient()
        client.rpcHandler = { method, _ in
            if method == "inbox.list" { throw RPCError(code: -32601, message: "Method not found") }
            return .object([:])
        }
        let store = CronInboxStore(client: client)
        await store.refresh()
        #expect(!store.supported)
        #expect(store.unsupported)
        #expect(store.items.isEmpty)
        #expect(store.unreadCount == 0)
        #expect(store.loadError == nil)
    }

    @Test @MainActor func optimisticMarkReadStressSurvivesStalePagesAndRollsBackOnError() async {
        let failIds: Set<String> = ["s-fail"]
        let client = OfflineCapableFakeClient()
        client.rpcHandler = { method, params in
            if method == "inbox.list" {
                let items: [JSONValue] = (0..<25).map { i in
                    let obj: [String: JSONValue] = [
                        "session_id": .string(i == 24 ? "s-fail" : "s-\(i)"),
                        "job_id": .string("j-\(i)"),
                        "job_name": .string("Digest \(i)"),
                        "delivered_at": .number(1_760_000_000 + Double(i * 60)),
                        "preview": .string("Summary #\(i)"),
                        "unread": .bool(true),
                        "running": .bool(i == 0),
                    ]
                    return .object(obj)
                }
                return .object(["items": .array(items), "unread_count": .number(25)])
            }
            if method == "inbox.read" {
                let sid = params["session_id"]?.string ?? ""
                let read = params["read"]?.bool ?? true
                try? await Task.sleep(for: .milliseconds(15))
                if failIds.contains(sid) {
                    throw RPCError(code: -32000, message: "disk busy")
                }
                return .object(["session_id": .string(sid), "unread": .bool(!read)])
            }
            return .object([:])
        }

        let store = CronInboxStore(client: client)
        await store.refresh()
        #expect(store.supported)
        #expect(store.items.count == 25)
        #expect(store.unreadCount == 25)

        // Fire 10 concurrent mark-read mutations + an overlapping stale refresh + 1 failing mark-read
        let readTasks = (0..<10).map { i in
            Task { await store.setRead(sessionId: "s-\(i)", read: true) }
        }
        let staleRefresh = Task { await store.refresh() }
        let failTask = Task { await store.setRead(sessionId: "s-fail", read: true) }

        // Let the @MainActor child tasks execute up to their first RPC suspension so optimistic state is applied.
        await Task.yield()

        // While in flight, optimistic state already dropped unread count
        #expect(store.unreadCount <= 15)

        for t in readTasks { #expect(await t.value == true) }
        await staleRefresh.value
        #expect(await failTask.value == false)

        // Failed item rolled back to unread=true; 10 succeeded items stayed unread=false
        #expect(store.items.first(where: { $0.sessionId == "s-fail" })?.unread == true)
        for i in 0..<10 {
            #expect(store.items.first(where: { $0.sessionId == "s-\(i)" })?.unread == false)
        }
        #expect(store.unreadCount == 15)

        // Verify SessionSummary builder preserves source & running state
        let runningSummary = CronInboxAPI.sessionSummary(for: store.items[0])
        #expect(runningSummary.source == "cron_inbox")
        #expect(runningSummary.isRunning == true)
    }

    @Test @MainActor func inboxMoreFactoryRegistersTabChoiceAndUpdatesRootTabBadgeOnly() async throws {
        MorePages.install()
        #expect(MorePages.pages.contains { $0.id == "inbox" && $0.title == "Inbox" })
        #expect(MorePages.factories["inbox"] != nil)
        #expect(TabChoice.pageIDs.contains("inbox"))
        #expect(TabMotion.kind(of: try #require(TabIcons.barSymbol("tray"))) != nil)
        #expect(TabMotion.kind(of: try #require(TabIcons.barSymbol("tray.fill"))) != nil)

        nonisolated final class UnreadState: @unchecked Sendable { nonisolated(unsafe) var unread = true }
        let state = UnreadState()
        let client = OfflineCapableFakeClient()
        client.rpcHandler = { method, params in
            if method == "inbox.list" {
                let isUnread = state.unread
                let item: [String: JSONValue] = [
                    "session_id": .string("s-1"),
                    "job_id": .string("j-1"),
                    "job_name": .string("Morning Digest"),
                    "delivered_at": .number(1_760_000_000),
                    "preview": .string("Ready"),
                    "unread": .bool(isUnread),
                    "running": .bool(false),
                ]
                return .object(["items": .array([.object(item)]), "unread_count": .number(isUnread ? 1 : 0)])
            }
            if method == "inbox.read" {
                state.unread = !(params["read"]?.bool ?? true)
                return .object(["session_id": .string("s-1"), "unread": .bool(state.unread)])
            }
            return .object([:])
        }

        let store = CronInboxStore(client: client)
        let rootVC = CronInboxViewController.makeForTab(store: store) { _ in }
        let tabNav = UINavigationController(rootViewController: rootVC)
        await store.refresh()
        #expect(tabNav.tabBarItem.badgeValue == "1")
        _ = await store.setRead(sessionId: "s-1", read: true)
        #expect(tabNav.tabBarItem.badgeValue == nil)

        // Cold-launch race: refresh finishes before UINavigationController wraps the root VC.
        state.unread = true
        let preStore = CronInboxStore(client: client)
        let preVC = CronInboxViewController.makeForTab(store: preStore) { _ in }
        await preStore.refresh()
        let preNav = UINavigationController(rootViewController: preVC)
        #expect(preNav.tabBarItem.badgeValue == "1")

        // When pushed on top of another root VC (e.g. More or Jobs), must not overwrite the parent tab's badge.
        state.unread = true
        let pushedStore = CronInboxStore(client: client)
        let pushedVC = CronInboxViewController.makeForTab(store: pushedStore) { _ in }
        let parentNav = UINavigationController(rootViewController: UIViewController())
        parentNav.tabBarItem.badgeValue = "7"
        parentNav.pushViewController(pushedVC, animated: false)
        await pushedStore.refresh()
        #expect(parentNav.tabBarItem.badgeValue == "7")
    }

    @Test @MainActor func multiBotFanOutMergesByDeliveredAtDeduplicatesAndPreservesProfiles() async {
        nonisolated final class Capture: @unchecked Sendable {
            nonisolated(unsafe) var readProfiles: [String: String?] = [:]
        }
        let capture = Capture()
        let client = OfflineCapableFakeClient()
        client.rpcHandler = { method, params in
            if method == "inbox.list" {
                let profile = params["profile"]?.string ?? "default"
                if profile == "default" {
                    return .object([
                        "items": .array([
                            .object([
                                "session_id": .string("s-default"),
                                "job_id": .string("j-1"),
                                "job_name": .string("Default Brief"),
                                "delivered_at": .number(1_760_000_100),
                                "preview": .string("From default"),
                                "unread": .bool(true),
                                "running": .bool(false),
                            ]),
                        ]),
                        "unread_count": .number(1),
                    ])
                }
                if profile == "ops" {
                    return .object([
                        "items": .array([
                            .object([
                                "session_id": .string("s-ops"),
                                "job_id": .string("j-2"),
                                "job_name": .string("Ops Watch"),
                                "delivered_at": .number(1_760_000_200),
                                "preview": .string("From ops"),
                                "unread": .bool(true),
                                "running": .bool(false),
                            ]),
                            .object([
                                "session_id": .string("s-default"),
                                "job_id": .string("j-1"),
                                "job_name": .string("Default Brief"),
                                "delivered_at": .number(1_760_000_100),
                                "preview": .string("Dup"),
                                "unread": .bool(true),
                                "running": .bool(false),
                            ]),
                        ]),
                        "unread_count": .number(2),
                    ])
                }
                throw RPCError(code: -32601, message: "Method not found")
            }
            if method == "inbox.read" {
                let sid = params["session_id"]?.string ?? ""
                capture.readProfiles[sid] = params["profile"]?.string
                return .object(["session_id": .string(sid), "unread": .bool(!(params["read"]?.bool ?? true))])
            }
            return .object([:])
        }

        let store = CronInboxStore(client: client)
        await store.refresh(profiles: ["default", "ops", "legacy"])
        #expect(store.supported)
        #expect(!store.unsupported)
        #expect(store.items.map(\.sessionId) == ["s-ops", "s-default"])
        #expect(store.items.map(\.profile) == ["ops", "default"])
        #expect(store.unreadCount == 2)

        _ = await store.setRead(sessionId: "s-ops", read: true)
        #expect(capture.readProfiles["s-ops"] == "ops")
        #expect(store.unreadCount == 1)
    }

    @Test @MainActor func multiBotFanOutAllUnsupportedSetsUnsupportedFlag() async {
        let client = OfflineCapableFakeClient()
        client.rpcHandler = { method, _ in
            if method == "inbox.list" { throw RPCError(code: -32601, message: "Method not found") }
            return .object([:])
        }
        let store = CronInboxStore(client: client)
        await store.refresh(profiles: ["default", "ops"])
        #expect(!store.supported)
        #expect(store.unsupported)
        #expect(store.items.isEmpty)
        #expect(store.unreadCount == 0)
        #expect(store.loadError == nil)
    }
}

// MARK: - P1: Prompt Cache Countdown & Window-Plan Multipliers

struct Hermes0236CacheAndMultiplierTests {
    @Test func promptCacheClockMatchesUpstreamBoundaries() {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        #expect(PromptCacheClock.isLive(warmUntil: nil, now: base) == nil)
        #expect(PromptCacheClock.isLive(warmUntil: .nan, now: base) == nil)
        #expect(PromptCacheClock.isLive(warmUntil: 0, now: base) == false)
        #expect(PromptCacheClock.label(warmUntil: 0, now: base) == "Cache cold")
        #expect(PromptCacheClock.label(warmUntil: base.timeIntervalSince1970, now: base) == "Cache cold")

        #expect(PromptCacheClock.label(warmUntil: base.timeIntervalSince1970 + 30, now: base) == "Cache live · <1m")
        #expect(PromptCacheClock.label(warmUntil: base.timeIntervalSince1970 + 59.9, now: base) == "Cache live · <1m")
        #expect(PromptCacheClock.label(warmUntil: base.timeIntervalSince1970 + 60, now: base) == "Cache live · 1m")
        #expect(PromptCacheClock.label(warmUntil: base.timeIntervalSince1970 + 299, now: base) == "Cache live · 4m")
        #expect(PromptCacheClock.label(warmUntil: base.timeIntervalSince1970 + 3600, now: base) == "Cache live · 1h")
        #expect(PromptCacheClock.label(warmUntil: base.timeIntervalSince1970 + 3905, now: base) == "Cache live · 1h 5m")

        // Next change aligns with minute boundary and deadline
        let warm4m20 = base.timeIntervalSince1970 + 260
        let next = PromptCacheClock.nextChangeDate(warmUntil: warm4m20, now: base)
        #expect(abs(next.timeIntervalSince1970 - (base.timeIntervalSince1970 + 20)) < 0.01)
    }

    @Test func sessionUsageMergePreservesAndClearsCacheWarmUntilUnderStress() {
        var current: SessionUsage? = SessionUsage.decodePayload(.object([
            "prompt_cache_warm_until": .number(1_760_000_300),
        ]))
        #expect(current?.cacheWarmUntil == 1_760_000_300)

        // 200 partial ticks without `calls` must preserve cacheWarmUntil
        for i in 1...200 {
            let tick = SessionUsage.decodePayload(.object([
                "usage": .object(["context_used": .number(Double(i * 100)), "context_max": .number(200_000)]),
            ]))
            current = SessionUsage.merge(previous: current, next: tick)
            #expect(current?.cacheWarmUntil == 1_760_000_300)
        }

        // Complete payload (`calls` present) with new deadline updates it
        let completeWithWarm = SessionUsage.decodePayload(.object([
            "usage": .object(["calls": .number(2), "total": .number(5000), "cache_warm_until": .number(1_760_000_600)]),
        ]))
        current = SessionUsage.merge(previous: current, next: completeWithWarm)
        #expect(current?.cacheWarmUntil == 1_760_000_600)

        let rows = SessionInfoRows.usageRows(current, now: Date(timeIntervalSince1970: 1_760_000_360))
        #expect(rows.contains { $0.label == "Prompt Cache" && $0.value == "Live · 4m" })

        // Complete payload omitting cache_warm_until clears it (upstream mergeUsage)
        let completeWithoutWarm = SessionUsage.decodePayload(.object([
            "usage": .object(["calls": .number(3), "total": .number(6000)]),
        ]))
        current = SessionUsage.merge(previous: current, next: completeWithoutWarm)
        #expect(current?.cacheWarmUntil == nil)
    }

    @Test @MainActor func windowPlanMultipliersFormattingTonesAndWarmCachePreservation() {
        let json = JSONValue.object([
            "model": .string("example/model-a"),
            "provider": .string("nous"),
            "providers": .array([
                .object([
                    "slug": .string("nous"),
                    "name": .string("Nous"),
                    "models": .array([
                        .string("example/model-free:free"),
                        .string("example/model-sub"),
                        .string("example/model-tiny"),
                        .string("example/model-low"),
                        .string("example/model-mid"),
                        .string("example/model-high"),
                        .string("example/model-absurd"),
                    ]),
                    "plan_usage": .object([
                        "kind": .string("usage_window"),
                        "plan": .string("Pro"),
                        "subscription_model_ids": .array([.string("example/model-sub")]),
                        "featured_model_ids": .array([.string("example/model-low")]),
                        "gauges": .array([]),
                    ]),
                    "usage_basis": .string("example/model-base"),
                    "usage_basis_name": .string("Gateway Model Base"),
                    "usage_free_models": .array([.string("example/model-free:free"), .string("example/model-sub")]),
                    "usage_multipliers": .object([
                        "example/model-tiny": .number(0.05),
                        "example/model-low": .number(0.4),
                        "example/model-mid": .number(20),
                        "example/model-high": .number(55),
                        "example/model-absurd": .number(500_000),
                    ]),
                ]),
            ]),
        ])
        let warm = ModelOptions(json: json)
        let row = warm.row(matching: "nous")!
        #expect(PlanUsageMultiplier.chip(row, model: "example/model-free:free") == .free)
        #expect(PlanUsageMultiplier.chip(row, model: "example/model-sub") == nil) // subscription-billed carries no chip
        #expect(PlanUsageMultiplier.chip(row, model: "example/model-tiny")?.label == "<0.1×")
        #expect(PlanUsageMultiplier.chip(row, model: "example/model-low")?.label == "0.4×")
        #expect(PlanUsageMultiplier.chip(row, model: "example/model-mid")?.label == "20×")
        #expect(PlanUsageMultiplier.chip(row, model: "example/model-high")?.label == "55×")
        #expect(PlanUsageMultiplier.chip(row, model: "example/model-absurd") == nil)
        #expect(PlanUsageMultiplier.tone(0.4) == .low)
        #expect(PlanUsageMultiplier.tone(10) == .low)
        #expect(PlanUsageMultiplier.tone(15) == .mid)
        #expect(PlanUsageMultiplier.tone(20) == .mid)
        #expect(PlanUsageMultiplier.tone(50) == .high)
        #expect(PlanUsageMultiplier.tone(55) == .high)
        #expect(PlanUsageMultiplier.basisLine(row, models: row.models) == "1× = Gateway Model Base price")
        #expect(PlanUsageMultiplier.tooltip(chip: .multiplier(0.05), basisName: "Gateway Model Base")
                == "Uses less of your plan's usage per request than Gateway Model Base.")

        // Stress test: 50 consecutive pending Nous refreshes never drop warm multipliers or subscription_model_ids
        let cache = ModelCatalogCache.shared
        cache.reset()
        let key = ModelCatalogCache.Key(account: "acc-1", profile: "default", scope: "global")
        cache.store(warm, for: key)
        for _ in 0..<50 {
            let pending = ModelOptions(json: .object([
                "providers": .array([
                    .object([
                        "slug": .string("nous"),
                        "name": .string("Nous"),
                        "models": .array([.string("example/model-low"), .string("example/model-sub")]),
                        "pricing_pending": .bool(true),
                        "free_tier_pending": .bool(true),
                        "plan_usage": .object(["kind": .string("usage_window"), "gauges": .array([])]),
                    ]),
                ]),
            ]))
            cache.store(pending, for: key)
            let kept = cache.raw(key)?.row(matching: "nous")
            #expect(kept?.usageMultipliers["example/model-low"] == 0.4)
            #expect(kept?.usageBasisName == "Gateway Model Base")
            #expect(kept?.plan?.subscriptionModelIds == ["example/model-sub"])
        }
        cache.reset()
    }
}

// MARK: - P2: Slash Consolidation, Mid-Turn Plugin Clarifies, OAuth PKCE, notification.clear, Pending Admissions

struct Hermes0236ProtocolParityTests {
    @Test func slashCatalogRetiredAndPluginBusyCommands() {
        let catalog = CommandsCatalog(json: .object([
            "commands": .object([
                "/reload": .object(["argument_mode": .string("options"), "slash_exec": .bool(true)]),
                "/backup": .object(["argument_mode": .string("mixed"), "desktop_subcommands": .array([.string("export"), .string("import")])]),
            ]),
            "plugin_busy_commands": .array([.string("/my_plugin"), .string("quick-status")]),
            "retired": .object([
                "/reload-skills": .string("Use /reload skills instead."),
                "/heartbeat": .string("Use /loop --forever --later instead."),
                "/sessions": .string("Use /resume instead."),
            ]),
        ]))
        #expect(catalog.commands?["/reload"]?.slashExec == true)
        #expect(catalog.commands?["/backup"]?.desktopSubcommands == ["export", "import"])
        #expect(SlashCatalog.retiredNotice("/reload_skills", catalog: catalog) == "Use /reload skills instead.")
        #expect(SlashCatalog.retiredNotice("/HEARTBEAT", catalog: catalog) == "Use /loop --forever --later instead.")
        #expect(!SlashCatalog.isSuggestion("/reload-skills", catalog: catalog))
        #expect(!SlashCatalog.isSuggestion("/sessions", catalog: catalog))
        #expect(SlashCatalog.allowsWhileBusy("/my-plugin", catalog: catalog))
        #expect(SlashCatalog.allowsWhileBusy("/quick_status", catalog: catalog))
        #expect(!SlashCatalog.allowsWhileBusy("/other", catalog: catalog))
    }

    @Test @MainActor func midTurnPluginClarifiesDoNotCollideWithTurnClarifyUnderStress() async throws {
        let client = OfflineCapableFakeClient()
        let center = ServerRequestCenter(client: client, autoStart: false, enabled: true)
        let link = PromptChatLink(center: center)
        link.bind(runtime: "rt-1", profile: "default", profileParam: nil, storedId: nil)
        func deliver(_ id: String, _ method: String, _ params: JSONValue) {
            center.receive(GatewayEvent(type: LocalEvent.serverRequest, sessionId: "rt-1", seq: nil, payload: .object([
                "id": .string(id),
                "method": .string(method),
                "params": params,
                "replayed": .bool(false),
                "epoch": .number(1),
            ])))
        }

        // 1. Active turn asks a clarify question (owner == nil)
        deliver("srq-turn", "clarify", .object([
            "session_id": .string("rt-1"),
            "questions": .array([.object(["qid": .string("q1"), "question": .string("Pick env?"), "choices": .array([.string("staging"), .string("prod")])])]),
        ]))
        center.saveDraft("srq-turn", ClarifyDraft(page: 0, stages: ["q1": ClarifyStage(choices: ["staging"])]))
        #expect(link.prompts.clarify?.id == "srq-turn")
        #expect(link.prompts.clarify?.isPluginOwned == false)

        // 2. Interleave 20 mid-turn plugin clarifies (owner != nil) while turn clarify remains untouched underneath
        for i in 1...20 {
            let pid = "srq-plugin-\(i)"
            deliver(pid, "clarify", .object([
                "session_id": .string("rt-1"),
                "owner": .string("slash:run-\(i)"),
                "questions": .array([.object(["qid": .string("pq"), "question": .string("Plugin choice \(i)?"), "choices": .array([.string("yes"), .string("no")])])]),
            ]))
            // Plugin clarify takes the front slot while turn clarify remains preserved in `clarifies`
            #expect(link.prompts.clarify?.id == pid)
            #expect(link.prompts.clarify?.owner == "slash:run-\(i)")
            #expect(link.prompts.turnClarify?.id == "srq-turn")
            #expect(link.prompts.clarifies.count == 2)

            try await center.sendClarify(pid, answers: [("pq", "yes")])

            // Answering plugin clarify does NOT clobber sentClarify and immediately restores the turn clarify + draft
            #expect(link.prompts.sentClarify == nil)
            #expect(link.prompts.clarify?.id == "srq-turn")
            #expect(center.draft("srq-turn")?.stages["q1"]?.choices == ["staging"])
        }

        // 3. Even when the turn is interrupted, a plugin clarify (`owner != nil`) is still accepted
        link.interruptedProbe = { true }
        deliver("srq-plugin-after-stop", "clarify", .object([
            "session_id": .string("rt-1"),
            "owner": .string("slash:after-stop"),
            "questions": .array([.object(["qid": .string("pq"), "question": .string("Still open?")])]),
        ]))
        #expect(link.prompts.pluginClarifies.contains { $0.id == "srq-plugin-after-stop" })
        try await center.skipClarify("srq-plugin-after-stop")

        // 4. Finally answer the turn clarify and verify sentClarify records it
        try await center.sendClarify("srq-turn", answers: [("q1", "staging")])
        #expect(link.prompts.sentClarify?.requestId == "srq-turn")
        #expect(link.prompts.clarify == nil)
    }

    @Test func oauthPkceProviderCardParsingAndApiRoutes() async throws {
        let row = OAuthProviderRow(.object([
            "id": .string("example-oauth"),
            "name": .string("Example Provider"),
            "flow": .string("pkce"),
            "disconnectable": .bool(true),
            "disconnect_hint": .string("Managed externally."),
            "completion": .string("saved_model"),
            "split_sign_out": .bool(true),
            "subtitle": .string("Connect your workspace account"),
            "plan_notice": .string("Pro plan active"),
            "connections_label": .string("Manage Connections"),
            "connections_url": .string("https://example.com/connections"),
            "links": .array([
                .object(["label": .string("Docs"), "url": .string("https://example.com/docs")]),
                .object(["label": .string("Bad"), "url": .string("javascript:alert(1)")]),
            ]),
            "sign_in_label": .string("Sign In with Example"),
            "sign_out_label": .string("Sign Out Locally"),
            "sign_out_confirm": .string("Keep grant on Example?"),
            "disconnect_label": .string("Revoke & Disconnect"),
            "disconnect_confirm": .string("Revoke grant on Example?"),
            "status": .object(["logged_in": .bool(true), "inherited": .bool(true), "account_tier": .string("Pro")]),
        ]))
        #expect(row != nil)
        #expect(row?.isPKCE == true)
        #expect(row?.inherited == true)
        #expect(row?.isSavedModelCompletion == true)
        #expect(row?.splitSignOut == true)
        #expect(row?.links.count == 1)
        #expect(row?.links.first?.url == "https://example.com/docs")
        #expect(row?.effectiveSignInLabel == "Sign In with Example")
        #expect(row?.effectiveDisconnectLabel == "Revoke & Disconnect")

        let client = OfflineCapableFakeClient()
        client.restHandler = { method, path, query, _ in
            if path.hasSuffix("/start") {
                return Data(#"{"session_id":"pkce-1","flow":"pkce","auth_url":"https://example.com/auth"}"#.utf8)
            }
            if path.hasSuffix("/submit") {
                return Data(#"{"status":"approved"}"#.utf8)
            }
            if method == "DELETE" {
                let mode = query.first(where: { $0.name == "mode" })?.value ?? "disconnect"
                return Data("{\"ok\":true,\"provider\":\"example-oauth\",\"mode\":\"\(mode)\",\"revoked\":\(mode == "disconnect" ? "true" : "false")}".utf8)
            }
            return Data("{}".utf8)
        }
        let api = GatewaySettingsAPI(client: client, profile: "work")
        let started = try await api.startOAuthLogin("example-oauth")
        #expect(started.sessionId == "pkce-1")
        let submitted = try await api.submitOAuthCode("example-oauth", sessionId: "pkce-1", code: "abc-code")
        #expect(submitted.isApproved)
        let signOutRes = try await api.signOutOAuthProvider("example-oauth", mode: "sign_out", sub: "user-1")
        #expect(signOutRes.mode == "sign_out")
        #expect(!signOutRes.revoked)
        let disconnectRes = try await api.signOutOAuthProvider("example-oauth", mode: "disconnect")
        #expect(disconnectRes.revoked)
    }

    @Test func notificationClearScopedClaimOwnershipStress() {
        var store = NotificationClaimStore()
        for i in 1...30 {
            _ = store.show(key: "credits.depleted", sessionId: "s-\(i)", text: "Out of credits", deliveredId: "notif-credits")
        }
        // Clearing 29 of 30 sessions must keep the notification active
        for i in 1...29 {
            let outcome = store.clear(key: "credits.depleted", sessionId: "s-\(i)", scope: .session)
            #expect(outcome == .kept(remainingOwners: 30 - i))
        }
        // Clearing the final 30th session dismisses it and returns delivered IDs
        let finalOutcome = store.clear(key: "credits.depleted", sessionId: "s-30", scope: .session)
        #expect(finalOutcome == .cleared(deliveredIds: ["notif-credits"]))

        // Account scope clears all sessions at once
        _ = store.show(key: "credits.depleted", sessionId: "s-a", text: "Out", deliveredId: "n-1")
        _ = store.show(key: "credits.depleted", sessionId: "s-b", text: "Out", deliveredId: "n-2")
        let acctClear = store.clear(key: "credits.depleted", sessionId: "s-a", scope: .account)
        #expect(acctClear == .cleared(deliveredIds: ["n-1", "n-2"]))

        // Absent scope (older gateways) also clears outright
        _ = store.show(key: "disk.low", sessionId: "s-a", text: "Disk low", deliveredId: "n-3")
        _ = store.show(key: "disk.low", sessionId: "s-b", text: "Disk low", deliveredId: "n-3")
        #expect(store.clear(key: "disk.low", sessionId: "s-a", scope: nil) == .cleared(deliveredIds: ["n-3"]))
    }

    @Test func pendingAdmissionsFilterHiddenAndPreserveMetadata() {
        let items: [JSONValue] = (0..<100).map { i in
            let clientObj: [String: JSONValue] = [
                "name": .string("hermes-hq-ios"),
                "version": .string("2.0.0"),
                "kind": .string("mobile"),
            ]
            let displayKind: JSONValue = (i % 2 == 0) ? .string("hidden") : .null
            let obj: [String: JSONValue] = [
                "admission_id": .string("adm-\(i)"),
                "sequence": .number(Double(i)),
                "status": .string(i % 10 == 9 ? "terminal" : "queued"),
                "outcome": .null,
                "authority_epoch": .number(1),
                "execution_generation": .number(2),
                "input_id": .string("in-\(i)"),
                "text": .string("Prompt \(i)"),
                "controls": .array([.string("steer"), .string("replace")]),
                "steering": .bool(i % 4 == 0),
                "automation": .bool(i % 3 == 0),
                "client": .object(clientObj),
                "display_kind": displayKind,
            ]
            return .object(obj)
        }
        let parsed = PendingAdmissions.parse(.array(items))
        #expect(parsed.count == 100)
        let visible = PendingAdmissions.visible(parsed)
        #expect(visible.allSatisfy { !$0.isHidden && $0.status != "terminal" })
        #expect(visible.count == 40) // 50 non-hidden minus 10 odd-numbered terminals (i%10==9)
        let queued = PendingAdmissions.queuedMessages(from: parsed)
        #expect(queued.count == 40)
        #expect(queued.contains { $0.automation && $0.clientLabel == "hermes-hq-ios 2.0.0" })
    }
}

// MARK: - P3: Offline Value Prompts, Sudo Copy, WhatsApp 400, EnvKeys, Toolset default_platforms

struct Hermes0236PolishTests {
    @Test @MainActor func offlineValuePromptRetainsNonEmptyAnswerAndDismissesCancel() async throws {
        let client = OfflineCapableFakeClient()
        client.isOffline = true
        let center = ServerRequestCenter(client: client, autoStart: false, enabled: true)
        let link = PromptChatLink(center: center)
        link.bind(runtime: "rt-offline", profile: "default", profileParam: nil, storedId: nil)

        center.receive(GatewayEvent(type: LocalEvent.serverRequest, sessionId: "rt-offline", seq: nil, payload: .object([
            "id": .string("srq-sudo"),
            "method": .string("sudo"),
            "params": .object([
                "session_id": .string("rt-offline"),
                "command": .string("apt update"),
            ]),
            "replayed": .bool(false),
            "epoch": .number(1),
        ])))
        #expect(link.prompts.values.count == 1)

        // Non-empty answer over dropped socket MUST fail with offline=true and keep the entry open
        var sawOfflineError = false
        do {
            try await center.answerValue("srq-sudo", "hunter2")
        } catch let err as PromptAnswerError {
            sawOfflineError = err.offline
        }
        #expect(sawOfflineError)
        #expect(link.prompts.values.count == 1)
        #expect(link.prompts.values.first?.sending == false)

        // Cancel / Decline ("") over dropped socket MUST dismiss cleanly offline
        try await center.answerValue("srq-sudo", "")
        #expect(link.prompts.values.isEmpty)
    }

    @Test func sudoPromptCopyClarifiesModelNeverSeesPassword() {
        let prompt = ValuePrompt(id: "s1", kind: .sudo, params: .object(["command": .string("brew upgrade")]))
        let copy = PromptSheetCopy.make(prompt, botName: "Otto")
        #expect(copy.text.contains("never shown to the model"))
        #expect(copy.text.contains("output still reaches Otto"))
    }

    @Test func whatsAppOnboardingSurfacesHttp400Detail() async {
        let client = OfflineCapableFakeClient()
        client.restHandler = { _, _, _, _ in
            throw HTTPError(status: 400, body: #"{"detail":"web_version must be a dotted triple like 2.3000.1015901307"}"#)
        }
        let api = MessagingAPI(client: client)
        do {
            _ = try await api.whatsAppStart(webVersion: "bad", profile: nil)
            Issue.record("Expected HTTP 400 error")
        } catch {
            #expect(error.localizedDescription.contains("web_version must be a dotted triple"))
        }
    }

    @Test func envKeysPrunedObsoleteProvidersAndToolsetDecodesDefaultPlatforms() {
        #expect(EnvKeys.toolKeyLabels["BRV_API_KEY"] == nil)
        #expect(EnvKeys.keyLabel("BRV_API_KEY") == nil)
        #expect(EnvKeys.keyLabel("RETAINDB_API_KEY") == nil)

        let toolset = Toolset.read(.object([
            "key": .string("plugin-web"),
            "label": .string("Plugin Web"),
            "description": .string("Plugin web tools"),
            "default_platforms": .array([.string("cli"), .string("telegram")]),
        ]))
        #expect(toolset?.name == "plugin-web")
        #expect(toolset?.defaultPlatforms == ["cli", "telegram"])
    }
}
