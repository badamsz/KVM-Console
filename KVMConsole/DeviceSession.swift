import AppKit
import AVFoundation
import Foundation
import Observation
import KVMKit

/// A live connection to one device. It holds the device's observable state
/// (ATX, HID, Switch, virtual media, previews) and applies the selected
/// machine's saved settings. Everything specific to a kind of device lives
/// in its `DeviceBackend`; see `Backends/`.
@MainActor
@Observable
final class DeviceSession {
    enum Status: Equatable {
        case idle
        case connecting
        case connected(endpointLabel: String, host: String)
        case failed(String)
    }

    let deviceID: UUID
    private(set) var status: Status = .idle
    /// The connected device, or nil while not connected.
    private(set) var backend: (any DeviceBackend)?
    private(set) var atx: ATXState?
    private(set) var hid: HIDState?
    private(set) var switchState: SwitchState?
    /// The device's virtual drive and stored images.
    private(set) var msd: MSDState?
    /// An image upload started from this app.
    private(set) var upload: MediaUpload?
    /// The latest screen preview of each machine, by target id.
    private(set) var previews: [UUID: ScreenPreview] = [:]
    private(set) var previewsLoading: Set<UUID> = []
    /// The machine whose Switch port is being made active, for a spinner in the sidebar.
    private(set) var switchingTo: UUID?
    /// A download the device is making from a URL, while one runs.
    private(set) var download: NanoKVMDownloadStatus?

    struct ScreenPreview {
        var image: NSImage?
        var date: Date?
        var error: String?
    }

    /// The last virtual media problem, shown in the media panel.
    var mediaError: String?

    struct MediaUpload: Equatable {
        let name: String
        var sent: Int64
        var total: Int64
    }

    private weak var model: AppModel?
    private var changeTask: Task<Void, Never>?
    private var uploadTask: Task<Void, Never>?
    private var downloadWatch: Task<Void, Never>?
    /// Kinds of state being read in response to device events, and what to
    /// read again once that finishes. See `requestRefresh(_:)`.
    private var refreshing: Set<RefreshKind> = []
    private var refreshAgain: [RefreshKind: DeviceStateChange] = [:]
    /// Numbers each read so a slow, older read never overwrites a newer one.
    private var readsStarted: [RefreshKind: Int] = [:]
    private var readsApplied: [RefreshKind: Int] = [:]

    private enum RefreshKind: Hashable {
        case atx, hid, switchPorts, media

        init(_ change: DeviceStateChange) {
            switch change {
            case .atx: self = .atx
            case .hid: self = .hid
            case .switchPorts: self = .switchPorts
            case .media: self = .media
            }
        }
    }

    init(deviceID: UUID, model: AppModel) {
        self.deviceID = deviceID
        self.model = model
    }

    // MARK: Backend shortcuts

    /// The kvmd client, while connected to a PiKVM.
    var client: KVMDClient? { (backend as? PiKVMBackend)?.client }
    /// The NanoKVM client, while connected to a Sipeed device.
    var nanoClient: NanoKVMClient? { (backend as? NanoKVMBackend)?.client }
    /// The Openterface this device stands for, while it is plugged in.
    var localUnit: OpenterfaceUnit? { (backend as? OpenterfaceBackend)?.unit }
    /// The device's download-from-URL support, when it has one.
    var downloader: (any URLImageDownloading)? { backend as? any URLImageDownloading }

    var isConnected: Bool { backend != nil }
    /// Whether images can be uploaded from this Mac.
    var supportsImageUpload: Bool { backend?.canUploadImages ?? false }
    /// Whether the device can download images from a URL itself.
    var supportsURLDownload: Bool { downloader != nil }
    /// Versions and names for the detail page.
    var infoRows: [(label: String, value: String)] { backend?.infoRows ?? [] }

    // MARK: Connecting

    func connectIfNeeded() async {
        switch status {
        case .idle, .failed: await connect()
        default: break
        }
    }

