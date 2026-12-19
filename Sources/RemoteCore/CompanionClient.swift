import CryptoKit
import Foundation
import Network
import OSLog

/// Long-term keys created by pairing. Anyone holding these can control the Apple TV.
public struct Credentials: Codable, Equatable {
    var clientID: String
    var clientKey: Data
    var deviceID: Data
    var devicePublicKey: Data
}

public enum RemoteButton: UInt64 {
    case up = 1, down, left, right, back, select, home, volumeUp, volumeDown
    case sleep = 12, wake, playPause
}

public enum TouchPhase: UInt64 {
    case began = 1, moved = 3, ended = 4
}

public enum RemoteError: LocalizedError, Equatable {
    case wrongCode, tooManyAttempts, pairingRejected, wrongDevice, notConnected, timedOut, protocolError, connection(String)

    public var errorDescription: String? {
        switch self {
        case .wrongCode: "That code didn’t match. Try again."
        case .tooManyAttempts: "Too many attempts. Wait a moment, then try again."
        case .pairingRejected: "The Apple TV no longer recognizes this Mac."
        case .wrongDevice: "A different device answered."
        case .notConnected: "Not connected."
        case .timedOut: "The Apple TV didn’t respond."
        case .protocolError: "The Apple TV sent an unexpected reply."
        case .connection(let reason): reason
        }
    }
}

/// Speaks Apple's Companion protocol, the one the iPhone's remote uses, over a single connection.
@MainActor
public final class CompanionClient {
    /// Called with the event name and its content.
    public var onEvent: ((String, Opack) -> Void)?
    /// Called once if an established connection is lost; not called after `close()`.
    public var onDisconnect: (() -> Void)?

    private enum Frame: UInt8 {
        case setupStart = 3, setupNext, verifyStart, verifyNext
        case message = 8
    }

    private enum Waiter: Hashable {
        case auth(Frame)
        case reply(UInt64)
    }

    private var connection: NWConnection?
    private var connecting: CheckedContinuation<Void, Error>?
    private var buffer = Data()
    private var waiters: [Waiter: CheckedContinuation<Opack, Error>] = [:]
    private var nextID = UInt64.random(in: 0..<65536)
    /// Keys that take effect once the Apple TV accepts our identity.
    private var pendingKeys: (seal: SymmetricKey, open: SymmetricKey)?
    private var sealKey: SymmetricKey?
    private var openKey: SymmetricKey?
    private var sealCount: UInt64 = 0
    private var openCount: UInt64 = 0
    private var serverSalt = Data()
    private var serverPublicKey = Data()
    private let epoch = DispatchTime.now().uptimeNanoseconds

    public init() {}

    // MARK: Connection

