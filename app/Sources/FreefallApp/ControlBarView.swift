import AppKit
import Combine
import FreefallClient
import FreefallCore
import SwiftUI

/// Non-activating borderless floating HUD panel for the "Control computer" pill
/// and its docked response pop-up card. Allows key status only when needed
/// (typing into the inline command field or pressing Esc).
final class ControlBarPanel: NSPanel {
    var allowsKeyFocus = false

    init(rect: NSRect) {
        super.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false  // SwiftUI renders the exact capsule/card shadow cleanly
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .none
    }

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if Self.isInjected(event) { return }
        super.sendEvent(event)
    }

    private static func isInjected(_ event: NSEvent) -> Bool {
        guard let cg = event.cgEvent else { return false }
        return InjectedInput.isOurs(cg)
    }
}

/// Dark frosted-glass macOS vibrancy backdrop matching the reference capsule.
struct DarkHUDGlass<S: InsettableShape>: View {
    let shape: S
    var prominent = false

    var body: some View {
        let solid = Theme.Accessibility.reduceTransparency || Theme.Accessibility.increaseContrast
            || ProcessInfo.processInfo.environment["FREEFALL_SOLID"] == "1"
        ZStack {
            if solid {
                shape.fill(Color(nsColor: NSColor(srgbRed: 0.14, green: 0.15, blue: 0.18, alpha: 0.98)))
            } else {
                VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow)
                    .clipShape(shape)
                shape.fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(prominent ? 0.22 : 0.16),
                            Color(nsColor: NSColor(srgbRed: 0.15, green: 0.16, blue: 0.19, alpha: 0.58)),
                            Color.black.opacity(0.46),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
        }
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(0.42), Color.white.opacity(0.12)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.75
            )
        )
        .shadow(color: .black.opacity(0.28), radius: 7, y: 3)
        .shadow(color: .black.opacity(0.16), radius: 1.5, y: 1)
    }
}

private struct VisualEffectBlur: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blendingMode
        v.state = .active
        v.appearance = NSAppearance(named: .vibrantDark)
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) {
        v.material = material
        v.blendingMode = blendingMode
        v.state = .active
    }
}

/// A closure-only Binding to the window controller does not invalidate SwiftUI.
@MainActor
final class ControlBarEditor: ObservableObject {
    @Published var typing = false {
        didSet { if typing != oldValue { onChange?() } }
    }
    var onChange: (() -> Void)?
}

/// The floating "Control computer  🎤" pill view.
struct ControlBarPillView: View {
    @ObservedObject var state: AppState
    @ObservedObject var buddy: BuddyModel
    @ObservedObject var editor: ControlBarEditor
    private var typing: Bool { editor.typing }
    @State private var hovering = false
    var focusPill: () -> Void
    var resignPill: () -> Void
    var openFullPanel: () -> Void
    var openSettings: () -> Void

    @State private var text = ""
    @FocusState private var fieldFocused: Bool

    private var activeTaskTitle: String? {
        if let step = state.current?.steps.last(where: { $0.status == .active || $0.status == .waiting }) {
            return step.text
        }
        if let cur = state.current, cur.state == "active" {
            let completed = cur.steps.filter { $0.status == .done }.count
            return completed == 0 ? cur.title : "\(completed) done · \(cur.title)"
        }
        if buddy.state == .thinking {
            return "Thinking…"
        }
        if buddy.state == .working || buddy.state == .waiting || buddy.state == .paused {
            return buddy.labelText.isEmpty ? buddy.state.word : buddy.labelText
        }
        return nil
    }

    private var barState: ControlBar.State {
        ControlBar.state(
            typing: typing,
            live: state.live || state.handsFreeVoice,
            listening: state.listening,
            activeText: state.handsFreeVoice
                ? (state.status != .connected ? "Starting" : (state.handsFreeSpeaking ? "Speaking…" : "Listening…"))
                : state.liveDetail,
            runningTask: activeTaskTitle
        )
    }

