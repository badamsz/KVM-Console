import AppKit
import Foundation
import Observation
import KVMKit

/// How the console receives video.
enum VideoMode: String, CaseIterable, Identifiable {
    /// H.264 video and audio over WebRTC. Sharper motion and far less bandwidth.
    case h264
    /// A stream of JPEG images. Works everywhere, no audio.
    case mjpeg

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .h264: return "H.264 (WebRTC)"
        case .mjpeg: return "MJPEG"
        }
    }
}

/// Console preferences shared by all console windows.
enum ConsolePreferences {
    private static let videoModeKey = "console.videoMode"
    private static let volumeKey = "console.volume"
    private static let mutedKey = "console.muted"
    /// Whether the toolbar auto-hides while a console is in full screen, sliding in from the top edge. Off (toolbar stays) unless turned on.
    static let hideToolbarInFullScreenKey = "console.hideToolbarInFullScreen"

    static var videoMode: VideoMode {
        get { VideoMode(rawValue: UserDefaults.standard.string(forKey: videoModeKey) ?? "") ?? .h264 }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: videoModeKey) }
    }

    static var volume: Double {
        get { UserDefaults.standard.object(forKey: volumeKey) as? Double ?? 1 }
        set { UserDefaults.standard.set(newValue, forKey: volumeKey) }
    }

    static var muted: Bool {
        get { UserDefaults.standard.bool(forKey: mutedKey) }
        set { UserDefaults.standard.set(newValue, forKey: mutedKey) }
    }
}

/// Drives one console window: keeps the kvmd session socket open (which
/// also keeps the video streamer running), reads video frames, and sends
/// keyboard and mouse input.
@MainActor
@Observable
final class ConsoleModel {
    enum State: Equatable {
        case connecting
        case live
        /// Connected, but the remote machine is sending no video.
        case noSignal
        case failed(String)
    }

    let selection: TargetSelection
    var state: State = .connecting
    /// The latest video frame.
    private(set) var frame: CGImage?
    private(set) var videoSize: CGSize = .zero
    private(set) var fps: Int = 0
    /// True while the Mac cursor is captured for relative mouse mode.
    var mouseCaptured = false
    /// True while this console's window is in full screen.
    var isFullScreen = false
    /// True while the auto-hiding full-screen toolbar has slid in (pointer at the top edge).
    var toolbarRevealed = false
    /// Shows the virtual media panel over this console.
    var showingMedia = false
    /// Shows the editor for the user's own key combinations.
    var showingKeyCombos = false

    /// The mode the user asked for.
    private(set) var videoMode = ConsolePreferences.videoMode
    /// The mode in use right now; differs from `videoMode` after a fallback.
    var activeVideoMode: VideoMode = .mjpeg
    /// What the frames shown in `.mjpeg` mode are decoded from: "MJPEG", or
    /// "H.264" for a NanoKVM that only streams H.264.
    var frameCodec = "MJPEG"
    /// Set when H.264 was requested but the console fell back to MJPEG, or
    /// when a NanoKVM's H.265 stream fell back to H.264.
    var fallbackReason: String?
    /// True while connected to a NanoKVM that streams H.264/H.265 directly
    /// (NanoKVM Go), whose codec and encoder settings can be chosen.
    var directVideo = false
    /// H.265 showed no picture on this connection; use H.264 until reconnect.
    var h265Unavailable = false
    /// The view WebRTC draws into, while H.264 is active.
    private(set) var webRTCView: NSView?
    /// Whether this PiKVM offers audio (only known in H.264 mode).
    private(set) var audioAvailable = false
    /// Whether the PiKVM can take this Mac's microphone or camera (H.264 mode only).
    private(set) var micAvailable = false
    private(set) var cameraAvailable = false
    /// True while an app on the remote machine has the PiKVM's webcam open.
    private(set) var cameraInUse = false
    /// What the user asked to send. Off whenever a console opens.
    private(set) var sendMic = false
    private(set) var sendCamera = false
    /// What is actually being sent right now.
    private(set) var sendingMic = false
    private(set) var sendingCamera = false
    var volume = ConsolePreferences.volume {
        didSet { ConsolePreferences.volume = volume; webRTC?.volume = volume; local?.capture.volume = muted ? 0 : Float(volume) }
    }
    var muted = ConsolePreferences.muted {
        didSet { ConsolePreferences.muted = muted; webRTC?.muted = muted || audioHeld; local?.capture.volume = muted ? 0 : Float(volume) }
    }

