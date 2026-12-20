import Cocoa
import SwiftUI

enum ProductAppearanceMode: String {
    case system
    case light
    case dark

    static func from(_ value: String?) -> ProductAppearanceMode? {
        guard let value else { return nil }
        return ProductAppearanceMode(rawValue: value) ?? .system
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    /// Window appearance for this mode; nil follows the system.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

struct OverlayPalette {
    let isDark: Bool

    init(colorScheme: ColorScheme) {
        isDark = colorScheme == .dark
    }

    var text: Color { isDark ? .white : Color(red: 0.12, green: 0.10, blue: 0.08) }
    var secondaryText: Color { text.opacity(isDark ? 0.78 : 0.72) }
    var subtleText: Color { text.opacity(isDark ? 0.5 : 0.54) }
    var pillFill: Color { isDark ? .black : .white }
    var pillExpandedOpacity: Double { isDark ? 0.75 : 0.82 }
    var pillIdleOpacity: Double { isDark ? 0.4 : 0.58 }
    var border: Color { isDark ? .white.opacity(0.3) : .black.opacity(0.14) }
    var idleBorder: Color { isDark ? .white.opacity(0.35) : .black.opacity(0.18) }
    var shadow: Color { .black.opacity(isDark ? 0.35 : 0.18) }
    var lightShadow: Color { .black.opacity(isDark ? 0.1 : 0.08) }
    var controlFill: Color { isDark ? .white.opacity(0.15) : .black.opacity(0.08) }
    var actionFill: Color { isDark ? .white.opacity(0.9) : .black.opacity(0.84) }
    var actionText: Color { isDark ? .black.opacity(0.88) : .white.opacity(0.96) }
    var keyFill: Color { isDark ? Color(white: 0.25) : Color(red: 0.92, green: 0.90, blue: 0.86) }
    var keyBorder: Color { isDark ? Color(white: 0.45) : .black.opacity(0.18) }
    var keyShadow: Color { .black.opacity(isDark ? 0.5 : 0.16) }
    var bar: Color { isDark ? .white : Color(red: 0.16, green: 0.14, blue: 0.12) }
}

// MARK: - Hit targets

/// Small transparent child panel for the few regions that should remain clickable.
final class OverlayHitPanel: NSPanel {
    final class HitView: NSView {
        var onClick: ((NSPoint) -> Void)?
        var onHover: ((Bool) -> Void)?
        /// Raw mouse events, for targets that do more than click (the held pile).
        var onDown: ((NSEvent) -> Void)?
        var onDragged: ((NSEvent) -> Void)?
        var onUp: ((NSEvent) -> Void)?
        var onMoved: ((NSEvent) -> Void)?
        var onScroll: ((NSEvent) -> Void)?
        private var trackingAreaRef: NSTrackingArea?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            if let trackingAreaRef {
                removeTrackingArea(trackingAreaRef)
            }
            trackingAreaRef = NSTrackingArea(
                rect: bounds,
                options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(trackingAreaRef!)
            super.updateTrackingAreas()
        }

        override func mouseEntered(with event: NSEvent) { onHover?(true) }
        override func mouseExited(with event: NSEvent) { onHover?(false) }

        override func mouseDown(with event: NSEvent) {
            onClick?(convert(event.locationInWindow, from: nil))
            onDown?(event)
        }

        override func mouseDragged(with event: NSEvent) { onDragged?(event) }
        override func mouseUp(with event: NSEvent) { onUp?(event) }
        override func mouseMoved(with event: NSEvent) { onMoved?(event) }
        override func scrollWheel(with event: NSEvent) { onScroll?(event) }
    }

    let hitView = HitView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hidesOnDeactivate = false
        hitView.wantsLayer = true
        hitView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.01).cgColor
        contentView = hitView
    }

    /// Places the panel over `region` (parent window coordinates); an empty
    /// region hides it. Called on every overlay update, so it skips the window
    /// calls when nothing changed.
    func apply(parent: NSWindow, region: NSRect) {
        guard !region.isEmpty, parent.isVisible else {
            if isVisible { orderOut(nil) }
            return
        }

        if parent.childWindows?.contains(self) != true {
            parent.addChildWindow(self, ordered: .above)
        }

        let frame = parent.convertToScreen(region)
        if isVisible, self.frame == frame { return }
        setFrame(frame, display: true)
        hitView.frame = NSRect(origin: .zero, size: frame.size)
        orderFrontRegardless()
    }
}

// MARK: - Overlay Panel

class OverlayPanel: NSPanel {
    let overlayState = OverlayState()
    private var errorDismissWork: DispatchWorkItem?
    /// Set when the transcript card was dismissed; the next words start a fresh transcript.
    private var transcriptNeedsReset = false
    private let pillHitPanel = OverlayHitPanel()
    private let permissionHitPanel = OverlayHitPanel()
    private let pauseHitPanel = OverlayHitPanel()
    private let stopHitPanel = OverlayHitPanel()
    /// Held transcriptions waiting above the idle pill ("Drag to place").
    private lazy var heldPile = HeldPileController(model: overlayState.heldPile)
    private var pillHitRegion: NSRect = .zero
    private var permissionHitRegion: NSRect = .zero
    private var pauseHitRegion: NSRect = .zero
    private var stopHitRegion: NSRect = .zero
    /// The display the pill lives on: the one holding the focused window.
    private var currentScreen: NSScreen?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// The SwiftUI overlay is laid out on a tall canvas whose lower part used to
    /// hang below the screen. The window now covers only the visible part, so it
    /// never spills onto a display arranged below this one; the canvas sits
    /// `hiddenCanvasHeight` points below the window's bottom edge and is clipped.
    private let hostingView: NSHostingView<AnyView>
    private static let hiddenCanvasHeight = OverlayLayout.panelHeight - OverlayLayout.visiblePanelBottomInset
    private static let restingCanvasY = -hiddenCanvasHeight
    private static var slidOutCanvasY: CGFloat { restingCanvasY - OverlayLayout.visiblePanelBottomInset }
    /// True while the overlay is slid out of view (hidden-pill mode).
    private var isSlidOut = false

    init() {
        let width = OverlayLayout.panelWidth
        let height = OverlayLayout.panelHeight

        hostingView = NSHostingView(rootView: AnyView(EmptyView()))

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: width, height: OverlayLayout.visiblePanelBottomInset),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isMovableByWindowBackground = false
        hidesOnDeactivate = false

