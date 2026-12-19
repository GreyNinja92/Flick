import XCTest
@testable import RemoteCore

final class DirectDiscoveryTests: XCTestCase {
    /// A reply laid out like a real Apple TV's, with compressed names.
    private func reply(model: String) -> [UInt8] {
        func label(_ s: String) -> [UInt8] { [UInt8(s.utf8.count)] + Array(s.utf8) }
        func record(_ name: [UInt8], _ type: UInt8, _ data: [UInt8]) -> [UInt8] {
            name + [0, type, 0x80, 1, 0, 0, 0, 10, 0, UInt8(data.count)] + data
        }
        let service: [UInt8] = [0xC0, 12]
        var out: [UInt8] = [0, 0, 0x84, 0, 0, 1, 0, 1, 0, 0, 0, 2]
        out += label("_companion-link") + label("_tcp") + label("local") + [0] + [0, 12, 0x80, 1]
        let instance: [UInt8] = [0xC0, UInt8(out.count + 12)]
        out += record(service, 12, label("Dr. Who’s TV") + service)
        out += record(instance, 33, [0, 0, 0, 0, 0xC0, 0x01] + label("tv") + [0])
        out += record(instance, 16, label("rpVr=715.2") + label("rpMd=\(model)") + label("rpMRtID=ABC-123"))
        return out
    }

    func testParsesAppleTV() throws {
        let device = try XCTUnwrap(DirectDiscovery.parse(reply(model: "AppleTV14,1")))
        XCTAssertEqual(device.name, "Dr. Who’s TV")
        XCTAssertEqual(device.port, 49153)
        XCTAssertEqual(device.id, "ABC-123")
    }

    func testIgnoresOtherDevices() {
        XCTAssertNil(DirectDiscovery.parse(reply(model: "AudioAccessory5,1")))
    }

    func testSurvivesMalformedReplies() {
        let good = reply(model: "AppleTV14,1")
        for count in 0..<good.count { _ = DirectDiscovery.parse(Array(good[..<count])) }
        for index in good.indices {
            var bad = good
            bad[index] = 0xFF
            _ = DirectDiscovery.parse(bad)
        }
        // A name that points at itself.
        XCTAssertNil(DirectDiscovery.parse([0, 0, 0x84, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xC0, 12]))
    }

    /// Run with LIVE_SCAN=1 to list the Apple TVs that answer on this network.
    func testLiveScan() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LIVE_SCAN"] != nil)
        let found = await DirectDiscovery.scan()
        print("LIVE", found)
        XCTAssertFalse(found.isEmpty)
    }
}
