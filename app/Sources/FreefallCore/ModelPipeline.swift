import Foundation

/// Options, validation, and CLI arguments for Freefall's multi-model pipeline
/// (Planner thinking, Live voice model + thinking, Decision/Verifier, Grounder).
public enum ModelPipeline {
    public struct Option: Equatable, Sendable, Identifiable {
        public let id: String
        public let label: String
        public let note: String

        public init(id: String, label: String, note: String = "") {
            self.id = id
            self.label = label
            self.note = note
        }
    }

    /// Sentinel stored in UserDefaults to explicitly disable visual grounding (`--grounder ""`).
    public static let axOnlyGrounderID = "none"

    public static let plannerThinkingLevels: [Option] = [
        Option(id: "auto", label: "Auto (default)", note: "Uses each model's lowest-latency control-loop default."),
        Option(id: "off", label: "Off", note: "Disables thinking where supported (fastest, lowest token cost)."),
        Option(id: "minimal", label: "Minimal", note: "Lightest thinking level (Gemini 3.x Flash; clamped to Low on Gemini 4)."),
        Option(id: "low", label: "Low", note: "Fast reasoning with better multi-step reliability."),
        Option(id: "medium", label: "Medium", note: "Balanced reasoning for complex desktop workflows."),
        Option(id: "high", label: "High", note: "Deepest reasoning (slower, higher token cost)."),
    ]

    public static let liveThinkingLevels: [Option] = [
        Option(id: "minimal", label: "Minimal (fastest)", note: "Fastest response time; works on all Live models."),
        Option(id: "low", label: "Low", note: "Light Live reasoning with non-blocking tool calls (Gemini 4 Live)."),
        Option(id: "medium", label: "Medium", note: "Deeper Live reasoning with non-blocking tool calls (Gemini 4 Live)."),
        Option(id: "high", label: "High", note: "Maximum Live reasoning (slower first reply)."),
    ]

    public static let liveModels: [Option] = [
        Option(id: "gemini-live:gemini-4-live", label: "Gemini 4 Live (Recommended)",
               note: "Fastest TTFA, native audio + 1 fps video, supports Live thinking levels."),
        Option(id: "gemini-live:gemini-3.8-live", label: "Gemini 3.8 Live",
               note: "Legacy Gemini Live model (does not support thinkingLevel)."),
        Option(id: "gemini-duplex:gemini-live-duplex-1", label: "Gemini Live Duplex 1",
               note: "Full-duplex Interactions API live session."),
        Option(id: "openai-realtime:gpt-realtime-2.1-mini", label: "OpenAI Realtime 2.1 Mini",
               note: "Uses OPENAI_API_KEY."),
    ]

    public static let deciders: [Option] = [
        Option(id: "", label: "Auto (from config)",
               note: "Uses ~/.config/freefall/config.toml or the brain's built-in default."),
        Option(id: "gemini-decision:gemini-decision-2", label: "Gemini Decision 2 (Recommended)",
               note: "~360 ms, $0.10/1M in (0 output) — best step-done verification & risk calibration."),
        Option(id: "gemini-decision:gemini-decision-1", label: "Gemini Decision 1",
               note: "Previous-generation Gemini decision model."),
        Option(id: "local", label: "Local (offline)",
               note: "0 ms rule-based checker only; no visual step-done verification."),
        Option(id: "openai:gpt-6-luna", label: "OpenAI (gpt-6-luna)",
               note: "Uses OPENAI_API_KEY."),
    ]

    public static let geminiModels: [Option] = [
        Option(id: "gemini-3.5-flash", label: "Gemini 3.5 Flash (Fastest ~1.2 s — Recommended)"),
        Option(id: "gemini-3.8-flash", label: "Gemini 3.8 Flash (Smarter & fast ~2.3 s)"),
        Option(id: "gemini-4-helium", label: "Gemini 4 Helium (Next-gen Flash ~2.8 s)"),
        Option(id: "gemini-4-neon", label: "Gemini 4 Neon (Deep reasoning ~3.6 s)"),
        Option(id: "gemini-3.5-flash-lite", label: "Gemini 3.5 Flash-Lite (Ultra cheap)"),
    ]

    public static let antigravityModels: [Option] = [
        Option(id: "claude-sonnet-5-5", label: "Claude Sonnet 5.5 (Fastest — ~2.3 s)"),
        Option(id: "gemini-helium", label: "Gemini Helium (Fast balanced — ~3.8 s)"),
        Option(id: "gemini-4-neon", label: "Gemini 4 Neon (Flagship — ~3.9 s)"),
        Option(id: "gemini-4-hydrogen", label: "Gemini 4 Hydrogen (All plans)"),
        Option(id: "gemini-4-carbon", label: "Gemini 4 Carbon (Deepest reasoning)"),
        Option(id: "claude-opus-5-5", label: "Claude Opus 5.5 (Strongest Claude)"),
        Option(id: "default", label: "Antigravity CLI default"),
    ]