        hostingView.rootView = AnyView(
            OverlayView(state: overlayState)
                .frame(width: width, height: height)
        )
        hostingView.frame = NSRect(x: 0, y: Self.restingCanvasY, width: width, height: height)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: OverlayLayout.visiblePanelBottomInset))
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        container.addSubview(hostingView)
        contentView = container

        currentScreen = Self.screenUnderMouse()
        setFrame(restFrame, display: false)

        pillHitPanel.hitView.onClick = { [weak self] point in self?.handlePillHit(point) }
        pillHitPanel.hitView.onHover = { [weak self] hovering in self?.handlePillHover(hovering) }
        permissionHitPanel.hitView.onClick = { [weak self] _ in self?.overlayState.onPermissionAction?() }
        pauseHitPanel.hitView.onClick = { [weak self] _ in self?.overlayState.onPauseResume?() }
        stopHitPanel.hitView.onClick = { [weak self] _ in self?.overlayState.onStop?() }
        heldPile.onChange = { [weak self] in self?.heldPileChanged() }

        updateButtonTargets()
        updatePillTarget()

        // Display sleep/wake or a layout change can move the window; put it back.
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(screenLayoutChanged(_:)),
                           name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(screenLayoutChanged(_:)),
                              name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenLayoutChanged(_:)),
                              name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenLayoutChanged(_:)),
                              name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        // Follow the cursor between displays. Polling the mouse position needs no
        // permission and costs nothing at this rate. The run loop keeps the
        // timer alive for the life of the app; the tolerance lets macOS batch
        // its wakeups with other work.
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.followMouse()
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        pillHitPanel.orderOut(nil)
        permissionHitPanel.orderOut(nil)
        pauseHitPanel.orderOut(nil)
        stopHitPanel.orderOut(nil)
    }

    /// Bottom-center of the current display, fully on that display.
    private var restFrame: NSRect {
        let screenFrame = hostScreenFrame
        return NSRect(
            x: screenFrame.midX - OverlayLayout.panelWidth / 2,
            y: screenFrame.minY,
            width: OverlayLayout.panelWidth,
            height: OverlayLayout.visiblePanelBottomInset
        )
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    @objc private func screenLayoutChanged(_ note: Notification) {
        // Let AppKit finish its own rearranging first, then put the panel back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            if !NSScreen.screens.contains(where: { s in self.currentScreen.map { Self.sameScreen(s, $0) } ?? false }) {
                self.currentScreen = Self.screenUnderMouse()
            }
            let target = self.restFrame
            if self.frame != target {
                FileHandle.standardError.write(
                    "[yap-overlay] \(note.name.rawValue): panel was at \(self.frame), moved back to \(target)\n"
                        .data(using: .utf8)!
                )
                self.setFrame(target, display: true)
            }
            self.updateHitPanels()
        }
    }

    private var hostScreenFrame: NSRect {
        if let screen = currentScreen, NSScreen.screens.contains(where: { Self.sameScreen($0, screen) }) {
            return screen.frame
        }
        return NSScreen.main?.frame ?? OverlayLayout.fallbackScreenFrame
    }

    private static func sameScreen(_ a: NSScreen, _ b: NSScreen) -> Bool {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let ida = a.deviceDescription[key] as? NSNumber,
              let idb = b.deviceDescription[key] as? NSNumber else { return a == b }
        return ida == idb
    }

    private static func screenUnderMouse() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }

    /// Moves the overlay to the display under the cursor, instantly. Returns
    /// true when it changed displays.
    @discardableResult
    private func moveToMouseScreen() -> Bool {
        // Cheap check first: the cursor is usually still on the current display.
        if let current = currentScreen, NSMouseInRect(NSEvent.mouseLocation, current.frame, false) {
            return false
        }
        guard let screen = Self.screenUnderMouse() else { return false }
        if let current = currentScreen, Self.sameScreen(current, screen) { return false }
        currentScreen = screen
        setFrame(restFrame, display: true)
        updateHitPanels()
        return true
    }

    /// While idle, the pill hops to whichever display the cursor is on. During a
    /// recording it stays put so the live text never jumps away.
    private func followMouse() {
        guard isMinimizedIdle else { return }
        // Stay put while a held card is being dragged or the pointer is on the pile.
        if !heldPile.holdsScreen {
            moveToMouseScreen()
        }
        heldPile.reconcileHover()
        // The hover bar resizes its own click target, which can swallow an
        // enter/exit event; settle on where the cursor really is.
        let inside = pillHitPanel.isVisible && NSMouseInRect(NSEvent.mouseLocation, pillHitPanel.frame, false)
        handlePillHover(inside)
    }

    /// Shows the pill for a new recording on the display under the cursor.
    private func presentForRecording() {
        moveToMouseScreen()
        if overlayState.alwaysVisible && !isSlidOut {
            showAtRest()
        } else {
            slideIn()
        }
    }

    func showAtRest() {
        setFrame(restFrame, display: true)
        hostingView.setFrameOrigin(NSPoint(x: 0, y: Self.restingCanvasY))
        isSlidOut = false
        orderFront(nil)
        updateHitPanels()
    }

    private func slideIn() {
        setFrame(restFrame, display: true)
        orderFront(nil)
        isSlidOut = false
        updateHitPanels()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.5
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
            hostingView.animator().setFrameOrigin(NSPoint(x: 0, y: Self.restingCanvasY))
        } completionHandler: { [weak self] in
            self?.updateHitPanels()
        }
    }

    private func slideOut() {
        // Held cards keep the overlay on screen until they are placed or discarded.
        guard heldPile.isEmpty else { return }
        isSlidOut = true
        updateHitPanels()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.4
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 1, 1)
            hostingView.animator().setFrameOrigin(NSPoint(x: 0, y: Self.slidOutCanvasY))
        } completionHandler: { [weak self] in
            self?.updateHitPanels()
        }
    }

    // MARK: - Public API (called from IPC)

    func applyState(_ state: String, handsFree: Bool, paused: Bool, elapsed: Double) {
        errorDismissWork?.cancel()
        errorDismissWork = nil

        let wasIdle = overlayState.mode == .idle

        switch state {
        case "pending":
            overlayState.audioLevel = 0
            overlayState.bandLevels = Array(repeating: 0, count: 11)
            overlayState.isHandsFree = false
            overlayState.isPaused = false
            overlayState.recordingElapsed = elapsed
            if wasIdle {
                hideTranscript(collapse: false)
                alphaValue = 1
                presentForRecording()
            }
            withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.35)) {
                overlayState.mode = .pending
            }

        case "recording":
            if wasIdle {
                hideTranscript(collapse: false)
                overlayState.audioLevel = 0
                alphaValue = 1
                presentForRecording()
            }
            withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.5)) {
                overlayState.mode = .recording
            }
            overlayState.isHandsFree = handsFree
            overlayState.isPaused = paused
            overlayState.recordingElapsed = elapsed

        case "processing":
            overlayState.isHandsFree = false
            overlayState.isPaused = false
            // The words are already on screen; get the card out of the way the
            // moment recording stops instead of holding it until the paste.
            // With "Drag to place" on, the card stays: it is about to become
            // the held card.
            if !overlayState.holdForDrag {
                hideTranscript(collapse: false)
            }
            overlayState.mode = .processing

        case "idle":
            overlayState.isHandsFree = false
            overlayState.isPaused = false
            overlayState.audioLevel = 0
            overlayState.bandLevels = Array(repeating: 0, count: 11)
            hideTranscript(collapse: true)
            withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.35)) {
                overlayState.mode = .idle
            }
            if !overlayState.alwaysVisible && overlayState.onboardingStep == nil {
                slideOut()
            }

        case "noSpeech":
            hideTranscript(collapse: false)
            withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.35)) {
                overlayState.mode = .noSpeech
            }
            overlayState.shakeToken = UUID()

        default:
            break
        }
        updateButtonTargets()
        updatePillTarget()
    }

    func applyLevels(level: Float, bars: [Float], elapsed: Double) {
        overlayState.audioLevel = level
        overlayState.bandLevels = bars
        if overlayState.mode == .recording {
            overlayState.recordingElapsed = elapsed
        }
        updateButtonTargets()
    }

    func applyError(_ message: String) {
        hideTranscript(collapse: false)
        overlayState.mode = .error(message)
        updateButtonTargets()
        updatePillTarget()
        errorDismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.applyState("idle", handsFree: false, paused: false, elapsed: 0)
        }
        errorDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    func applyTranscript(committed: String, tentative: String) {
        let hasText = (committed + tentative).contains(where: { !$0.isWhitespace })
        guard hasText else {
            hideTranscript(collapse: false)
            return
        }
        switch overlayState.mode {
        case .pending, .recording: break
        default: return
        }

        if transcriptNeedsReset {
            overlayState.transcript.reset()
            transcriptNeedsReset = false
        }
        overlayState.transcript.update(
            committed: committed,
            tentative: tentative,
            now: Date().timeIntervalSinceReferenceDate
        )
        if overlayState.transcriptHandoff {
            overlayState.transcriptHandoff = false
        }
        if !overlayState.transcriptVisible {
            withAnimation(.spring(response: 0.55, dampingFraction: 0.82)) {
                overlayState.transcriptVisible = true
            }
        }
    }

    /// A finished dictation that was held instead of pasted ("Drag to place").
    func applyHeld(_ text: String) {
        // If the live card is still up, the held card takes over from its
        // exact frame, so the text never leaves the screen.
        var origin: HeldOrigin?
        let live = overlayState.liveCardFrame
        if overlayState.transcriptVisible, !overlayState.transcriptHandoff,
           !overlayState.transcript.isEmpty, live.width > 1, live.height > 1 {
            origin = HeldOrigin(
                center: CGPoint(x: live.midX, y: OverlayLayout.panelHeight - live.midY),
                size: live.size,
                text: overlayState.transcript.words.map(\.text).joined()
            )
        }
        guard heldPile.add(text, from: origin) else { return }
        if origin != nil {
            // Only hide the live card here. Removing it now would play its
            // exit transition from the last drawn (visible) state, under the
            // held card; hideTranscript drops it once it has been drawn hidden.
            transcriptNeedsReset = true
            overlayState.transcriptHandoff = true
        }
        if isSlidOut, !heldPile.isEmpty {
            slideIn()
        }
    }

    /// The paste shortcut: hands the newest held card back to the core, which
    /// pastes it into the focused field. Nothing here takes focus.
    func applyHeldPop() {
        if !heldPile.popFront() {
            // Nothing held: a small shake of the pill says so.
            overlayState.shakeToken = UUID()
        }
    }

    #if DEBUG
    /// Demo hook: opens (or, with no index, closes) a held card in place.
    func applyHeldExpand(index: Int?, offset: Double) {
        heldPile.debugExpand(index: index, scroll: CGFloat(offset))
    }
    #endif

    private func heldPileChanged() {
        updatePillTarget()
        guard heldPile.isEmpty else { return }
        // The last card is gone: in hidden-pill mode the overlay can leave
        // again once the card's exit has played.
        DispatchQueue.main.asyncAfter(deadline: .now() + HeldMotion.leaveDuration) { [weak self] in
            guard let self, self.heldPile.isEmpty, !self.overlayState.alwaysVisible,
                  self.isMinimizedIdle, !self.isSlidOut else { return }
            self.slideOut()
        }
    }

    /// Dismisses the live transcript card. `collapse` folds it down into the pill
    /// (text was pasted); otherwise it quickly fades out of the way.
    private func hideTranscript(collapse: Bool) {
        transcriptNeedsReset = true
        guard overlayState.transcriptVisible else { return }
        if overlayState.transcriptHandoff {
            // Already invisible (a held card took its place); take it out of
            // the tree a moment later, unless a new recording reuses it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.overlayState.transcriptHandoff else { return }
                self.overlayState.transcriptVisible = false
            }
            return
        }
        let animation: Animation = collapse
            ? .timingCurve(0.4, 0, 0.2, 1, duration: 0.5)
            : .easeOut(duration: 0.22)
        withAnimation(animation) {
            overlayState.transcriptVisible = false
        }
    }

    func applyPermission(title: String?, message: String?, actionLabel: String?, visible: Bool) {
        if visible {
            overlayState.permissionPrompt = PermissionPrompt(
                title: title ?? "",
                message: message ?? "",
                actionLabel: actionLabel ?? "Open System Settings"
            )
            showAtRest()
        } else {
            overlayState.permissionPrompt = nil
            if !overlayState.alwaysVisible && overlayState.mode == .idle && overlayState.onboardingStep == nil {
                slideOut()
            }
        }
        updateButtonTargets()
        updatePillTarget()
    }

    func applyOnboarding(step: String?, text: String?, hotkeyLabel: String?) {
        if let label = hotkeyLabel {
            overlayState.hotkeyLabel = label
        }
        if let stepStr = step, let parsed = OnboardingStep.from(stepStr) {
            withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.5)) {
                overlayState.onboardingStep = parsed
            }
            overlayState.onboardingText = text ?? ""
            showAtRest()
        } else {
            withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.35)) {
                overlayState.onboardingStep = nil
            }
            overlayState.onboardingText = ""
            if !overlayState.alwaysVisible && overlayState.mode == .idle {
                slideOut()
            }
        }
        updatePillTarget()
    }

    func applyOnboardingPress(_ pressed: Bool) {
        withAnimation(.spring(response: pressed ? 0.2 : 0.35, dampingFraction: pressed ? 0.7 : 0.5)) {
            overlayState.isPressed = pressed
        }
    }

    func applyConfig(gradientEnabled: Bool?, alwaysVisible: Bool?, appearanceMode: String?, hotkeyLabel: String?, holdForDrag: Bool? = nil) {
        if let hold = holdForDrag { overlayState.holdForDrag = hold }
        if let g = gradientEnabled { overlayState.gradientEnabled = g }
        if let mode = ProductAppearanceMode.from(appearanceMode) {
            overlayState.appearanceMode = mode
            // preferredColorScheme alone no longer reaches the window now that the
            // hosting view sits inside a clipping container; set it directly.
            appearance = mode.nsAppearance
        }
        if let label = hotkeyLabel { overlayState.hotkeyLabel = label }
        if let visible = alwaysVisible {
            overlayState.alwaysVisible = visible
            if overlayState.mode == .idle && overlayState.onboardingStep == nil {
                if visible { showAtRest() } else { slideOut() }
            }
        }
        updatePillTarget()
    }

    // MARK: - Private

    private var isMinimizedIdle: Bool {
        overlayState.mode == .idle
            && overlayState.permissionPrompt == nil
            && overlayState.onboardingStep == nil
    }

    private func updateHitPanels() {
        // Hit regions are in canvas coordinates; the canvas sits below the
        // window's bottom edge. Nothing is clickable while slid out of view.
        func inWindow(_ region: NSRect) -> NSRect {
            guard !isSlidOut, !region.isEmpty else { return .zero }
            return region.offsetBy(dx: 0, dy: Self.restingCanvasY)
        }
        pillHitPanel.apply(parent: self, region: inWindow(pillHitRegion))
        permissionHitPanel.apply(parent: self, region: inWindow(permissionHitRegion))
        pauseHitPanel.apply(parent: self, region: inWindow(pauseHitRegion))
        stopHitPanel.apply(parent: self, region: inWindow(stopHitRegion))

        // The pile steps aside whenever the overlay is busy, and rises to
        // clear the idle pill's hover bar.
        let pillHalfWidth = (overlayState.mode == .recording && overlayState.isHandsFree
            ? OverlayLayout.pillHandsFreeContentWidth + OverlayLayout.pillHandsFreeHorizontalPadding * 2
            : OverlayLayout.pillRegularContentWidth + OverlayLayout.pillHorizontalPadding * 2)
            * OverlayLayout.pillExpandedScale / 2
        heldPile.sync(
            parent: self,
            canvasOriginY: Self.restingCanvasY,
            enabled: !isSlidOut,
            tucked: !isMinimizedIdle,
            lifted: showsHoverControls,
            chipOffsetX: pillHalfWidth + 8
        )

        if !isMinimizedIdle, overlayState.isHovering {
            overlayState.isHovering = false
        }
    }

    private func handlePillHover(_ hovering: Bool) {
        let shouldHover = hovering && isMinimizedIdle
        if overlayState.isHovering != shouldHover {
            withAnimation(.easeOut(duration: 0.35)) {
                overlayState.isHovering = shouldHover
            }
            // The click target grows with the bar so its buttons stay inside it.
            updatePillTarget()
        }
    }

    private func handlePillHit(_ point: NSPoint) {
        guard overlayState.mode != .processing else { return }
        if showsHoverControls {
            // The hover bar's buttons share the pill's click target, so moving
            // onto them never leaves the hover region.
            let x = pillHitRegion.minX + point.x
            let y = pillHitRegion.minY + point.y
            let scale = OverlayLayout.pillExpandedScale
            let settingsCX = frame.width / 2 + OverlayLayout.controlButtonSpacing * scale
            let radius = OverlayLayout.controlButtonRadius * scale + OverlayLayout.controlHitPadding
            if hypot(x - settingsCX, y - OverlayLayout.hoverPillCenterY) <= radius {
                overlayState.onOpenSettings?()
                return
            }
        }
        overlayState.onClickToRecord?()
    }

    private var showsHoverControls: Bool { isMinimizedIdle && overlayState.isHovering }

    private func updateButtonTargets() {
        guard overlayState.mode == .recording && overlayState.isHandsFree else {
            pauseHitRegion = .zero
            stopHitRegion = .zero
            updateHitPanels()
            return
        }

        let cx = frame.width / 2
        let cy = OverlayLayout.controlCenterY - OverlayLayout.expandedStackYOffset

        let scale: CGFloat
        if !overlayState.isPaused {
            let lvl = min(CGFloat(overlayState.audioLevel), 1.0)
            scale = OverlayLayout.controlScale * (1.0 + pow(lvl, 1.5) * OverlayLayout.audioBounceScale)
        } else {
            scale = OverlayLayout.controlScale
        }

        let targetRadius = OverlayLayout.controlButtonRadius * scale + OverlayLayout.controlHitPadding
        let pauseCX = cx - OverlayLayout.controlButtonSpacing * scale
        let stopCX  = cx + OverlayLayout.controlButtonSpacing * scale

        pauseHitRegion = NSRect(x: pauseCX - targetRadius, y: cy - targetRadius,
                                 width: targetRadius * 2, height: targetRadius * 2)
        stopHitRegion = NSRect(x: stopCX - targetRadius, y: cy - targetRadius,
                                width: targetRadius * 2, height: targetRadius * 2)
        updateHitPanels()
    }

    private func updatePillTarget() {
        let cx = frame.width / 2
        let isExpanded = overlayState.mode != .idle || overlayState.onboardingStep != nil || overlayState.permissionPrompt != nil
        if overlayState.permissionPrompt != nil {
            permissionHitRegion = NSRect(
                x: cx - OverlayLayout.permissionCardHitWidth / 2,
                y: OverlayLayout.permissionCardHitY,
                width: OverlayLayout.permissionCardHitWidth,
                height: OverlayLayout.permissionCardHitHeight
            )
        } else {
            permissionHitRegion = .zero
        }
        switch overlayState.mode {
        case .processing:
            pillHitRegion = .zero
        default:
            if overlayState.mode == .recording && overlayState.isHandsFree {
                pillHitRegion = .zero
            } else {
                let size = pillHitSize(isExpanded: isExpanded)
                let centerY = isExpanded
                    ? OverlayLayout.activePillCenterY
                    : (showsHoverControls ? OverlayLayout.hoverPillCenterY : OverlayLayout.idlePillCenterY)
                pillHitRegion = NSRect(
                    x: cx - size.width / 2,
                    y: centerY - size.height / 2,
                    width: size.width,
                    height: size.height
                )
                // Held cards sit right above the idle pill; leave them their space.
                if !isExpanded,
                   let ceiling = heldPile.pillCeiling(lifted: showsHoverControls),
                   pillHitRegion.maxY > ceiling {
                    pillHitRegion.size.height = max(0, ceiling - pillHitRegion.minY)
                }
            }
        }
        updateHitPanels()
    }

    private func pillHitSize(isExpanded: Bool) -> NSSize {
        let contentWidth: CGFloat
        let contentHeight: CGFloat
        let horizontalPadding: CGFloat
        let scale: CGFloat

        if isExpanded {
            contentWidth = expandedPillContentWidth()
            contentHeight = OverlayLayout.pillExpandedContentHeight
            horizontalPadding = overlayState.isHandsFree
                ? OverlayLayout.pillHandsFreeHorizontalPadding
                : OverlayLayout.pillHorizontalPadding
            scale = OverlayLayout.pillExpandedScale
        } else if showsHoverControls {
            contentWidth = OverlayLayout.pillHandsFreeContentWidth
            contentHeight = OverlayLayout.pillExpandedContentHeight
            horizontalPadding = OverlayLayout.pillHandsFreeHorizontalPadding
            scale = OverlayLayout.pillExpandedScale
        } else {
            contentWidth = OverlayLayout.pillIdleContentWidth
            contentHeight = OverlayLayout.pillIdleContentHeight
            horizontalPadding = OverlayLayout.pillHorizontalPadding
            scale = OverlayLayout.pillIdleScale
        }

        let width = (contentWidth + horizontalPadding * 2) * scale + OverlayLayout.pillHitPadding * 2
        let height = (contentHeight + OverlayLayout.pillVerticalPadding * 2) * scale + OverlayLayout.pillHitPadding * 2
        return NSSize(width: width, height: height)
    }

    private func expandedPillContentWidth() -> CGFloat {
        guard showHoldPromptInPill else {
            return overlayState.isHandsFree
                ? OverlayLayout.pillHandsFreeContentWidth
                : OverlayLayout.pillRegularContentWidth
        }

        let suffix = overlayState.onboardingStep == .welcome ? "to finish" : "to continue"
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let keyFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let textWidth = ("Hold " as NSString).size(withAttributes: [.font: font]).width
            + (overlayState.hotkeyLabel as NSString).size(withAttributes: [.font: keyFont]).width
            + (suffix as NSString).size(withAttributes: [.font: font]).width
        return textWidth + 20 + 6 + 24
    }

    private var showHoldPromptInPill: Bool {
        guard let step = overlayState.onboardingStep, overlayState.mode == .idle || overlayState.mode == .noSpeech else {
            return false
        }
        switch step {
        case .apiTip, .formattingTip, .welcome:
            return true
        default:
            return false
        }
    }
}

