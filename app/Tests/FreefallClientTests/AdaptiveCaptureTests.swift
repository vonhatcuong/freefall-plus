import CoreMedia
import Foundation
import Testing
@testable import FreefallClient
import FreefallCore

@Suite struct AdaptiveCaptureTests {
    @Test func liveSamplingIsSeparateFromTheWireBudget() {
        let options = CaptureOptions()
        #expect(options.maxFPS == 4)
        #expect(options.liveSampleFPS == 10)
        #expect(options.liveBurstFPS == 30)

        let c = ScreenCapturer(options: options, clock: SessionClock()) { _ in }
        let idle = c.configuration(for: c.display, sampleFPS: options.maxFPS)
        let live = c.configuration(for: c.display, sampleFPS: options.liveSampleFPS)
        let burst = c.configuration(for: c.display, sampleFPS: options.liveBurstFPS)
        #expect(abs(idle.minimumFrameInterval.seconds - 0.25) < 0.0001)
        #expect(abs(live.minimumFrameInterval.seconds - 0.1) < 0.0001)
        #expect(abs(burst.minimumFrameInterval.seconds - (1.0 / 30.0)) < 0.0001)
    }

    @Test func localLiveRateMovesThroughIdleAndPostActionBurst() {
        let c = ScreenCapturer(options: CaptureOptions(), clock: SessionClock()) { _ in }
        #expect(c.samplingFPS == 4)
        c.liveSampling = true
        #expect(c.samplingFPS == 10)
        c.liveBurstUntil = c.clock.now() + 1
        #expect(c.samplingFPS == 30)
        c.liveSampling = false
        #expect(c.samplingFPS == 4)
    }

    @Test func throttledChangesAreCombinedForTheNextWireFrame() {
        #expect(ScreenCapturer.unionChanged(nil, [10, 20, 30, 40]) == [10, 20, 30, 40])
        #expect(ScreenCapturer.unionChanged([10, 20, 30, 40], [0, 30, 20, 10]) == [0, 20, 40, 40])
    }
}
