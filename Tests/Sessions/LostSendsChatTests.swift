import Foundation
import Testing
@testable import HermesHQNative

/// [sessions-m9] The chat's side of a send that may never have arrived (docs/spec/3x-sessions.md §9.4): kept for its
/// Sessions row, cleared when the mark clears, and put back as the marked bubble when the chat opens again.
@Suite("Lost sends and the chat", .serialized)
@MainActor
struct LostSendsChatTests {
    private let rows: [JSONValue] = [
        ["role": "user", "content": "first", "row_id": 10, "timestamp": 1_791_590_000],
        ["role": "assistant", "content": "an answer", "row_id": 11, "timestamp": 1_791_590_001],
    ]

    private func harness(_ store: LostSends?, rows: [JSONValue]) throws -> (ChatHarness, LiveChatSession) {
        let h = try ChatHarness()
        h.setPage("24", rows: rows)
        let s = h.make()
        s.lostSends = store
        return (h, s)
    }

    private func losePrompts(_ h: ChatHarness) throws {
        let resume = try ChatFixtures.json("perf-resume.json")["result"] ?? .null
        h.client.onCall { method, _ in
            switch method {
            case "prompt.submit": throw RPCError.connectionLost("prompt.submit")
            case "session.resume", "session.activate": return resume
            default: return [:]
            }
        }
    }

