import Foundation
import Testing
@testable import FreefallClient

@Suite struct LocalBargeInTests {
    @Test func requiresTwoStrongChunksAboveSpeakerEnergy() {
        var d = LocalBargeInDetector()
        let first = d.update(micLevel: 0.9, speakerLevel: 0.2, now: 0, speakerActive: true)
        let second = d.update(micLevel: 0.9, speakerLevel: 0.2, now: 0.04, speakerActive: true)
        #expect(!first)
        #expect(second)
    }

    @Test func rejectsSpeakerEchoAndBackgroundNoise() {
        var d = LocalBargeInDetector()
        let echo = d.update(micLevel: 0.8, speakerLevel: 0.7, now: 0, speakerActive: true)
        let noise = d.update(micLevel: 0.55, speakerLevel: 0.1, now: 0.04, speakerActive: true)
        let inactive = d.update(micLevel: 0.9, speakerLevel: 0.2, now: 0.08, speakerActive: false)
        #expect(!echo)
        #expect(!noise)
        #expect(!inactive)
    }

    @Test func cooldownPreventsRepeatedLocalFlushes() {
        var d = LocalBargeInDetector()
        let a = d.update(micLevel: 0.9, speakerLevel: 0.1, now: 0, speakerActive: true)
        let b = d.update(micLevel: 0.9, speakerLevel: 0.1, now: 0.04, speakerActive: true)
        let c = d.update(micLevel: 0.9, speakerLevel: 0.1, now: 0.08, speakerActive: true)
        let e = d.update(micLevel: 0.9, speakerLevel: 0.1, now: 0.12, speakerActive: true)
        let f = d.update(micLevel: 0.9, speakerLevel: 0.1, now: 0.54, speakerActive: true)
        let g = d.update(micLevel: 0.9, speakerLevel: 0.1, now: 0.58, speakerActive: true)
        #expect(!a)
        #expect(b)
        #expect(!c && !e)
        #expect(!f)  // A long gap breaks the pair.
        #expect(g)
    }

    @Test func resetAfterFlushKeepsTheCooldown() {
        var d = LocalBargeInDetector()
        _ = d.update(micLevel: 0.9, speakerLevel: 0.1, now: 0, speakerActive: true)
        let onset = d.update(micLevel: 0.9, speakerLevel: 0.1, now: 0.04, speakerActive: true)
        #expect(onset)
        d.reset(now: 0.04)
        let first = d.update(micLevel: 0.9, speakerLevel: 0.1, now: 0.08, speakerActive: true)
        let second = d.update(micLevel: 0.9, speakerLevel: 0.1, now: 0.12, speakerActive: true)
        #expect(!first && !second)
    }

    @Test func queuedSilenceDoesNotLowerTheEchoGuardBeforePlayback() {
        let p = VoicePlayer()
        p.recordPlayback(now: 10, duration: 0.3, level: 0.8)
        p.recordPlayback(now: 10.01, duration: 0.2, level: 0.1)
        #expect(p.playbackLevel(now: 10.2).level == 0.8)
        #expect(p.playbackLevel(now: 10.4).level == 0.1)
        #expect(p.playbackLevel(now: 10.6).level == 0)
    }

    @Test func delayedVoiceChunkIsSuppressedAfterLocalFlush() {
        let p = VoicePlayer()
        p.mutedUntil = ProcessInfo.processInfo.systemUptime + 1
        p.play(Data(repeating: 0, count: 80))
        #expect(!p.started && p.queuedUntil == -.infinity)
        p.resumeIncoming()
        p.flush()
    }
}
