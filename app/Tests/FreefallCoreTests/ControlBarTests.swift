import CoreGraphics
import Foundation
import Testing
@testable import FreefallCore

@Suite struct ControlBarTests {
    @Test func displayStatePrioritizesTypingThenWorkingThenListeningThenIdle() {
        #expect(ControlBar.state(typing: false, live: false, listening: false, activeText: nil) == .idle)
        #expect(ControlBar.state(typing: false, live: true, listening: false, activeText: nil) == .listening("Listening…"))
        #expect(ControlBar.state(typing: false, live: true, listening: false, activeText: "gemini-4-live · 1 fps")
            == .listening("gemini-4-live · 1 fps"))
        #expect(ControlBar.state(typing: false, live: true, listening: false, activeText: nil, runningTask: "Opening Safari")
            == .working("Opening Safari"))
        #expect(ControlBar.state(typing: true, live: true, listening: true, activeText: "x", runningTask: "Opening Safari")
            == .typing)
    }

    @Test func defaultOriginCentersNearTopAndClampsSavedPositionToVisibleFrame() {
        let visible = CGRect(x: 0, y: 40, width: 1728, height: 1050)
        let size = CGSize(width: 320, height: 46)
        let def = ControlBar.origin(size: size, saved: nil, visibleFrame: visible, gap: 14)
        #expect(def == CGPoint(x: 704, y: 1030))

        // A saved dragged position inside visibleFrame stays as-is.
        let inside = CGPoint(x: 120, y: 200)
        #expect(ControlBar.origin(size: size, saved: inside, visibleFrame: visible, gap: 14) == inside)

        // A saved position off-screen (monitor unplugged) is clamped back inside visibleFrame.
        let offscreen = CGPoint(x: 2400, y: -50)
        let clamped = ControlBar.origin(size: size, saved: offscreen, visibleFrame: visible, gap: 14)
        #expect(clamped == CGPoint(x: 1728 - 320, y: 40))
    }

    @Test func quartzRectFlipsAppKitYCoordinateForOwnWindowsHitProtection() {
        let q = ControlBar.quartzRect(nsFrame: CGRect(x: 704, y: 1030, width: 320, height: 46), primaryScreenHeight: 1117)
        #expect(q == CGRect(x: 704, y: 41, width: 320, height: 46))
    }

    @Test func replyCardShowsStreamingTextOrAnswerSmoothly() {
        #expect(ControlBar.replyCard(streamingReply: nil, streamingFinal: true, userTranscript: nil,
                                     answer: nil, isProblem: false) == nil)

        let streaming = ControlBar.replyCard(streamingReply: "  Đã mở Safari và đang tìm…  ", streamingFinal: false,
                                             userTranscript: "Mở Safari tìm thời tiết", answer: nil, isProblem: false)
        #expect(streaming == ControlBar.ReplyCard(heard: "Mở Safari tìm thời tiết",
                                                  text: "Đã mở Safari và đang tìm…",
                                                  streaming: true, isProblem: false))

        let problem = ControlBar.replyCard(streamingReply: nil, streamingFinal: true, userTranscript: nil,
                                           answer: "Model key missing", isProblem: true)
        #expect(problem == ControlBar.ReplyCard(heard: nil, text: "Model key missing",
                                                streaming: false, isProblem: true))
    }

    @Test func compactLayoutStaysUnderHalfOfLegacyPillFootprint() {
        #expect(ControlBar.Layout.pillSize == CGSize(width: 208, height: 34))
        #expect(ControlBar.Layout.typingPillSize == CGSize(width: 264, height: 34))
        #expect(ControlBar.Layout.replyWidth == 264)
        #expect(ControlBar.Layout.pillSize.width * ControlBar.Layout.pillSize.height < 7500)
    }

    @Test func micButtonRoutesDirectVoiceOrLiveCleanly() {
        #expect(ControlBar.micAction(mode: .directVoice, live: false, listening: false) == .startDirectVoice)
        #expect(ControlBar.micAction(mode: .directVoice, live: false, listening: true) == .stopDirectVoice)
        #expect(ControlBar.micAction(mode: .directVoice, live: true, listening: false) == .stopLive)

        #expect(ControlBar.micAction(mode: .live, live: false, listening: false) == .startLive)
        #expect(ControlBar.micAction(mode: .live, live: true, listening: false) == .stopLive)
        #expect(ControlBar.micAction(mode: .live, live: false, listening: true) == .stopDirectVoice)
    }

    @Test func handsFreeVADOpensOnSpeechAndAutoEndsAfterSilenceThenStaysReady() {
        var vad = ControlBar.HandsFreeVAD()
        // Ambient room noise stays silent
        #expect(vad.update(level: 0.08, now: 0.00) == .none)
        #expect(vad.update(level: 0.10, now: 0.04) == .none)
        #expect(!vad.speaking)

        // A brief 80ms tap/click does NOT open an utterance
        #expect(vad.update(level: 0.42, now: 0.08) == .none)
        #expect(vad.update(level: 0.44, now: 0.12) == .none)
        #expect(vad.update(level: 0.08, now: 0.16) == .none)
        #expect(!vad.speaking)

        // Four consecutive voiced chunks (~160ms) start speech
        #expect(vad.update(level: 0.42, now: 0.20) == .none)
        #expect(vad.update(level: 0.44, now: 0.24) == .none)
        #expect(vad.update(level: 0.45, now: 0.28) == .none)
        #expect(vad.update(level: 0.46, now: 0.32) == .speechStarted)
        #expect(vad.speaking)

        // Brief pause (< 0.48s) does NOT cut off the sentence
        #expect(vad.update(level: 0.05, now: 0.48) == .none)
        #expect(vad.update(level: 0.38, now: 0.52) == .none)
        #expect(vad.speaking)

        // ~0.48s+ of silence automatically ends and sends, resetting for next sentence
        #expect(vad.update(level: 0.05, now: 0.80) == .none)
        #expect(vad.update(level: 0.05, now: 1.05) == .speechEnded)
        #expect(!vad.speaking)

        // Keep-live: immediately ready for a second spoken command
        #expect(vad.update(level: 0.45, now: 2.00) == .none)
        #expect(vad.update(level: 0.46, now: 2.04) == .none)
        #expect(vad.update(level: 0.47, now: 2.08) == .none)
        #expect(vad.update(level: 0.48, now: 2.12) == .speechStarted)
        #expect(vad.speaking)
    }
}