    struct PasteProgress: Equatable {
        let typed: Int
        let total: Int
    }

    /// Set while pasted text is being typed.
    var pasteProgress: PasteProgress?
    /// Clipboard text waiting for the user to confirm.
    var pendingPaste: String?
    /// How `pendingPaste` will be typed.
    var pendingPasteMode: PasteMode = .plain
    /// The remote machine's select-to-line-start shortcut, for formatted
    /// paste. Shared by all consoles.
    var lineStartKey = LineStartKey(rawValue: UserDefaults.standard.string(forKey: "console.lineStartKey") ?? "") ?? .home {
        didSet { UserDefaults.standard.set(lineStartKey.rawValue, forKey: "console.lineStartKey") }
    }
    /// How fast pasted text is typed. Shared by all consoles.
    var typingRate = TypingRate(rawValue: UserDefaults.standard.string(forKey: "console.typingRate") ?? "") ?? .normal {
        didSet { UserDefaults.standard.set(typingRate.rawValue, forKey: "console.typingRate") }
    }
    var pasteTask: Task<Void, Never>?
    /// Presses the steps of a key sequence from the Send Keys menu.
    private var keySequenceTask: Task<Void, Never>?

    weak var app: AppModel?
    var socket: URLSessionWebSocketTask?
    private var streamer: MJPEGStreamer?
    private var webRTC: WebRTCStream?
    private var webRTCUp = false
    private var webRTCWatchdog: Task<Void, Never>?
    /// H.264 failed on this connection, so don't retry it until the user asks.
    private var h264Unavailable = false
    private var runTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var frameCount = 0
    private var fpsWindowStart = Date()
    var generation = 0
    /// Where keyboard, mouse and paste go while connected.
    var input: (any ConsoleInput)?
    /// Set while connected to a Sipeed NanoKVM, which takes standard HID
    /// reports instead of kvmd's key names. See `ConsoleModel+NanoKVM.swift`.
    var nano: NanoKVMConsoleLink?
    /// Set while showing an Openterface plugged into this Mac. See `ConsoleModel+Openterface.swift`.
    var local: OpenterfaceConsoleLink?
    /// Where a KVM-GO's microSD card is connected; nil when there's no card switch.
    var sdCardSide: CH9329.SDCardSide?

    init(selection: TargetSelection, app: AppModel) {
        self.selection = selection
        self.app = app
    }

    var device: Device? { app?.device(selection.deviceID) }
    var target: Target? { device?.targets.first { $0.id == selection.targetID } }

    /// Whether the user can pick between H.264 and MJPEG. Sipeed devices
    /// offer only one: MJPEG on the NanoKVM and Pro, H.264 on the Go.
    var canChooseVideoMode: Bool { device?.family.supportsVideoModeChoice ?? false }
    var mouseMode: MouseMode { target?.mouseMode ?? .absolute }

    // MARK: Inactive Switch port

    /// True while the machine sits behind a PiKVM Switch port that isn't the
    /// active one. The PiKVM's video, audio, keyboard and mouse all belong to
    /// the active port's machine then, so the window hides the video and
    /// holds back input instead of showing or typing into the wrong machine.
    var onInactivePort: Bool {
        guard let app, let target else { return false }
        return app.session(for: selection.deviceID).isOnInactivePort(target)
    }

    /// Mutes the remote audio while it belongs to another machine.
    private var audioHeld = false

    /// Called when the Switch changes to or away from this machine's port.
    func inactivePortChanged(_ inactive: Bool) {
        audioHeld = inactive
        webRTC?.muted = muted || inactive
        if inactive {
            mouseCaptured = false
            pasteTask?.cancel()
            keySequenceTask?.cancel()
            keySequenceTask = nil
        }
    }

    // MARK: Lifecycle

    func start() {
        guard runTask == nil else { return }
        runTask = Task { [weak self] in
            var backoff: UInt64 = 1
            while !Task.isCancelled {
                guard let self else { return }
                let ranCleanly = await self.runOnce()
                if Task.isCancelled { return }
                backoff = ranCleanly ? 1 : min(backoff * 2, 15)
                try? await Task.sleep(nanoseconds: backoff * 1_000_000_000)
            }
        }
    }