    var body: some View {
        HStack(spacing: 6) {
            leftContent
            Spacer(minLength: 4)
            rightControls
        }
        .padding(.leading, 13)
        .padding(.trailing, 6)
        .frame(
            width: typing ? ControlBar.Layout.typingPillSize.width : ControlBar.Layout.pillSize.width,
            height: ControlBar.Layout.pillSize.height
        )
        .background(DarkHUDGlass(shape: Capsule(), prominent: true))
        .contentShape(Capsule())
        .contextMenu {
            Menu("Mode: \(state.mode.title)") {
                ForEach(InputMode.allCases, id: \.self) { m in
                    let disabled = m == .drive && !state.driveConsent
                    Button {
                        if !disabled { state.mode = m }
                    } label: {
                        if state.mode == m {
                            Label(m.title, systemImage: "checkmark")
                        } else {
                            Text(m.title)
                        }
                    }
                    .disabled(disabled)
                }
            }
            Menu("Mic button: \(state.controlBarMicMode.title)") {
                ForEach(ControlBar.MicMode.allCases, id: \.self) { m in
                    Button {
                        if m == .directVoice && state.live { state.setLive(false) }
                        if m == .live && state.handsFreeVoice { state.setHandsFreeVoice(false) }
                        state.controlBarMicMode = m
                    } label: {
                        if state.controlBarMicMode == m {
                            Label(m.title, systemImage: "checkmark")
                        } else {
                            Text(m.title)
                        }
                    }
                }
            }
            Button(state.live ? "Turn Off Live Voice" : "Turn On Live Voice") {
                state.setLive(!state.live)
            }
            Divider()
            Button("Open Full Command Box…", action: openFullPanel)
            Button("Settings…", action: openSettings)
            Divider()
            Button("Hide Floating Bar") { state.showControlBar = false }
        }
        .onHover { hovering = $0 }
        .onExitCommand { if typing { cancelTyping() } }
        .padding(.horizontal, ControlBar.Layout.shadowPadX)
        .padding(.vertical, ControlBar.Layout.shadowPadY)
    }

    @ViewBuilder
    private var leftContent: some View {
        switch barState {
        case .typing:
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.72))
                TextField(state.waitingForReply ? "Reply…" : "Talk or type…", text: $text)
                    .accessibilityLabel("Instructions")
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.white)
                    .focused($fieldFocused)
                    .onSubmit { submit() }
            }
        case .working(let step):
            Button { beginTyping() } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(P.canopy)
                        .frame(width: 6, height: 6)
                    Text(step)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.96))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        case .listening(let detail):
            Button { beginTyping() } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(P.landed)
                        .frame(width: 6, height: 6)
                    Text(detail == "Starting" ? "Starting…" : (detail == "Speaking…" ? "Speaking…" : "Listening…"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.96))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        case .idle:
            Button { beginTyping() } label: {
                Text(state.waitingForReply ? "Reply needed" : "Control computer")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.95))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Click to type a command, or drag the bar anywhere")
        }
    }

    @ViewBuilder
    private var rightControls: some View {
        let controls = ControlBar.Controls(
            typing: typing, taskActive: activeTaskTitle != nil,
            microphoneActive: state.live || state.handsFreeVoice || state.listening, hovering: hovering
        )
        HStack(spacing: 4) {
            if typing && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(state.current == nil ? Color.white : Color.gray)
                }
                .buttonStyle(.plain)
                .disabled(state.current != nil)
                .accessibilityLabel("Send instructions")
                .help(state.current == nil ? "Send instructions" : "Stop the current task or wait to send")
            }
            if controls.showCancelDraft {
                Button { cancelTyping() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.white.opacity(0.55))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel typing")
            }
            if controls.showStop {
                Button { state.stop() } label: {
                    ZStack {
                        Circle().fill(Color.white.opacity(0.14))
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(P.cutaway)
                            .frame(width: 6.5, height: 6.5)
                    }
                    .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(typing ? "Stop task and keep draft" : "Stop (Esc twice)")
                .accessibilityLabel("Stop task")
            }

            micButton
        }
    }

    private var micButton: some View {
        let active = state.live || state.handsFreeVoice || state.listening
        let keepLive = state.live || state.handsFreeVoice
        let level = CGFloat(min(1, max(0, buddy.micLevel)))
        let action = ControlBar.micAction(
            mode: state.controlBarMicMode,
            live: state.live,
            listening: state.handsFreeVoice || state.listening
        )
        let helpText: String = {
            switch action {
            case .startDirectVoice: return "Click to turn ON keep-live voice (auto-sends straight to Planner)"
            case .stopDirectVoice: return state.handsFreeVoice ? "Keep-live voice is ON (click to turn off)" : "Listening — click to stop and send"
            case .startLive: return "Click for hands-free Live voice"
            case .stopLive: return "Live voice is ON (click to turn off)"
            }
        }()
        return Button {
            switch action {
            case .startDirectVoice: state.setHandsFreeVoice(true)
            case .stopDirectVoice:
                if state.handsFreeVoice {
                    state.setHandsFreeVoice(false)
                } else {
                    state.stopListening()
                }
            case .startLive: state.setLive(true)
            case .stopLive: state.setLive(false)
            }
        } label: {
            ZStack {
                if active {
                    Circle()
                        .fill((keepLive ? P.landed : P.canopy).opacity(0.24 + 0.28 * Double(level)))
                        .frame(width: 22 + 4 * level, height: 22 + 4 * level)
                }
                Circle()
                    .fill(active ? (keepLive ? P.landed : P.canopy) : Color.white.opacity(0.09))
                    .frame(width: 22, height: 22)
                Image(systemName: active ? "mic.fill" : "mic")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.96))
            }
            .frame(width: 24, height: 24)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(helpText)
    }

    private func beginTyping() {
        editor.typing = true
        focusPill()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            guard editor.typing else { return }
            fieldFocused = true
        }
    }

    private func cancelTyping() {
        text = ""
        fieldFocused = false
        editor.typing = false
        resignPill()
    }

    private func submit() {
        guard state.ask(text) else { return }
        cancelTyping()
    }
}

