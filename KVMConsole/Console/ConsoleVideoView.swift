import AppKit
import AVFoundation
import KVMKit
import SwiftUI

/// SwiftUI wrapper for the console's video and input view.
struct ConsoleVideoView: NSViewRepresentable {
    let model: ConsoleModel
    // Passed in (rather than read from the model here) so SwiftUI updates
    // this view whenever they change.
    let frame: CGImage?
    /// The view WebRTC renders into while H.264 is active; nil for MJPEG.
    let liveView: NSView?
    let videoSize: CGSize
    let mouseMode: MouseMode
    let captured: Bool
    /// True while the machine's Switch port isn't active and the video is
    /// covered: the Mac cursor stays visible so the cover's button can be clicked.
    let onInactivePort: Bool
    /// Whether the toolbar hides in full screen and slides in from the top edge.
    let autoHideToolbar: Bool

    func makeNSView(context: Context) -> ConsoleNSView {
        ConsoleNSView(model: model)
    }

    func updateNSView(_ view: ConsoleNSView, context: Context) {
        view.display(frame: frame)
        view.setLiveView(liveView, videoSize: videoSize)
        view.apply(mouseMode: mouseMode, captured: captured, onInactivePort: onInactivePort)
        view.setAutoHideToolbar(autoHideToolbar)
    }

    static func dismantleNSView(_ view: ConsoleNSView, coordinator: ()) {
        view.releaseEverything()
    }
}

/// Shows the video and forwards keyboard and mouse events to the PiKVM.
///
/// Absolute mode: the Mac cursor is hidden over the video and its position
/// is mapped onto the remote screen.
/// Relative mode: clicking the video captures the cursor; movement is sent
/// as deltas until Control+Option is pressed.
final class ConsoleNSView: NSView {
    private let model: ConsoleModel
    private let videoLayer = CALayer()
    private var mouseMode: MouseMode = .absolute
    private var onInactivePort = false
    private var captured = false
    private var pressedKeys = Set<String>()
    private var pressedModifiers = Set<UInt16>()
    private var pressedButtons = Set<MouseButton>()
    private var trackingArea: NSTrackingArea?
    private var cursorHidden = false

    // Absolute moves are coalesced to at most one per 10 ms, like the web UI.
    private var pendingMove: CGPoint?
    private var moveTimer: Timer?
    // Relative deltas and scrolling are accumulated between timer ticks.
    private var pendingDX = 0.0, pendingDY = 0.0
    private var scrollX = 0.0, scrollY = 0.0

    /// Wheel steps sent per scroll notch (the web UI's default rate).
    private let scrollRate = 5
    /// Points of trackpad scrolling per wheel step.
    private let scrollStep = 12.0

