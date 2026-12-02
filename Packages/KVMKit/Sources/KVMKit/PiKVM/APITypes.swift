import Foundation

/// kvmd wraps every response as `{"ok": true, "result": ...}`.
struct KVMDEnvelope<T: Decodable>: Decodable {
    let ok: Bool
    let result: T
}

struct KVMDErrorResult: Decodable {
    let error: String?
    let error_msg: String?
}

// MARK: /api/info

/// A subset of `/api/info`. Every field is optional because the response
/// differs between kvmd versions and hardware.
public struct DeviceInfo: Decodable, Sendable, Hashable {
    public struct HW: Decodable, Sendable, Hashable {
        public struct Platform: Decodable, Sendable, Hashable {
            public let type: String?
            public let base: String?
            public let model: String?
            public let serial: String?
        }
        public let platform: Platform?
    }
    public struct System: Decodable, Sendable, Hashable {
        public struct KVMD: Decodable, Sendable, Hashable { public let version: String? }
        public struct Streamer: Decodable, Sendable, Hashable { public let app: String?; public let version: String? }
        public let kvmd: KVMD?
        public let streamer: Streamer?
    }
    public struct Meta: Decodable, Sendable, Hashable {
        public struct Server: Decodable, Sendable, Hashable { public let host: String? }
        public let server: Server?
    }
    public let hw: HW?
    public let system: System?
    public let meta: Meta?

    public var kvmdVersion: String? { system?.kvmd?.version }
    public var hostname: String? { meta?.server?.host }
    public var platformModel: String? { hw?.platform?.model }
}

// MARK: /api/atx

public struct ATXState: Decodable, Sendable, Hashable {
    public struct LEDs: Decodable, Sendable, Hashable {
        public let power: Bool
        public let hdd: Bool
    }
    public let enabled: Bool
    public let busy: Bool
    public let leds: LEDs
}

public enum ATXPowerAction: String, Sendable, CaseIterable {
    case on, off
    case offHard = "off_hard"
    case resetHard = "reset_hard"
}

public enum ATXButton: String, Sendable, CaseIterable {
    case power
    case powerLong = "power_long"
    case reset
}

// MARK: /api/hid

/// Note: relative mode on a V3/V4 needs kvmd's alternate mouse enabled
/// (`otg.devices.mouse_alt` or the mouse set to `usb_rel`), otherwise
/// `usb_rel` is missing from `outputs.available`.
public struct HIDState: Decodable, Sendable, Hashable {
    public struct Mouse: Decodable, Sendable, Hashable {
        public struct Outputs: Decodable, Sendable, Hashable {
            public let available: [String]
            public let active: String
        }
        public let absolute: Bool?
        public let online: Bool?
        public let outputs: Outputs?
    }
    public struct Keyboard: Decodable, Sendable, Hashable {
        public let online: Bool?
    }
    public let online: Bool?
    /// kvmd is busy with the HID (for example while it resets it).
    public let busy: Bool?
    /// Whether the remote machine has the PiKVM's USB connected and set up,
    /// on kvmd versions that can tell (OTG only); nil when unknown.
    public let connected: Bool?
    public let keyboard: Keyboard?
    public let mouse: Mouse?

    /// How well keyboard and mouse input reach the remote machine.
    public enum Health: Sendable, Hashable {
        /// Keyboard and mouse are both online.
        case working
        /// kvmd is resetting or otherwise busy with the HID.
        case busy
        /// One of the keyboard or mouse is offline.
        case partial(keyboard: Bool, mouse: Bool)
        /// The remote machine isn't talking to the PiKVM's USB (off, asleep,
        /// or the cable is unplugged).
        case noHost
        /// The HID is offline.
        case offline
    }

    public var health: Health {
        if busy == true { return .busy }
        if online == false { return connected == false ? .noHost : .offline }
        if connected == false { return .noHost }
        let keyboardOnline = keyboard?.online ?? true
        let mouseOnline = mouse?.online ?? true
        if keyboardOnline && mouseOnline { return .working }
        if !keyboardOnline && !mouseOnline { return .offline }
        return .partial(keyboard: keyboardOnline, mouse: mouseOnline)
    }

