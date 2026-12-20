import FreefallCore
import Testing

@Suite("Model pipeline & thinking settings")
struct ModelPipelineTests {
    @Test func serveArgumentsEmitValidatedPipelineAndThinkingFlags() {
        let args = ModelPipeline.serveArguments(
            decider: "gemini-decision:gemini-decision-2",
            liveProvider: "gemini-live:gemini-4-live",
            liveThinking: "low",
            grounder: "gemini-computer-use:gemini-3.5-flash-lite",
            plannerThinking: "medium",
            useChatGPTPlan: false
        )
        #expect(args == [
            "--decider", "gemini-decision:gemini-decision-2",
            "--live-provider", "gemini-live:gemini-4-live",
            "--live-thinking", "low",
            "--grounder", "gemini-computer-use:gemini-3.5-flash-lite",
            "--thinking-level", "medium",
        ])
    }

    @Test func chatGPTPlanOmitsThinkingLevelInFavorOfCodexEffort() {
        let args = ModelPipeline.serveArguments(
            decider: "gemini-decision:gemini-decision-2",
            liveProvider: "gemini-live:gemini-4-live",
            liveThinking: "minimal",
            grounder: "",
            plannerThinking: "high",
            useChatGPTPlan: true
        )
        #expect(!args.contains("--thinking-level"))
        #expect(args.contains("--decider"))
        #expect(args.contains("gemini-decision:gemini-decision-2"))
        #expect(args.contains("--live-thinking"))
        #expect(args.contains("minimal"))
    }

    @Test func noneGrounderEmitsEmptyGrounderFlagForAXOnly() {
        let args = ModelPipeline.serveArguments(
            decider: "",
            liveProvider: "",
            liveThinking: "",
            grounder: ModelPipeline.axOnlyGrounderID,
            plannerThinking: "auto",
            useChatGPTPlan: false
        )
        #expect(args == ["--grounder", ""])
    }

    @Test func rejectsUnsafeFlagInjectionInSpecs() {
        let args = ModelPipeline.serveArguments(
            decider: "--evil",
            liveProvider: "gemini-live:gemini-4-live --bad",
            liveThinking: "ultra",
            grounder: "foo\nbar",
            plannerThinking: "turbo",
            useChatGPTPlan: false
        )
        #expect(args.isEmpty)
    }

    @Test func brainKeyAccountsIncludesGeminiKeyForDecisionAndGrounder() {
        let accounts = BrainLaunch.brainKeyAccounts(
            provider: ChatGPTPlan.providerName,
            liveProvider: "openai-realtime:gpt-realtime-2.1-mini",
            decider: "gemini-decision:gemini-decision-2",
            grounder: ""
        )
        #expect(accounts.contains("GEMINI_API_KEY"))
        #expect(accounts.contains("OPENAI_API_KEY"))

        let grounderOnly = BrainLaunch.brainKeyAccounts(
            provider: ChatGPTPlan.providerName,
            liveProvider: "openai-realtime:gpt-realtime-2.1-mini",
            decider: "local",
            grounder: "gemini-computer-use:gemini-3.5-flash-lite"
        )
        #expect(grounderOnly.contains("GEMINI_API_KEY"))
    }
}
