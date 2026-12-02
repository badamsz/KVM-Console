import KVMKit
import SwiftUI

struct TargetDetailView: View {
    @Environment(AppModel.self) private var model
    let device: Device
    let target: Target

    @Environment(\.openWindow) private var openWindow
    @State private var pendingPower: PowerCommand?
    @State private var busy = false
    @State private var showingMedia = false
    @State private var showingPortSettings = false
    @State private var showingEDIDs = false
    @AppStorage(StatusLightPreferences.usbColorKey) private var usbLightColor: StatusLightColor = .blue

    var body: some View {
        let session = model.session(for: device.id)
        Form {
            Section("Screen") {
                ScreenPreviewView(session: session, target: target) {
                    openWindow(value: TargetSelection(deviceID: device.id, targetID: target.id))
                }
            }

            Section("Connection") {
                LabeledContent("Status") { StatusText(status: session.status) }
                ForEach(session.infoRows, id: \.label) { row in
                    LabeledContent(row.label, value: row.value)
                }
                if let unit = session.localUnit {
                    LabeledContent("Video", value: unit.videoChip.map { "\(unit.videoName) (\($0))" } ?? unit.videoName)
                    LabeledContent("Keyboard and mouse") {
                        if let path = unit.serialPath {
                            Text(unit.controlChip.map { "\($0) on \(path)" } ?? path)
                        } else {
                            Text("Controller not found").foregroundStyle(.red)
                        }
                    }
                    LabeledContent("Audio", value: unit.audioName ?? "Not found")
                }
                switch device.certificateTrust {
                case .certificateAuthority:
                    LabeledContent("Certificate", value: "Issued by a certificate authority this Mac trusts")
                case .pinned:
                    LabeledContent("Certificate", value: "Self-signed, saved on first connection")
                case nil:
                    EmptyView()
                }
                if let port = target.switchPort {
                    LabeledContent("Switch port") {
                        HStack {
                            Text(session.switchState?.ports.first { $0.index == port }?.displayID ?? "\(port + 1)")
                            if session.switchState?.activePort == port {
                                Text("Active").foregroundStyle(.tint)
                            } else {
                                Button("Switch to This Port") { run { try await session.activate(target) } }
                            }
                        }
                    }
                    if session.canEditSwitch {
                        LabeledContent("Port settings") {
                            HStack {
                                Button("Edit…") { showingPortSettings = true }
                                    .help("Name, EDID, simulated display and ATX button timings, kept on the Switch")
                                Button("EDIDs…") { showingEDIDs = true }
                                    .help("Add or change the EDIDs stored on the Switch")
                                Button {
                                    Task { await session.refreshSwitch() }
                                } label: {
                                    Label("Refresh", systemImage: "arrow.clockwise")
                                }
                                .help("Read port names and settings from the Switch again")
                            }
                        }
                    }
                }
                if let beacon = session.beacon(for: target) {
                    Toggle("Blink this port's light on the Switch", isOn: Binding(
                        get: { beacon },
                        set: { on in run { try await session.setBeacon(on, for: target) } }
                    ))
                    .help("Helps find this machine's port and cables on the Switch")
                }
            }

            Section("Console") {
                Picker("Mouse mode", selection: Binding(
                    get: { target.mouseMode },
                    set: { mode in
                        model.setMouseMode(mode, deviceID: device.id, targetID: target.id)
                        if isActive(session) { run { try await session.applyMouseMode(mode) } }
                    }
                )) {
                    ForEach(MouseMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                if let hid = session.hid, !hid.supportedMouseModes.contains(.relative) {
                    Text("Relative mode isn't enabled on this PiKVM. Turn on the alternate mouse in kvmd's OTG settings.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let health = session.hid?.health {
                    LabeledContent("Keyboard and mouse") {
                        HStack {
                            HIDStatusIcon(health: health)
                            Text(health.title)
                            if session.canResetHID {
                                Button("Reset HID") { run { try await session.resetHID() } }
                                    .disabled(session.resettingHID)
                                    .help("Releases stuck keys and restarts the PiKVM's keyboard and mouse")
                            }
                        }
                    }
                    .help(health.detail)
                }
                Button {
                    openWindow(value: TargetSelection(deviceID: device.id, targetID: target.id))
                } label: {
                    Label("Open Console", systemImage: "display")
                }
                .controlSize(.large)
                .disabled(!session.isConnected)
            }

            if let msd = session.msd, msd.enabled {
                Section("Virtual Media") {
                    LabeledContent("Drive") {
                        if msd.drive?.connected == true, let image = msd.drive?.image {
                            Text("\((image.name as NSString).lastPathComponent) connected")
                        } else {
                            Text("Nothing connected").foregroundStyle(.secondary)
                        }
                    }
                    if let upload = session.upload {
                        ProgressView("Uploading \(upload.name)", value: Double(upload.sent), total: Double(max(upload.total, 1)))
                    }
                    Button { showingMedia = true } label: { Label("Manage Images…", systemImage: "opticaldisc") }
                }
            }

            Section("Power") {
                if let usb = session.usbLink(for: target) {
                    LabeledContent("USB") {
                        HStack {
                            StatusLight(on: usb, color: usbLightColor.color)
                            Text(usb ? "Connected" : "Not connected")
                        }
                    }
                    .help("Whether the machine's USB port is powered, a sign it's on even without ATX wiring")
                }
                if let leds = session.leds(for: target) {
                    LabeledContent("Power LED") { StatusLight(on: leds.power, color: .green) }
                    LabeledContent("HDD LED") { StatusLight(on: leds.hdd, color: .orange) }
                    HStack {
                        ForEach(PowerCommand.allCases) { command in
                            Button(command.title, role: command.isDestructive ? .destructive : nil) {
                                if command.confirmation != nil {
                                    pendingPower = command
                                } else {
                                    run { try await command.perform(on: session, for: target) }
                                }
                            }
                            .disabled(!command.isEnabled(poweredOn: leds.power))
                        }
                    }
                    .disabled(busy || session.atxBusy(for: target))
                } else {
                    Text("ATX control isn't available for this machine.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(target.name)
        .navigationSubtitle(device.hasSwitch ? device.name : device.model.displayName)
        .toolbar {
            Button { Task { await session.connect() } } label: { Label("Reconnect", systemImage: "arrow.clockwise") }
            Button { model.editorRequest = .edit(device.id) } label: { Label("Edit Device", systemImage: "slider.horizontal.3") }
            if device.family.supportsConfigurationEditing {
                Button { model.configRequest = ConfigRequest(deviceID: device.id) } label: {
                    Label("Configure \(device.family.shortName)", systemImage: "gearshape")
                }
                .help(device.family.isSipeed
                      ? "View and change this NanoKVM's device settings"
                      : "View and change this PiKVM's settings (override.yaml)")
            }
            if device.family.supportsOSUpdate {
                Button { model.updateRequest = UpdateRequest(deviceID: device.id) } label: {
                    Label("Update PiKVM OS", systemImage: "arrow.down.circle")
                }
                .help("Run pikvm-update on this PiKVM")
            }
        }
        .sheet(isPresented: $showingMedia) { VirtualMediaView(deviceID: device.id).environment(model) }
        .sheet(isPresented: $showingPortSettings) {
            SwitchPortSettingsView(deviceID: device.id, targetID: target.id).environment(model)
        }
        .sheet(isPresented: $showingEDIDs) { SwitchEDIDsView(deviceID: device.id).environment(model) }
        .powerConfirmation($pendingPower, machine: target.name) { command in
            run { try await command.perform(on: session, for: target) }
        }
        .task {
            await session.connectIfNeeded()
            if isActive(session) { try? await session.applyMouseMode(target.mouseMode) }
            if session.previews[target.id]?.image == nil { await session.refreshPreview(for: target) }
        }
    }

    private func isActive(_ session: DeviceSession) -> Bool {
        target.switchPort == nil || session.switchState?.activePort == target.switchPort
    }

    private func run(_ action: @escaping () async throws -> Void) {
        Task {
            busy = true
            defer { busy = false }
            do { try await action() } catch { model.lastError = error.localizedDescription }
        }
    }
}

/// A still picture of the machine's screen with a refresh button.
private struct ScreenPreviewView: View {
    let session: DeviceSession
    let target: Target
    let openConsole: () -> Void

    var body: some View {
        let preview = session.previews[target.id]
        let loading = session.previewsLoading.contains(target.id)
        let onScreen = session.isOnScreen(target)
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.black)
                if let image = preview?.image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .opacity(onScreen ? 1 : 0.4)
                } else if !loading {
                    Text(onScreen ? "No preview yet" : "Switch to this port to see its screen")
                        .foregroundStyle(.white.opacity(0.7))
                }
                if loading { ProgressView().controlSize(.large) }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 230)
            .contentShape(Rectangle())
            .onTapGesture(count: 2, perform: openConsole)
            .help("Double-click to open the console")

            HStack {
                if let error = preview?.error {
                    Text(error).foregroundStyle(.red).lineLimit(2)
                } else if !onScreen, preview?.image != nil {
                    Text("Not the active Switch port. This picture is from \(preview?.date?.formatted(date: .omitted, time: .shortened) ?? "earlier").")
                        .foregroundStyle(.secondary)
                } else if let date = preview?.date {
                    Text("Updated \(date.formatted(date: .omitted, time: .standard))").foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await session.refreshPreview(for: target) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(loading || !onScreen || !session.isConnected)
                .help(onScreen ? "Take a new picture of the screen" : "The PiKVM only sees the active Switch port")
            }
            .font(.callout)
        }
    }
}

private struct StatusText: View {
    let status: DeviceSession.Status

    var body: some View {
        switch status {
        case .idle: Text("Not connected").foregroundStyle(.secondary)
        case .connecting: HStack { ProgressView().controlSize(.small); Text("Connecting…") }
        case .connected(let label, let host): Text("Connected via \(label) (\(host))")
        case .failed(let message): Text(message).foregroundStyle(.red)
        }
    }
}