/// Rock-steady docked response pop-up card shown directly underneath the
/// "Control computer" pill. Top-left anchored so streaming tokens never bounce.
struct ControlBarReplyPopupView: View {
    let card: ControlBar.ReplyCard
    var onCopy: () -> Void
    var onDismiss: () -> Void
    var onReply: (() -> Void)?
    var onHoverChanged: (Bool) -> Void

    @State private var copied = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Circle()
                    .fill(card.isProblem ? P.cutaway : (card.streaming ? P.sky : P.landed))
                    .frame(width: 5.5, height: 5.5)
                Text(card.isProblem ? "What happened" : (onReply != nil ? "Your turn" : (card.streaming ? "Responding…" : "Freefall")))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.66))
                Spacer()
                if let onReply {
                    Button("Reply", action: onReply)
                        .font(.system(size: 11, weight: .semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.white)
                }
                Button {
                    onCopy()
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.76))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.white.opacity(0.10)))
                }
                .buttonStyle(.plain)
                .help(copied ? "Copied" : "Copy")
                .accessibilityLabel("Copy reply")

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.65))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.white.opacity(0.10)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss reply")
            }

            if let heard = card.heard, heard != card.text {
                Text("“\(heard)”")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.54))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(card.text)
                            .font(.system(size: 12, weight: .regular))
                            .lineSpacing(2)
                            .foregroundStyle(Color.white.opacity(0.95))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        Color.clear.frame(height: 1).id("reply-bottom")
                    }
                }
                .frame(minHeight: 18, maxHeight: 136, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: card.text) { _, _ in
                    if card.streaming {
                        proxy.scrollTo("reply-bottom", anchor: .bottom)
                    }
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(width: ControlBar.Layout.replyWidth, alignment: .topLeading)
        .background(DarkHUDGlass(shape: shape, prominent: false))
        .onHover { onHoverChanged($0) }
        .padding(.horizontal, ControlBar.Layout.shadowPadX)
        .padding(.vertical, ControlBar.Layout.shadowPadY)
    }
}

/// Manages the floating pill window and its top-pinned response pop-up window.
@MainActor
final class ControlBarController {
    private let state: AppState
    private let openFullPanel: () -> Void
    private let openSettings: () -> Void

    private var pillPanel: ControlBarPanel?
    private var replyPanel: ControlBarPanel?
    private var replyHost: NSHostingView<ControlBarReplyPopupView>?
    private var cancellables: Set<AnyCancellable> = []
    private var windowObservers: [NSObjectProtocol] = []
    private let editor = ControlBarEditor()
    private var typing: Bool { editor.typing }
    private var hoveringReply = false
    private var autoDismissWork: DispatchWorkItem?

    private static let pillOuterSize = CGSize(
        width: ControlBar.Layout.pillSize.width + ControlBar.Layout.shadowPadX * 2,
        height: ControlBar.Layout.pillSize.height + ControlBar.Layout.shadowPadY * 2
    )
    private static let typingOuterSize = CGSize(
        width: ControlBar.Layout.typingPillSize.width + ControlBar.Layout.shadowPadX * 2,
        height: ControlBar.Layout.typingPillSize.height + ControlBar.Layout.shadowPadY * 2
    )