    func stop() {
        pasteTask?.cancel()
        keySequenceTask?.cancel()
        runTask?.cancel()
        runTask = nil
        teardown()
    }

    func teardown() {
        generation += 1
        input = nil
        nano?.stop()
        nano = nil
        local?.stop()
        local = nil
        sdCardSide = nil
        pingTask?.cancel()
        pingTask = nil
        streamer?.stop()
        streamer = nil
        stopWebRTC()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
    }

    private func stopWebRTC() {
        webRTCWatchdog?.cancel()
        webRTCWatchdog = nil
        webRTC?.onEvent = nil
        webRTC?.stop()
        webRTC = nil
        webRTCView = nil
        webRTCUp = false
        audioAvailable = false
        micAvailable = false
        cameraAvailable = false
        cameraInUse = false
        sendingMic = false
        sendingCamera = false
    }

    /// Drops the connection so the run loop connects again from scratch.
    func reconnect() {
        h264Unavailable = false
        h265Unavailable = false
        fallbackReason = nil
        local?.finish(nil)
        socket?.cancel(with: .goingAway, reason: nil)
    }

    /// Called when this console's window becomes or stops being the key window.
    func windowIsKey(_ isKey: Bool) {
        if isKey {
            app?.frontConsole = self
        } else if app?.frontConsole === self {
            app?.frontConsole = nil
        }
    }

    /// Starts or stops sending this Mac's microphone and camera to the remote
    /// machine. The video reconnects briefly to apply it.
    func setPassthrough(mic: Bool, camera: Bool) {
        sendMic = mic
        sendCamera = camera
        webRTC?.setSending(mic: mic, camera: camera)
    }

    func toggleMouseMode() {
        setMouseMode(mouseMode == .relative ? .absolute : .relative)
    }

    /// Switches between H.264 and MJPEG and reconnects the video.
    func setVideoMode(_ mode: VideoMode) {
        ConsolePreferences.videoMode = mode
        videoMode = mode
        h264Unavailable = false
        fallbackReason = nil
        // Dropping the socket makes the run loop reconnect with the new mode.
        socket?.cancel(with: .goingAway, reason: nil)
    }

    /// Saves a NanoKVM's direct stream settings (codec, encoder) and
    /// reconnects so they take effect.
    func setStreamSettings(_ settings: NanoKVMStreamSettings) {
        app?.update(selection.deviceID) { $0.nanoStream = settings }
        h265Unavailable = false
        fallbackReason = nil
        socket?.cancel(with: .goingAway, reason: nil)
    }

    /// Connects and runs until the socket or stream drops.
    /// Returns true if the console was live at some point.
    private func runOnce() async -> Bool {
        guard let app, let target else {
            state = .failed("This machine is no longer configured.")
            return false
        }
        if frame == nil, webRTCView == nil { state = .connecting }
        let session = app.session(for: selection.deviceID)
        await session.connectIfNeeded()
        switch session.backend {
        case let nano as NanoKVMBackend:
            return await runNanoKVMOnce(nano.client)
        case let openterface as OpenterfaceBackend:
            return await runOpenterfaceOnce(openterface.unit)
        case let pikvm as PiKVMBackend:
            return await runPiKVMOnce(pikvm.client, session: session, target: target)
        default:
            if case .failed(let message) = session.status { state = .failed(message) }
            return false
        }
    }

