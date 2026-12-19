import Network
import XCTest
@testable import RemoteCore

/// Runs the client against the simulated Apple TV in fake_apple_tv.py, an independent implementation.
@MainActor
final class CompanionClientTests: XCTestCase {
    private var server: Process!
    private var lines: AsyncStream<String>!
    private var endpoint: NWEndpoint!

    override func setUp() async throws {
        server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", URL(fileURLWithPath: #filePath).deletingLastPathComponent().path + "/fake_apple_tv.py"]
        let output = Pipe()
        server.standardOutput = output
        server.standardInput = Pipe()
        try server.run()
        lines = AsyncStream { continuation in
            _ = Task.detached {
                for try await line in output.fileHandleForReading.bytes.lines { continuation.yield(line) }
                continuation.finish()
            }
        }
        let port = try await nextEvent("listening")["port"] as! Int
        endpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!)
    }

    override func tearDown() async throws {
        server.terminate()
    }

    @discardableResult
    private func nextEvent(_ name: String) async throws -> [String: Any] {
        let line = await lines.first { _ in true }
        let event = try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(line).utf8)) as! [String: Any]
        XCTAssertEqual(event["event"] as? String, name)
        return event
    }

    private func pair() async throws -> Credentials {
        let client = CompanionClient()
        try await client.connect(to: endpoint)
        try await client.beginPairing()
        try await nextEvent("show_pin")
        let credentials = try await client.finishPairing(code: "1234", name: "Test Mac")
        let name = try await nextEvent("paired")["name"] as? String
        XCTAssertEqual(name, "Test Mac")
        client.close()
        try await nextEvent("disconnected")
        return credentials
    }

    func testPairAndControl() async throws {
        let credentials = try await pair()
        let client = CompanionClient()
        var events: [String] = []
        client.onEvent = { name, _ in events.append(name) }
        try await client.connect(to: endpoint)
        try await client.authenticate(with: credentials)
        try await client.startSession(credentials: credentials, name: "Test Mac", model: "Mac")
        for name in ["_systemInfo", "_touchStart", "_sessionStart", "TVRCSessionStart", "_interest"] {
            try await nextEvent(name)
        }

        client.send(.select, down: true)
        client.send(.select, down: false)
        for state in [1, 2] {
            let event = try await nextEvent("_hidC")
            XCTAssertEqual(event["_hidC"] as? Int, 6)
            XCTAssertEqual(event["_hBtS"] as? Int, state)
        }

        client.touch(.moved, x: -20, y: 400.6)
        let touch = try await nextEvent("_hidT")
        XCTAssertEqual(touch["_cx"] as? Int, 0)
        XCTAssertEqual(touch["_cy"] as? Int, 400)

        try await client.setVolume(0.25)
        let volume = try await client.volume()
        XCTAssertEqual(volume, 0.25)
        client.send(.sleep, down: false)
        let awake = try await client.isAwake()
        XCTAssertEqual(awake, false)
        XCTAssertEqual(events, ["SystemStatus", "_iMC", "SystemStatus"])
        client.close()
    }

    func testWrongCode() async throws {
        let client = CompanionClient()
        try await client.connect(to: endpoint)
        try await client.beginPairing()
        await assertThrows(.wrongCode) { _ = try await client.finishPairing(code: "9999", name: "Test Mac") }
    }

    func testUnpairedIdentityIsRejected() async throws {
        var credentials = try await pair()
        credentials.clientID = "someone-else"
        let client = CompanionClient()
        try await client.connect(to: endpoint)
        await assertThrows(.pairingRejected) { try await client.authenticate(with: credentials) }
    }

    func testLostConnectionIsReported() async throws {
        let client = CompanionClient()
        try await client.connect(to: endpoint)
        let lost = expectation(description: "disconnected")
        client.onDisconnect = { lost.fulfill() }
        server.terminate()
        await fulfillment(of: [lost], timeout: 5)
        await assertThrows(.notConnected) { try await client.beginPairing() }
    }

    private func assertThrows(_ expected: RemoteError, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected \(expected)")
        } catch {
            XCTAssertEqual(error as? RemoteError, expected)
        }
    }
}

final class OpackTests: XCTestCase {
    func testRoundTrip() throws {
        let long = String(repeating: "x", count: 300)
        let value: Opack = [
            "small": 7, "byte": 200, "wide": 0x1_0000_0000, "pi": 3.5, "text": .string(long),
            "data": .data(Data(repeating: 9, count: 40)), "flag": .bool(true), "none": .null,
            "many": .array((0..<20).map { .int($0) }),
        ]
        XCTAssertEqual(try Opack(decoding: value.encoded()), value)
    }

    func testBackReferences() throws {
        // ["ab", "cd", →1, →0]
        let data = Data([0xD4, 0x42, 0x61, 0x62, 0x42, 0x63, 0x64, 0xA1, 0xA0])
        XCTAssertEqual(try Opack(decoding: data), ["ab", "cd", "cd", "ab"])
    }

    func testManyBackReferences() throws {
        // 200 distinct strings in an open-ended list, then references to the first and the last.
        var data = Data([0xDF])
        for i in 0..<200 { data += Opack.string("item \(i)").encoded() }
        data += [0xA0, 0xC1, 199, 0x03]
        guard case .array(let items) = try Opack(decoding: data) else { return XCTFail("not a list") }
        XCTAssertEqual(items.suffix(2), ["item 0", "item 199"])
    }

    func testMalformedInputThrows() {
        let cases: [[UInt8]] = [[], [0x45, 0x61], [0xEF], [0xA5], [0x94] + Array(repeating: 0xFF, count: 8)]
        for bytes in cases { XCTAssertThrowsError(try Opack(decoding: Data(bytes))) }
        XCTAssertThrowsError(try Opack(decoding: Data(repeating: 0xD1, count: 10000)))
    }
}
