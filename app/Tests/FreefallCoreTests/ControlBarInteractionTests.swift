import Testing
@testable import FreefallCore

@Suite struct ControlBarInteractionTests {
    @Test func typingNeverReplacesStop() {
        let controls = ControlBar.Controls(typing: true, taskActive: true, microphoneActive: true, hovering: true)
        #expect(controls.showCancelDraft)
        #expect(controls.showStop)
        #expect(!controls.showHide)
    }

    @Test func onlyIdleHoverCanHideTheBar() {
        for typing in [true, false] {
            for running in [true, false] {
                for mic in [true, false] {
                    for hover in [true, false] {
                        let c = ControlBar.Controls(typing: typing, taskActive: running, microphoneActive: mic, hovering: hover)
                        #expect(c.showStop == running)
                        #expect(c.showCancelDraft == typing)
                        #expect(c.showHide == (hover && !typing && !running && !mic))
                    }
                }
            }
        }
    }
}