    init(model: ConsoleModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        videoLayer.contentsGravity = .resizeAspect
        videoLayer.magnificationFilter = .linear
        videoLayer.minificationFilter = .trilinear
        videoLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(videoLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    override func layout() {
        super.layout()
        topInset = wantedTopInset()
        videoLayer.frame = contentRect
        liveView?.frame = videoRect()
    }

    // MARK: Full-screen toolbar

    /// Height of the top of this view that the toolbar covers.
    private var topInset: CGFloat = 0
    /// The title bar container and the window it was in when observed. AppKit
    /// moves the same view into a separate window in full screen, so both count.
    private var observedTitlebar: (view: NSView, window: NSWindow?)?

    /// The part of the view the video may use: everything below the toolbar.
    private var contentRect: CGRect {
        var rect = bounds
        let inset = min(topInset, rect.height)
        rect.origin.y += inset // flipped: y grows downwards
        rect.size.height -= inset
        return rect
    }

    /// In full screen AppKit moves the toolbar into a window of its own that
    /// floats over the content, and SwiftUI's safe area doesn't include it, so
    /// the top of the video would sit underneath. This measures how much of
    /// this view the title bar and toolbar cover.
    private func titlebarOverlap() -> CGFloat {
        guard let window, window.styleMask.contains(.fullScreen),
              let titlebar = titlebarContainer(), let barWindow = titlebar.window,
              barWindow.isVisible, !titlebar.isHidden, titlebar.alphaValue > 0 else { return 0 }
        let barRect = barWindow.convertToScreen(titlebar.convert(titlebar.bounds, to: nil))
        let ownRect = window.convertToScreen(convert(bounds, to: nil))
        let overlap = ownRect.intersection(barRect)
        return overlap.isNull ? 0 : max(0, overlap.height.rounded(.up))
    }

    /// How far down to lay out the video. When the toolbar auto-hides it
    /// slides in over the video instead, so the video only stays clear of a
    /// menu bar that doesn't hide.
    private func wantedTopInset() -> CGFloat {
        autoHideToolbar ? menuBarOverlap() : titlebarOverlap()
    }

    /// How much of the top of this view sits under a menu bar that stays on
    /// screen in full screen (System Settings can keep it from hiding).
    private func menuBarOverlap() -> CGFloat {
        guard let window, window.styleMask.contains(.fullScreen), let screen = window.screen else { return 0 }
        let ownTop = window.convertToScreen(convert(bounds, to: nil)).maxY
        return max(0, (ownTop - screen.visibleFrame.maxY).rounded(.up))
    }

    /// The view that holds the title bar and toolbar (the traffic lights' container).
    private func titlebarContainer() -> NSView? {
        guard let titlebar = window?.standardWindowButton(.closeButton)?.superview else { return nil }
        return titlebar.superview ?? titlebar
    }

    /// Follows the toolbar as it moves, resizes or changes windows, so the
    /// video is laid out again.
    private func observeTitlebar() {
        let titlebar = titlebarContainer()
        if let observed = observedTitlebar, observed.view === titlebar, observed.window === titlebar?.window { return }
        let center = NotificationCenter.default
        if let old = observedTitlebar {
            center.removeObserver(self, name: NSView.frameDidChangeNotification, object: old.view)
            if let oldWindow = old.window, oldWindow !== window {
                center.removeObserver(self, name: NSWindow.didMoveNotification, object: oldWindow)
                center.removeObserver(self, name: NSWindow.didResizeNotification, object: oldWindow)
            }
        }
        observedTitlebar = titlebar.map { (view: $0, window: $0.window) }
        guard let titlebar else { return }
        titlebar.postsFrameChangedNotifications = true
        center.addObserver(self, selector: #selector(toolbarGeometryChanged),
                           name: NSView.frameDidChangeNotification, object: titlebar)
        if let barWindow = titlebar.window, barWindow !== window {
            center.addObserver(self, selector: #selector(toolbarGeometryChanged),
                               name: NSWindow.didMoveNotification, object: barWindow)
            center.addObserver(self, selector: #selector(toolbarGeometryChanged),
                               name: NSWindow.didResizeNotification, object: barWindow)
        }
    }

    /// Lays the video out again if the toolbar now covers a different amount.
    @objc private func toolbarGeometryChanged() {
        observeTitlebar()
        if wantedTopInset() != topInset { needsLayout = true }
    }

    /// AppKit finishes moving the toolbar some time after full screen starts
    /// or the toolbar is shown, so measure again over the next second.
    private func remeasureSoon() {
        toolbarGeometryChanged()
        for delay in [0.0, 0.15, 0.4, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.toolbarGeometryChanged()
            }
        }
    }

    // MARK: Auto-hiding toolbar

    /// With View > Auto-Hide Toolbar in Full Screen on, the toolbar is hidden
    /// in full screen and slides in over the video while the pointer is at
    /// the top edge, then hides again once the pointer moves back down.
    private var autoHideToolbar = false

    func setAutoHideToolbar(_ on: Bool) {
        guard on != autoHideToolbar else { return }
        autoHideToolbar = on
        if !on { model.toolbarRevealed = false }
        remeasureSoon()
    }

    private var revealTicks = 0
    /// When the pointer started resting against the top of the screen.
    private var atTopSince: Date?
    /// How long the pointer rests at the top of the screen before the flyout
    /// opens when there's no menu bar to move into. Passing through, or
    /// clicking along the remote screen's top edge, doesn't open it.
    private let revealDelay: TimeInterval = 0.6

    /// Checks the pointer's place on screen every 50 ms. Over the menu bar or
    /// the toolbar this view gets no mouse events, so polling is what reliably
    /// opens and closes the flyout.
    ///
    /// The flyout must not open just because the pointer reached the top row
    /// of the video: it would cover the top of the remote screen and stop the
    /// remote pointer there. It opens when the pointer moves on into a menu bar
    /// that stays shown, or, when the menu bar hides, rests at the very top of
    /// the screen for a moment. It closes once the pointer is back below it.
    private func pollToolbarReveal() {
        defer { updateTitlebarPassThrough() }
        guard autoHideToolbar, model.isFullScreen, !captured, let window, let screen = window.screen else {
            atTopSince = nil
            if model.toolbarRevealed, !autoHideToolbar || !model.isFullScreen { model.toolbarRevealed = false }
            return
        }
        // Leave it alone while a sheet is up, a button is held, or a menu from
        // the toolbar or menu bar is open (menus run the event-tracking mode).
        guard window.isKeyWindow, window.attachedSheet == nil, NSEvent.pressedMouseButtons == 0,
              RunLoop.current.currentMode != .eventTracking else { atTopSince = nil; return }
        let pointer = NSEvent.mouseLocation
        let ownRect = window.convertToScreen(convert(bounds, to: nil))
        guard pointer.x >= ownRect.minX, pointer.x <= ownRect.maxX else { atTopSince = nil; return }
        if !model.toolbarRevealed {
            let menuBarShown = screen.visibleFrame.maxY < screen.frame.maxY - 1
            if menuBarShown {
                // The video ends at the menu bar; moving up into it opens the flyout.
                atTopSince = nil
                if pointer.y > screen.visibleFrame.maxY + 1 { model.toolbarRevealed = true }
            } else if pointer.y >= min(ownRect.maxY, screen.frame.maxY) - 1 {
                let since = atTopSince ?? Date()
                atTopSince = since
                if Date().timeIntervalSince(since) >= revealDelay {
                    atTopSince = nil
                    model.toolbarRevealed = true
                }
            } else {
                atTopSince = nil
            }
        } else {
            let barBottom = ownRect.maxY - max(titlebarOverlap(), menuBarOverlap() + 52)
            if pointer.y < barBottom - 8 { model.toolbarRevealed = false }
        }
    }

    /// With the toolbar hidden in full screen, AppKit keeps its (now empty)
    /// window over the top of the video, which swallows the pointer: the
    /// remote pointer stops short of the top edge and clicks there are lost.
    /// Let events pass through that window until the flyout opens.
    private func updateTitlebarPassThrough() {
        guard let window, let barWindow = titlebarContainer()?.window, barWindow !== window else { return }
        let passThrough = autoHideToolbar && model.isFullScreen && !model.toolbarRevealed
        if barWindow.ignoresMouseEvents != passThrough { barWindow.ignoresMouseEvents = passThrough }
    }

    /// Closes the flyout if it no longer applies (setting off, pointer captured).
    private func updateToolbarReveal(for event: NSEvent) {
        if model.toolbarRevealed, !autoHideToolbar || !model.isFullScreen || captured {
            model.toolbarRevealed = false
        }
    }

    /// All input is handled here, never by the video subview.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    private var liveView: NSView?

    /// Shows (or removes) the WebRTC video view, fitted to the video's aspect ratio.
    func setLiveView(_ view: NSView?, videoSize: CGSize) {
        if view !== liveView {
            liveView?.removeFromSuperview()
            liveView = view
            if let view {
                view.autoresizingMask = []
                addSubview(view)
            }
        }
        liveView?.frame = videoRect()
    }

    // MARK: State from SwiftUI

    func display(frame: CGImage?) {
        videoLayer.contents = frame
    }

    func apply(mouseMode: MouseMode, captured: Bool, onInactivePort: Bool) {
        self.mouseMode = mouseMode
        self.onInactivePort = onInactivePort
        if onInactivePort, !captured { showCursor() }
        if captured != self.captured { setCaptured(captured) }
        if mouseMode == .absolute, self.captured { setCaptured(false) }
    }

    // MARK: Window and focus

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        observedTitlebar = nil
        guard let window else {
            model.windowIsKey(false)
            releaseEverything()
            return
        }
        NotificationCenter.default.addObserver(self, selector: #selector(windowLostFocus),
                                               name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(windowLostFocus),
                                               name: NSApplication.didResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(fullScreenChanged(_:)),
                                               name: NSWindow.didEnterFullScreenNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(fullScreenChanged(_:)),
                                               name: NSWindow.willExitFullScreenNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(fullScreenSettled),
                                               name: NSWindow.didEnterFullScreenNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(fullScreenSettled),
                                               name: NSWindow.didExitFullScreenNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(fullScreenSettled),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyWindowChanged(_:)),
                                               name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(keyWindowChanged(_:)),
                                               name: NSWindow.didResignKeyNotification, object: window)
        model.isFullScreen = window.styleMask.contains(.fullScreen)
        observeTitlebar()
        remeasureSoon()
        needsLayout = true
        model.windowIsKey(window.isKeyWindow)
        window.makeFirstResponder(self)
        startMoveTimer()
    }

    @objc private func windowLostFocus() {
        releaseEverything()
    }

    @objc private func keyWindowChanged(_ note: Notification) {
        model.windowIsKey(note.name == NSWindow.didBecomeKeyNotification)
    }

    @objc private func fullScreenChanged(_ note: Notification) {
        model.isFullScreen = note.name == NSWindow.didEnterFullScreenNotification
        model.toolbarRevealed = false
        updateTitlebarPassThrough()
    }

    /// The toolbar changes windows on the way in and out of full screen.
    @objc private func fullScreenSettled() {
        remeasureSoon()
        needsLayout = true
    }

    override func resignFirstResponder() -> Bool {
        releaseEverything()
        return super.resignFirstResponder()
    }

    /// Releases held keys and buttons on the remote machine and frees the cursor,
    /// so nothing stays stuck down when the console loses focus.
    func releaseEverything() {
        releaseKeys()
        for button in pressedButtons { model.mouseButton(button, down: false) }
        pressedButtons.removeAll()
        if captured { setCaptured(false) }
        showCursor()
    }

    /// Releases every key held on the remote machine, including modifiers.
    func releaseKeys() {
        for code in pressedKeys { model.key(code, down: false) }
        pressedKeys.removeAll()
        for keyCode in pressedModifiers {
            if let code = KeyMap.webCode(forMacKeyCode: keyCode) { model.key(code, down: false) }
        }
        pressedModifiers.removeAll()
    }

    // MARK: Cursor

    private func setCaptured(_ on: Bool) {
        guard on != captured else { return }
        captured = on
        if on {
            CGAssociateMouseAndMouseCursorPosition(0)
            hideCursor()
        } else {
            CGAssociateMouseAndMouseCursorPosition(1)
            showCursor()
            pendingDX = 0
            pendingDY = 0
        }
        if model.mouseCaptured != on { model.mouseCaptured = on }
    }

    private func hideCursor() {
        if !cursorHidden { NSCursor.hide(); cursorHidden = true }
    }

    private func showCursor() {
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        if mouseMode == .absolute, !onInactivePort, videoRect().contains(convert(event.locationInWindow, from: nil)) { hideCursor() }
    }

    override func mouseExited(with event: NSEvent) {
        if !captured { showCursor() }
    }

    // MARK: Geometry

    /// The rectangle the video occupies inside this view (aspect fit).
    private func videoRect() -> CGRect {
        let size = model.videoSize
        let area = contentRect
        guard size.width > 0, size.height > 0, area.width > 0, area.height > 0 else { return .zero }
        return AVMakeRect(aspectRatio: size, insideRect: area)
    }

    /// Converts an event location to video pixels (origin top-left).
    private func videoPoint(for event: NSEvent) -> CGPoint? {
        let rect = videoRect()
        guard rect.width > 0 else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let size = model.videoSize
        return CGPoint(x: (p.x - rect.minX) / rect.width * size.width,
                       y: (p.y - rect.minY) / rect.height * size.height)
    }

    // MARK: Mouse

    private func startMoveTimer() {
        moveTimer?.invalidate()
        let timer = Timer(timeInterval: 0.01, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushMovement() }
        }
        RunLoop.main.add(timer, forMode: .common)
        moveTimer = timer
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            moveTimer?.invalidate()
            moveTimer = nil
        }
    }

    private func flushMovement() {
        revealTicks += 1
        if revealTicks >= 5 { revealTicks = 0; pollToolbarReveal() }
        if let point = pendingMove {
            pendingMove = nil
            model.mouseMove(toVideoPoint: point)
        }
        let dx = Int(pendingDX.rounded(.towardZero)), dy = Int(pendingDY.rounded(.towardZero))
        if dx != 0 || dy != 0 {
            pendingDX -= Double(dx)
            pendingDY -= Double(dy)
            model.mouseRelative(dx: dx, dy: dy)
        }
    }

    private func handleMove(_ event: NSEvent) {
        updateToolbarReveal(for: event)
        // Backstop for toolbar moves AppKit doesn't announce.
        if wantedTopInset() != topInset { needsLayout = true }
        if mouseMode == .relative {
            guard captured else { return }
            pendingDX += event.deltaX
            pendingDY += event.deltaY
        } else if let point = videoPoint(for: event) {
            pendingMove = point
            if !onInactivePort, videoRect().contains(convert(event.locationInWindow, from: nil)) { hideCursor() } else { showCursor() }
        }
    }

    private func handleButton(_ button: MouseButton, down: Bool, event: NSEvent) {
        window?.makeFirstResponder(self)
        if mouseMode == .relative, !captured {
            // The first click only captures the cursor, but not while the
            // Switch shows another machine.
            if down, !onInactivePort { setCaptured(true) }
            return
        }
        if mouseMode == .absolute, let point = videoPoint(for: event) {
            pendingMove = point
        }
        flushMovement()
        if down { pressedButtons.insert(button) } else { pressedButtons.remove(button) }
        model.mouseButton(button, down: down)
    }

    private func otherButton(_ event: NSEvent) -> MouseButton? {
        switch event.buttonNumber {
        case 2: return .middle
        case 3: return .up
        case 4: return .down
        default: return nil
        }
    }

    override func mouseMoved(with event: NSEvent) { handleMove(event) }
    override func mouseDragged(with event: NSEvent) { handleMove(event) }
    override func rightMouseDragged(with event: NSEvent) { handleMove(event) }
    override func otherMouseDragged(with event: NSEvent) { handleMove(event) }

    override func mouseDown(with event: NSEvent) { handleButton(.left, down: true, event: event) }
    override func mouseUp(with event: NSEvent) { handleButton(.left, down: false, event: event) }
    override func rightMouseDown(with event: NSEvent) { handleButton(.right, down: true, event: event) }
    override func rightMouseUp(with event: NSEvent) { handleButton(.right, down: false, event: event) }
    override func otherMouseDown(with event: NSEvent) {
        if let button = otherButton(event) { handleButton(button, down: true, event: event) }
    }
    override func otherMouseUp(with event: NSEvent) {
        if let button = otherButton(event) { handleButton(button, down: false, event: event) }
    }

    override func scrollWheel(with event: NSEvent) {
        if mouseMode == .relative, !captured { return }
        var stepsX = 0, stepsY = 0
        if event.hasPreciseScrollingDeltas {
            // Trackpad: turn smooth scrolling into discrete wheel steps.
            scrollX += event.scrollingDeltaX
            scrollY += event.scrollingDeltaY
            stepsX = Int((scrollX / scrollStep).rounded(.towardZero))
            stepsY = Int((scrollY / scrollStep).rounded(.towardZero))
            scrollX -= Double(stepsX) * scrollStep
            scrollY -= Double(stepsY) * scrollStep
            if event.phase == .ended || event.momentumPhase == .ended { scrollX = 0; scrollY = 0 }
        } else {
            stepsX = event.scrollingDeltaX == 0 ? 0 : (event.scrollingDeltaX > 0 ? 1 : -1)
            stepsY = event.scrollingDeltaY == 0 ? 0 : (event.scrollingDeltaY > 0 ? 1 : -1)
        }
        // kvmd: positive y scrolls up, positive x scrolls left, matching AppKit's deltas.
        model.mouseWheel(dx: max(-1, min(1, stepsX)) * scrollRate, dy: max(-1, min(1, stepsY)) * scrollRate)
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        guard let code = KeyMap.webCode(forMacKeyCode: event.keyCode) else { return }
        // Key repeat is left to the remote machine, which repeats while the key is held.
        if event.isARepeat { return }
        pressedKeys.insert(code)
        model.key(code, down: true)
    }

    override func keyUp(with event: NSEvent) {
        guard let code = KeyMap.webCode(forMacKeyCode: event.keyCode) else { return }
        pressedKeys.remove(code)
        model.key(code, down: false)
    }

    /// Sends Command shortcuts (Cmd+C, Cmd+Q, ...) to the remote machine
    /// instead of letting the app's menu handle them.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown else { return false }
        // Keep Ctrl+Cmd+F (full screen) for the Mac.
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Also the app's other Control+Command shortcuts: T (toolbar in full screen), Delete
        // (Ctrl+Alt+Del), M (mouse mode), I (virtual media) and R (reconnect).
        if flags.contains([.command, .control]), [3, 17, 51, 46, 34, 15].contains(event.keyCode) { return false }
        // Option+Cmd+V types the Mac clipboard on the remote machine; with Shift, formatted for code editors.
        let pasteFlags = flags.subtracting([.capsLock, .numericPad, .function])
        if pasteFlags == [.command, .option] || pasteFlags == [.command, .option, .shift], event.keyCode == 9 {
            if !event.isARepeat {
                // Let go of the modifiers on the remote first, or they'd modify the typed text.
                releaseKeys()
                model.pasteClipboard(pasteFlags.contains(.shift) ? .formatted : .plain)
            }
            return true
        }
        // AppKit doesn't deliver keyUp while Command is held, so tap the key.
        if let code = KeyMap.webCode(forMacKeyCode: event.keyCode), !event.isARepeat {
            model.key(code, down: true)
            model.key(code, down: false)
        }
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        let keyCode = event.keyCode
        guard let code = KeyMap.webCode(forMacKeyCode: keyCode) else { return }

        if keyCode == KeyMap.capsLockKeyCode {
            // macOS reports Caps Lock as a toggle; the remote wants a tap.
            model.key(code, down: true)
            model.key(code, down: false)
            return
        }
        guard KeyMap.modifierKeyCodes.contains(keyCode) else { return }

        if pressedModifiers.contains(keyCode) {
            pressedModifiers.remove(keyCode)
            model.key(code, down: false)
        } else if event.modifierFlags.contains(Self.flag(for: keyCode)) {
            pressedModifiers.insert(keyCode)
            model.key(code, down: true)
            // Control+Option releases a captured mouse.
            if captured, Self.isControl(keyCode) || Self.isOption(keyCode),
               pressedModifiers.contains(where: Self.isControl), pressedModifiers.contains(where: Self.isOption) {
                releaseEverything()
            }
        }
    }

    private static func isControl(_ keyCode: UInt16) -> Bool { keyCode == 59 || keyCode == 62 }
    private static func isOption(_ keyCode: UInt16) -> Bool { keyCode == 58 || keyCode == 61 }

    private static func flag(for keyCode: UInt16) -> NSEvent.ModifierFlags {
        switch keyCode {
        case 56, 60: return .shift
        case 59, 62: return .control
        case 58, 61: return .option
        default: return .command
        }
    }
}