    @Test func aLostSendIsKeptComesBackAndGoesWithItsBubble() async throws {
        let store = LostSends(base: BotsTest.tempDirectory())
        var changes = 0
        store.onChange = { changes += 1 }
        let (h, s) = try harness(store, rows: rows)
        #expect(await h.open())
        try losePrompts(h)
        s.send("  call the plumber ")
        #expect(await waitUntil { h.lastUser?.error == LiveChatSession.unconfirmedMark })
        let account = h.client.account.id
        let kept = store.entries(accountId: account, profile: "default", chatId: h.stored)
        #expect(kept.map(\.text) == ["call the plumber"] && kept.first?.id == h.lastUser?.id && kept.first?.after == 11)
        #expect(changes == 1)

        // The chat is opened again (another screen, or the next launch): the bubble is back, marked, once.
        let (h2, s2) = try harness(store, rows: rows)
        #expect(await h2.open())
        let back = s2.messages.filter { $0.role == .user && $0.error == LiveChatSession.unconfirmedMark }
        #expect(back.map(\.plainText) == ["call the plumber"] && s2.messages.last?.id == back.first?.id)
        #expect(back.first?.id.hasPrefix("local-user-lost-") == true && back.first?.isLocal == true)
        #expect(store.entries(accountId: account, profile: "default", chatId: h.stored).map(\.id) == back.map(\.id))
        s2.refresh()
        try await Task.sleep(for: .milliseconds(300))
        s2.flushChanges()
        #expect(s2.messages.filter { $0.error == LiveChatSession.unconfirmedMark }.count == 1)       // never twice
        #expect(store.entries(accountId: account, profile: "default", chatId: h.stored).count == 1)

        // Delete takes the bubble and the row's words.
        s2.deleteUndelivered(try #require(back.first?.id))
        #expect(!s2.messages.contains { $0.error != nil })
        #expect(store.first(accountId: account, profile: "default", chatId: h.stored) == nil)
        let (h3, s3) = try harness(store, rows: rows)
        #expect(await h3.open())
        #expect(s3.messages.map(\.plainText) == ["first", "an answer"])
    }

    /// Even if another device continued the chat, the unconfirmed send returns below all stored replies.
    @Test func aRestoredBubbleGoesBelowLaterHistory() async throws {
        let store = LostSends(base: BotsTest.tempDirectory())
        let (h, s) = try harness(store, rows: rows)
        #expect(await h.open())
        try losePrompts(h)
        s.send("call the plumber")
        #expect(await waitUntil { h.lastUser?.error == LiveChatSession.unconfirmedMark })
        var entry = try #require(store.first(accountId: h.client.account.id, profile: "default", chatId: h.stored))
        entry.at = Date(timeIntervalSince1970: 1_791_590_100) // deterministic send time between the fixture's turns
        store.note(accountId: h.client.account.id, profile: "default", chatId: h.stored, entry: entry)
        let later: [JSONValue] = rows + [
            ["role": "user", "content": "something else", "row_id": 12, "timestamp": 1_791_590_900],
            ["role": "assistant", "content": "a later answer", "row_id": 13, "timestamp": 1_791_590_901],
        ]
        let (h2, s2) = try harness(store, rows: later)
        #expect(await h2.open())
        #expect(s2.messages.map(\.plainText) == ["first", "an answer", "something else", "a later answer", "call the plumber"])
        #expect(s2.messages.last?.error == LiveChatSession.unconfirmedMark)
        // Old entries without row anchors also go to the end, regardless of their saved time.
        let old = LostSends.Entry(id: "x", text: "t", at: Date(timeIntervalSince1970: 1_791_590_000.5))
        #expect(s2.lostSendPlace(old) == s2.messages.count)
        #expect(s2.lostSendPlace(LostSends.Entry(id: "y", text: "t", at: Date(timeIntervalSince1970: 1_800_000_000))) == s2.messages.count)
    }

    @Test func severalRestoredSendsStayInSendingOrderAfterHistoryMerges() async throws {
        let store = LostSends(base: BotsTest.tempDirectory())
        let (h, s) = try harness(store, rows: rows)
        let at = Date(timeIntervalSince1970: 1_791_590_100)
        // Persistence order need not be sending order (an existing entry can be updated later).
        for (id, text, offset) in [("second", "second missing", 2.0), ("first", "first missing", 1.0)] {
            store.note(accountId: h.client.account.id, profile: "default", chatId: h.stored,
                       entry: .init(id: id, text: text, at: at.addingTimeInterval(offset), after: 11))
        }
        #expect(await h.open())
        let restored = Array(s.messages.suffix(2))
        #expect(restored.map(\.plainText) == ["first missing", "second missing"])
        #expect(restored.allSatisfy { $0.error == LiveChatSession.unconfirmedMark })

        // A later history refresh brings older and newer stored rows: unmatched local bubbles stay at the end.
        let history: [JSONValue] = [
            ["role": "user", "content": "earlier question", "row_id": 8, "timestamp": 1_791_589_900],
            ["role": "assistant", "content": "earlier reply", "row_id": 9, "timestamp": 1_791_589_901],
        ] + rows + [
            ["role": "user", "content": "another question", "row_id": 12, "timestamp": 1_791_590_900],
            ["role": "assistant", "content": "another reply", "row_id": 13, "timestamp": 1_791_590_901],
        ]
        s.replaceTranscript(with: Hydration.fold(history), replaceAll: false)
        s.restoreLostSends()
        #expect(s.messages.map(\.plainText) == ["earlier question", "earlier reply", "first", "an answer",
                                                 "another question", "another reply", "first missing", "second missing"])
        #expect(Array(s.messages.suffix(2)).map(\.id) == restored.map(\.id))

