import Network
import RemoteCore
import SwiftUI
import XCTest
@testable import Flick

/// A running fake_apple_tv.py.
private final class SimulatedAppleTV {
    let id = "TEST-\(UUID().uuidString)"
    let name: String
    private let process = Process()
    private let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    init(name: String, advertise: Bool = false) throws {
        self.name = name
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", tests.path + "/RemoteCoreTests/fake_apple_tv.py"]
            + (advertise ? ["--advertise", name, id] : [])
        process.standardInput = Pipe()
        process.standardOutput = try FileHandle(forWritingTo: log)
        try process.run()
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
        CredentialStore.delete(id)
        try? FileManager.default.removeItem(at: log)
    }

    var events: [[String: Any]] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    func events(named name: String) -> [[String: Any]] { events.filter { $0["event"] as? String == name } }

    /// Button traffic as [button, state] pairs.
    var buttons: [[Int]] { events(named: "_hidC").map { [$0["_hidC"] as! Int, $0["_hBtS"] as! Int] } }

    var port: UInt16? { (events(named: "listening").first?["port"] as? Int).map(UInt16.init) }

    var discovered: DiscoveredAppleTV { found(at: port!) }

    func found(at port: UInt16) -> DiscoveredAppleTV {
        .init(id: id, name: name, endpoint: .hostPort(host: "127.0.0.1", port: .init(integerLiteral: port)))
    }
}

/// Runs the app's model and views against simulated Apple TVs. The direct scan is always replaced, so the tests
/// never reach a real Apple TV that way. Set SNAPSHOT_DIR to save a picture of each screen.
@MainActor
final class AppTests: XCTestCase {
    private var simulated: [SimulatedAppleTV] = []
    private var defaults: UserDefaults!
    private let suite = "AppTests-\(UUID().uuidString)"
    /// What the stand-in for the direct scan finds.
    private var scanResults: [DiscoveredAppleTV] = []

    override func setUp() async throws { defaults = UserDefaults(suiteName: suite) }

    override func tearDown() async throws {
        simulated.forEach { $0.stop() }
        defaults.removePersistentDomain(forName: suite)
    }

    private func simulate(_ name: String, advertise: Bool = false) async throws -> SimulatedAppleTV {
        let tv = try SimulatedAppleTV(name: name, advertise: advertise)
        simulated.append(tv)
        try await waitUntil("simulator") { tv.port != nil }
        return tv
    }

