import KVMKit
import SwiftUI

/// How the keyboard and mouse status is shown: in the console toolbar, the
/// Console menu and on a machine's page.
extension HIDState.Health {
    var title: String {
        switch self {
        case .working: return "Keyboard and mouse working"
        case .busy: return "Keyboard and mouse resetting…"
        case .partial(let keyboard, _): return keyboard ? "Mouse offline" : "Keyboard offline"
        case .noHost: return "Machine not connected to USB"
        case .offline: return "Keyboard and mouse offline"
        }
    }

    var detail: String {
        switch self {
        case .working: return "Keyboard and mouse input reaches the machine."
        case .busy: return "The PiKVM is resetting its keyboard and mouse."
        case .partial: return "Reset HID usually brings it back. If not, check the machine's USB settings."
        case .noHost: return "The machine is off or asleep, or the PiKVM's USB cable isn't plugged into it."
        case .offline: return "Keys and clicks aren't reaching the machine. Try Reset HID."
        }
    }

    var color: Color {
        switch self {
        case .working: return .green
        case .busy, .partial: return .orange
        case .noHost: return .secondary
        case .offline: return .red
        }
    }
}

/// A keyboard symbol tinted by the HID's health.
struct HIDStatusIcon: View {
    let health: HIDState.Health

    var body: some View {
        Image(systemName: "keyboard")
            .foregroundStyle(health.color)
            .accessibilityLabel(health.title)
    }
}
