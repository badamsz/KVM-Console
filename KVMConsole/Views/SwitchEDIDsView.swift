import KVMKit
import SwiftUI
import UniformTypeIdentifiers

/// The EDIDs stored on a PiKVM Switch. Any port can present one of them to
/// its machine (see `SwitchPortSettingsView`). The default comes from the
/// PiKVM and can only be viewed.
struct SwitchEDIDsView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let deviceID: UUID

    @State private var selection: String?
    @State private var editing: EDIDEditorView.Mode?
    @State private var deleting: SwitchEDID?
    @State private var problem: String?

    private var session: DeviceSession { app.session(for: deviceID) }

    var body: some View {
        let state = session.switchState
        let edids = state?.edids ?? []
        let selected = edids.first { $0.id == selection }
        VStack(spacing: 0) {
            if state == nil {
                ContentUnavailableView("Switch Not Available", systemImage: "rectangle.connected.to.line.below",
                                       description: Text("Connect to the PiKVM to manage the Switch's EDIDs."))
            } else {
                List(edids, selection: $selection) { edid in
                    EDIDRow(edid: edid, ports: portsUsing(edid, in: state))
                        .tag(edid.id)
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    if let edid = edids.first(where: { ids.contains($0.id) }) {
                        Button(edid.isDefault ? "View…" : "Edit…") { editing = .edit(edid) }
                        Button("Duplicate…") { editing = .new(copying: edid) }
                        if !edid.isDefault {
                            Divider()
                            Button("Delete…", role: .destructive) { deleting = edid }
                        }
                    }
                } primaryAction: { ids in
                    if let edid = edids.first(where: { ids.contains($0.id) }) { editing = .edit(edid) }
                }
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
                Button { editing = .new(copying: nil) } label: { Image(systemName: "plus") }
                    .disabled(state == nil)
                    .help("Add an EDID")
                Button { if let selected { deleting = selected } } label: { Image(systemName: "minus") }
                    .disabled(selected == nil || selected?.isDefault == true)
                    .help("Delete the selected EDID")
                Button(selected?.isDefault == true ? "View…" : "Edit…") { if let selected { editing = .edit(selected) } }
                    .disabled(selected == nil)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 520, height: 420)
        .navigationTitle("Switch EDIDs")
        .sheet(item: $editing) { mode in
            EDIDEditorView(deviceID: deviceID, mode: mode).environment(app)
        }
        .confirmationDialog("Delete \(deleting?.name ?? "")?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        )) {
            Button("Delete", role: .destructive) {
                if let edid = deleting { delete(edid) }
                deleting = nil
            }
        } message: {
            if let edid = deleting, !portsUsing(edid, in: session.switchState).isEmpty {
                Text("Ports using it go back to the default EDID.")
            }
        }
    }

    /// "1.1", "2.3", ... of the ports that present this EDID.
    private func portsUsing(_ edid: SwitchEDID, in state: SwitchState?) -> [String] {
        (state?.ports ?? []).filter { ($0.edidID ?? SwitchEDID.defaultID) == edid.id }
            .map { $0.displayID ?? String($0.index + 1) }
    }

    private func delete(_ edid: SwitchEDID) {
        problem = nil
        Task {
            do {
                try await session.removeEDID(id: edid.id)
                if selection == edid.id { selection = nil }
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

private struct EDIDRow: View {
    let edid: SwitchEDID
    let ports: [String]

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(edid.name)
                let details = [edid.monitorName, edid.manufacturer, edid.audio == true ? "audio" : nil]
                    .compactMap { $0 }
                if !details.isEmpty {
                    Text(details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !ports.isEmpty {
                Text((ports.count == 1 ? "Port " : "Ports ") + ports.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Adds an EDID to the Switch, or renames one and replaces its data.
struct EDIDEditorView: View {
    enum Mode: Identifiable {
        /// A new EDID, optionally starting from a copy of another.
        case new(copying: SwitchEDID?)
        case edit(SwitchEDID)

        var id: String {
            switch self {
            case .new(let copy): return "new-" + (copy?.id ?? "")
            case .edit(let edid): return edid.id
            }
        }
    }

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let deviceID: UUID
    let mode: Mode

    @State private var name = ""
    @State private var hexText = ""
    @State private var importing = false
    @State private var saving = false
    @State private var problem: String?

    private var session: DeviceSession { app.session(for: deviceID) }

    private var editedEDID: SwitchEDID? {
        if case .edit(let edid) = mode { return edid }
        return nil
    }

    private var readOnly: Bool { editedEDID?.isDefault == true }

    private var title: String {
        switch mode {
        case .new: return "New EDID"
        case .edit(let edid): return edid.isDefault ? "Default EDID" : "Edit \(edid.name)"
        }
    }

    var body: some View {
        let parsed = Result<String, Error> { try EDIDData.normalizedHex(hexText) }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            if readOnly {
                Text("The default EDID comes from the PiKVM. To use another, add one here and pick it in a port's settings.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            LabeledContent("Name") {
                TextField("Name", text: $name, prompt: Text("Such as 1080p with audio"))
                    .labelsHidden()
                    .disabled(readOnly)
            }
            HStack {
                Text("Data (hex)")
                Spacer()
                if !readOnly {
                    Button("Import File…") { importing = true }
                        .help("Read a binary EDID (.bin) or a hex text file")
                }
            }
            TextEditor(text: $hexText)
                .font(.system(.callout, design: .monospaced))
                .frame(minHeight: 220)
                .disabled(readOnly)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.separator))
            Group {
                switch parsed {
                case .success(let hex): Text("\(hex.count / 2) bytes").foregroundStyle(.secondary)
                case .failure(let error):
                    if !hexText.isEmpty {
                        Text(error.localizedDescription).foregroundStyle(.red)
                    } else {
                        Text("Paste 128 or 256 bytes of hex, or import a file.").foregroundStyle(.secondary)
                    }
                }
            }
            .font(.caption)
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                if readOnly {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(editedEDID == nil ? "Add" : "Save") {
                        if case .success(let hex) = parsed { save(name: trimmedName, hex: hex) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || trimmedName.isEmpty || (try? parsed.get()) == nil)
                }
            }
        }
        .padding()
        .frame(width: 560)
        .onAppear {
            switch mode {
            case .new(let copy):
                name = copy.map { "\($0.name) copy" } ?? ""
                hexText = copy.map { EDIDData.formatted($0.data) } ?? ""
            case .edit(let edid):
                name = edid.name
                hexText = EDIDData.formatted(edid.data)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .plainText]) { result in
            guard case .success(let url) = result else { return }
            importFile(url)
        }
    }

    private func importFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= 4096 else { throw EDIDData.Problem.wrongLength(bytes: data.count) }
            hexText = EDIDData.formatted(try EDIDData.hex(fromFile: data))
            if name.isEmpty { name = url.deletingPathExtension().lastPathComponent }
            problem = nil
        } catch {
            problem = "Couldn't read \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    private func save(name: String, hex: String) {
        saving = true
        problem = nil
        Task {
            defer { saving = false }
            do {
                if let edid = editedEDID {
                    try await session.changeEDID(id: edid.id,
                                                 name: name == edid.name ? nil : name,
                                                 hex: hex == edid.data.uppercased() ? nil : hex)
                } else {
                    try await session.createEDID(name: name, hex: hex)
                }
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