    public func connect(to endpoint: NWEndpoint) async throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let connection = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.connectionChanged(state) }
        }
        let timeout = Task { [weak self] in
            try await Task.sleep(for: .seconds(8))
            self?.fail(RemoteError.timedOut)
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation {
            connecting = $0
            connection.start(queue: .main)
        }
        receive()
    }

    public func close() {
        onDisconnect = nil
        fail(RemoteError.notConnected)
    }

    private func connectionChanged(_ state: NWConnection.State) {
        switch state {
        case .ready:
            connecting?.resume()
            connecting = nil
        case .waiting(.posix(let code)) where code == .ECONNREFUSED || code == .EHOSTDOWN:
            // Waiting won't help when nothing is listening at this address.
            fail(RemoteError.connection("The Apple TV isn’t reachable."))
        case .failed(let error):
            fail(RemoteError.connection(error.localizedDescription))
        default: break
        }
    }

    private func fail(_ error: Error) {
        guard let connection else { return }
        self.connection = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        connecting?.resume(throwing: error)
        connecting = nil
        let pending = waiters.values
        waiters = [:]
        pending.forEach { $0.resume(throwing: error) }
        onDisconnect?()
        onDisconnect = nil
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, self.connection != nil else { return }
                if let data { self.process(data) }
                if done || error != nil {
                    self.fail(RemoteError.connection("The connection was closed."))
                } else {
                    self.receive()
                }
            }
        }
    }

    // MARK: Framing: 1 byte type, 3 bytes length, payload

    private func process(_ data: Data) {
        buffer += data
        while buffer.count >= 4 {
            let header = Data(buffer.prefix(4))
            let length = header.dropFirst().reduce(0) { $0 << 8 | Int($1) }
            guard buffer.count >= 4 + length else { return }
            var payload = Data(buffer.dropFirst(4).prefix(length))
            buffer = Data(buffer.dropFirst(4 + length))
            if let openKey, length > 0 {
                guard length >= 16,
                    let box = try? ChaChaPoly.SealedBox(
                        nonce: Self.nonce(openCount), ciphertext: payload.dropLast(16), tag: payload.suffix(16)),
                    let plain = try? ChaChaPoly.open(box, using: openKey, authenticating: header)
                else { return fail(RemoteError.protocolError) }
                openCount += 1
                payload = plain
            }
            guard let frame = Frame(rawValue: header[0]), let message = try? Opack(decoding: payload) else { continue }
            handle(frame, message)
        }
    }

    private func handle(_ frame: Frame, _ message: Opack) {
        guard frame == .message else {
            if frame == .verifyNext, let keys = pendingKeys {
                (sealKey, openKey) = keys
                pendingKeys = nil
            }
            waiters.removeValue(forKey: .auth(frame))?.resume(returning: message)
            return
        }
        switch message["_t"]?.intValue {
        case 1:
            if let name = message["_i"]?.stringValue { onEvent?(name, message["_c"] ?? .dict([])) }
        case 3:
            if let id = message["_x"]?.intValue {
                if let waiter = waiters.removeValue(forKey: .reply(id)) {
                    waiter.resume(returning: message)
                } else if let error = message["_em"]?.stringValue {
                    Logger(subsystem: "local.appletvremote", category: "connection")
                        .notice("\(message["_i"]?.stringValue ?? "Request", privacy: .public) failed: \(error, privacy: .public)")
                }
            }
        default: break
        }
    }

    private func write(_ frame: Frame, _ message: Opack) throws {
        guard let connection else { throw RemoteError.notConnected }
        var payload = message.encoded()
        let length = payload.count + (sealKey == nil ? 0 : 16)
        let header = Data([frame.rawValue, UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
        if let sealKey {
            let box = try ChaChaPoly.seal(
                payload, using: sealKey, nonce: Self.nonce(sealCount), authenticating: header)
            sealCount += 1
            payload = box.ciphertext + box.tag
        }
        connection.send(content: header + payload, completion: .idempotent)
    }

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 12)
        for i in 0..<8 { bytes[i] = UInt8(truncatingIfNeeded: counter >> UInt64(8 * i)) }
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    private func exchange(
        _ frame: Frame, _ message: Opack, awaiting waiter: Waiter, timeout: Double = 5
    ) async throws -> Opack {
        let timer = Task { [weak self] in
            try await Task.sleep(for: .seconds(timeout))
            self?.waiters.removeValue(forKey: waiter)?.resume(throwing: RemoteError.timedOut)
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            waiters[waiter] = continuation
            do {
                try write(frame, message)
            } catch {
                waiters.removeValue(forKey: waiter)?.resume(throwing: error)
            }
        }
    }

    // MARK: Pairing

    private func exchangePairing(
        _ frame: Frame, awaiting reply: Frame, _ items: [(TLV.Tag, Data)], _ extra: [(Opack, Opack)]
    ) async throws -> [TLV.Tag: Data] {
        let response = try await exchange(
            frame, .dict([("_pd", .data(TLV.encode(items)))] + extra), awaiting: .auth(reply), timeout: 10)
        guard let data = response["_pd"]?.dataValue else { throw RemoteError.protocolError }
        let tlv = try TLV.decode(data)
        switch tlv[.error]?.first {
        case nil: return tlv
        case 2: throw frame == .setupStart || frame == .setupNext ? RemoteError.wrongCode : .pairingRejected
        case 3, 5: throw RemoteError.tooManyAttempts
        default: throw RemoteError.pairingRejected
        }
    }

    /// Asks the Apple TV to show a pairing code on screen.
    public func beginPairing() async throws {
        let reply = try await exchangePairing(
            .setupStart, awaiting: .setupNext, [(.method, Data([0])), (.sequence, Data([1]))], [("_pwTy", 1)])
        guard let salt = reply[.salt], let key = reply[.publicKey] else { throw RemoteError.protocolError }
        serverSalt = salt
        serverPublicKey = key
    }

    /// Completes pairing with the code shown on screen. The connection can't be used afterwards.
    public func finishPairing(code: String, name: String) async throws -> Credentials {
        guard let srp = SRPClient(pin: code, salt: serverSalt, serverPublicKey: serverPublicKey) else {
            throw RemoteError.protocolError
        }
        let proofReply = try await exchangePairing(
            .setupNext, awaiting: .setupNext,
            [(.sequence, Data([3])), (.publicKey, srp.publicKey), (.proof, srp.proof)], [("_pwTy", 1)])
        guard let serverProof = proofReply[.proof], srp.verify(serverProof: serverProof) else {
            throw RemoteError.wrongCode
        }

        let signingKey = Curve25519.Signing.PrivateKey()
        let clientID = UUID().uuidString
        let publicKey = signingKey.publicKey.rawRepresentation
        let signed = derive(srp.sessionKey, "Pair-Setup-Controller-Sign") + Data(clientID.utf8) + publicKey
        let key = SymmetricKey(data: derive(srp.sessionKey, "Pair-Setup-Encrypt"))
        let identity = TLV.encode([
            (.identifier, Data(clientID.utf8)),
            (.publicKey, publicKey),
            (.signature, try signingKey.signature(for: signed)),
            (.name, Opack.dict([("name", .string(name))]).encoded()),
        ])
        let reply = try await exchangePairing(
            .setupNext, awaiting: .setupNext,
            [(.sequence, Data([5])), (.encryptedData, try seal(identity, key, "PS-Msg05"))], [("_pwTy", 1)])
        guard let encrypted = reply[.encryptedData] else { throw RemoteError.protocolError }

        let device = try TLV.decode(try open(encrypted, key, "PS-Msg06"))
        guard let deviceID = device[.identifier], let deviceKey = device[.publicKey],
            let signature = device[.signature],
            let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: deviceKey),
            verifier.isValidSignature(
                signature, for: derive(srp.sessionKey, "Pair-Setup-Accessory-Sign") + deviceID + deviceKey)
        else { throw RemoteError.protocolError }
        return Credentials(
            clientID: clientID, clientKey: signingKey.rawRepresentation,
            deviceID: deviceID, devicePublicKey: deviceKey)
    }

    /// Proves both identities and switches the connection to encrypted messages.
    public func authenticate(with credentials: Credentials) async throws {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let ours = ephemeral.publicKey.rawRepresentation
        let reply = try await exchangePairing(
            .verifyStart, awaiting: .verifyNext, [(.sequence, Data([1])), (.publicKey, ours)], [("_auTy", 4)])
        guard let theirs = reply[.publicKey], let encrypted = reply[.encryptedData] else {
            throw RemoteError.protocolError
        }
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: theirs))
            .withUnsafeBytes { Data($0) }
        let key = SymmetricKey(data: derive(shared, "Pair-Verify-Encrypt"))

        let device = try TLV.decode(try open(encrypted, key, "PV-Msg02"))
        guard device[.identifier] == credentials.deviceID, let signature = device[.signature],
            try Curve25519.Signing.PublicKey(rawRepresentation: credentials.devicePublicKey)
                .isValidSignature(signature, for: theirs + credentials.deviceID + ours)
        else { throw RemoteError.wrongDevice }

        let clientID = Data(credentials.clientID.utf8)
        let signer = try Curve25519.Signing.PrivateKey(rawRepresentation: credentials.clientKey)
        let proof = TLV.encode([
            (.identifier, clientID), (.signature, try signer.signature(for: ours + clientID + theirs)),
        ])
        pendingKeys = (
            seal: SymmetricKey(data: derive(shared, salt: "", info: "ClientEncrypt-main")),
            open: SymmetricKey(data: derive(shared, salt: "", info: "ServerEncrypt-main"))
        )
        _ = try await exchangePairing(
            .verifyNext, awaiting: .verifyNext,
            [(.sequence, Data([3])), (.encryptedData, try seal(proof, key, "PV-Msg03"))], [])
    }

    private func derive(_ secret: Data, _ label: String) -> Data {
        derive(secret, salt: "\(label)-Salt", info: "\(label)-Info")
    }

    private func derive(_ secret: Data, salt: String, info: String) -> Data {
        HKDF<SHA512>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret), salt: Data(salt.utf8), info: Data(info.utf8),
            outputByteCount: 32
        ).withUnsafeBytes { Data($0) }
    }

    private func pairingNonce(_ label: String) throws -> ChaChaPoly.Nonce {
        try ChaChaPoly.Nonce(data: Data(count: 4) + Data(label.utf8))
    }

    private func seal(_ data: Data, _ key: SymmetricKey, _ label: String) throws -> Data {
        let box = try ChaChaPoly.seal(data, using: key, nonce: pairingNonce(label))
        return box.ciphertext + box.tag
    }

    private func open(_ data: Data, _ key: SymmetricKey, _ label: String) throws -> Data {
        guard data.count >= 16 else { throw RemoteError.protocolError }
        return try ChaChaPoly.open(
            .init(nonce: pairingNonce(label), ciphertext: data.dropLast(16), tag: data.suffix(16)), using: key)
    }

    // MARK: Remote control

    @discardableResult
    private func request(_ name: String, _ content: Opack, timeout: Double = 5) async throws -> Opack {
        let id = nextID
        nextID += 1
        let reply = try await exchange(
            .message, ["_i": .string(name), "_t": 2, "_c": content, "_x": .int(id)],
            awaiting: .reply(id), timeout: timeout)
        if reply["_em"] != nil || reply["_ec"] != nil { throw RemoteError.protocolError }
        return reply["_c"] ?? .dict([])
    }

    /// Sends a request without waiting for its reply. Requests are handled in the order they're sent.
    private func post(_ name: String, _ content: Opack) {
        try? write(.message, ["_i": .string(name), "_t": 2, "_c": content, "_x": .int(nextID)])
        nextID += 1
    }

    private func sendEvent(_ name: String, _ content: Opack) {
        try? write(.message, ["_i": .string(name), "_t": 1, "_c": content, "_x": .int(nextID)])
        nextID += 1
    }

    /// Introduces this Mac and opens a remote control session.
    public func startSession(credentials: Credentials, name: String, model: String) async throws {
        // Derived from the pairing identity, so the Apple TV sees the same remote every time.
        let id = SHA256.hash(data: Data(credentials.clientID.utf8)).prefix(6).map { String(format: "%02x", $0) }
        // Everything goes out back to back, rather than waiting a round trip for each reply.
        post("_systemInfo", [
            "_bf": 0, "_cf": 512, "_clFl": 128, "_i": .string(id.joined()),
            "_idsID": .data(Data(credentials.clientID.utf8)),
            "_pubID": .string(id.joined(separator: ":").uppercased()),
            "_sf": 256, "_sv": "170.18", "model": .string(model), "name": .string(name),
        ])
        post("_touchStart", ["_height": 1000.0, "_tFl": 0, "_width": 1000.0])
        try await request(
            "_sessionStart", ["_srvT": "com.apple.tvremoteservices", "_sid": .int(UInt64(UInt32.random(in: 0...UInt32.max)))])
        // Older tvOS versions don't have this one, and may not reply.
        post("TVRCSessionStart", ["ProtocolVersionKey": "1.2"])
        sendEvent("_interest", ["_regEvents": ["_iMC", "SystemStatus", "TVSystemStatus"]])
    }

    public func send(_ button: RemoteButton, down: Bool) {
        post("_hidC", ["_hBtS": down ? 1 : 2, "_hidC": .int(button.rawValue)])
    }

    /// Coordinates run from 0 to 1000, with the origin at the top left.
    public func touch(_ phase: TouchPhase, x: Double, y: Double) {
        func clamp(_ v: Double) -> Opack { .int(UInt64(min(max(v, 0), 1000))) }
        sendEvent("_hidT", [
            "_ns": .int(DispatchTime.now().uptimeNanoseconds - epoch), "_tFg": 1,
            "_cx": clamp(x), "_tPh": .int(phase.rawValue), "_cy": clamp(y),
        ])
    }

    /// Whether the Apple TV is awake, or nil if it won't say.
    public func isAwake() async throws -> Bool? {
        do {
            return try await request("FetchAttentionState", [:], timeout: 3)["state"]?.intValue.map { $0 != 1 }
        } catch RemoteError.protocolError {
            return nil
        }
    }

    /// Volume from 0 to 1. Fails when the TV or receiver doesn't report one.
    public func volume() async throws -> Double {
        guard let v = try await request("_mcc", ["_mcc": 5])["_vol"]?.doubleValue else { throw RemoteError.protocolError }
        return v
    }

    public func setVolume(_ volume: Double) async throws {
        try await request("_mcc", ["_mcc": 6, "_vol": .double(volume)])
    }
}
