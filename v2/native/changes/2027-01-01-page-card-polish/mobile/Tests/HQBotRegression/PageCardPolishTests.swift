import Foundation
import Testing
import UIKit
@testable import HermesHQNative

@Suite(.serialized) @MainActor struct PageCardPolishTests {
    @Test func pageCardTitleDerivesCleanNamesWithoutReadingFiles() {
        #expect(PageCardTitle.displayName(file: "health-snapshot.html") == "Health Snapshot")
        #expect(PageCardTitle.displayName(file: "nous_usage_rings.htm") == "Nous Usage Rings")
        #expect(PageCardTitle.displayName(file: "q4-kpi-report.HTML") == "Q4 KPI Report")
        #expect(PageCardTitle.displayName(file: "healthSnapshot.html") == "Health Snapshot")
        #expect(PageCardTitle.displayName(file: "ipad-ios-guide.html") == "iPad iOS Guide")
        #expect(PageCardTitle.displayName(file: "iOS-guide.html") == "iOS Guide")
        #expect(PageCardTitle.displayName(file: "iPadOSReleaseNotes.html") == "iPadOS Release Notes")
        #expect(PageCardTitle.displayName(file: "macOS_status.html") == "macOS Status")
        #expect(PageCardTitle.displayName(file: "/work/dir/daily-api-summary.html") == "Daily API Summary")
        #expect(PageCardTitle.displayName(file: "health-snapshot.html", title: "Weekly Vitals") == "Weekly Vitals")
        #expect(PageCardTitle.displayName(file: "health-snapshot.html", title: "health-snapshot.html") == "Health Snapshot")
        #expect(PageCardTitle.displayName(file: "health-snapshot.html", title: "health-snapshot") == "Health Snapshot")
        #expect(PageCardTitle.displayName(file: ".html") == ".html")
        #expect(PageCardTitle.displayName(file: "2026-12-31-report.html") == "2026-12-31 Report")
        #expect(PageCardTitle.displayName(file: "sales_2026_01_02.html") == "Sales 2026-01-02")
        #expect(PageCardTitle.displayName(file: "sales-2026-01.html") == "Sales 2026-01")
        #expect(PageCardTitle.displayName(file: "GPT5Results.html") == "GPT5 Results")
        #expect(PageCardTitle.displayName(file: "gpt5-results.html") == "GPT5 Results")
        #expect(PageCardTitle.displayName(file: "README.html") == "README")
        #expect(PageCardTitle.displayName(file: "mcp-gpu-usage.html") == "MCP GPU Usage")
    }

    @Test func mobilePageCardOmitsDropShadowAndBorderAtStandardContrast() throws {
        let context = MediaContext(accountId: "local", profile: "ivy", storedSessionId: "s1")
        var reply = BubbleRow(mine: false, text: "::preview{file=\"/work/health-snapshot.html\"}", markdown: true,
                              partIndex: 0, joinsAbove: false, joinsBelow: false, tail: true, time: nil,
                              pending: false, streaming: false)
        reply.allowsInlinePage = true
        reply.mediaContext = context
        let row = ChatRow(id: "p1|b0", messageId: "p1", scope: "s", fingerprint: 0,
                          kind: .bubble(reply), gapAbove: 6, variant: 0)
        let style = ChatStyleCache.shared.style(for: .large)
        guard case .bubble(let laid) = TextLayout.layout(row, width: 360, style: style).content else {
            Issue.record("Expected bubble layout")
            return
        }
        let placed = try #require(laid.blocks.first)
        let card = BlockView()
        card.onTogglePage = {}
        card.configure(placed, mine: false, rowID: "p1")
        #expect(card.layer.shadowOpacity == 0)
        #expect(card.layer.borderWidth == 0)
        let page = try #require(card.accessibleControls.compactMap { $0 as? PageCardView }.first)
        #expect(page.accessibilityLabel == "Page, Health Snapshot")

        // Increase Contrast restores a clean 1 px hairline without re-introducing a drop shadow.
        card.traitOverrides.accessibilityContrast = .high
        card.updateTraitsIfNeeded()
        card.configure(placed, mine: false, rowID: "p2")
        #expect(card.layer.shadowOpacity == 0)
        #expect(card.layer.borderWidth > 0)
    }
}