    public var activeMouseMode: MouseMode? {
        if let active = mouse?.outputs?.active, let mode = MouseMode(kvmdMouseOutput: active) { return mode }
        if let absolute = mouse?.absolute { return absolute ? .absolute : .relative }
        return nil
    }

    public var supportedMouseModes: [MouseMode] {
        guard let available = mouse?.outputs?.available, !available.isEmpty else { return MouseMode.allCases }
        return MouseMode.allCases.filter { available.contains($0.kvmdMouseOutput) }
    }
}

// MARK: /api/switch

/// One port across a PiKVM Switch chain. Each Switch has 4 ports and up to 5
/// can be chained, so there are at most 20 ports: unit 0 has ports 0-3, unit 1
/// ports 4-7, and so on. Mirrors `model.ports[]` in kvmd's
/// `kvmd/apps/kvmd/switch/state.py`.
public struct SwitchPortInfo: Sendable, Hashable {
    /// Zero-based virtual port, as used by `/api/switch/set_active?port=`.
    public let index: Int
    public let unit: Int?
    public let channel: Int?
    public let name: String?
    /// kvmd's display id: "1".."4" with one unit, "1.1".."5.4" with a chain.
    public let displayID: String?
    /// How long the Switch holds this port's ATX buttons, in seconds. Nil on
    /// kvmd versions that don't report them.
    public let clickDelays: SwitchClickDelays?
    /// Whether the Switch shows the machine a display while another port is
    /// active ("Simulate display on inactive port").
    public let dummyDisplay: Bool?
    /// The EDID assigned to this port; `SwitchEDID.defaultID` for the default.
    public let edidID: String?

    /// Where the port is on the hardware, such as "Switch 2, port 3", when
    /// more than one Switch is chained.
    public func location(inChainOf ports: [SwitchPortInfo]) -> String? {
        guard let unit, let channel, ports.contains(where: { ($0.unit ?? 0) > 0 }) else { return nil }
        return "Switch \(unit + 1), port \(channel + 1)"
    }

    public init(index: Int, unit: Int? = nil, channel: Int? = nil, name: String? = nil, displayID: String? = nil,
                clickDelays: SwitchClickDelays? = nil, dummyDisplay: Bool? = nil, edidID: String? = nil) {
        self.index = index
        self.unit = unit
        self.channel = channel
        self.name = name
        self.displayID = displayID
        self.clickDelays = clickDelays
        self.dummyDisplay = dummyDisplay
        self.edidID = edidID
    }
}

/// How long a PiKVM Switch holds a port's ATX front-panel buttons, in seconds.
public struct SwitchClickDelays: Sendable, Hashable {
    public var power: Double
    public var powerLong: Double
    public var reset: Double

    /// kvmd's defaults, used when the Switch doesn't report its own.
    public static let kvmdDefaults = SwitchClickDelays(power: 0.5, powerLong: 5.5, reset: 0.5)
    /// kvmd accepts 0...10 seconds. Sending 0 resets a port to the default.
    public static let range: ClosedRange<Double> = 0...10

    public init(power: Double, powerLong: Double, reset: Double) {
        self.power = power
        self.powerLong = powerLong
        self.reset = reset
    }
}

/// An EDID stored on a PiKVM Switch, which ports can present to their machine.
public struct SwitchEDID: Sendable, Hashable, Identifiable {
    /// The id of the EDID the Switch uses unless a port is given another.
    /// It comes from the PiKVM's own EDID file and can't be changed here.
    public static let defaultID = "default"

    public let id: String
    public let name: String
    /// The EDID as upper-case hex, 256 or 512 characters (128 or 256 bytes).
    public let data: String
    /// What kvmd read from the EDID, when it could parse it.
    public let monitorName: String?
    public let manufacturer: String?
    public let audio: Bool?

    public var isDefault: Bool { id == Self.defaultID }

    public init(id: String, name: String, data: String = "", monitorName: String? = nil,
                manufacturer: String? = nil, audio: Bool? = nil) {
        self.id = id
        self.name = name
        self.data = data
        self.monitorName = monitorName
        self.manufacturer = manufacturer
        self.audio = audio
    }
}