        // New events during this visit append normally, below the restored bubbles; they are not pinned notices.
        s.appendMessage(ChatMessage(id: "local-assistant-next", role: .assistant, parts: [.text("new live reply")]))
        s.restoreLostSends()
        #expect(Array(s.messages.suffix(3)).map(\.plainText) == ["first missing", "second missing", "new live reply"])
    }

    @Test func aSendThatArrivedGoesQuietly() async throws {
        let store = LostSends(base: BotsTest.tempDirectory())
        let (h, s) = try harness(store, rows: rows)
        #expect(await h.open())
        try losePrompts(h)
        s.send("did this arrive")
        #expect(await waitUntil { h.lastUser?.error == LiveChatSession.unconfirmedMark })
        let account = h.client.account.id
        #expect(store.entries(accountId: account, profile: "default", chatId: h.stored).count == 1)
        var entry = try #require(store.first(accountId: account, profile: "default", chatId: h.stored))
        entry.at = Date(timeIntervalSince1970: 1_791_590_032)
        store.note(accountId: account, profile: "default", chatId: h.stored, entry: entry)
        // The gateway did store it (its clock 30 seconds behind the phone's): the next open shows no marked twin.
        let arrived = rows + [["role": "user", "content": "did this arrive", "row_id": 12, "timestamp": 1_791_590_002],
                              ["role": "assistant", "content": "It did.", "row_id": 13, "timestamp": 1_791_590_003]]
        let (h2, s2) = try harness(store, rows: arrived)
        #expect(await h2.open())
        #expect(s2.messages.map(\.plainText) == ["first", "an answer", "did this arrive", "It did."])
        #expect(!s2.messages.contains { $0.error != nil })
        #expect(store.entries(accountId: account, profile: "default", chatId: h.stored).isEmpty)
        // The same words from before the send are not proof: the bubble returns.
        s.send("first")
        #expect(await waitUntil { s.messages.last?.error == LiveChatSession.unconfirmedMark })
        let (h3, s3) = try harness(store, rows: rows)
        #expect(await h3.open())
        #expect(s3.messages.map(\.plainText) == ["first", "an answer", "first"] && s3.messages.last?.error == LiveChatSession.unconfirmedMark)
    }

    @Test func checkAndSendAgainClearTheRowsWords() async throws {
        let store = LostSends(base: BotsTest.tempDirectory())
        let (h, s) = try harness(store, rows: rows)
        #expect(await h.open())
        try losePrompts(h)
        s.send("one")
        #expect(await waitUntil { h.lastUser?.error == LiveChatSession.unconfirmedMark })
        let account = h.client.account.id
        let id = try #require(h.lastUser?.id)
        // Check finds it in the stored chat: the mark and the entry go.
        h.setPage("24", rows: rows + [["role": "user", "content": "one", "row_id": 12, "timestamp": 1_791_590_002]])
        #expect(await s.checkDelivery(id) == true)
        #expect(store.entries(accountId: account, profile: "default", chatId: h.stored).isEmpty)
        // Send Again replaces the entry with the new send's (which is lost again here).
        s.send("two")
        #expect(await waitUntil { s.messages.last?.plainText == "two" && s.messages.last?.error == LiveChatSession.unconfirmedMark })
        let second = try #require(s.messages.last?.id)
        let outcome = await s.sendAgain(second)
        #expect(outcome == .resent)
        #expect(await waitUntil { s.messages.last?.plainText == "two" && s.messages.last?.error == LiveChatSession.unconfirmedMark
            && s.messages.last?.id != second })
        let kept = store.entries(accountId: account, profile: "default", chatId: h.stored)
        #expect(kept.map(\.text) == ["two"] && kept.first?.id == s.messages.last?.id)
    }

    @Test func compactedHistoryKeepsTheLostBubbleAtTheEndAcrossOpens() async throws {
        let store = LostSends(base: BotsTest.tempDirectory())
        let (h, _) = try harness(store, rows: [])
        let at = Date(timeIntervalSince1970: 1_791_591_000)
        store.note(accountId: h.client.account.id, profile: "default", chatId: h.stored,
                   entry: .init(id: "local-user-missing", text: "bring the blue folder", at: at, after: 11))
        // Compaction copied older rows to higher ids, including an older prompt with identical words.
        let compacted: [JSONValue] = [
            ["role": "user", "content": "bring the blue folder", "row_id": 20, "timestamp": 1_791_590_000],
            ["role": "assistant", "content": "Earlier answer", "row_id": 21, "timestamp": 1_791_590_001],
        ]
        for _ in 0..<3 {
            let (opened, session) = try harness(store, rows: compacted)
            #expect(await opened.open())
            let bubble = try #require(session.messages.last)
            #expect(session.messages.map(\.plainText) == ["bring the blue folder", "Earlier answer", "bring the blue folder"])
            #expect(bubble.error == LiveChatSession.unconfirmedMark)
            let entry = try #require(store.first(accountId: h.client.account.id, profile: "default", chatId: h.stored))
            #expect(entry.id == bubble.id && entry.at == at && entry.after == 11)
            session.restoreLostSends()
            #expect(session.messages.count == 3 && session.messages.last?.id == bubble.id)
        }
        let later = compacted + [["role": "assistant", "content": "Later answer", "row_id": 22, "timestamp": 1_791_591_120]]
        let (opened, session) = try harness(store, rows: later)
        #expect(await opened.open())
        #expect(session.messages.map(\.plainText) == ["bring the blue folder", "Earlier answer", "Later answer", "bring the blue folder"])
        session.deleteUndelivered(try #require(session.messages.last?.id))
        #expect(store.first(accountId: h.client.account.id, profile: "default", chatId: h.stored) == nil)
    }

    @Test func placementIgnoresRowAnchorsClockSkewAndMissingTimestamps() throws {
        let (_, s) = try harness(nil, rows: [])
        let at = Date(timeIntervalSince1970: 1_791_591_000)
        s.appendMessage(ChatMessage(id: "before", role: .user, parts: [.text("before")], timestamp: at.addingTimeInterval(-120), rowId: 10))
        s.appendMessage(ChatMessage(id: "after", role: .assistant, parts: [.text("after")], timestamp: at.addingTimeInterval(-30), rowId: 12))
        let entry = LostSends.Entry(id: "missing", text: "folder", at: at, after: 10)
        #expect(s.lostSendPlace(entry) == s.messages.count) // placement never uses the gateway clock
        s.updateMessage("after") { $0.timestamp = at.addingTimeInterval(-61) }
        #expect(s.lostSendPlace(entry) == s.messages.count)
        s.updateMessage("before") { $0.timestamp = nil }
        s.updateMessage("after") { $0.timestamp = nil }
        #expect(s.lostSendPlace(entry) == s.messages.count)
    }

    @Test func arrivalRequiresRecentWordsAndARowPastTheAnchor() throws {
        let store = LostSends(base: BotsTest.tempDirectory())
        let (h, s) = try harness(store, rows: [])
        let at = Date(timeIntervalSince1970: 1_791_591_000)
        store.note(accountId: h.client.account.id, profile: "default", chatId: h.stored,
                   entry: .init(id: "missing", text: "folder", at: at, after: 11))
        s.appendMessage(ChatMessage(id: "copy", role: .user, parts: [.text("folder")], timestamp: at.addingTimeInterval(-61), rowId: 20))
        s.settleLostSends()
        #expect(store.count(accountId: h.client.account.id) == 1)
        s.updateMessage("copy") { $0.timestamp = nil }
        s.settleLostSends()
        #expect(store.count(accountId: h.client.account.id) == 1) // missing time is not proof of arrival
        s.updateMessage("copy") { $0.timestamp = at.addingTimeInterval(-60); $0.rowId = 11 }
        s.settleLostSends()
        #expect(store.count(accountId: h.client.account.id) == 1)
        s.updateMessage("copy") { $0.rowId = 20; $0.parts = [.text("different words")] }
        s.settleLostSends()
        #expect(store.count(accountId: h.client.account.id) == 1)
        s.updateMessage("copy") { $0.parts = [.text("folder")] }
        s.settleLostSends()
        #expect(store.count(accountId: h.client.account.id) == 0)
    }

    @Test func aChatWithoutTheStoreKeepsNothing() async throws {
        let (h, s) = try harness(nil, rows: rows)
        LostSends.shared.purge(accountId: h.client.account.id)        // nothing of an earlier run in the test host's folder
        #expect(await h.open())
        try losePrompts(h)
        s.send("nobody is told")
        #expect(await waitUntil { h.lastUser?.error == LiveChatSession.unconfirmedMark })
        #expect(LostSends.shared.entries(accountId: h.client.account.id, profile: "default", chatId: h.stored).isEmpty)
    }
}
