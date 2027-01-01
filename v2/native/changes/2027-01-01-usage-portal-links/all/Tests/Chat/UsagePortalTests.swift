import Foundation
import Testing
@testable import HermesHQNative

@Suite("Usage portal links")
struct UsagePortalTests {
    @Test func mapsCoreProvidersToVerifiedHTTPSPortals() throws {
        let nous = try #require(UsagePortal.destination(provider: "nous", fallbackTitle: "Nous Portal"))
        #expect(nous.url == Portal.billingPage)
        #expect(nous.actionTitle == "Open Nous Usage")

        let openRouterPlan = try #require(UsagePortal.destination(provider: "openrouter", kind: .plan))
        #expect(openRouterPlan.url.absoluteString == "https://openrouter.ai/activity")
        #expect(openRouterPlan.actionTitle == "Open OpenRouter Usage")

        let openRouterBalance = try #require(UsagePortal.destination(provider: "openrouter", kind: .balance))
        #expect(openRouterBalance.url.absoluteString == "https://openrouter.ai/settings/credits")

        let claudeSub = try #require(UsagePortal.destination(provider: "anthropic", kind: .plan))
        #expect(claudeSub.url.absoluteString == "https://claude.ai/settings/usage")
        #expect(claudeSub.actionTitle == "Open Claude Usage")

        let anthropicAPI = try #require(UsagePortal.destination(provider: "anthropic", kind: .balance))
        #expect(anthropicAPI.url.absoluteString == "https://console.anthropic.com/settings/usage")

        let codex = try #require(UsagePortal.destination(provider: "openai-codex"))
        #expect(codex.url.absoluteString == "https://chatgpt.com/codex/settings/usage")
        #expect(codex.actionTitle == "Open Codex Usage")

        let openAI = try #require(UsagePortal.destination(provider: "openai"))
        #expect(openAI.url.absoluteString == "https://platform.openai.com/usage")

        let gemini = try #require(UsagePortal.destination(provider: "gemini"))
        #expect(gemini.url.absoluteString == "https://aistudio.google.com/usage")

        let ultra = try #require(UsagePortal.destination(provider: "google-ai-ultra"))
        #expect(ultra.url.absoluteString == "https://one.google.com/ai")
        #expect(ultra.actionTitle == "Open Google AI Ultra Usage")

        let googlePro = try #require(UsagePortal.destination(provider: "google-account", fallbackTitle: "Google AI Pro"))
        #expect(googlePro.url.absoluteString == "https://one.google.com/ai")
        #expect(googlePro.actionTitle == "Open Google AI Pro Usage")

        let vertex = try #require(UsagePortal.destination(provider: "vertex"))
        #expect(vertex.url.absoluteString == "https://console.cloud.google.com/vertex-ai")

        let kimiPlan = try #require(UsagePortal.destination(provider: "kimi-coding", kind: .plan))
        #expect(kimiPlan.url.absoluteString == "https://www.kimi.com/code/console")
        let kimiBalance = try #require(UsagePortal.destination(provider: "kimi-coding", kind: .balance))
        #expect(kimiBalance.url.absoluteString == "https://platform.kimi.ai/console/fee-detail")

        let copilot = try #require(UsagePortal.destination(provider: "github-copilot"))
        #expect(copilot.url.absoluteString == "https://github.com/settings/copilot")
    }

    private func block(_ provider: String, gauges: [UsageGauge] = [], notes: [String] = []) -> UsageBlock {
        UsageBlock(id: provider, provider: provider, title: provider, account: nil, current: false, gauges: gauges, notes: notes)
    }

    @Test func aPlanWithoutAReadingStillOpensItsPlanPage() {
        for note in ["Limits unavailable", "Checking limits…", "Rate limited", "Signed out"] {
            #expect(UsagePortal.destination(for: block("anthropic", notes: [note]))?.url.absoluteString
                == "https://claude.ai/settings/usage")
            #expect(UsagePortal.destination(for: block("kimi-coding", notes: [note]))?.url.absoluteString
                == "https://www.kimi.com/code/console")
        }
    }

    @Test func openRouterOpensCreditsUntilItsKeyHasALimit() {
        let gauge = UsageGauge(id: "week", title: "Weekly", left: 0.5, reset: nil, resetsAt: nil)
        #expect(UsagePortal.destination(for: block("openrouter", notes: ["$12.00 credits left"]))?.url.absoluteString
            == "https://openrouter.ai/settings/credits")
        #expect(UsagePortal.destination(for: block("openrouter", gauges: [gauge]))?.url.absoluteString
            == "https://openrouter.ai/activity")
    }

    @Test func subscriptionsAndAPIKeysOpenTheirOwnPages() {
        #expect(UsagePortal.url(provider: "xai-oauth")?.absoluteString == "https://grok.com/?_s=usage")
        #expect(UsagePortal.url(provider: "xai")?.absoluteString == "https://console.x.ai")
        #expect(UsagePortal.url(provider: "minimax-oauth", kind: .plan)?.absoluteString
            == "https://platform.minimax.io/console/plan")
        #expect(UsagePortal.url(provider: "minimax", kind: .balance)?.absoluteString
            == "https://platform.minimax.io/user-center/payment/balance")
    }

    @Test func normalizesCaseWhitespaceAndAliases() {
        #expect(UsagePortal.url(provider: "  NOUS-PORTAL \n") == Portal.billingPage)
        #expect(UsagePortal.url(provider: "Claude-Subscription", kind: .plan)?.absoluteString == "https://claude.ai/settings/usage")
        #expect(UsagePortal.url(provider: "CODEX")?.absoluteString == "https://chatgpt.com/codex/settings/usage")
        #expect(UsagePortal.url(provider: "ollama-cloud")?.absoluteString == "https://ollama.com/settings")
    }

    @Test func returnsNilForLocalCustomAndUnknownProviders() {
        #expect(UsagePortal.destination(provider: "") == nil)
        #expect(UsagePortal.destination(provider: "   ") == nil)
        #expect(UsagePortal.destination(provider: "ollama") == nil)
        #expect(UsagePortal.destination(provider: "custom:my-vllm") == nil)
        #expect(UsagePortal.destination(provider: "unknown-provider") == nil)
    }

    @Test func everyMappedPortalIsHTTPS() {
        let slugs = [
            "nous", "nous-portal", "openrouter", "anthropic", "claude", "claude-code",
            "claude-subscription", "openai-codex", "codex", "openai", "openai-api",
            "google-ai-ultra", "google-account", "solstice", "gemini", "google", "vertex", "vertex-ai",
            "copilot", "github-copilot", "copilot-acp", "xai", "xai-oauth", "deepseek",
            "fireworks", "cursor", "ollama-cloud", "minimax", "minimax-oauth",
            "kimi-coding", "alibaba", "bedrock", "opencode-go",
            "claude-subscription-directsdk-experimental",
        ]
        for slug in slugs {
            for kind in [UsagePortal.Kind.plan, .balance] {
                let dest = UsagePortal.destination(provider: slug, kind: kind)
                #expect(dest != nil, "Expected portal for \(slug)")
                #expect(dest?.url.scheme == "https", "Portal for \(slug) must use HTTPS")
                #expect(dest?.url.host?.isEmpty == false, "Portal for \(slug) must have a host")
            }
        }
    }
}