// MARK: - State

enum OverlayMode: Equatable {
    case idle, pending, recording, processing, noSpeech, error(String)
}

struct PermissionPrompt: Equatable {
    let title: String
    let message: String
    let actionLabel: String
}

enum OnboardingStep: Hashable {
    case tryIt
    case doubleTapTip
    case clickTip
    case apiTip
    case formattingTip
    case welcome

    static func from(_ str: String) -> OnboardingStep? {
        switch str {
        case "tryIt": return .tryIt
        case "doubleTapTip": return .doubleTapTip
        case "clickTip": return .clickTip
        case "apiTip": return .apiTip
        case "formattingTip": return .formattingTip
        case "welcome": return .welcome
        default: return nil
        }
    }
}

struct ShakeEffect: GeometryEffect {
    var progress: CGFloat = 0
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        let offset = 4 * sin(progress * .pi * 6) * (1 - progress)
        return ProjectionTransform(CGAffineTransform(translationX: offset, y: 0))
    }
}

class OverlayState: ObservableObject {
    @Published var mode: OverlayMode = .idle
    @Published var audioLevel: Float = 0
    @Published var bandLevels: [Float] = Array(repeating: 0, count: 11)
    @Published var permissionPrompt: PermissionPrompt? = nil
    @Published var onboardingStep: OnboardingStep? = nil
    @Published var onboardingText: String = ""
    @Published var hotkeyLabel: String = "fn"
    @Published var shakeToken: UUID = UUID()
    @Published var isPressed: Bool = false
    @Published var isHandsFree: Bool = false
    @Published var isPaused: Bool = false
    @Published var isHovering: Bool = false
    @Published var gradientEnabled: Bool = true
    @Published var alwaysVisible: Bool = true
    @Published var appearanceMode: ProductAppearanceMode = .system
    @Published var recordingElapsed: TimeInterval = 0
    @Published var transcriptVisible: Bool = false
    let transcript = TranscriptModel()
    let heldPile = HeldPileModel()
    /// "Drag to place" is on: finished dictations arrive as held cards.
    var holdForDrag = false
    /// The live card was just replaced in place by a held card; it must vanish
    /// at once instead of playing its exit.
    @Published var transcriptHandoff = false
    /// Where the live transcript card is drawn, in canvas coordinates (y down).
    var liveCardFrame: CGRect = .zero
    var onPermissionAction: (() -> Void)?
    var onPauseResume: (() -> Void)?
    var onStop: (() -> Void)?
    var onClickToRecord: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var isOnboarding: Bool { permissionPrompt == nil && onboardingStep != nil }
}