    /// Connects to a PiKVM's session socket and runs until it drops.
    private func runPiKVMOnce(_ client: KVMDClient, session: DeviceSession, target: Target) async -> Bool {

        do {
            // Select this machine's switch port and apply its saved mouse mode.
            try await session.activate(target)
        } catch {
            state = .failed(error.localizedDescription)
            return false
        }

        generation += 1
        let gen = generation
        var wasLive = false
        do {
            let socket = try client.consoleSocket()
            self.socket = socket
            input = KVMDConsoleInput(socket: socket, client: client)
            socket.resume()

            pingTask = Task { [weak socket] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard let socket else { return }
                    try? await socket.send(.data(HIDMessage.ping))
                }
            }

            // kvmd starts the streamer once a stream=1 socket exists; give it a moment.
            try? await Task.sleep(nanoseconds: 500_000_000)
            if videoMode == .h264, !h264Unavailable {
                startWebRTC(client: client, generation: gen)
            } else {
                startStream(client: client, generation: gen)
            }

            // Drain the socket; it ends (throws) when the connection drops.
            while !Task.isCancelled {
                let message = try await socket.receive()
                if state == .live || state == .noSignal { wasLive = true }
                if case .string(let text) = message,
                   let event = try? JSONDecoder().decode(KVMDEvent.self, from: Data(text.utf8)),
                   let online = event.streamerSourceOnline {
                    sourceOnline(online)
                }
            }
        } catch {
            if !Task.isCancelled, !wasLive {
                state = .failed(error.localizedDescription)
            }
        }
        if state == .live || state == .noSignal { wasLive = true }
        teardown()
        if !Task.isCancelled { state = .connecting }
        return wasLive
    }

    // MARK: H.264 (WebRTC)

    private func startWebRTC(client: KVMDClient, generation gen: Int) {
        guard gen == generation else { return }
        activeVideoMode = .h264
        frame = nil
        let stream = WebRTCStream()
        stream.volume = volume
        stream.muted = muted || audioHeld
        stream.onEvent = { [weak self] event in
            self?.handleWebRTC(event, client: client, generation: gen)
        }
        webRTC = stream
        webRTCView = stream.videoView
        stream.start(client: client, wantAudio: true, sendMic: sendMic, sendCamera: sendCamera)

        // If the media connection never comes up, use MJPEG instead.
        webRTCWatchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled, let self, gen == self.generation, !self.webRTCUp else { return }
            self.fallBackToMJPEG("H.264 didn't connect.", client: client, generation: gen)
        }
    }

    private func handleWebRTC(_ event: WebRTCStream.Event, client: KVMDClient, generation gen: Int) {
        guard gen == generation else { return }
        switch event {
        case .connected:
            webRTCUp = true
            webRTCWatchdog?.cancel()
            if videoSize != .zero, state == .connecting { state = .live }
        case .videoSize(let size):
            guard size.width > 0, size.height > 0 else { return }
            videoSize = size
            if state != .noSignal { state = .live }
        case .audioAvailable(let available):
            audioAvailable = available
        case .passthrough(let mic, let camera, let inUse):
            micAvailable = mic
            cameraAvailable = camera
            cameraInUse = inUse
        case .sending(let mic, let camera):
            sendingMic = mic
            sendingCamera = camera
        case .notice(let message):
            app?.lastError = message
        case .ended(let error):
            if webRTCUp {
                // It was working: reconnect the whole session.
                socket?.cancel(with: .goingAway, reason: nil)
            } else {
                fallBackToMJPEG(error ?? "H.264 isn't available on this PiKVM.", client: client, generation: gen)
            }
        }
    }

    private func fallBackToMJPEG(_ reason: String, client: KVMDClient, generation gen: Int) {
        guard gen == generation else { return }
        stopWebRTC()
        h264Unavailable = true
        fallbackReason = reason
        startStream(client: client, generation: gen)
    }

    // MARK: MJPEG

    private func startStream(client: KVMDClient, generation gen: Int) {
        guard gen == generation else { return }
        activeVideoMode = .mjpeg
        frameCodec = "MJPEG"
        streamer?.stop()
        streamer = try? MJPEGStreamer(client: client, onFrame: { [weak self] data in
            guard let image = ConsoleModel.decode(data) else { return }
            Task { @MainActor [weak self] in self?.receive(image, generation: gen) }
        }, onEnd: { [weak self] error in
            Task { @MainActor [weak self] in self?.streamEnded(error, client: client, generation: gen) }
        })
        streamer?.start()
    }

    nonisolated static func decode(_ jpeg: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// Shows video drawn by a view of its own (an Openterface's capture preview).
    func showLocalVideo(_ view: NSView, size: CGSize, fps: Int, codec: String, audio: Bool) {
        activeVideoMode = .mjpeg
        frameCodec = codec
        frame = nil
        webRTCView = view
        videoSize = size
        self.fps = fps
        audioAvailable = audio
    }

    func receive(_ image: CGImage, generation gen: Int) {
        guard gen == generation else { return }
        frame = image
        let size = CGSize(width: image.width, height: image.height)
        if size != videoSize { videoSize = size }
        if state != .live { state = .live }
        frameCount += 1
        let elapsed = Date().timeIntervalSince(fpsWindowStart)
        if elapsed >= 1 {
            fps = Int((Double(frameCount) / elapsed).rounded())
            frameCount = 0
            fpsWindowStart = Date()
        }
    }

    /// kvmd reports whether the capture source has a signal. Without one
    /// the streamer sends no frames at all.
    func sourceOnline(_ online: Bool) {
        if !online {
            frame = nil
            fps = 0
            state = .noSignal
        } else if state == .noSignal {
            if activeVideoMode == .h264 {
                // WebRTC keeps its connection; frames simply resume.
                state = (webRTCUp && videoSize != .zero) ? .live : .connecting
            } else {
                state = frame == nil ? .connecting : .live
            }
        }
    }

    /// The video stream closed while the session socket is still up, e.g.
    /// the streamer wasn't ready yet or restarted for a new video mode.
    /// Retry the stream alone; a lost connection is handled by the socket.
    private func streamEnded(_ error: Error?, client: KVMDClient, generation gen: Int) {
        guard gen == generation else { return }
        if let kvmdError = error as? KVMDError, case .unauthorized = kvmdError {
            state = .failed(KVMDError.unauthorized.localizedDescription)
            socket?.cancel(with: .goingAway, reason: nil)
            return
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self?.startStream(client: client, generation: gen)
        }
    }

    // MARK: Input

    // Key and button releases always go through, so nothing stays held
    // down on the machine that was showing when the Switch changed over.

    func key(_ code: String, down: Bool) {
        if down, onInactivePort { return }
        input?.key(code, down: down)
    }

    func mouseButton(_ button: MouseButton, down: Bool) {
        if down, onInactivePort { return }
        input?.mouseButton(button, down: down, mode: mouseMode)
    }

    /// `point` is in video pixels with the origin at the top-left.
    func mouseMove(toVideoPoint point: CGPoint) {
        guard !onInactivePort else { return }
        input?.mouseMove(toVideoPoint: point, videoSize: videoSize)
    }

    func mouseRelative(dx: Int, dy: Int) {
        guard !onInactivePort else { return }
        input?.mouseRelative(dx: dx, dy: dy)
    }

    func mouseWheel(dx: Int, dy: Int) {
        guard dx != 0 || dy != 0, !onInactivePort else { return }
        input?.mouseWheel(dx: dx, dy: dy, mode: mouseMode)
    }

    // MARK: Paste

    /// Reads the Mac clipboard and types it on the remote machine. Long or
    /// multi-line text is held in `pendingPaste` for confirmation first.
    /// `.formatted` is for code editors that indent new lines themselves.
    func pasteClipboard(_ mode: PasteMode = .plain) {
        guard pasteProgress == nil else { return }
        guard let raw = NSPasteboard.general.string(forType: .string) else {
            app?.lastError = "The clipboard has no text to paste."
            return
        }
        let text = TextPaste.normalize(raw)
        guard !text.isEmpty else {
            app?.lastError = "The clipboard has no text to paste."
            return
        }
        if text.count > 200 || text.contains("\n") {
            pendingPasteMode = mode
            pendingPaste = text
        } else {
            typeText(text, mode: mode)
        }
    }

    /// Types `text` on the remote machine at the chosen typing rate.
    func typeText(_ text: String, mode: PasteMode = .plain) {
        pendingPaste = nil
        guard pasteProgress == nil, !onInactivePort, let input else { return }
        let steps = TextPaste.steps(text, mode: mode)
        let total = text.count
        let rate = typingRate
        let lineStart = lineStartKey
        pasteProgress = PasteProgress(typed: 0, total: total)
        pasteTask = Task { [weak self] in
            var typed = 0
            var skipped = 0
            do {
                skipped = try await ConsoleModel.run(steps, on: input, rate: rate, lineStart: lineStart) { count in
                    typed = count
                    self?.pasteProgress = PasteProgress(typed: count, total: total)
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled {
                    self?.app?.lastError = "Paste stopped after \(typed) of \(total) characters: \(error.localizedDescription)"
                }
            }
            if skipped > 0 {
                let note = "\(skipped) character\(skipped == 1 ? "" : "s") couldn't be typed. " + input.pasteLimitation
                self?.app?.lastError = note.trimmingCharacters(in: .whitespaces)
            }
            self?.pasteProgress = nil
            self?.pasteTask = nil
        }
    }

    /// Types `text` and returns when it's done, for the MCP server. Shows the
    /// same progress as a paste. Returns how many characters couldn't be typed.
    func typeTextAndWait(_ text: String, mode: PasteMode = .plain) async throws -> (skipped: Int, limitation: String) {
        guard pasteProgress == nil else { throw KVMDError.api("Text is already being typed on this machine. Try again when it's done.") }
        guard let input else { throw KVMDError.api("The console isn't connected.") }
        let total = text.count
        pasteProgress = PasteProgress(typed: 0, total: total)
        defer { pasteProgress = nil }
        let skipped = try await ConsoleModel.run(TextPaste.steps(text, mode: mode), on: input, rate: typingRate, lineStart: lineStartKey) { count in
            self.pasteProgress = PasteProgress(typed: count, total: total)
        }
        return (skipped, input.pasteLimitation)
    }

    /// Types the steps of a paste, calling `progress` with the number of
    /// characters typed so far. Returns how many couldn't be typed.
    private static func run(_ steps: [PasteStep], on input: any ConsoleInput, rate: TypingRate, lineStart: LineStartKey,
                            progress: (Int) -> Void) async throws -> Int {
        var typed = 0
        var skipped = 0
        // Every backend returns once its text is typed, but give the device a
        // moment between typed text and separate key presses so they stay in order.
        let settle = UInt64(max(rate.delay * 2, 0.03) * 1_000_000_000)
        for step in steps {
            switch step {
            case .text(let text):
                for piece in input.pastePieces(text) {
                    try Task.checkCancellation()
                    skipped += try await input.type(piece, rate: rate)
                    typed += piece.count
                    progress(typed)
                }
            case .clearLine:
                // Type a character so the line isn't blank, select back to the
                // start of the line (twice, for editors where the first press
                // stops at the indent), and delete the selection.
                try Task.checkCancellation()
                _ = try await input.type(TextPaste.lineSentinel, rate: rate)
                for combo in [lineStart.selectCombo, lineStart.selectCombo, ["Backspace"]] {
                    try await Task.sleep(nanoseconds: settle)
                    input.combo(combo)
                }
                try await Task.sleep(nanoseconds: settle)
            }
        }
        return skipped
    }

    /// Stops a paste in progress. Characters already sent to the device
    /// (up to one small piece) are still typed.
    func cancelPaste() {
        pasteTask?.cancel()
    }

    /// Presses the keys in order, then releases them in reverse.
    func sendCombo(_ codes: [String]) {
        guard !onInactivePort else { return }
        input?.combo(codes)
    }

    /// Sends a combination from the Send Keys menu. A sequence presses its
    /// steps one after another with the item's delay between them; sending
    /// another item stops a sequence still in progress.
    func send(_ item: KeyComboItem) {
        let steps: [[String]]
        do { steps = try item.steps() } catch {
            app?.lastError = "\(item.menuTitle): \(error.localizedDescription)"
            return
        }
        keySequenceTask?.cancel()
        keySequenceTask = nil
        guard let first = steps.first else { return }
        sendCombo(first)
        guard steps.count > 1 else { return }
        let delay = UInt64(item.clampedStepDelay * 1_000_000_000)
        keySequenceTask = Task { [weak self] in
            for step in steps.dropFirst() {
                do { try await Task.sleep(nanoseconds: delay) } catch { return }
                guard let self, self.input != nil else { return }
                self.sendCombo(step)
            }
        }
    }

    /// Resets the device's keyboard and mouse, for stuck keys or input that
    /// stopped reaching the machine.
    func resetHID() {
        guard let app else { return }
        let session = app.session(for: selection.deviceID)
        Task {
            do { try await session.resetHID() } catch { app.lastError = "Reset HID failed: \(error.localizedDescription)" }
        }
    }

    func setMouseMode(_ mode: MouseMode) {
        guard let app else { return }
        app.setMouseMode(mode, deviceID: selection.deviceID, targetID: selection.targetID)
        if mode == .absolute { mouseCaptured = false }
        let session = app.session(for: selection.deviceID)
        Task {
            do { try await session.applyMouseMode(mode) } catch { app.lastError = error.localizedDescription }
        }
    }
}