/// Reading and checking EDID data before it is sent to a Switch, which only
/// takes 128 or 256 bytes as hex.
public enum EDIDData {
    public enum Problem: Error, LocalizedError, Equatable {
        case notHex
        case wrongLength(bytes: Int)
        case badHeader

        public var errorDescription: String? {
            switch self {
            case .notHex: return "The EDID must be hexadecimal, such as 00FFFFFFFFFFFF00…"
            case .wrongLength(let bytes): return "The EDID is \(bytes) bytes. A Switch takes 128 or 256 bytes."
            case .badHeader: return "This doesn't look like an EDID: it should start with 00 FF FF FF FF FF FF 00."
            }
        }
    }

    static let header: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]

    /// Normalises pasted hex (spaces, newlines, "0x" prefixes and commas are
    /// ignored) to the upper-case form kvmd takes.
    public static func normalizedHex(_ text: String) throws -> String {
        var hex = text.replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
        hex.removeAll { $0.isWhitespace || $0 == "," || $0 == ":" }
        guard hex.allSatisfy(\.isHexDigit), hex.count % 2 == 0 else { throw Problem.notHex }
        let bytes = hex.count / 2
        guard bytes == 128 || bytes == 256 else { throw Problem.wrongLength(bytes: bytes) }
        let upper = hex.uppercased()
        guard upper.hasPrefix("00FFFFFFFFFFFF00") else { throw Problem.badHeader }
        return upper
    }

    /// Reads an EDID file: raw bytes (`.bin`, as `edid-decode` and most tools
    /// write) or hex text (as kvmd's own `.hex` files).
    public static func hex(fromFile data: Data) throws -> String {
        if data.count >= header.count, Array(data.prefix(header.count)) == header {
            guard data.count == 128 || data.count == 256 else { throw Problem.wrongLength(bytes: data.count) }
            return data.map { String(format: "%02X", $0) }.joined()
        }
        guard let text = String(data: data, encoding: .utf8) else { throw Problem.notHex }
        return try normalizedHex(text)
    }

    /// Hex laid out 16 bytes to a line, for reading and editing.
    public static func formatted(_ hex: String) -> String {
        let chars = Array(hex)
        return stride(from: 0, to: chars.count, by: 32).map { line in
            stride(from: line, to: min(line + 32, chars.count), by: 2)
                .map { String(chars[$0..<min($0 + 2, chars.count)]) }
                .joined(separator: " ")
        }.joined(separator: "\n")
    }
}

/// A Switch port's editable settings, as the port settings sheet shows them.
public struct SwitchPortSettings: Sendable, Hashable {
    public var name: String
    public var edidID: String
    public var dummyDisplay: Bool
    /// Nil when the Switch doesn't report ATX delays (older kvmd).
    public var delays: SwitchClickDelays?

    public init(name: String = "", edidID: String = SwitchEDID.defaultID, dummyDisplay: Bool = true,
                delays: SwitchClickDelays? = nil) {
        self.name = name
        self.edidID = edidID
        self.dummyDisplay = dummyDisplay
        self.delays = delays
    }

    public init(_ port: SwitchPortInfo) {
        self.init(name: port.name ?? "", edidID: port.edidID ?? SwitchEDID.defaultID,
                  dummyDisplay: port.dummyDisplay ?? true, delays: port.clickDelays)
    }

    /// The request that turns these settings into `edited`, sending only what
    /// changed. A delay set back to the Switch's default is sent as a reset,
    /// so the port follows the default if it changes later.
    public func changes(to edited: SwitchPortSettings, defaults: SwitchClickDelays) -> SwitchPortParams {
        var params = SwitchPortParams()
        let newName = edited.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if newName != name { params.name = newName }
        if edited.edidID != edidID { params.edidID = edited.edidID }
        if edited.dummyDisplay != dummyDisplay { params.dummyDisplay = edited.dummyDisplay }
        if let new = edited.delays, let old = delays {
            func delay(_ key: KeyPath<SwitchClickDelays, Double>) -> Double? {
                guard abs(new[keyPath: key] - old[keyPath: key]) >= 0.05 else { return nil }
                return abs(new[keyPath: key] - defaults[keyPath: key]) < 0.05 ? SwitchPortParams.resetDelay : new[keyPath: key]
            }
            params.powerClickDelay = delay(\.power)
            params.powerLongClickDelay = delay(\.powerLong)
            params.resetClickDelay = delay(\.reset)
        }
        return params
    }
}

