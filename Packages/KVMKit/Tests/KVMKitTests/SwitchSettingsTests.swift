import XCTest
@testable import KVMKit

final class SwitchSettingsTests: XCTestCase {
    private func response(_ code: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://kvm")!, statusCode: code, httpVersion: nil, headerFields: nil)!
    }

    private static let edidHex = "00FFFFFFFFFFFF00" + String(repeating: "00", count: 120)

    /// Trimmed from kvmd 4.x's `GET /api/switch` with two chained units.
    private func state() throws -> SwitchState {
        let ports = (0..<8).map { i in
            #"{"unit":\#(i / 4),"channel":\#(i % 4),"name":"\#(i == 0 ? "MiSTer" : "")","id":"\#(i / 4 + 1).\#(i % 4 + 1)","#
            + #""atx":{"click_delays":{"power":\#(i == 1 ? "1.5" : "0.5"),"power_long":5.5,"reset":0.5}},"video":{"dummy":\#(i != 2)}}"#
        }
        let used = (0..<8).map { $0 == 3 ? #""4f1c2a9e-0000-4000-8000-000000000001""# : #""default""# }
        let json = #"""
        {"ok":true,"result":{
          "model":{"ports":[\#(ports.joined(separator: ","))],
                   "limits":{"atx":{"click_delays":{"power":{"default":0.5,"min":0,"max":10},
                                                    "power_long":{"default":5.5,"min":0,"max":10},
                                                    "reset":{"default":0.5,"min":0,"max":10}}}}},
          "summary":{"active_port":0},
          "edids":{"all":{
              "default":{"name":"Default","data":"\#(Self.edidHex)","parsed":{"mfc_id":"LNX","product_id":1,"serial":0,"monitor_name":"PiKVM V4","monitor_serial":null,"audio":true}},
              "4f1c2a9e-0000-4000-8000-000000000001":{"name":"1080p","data":"\#(Self.edidHex)","parsed":null}},
            "used":[\#(used.joined(separator: ","))]}
        }}
        """#
        return try KVMDClient.decode(SwitchState.self, data: Data(json.utf8), response: response(200))
    }

    func testDecodesPortSettingsAndEDIDs() throws {
        let state = try state()
        XCTAssertEqual(state.port(0)?.name, "MiSTer")
        XCTAssertEqual(state.port(1)?.clickDelays, SwitchClickDelays(power: 1.5, powerLong: 5.5, reset: 0.5))
        XCTAssertEqual(state.port(2)?.dummyDisplay, false)
        XCTAssertEqual(state.port(3)?.edidID, "4f1c2a9e-0000-4000-8000-000000000001")
        XCTAssertEqual(state.port(4)?.edidID, SwitchEDID.defaultID)
        XCTAssertEqual(state.defaultClickDelays, SwitchClickDelays(power: 0.5, powerLong: 5.5, reset: 0.5))
        XCTAssertEqual(state.edids.map(\.name), ["Default", "1080p"])
        XCTAssertEqual(state.edids.first?.monitorName, "PiKVM V4")
        XCTAssertEqual(state.edids.first?.audio, true)
        XCTAssertTrue(state.edids[0].isDefault)
        XCTAssertNil(state.edids[1].monitorName)
    }

    func testOlderKVMDWithoutSettingsStillDecodes() throws {
        let json = #"{"ok":true,"result":{"model":{"ports":[{"unit":0,"channel":0,"name":"","id":"1"}]},"summary":{"active_port":0}}}"#
        let state = try KVMDClient.decode(SwitchState.self, data: Data(json.utf8), response: response(200))
        XCTAssertNil(state.ports[0].clickDelays)
        XCTAssertNil(state.ports[0].edidID)
        XCTAssertEqual(state.edids, [])
        XCTAssertNil(SwitchPortSettings(state.ports[0]).delays)
    }

    func testParamsQuery() {
        let params = SwitchPortParams(name: "NAS", edidID: "default", dummyDisplay: false,
                                      powerClickDelay: 1.25, powerLongClickDelay: 0, resetClickDelay: 10)
        XCTAssertEqual(params.query(port: 5), [
            "port": "5", "name": "NAS", "edid_id": "default", "dummy": "0",
            "atx_click_power_delay": "1.3", "atx_click_power_long_delay": "0", "atx_click_reset_delay": "10",
        ])
        XCTAssertTrue(SwitchPortParams().isEmpty)
        XCTAssertFalse(SwitchPortParams(name: "").isEmpty)
        XCTAssertEqual(SwitchPortParams.format(42), "10")
    }

    func testChangesSendOnlyWhatChanged() throws {
        let state = try state()
        let defaults = try XCTUnwrap(state.defaultClickDelays)
        let original = SwitchPortSettings(try XCTUnwrap(state.port(1)))
        XCTAssertTrue(original.changes(to: original, defaults: defaults).isEmpty)

        var edited = original
        edited.name = "  Router  "
        edited.delays?.reset = 2
        edited.delays?.power = 0.5 // back to the default
        let params = original.changes(to: edited, defaults: defaults)
        XCTAssertEqual(params, SwitchPortParams(name: "Router", powerClickDelay: SwitchPortParams.resetDelay, resetClickDelay: 2))
    }

    func testEDIDHexIsNormalised() throws {
        let spaced = EDIDData.formatted(Self.edidHex.lowercased())
        XCTAssertEqual(spaced.split(separator: "\n").count, 8)
        XCTAssertEqual(try EDIDData.normalizedHex(spaced), Self.edidHex)
        XCTAssertEqual(try EDIDData.normalizedHex("0x00, 0xFF " + Self.edidHex.dropFirst(4)), Self.edidHex)
        XCTAssertThrowsError(try EDIDData.normalizedHex("00FFFFFFFFFFFF00")) { error in
            XCTAssertEqual(error as? EDIDData.Problem, .wrongLength(bytes: 8))
        }
        XCTAssertThrowsError(try EDIDData.normalizedHex("zz")) { XCTAssertEqual($0 as? EDIDData.Problem, .notHex) }
        XCTAssertThrowsError(try EDIDData.normalizedHex(String(repeating: "11", count: 128))) {
            XCTAssertEqual($0 as? EDIDData.Problem, .badHeader)
        }
    }

    func testEDIDFromFile() throws {
        var binary = Data([0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])
        binary.append(Data(count: 248))
        XCTAssertEqual(try EDIDData.hex(fromFile: binary).count, 512)
        XCTAssertEqual(try EDIDData.hex(fromFile: Data(EDIDData.formatted(Self.edidHex).utf8)), Self.edidHex)
        XCTAssertThrowsError(try EDIDData.hex(fromFile: binary.prefix(100)))
    }
}
