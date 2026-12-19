import Foundation
import Network
import Observation
import OSLog
import RemoteCore

/// One Apple TV: its pairing, its connection and its state. Each keeps its own, so switching is instant.
@MainActor @Observable
final class AppleTVSession: Identifiable {
    enum Status: Equatable {
        case searching
        case unpaired(message: String? = nil)
        case enteringCode(message: String? = nil)
        case connecting
        case connected
        case failed(String)
    }

    let id: String
    var name: String
    private(set) var status = Status.searching
    private(set) var endpoint: NWEndpoint?
    private(set) var isAwake = true
    private(set) var canMute = false
    private(set) var isMuted = false
    private(set) var checkingCode = false
    private var credentials: Credentials?

    var isPaired: Bool { credentials != nil }

    /// Pairing was added or removed.
    @ObservationIgnored var onPairingChange: () -> Void = {}
    /// The address didn't lead to this Apple TV, so it should be looked up again.
    @ObservationIgnored var onUnreachable: () -> Void = {}

    /// The address is remembered from last time rather than just seen on the network.
    @ObservationIgnored private var endpointIsRemembered = false
    @ObservationIgnored private var wantsConnection = false
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var client: CompanionClient?
    @ObservationIgnored private var pressed: Set<RemoteButton> = []
    @ObservationIgnored private var volumeBeforeMute = 0.0
    @ObservationIgnored private let logger = Logger(subsystem: "local.appletvremote", category: "connection")
    @ObservationIgnored private var lastMove = ContinuousClock.now

    init(id: String, name: String) {
        self.id = id
        self.name = name
        credentials = CredentialStore.load(id)
    }

    // MARK: Connection

    func update(endpoint new: NWEndpoint?, isRemembered: Bool) {
        let wasWrongGuess = endpointIsRemembered && new != nil && new != endpoint
        if endpoint != new { endpoint = new } // even an equal value would redraw the views
        endpointIsRemembered = isRemembered
        switch status {
        case .connecting where wasWrongGuess && isPaired: connect()
        case .unpaired where new == nil: status = .searching
        default: connectIfNeeded()
        }
    }

    /// Connects, or checks that an existing connection still works.
    func open() {
        wantsConnection = true
        failures = 0
        if case .failed = status { status = .searching }
        guard status == .connected, let client else { return connectIfNeeded() }
        Task {
            do {
                if let awake = try await client.isAwake(), self.client === client { isAwake = awake }
            } catch {
                if self.client === client { connect() }
            }
        }
    }

    /// Lets go of any held buttons, and of the connection too unless it should stay ready.
    func close(keepConnected: Bool) {
        wantsConnection = false
        releaseAll()
        if !keepConnected, status == .connected || (status == .connecting && isPaired) {
            reset()
            status = .searching
        }
    }

    /// Drops a connection that didn't survive the Mac sleeping.
    func reconnect() {
        guard status == .connected || (status == .connecting && isPaired) else { return }
        reset()
        status = .searching
        connectIfNeeded()
    }

    private func connectIfNeeded() {
        guard status == .searching, endpoint != nil else { return }
        if !isPaired {
            status = .unpaired()
        } else if wantsConnection {
            connect()
        }
    }

    private func reset() {
        client?.close()
        client = nil
        pressed = []
        canMute = false
        isMuted = false
        isAwake = true
        checkingCode = false
    }

    private func connect() {
        reset()
        guard let endpoint, let credentials else { return status = .searching }
        let client = CompanionClient()
        self.client = client
        status = .connecting
        let started = ContinuousClock.now
        client.onEvent = { [weak self] in self?.handle(event: $0, $1) }
        Task {
            do {
                try await client.connect(to: endpoint)
                try await client.authenticate(with: credentials)
                try await client.startSession(credentials: credentials, name: Self.macName, model: "Mac")
                guard self.client === client else { return }
                client.onDisconnect = {
                    self.reset()
                    self.status = .searching
                    self.connectIfNeeded()
                }
                failures = 0
                status = .connected
                logger.notice("Connected in \((ContinuousClock.now - started) / .milliseconds(1), format: .fixed(precision: 0), privacy: .public) ms")
                if let awake = try? await client.isAwake(), self.client === client {
                    isAwake = awake
                    logger.notice("Reported \(awake ? "awake" : "asleep", privacy: .public)")
                }
            } catch {
                guard self.client === client else { return }
                reset()
                connectionFailed(error)
            }
        }
    }

