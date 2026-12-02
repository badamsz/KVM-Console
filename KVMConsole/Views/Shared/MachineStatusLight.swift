import KVMKit
import SwiftUI

/// What the status light next to each machine in the sidebar shows.
enum StatusLightMode: String, CaseIterable, Identifiable {
    /// Green while the ATX power LED is on, otherwise the USB color while the
    /// machine's USB is powered. Covers machines without ATX wiring.
    case powerOrUSB
    /// Two lights: ATX power and USB.
    case both
    case powerOnly
    case usbOnly

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .powerOrUSB: return "Power, or USB when power is off"
        case .both: return "Power and USB side by side"
        case .powerOnly: return "ATX power only"
        case .usbOnly: return "USB connection only"
        }
    }
}

/// Colors offered for the USB light, so it can be told apart from power.
enum StatusLightColor: String, CaseIterable, Identifiable {
    case blue, cyan, purple, yellow, white

    var id: String { rawValue }
    var displayName: String { rawValue.capitalized }

    var color: Color {
        switch self {
        case .blue: return .blue
        case .cyan: return .cyan
        case .purple: return .purple
        case .yellow: return .yellow
        case .white: return .white
        }
    }
}

enum StatusLightPreferences {
    static let modeKey = "sidebar.statusLight"
    static let usbColorKey = "sidebar.usbLightColor"
}

/// The sidebar's status light(s) for one machine: ATX power and/or USB.
struct MachineStatusLight: View {
    let power: Bool?
    let usb: Bool?
    var size: CGFloat = 8
    @AppStorage(StatusLightPreferences.modeKey) private var mode: StatusLightMode = .powerOrUSB
    @AppStorage(StatusLightPreferences.usbColorKey) private var usbColor: StatusLightColor = .blue

    var body: some View {
        switch mode {
        case .powerOrUSB:
            if power == true {
                powerLight
            } else if usb == true {
                StatusLight(on: true, color: usbColor.color, size: size)
                    .help("USB connected, so the machine is probably on" + (power == false ? " (ATX power LED is off)" : ""))
            } else if power != nil || usb != nil {
                StatusLight(on: false, size: size).help(offText)
            }
        case .both:
            HStack(spacing: 3) {
                if power != nil { powerLight }
                if usb != nil { usbLight }
            }
        case .powerOnly:
            if power != nil { powerLight }
        case .usbOnly:
            if usb != nil { usbLight }
        }
    }

    private var powerLight: some View {
        StatusLight(on: power == true, size: size).help(power == true ? "Powered on" : "Powered off")
    }

    private var usbLight: some View {
        StatusLight(on: usb == true, color: usbColor.color, size: size)
            .help(usb == true ? "USB connected" : "USB not connected")
    }

    private var offText: String {
        switch (power, usb) {
        case (.some, .some): return "Powered off and USB not connected"
        case (.some, nil): return "Powered off"
        default: return "USB not connected"
        }
    }
}
