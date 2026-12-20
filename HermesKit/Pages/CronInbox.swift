// [v0.23.6] Cron Inbox (`inbox.list` / `inbox.read`): scheduled job runs filed by `deliver=inbox`.
// Mirrors upstream `apps/desktop/src/store/inbox.ts`:
// - Hidden until the backend answers `inbox.list` (older gateways returning `-32601` stay unsupported with no error).
// - Optimistic mark-read/unread stays pinned across stale list pages and rolls back cleanly if `inbox.read` fails.
// - Still-running items (`running == true`) open view-only until finished, then unlock in place for continuation.

import Foundation
import Observation

nonisolated struct CronInboxItem: Identifiable, Hashable, Sendable, Codable {
    var sessionId: String
    var jobId: String
    var jobName: String
    var deliveredAt: Double
    var preview: String
    var unread: Bool
    var running: Bool
    /// Owning bot profile that answered `inbox.list` (empty/default when single-profile).
    var profile: String

    var id: String { sessionId }

    var deliveredDate: Date { Date(timeIntervalSince1970: deliveredAt) }

    init(sessionId: String, jobId: String, jobName: String, deliveredAt: Double, preview: String,
         unread: Bool, running: Bool, profile: String = "default") {
        self.sessionId = sessionId
        self.jobId = jobId
        self.jobName = jobName
        self.deliveredAt = deliveredAt
        self.preview = preview
        self.unread = unread
        self.running = running
        self.profile = profile
    }

    init?(json: JSONValue, profile: String = "default") {
        guard let sessionId = json["session_id"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionId.isEmpty else { return nil }
        self.sessionId = sessionId
        self.jobId = json["job_id"]?.string ?? ""
        let rawName = json["job_name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.jobName = rawName.isEmpty ? (jobId.isEmpty ? "Scheduled Run" : jobId) : rawName
        self.deliveredAt = json["delivered_at"]?.double ?? 0
        self.preview = json["preview"]?.string ?? ""
        self.unread = json["unread"]?.bool ?? false
        self.running = json["running"]?.bool ?? false
        let cleanProfile = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        self.profile = cleanProfile.isEmpty || cleanProfile == "all" ? "default" : cleanProfile
    }
}

nonisolated struct CronInboxPage: Equatable, Sendable {
    var items: [CronInboxItem]
    var unreadCount: Int
}

nonisolated struct CronInboxReadResult: Equatable, Sendable {
    var sessionId: String
    var unread: Bool
}

nonisolated enum CronInboxAPI {
    static let defaultLimit = 200
    static let sessionSource = "cron_inbox"

    enum ListOutcome: Equatable, Sendable {
        case page(CronInboxPage)
        /// Gateway predates v0.23.6 (`-32601` Method not found).
        case unsupported
    }

    static func list(client: any GatewayClient, profile: String? = nil, limit: Int = defaultLimit) async throws -> ListOutcome {
        var params: [String: JSONValue] = ["limit": .number(Double(max(1, limit)))]
        let trimmed = profile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effectiveProfile = (trimmed.isEmpty || trimmed == "all") ? nil : trimmed
        if let effectiveProfile { params["profile"] = .string(effectiveProfile) }
        do {
            let result = try await client.call("inbox.list", .object(params), timeout: .seconds(10))
            let owner = effectiveProfile ?? "default"
            let items = (result["items"]?.array ?? []).compactMap { CronInboxItem(json: $0, profile: owner) }
            let reportedUnread = result["unread_count"]?.int
            let computedUnread = items.count(where: \.unread)
            return .page(CronInboxPage(items: items, unreadCount: reportedUnread ?? computedUnread))
        } catch let error as RPCError where error.code == -32601 {
            return .unsupported
        }
    }

    static func setRead(client: any GatewayClient, sessionId: String, read: Bool = true, profile: String? = nil) async throws -> CronInboxReadResult {
        var params: [String: JSONValue] = [
            "session_id": .string(sessionId),
            "read": .bool(read),
        ]
        let trimmed = profile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty && trimmed != "all" { params["profile"] = .string(trimmed) }
        let result = try await client.call("inbox.read", .object(params), timeout: .seconds(10))
        return CronInboxReadResult(
            sessionId: result["session_id"]?.string ?? sessionId,
            unread: result["unread"]?.bool ?? !read
        )
    }

    /// Build a `SessionSummary` to open an Inbox run in Chat (carrying `source = "cron_inbox"` and `isRunning`).
    static func sessionSummary(for item: CronInboxItem) -> SessionSummary {
        SessionSummary(
            id: item.sessionId,
            profile: item.profile,
            title: item.jobName,
            preview: item.preview.isEmpty ? nil : item.preview,
            lastActive: item.deliveredAt > 0 ? item.deliveredDate : nil,
            source: sessionSource,
            unread: false,
            isRunning: item.running
        )
    }

    /// Running Inbox items open view-only; once finished (`isRunning == false`), the chat unlocks for in-place replies.
    static func viewOnlyReason(source: String?, isRunning: Bool) -> String? {
        guard source == sessionSource && isRunning else { return nil }
        return "Scheduled job is still running — you can reply here once it finishes."
    }
}

@MainActor @Observable
final class CronInboxStore {
    let client: any GatewayClient
    private(set) var items: [CronInboxItem] = []
    private(set) var unreadCount: Int = 0
    /// False until the backend answers `inbox.list`; resets to false on `-32601` (hide UI without error).
    private(set) var supported: Bool = false
    /// True once the backend explicitly answers `-32601` (older gateway without Cron Inbox).
    private(set) var unsupported: Bool = false
    private(set) var loading: Bool = false
    private(set) var loadError: String?

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private var listGeneration = 0
    @ObservationIgnored private var pendingReads: [String: (unread: Bool, token: Int)] = [:]
    @ObservationIgnored private var nextReadToken = 0

    init(client: any GatewayClient) {
        self.client = client
    }

    func refresh(profile: String? = nil, limit: Int = CronInboxAPI.defaultLimit) async {
        listGeneration += 1
        let gen = listGeneration
        loading = true
        onChange?()
        defer {
            if gen == listGeneration {
                loading = false
                onChange?()
            }
        }
        do {
            let outcome = try await CronInboxAPI.list(client: client, profile: profile, limit: limit)
            guard gen == listGeneration else { return }
            switch outcome {
            case .unsupported:
                supported = false
                unsupported = true
                items = []
                unreadCount = 0
                loadError = nil
            case .page(let page):
                supported = true
                unsupported = false
                loadError = nil
                applyPage(page)
            }
        } catch {
            guard gen == listGeneration else { return }
            loadError = error.localizedDescription
        }
    }

    /// Fans out `inbox.list` across every profile in `profiles` (multi-bot gateways), merging by `deliveredAt` descending.
    func refresh(profiles: [String], limit: Int = CronInboxAPI.defaultLimit) async {
        var unique: [String] = []
        for raw in profiles {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = (trimmed.isEmpty || trimmed == "all") ? "default" : trimmed
            if !unique.contains(id) { unique.append(id) }
        }
        if unique.isEmpty { unique = ["default"] }
        if unique.count == 1 {
            await refresh(profile: unique[0] == "default" ? nil : unique[0], limit: limit)
            return
        }

        listGeneration += 1
        let gen = listGeneration
        loading = true
        onChange?()
        defer {
            if gen == listGeneration {
                loading = false
                onChange?()
            }
        }

        let client = self.client
        var results: [String: Result<CronInboxAPI.ListOutcome, Error>] = [:]
        await withChildTasks(of: (String, Result<CronInboxAPI.ListOutcome, Error>).self) { group in
            for profile in unique {
                group.addTask {
                    let arg: String? = profile == "default" ? nil : profile
                    let outcome = await Result.of { try await CronInboxAPI.list(client: client, profile: arg, limit: limit) }
                    return (profile, outcome)
                }
            }
            while let (profile, result) = await group.next() {
                results[profile] = result
            }
        }
        guard gen == listGeneration else { return }

        var pages: [CronInboxPage] = []
        var sawUnsupported = false
        var firstError: Error?
        for profile in unique {
            switch results[profile] {
            case .success(.page(let page)):
                pages.append(page)
            case .success(.unsupported):
                sawUnsupported = true
            case .failure(let error):
                if firstError == nil { firstError = error }
            case nil:
                break
            }
        }

        if pages.isEmpty {
            if sawUnsupported && firstError == nil {
                supported = false
                unsupported = true
                items = []
                unreadCount = 0
                loadError = nil
            } else if let firstError {
                loadError = firstError.localizedDescription
            }
            return
        }

        var mergedItems: [CronInboxItem] = []
        var seenIds = Set<String>()
        var totalUnread = 0
        for page in pages {
            var dupUnread = 0
            for item in page.items {
                if seenIds.insert(item.sessionId).inserted {
                    mergedItems.append(item)
                } else if item.unread {
                    dupUnread += 1
                }
            }
            totalUnread += max(0, page.unreadCount - dupUnread)
        }
        mergedItems.sort {
            if $0.deliveredAt != $1.deliveredAt { return $0.deliveredAt > $1.deliveredAt }
            return $0.sessionId < $1.sessionId
        }
        supported = true
        unsupported = false
        loadError = nil
        applyPage(CronInboxPage(items: mergedItems, unreadCount: totalUnread))
    }

    /// Optimistically update unread state, write `inbox.read`, and roll back if the RPC fails.
    @discardableResult
    func setRead(sessionId: String, read: Bool, profile: String? = nil) async -> Bool {
        let targetUnread = !read
        let prior = items.first(where: { $0.sessionId == sessionId })?.unread
        nextReadToken += 1
        let token = nextReadToken
        pendingReads[sessionId] = (unread: targetUnread, token: token)
        applyLocalUnread(sessionId: sessionId, unread: targetUnread)
        onChange?()

        do {
            let resolvedProfile = profile ?? items.first(where: { $0.sessionId == sessionId })?.profile
            let answer = try await CronInboxAPI.setRead(client: client, sessionId: sessionId, read: read, profile: resolvedProfile)
            if pendingReads[sessionId]?.token == token {
                pendingReads.removeValue(forKey: sessionId)
                applyLocalUnread(sessionId: answer.sessionId, unread: answer.unread)
                onChange?()
            }
            return true
        } catch {
            if pendingReads[sessionId]?.token == token {
                pendingReads.removeValue(forKey: sessionId)
                if let prior {
                    applyLocalUnread(sessionId: sessionId, unread: prior)
                }
                onChange?()
            }
            return false
        }
    }

    private func applyPage(_ page: CronInboxPage) {
        // Keep any in-flight optimistic mark-read state intact across stale list responses.
        var merged = page.items
        var delta = 0
        for idx in merged.indices {
            if let pending = pendingReads[merged[idx].sessionId], merged[idx].unread != pending.unread {
                delta += pending.unread ? 1 : -1
                merged[idx].unread = pending.unread
            }
        }
        items = merged
        unreadCount = max(0, page.unreadCount + delta)
    }

    private func applyLocalUnread(sessionId: String, unread: Bool) {
        guard let idx = items.firstIndex(where: { $0.sessionId == sessionId }) else { return }
        let old = items[idx].unread
        guard old != unread else { return }
        items[idx].unread = unread
        unreadCount = max(0, unreadCount + (unread ? 1 : -1))
    }
}