    private func connectionFailed(_ error: Error) {
        switch error as? RemoteError {
        case .pairingRejected:
            removePairing()
            status = .unpaired(message: error.localizedDescription)
        case .wrongDevice where !endpointIsRemembered:
            // It announced itself as this Apple TV but has a new identity.
            status = .unpaired(message: "This Apple TV was reset. Pair with it again.")
        default:
            failures += 1
            status = failures > 1 ? .failed(error.localizedDescription) : .searching
            onUnreachable()
            connectIfNeeded()
        }
    }

    private func handle(event: String, _ content: Opack) {
        switch event {
        case "SystemStatus", "TVSystemStatus":
            if let state = content["state"]?.intValue { isAwake = state != 1 }
        case "_iMC":
            if let flags = content["_mcF"]?.intValue { canMute = flags & 0x100 != 0 }
        default: break
        }
    }

    // MARK: Pairing

    func beginPairing(message: String? = nil) {
        reset()
        guard let endpoint else { return status = .searching }
        let client = CompanionClient()
        self.client = client
        status = .connecting
        Task {
            do {
                try await client.connect(to: endpoint)
                try await client.beginPairing()
                guard self.client === client else { return }
                client.onDisconnect = {
                    self.reset()
                    self.status = .unpaired(message: "Pairing timed out.")
                }
                status = .enteringCode(message: message)
            } catch {
                guard self.client === client else { return }
                reset()
                status = .unpaired(message: error.localizedDescription)
            }
        }
    }

    func submit(code: String) {
        guard let client, !checkingCode else { return }
        checkingCode = true
        client.onDisconnect = nil
        Task {
            do {
                let credentials = try await client.finishPairing(code: code, name: Self.macName)
                guard self.client === client else { return }
                try CredentialStore.save(credentials, for: id)
                self.credentials = credentials
                onPairingChange()
                connect()
            } catch {
                guard self.client === client else { return }
                if error as? RemoteError == .wrongCode {
                    // A failed attempt ends the exchange, so ask the Apple TV for a fresh code.
                    beginPairing(message: "That code didn’t match. Enter the new one.")
                } else {
                    reset()
                    status = .unpaired(message: error.localizedDescription)
                }
            }
        }
    }

    func cancelPairing() {
        guard case .enteringCode = status else { return }
        reset()
        status = .unpaired()
    }

    func forget() {
        reset()
        removePairing()
        status = endpoint == nil ? .searching : .unpaired()
    }

    private func removePairing() {
        CredentialStore.delete(id)
        credentials = nil
        onPairingChange()
    }

    private static let macName = Host.current().localizedName ?? "Mac"

    // MARK: Controls

    func press(_ button: RemoteButton) {
        guard status == .connected, pressed.insert(button).inserted else { return }
        if button == .volumeUp || button == .volumeDown { isMuted = false }
        client?.send(button, down: true)
    }

    func release(_ button: RemoteButton) {
        guard pressed.remove(button) != nil else { return }
        client?.send(button, down: false)
    }

    func releaseAll() { pressed.forEach(release) }

    func touch(_ phase: TouchPhase, _ point: CGPoint) {
        guard status == .connected else { return }
        let now = ContinuousClock.now
        if phase == .moved {
            guard now - lastMove >= .milliseconds(12) else { return }
            lastMove = now
        }
        client?.touch(phase, x: point.x, y: point.y)
    }

    func togglePower() {
        client?.send(isAwake ? .sleep : .wake, down: false)
        isAwake.toggle()
    }

    func toggleMute() {
        guard let client else { return }
        Task {
            if isMuted {
                try? await client.setVolume(volumeBeforeMute)
                isMuted = false
            } else if let volume = try? await client.volume(), (try? await client.setVolume(0)) != nil {
                volumeBeforeMute = volume
                isMuted = true
            }
        }
    }
}