// MARK: - SwiftUI Views

struct OverlayView: View {
    @ObservedObject var state: OverlayState
    @State private var shakeProgress: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme

    static let canvasSpace = "overlayCanvas"

    private var isActive: Bool { state.mode != .idle || state.isOnboarding || state.permissionPrompt != nil }
    private var isExpanded: Bool { state.mode != .idle || state.isOnboarding || state.permissionPrompt != nil }
    private var isMinimized: Bool { state.mode == .idle && !state.isOnboarding && state.permissionPrompt == nil }
    /// The idle pill opens into a record / settings bar while hovered.
    private var showsHoverControls: Bool { isMinimized && state.isHovering }
    /// The pill is drawn at full bar size: active, or idle and hovered.
    private var isBar: Bool { isExpanded || showsHoverControls }
    private var palette: OverlayPalette { OverlayPalette(colorScheme: colorScheme) }

    private var gradientEnergy: CGFloat {
        switch state.mode {
        case .pending: return 0.0
        case .recording: return 1.0
        case .processing: return 0.6
        default:
            if state.isHovering { return 0.15 }
            if state.permissionPrompt != nil { return 0.3 }
            return state.isOnboarding ? 0.3 : 0.4
        }
    }

    private var showGradient: Bool {
        state.mode != .pending && (isExpanded || state.isHovering) && state.gradientEnabled
    }
    private var stackYOffset: CGFloat {
        isExpanded ? OverlayLayout.expandedStackYOffset : OverlayLayout.minimizedStackYOffset
    }