/// Changes to one Switch port's settings, for `/api/switch/set_port_params`.
/// Nil fields are left as they are.
public struct SwitchPortParams: Sendable, Hashable {
    /// An empty name clears the port's name.
    public var name: String?
    public var edidID: String?
    public var dummyDisplay: Bool?
    /// Seconds, 0...10. Nil leaves a delay alone; use `resetDelay` to go back to the default.
    public var powerClickDelay: Double?
    public var powerLongClickDelay: Double?
    public var resetClickDelay: Double?

    /// kvmd treats a delay of 0 as "use the default".
    public static let resetDelay: Double = 0

    public init(name: String? = nil, edidID: String? = nil, dummyDisplay: Bool? = nil,
                powerClickDelay: Double? = nil, powerLongClickDelay: Double? = nil, resetClickDelay: Double? = nil) {
        self.name = name
        self.edidID = edidID
        self.dummyDisplay = dummyDisplay
        self.powerClickDelay = powerClickDelay
        self.powerLongClickDelay = powerLongClickDelay
        self.resetClickDelay = resetClickDelay
    }

    public var isEmpty: Bool { query(port: 0).count == 1 }

    /// The request's query items, including the port.
    public func query(port: Int) -> [String: String] {
        var q = ["port": String(port)]
        if let name { q["name"] = name }
        if let edidID { q["edid_id"] = edidID }
        if let dummyDisplay { q["dummy"] = dummyDisplay ? "1" : "0" }
        if let powerClickDelay { q["atx_click_power_delay"] = Self.format(powerClickDelay) }
        if let powerLongClickDelay { q["atx_click_power_long_delay"] = Self.format(powerLongClickDelay) }
        if let resetClickDelay { q["atx_click_reset_delay"] = Self.format(resetClickDelay) }
        return q
    }

    /// Seconds rounded to tenths, as the PiKVM web UI does: "0.5", "5.5", "0".
    static func format(_ seconds: Double) -> String {
        let clamped = min(max(seconds, SwitchClickDelays.range.lowerBound), SwitchClickDelays.range.upperBound)
        let tenths = (clamped * 10).rounded() / 10
        return tenths == tenths.rounded() ? String(Int(tenths)) : String(format: "%.1f", tenths)
    }
}

public struct SwitchState: Sendable, Hashable {
    /// kvmd supports up to 5 chained Switches of 4 ports each.
    public static let maxChainedUnits = 5
    public static let portsPerUnit = 4
    public static let maxPorts = maxChainedUnits * portsPerUnit

    public let ports: [SwitchPortInfo]
    public let activePort: Int?
    /// Per-port ATX LEDs, when the switch reports them.
    public let powerLEDs: [Bool]?
    public let hddLEDs: [Bool]?
    public let atxBusy: [Bool]?
    /// Per-port beacon lights (the blinking "find me" light on the Switch).
    public let beacons: [Bool]?
    /// Per port: whether the machine's USB port is powered (the Switch senses
    /// its 5 V line). A good sign the machine is on, for every port, active
    /// or not, even without ATX wiring. Nil on kvmd versions without it.
    public let usbLinks: [Bool]?
    /// Per port: whether the machine's HDMI output is powered (5 V sense).
    public let videoLinks: [Bool]?
    /// The EDIDs stored on the Switch, the default first.
    public let edids: [SwitchEDID]
    /// The Switch's default ATX click delays, which a port uses unless it has its own.
    public let defaultClickDelays: SwitchClickDelays?

    public func port(_ index: Int) -> SwitchPortInfo? {
        ports.first { $0.index == index }
    }
}