    func connect() async {
        guard let model, let device = model.device(deviceID) else { return }
        disconnect()
        status = .connecting
        do {
            let connected = try await DeviceBackends.connect(to: device, app: model)
            learnCertificate(sha256: connected.certificateSHA256, trustedByCA: connected.trustedByCA)
            let backend = connected.backend
            self.backend = backend
            status = .connected(endpointLabel: backend.endpointLabel, host: backend.host)
            await refreshAll()
            follow(backend)
            if let downloader, let status = try? await downloader.downloadStatus(), status.inProgress {
                download = status
                watchDownload()
            }
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    /// Trust on first use: remembers the certificate the first connection saw.
    private func learnCertificate(sha256: String?, trustedByCA: Bool?) {
        guard let model, let device = model.device(deviceID) else { return }
        var learned = device
        learned.learnCertificate(sha256: sha256, trustedByCA: trustedByCA)
        if learned.certificateTrust != device.certificateTrust || learned.pinnedCertificateSHA256 != device.pinnedCertificateSHA256 {
            model.update(deviceID) { $0.learnCertificate(sha256: sha256, trustedByCA: trustedByCA) }
        }
    }

    /// The app noticed this device's Openterface being plugged in, unplugged
    /// or moved to another port.
    func usbChanged() {
        switch status {
        case .connecting: return
        case .idle where backend == nil: return
        default: Task { await connect() }
        }
    }

    func disconnect() {
        changeTask?.cancel()
        changeTask = nil
        backend?.stop()
        backend = nil
        downloadWatch?.cancel()
        downloadWatch = nil
        download = nil
        status = .idle
    }

    // MARK: State

    /// Reads what the backend reports as changed, until it stops.
    private func follow(_ backend: any DeviceBackend) {
        changeTask?.cancel()
        let changes = backend.changes
        changeTask = Task { [weak self] in
            for await change in changes {
                guard let self else { return }
                self.requestRefresh(change)
            }
        }
    }

    /// Reads one kind of state again without waiting for it. kvmd sends a
    /// "switch" event for every LED change on every port, far faster than
    /// the Switch can be read, so events that arrive during a read are folded
    /// into a single read after it. Handling them one by one used to leave
    /// the app seconds behind the Switch, showing the wrong active port.
    private func requestRefresh(_ change: DeviceStateChange) {
        let kind = RefreshKind(change)
        guard !refreshing.contains(kind) else {
            if case .media(full: false) = change, case .media(full: true)? = refreshAgain[kind] { return }
            refreshAgain[kind] = change
            return
        }
        refreshing.insert(kind)
        Task { [weak self] in
            var next: DeviceStateChange? = change
            while let current = next {
                guard let self else { return }
                await self.refresh(current)
                next = self.refreshAgain.removeValue(forKey: kind)
            }
            self?.refreshing.remove(kind)
        }
    }

    func refreshAll() async {
        await refresh(.atx)
        await refresh(.hid)
        await refresh(.switchPorts)
        await refresh(.media(full: true))
    }

    func refresh(_ change: DeviceStateChange) async {
        guard let backend else { return }
        let kind = RefreshKind(change)
        let read = (readsStarted[kind] ?? 0) + 1
        readsStarted[kind] = read
        // Only the newest read that finishes is applied.
        func isNewest() -> Bool {
            guard read > (readsApplied[kind] ?? 0), self.backend === backend else { return false }
            readsApplied[kind] = read
            return true
        }
        switch change {
        case .atx:
            let state = await backend.readATX()
            if isNewest() { atx = state }
        case .hid:
            let state = await backend.readHID()
            if isNewest() { hid = state }
        case .switchPorts:
            let state = await backend.readSwitch()
            guard isNewest() else { return }
            switchState = state
            // Port names follow the Switch. Only touch the saved device list
            // when a name or port actually changed.
            if let model, let device = model.device(deviceID), device.family.supportsSwitch {
                var synced = device
                synced.syncTargets(withSwitchPorts: state?.ports ?? [])
                if synced.targets != device.targets {
                    model.update(deviceID) { $0.syncTargets(withSwitchPorts: state?.ports ?? []) }
                }
            }
        case .media(let full):
            let state = await backend.readMedia(full: full)
            if isNewest() { msd = state }
        }
    }

    func refreshMSD() async {
        await refresh(.media(full: true))
    }

    // MARK: Actions

    /// Makes `target` the active machine (switch port) and applies its saved mouse mode.
    func activate(_ target: Target) async throws {
        guard let backend else { return }
        if let port = target.switchPort, switchState?.activePort != port {
            switchingTo = target.id
            defer { if switchingTo == target.id { switchingTo = nil } }
            try await backend.setActiveSwitchPort(port)
            await waitForActivePort(port)
        }
        try await applyMouseMode(target.mouseMode)
    }

    /// Reads the Switch until it reports `port` as active, for up to about
    /// four seconds. kvmd answers set_active before the Switch has changed
    /// over, and the event that follows can be missed, so don't rely on it
    /// to update the check mark and the console.
    private func waitForActivePort(_ port: Int) async {
        for attempt in 0..<16 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 250_000_000) }
            if Task.isCancelled { return }
            await refresh(.switchPorts)
            if switchState?.activePort == port { return }
        }
    }

    /// Whether the Switch's beacon light is blinking for a target's port.
    func beacon(for target: Target) -> Bool? {
        guard let port = target.switchPort, let beacons = switchState?.beacons, port < beacons.count else { return nil }
        return beacons[port]
    }

    func setBeacon(_ on: Bool, for target: Target) async throws {
        guard let port = target.switchPort else { return }
        try await backend?.setSwitchBeacon(port: port, on: on)
    }

    /// Whether the keyboard and mouse can be reset from this app.
    var canResetHID: Bool { hid != nil && backend?.canResetHID == true }
    /// True while a HID reset asked for here is running.
    private(set) var resettingHID = false

    /// Resets the device's keyboard and mouse, then reads their state until
    /// they come back (up to about five seconds).
    func resetHID() async throws {
        guard let backend, !resettingHID else { return }
        resettingHID = true
        defer { resettingHID = false }
        try await backend.resetHID()
        for _ in 0..<10 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            await refresh(.hid)
            if hid?.health == .working { return }
        }
    }

    func applyMouseMode(_ mode: MouseMode) async throws {
        try await backend?.applyMouseMode(mode, hid: hid)
    }

    // MARK: Switch settings

    /// Whether the Switch's port settings and EDIDs can be changed from here.
    var canEditSwitch: Bool { switchState != nil && backend?.canEditSwitch == true }

    /// Reads the Switch again: port names, settings, EDIDs and LEDs. The app
    /// also follows kvmd's events, so this is only needed if one was missed.
    func refreshSwitch() async {
        await refresh(.switchPorts)
    }

    /// The Switch's own view of a machine's port, with its settings.
    func switchPort(for target: Target) -> SwitchPortInfo? {
        target.switchPort.flatMap { switchState?.port($0) }
    }

    /// Changes a port's name, EDID, simulated display or ATX click delays on the Switch.
    func setPortParams(_ params: SwitchPortParams, for target: Target) async throws {
        guard let port = target.switchPort, let backend else { return }
        try await backend.setSwitchPortParams(port: port, params)
        await refreshSwitch()
    }

    @discardableResult
    func createEDID(name: String, hex: String) async throws -> String? {
        guard let backend else { return nil }
        let id = try await backend.createSwitchEDID(name: name, hex: hex)
        await refreshSwitch()
        return id
    }

    func changeEDID(id: String, name: String?, hex: String?) async throws {
        try await backend?.changeSwitchEDID(id: id, name: name, hex: hex)
        await refreshSwitch()
    }

    func removeEDID(id: String) async throws {
        try await backend?.removeSwitchEDID(id: id)
        await refreshSwitch()
    }

    func power(_ action: ATXPowerAction, for target: Target) async throws {
        try await backend?.power(action, switchPort: target.switchPort, poweredOn: leds(for: target)?.power)
    }

    func click(_ button: ATXButton, for target: Target) async throws {
        try await backend?.click(button, switchPort: target.switchPort)
    }

    // MARK: Screen preview

    /// Whether `target` is what the PiKVM's video shows right now. Behind a
    /// Switch that is only the active port.
    func isOnScreen(_ target: Target) -> Bool {
        target.switchPort == nil || switchState?.activePort == target.switchPort
    }

    /// True when the Switch is known to show another port than `target`'s,
    /// so its console would show (and type into) a different machine.
    /// False while the Switch hasn't been read yet.
    func isOnInactivePort(_ target: Target) -> Bool {
        guard let port = target.switchPort, let switchState else { return false }
        return switchState.activePort != port
    }

    /// The machine the Switch shows right now, for a machine behind another port.
    func activeTarget(besides target: Target) -> Target? {
        guard let active = switchState?.activePort, let device = model?.device(deviceID) else { return nil }
        return device.targets.first { $0.switchPort == active && $0.id != target.id }
    }

    /// Takes a fresh picture of the machine's screen.
    func refreshPreview(for target: Target) async {
        guard isConnected, isOnScreen(target), !previewsLoading.contains(target.id) else { return }
        previewsLoading.insert(target.id)
        defer { previewsLoading.remove(target.id) }
        do {
            guard let backend else { return }
            let image = try await backend.snapshot()
            previews[target.id] = ScreenPreview(image: image, date: Date(), error: nil)
        } catch is CancellationError {
        } catch {
            var preview = previews[target.id] ?? ScreenPreview()
            preview.error = error.localizedDescription
            previews[target.id] = preview
        }
    }

    // MARK: Virtual media

    /// Selects `image` for the virtual drive and plugs it into the remote machine.
    func mountMedia(image: String, cdrom: Bool, writable: Bool) async throws {
        guard let backend else { return }
        try await backend.mountImage(image, cdrom: cdrom, writable: writable,
                                     driveConnected: msd?.drive?.connected == true)
        await refreshMSD()
    }

    /// Unplugs the virtual drive from the remote machine.
    func ejectMedia() async throws {
        guard let backend else { return }
        try await backend.ejectImage()
        await refreshMSD()
    }

    func removeImage(_ name: String) async throws {
        guard let backend else { return }
        try await backend.deleteImage(name)
        await refreshMSD()
    }

    /// Uploads a local ISO or disk image to the device. Progress is in `upload`.
    func startUpload(fileURL: URL) {
        guard upload == nil, let backend, backend.canUploadImages else { return }
        let name = MSDImageName.sanitized(fileURL.lastPathComponent)
        // Files picked in an open panel need this in the sandbox.
        let scoped = fileURL.startAccessingSecurityScopedResource()
        let size = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let deviceName = model?.device(deviceID)?.model.shortName ?? "device"
        let storedName = backend.storedImageName(for: name)

        var problem = backend.uploadProblem(for: name)
        if problem == nil, msd?.images.contains(where: { $0.name.lowercased() == storedName.lowercased() }) == true {
            problem = "The \(deviceName) already has an image named \(name). Delete it first, or rename the file."
        } else if problem == nil, let free = msd?.freeBytes, size > free {
            let f = ByteCountFormatter()
            problem = "\(name) is \(f.string(fromByteCount: size)), but the \(deviceName) has only \(f.string(fromByteCount: free)) free."
        }
        if let problem {
            if scoped { fileURL.stopAccessingSecurityScopedResource() }
            mediaError = problem
            return
        }

        mediaError = nil
        upload = MediaUpload(name: name, sent: 0, total: size)
        // Called off the main thread. It holds the session only while the upload runs.
        let session = self
        let report: @Sendable (Int64, Int64) -> Void = { sent, total in
            Task { @MainActor in
                guard session.upload?.name == name else { return }
                session.upload = MediaUpload(name: name, sent: sent, total: total)
            }
        }
        uploadTask = Task { [weak self] in
            do {
                try await backend.uploadImage(fileURL: fileURL, as: name, progress: report)
            } catch {
                let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                if !cancelled {
                    self?.mediaError = "Uploading \(name) failed: \(error.localizedDescription)"
                }
                await backend.cleanUpFailedUpload(storedName: storedName)
            }
            if scoped { fileURL.stopAccessingSecurityScopedResource() }
            self?.upload = nil
            self?.uploadTask = nil
            await self?.refreshMSD()
        }
    }

    func cancelUpload() {
        uploadTask?.cancel()
    }

    // MARK: Download from a URL

    /// Asks the device to download an image from `url`. Progress is in `download`.
    func startDownload(url: URL) async throws {
        guard let downloader, download?.inProgress != true else { return }
        let name = url.lastPathComponent
        if !NanoKVMClient.isImageName(name) {
            throw KVMDError.api("The address must end in an .iso or .img file name, such as …/ubuntu-24.04-desktop-amd64.iso.")
        }
        if msd?.images.contains(where: { ($0.name as NSString).lastPathComponent.lowercased() == name.lowercased() }) == true {
            throw KVMDError.api("The device already has an image named \(name). Delete it first.")
        }
        try await downloader.startDownload(url: url)
        download = try? await downloader.downloadStatus()
        watchDownload()
    }

    func cancelDownload() async throws {
        guard let downloader else { return }
        try await downloader.cancelDownload()
        download = try? await downloader.downloadStatus()
    }

    /// Follows the device's download until it finishes, then refreshes the list.
    private func watchDownload() {
        downloadWatch?.cancel()
        downloadWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, let downloader = self.downloader else { return }
                guard let status = try? await downloader.downloadStatus() else { continue }
                if status.inProgress {
                    self.download = status
                    continue
                }
                self.download = nil
                switch status.status {
                case "failed": self.mediaError = "The download failed. Check that the device can reach the address."
                case "checksum_failed": self.mediaError = "The downloaded image didn't match its checksum and was removed."
                default: break
                }
                await self.refreshMSD()
                return
            }
        }
    }

    /// Power/HDD LEDs for a target: from the switch for switch ports,
    /// otherwise from the PiKVM's own ATX board.
    /// Whether the machine has the KVM's USB connected and powered, as a sign
    /// that it's on: behind a Switch, the port's USB 5 V sense (known for
    /// every port); otherwise what kvmd reports for its own USB (OTG only).
    /// Nil when the device can't tell.
    func usbLink(for target: Target) -> Bool? {
        if let port = target.switchPort {
            guard let links = switchState?.usbLinks, port < links.count else { return nil }
            return links[port]
        }
        return hid?.connected
    }

    func leds(for target: Target) -> (power: Bool, hdd: Bool)? {
        if let port = target.switchPort {
            guard let p = switchState?.powerLEDs, let h = switchState?.hddLEDs, port < p.count, port < h.count else { return nil }
            return (p[port], h[port])
        }
        guard let atx, atx.enabled else { return nil }
        return (atx.leds.power, atx.leds.hdd)
    }

    /// Whether an ATX action is still running for a target, so another can't start yet.
    func atxBusy(for target: Target) -> Bool {
        if let port = target.switchPort {
            guard let busy = switchState?.atxBusy, port < busy.count else { return false }
            return busy[port]
        }
        return atx?.busy ?? false
    }
}
