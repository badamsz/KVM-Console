import KVMKit
import SwiftUI

/// A PiKVM Switch port's settings, as in the PiKVM web UI's "Port settings"
/// dialog: name, EDID, simulated display and ATX button timings. They are
/// kept on the Switch, so the web UI and other apps see the same values.
struct SwitchPortSettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let deviceID: UUID
    let targetID: UUID

    @State private var original: SwitchPortSettings?
    @State private var values = SwitchPortSettings()
    @State private var saving = false
    @State private var problem: String?
    @State private var showingEDIDs = false

    private var session: DeviceSession { app.session(for: deviceID) }
    private var target: Target? { app.device(deviceID)?.targets.first { $0.id == targetID } }
    private var port: SwitchPortInfo? { target.flatMap { session.switchPort(for: $0) } }
    private var defaults: SwitchClickDelays { session.switchState?.defaultClickDelays ?? .kvmdDefaults }

    var body: some View {
        VStack(spacing: 0) {
            if let port, original != nil {
                form(port)
            } else {
                ContentUnavailableView("Switch Not Available", systemImage: "rectangle.connected.to.line.below",
                                       description: Text("Connect to the PiKVM to change this port's settings."))
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal).padding(.vertical, 8)
            }
            Divider()
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("OK") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || original == nil)
            }
            .padding()
        }
        .frame(width: 480, height: 460)
        .onAppear(perform: load)
        .onChange(of: port) { _, _ in if original == nil { load() } }
        .sheet(isPresented: $showingEDIDs) {
            SwitchEDIDsView(deviceID: deviceID).environment(app)
        }
    }

    @ViewBuilder
    private func form(_ port: SwitchPortInfo) -> some View {
        let edids = session.switchState?.edids ?? []
        Form {
            Section {
                TextField("Port name", text: $values.name, prompt: Text(Target.defaultName(for: port.index)))
                HStack {
                    Picker("EDID", selection: $values.edidID) {
                        if edids.isEmpty { Text("Default").tag(SwitchEDID.defaultID) }
                        ForEach(edids) { edid in Text(edid.name).tag(edid.id) }
                    }
                    Button("Edit EDIDs…") { showingEDIDs = true }
                }
                Toggle("Simulate display on inactive port", isOn: $values.dummyDisplay)
                    .help("While another port is active, the Switch shows this machine a display, so it doesn't rearrange its windows or turn off video")
            } header: {
                Text("Port \(port.displayID ?? String(port.index + 1))")
            }

            if values.delays != nil {
                Section {
                    DelayRow(title: "ATX power click", value: delayBinding(\.power), defaultValue: defaults.power)
                    DelayRow(title: "Power long", value: delayBinding(\.powerLong), defaultValue: defaults.powerLong)
                    DelayRow(title: "Reset click", value: delayBinding(\.reset), defaultValue: defaults.reset)
                } header: {
                    Text("ATX Buttons")
                } footer: {
                    Text("How long the Switch holds this machine's front-panel buttons, in seconds.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func delayBinding(_ key: WritableKeyPath<SwitchClickDelays, Double>) -> Binding<Double> {
        Binding(
            get: { values.delays?[keyPath: key] ?? 0 },
            set: { values.delays?[keyPath: key] = $0 }
        )
    }

    private func load() {
        guard let port else { return }
        original = SwitchPortSettings(port)
        values = SwitchPortSettings(port)
    }

    private func save() {
        guard let original, let target else { return }
        let params = original.changes(to: values, defaults: defaults)
        guard !params.isEmpty else { dismiss(); return }
        saving = true
        problem = nil
        Task {
            defer { saving = false }
            do {
                try await session.setPortParams(params, for: target)
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// A slider for one ATX button delay, with a button that resets it to the
/// Switch's default.
private struct DelayRow: View {
    let title: String
    @Binding var value: Double
    let defaultValue: Double

    var body: some View {
        LabeledContent(title) {
            HStack {
                // 0 means "default" to kvmd, so the shortest delay is 0.1 s.
                Slider(value: $value, in: 0.1...SwitchClickDelays.range.upperBound, step: 0.1)
                    .frame(minWidth: 140)
                Text(value, format: .number.precision(.fractionLength(1)))
                    .monospacedDigit()
                    .frame(width: 32, alignment: .trailing)
                Button {
                    value = defaultValue
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(.borderless)
                .disabled(abs(value - defaultValue) < 0.05)
                .help("Reset to the default (\(defaultValue.formatted(.number.precision(.fractionLength(1)))) s)")
            }
        }
    }
}