    public static let grounders: [Option] = [
        Option(id: "", label: "Auto (from config)",
               note: "Uses ~/.config/freefall/config.toml or the brain's default grounder."),
        Option(id: "gemini-computer-use:gemini-4-hydrogen", label: "Gemini 4 Hydrogen CU (Strongest fast)",
               note: "Gemini 4 computer-use model — much higher visual click precision (~$1.50/$7.50)."),
        Option(id: "gemini-computer-use:gemini-3.5-flash-lite", label: "Gemini 3.5 Flash-Lite CU (Cheapest)",
               note: "Fast, ultra-low-cost visual click grounder when Accessibility tree misses a target."),
        Option(id: "gemini:gemini-3.5-flash-lite", label: "Gemini 3.5 Flash-Lite",
               note: "General Gemini vision click grounder."),
        Option(id: "gemini-computer-use:gemini-4-neon", label: "Gemini 4 Neon CU",
               note: "Frontier Gemini 4 vision grounder (slower, $3/$15)."),
        Option(id: axOnlyGrounderID, label: "Accessibility tree only (no vision)",
               note: "0 ms, no grounding API calls; falls back only to macOS Accessibility elements."),
    ]

    /// Safe single-token model spec check: no leading dash (prevents flag injection),
    /// no whitespace or control characters.
    public static func isSafeSpec(_ spec: String) -> Bool {
        let s = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.hasPrefix("-") else { return false }
        return s.unicodeScalars.allSatisfy { !CharacterSet.whitespacesAndNewlines.contains($0) && $0.value >= 0x20 }
    }

    public static func normalizedPlannerThinking(_ value: String?) -> String {
        let v = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return plannerThinkingLevels.contains(where: { $0.id == v }) ? v : "auto"
    }

    public static func normalizedLiveThinking(_ value: String?) -> String {
        let v = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return liveThinkingLevels.contains(where: { $0.id == v }) ? v : "minimal"
    }

    /// Keychain account needed for a provider/decider/live/grounder spec, or nil if local/no key.
    public static func keyAccount(forSpec spec: String) -> String? {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != axOnlyGrounderID else { return nil }
        let vendor = trimmed.split(separator: ":", maxSplits: 1).first.map { $0.lowercased() } ?? ""
        switch vendor {
        case "gemini", "google", "gemini-live", "gemini-duplex", "gemini-decision", "gemini-computer-use":
            return "GEMINI_API_KEY"
        case "openai", "openai-realtime", "realtime", "openai-decisions", "decisions", "openai-responses":
            return "OPENAI_API_KEY"
        case "openrouter":
            return "OPENROUTER_API_KEY"
        case "anthropic", "claude":
            return "ANTHROPIC_API_KEY"
        case "deepseek":
            return "DEEPSEEK_API_KEY"
        default:
            return nil
        }
    }

    /// Validated `freefall serve` flags for the active model pipeline & thinking settings.
    public static func serveArguments(
        decider: String,
        liveProvider: String,
        liveThinking: String,
        grounder: String,
        plannerThinking: String,
        useChatGPTPlan: Bool
    ) -> [String] {
        var out: [String] = []
        let cleanDecider = decider.trimmingCharacters(in: .whitespacesAndNewlines)
        if isSafeSpec(cleanDecider) {
            out += ["--decider", cleanDecider]
        }
        let cleanLive = liveProvider.trimmingCharacters(in: .whitespacesAndNewlines)
        if isSafeSpec(cleanLive),
           let vendor = cleanLive.split(separator: ":").first.map({ $0.lowercased() }),
           LiveProviders.appVendors.contains(vendor) {
            out += ["--live-provider", cleanLive]
        }
        let cleanLiveThinking = liveThinking.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if liveThinkingLevels.contains(where: { $0.id == cleanLiveThinking }) {
            out += ["--live-thinking", cleanLiveThinking]
        }
        let cleanGrounder = grounder.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanGrounder == axOnlyGrounderID {
            out += ["--grounder", ""]
        } else if isSafeSpec(cleanGrounder) {
            out += ["--grounder", cleanGrounder]
        }
        if !useChatGPTPlan {
            let cleanThinking = plannerThinking.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if cleanThinking != "auto", plannerThinkingLevels.contains(where: { $0.id == cleanThinking }) {
                out += ["--thinking-level", cleanThinking]
            }
        }
        return out
    }
}
