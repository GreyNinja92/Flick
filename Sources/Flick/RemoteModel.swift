import AppKit
import Network
import Observation
import OSLog
import RemoteCore
import ServiceManagement

/// Finds the Apple TVs, remembers the paired ones and routes controls to the selected one.
@MainActor @Observable
final class RemoteModel {
    /// A paired Apple TV, kept between launches.
    private struct Remembered: Codable, Equatable {
        var name: String
        var host: String?
        var port: UInt16?

        var endpoint: NWEndpoint? {
            guard let host, let port else { return nil }
            return .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port))
        }
    }

    /// Reports each Apple TV as it's found, then returns them all.
    typealias Scan = (@escaping @MainActor (DiscoveredAppleTV) -> Void) async -> [DiscoveredAppleTV]

    private var sessions: [String: AppleTVSession] = [:]
    /// What the user picked. Without a choice, a lone Apple TV is selected by itself.
    private var chosenID: String? { didSet { defaults.set(chosenID, forKey: "selectedAppleTV") } }
    private(set) var localNetworkDenied = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let scan: Scan
    @ObservationIgnored private let logger = Logger(subsystem: "local.appletvremote", category: "discovery")
    @ObservationIgnored private var remembered: [String: Remembered] = [:]
    /// Found over Bonjour.
    @ObservationIgnored private var announced: [String: DiscoveredAppleTV] = [:]
    /// Answered when asked directly, with how many scans in a row have missed them since.
    @ObservationIgnored private var answered: [String: (found: DiscoveredAppleTV, misses: Int)] = [:]
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var scanLoop: Task<Void, Never>?
    @ObservationIgnored private var isScanning = false
    @ObservationIgnored private var lastScan: ContinuousClock.Instant?
    @ObservationIgnored private var panelVisible = false

    init(defaults: UserDefaults = .standard, scan: @escaping Scan = DirectDiscovery.scan) {
        self.defaults = defaults
        self.scan = scan
        chosenID = defaults.string(forKey: "selectedAppleTV")
        if let data = defaults.data(forKey: "pairedAppleTVs") {
            remembered = (try? JSONDecoder().decode([String: Remembered].self, from: data)) ?? [:]
        }
        refreshSessions()
    }

    // MARK: Apple TVs

    /// Paired ones first, then by name.
    var appleTVs: [AppleTVSession] {
        sessions.values.sorted {
            if $0.isPaired != $1.isPaired { return $0.isPaired }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    var selected: AppleTVSession? {
        if let chosenID, let session = sessions[chosenID] { return session }
        return sessions.count == 1 ? sessions.first?.value : nil
    }

    var hasPaired: Bool { sessions.values.contains(where: \.isPaired) }

    /// The name, numbered when several Apple TVs share it.
    func title(of session: AppleTVSession) -> String {
        let twins = sessions.values.filter { $0.name == session.name }.map(\.id).sorted()
        guard let index = twins.firstIndex(of: session.id), index > 0 else { return session.name }
        return "\(session.name) (\(index + 1))"
    }

    func select(_ session: AppleTVSession) {
        guard session !== selected else { return chosenID = session.id }
        selected?.releaseAll()
        selected?.cancelPairing()
        chosenID = session.id
        if panelVisible { session.open() }
    }

    /// Selects by position in the menu, starting at 1.
    func select(number: Int) {
        let all = appleTVs
        if all.indices.contains(number - 1) { select(all[number - 1]) }
    }

    func forgetSelected() {
        guard let session = selected else { return }
        chosenID = nil
        session.forget()
        if let next = appleTVs.first(where: \.isPaired) { select(next) }
    }

    /// Brings the sessions in line with what's been found and remembered.
    private func refreshSessions() {
        let ids = Set(remembered.keys).union(announced.keys).union(answered.keys)
        for id in ids {
            let found = announced[id] ?? answered[id]?.found
            let name = found?.name ?? remembered[id]!.name
            let session = sessions[id] ?? makeSession(id: id, name: name)
            if session.name != name { session.name = name }
            session.update(endpoint: found?.endpoint ?? remembered[id]?.endpoint, isRemembered: found == nil)
        }
        for id in sessions.keys where !ids.contains(id) { sessions[id] = nil }
        rememberPaired()
    }

    private func makeSession(id: String, name: String) -> AppleTVSession {
        let session = AppleTVSession(id: id, name: name)
        session.onPairingChange = { [weak self] in self?.rememberPaired() }
        session.onUnreachable = { [weak self] in
            guard let self else { return }
            answered[id] = nil
            remembered[id]?.host = nil
            refreshSessions()
            if panelVisible { startScanning() }
        }
        sessions[id] = session
        if panelVisible, session.isPaired { session.open() }
        return session
    }

    private func rememberPaired() {
        var updated: [String: Remembered] = [:]
        for session in sessions.values where session.isPaired {
            var entry = remembered[session.id] ?? Remembered(name: session.name)
            entry.name = session.name
            if case .hostPort(let host, let port) = answered[session.id]?.found.endpoint {
                (entry.host, entry.port) = ("\(host)", port.rawValue)
            }
            updated[session.id] = entry
        }
        guard updated != remembered else { return }
        remembered = updated
        defaults.set(try? JSONEncoder().encode(updated), forKey: "pairedAppleTVs")
    }

    // MARK: Discovery

    func start() {
        browse()
        Task { await scanOnce() }
    }

    private func browse() {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_companion-link._tcp", domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { self?.update(results) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.browserChanged(state) }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    private func browserChanged(_ state: NWBrowser.State) {
        switch state {
        case .waiting(.dns(let code)): localNetworkDenied = code == kDNSServiceErr_PolicyDenied
        case .ready: localNetworkDenied = false
        case .failed:
            browser?.cancel()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.browse() }
        default: break
        }
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        announced = results.reduce(into: [:]) { all, result in
            // Macs, HomePods and iPhones advertise this service too.
            guard case .service(let name, _, _, _) = result.endpoint, case .bonjour(let txt) = result.metadata,
                txt["rpMd"]?.hasPrefix("AppleTV") == true
            else { return }
            let found = DiscoveredAppleTV(id: txt["rpMRtID"], name: name, endpoint: result.endpoint)
            all[found.id] = found
        }
        refreshSessions()
    }

    /// Asks the network directly while the panel is open, since many networks don't pass
    /// Bonjour's multicast between devices.
    private func startScanning() {
        scanLoop?.cancel()
        scanLoop = Task {
            // Nothing new to learn from reopening the panel moments after a search.
            if isSelectedFound, let lastScan {
                try? await Task.sleep(until: lastScan + .seconds(10), clock: .continuous)
            }
            while !Task.isCancelled {
                await scanOnce()
                try? await Task.sleep(for: .seconds(isSelectedFound ? 60 : 3))
            }
        }
    }

    private var isSelectedFound: Bool {
        selected.map { announced[$0.id] != nil || answered[$0.id] != nil } ?? false
    }

    /// Keeps what it finds even if the panel closes in the meantime.
    private func scanOnce() async {
        guard !isScanning else { return }
        isScanning = true
        let started = ContinuousClock.now
        let results = await scan { [weak self] found in
            guard let self else { return }
            logger.notice("Found one after \((ContinuousClock.now - started) / .milliseconds(1), format: .fixed(precision: 0), privacy: .public) ms")
            answered[found.id] = (found, 0)
            refreshSessions()
        }
        isScanning = false
        lastScan = .now
        logger.notice("Direct scan found \(results.count) Apple TV(s)")
        // One missed reply is common on Wi-Fi; three in a row means it's gone.
        answered = answered.compactMapValues { $0.misses < 2 ? ($0.found, $0.misses + 1) : nil }
        for result in results { answered[result.id] = (result, 0) }
        refreshSessions()
    }

    // MARK: Panel

    func panelOpened() {
        panelVisible = true
        // Connect to all the paired ones, so that switching between them doesn't have to wait.
        for session in sessions.values where session.isPaired || session === selected { session.open() }
        startScanning()
    }

    func panelClosed() {
        panelVisible = false
        scanLoop?.cancel()
        for session in sessions.values { session.close(keepConnected: session === selected) }
    }

    func macDidWake() { sessions.values.forEach { $0.reconnect() } }

    // MARK: Controls

    var isConnected: Bool { selected?.status == .connected }

    func press(_ button: RemoteButton) { selected?.press(button) }

    /// Goes to whichever Apple TV the button was pressed on.
    func release(_ button: RemoteButton) { sessions.values.forEach { $0.release(button) } }

    func tap(_ button: RemoteButton) {
        press(button)
        release(button)
    }

    func touch(_ phase: TouchPhase, _ point: CGPoint) { selected?.touch(phase, point) }

    // MARK: App settings

    var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set { try? newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
    }

    func openLocalNetworkSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
    }
}
