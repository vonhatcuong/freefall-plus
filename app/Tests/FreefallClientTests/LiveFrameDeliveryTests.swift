import FreefallCore
import ScreenCaptureKit
import Testing
@testable import FreefallClient

@Suite struct LiveFrameDeliveryTests {
    @Test func normalCaptureDoesNotThrottleTwice() throws {
        let (capture, box) = try QuietStreamTests().capturer(quiet: 0)
        let pixels = try SecureFieldMaskTests.white()
        capture.lastSent = capture.clock.now()
        capture.process(pixels, status: .complete, displayTime: nil, captured: 0)
        #expect(box.frames.count == 1)
    }

    @Test func lastChangeSurvivesThrottlingAndIsCheckedAgainForPrivacy() throws {
        let (capture, box) = try QuietStreamTests().capturer(quiet: 0)
        let pixels = try SecureFieldMaskTests.white()
        capture.setLiveSampling(true)
        capture.queue.sync {
            capture.lastSent = capture.clock.now()
            capture.process(pixels, status: .complete, displayTime: nil, captured: 0)
            #expect(box.frames.isEmpty)
            capture.lastSent = capture.clock.now() - 0.35
            capture.secureFields = { _ in .hold(.focusedUnknown) }
            capture.process(pixels, status: .idle, displayTime: nil, captured: 0)
            #expect(box.frames.isEmpty)
            capture.secureFields = { _ in .mask([]) }
            capture.process(pixels, status: .idle, displayTime: nil, captured: 0)
            #expect(box.frames.count == 1)
            #expect(box.frames.first?.changedRect == [0, 0, 160, 120])
            capture.process(pixels, status: .idle, displayTime: nil, captured: 0)
            #expect(box.frames.count == 1)
        }
    }
}
