import CoreGraphics
import Foundation

/// Pure state and placement rules for the floating "Control computer" HUD pill
/// and its attached, non-jittering streaming response pop-up card.
public enum ControlBar {
    public enum Layout {
        public static let pillSize = CGSize(width: 208, height: 34)
        public static let typingPillSize = CGSize(width: 264, height: 34)
        public static let replyWidth: CGFloat = 264
        public static let shadowPadX: CGFloat = 10
        public static let shadowPadY: CGFloat = 8
    }

    public enum State: Equatable, Sendable {
        case idle
        case typing
        case listening(String)
        case working(String)
    }

    /// What clicking the floating bar's 🎤 button does.
    public enum MicMode: String, CaseIterable, Sendable {
        case directVoice = "direct"
        case live = "live"

        public var title: String {
            switch self {
            case .directVoice: return "Hands-free voice (Planner)"
            case .live: return "Live voice (Gemini Live)"
            }
        }
    }

    public enum MicAction: Equatable, Sendable {
        case startDirectVoice
        case stopDirectVoice
        case startLive
        case stopLive
    }

    public static func micAction(mode: MicMode, live: Bool, listening: Bool) -> MicAction {
        if live { return .stopLive }
        if listening { return .stopDirectVoice }
        return mode == .directVoice ? .startDirectVoice : .startLive
    }

    /// Client-side adaptive VAD for Keep-Live Direct Voice (STT -> Planner).
    /// Click 🎤 once to keep listening continuously; each spoken command auto-sends
    /// after `hangoverSeconds` of silence without needing a second click or Gemini Live.
    public struct HandsFreeVAD: Equatable, Sendable {
        public enum Action: Equatable, Sendable {
            case none
            case speechStarted
            case speechEnded
        }

        public var minSpeechLevel: Double = 0.17     // ~ -41.5 dBFS on AudioLevel 0...1 scale
        public var speechMargin: Double = 0.11       // +5.5 dB above adaptive room noise floor
        public var minSilenceLevel: Double = 0.10    // ~ -45 dBFS hysteresis floor
        public var silenceMargin: Double = 0.06      // +3 dB above noise floor
        public var startChunks: Int = 4              // ~160 ms of sustained voice (ignores clicks/taps)
        public var hangoverSeconds: TimeInterval = 0.48
        public var maxUtteranceSeconds: TimeInterval = 25.0

        public private(set) var speaking = false
        public private(set) var noiseFloor: Double = 0.05
        private var voicedCount = 0
        private var speechStartedAt: TimeInterval?
        private var lastVoicedAt: TimeInterval?

        public init() {}

        public mutating func reset() {
            speaking = false
            voicedCount = 0
            speechStartedAt = nil
            lastVoicedAt = nil
        }

        public mutating func update(level: Double, now: TimeInterval) -> Action {
            let lv = level.isFinite ? min(1, max(0, level)) : 0
            let openThreshold = max(minSpeechLevel, noiseFloor + speechMargin)
            let keepThreshold = max(minSilenceLevel, noiseFloor + silenceMargin)

            if !speaking {
                if lv >= openThreshold {
                    voicedCount += 1
                    if voicedCount >= startChunks {
                        speaking = true
                        voicedCount = 0
                        speechStartedAt = now
                        lastVoicedAt = now
                        return .speechStarted
                    }
                } else {
                    voicedCount = 0
                    noiseFloor = min(0.42, 0.95 * noiseFloor + 0.05 * lv)
                }
                return .none
            }

            if lv >= keepThreshold {
                lastVoicedAt = now
            }
            let silentFor = now - (lastVoicedAt ?? now)
            let spokenFor = now - (speechStartedAt ?? now)
            if silentFor >= hangoverSeconds || spokenFor >= maxUtteranceSeconds {
                reset()
                return .speechEnded
            }
            return .none
        }
    }

    /// Editing changes the label, never the user's ability to stop an active task.
    public struct Controls: Equatable, Sendable {
        public let showStop: Bool
        public let showCancelDraft: Bool
        public let showHide: Bool

        public init(typing: Bool, taskActive: Bool, microphoneActive: Bool, hovering: Bool) {
            showStop = taskActive
            showCancelDraft = typing
            // Do not hide the only visible mic or task indicator on hover.
            showHide = hovering && !typing && !taskActive && !microphoneActive
        }
    }

    public struct ReplyCard: Equatable, Sendable {
        public var heard: String?
        public var text: String
        public var streaming: Bool
        public var isProblem: Bool

        public init(heard: String?, text: String, streaming: Bool, isProblem: Bool) {
            self.heard = heard
            self.text = text
            self.streaming = streaming
            self.isProblem = isProblem
        }
    }

    public static func state(typing: Bool, live: Bool, listening: Bool,
                             activeText: String?, runningTask: String? = nil) -> State {
        if typing { return .typing }
        if let task = runningTask?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty {
            return .working(task)
        }
        if live || listening {
            let detail = activeText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .listening(detail.isEmpty ? "Listening…" : detail)
        }
        return .idle
    }

    /// Top-centre below the menu bar by default, or `saved` clamped inside `visibleFrame`.
    public static func origin(size: CGSize, saved: CGPoint?, visibleFrame v: CGRect, gap: CGFloat = 14) -> CGPoint {
        if let saved {
            return CommandBox.clamped(CGRect(origin: saved, size: size), to: v).origin
        }
        return CommandBox.floatingOrigin(size: size, visibleFrame: v, gap: gap)
    }

    /// AppKit bottom-left window frame -> Quartz top-left global points for `OwnWindows`.
    public static func quartzRect(nsFrame: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(x: nsFrame.origin.x,
               y: primaryScreenHeight - nsFrame.origin.y - nsFrame.height,
               width: nsFrame.width,
               height: nsFrame.height)
    }

    /// Builds the steady pop-up card shown directly under the pill whenever a
    /// streaming reply or final answer/error is active.
    public static func replyCard(streamingReply: String?, streamingFinal: Bool,
                                 userTranscript: String?, answer: String?, isProblem: Bool) -> ReplyCard? {
        let heard = userTranscript?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHeard = (heard?.isEmpty == false) ? heard : nil

        if let s = streamingReply?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return ReplyCard(heard: cleanHeard, text: s, streaming: !streamingFinal, isProblem: false)
        }
        if let a = answer?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
            return ReplyCard(heard: cleanHeard, text: a, streaming: false, isProblem: isProblem)
        }
        if let h = cleanHeard, !streamingFinal {
            return ReplyCard(heard: nil, text: "“\(h)”", streaming: true, isProblem: false)
        }
        return nil
    }
}