    private var audioBounceFactor: CGFloat {
        guard state.mode == .recording, !state.isPaused else { return 1.0 }
        let level = min(CGFloat(state.audioLevel), 1.0)
        return 1.0 + pow(level, 1.5) * OverlayLayout.audioBounceScale
    }

    var body: some View {
        ZStack {
            if showGradient {
                LavaLampBackground(energy: gradientEnergy)
                    .allowsHitTesting(false)
                    .offset(y: stackYOffset)
                    .transition(.opacity.combined(with: .offset(y: 60)))
                    .animation(.easeInOut(duration: 0.8), value: gradientEnergy)
                    .animation(.spring(response: 0.4, dampingFraction: 0.8), value: stackYOffset)
            }

            HeldPileView(model: state.heldPile)

            VStack(spacing: 0) {
                Spacer()

                VStack(spacing: 8) {
                    if let prompt = state.permissionPrompt,
                       state.mode == .idle || state.mode == .noSpeech {
                        PermissionCardView(prompt: prompt)
                            .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .bottom)))
                    }

                    // Shared prompt card for onboarding.
                    if state.permissionPrompt == nil,
                       state.onboardingStep != nil,
                       state.mode == .idle || state.mode == .noSpeech {
                        PromptCardView(step: state.onboardingStep!, hotkeyLabel: state.hotkeyLabel)
                            .id(state.onboardingStep)
                            .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .bottom)))
                    }

                    if case .error(let message) = state.mode {
                        ErrorCardView(message: message)
                            .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .bottom)))
                    }

                    if state.transcriptVisible {
                        TranscriptCardView(model: state.transcript, isProcessing: state.mode == .processing)
                            .onGeometryChange(for: CGRect.self) { proxy in
                                proxy.frame(in: .named(OverlayView.canvasSpace))
                            } action: { frame in
                                state.liveCardFrame = frame
                            }
                            .opacity(state.transcriptHandoff ? 0 : 1)
                            .animation(nil, value: state.transcriptHandoff)
                            .transition(.transcriptCard)
                            .zIndex(1)
                    }

                    if showRecordingTimer {
                        Text(formatElapsed(state.recordingElapsed))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundColor(palette.subtleText)
                            .fixedSize()
                            .transition(.opacity.combined(with: .offset(y: 12)))
                    }

                    ZStack {
                        if isActive {
                            pillContent
                                .transition(.opacity)
                        }
                        if isMinimized {
                            hoverControls
                                .transition(.opacity)
                        }
                    }
                    .fixedSize()
                    .frame(minWidth: 40, minHeight: isBar ? 28 : 8)
                    .padding(.horizontal, state.isHandsFree || showsHoverControls ? 7 : 12)
                    .padding(.vertical, 6)
                    .background(
                        ZStack {
                            Capsule().fill(palette.pillFill.opacity(isBar ? palette.pillExpandedOpacity : palette.pillIdleOpacity))
                            Capsule().fill(.thinMaterial)
                        }
                        .shadow(color: isBar ? palette.shadow : palette.lightShadow,
                                radius: isBar ? 16 : 6, y: isBar ? 4 : 2)
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(isBar ? palette.border : palette.idleBorder,
                                          lineWidth: isBar ? 1 : 1.5)
                    )
                    .contentShape(Capsule())
                    .onHover { hovering in
                        guard isMinimized else { return }
                        withAnimation(.easeOut(duration: 0.35)) {
                            state.isHovering = hovering
                        }
                    }
                    .onTapGesture {
                        guard state.mode != .processing else { return }
                        state.onClickToRecord?()
                    }
                    .scaleEffect(pillScale * audioBounceFactor * (state.isPressed ? 0.85 : 1.0) * (state.mode == .processing ? 0.8 : 1.0))
                    .opacity(state.isPressed ? 0.7 : 1.0)
                    .modifier(ShakeEffect(progress: shakeProgress))
                    .animation(.spring(response: 0.25, dampingFraction: 0.45, blendDuration: 0.05), value: state.audioLevel)
                    .animation(.spring(response: 0.4, dampingFraction: 0.8), value: state.onboardingStep)
                    .animation(.spring(response: 0.4, dampingFraction: 0.8), value: state.mode)
                    .animation(.spring(response: 0.35, dampingFraction: 0.8), value: state.isHandsFree)
                    .animation(.spring(response: 0.3, dampingFraction: 0.8), value: state.isPaused)
                    .animation(.spring(response: 0.3, dampingFraction: 0.7), value: state.isHovering)
                }
                .offset(y: stackYOffset)
                .animation(.spring(response: 0.4, dampingFraction: 0.8), value: state.onboardingStep)
                .animation(.spring(response: 0.4, dampingFraction: 0.8), value: state.mode)
                .animation(.spring(response: 0.45, dampingFraction: 0.7), value: state.mode == .recording && state.isHandsFree)
                .animation(.easeOut(duration: 0.35), value: showRecordingTimer)
                .animation(.spring(response: 0.4, dampingFraction: 0.8), value: stackYOffset)

                Spacer().frame(height: OverlayLayout.bottomSpacerHeight)
            }
        }
        .coordinateSpace(name: OverlayView.canvasSpace)
        .onChange(of: state.shakeToken) { _ in
            shakeProgress = 0
            withAnimation(.easeOut(duration: 0.5)) { shakeProgress = 1 }
        }
        .onChange(of: state.mode) { _ in
            if state.mode != .idle { state.isHovering = false }
        }
        .preferredColorScheme(state.appearanceMode.colorScheme)
    }

    private var pillScale: CGFloat {
        isBar ? 0.82 : 0.5
    }

    private var showRecordingTimer: Bool {
        state.mode == .recording && state.recordingElapsed >= OverlayLayout.recordingTimerVisibleAfter
    }

    private func formatElapsed(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        return "\(s / 60):\(String(format: "%02d", s % 60))"
    }

    private var showHoldPromptInPill: Bool {
        guard let step = state.onboardingStep, state.mode == .idle || state.mode == .noSpeech else { return false }
        switch step {
        case .apiTip, .formattingTip, .welcome: return true
        default: return false
        }
    }

    @ViewBuilder
    private var pillContent: some View {
        if showHoldPromptInPill {
            PromptInlineView(step: state.onboardingStep!, hotkeyLabel: state.hotkeyLabel)
                .transition(.opacity)
        } else {
            switch state.mode {
            case .pending, .recording, .processing:
                ZStack {
                    BarVisualizer(
                        bandLevels: state.mode == .pending ? Array(repeating: 0, count: 11) : state.bandLevels,
                        isProcessing: state.mode == .processing,
                        isActive: state.mode != .pending
                    )
                        .frame(width: 52, height: 28)
                        .opacity(state.isHandsFree && state.isPaused ? 0 : 1)

                    if state.isHandsFree && state.isPaused {
                        flatBars
                    }

                    Image(systemName: state.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(palette.text.opacity(0.9))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(palette.controlFill))
                        .contentShape(Circle())
                        .onTapGesture { state.onPauseResume?() }
                        .offset(x: state.isHandsFree ? -49 : 0)
                        .scaleEffect(state.isHandsFree ? 1 : 0.001)
                        .opacity(state.isHandsFree ? 1 : 0)

                    Image(systemName: "stop.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.red.opacity(0.85)))
                        .contentShape(Circle())
                        .onTapGesture { state.onStop?() }
                        .offset(x: state.isHandsFree ? 49 : 0)
                        .scaleEffect(state.isHandsFree ? 1 : 0.001)
                        .opacity(state.isHandsFree ? 1 : 0)
                }
                .frame(width: state.isHandsFree ? 124 : 52, height: 28)

            case .noSpeech:
                flatBars.transition(.opacity)

            case .error:
                flatBars.transition(.opacity)

            case .idle:
                if state.permissionPrompt != nil {
                    flatBars.transition(.opacity)
                } else if state.isOnboarding {
                    flatBars.transition(.opacity)
                } else {
                    EmptyView()
                }
            }
        }
    }

    /// Record and settings buttons around resting bars, laid out like the
    /// hands-free bar. Always present while idle so the buttons can spring out
    /// from the center as the pill opens.
    private var hoverControls: some View {
        let shown = showsHoverControls
        return ZStack {
            flatBars
                .opacity(shown ? 1 : 0)

            Circle()
                .fill(Color.red.opacity(0.9))
                .frame(width: 11, height: 11)
                .frame(width: 26, height: 26)
                .background(Circle().fill(palette.controlFill))
                .offset(x: shown ? -49 : 0)
                .scaleEffect(shown ? 1 : 0.001)
                .opacity(shown ? 1 : 0)

            Image(systemName: "gearshape.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(palette.text.opacity(0.9))
                .frame(width: 26, height: 26)
                .background(Circle().fill(palette.controlFill))
                .offset(x: shown ? 49 : 0)
                .scaleEffect(shown ? 1 : 0.001)
                .opacity(shown ? 1 : 0)
        }
        .frame(width: shown ? 124 : 40, height: shown ? 28 : 8)
    }

    private var flatBars: some View {
        HStack(spacing: 2) {
            ForEach(0..<11, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(palette.bar.opacity(0.25))
                    .frame(width: 3, height: 5)
            }
        }
        .frame(width: 52, height: 28)
    }
}

// MARK: - Sub-views

struct LavaLampBackground: View {
    var energy: CGFloat

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let speed = 0.4 + energy * 0.6
            let brightness = 0.25 + energy * 0.25

            ZStack {
                Ellipse().fill(Color.purple.opacity(brightness))
                    .frame(width: 220, height: 105)
                    .offset(x: cos(t * 0.7 * speed) * 80, y: sin(t * 0.5 * speed) * 26)
                Ellipse().fill(Color.blue.opacity(brightness * 0.9))
                    .frame(width: 260, height: 120)
                    .offset(x: sin(t * 0.6 * speed + 1.5) * 92, y: cos(t * 0.45 * speed + 1.0) * 30)
                Ellipse().fill(Color.cyan.opacity(brightness * 0.85))
                    .frame(width: 205, height: 94)
                    .offset(x: cos(t * 0.8 * speed + 3.0) * 68, y: sin(t * 0.6 * speed + 2.0) * 24)
                Ellipse().fill(Color.indigo.opacity(brightness * 0.9))
                    .frame(width: 235, height: 102)
                    .offset(x: sin(t * 0.55 * speed + 4.5) * 86, y: cos(t * 0.7 * speed + 3.5) * 26)
            }
            .blur(radius: 42)
            .offset(y: 36)
        }
    }
}