    init(state: AppState, openFullPanel: @escaping () -> Void, openSettings: @escaping () -> Void) {
        self.state = state
        self.openFullPanel = openFullPanel
        self.openSettings = openSettings
        observe()
        syncVisibility()
    }

    private func observe() {
        state.$showControlBar
            .combineLatest(state.$onboarded, state.$letModelSeeFreefall)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _ in self?.syncVisibility() }
            .store(in: &cancellables)

        state.$streamingReply
            .combineLatest(state.$streamingFinal, state.$userTranscript, state.$answer)
            .combineLatest(state.$answerIsProblem, state.$waitingForReply)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _ in self?.syncReplyPopup() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.clampToScreen() }
            .store(in: &cancellables)
    }

    private var shouldShow: Bool {
        state.showControlBar && state.onboarded && !state.quietSessions
    }

    func syncVisibility() {
        state.overlay.model.suppressBubble = shouldShow
        let sharing: NSWindow.SharingType = state.letModelSeeFreefall ? .readOnly : .none
        pillPanel?.sharingType = sharing
        replyPanel?.sharingType = sharing

        if shouldShow {
            ensurePillPanel()
            pillPanel?.sharingType = sharing
            pillPanel?.orderFrontRegardless()
            syncReplyPopup()
            publishOwnWindowRects()
        } else {
            editor.typing = false
            pillPanel?.allowsKeyFocus = false
            pillPanel?.orderOut(nil)
            replyPanel?.orderOut(nil)
            OwnWindows.setTakingClicks([], source: "controlBar")
        }
    }

    private func ensurePillPanel() {
        guard pillPanel == nil else { return }
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = Self.pillOuterSize
        let origin = ControlBar.origin(size: size, saved: state.savedControlBarOrigin, visibleFrame: visible, gap: 4)
        let panel = ControlBarPanel(rect: CGRect(origin: origin, size: size))
        panel.isMovableByWindowBackground = true
        panel.setAccessibilityLabel("Freefall Control computer bar")

        editor.onChange = { [weak self] in self?.refreshPillWidth() }
        let root = ControlBarPillView(
            state: state,
            buddy: state.overlay.model,
            editor: editor,
            focusPill: { [weak panel] in
                panel?.allowsKeyFocus = true
                NSApp.activate(ignoringOtherApps: true)
                panel?.makeKeyAndOrderFront(nil)
            },
            resignPill: { [weak panel] in
                panel?.allowsKeyFocus = false
                panel?.resignKey()
            },
            openFullPanel: openFullPanel,
            openSettings: openSettings
        )
        panel.contentView = NSHostingView(rootView: root)
        pillPanel = panel

        let moveObs = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: panel, queue: .main
        ) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                guard let self, let panel else { return }
                if !self.typing {
                    self.state.savedControlBarOrigin = panel.frame.origin
                }
                self.positionReplyBelowPill()
                self.publishOwnWindowRects()
            }
        }
        windowObservers.append(moveObs)
    }

    private func refreshPillWidth() {
        guard let panel = pillPanel else { return }
        let target = typing ? Self.typingOuterSize : Self.pillOuterSize
        let midX = panel.frame.midX
        let topY = panel.frame.maxY
        var next = CGRect(x: (midX - target.width / 2).rounded(), y: topY - target.height,
                          width: target.width, height: target.height)
        if let screen = panel.screen ?? NSScreen.main {
            next = CommandBox.clamped(next, to: screen.visibleFrame)
        }
        panel.isMovableByWindowBackground = !typing
        panel.setFrame(next, display: true, animate: false)
        positionReplyBelowPill()
        publishOwnWindowRects()
    }

    private func clampToScreen() {
        guard let panel = pillPanel, let screen = panel.screen ?? NSScreen.main else { return }
        let clamped = CommandBox.clamped(panel.frame, to: screen.visibleFrame)
        if clamped != panel.frame {
            panel.setFrame(clamped, display: true)
        }
        positionReplyBelowPill()
        publishOwnWindowRects()
    }

    private func syncReplyPopup() {
        autoDismissWork?.cancel()
        autoDismissWork = nil

        guard shouldShow,
              let card = ControlBar.replyCard(
                  streamingReply: state.streamingReply,
                  streamingFinal: state.streamingFinal,
                  userTranscript: state.userTranscript,
                  answer: state.answer,
                  isProblem: state.answerIsProblem
              )
        else {
            replyPanel?.orderOut(nil)
            publishOwnWindowRects()
            return
        }

        let view = ControlBarReplyPopupView(
            card: card,
            onCopy: { [weak self] in
                guard let self else { return }
                _ = self.state.pasteboard.write(card.text)
            },
            onDismiss: { [weak self] in
                self?.state.dismissFloatingReply()
            },
            onReply: state.waitingForReply ? { [weak self] in self?.openFullPanel() } : nil,
            onHoverChanged: { [weak self] inside in
                self?.hoveringReply = inside
                if !inside { self?.scheduleAutoDismissIfNeeded() } else { self?.autoDismissWork?.cancel() }
            }
        )

        if let panel = replyPanel, let host = replyHost {
            host.rootView = view
            host.layoutSubtreeIfNeeded()
            let fitting = host.fittingSize
            resizeReplyKeepingTopPinned(panel: panel, size: fitting)
            panel.sharingType = state.letModelSeeFreefall ? .readOnly : .none
            if !panel.isVisible { panel.orderFrontRegardless() }
        } else {
            let host = NSHostingView(rootView: view)
            host.layoutSubtreeIfNeeded()
            let fitting = host.fittingSize
            let panel = ControlBarPanel(rect: CGRect(origin: .zero, size: fitting))
            panel.sharingType = state.letModelSeeFreefall ? .readOnly : .none
            panel.contentView = host
            replyHost = host
            replyPanel = panel
            resizeReplyKeepingTopPinned(panel: panel, size: fitting)
            panel.orderFrontRegardless()
        }
        scheduleAutoDismissIfNeeded()
        publishOwnWindowRects()
    }

    private func scheduleAutoDismissIfNeeded() {
        autoDismissWork?.cancel()
        // Auto-dismiss finished Live streaming replies after 8 s (unless hovered);
        // explicit errors stay until dismissed.
        guard !state.waitingForReply, state.streamingReply != nil, state.streamingFinal, !state.answerIsProblem, !hoveringReply else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.hoveringReply, self.state.streamingFinal else { return }
                self.state.clearLiveTranscriptOnly()
            }
        }
        autoDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: work)
    }

    private func positionReplyBelowPill() {
        guard let reply = replyPanel, reply.isVisible, let host = replyHost else { return }
        host.layoutSubtreeIfNeeded()
        resizeReplyKeepingTopPinned(panel: reply, size: host.fittingSize)
    }

    /// Keep the top edge of the pop-up card strictly pinned 2 pt below the pill
    /// so multi-line streaming text grows smoothly downward with zero jump.
    private func resizeReplyKeepingTopPinned(panel: NSPanel, size: CGSize) {
        guard let pill = pillPanel else { return }
        let w = max(size.width, ControlBar.Layout.replyWidth + ControlBar.Layout.shadowPadX * 2)
        let h = max(size.height, 46)
        let overlap = ControlBar.Layout.shadowPadY * 2 - 4
        let topY = pill.frame.minY + overlap
        var rect = CGRect(x: (pill.frame.midX - w / 2).rounded(), y: (topY - h).rounded(), width: w, height: h)
        if let screen = pill.screen ?? NSScreen.main {
            let v = screen.visibleFrame
            rect.origin.x = min(max(rect.origin.x, v.minX), v.maxX - rect.width)
            if rect.minY < v.minY {
                // Pill dragged near the bottom of the screen: flip pop-up cleanly above the pill.
                rect.origin.y = min(pill.frame.maxY - overlap, v.maxY - rect.height)
            }
        }
        if panel.frame != rect {
            panel.setFrame(rect, display: true, animate: false)
        }
    }

    private func publishOwnWindowRects() {
        guard shouldShow else {
            OwnWindows.setTakingClicks([], source: "controlBar")
            return
        }
        let primaryH = NSScreen.screens.first?.frame.height ?? 1080
        let insetX = max(2, ControlBar.Layout.shadowPadX - 2)
        let insetY = max(2, ControlBar.Layout.shadowPadY - 2)
        var rects: [CGRect] = []
        if let pill = pillPanel, pill.isVisible {
            rects.append(ControlBar.quartzRect(nsFrame: pill.frame.insetBy(dx: insetX, dy: insetY), primaryScreenHeight: primaryH))
        }
        if let reply = replyPanel, reply.isVisible {
            rects.append(ControlBar.quartzRect(nsFrame: reply.frame.insetBy(dx: insetX, dy: insetY), primaryScreenHeight: primaryH))
        }
        OwnWindows.setTakingClicks(rects, source: "controlBar")
    }
}
