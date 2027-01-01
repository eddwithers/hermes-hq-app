import Foundation

/// Verified external usage and billing portal pages for providers shown in HQ's usage meters.
/// Unknown, local, or custom providers return `nil` so the UI never offers a broken link.
nonisolated enum UsagePortal {
    nonisolated enum Kind: Sendable {
        /// Subscription / plan allowance gauges (e.g. Claude Pro/Max, Nous Portal, Codex).
        case plan
        /// Pay-as-you-go API credit or spend balance (e.g. OpenRouter credits, Anthropic API console).
        case balance
    }

    nonisolated struct Destination: Hashable, Sendable {
        let title: String
        let url: URL

        var actionTitle: String { "Open \(title) Usage" }
    }

    static func destination(provider: String, fallbackTitle: String = "", kind: Kind = .plan) -> Destination? {
        guard let url = url(provider: provider, kind: kind) else { return nil }
        let title = displayTitle(provider: provider, fallback: fallbackTitle)
        return Destination(title: title, url: url)
    }

    /// The page behind a provider's limits. A plan keeps its own page while its limits can't be read and it has no
    /// gauges. Only OpenRouter's prepaid credits come as a block without one.
    static func destination(for block: UsageBlock) -> Destination? {
        let prepaid = block.gauges.isEmpty && normalized(block.provider) == "openrouter"
        return destination(provider: block.provider, fallbackTitle: block.title, kind: prepaid ? .balance : .plan)
    }

    static func url(provider: String, kind: Kind = .plan) -> URL? {
        let slug = normalized(provider)
        switch slug {
        case "nous", "nous-portal":
            return Portal.billingPage
        case "openrouter":
            return URL(string: kind == .balance
                ? "https://openrouter.ai/settings/credits"
                : "https://openrouter.ai/activity")
        case "anthropic", "claude", "claude-code", "claude-subscription", "claude-subscription-directsdk-experimental":
            return URL(string: kind == .balance
                ? "https://console.anthropic.com/settings/usage"
                : "https://claude.ai/settings/usage")
        case "openai-codex", "codex":
            return URL(string: "https://chatgpt.com/codex/settings/usage")
        case "openai", "openai-api":
            return URL(string: "https://platform.openai.com/usage")
        case "google-ai-ultra", "google-account", "solstice":
            return URL(string: "https://one.google.com/ai")
        case "gemini", "google":
            return URL(string: "https://aistudio.google.com/usage")
        case "vertex", "vertex-ai":
            return URL(string: "https://console.cloud.google.com/vertex-ai")
        case "copilot", "github-copilot", "copilot-acp":
            return URL(string: "https://github.com/settings/copilot")
        case "xai":
            return URL(string: "https://console.x.ai")
        case "xai-oauth":
            return URL(string: "https://grok.com/?_s=usage")
        case "deepseek":
            return URL(string: "https://platform.deepseek.com/usage")
        case "fireworks":
            return URL(string: "https://app.fireworks.ai/account/billing")
        case "cursor":
            return URL(string: "https://cursor.com/dashboard")
        case "ollama-cloud":
            return URL(string: "https://ollama.com/settings")
        case "minimax", "minimax-oauth":
            return URL(string: kind == .balance
                ? "https://platform.minimax.io/user-center/payment/balance"
                : "https://platform.minimax.io/console/plan")
        case "kimi-coding":
            return URL(string: kind == .balance
                ? "https://platform.kimi.ai/console/fee-detail"
                : "https://www.kimi.com/code/console")
        case "alibaba":
            return URL(string: "https://modelstudio.console.alibabacloud.com")
        case "bedrock":
            return URL(string: "https://console.aws.amazon.com/bedrock")
        case "opencode-go":
            return URL(string: "https://opencode.ai/auth")
        default:
            return nil
        }
    }

    private static func normalized(_ provider: String) -> String {
        provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func displayTitle(provider: String, fallback: String) -> String {
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        switch normalized(provider) {
        case "claude-subscription", "claude-subscription-directsdk-experimental":
            return "Claude"
        case "google-ai-ultra":
            return "Google AI Ultra"
        case "google-account", "solstice":
            return trimmedFallback.isEmpty ? "Google AI" : trimmedFallback
        case "opencode-go":
            return "OpenCode Go"
        default:
            let name = SidebarUsage.providerName(slug: provider, fallback: fallback)
            return name.isEmpty ? provider.trimmingCharacters(in: .whitespacesAndNewlines) : name
        }
    }
}