struct KeyCapView: View {
    let label: String
    @Environment(\.colorScheme) private var colorScheme
    private var palette: OverlayPalette { OverlayPalette(colorScheme: colorScheme) }

    var body: some View {
        Text(label)
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .foregroundColor(palette.text)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 5).fill(palette.keyFill))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(palette.keyBorder, lineWidth: 1))
            .shadow(color: palette.keyShadow, radius: 1, y: 1)
    }
}

struct ErrorCardView: View {
    let message: String
    @Environment(\.colorScheme) private var colorScheme
    private var palette: OverlayPalette { OverlayPalette(colorScheme: colorScheme) }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.red)
            Text(message)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(palette.text.opacity(0.9))
                .lineLimit(1)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .fixedSize()
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 25).fill(palette.pillFill.opacity(palette.pillExpandedOpacity))
                RoundedRectangle(cornerRadius: 25).fill(.thinMaterial)
            }
            .shadow(color: palette.shadow, radius: 16, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 25).strokeBorder(palette.border, lineWidth: 1)
        )
    }
}

struct PermissionCardView: View {
    let prompt: PermissionPrompt
    @Environment(\.colorScheme) private var colorScheme
    private var palette: OverlayPalette { OverlayPalette(colorScheme: colorScheme) }

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: "lock.open.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(palette.text.opacity(0.85))
                Text(prompt.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(palette.text)
            }

