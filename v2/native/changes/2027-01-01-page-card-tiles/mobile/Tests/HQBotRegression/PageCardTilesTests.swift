import Foundation
import Testing
import UIKit
@testable import HermesHQNative

@Suite(.serialized) @MainActor struct PageCardTilesTests {
    @Test func inlinePagePlayerShowsRunAndAddToTilesAndTogglesPin() throws {
        let accountId = "test-page-card-pin-\(UUID().uuidString)"
        let context = MediaContext(accountId: accountId, profile: "ivy", storedSessionId: "s1")
        let pins = ArtifactPins.of(accountId: accountId)
        defer { for p in pins.pins { pins.unpin(id: p.id) } }

        let player = InlinePagePlayer(frame: CGRect(x: 0, y: 0, width: 320, height: InlinePageSource.bar))
        player.configure(.file(path: "/work/health-snapshot.html", name: "health-snapshot.html", context: context),
                         row: "r1", scope: "s")
        player.layoutIfNeeded()

        let run = try #require(player.subviews.first { $0.accessibilityIdentifier == "chat.page-run" } as? UIButton)
        let pin = try #require(player.subviews.first { $0.accessibilityIdentifier == "chat.page-pin" } as? UIButton)
        #expect(!pin.isHidden)
        #expect(run.configuration?.title == "Run in chat")
        #expect(pin.configuration?.title == "Add to Tiles")
        #expect(run.bounds.width >= 44 && run.bounds.height >= 44)
        #expect(pin.bounds.width >= 44 && pin.bounds.height >= 44)
        #expect(!run.frame.intersects(pin.frame))

        // Tapping Add to Tiles pins with the clean human-readable title and updates the button.
        pin.sendActions(for: .touchUpInside)
        #expect(pins.isPinned(profile: "ivy", value: "/work/health-snapshot.html"))
        #expect(pins.pins.first?.name == "Health Snapshot")
        #expect(pin.configuration?.title == "In Tiles")

        // Tapping again unpins and resets the button back to Add to Tiles.
        pin.sendActions(for: .touchUpInside)
        #expect(!pins.isPinned(profile: "ivy", value: "/work/health-snapshot.html"))
        #expect(pin.configuration?.title == "Add to Tiles")

        // Inline HTML code fences have no file path to pin, so Add to Tiles stays hidden.
        player.configure(.code("<!doctype html><html><body>Hi</body></html>"), row: "r2", scope: "s")
        player.layoutIfNeeded()
        #expect(pin.isHidden)
        #expect(run.frame.width == 320)

        // Recycling an expanded cell before frame shrinks back to bar height must re-sync buttons in layoutSubviews.
        let recycled = InlinePagePlayer(frame: CGRect(x: 0, y: 0, width: 320, height: 320))
        recycled.configure(.file(path: "/work/health-snapshot.html", name: "health-snapshot.html", context: context),
                           row: "r3", scope: "s")
        recycled.frame = CGRect(x: 0, y: 0, width: 320, height: InlinePageSource.bar)
        recycled.layoutIfNeeded()
        let recycledPin = try #require(recycled.subviews.first { $0.accessibilityIdentifier == "chat.page-pin" } as? UIButton)
        let recycledExpand = try #require(recycled.subviews.first { $0.accessibilityIdentifier == "chat.page-expand" } as? UIButton)
        #expect(!recycledPin.isHidden && recycledExpand.isHidden)
    }

    /// Large text or a narrow card: the symbols go before a word is cut short, and come back with the room.
    @Test func narrowBarKeepsBothButtonsWhole() throws {
        let context = MediaContext(accountId: "test-page-card-narrow", profile: "ivy", storedSessionId: "s1")
        let player = InlinePagePlayer(frame: CGRect(x: 0, y: 0, width: 200, height: InlinePageSource.bar))
        player.configure(.file(path: "/work/health-snapshot.html", name: "health-snapshot.html", context: context),
                         row: "r1", scope: "s")
        for (width, symbols) in [(CGFloat(200), false), (600, true), (200, false)] {
            player.frame.size.width = width
            player.setNeedsLayout()
            player.layoutIfNeeded()
            let shown = player.subviews.compactMap { $0 as? UIButton }.filter { !$0.isHidden }
            #expect(shown.count == 2)
            for button in shown {
                let config = try #require(button.configuration), title = try #require(config.title)
                let font = HQFont.scaled(15, weight: .medium, like: .subheadline, cap: 20)
                #expect((config.image != nil) == symbols)
                #expect((title as NSString).size(withAttributes: [.font: font]).width + 8 <= button.frame.width)
            }
            #expect(!shown[0].frame.intersects(shown[1].frame))
        }
    }
}