extension SwitchState: Decodable {
    private struct Raw: Decodable {
        struct Model: Decodable {
            struct Delays: Decodable {
                let power: Double?
                let power_long: Double?
                let reset: Double?
            }
            struct Port: Decodable {
                struct ATX: Decodable { let click_delays: Delays? }
                struct Video: Decodable { let dummy: Bool? }
                let unit: Int?
                let channel: Int?
                let name: String?
                let id: String?
                let atx: ATX?
                let video: Video?
            }
            struct Limits: Decodable {
                struct ATX: Decodable {
                    struct Delays: Decodable {
                        struct Limit: Decodable { let `default`: Double? }
                        let power: Limit?
                        let power_long: Limit?
                        let reset: Limit?
                    }
                    let click_delays: Delays?
                }
                let atx: ATX?
            }
            let ports: [Port]?
            let limits: Limits?
        }
        struct EDIDs: Decodable {
            struct EDID: Decodable {
                struct Parsed: Decodable {
                    let mfc_id: String?
                    let monitor_name: String?
                    let audio: Bool?
                }
                let name: String?
                let data: String?
                let parsed: Parsed?
            }
            let all: [String: EDID]?
            let used: [String]?
        }
        struct Summary: Decodable { let active_port: Int? }
        struct ATX: Decodable {
            struct LEDs: Decodable { let power: [Bool]?; let hdd: [Bool]? }
            let leds: LEDs?
            let busy: [Bool]?
        }
        struct Beacons: Decodable { let ports: [Bool]? }
        struct Links: Decodable { let links: [Bool]? }
        let model: Model?
        let usb: Links?
        let video: Links?
        let summary: Summary?
        let atx: ATX?
        let beacons: Beacons?
        let edids: EDIDs?
    }

    public init(from decoder: Decoder) throws {
        let raw = try Raw(from: decoder)
        let defaults = raw.model?.limits?.atx?.click_delays.map { d in
            SwitchClickDelays(power: d.power?.default ?? SwitchClickDelays.kvmdDefaults.power,
                              powerLong: d.power_long?.default ?? SwitchClickDelays.kvmdDefaults.powerLong,
                              reset: d.reset?.default ?? SwitchClickDelays.kvmdDefaults.reset)
        }
        defaultClickDelays = defaults
        let fallback = defaults ?? .kvmdDefaults
        let used = raw.edids?.used ?? []
        ports = (raw.model?.ports ?? []).enumerated().map { i, p in
            let delays = p.atx?.click_delays.map { d in
                SwitchClickDelays(power: d.power ?? fallback.power,
                                  powerLong: d.power_long ?? fallback.powerLong,
                                  reset: d.reset ?? fallback.reset)
            }
            return SwitchPortInfo(index: i, unit: p.unit, channel: p.channel, name: p.name, displayID: p.id,
                                  clickDelays: delays, dummyDisplay: p.video?.dummy,
                                  edidID: i < used.count ? used[i] : nil)
        }
        edids = (raw.edids?.all ?? [:])
            .map { id, e in
                SwitchEDID(id: id, name: e.name ?? id, data: e.data ?? "",
                           monitorName: e.parsed?.monitor_name.flatMap { $0.isEmpty ? nil : $0 },
                           manufacturer: e.parsed?.mfc_id.flatMap { $0.isEmpty ? nil : $0 },
                           audio: e.parsed?.audio)
            }
            .sorted { a, b in
                if (a.id == SwitchEDID.defaultID) != (b.id == SwitchEDID.defaultID) { return a.id == SwitchEDID.defaultID }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        activePort = raw.summary?.active_port.flatMap { $0 >= 0 ? $0 : nil }
        powerLEDs = raw.atx?.leds?.power
        hddLEDs = raw.atx?.leds?.hdd
        atxBusy = raw.atx?.busy
        beacons = raw.beacons?.ports
        usbLinks = raw.usb?.links
        videoLinks = raw.video?.links
    }
}

// MARK: /api/ws

/// One message from the kvmd event websocket.
public struct KVMDEvent: Decodable, Sendable, Hashable {
    public let eventType: String
    public let event: JSONValue

    enum CodingKeys: String, CodingKey {
        case eventType = "event_type"
        case event
    }
}

extension KVMDEvent {
    /// For a `streamer` event: whether the video source has a signal.
    /// Returns nil for other events, or when the event doesn't say
    /// (kvmd sends partial updates, and `streamer` is null while it starts).
    public var streamerSourceOnline: Bool? {
        guard eventType == "streamer",
              case .bool(let online)? = event["streamer"]?["source"]?["online"] else { return nil }
        return online
    }
}