            Text(prompt.message)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(palette.secondaryText)
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .frame(width: 315)

            Text(prompt.actionLabel)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(palette.actionText)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Capsule().fill(palette.actionFill))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 18).fill(palette.pillFill.opacity(palette.pillExpandedOpacity))
                RoundedRectangle(cornerRadius: 18).fill(.thinMaterial)
            }
            .shadow(color: palette.shadow, radius: 16, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18).strokeBorder(palette.border, lineWidth: 1)
        )
        .allowsHitTesting(false)
    }
}

struct PromptInlineView: View {
    let step: OnboardingStep
    var hotkeyLabel: String = "fn"
    @Environment(\.colorScheme) private var colorScheme
    private var palette: OverlayPalette { OverlayPalette(colorScheme: colorScheme) }

    var body: some View {
        HStack(spacing: 6) {
            Text("Hold")
            KeyCapView(label: hotkeyLabel)
            Text(step == .welcome ? "to finish" : "to continue")
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundColor(palette.secondaryText)
    }
}

struct PromptCardView: View {
    let step: OnboardingStep
    var hotkeyLabel: String = "fn"
    @Environment(\.colorScheme) private var colorScheme
    private var palette: OverlayPalette { OverlayPalette(colorScheme: colorScheme) }

    var body: some View {
        cardContent
            .font(.system(size: 15, weight: .medium))
            .foregroundColor(palette.text)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .fixedSize()
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 25).fill(palette.pillFill.opacity(palette.pillExpandedOpacity))
                    RoundedRectangle(cornerRadius: 25).fill(.thinMaterial)
                }
                .shadow(color: palette.shadow, radius: 16, y: 4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 25).strokeBorder(palette.border, lineWidth: 1)
            )
    }

    @ViewBuilder
    private var cardContent: some View {
        switch step {
        case .tryIt:
            HStack(spacing: 6) { Text("Hold"); KeyCapView(label: hotkeyLabel); Text("to start recording") }
        case .doubleTapTip:
            HStack(spacing: 6) { Text("Double-tap"); KeyCapView(label: hotkeyLabel); Text("for hands-free recording") }
        case .clickTip:
            Text("Click the pill for hands-free recording")
        case .apiTip:
            Text("Add an API key in the menu bar for better transcription")
        case .formattingTip:
            Text("Enable formatting in Settings to clean up grammar and punctuation automatically")
        case .welcome:
            Text("You're all set — enjoy! 🎉")
        }
    }
}