    private func makeModel() -> RemoteModel {
        RemoteModel(defaults: defaults, scan: { @MainActor [weak self] _ in self?.scanResults ?? [] })
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func session(_ tv: SimulatedAppleTV, in model: RemoteModel) throws -> AppleTVSession {
        try XCTUnwrap(model.appleTVs.first { $0.id == tv.id })
    }

    private func pair(_ tv: SimulatedAppleTV, in model: RemoteModel) async throws {
        let session = try session(tv, in: model)
        model.select(session)
        session.beginPairing()
        try await waitUntil("code prompt") { session.status == .enteringCode() }
        session.submit(code: "1234")
        try await waitUntil("connection") { session.status == .connected }
    }

    private func snapshot(_ name: String, _ model: RemoteModel, updates: UpdateChecker? = nil) throws {
        guard let directory = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"] else { return }
        let view = NSHostingView(rootView: RemoteView(model: model, updates: updates ?? UpdateChecker()))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: RemoteView.size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(directory)/\(name).png"))
    }

    // MARK: One Apple TV, found over Bonjour

    func testPairingAndControls() async throws {
        let model = makeModel()
        try snapshot("searching", model)
        let tv = try await simulate("Simulated Apple TV", advertise: true)
        model.start()
        model.panelOpened()
        try await waitUntil("discovery") { model.appleTVs.contains { $0.id == tv.id } }
        // Real Apple TVs may show up too; only ever pair with the simulated one.
        let session = try session(tv, in: model)
        model.select(session)
        XCTAssertEqual(session.status, .unpaired())
        try snapshot("unpaired", model)

        session.beginPairing()
        try await waitUntil("code prompt") { session.status == .enteringCode() }
        session.submit(code: "0000")
        try await waitUntil("new code prompt") {
            if case .enteringCode(let message?) = session.status { !message.isEmpty } else { false }
        }
        try snapshot("wrong-code", model)
        session.submit(code: "1234")
        try await waitUntil("connection") { session.status == .connected && session.canMute }
        XCTAssertNotNil(CredentialStore.load(tv.id))
        try snapshot("connected", model)

        // Touchpad: center click, edge clicks, then a drag.
        let pad = TouchPadView(model: model)
        pad.frame = NSRect(x: 0, y: 0, width: 200, height: 200)
        let window = NSWindow(contentRect: pad.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pad
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: 200 - y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        for (x, y) in [(100.0, 100.0), (190, 100), (100, 10)] {
            pad.mouseDown(with: mouse(.leftMouseDown, x, y))
            pad.mouseUp(with: mouse(.leftMouseUp, x, y))
        }
        pad.mouseDown(with: mouse(.leftMouseDown, 50, 100))
        pad.mouseDragged(with: mouse(.leftMouseDragged, 150, 100))
        pad.mouseUp(with: mouse(.leftMouseUp, 150, 100))
        try await waitUntil("touches") { tv.events(named: "_hidT").count == 3 }
        XCTAssertEqual(tv.buttons, [[6, 1], [6, 2], [4, 1], [4, 2], [1, 1], [1, 2]])
        let touches = tv.events(named: "_hidT")
        XCTAssertEqual(touches.map { $0["_tPh"] as? Int }, [1, 3, 4])
        XCTAssertEqual(touches.map { $0["_cx"] as? Int }, [250, 750, 750])

        // A key still held when the panel closes is released, and the connection stays ready.
        model.press(.home)
        model.panelClosed()
        try await waitUntil("release") { tv.buttons.suffix(2) == [[7, 1], [7, 2]] }
        XCTAssertEqual(session.status, .connected)
        model.panelOpened()

        session.toggleMute()
        try await waitUntil("mute") { session.isMuted }
        session.toggleMute()
        try await waitUntil("unmute") { !session.isMuted }
        XCTAssertEqual(tv.events.compactMap { $0["_vol"] as? Double }, [0, 0.5])

        session.togglePower()
        try await waitUntil("sleep") { tv.buttons.last == [12, 2] }
        XCTAssertFalse(session.isAwake)
        session.togglePower()
        try await waitUntil("wake") { tv.buttons.last == [13, 2] }

        // Reconnects with the stored keys, without pairing again.
        model.macDidWake()
        XCTAssertNotEqual(session.status, .connected)
        try await waitUntil("reconnection") { session.status == .connected }
        XCTAssertEqual(tv.events(named: "paired").count, 1)

        model.forgetSelected()
        XCTAssertNil(CredentialStore.load(tv.id))
        XCTAssertEqual(session.status, .unpaired())
    }

    // MARK: Several Apple TVs, found by the direct scan

    /// Two paired Apple TVs, with the second one selected.
    private func pairTwo(_ first: String, _ second: String) async throws -> (RemoteModel, SimulatedAppleTV, SimulatedAppleTV) {
        let a = try await simulate(first), b = try await simulate(second)
        scanResults = [a.discovered, b.discovered]
        let model = makeModel()
        model.panelOpened()
        try await waitUntil("discovery") { model.appleTVs.count == 2 }
        XCTAssertNil(model.selected, "should ask which one instead of picking")
        try snapshot("chooser", model)
        try await pair(a, in: model)
        try await pair(b, in: model)
        return (model, a, b)
    }

    func testSwitchingIsInstantAndKeepsControlsApart() async throws {
        let (model, a, b) = try await pairTwo("Bedroom", "Living Room")
        try await waitUntil("volume control") { model.selected?.canMute == true }
        try snapshot("remote", model)
        let updates = UpdateChecker(current: "1.0", fetch: { Data(#"{"tag_name": "v1.1"}"#.utf8) })
        try await updates.check()
        try snapshot("update", model, updates: updates)
        model.press(.home)
        model.select(number: 1)
        XCTAssertEqual(model.selected?.id, a.id)
        XCTAssertTrue(model.isConnected, "should already be connected")
        model.tap(.select)
        try await waitUntil("buttons") { a.buttons.count == 2 && b.buttons.count == 2 }
        XCTAssertEqual(a.buttons, [[6, 1], [6, 2]])
        XCTAssertEqual(b.buttons, [[7, 1], [7, 2]], "a held button is released where it was pressed")

        // Only the selected one stays connected while the panel is closed; both come back with it.
        model.panelClosed()
        XCTAssertEqual(try session(a, in: model).status, .connected)
        XCTAssertNotEqual(try session(b, in: model).status, .connected)
        model.panelOpened()
        try await waitUntil("reconnection") { model.appleTVs.allSatisfy { $0.status == .connected } }

        // Forgetting one moves on to the other.
        model.forgetSelected()
        XCTAssertEqual(model.selected?.id, b.id)
        XCTAssertNotNil(CredentialStore.load(b.id))
    }

    func testShowsAppleTVBeforeTheSearchEnds() async throws {
        let found = DiscoveredAppleTV(id: "TEST-early", name: "Early", endpoint: .hostPort(host: "127.0.0.1", port: 1))
        let model = RemoteModel(defaults: defaults, scan: { @MainActor onFound in
            onFound(found)
            try? await Task.sleep(for: .seconds(600))
            return []
        })
        model.panelOpened()
        try await waitUntil("early result") { model.selected?.status == .unpaired() }
        model.panelClosed()
    }

    func testSameNameAndRename() async throws {
        let (model, a, b) = try await pairTwo("Apple TV", "Apple TV")
        XCTAssertEqual(model.appleTVs.map(model.title), ["Apple TV", "Apple TV (2)"])

        scanResults = [.init(id: a.id, name: "Den", endpoint: a.discovered.endpoint), b.discovered]
        model.panelOpened()
        try await waitUntil("rename") { model.appleTVs.contains { $0.name == "Den" } }
        XCTAssertTrue(try session(a, in: model).isPaired)
        XCTAssertEqual(model.appleTVs.map(model.title), ["Apple TV", "Den"])
    }

    func testRelaunchConnectsBeforeScanning() async throws {
        let (first, _, b) = try await pairTwo("Bedroom", "Living Room")
        first.panelClosed()
        scanResults = []
        let model = makeModel()
        XCTAssertEqual(model.selected?.id, b.id)
        model.panelOpened()
        try await waitUntil("connection to remembered addresses") { model.appleTVs.allSatisfy { $0.status == .connected } }
        XCTAssertEqual(model.appleTVs.count, 2)
    }

    func testSwappedAddressesKeepPairings() async throws {
        let (first, a, b) = try await pairTwo("Bedroom", "Living Room")
        first.panelClosed()
        // The router hands each Apple TV the other's old address, and the app relaunches.
        let data = try XCTUnwrap(defaults.data(forKey: "pairedAppleTVs"))
        var saved = try JSONSerialization.jsonObject(with: data) as! [String: [String: Any]]
        (saved[a.id]!["port"], saved[b.id]!["port"]) = (saved[b.id]!["port"], saved[a.id]!["port"])
        defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: "pairedAppleTVs")
        scanResults = []

        let model = makeModel()
        model.panelOpened()
        try await waitUntil("old addresses to fail") { model.appleTVs.allSatisfy { $0.endpoint == nil } }
        XCTAssertTrue(model.appleTVs.allSatisfy(\.isPaired))
        scanResults = [a.discovered, b.discovered]
        try await waitUntil("recovery") { model.appleTVs.allSatisfy { $0.status == .connected } }
    }

    func testUnreachableAppleTVShowsAnError() async throws {
        let tv = try await simulate("Bedroom")
        scanResults = [tv.discovered]
        let model = makeModel()
        model.panelOpened()
        try await waitUntil("discovery") { model.selected?.status == .unpaired() }
        try await pair(tv, in: model)
        scanResults = [tv.found(at: 1)]
        model.panelClosed()
        model.panelOpened()
        try await waitUntil("new address") { model.selected?.endpoint == tv.found(at: 1).endpoint }
        model.macDidWake()
        try await waitUntil("error") { if case .failed = model.selected?.status { true } else { false } }
        XCTAssertEqual(model.selected?.isPaired, true)

        scanResults = [tv.discovered]
        model.panelClosed()
        model.panelOpened()
        try await waitUntil("recovery") { model.isConnected }
    }
}