// MARK: - Bar Visualizer

struct BarVisualizer: View {
    var bandLevels: [Float]
    var isProcessing: Bool
    var isActive: Bool = true
    let barCount = 11

    private let positionScale: [CGFloat] = [0.35, 0.45, 0.6, 0.78, 0.92, 1.0, 0.94, 0.8, 0.63, 0.48, 0.38]

    @State private var waveStrength: CGFloat = 0
    @State private var audioDecay: CGFloat = 1
    @State private var waveStart: Date? = nil
    @Environment(\.colorScheme) private var colorScheme
    private var palette: OverlayPalette { OverlayPalette(colorScheme: colorScheme) }

    var body: some View {
        TimelineView(.animation(paused: !isProcessing)) { timeline in
            let elapsed = (isProcessing && waveStart != nil) ? timeline.date.timeIntervalSince(waveStart!) : 0.0
            let margin = 5.0
            let sweepRange = Double(barCount - 1) + margin * 2
            let t = elapsed.truncatingRemainder(dividingBy: 1.2) / 1.2
            let waveCenter = -margin + t * sweepRange

            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<barCount, id: \.self) { index in
                    let scale = positionScale[index]
                    let minH: CGFloat = 5
                    let maxH: CGFloat = 28
                    let bandLevel = index < bandLevels.count ? CGFloat(bandLevels[index]) : 0
                    let bandOffset = index < bandLevels.count ? CGFloat(bandLevels[index]) : 0
                    let overall = bandLevels.isEmpty ? bandLevel : CGFloat(bandLevels.reduce(Float(0), +) / Float(bandLevels.count))
                    let blended = (overall * 0.7 + bandOffset * 0.3) * audioDecay
                    let barCeiling = minH + (maxH - minH) * scale
                    let scaled = min(blended / 0.75, 1.0)
                    let driven = pow(scaled, 0.6)
                    let audioH = max(minH, min(barCeiling, minH + (barCeiling - minH) * driven))
                    let distance = abs(Double(index) - waveCenter)
                    let wave = exp(-distance * distance / 6.0)
                    let waveH = 14.0 * CGFloat(wave) * waveStrength
                    let barHeight = isActive ? min(28.0, max(minH, audioH + waveH)) : minH
                    let dimOpacity = 0.35
                    let brightOpacity = 0.95
                    let shimmer = dimOpacity + (brightOpacity - dimOpacity) * Double(wave) * Double(waveStrength)
                    let barOpacity = isActive ? (isProcessing ? shimmer : 0.9) : 0.25

                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(palette.bar.opacity(barOpacity))
                        .frame(width: 3, height: barHeight)
                        .animation(.interpolatingSpring(stiffness: 280, damping: 18), value: bandLevel)
                        .animation(.easeOut(duration: 0.18), value: isActive)
                }
            }
        }
        .frame(height: 28)
        .onChange(of: isProcessing) { processing in
            if processing {
                waveStart = Date()
                withAnimation(.easeOut(duration: 0.35)) { audioDecay = 0 }
                withAnimation(.easeIn(duration: 0.35).delay(0.15)) { waveStrength = 1 }
            } else {
                waveStart = nil; audioDecay = 1; waveStrength = 0
            }
        }
    }
}
